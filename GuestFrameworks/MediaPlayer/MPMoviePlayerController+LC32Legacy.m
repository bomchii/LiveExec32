#import <CoreGraphics/CGGeometry.h>
#import <MediaPlayer/MediaPlayer.h>
#import <LC32/LC32.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

#include <math.h>
#include <stdint.h>

/*
 * Keep notification names and load-state bits as ABI literals so this file
 * compiles cleanly across older iOS SDKs, modern Xcode SDKs where legacy
 * MPMovie* symbols are deprecated/unavailable, and the standalone host test
 * stubs.
 */
static NSString *const LC32MovieLoadStateDidChangeNotification =
    @"MPMoviePlayerLoadStateDidChangeNotification";
static NSString *const LC32MovieReadyForDisplayDidChangeNotification =
    @"MPMoviePlayerReadyForDisplayDidChangeNotification";
static NSString *const LC32MovieContentPreloadDidFinishNotification =
    @"MPMoviePlayerContentPreloadDidFinishNotification";

enum {
    LC32MovieLoadStatePlayable = 1u << 0,
    LC32MovieLoadStatePlaythroughOK = 1u << 1,
};

typedef CGSize (*LC32MovieNaturalSizeIMP)(id, SEL);
typedef void (*LC32MovieVoidIMP)(id, SEL);

static LC32MovieNaturalSizeIMP LC32OrigNaturalSize;
static LC32MovieVoidIMP LC32OrigPrepareToPlay;
static LC32MovieVoidIMP LC32OrigPlay;
static LC32MovieVoidIMP LC32OrigStop;

static const void *kLC32MoviePlaybackStateKey = &kLC32MoviePlaybackStateKey;

static NSUInteger LC32MovieCurrentLoadState(MPMoviePlayerController *player) {
    SEL sel = @selector(loadState);
    if(![player respondsToSelector:sel]) return 0;
    IMP imp = [player methodForSelector:sel];
    if(!imp) return 0;
    return ((NSUInteger (*)(id, SEL))imp)(player, sel);
}

static NSTimeInterval LC32MovieCurrentPlaybackTime(
        MPMoviePlayerController *player) {
    SEL sel = @selector(currentPlaybackTime);
    if(![player respondsToSelector:sel]) return 0.0;
    IMP imp = [player methodForSelector:sel];
    if(!imp) return 0.0;
    return ((NSTimeInterval (*)(id, SEL))imp)(player, sel);
}

static NSTimeInterval LC32MovieInitialPlaybackTime(
        MPMoviePlayerController *player) {
    SEL sel = @selector(initialPlaybackTime);
    if(![player respondsToSelector:sel]) return 0.0;
    IMP imp = [player methodForSelector:sel];
    if(!imp) return 0.0;
    NSTimeInterval value = ((NSTimeInterval (*)(id, SEL))imp)(player, sel);
    return (isfinite(value) && value > 0.0) ? value : 0.0;
}

@interface LC32MoviePlaybackState : NSObject {
@private
    uint64_t _generation;
    BOOL _finished;
    BOOL _readyOrPlayable;
    BOOL _watchdogFired;
    BOOL _observing;
}
- (uint64_t)beginPlaySessionForPlayer:(MPMoviePlayerController *)player;
- (uint64_t)cancelPlaySession;
- (uint64_t)currentGeneration;
- (BOOL)shouldFireForGeneration:(uint64_t)generation;
- (BOOL)markTriggeredForGeneration:(uint64_t)generation;
- (void)markReadyOrPlayable;
- (void)lc32_movieDidFinish:(NSNotification *)notification;
- (void)lc32_movieLoadStateDidChange:(NSNotification *)notification;
@end

@implementation LC32MoviePlaybackState

- (uint64_t)beginPlaySessionForPlayer:(MPMoviePlayerController *)player {
    @synchronized(self) {
        if(!_observing) {
            _observing = YES;
            NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
            [center addObserver:self
                       selector:@selector(lc32_movieDidFinish:)
                           name:MPMoviePlayerPlaybackDidFinishNotification
                         object:player];
            [center addObserver:self
                       selector:@selector(lc32_movieLoadStateDidChange:)
                           name:LC32MovieLoadStateDidChangeNotification
                         object:player];
        }
        _generation += 1;
        _finished = NO;
        _readyOrPlayable = NO;
        _watchdogFired = NO;
        return _generation;
    }
}

- (uint64_t)cancelPlaySession {
    @synchronized(self) {
        _generation += 1;
        return _generation;
    }
}

- (uint64_t)currentGeneration {
    @synchronized(self) {
        return _generation;
    }
}

- (BOOL)shouldFireForGeneration:(uint64_t)generation {
    @synchronized(self) {
        return _generation == generation &&
               !_finished &&
               !_readyOrPlayable &&
               !_watchdogFired;
    }
}

- (BOOL)markTriggeredForGeneration:(uint64_t)generation {
    @synchronized(self) {
        if(_generation != generation || _finished ||
           _readyOrPlayable || _watchdogFired) {
            return NO;
        }
        _watchdogFired = YES;
        _finished = YES;
        return YES;
    }
}

- (void)markReadyOrPlayable {
    @synchronized(self) {
        _readyOrPlayable = YES;
    }
}

- (void)lc32_movieDidFinish:(NSNotification *)notification {
    (void)notification;
    @synchronized(self) {
        _finished = YES;
    }
}

- (void)lc32_movieLoadStateDidChange:(NSNotification *)notification {
    id object = notification.object;
    if(!object) return;
    NSUInteger loadState =
        LC32MovieCurrentLoadState((MPMoviePlayerController *)object);
    if((loadState & (LC32MovieLoadStatePlayable |
                     LC32MovieLoadStatePlaythroughOK)) != 0) {
        [self markReadyOrPlayable];
    }
}

- (void)dealloc {
    if(_observing) {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
        _observing = NO;
    }
#if !__has_feature(objc_arc)
    [super dealloc];
#endif
}

@end

static LC32MoviePlaybackState *LC32GetMoviePlaybackState(
        MPMoviePlayerController *player, BOOL create) {
    @synchronized(player) {
        LC32MoviePlaybackState *state = objc_getAssociatedObject(
            player, kLC32MoviePlaybackStateKey);
        if(!state && create) {
            state = [[LC32MoviePlaybackState alloc] init];
            objc_setAssociatedObject(player, kLC32MoviePlaybackStateKey,
                state, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
            [state release];
#endif
        }
        return state;
    }
}

static void LC32InstallSwizzle(Class cls, SEL origSel, SEL swizSel,
                               IMP *outOrigIMP) {
    Method origMethod = class_getInstanceMethod(cls, origSel);
    Method swizMethod = class_getInstanceMethod(cls, swizSel);
    if(!swizMethod) return;
    IMP swizIMP = method_getImplementation(swizMethod);
    const char *swizTypes = method_getTypeEncoding(swizMethod);
    if(origMethod) {
        if(outOrigIMP) *outOrigIMP = method_getImplementation(origMethod);
        if(!class_addMethod(cls, origSel, swizIMP, swizTypes)) {
            method_setImplementation(origMethod, swizIMP);
        }
    } else {
        class_addMethod(cls, origSel, swizIMP, swizTypes);
    }
}

/*
 * iPhone OS 2.x exposed this compatibility selector before controlStyle was
 * public. The iOS 10 implementation treats mode 2 as hidden and every other
 * value as the default embedded controls, so express it through the public
 * property instead of requiring the private selector on the current host.
 */
@interface MPMoviePlayerController (LC32MovieControlMode)
- (void)setMovieControlMode:(NSInteger)mode;
- (UIColor *)backgroundColor;
- (void)setBackgroundColor:(UIColor *)color;
@end

@implementation MPMoviePlayerController (LC32MovieControlMode)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class cls = self;
        LC32InstallSwizzle(cls, @selector(naturalSize),
            @selector(lc32_naturalSize), (IMP *)&LC32OrigNaturalSize);
        LC32InstallSwizzle(cls, @selector(prepareToPlay),
            @selector(lc32_prepareToPlay), (IMP *)&LC32OrigPrepareToPlay);
        LC32InstallSwizzle(cls, @selector(play),
            @selector(lc32_play), (IMP *)&LC32OrigPlay);
        LC32InstallSwizzle(cls, @selector(stop),
            @selector(lc32_stop), (IMP *)&LC32OrigStop);
    });
}

- (UIColor *)backgroundColor {
    return self.backgroundView.backgroundColor;
}

- (void)setBackgroundColor:(UIColor *)color {
    self.backgroundView.backgroundColor = color;
}

- (BOOL)useApplicationAudioSession {
    NSNumber *preference = objc_getAssociatedObject(self, @selector(useApplicationAudioSession));
    return preference ? preference.boolValue : YES;
}

- (void)setUseApplicationAudioSession:(BOOL)useApplicationAudioSession {
    // Modern movie playback shares the application's session. Preserve the
    // removed legacy preference without changing the application's category.
    objc_setAssociatedObject(self, @selector(useApplicationAudioSession),
        @(useApplicationAudioSession), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)setMovieControlMode:(NSInteger)mode {
    self.controlStyle = mode == 2
        ? MPMovieControlStyleNone
        : MPMovieControlStyleDefault;
}

- (CGSize)lc32_naturalSize {
    CGSize size = LC32OrigNaturalSize
        ? LC32OrigNaturalSize(self, @selector(naturalSize))
        : CGSizeMake((CGFloat)0.0, (CGFloat)0.0);
    if(!(size.width > (CGFloat)0.0 && size.height > (CGFloat)0.0)) {
        return CGSizeMake((CGFloat)640.0, (CGFloat)480.0);
    }
    return size;
}

- (void)lc32_prepareToPlay {
    if(LC32OrigPrepareToPlay) {
        LC32OrigPrepareToPlay(self, @selector(prepareToPlay));
    }
}

static void LC32PostMovieWatchdogFinishBurst(
        MPMoviePlayerController *player,
        LC32MoviePlaybackState *state,
        uint64_t generation) {
    if(![state markTriggeredForGeneration:generation]) return;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center postNotificationName:LC32MovieLoadStateDidChangeNotification
                          object:player];
    if([state currentGeneration] != generation) return;
    [center postNotificationName:LC32MovieReadyForDisplayDidChangeNotification
                          object:player];
    if([state currentGeneration] != generation) return;
    [center postNotificationName:LC32MovieContentPreloadDidFinishNotification
                          object:player];
    if([state currentGeneration] != generation) return;
    [center postNotificationName:MPMoviePlayerPlaybackDidFinishNotification
                          object:player
                        userInfo:@{MPMoviePlayerPlaybackDidFinishReasonUserInfoKey:
                            @(MPMovieFinishReasonPlaybackEnded)}];
}

- (void)lc32_play {
    LC32MoviePlaybackState *state = LC32GetMoviePlaybackState(self, YES);
    const uint64_t generation = [state beginPlaySessionForPlayer:self];

    if(LC32OrigPlay) {
        LC32OrigPlay(self, @selector(play));
    }

    const NSTimeInterval rawInitialTime = LC32MovieCurrentPlaybackTime(self);
    const NSTimeInterval soughtInitialTime = LC32MovieInitialPlaybackTime(self);
    const NSTimeInterval initialTime =
        (isfinite(rawInitialTime) && rawInitialTime > 0.0)
            ? rawInitialTime : soughtInitialTime;

    if(![state shouldFireForGeneration:generation]) return;

    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            if(![state shouldFireForGeneration:generation]) return;

            NSUInteger loadState = LC32MovieCurrentLoadState(self);
            if((loadState & (LC32MovieLoadStatePlayable |
                             LC32MovieLoadStatePlaythroughOK)) != 0 ||
               self.playbackState == MPMoviePlaybackStatePlaying) {
                const NSTimeInterval currentTime =
                    LC32MovieCurrentPlaybackTime(self);
                if(isfinite(currentTime) &&
                   currentTime > initialTime + 0.05) {
                    [state markReadyOrPlayable];
                    return;
                }

                /* Playable or Playing while currentPlaybackTime has not moved
                 * past frame 0: re-check once after +1.5s (4.0s total) and
                 * finish the movie if it is still stalled. */
                dispatch_after(
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
                        if(![state shouldFireForGeneration:generation]) return;
                        const NSTimeInterval laterTime =
                            LC32MovieCurrentPlaybackTime(self);
                        if(isfinite(laterTime) &&
                           laterTime > initialTime + 0.05) {
                            [state markReadyOrPlayable];
                            return;
                        }
                        LC32PostMovieWatchdogFinishBurst(
                            self, state, generation);
                    });
                return;
            }

            LC32PostMovieWatchdogFinishBurst(self, state, generation);
        });
}

- (void)lc32_stop {
    LC32MoviePlaybackState *state = LC32GetMoviePlaybackState(self, NO);
    if(state) {
        [state cancelPlaySession];
    }

    // Current hosts discard the player on stop without finishing the legacy
    // playback session. Guests that release their movie view from the finish
    // notification otherwise leave an opaque, stopped view over their renderer.
    BOOL active = self.playbackState != MPMoviePlaybackStateStopped;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    __block BOOL finished = NO;
    id observer = active ? [center
        addObserverForName:MPMoviePlayerPlaybackDidFinishNotification
        object:self queue:nil usingBlock:^(NSNotification *notification) {
            (void)notification;
            finished = YES;
        }] : nil;

#if !__has_feature(objc_arc)
    [self retain]; // A native finish observer may release the guest's owner.
#endif
    if(LC32OrigStop) {
        LC32OrigStop(self, @selector(stop));
    } else {
        static uint64_t hostCommand __attribute__((aligned(8)));
        uint64_t command = LC32CachedHostSelector(&hostCommand, @selector(stop), NO);
        LC32InvokeHostSelector(self.host_self, command, (uint64_t)0);
    }
    if(active) {
        // Let native completion queued by stop win, and let the guest's stop
        // stack unwind before observers are allowed to dispose of its owner.
        dispatch_async(dispatch_get_main_queue(), ^{
            [center removeObserver:observer];
            if(!finished && self.playbackState == MPMoviePlaybackStateStopped) {
                [center postNotificationName:MPMoviePlayerPlaybackDidFinishNotification
                    object:self userInfo:@{MPMoviePlayerPlaybackDidFinishReasonUserInfoKey:
                        @(MPMovieFinishReasonUserExited)}];
            }
        });
    }
#if !__has_feature(objc_arc)
    [self release];
#endif
}

@end
