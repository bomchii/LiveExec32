#import <CoreMedia/CMTime.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <stdlib.h>
#include <string.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace {

const void *kSessionKey = &kSessionKey;

NSString *const kAVItemDidPlayToEndNotification = @"AVPlayerItemDidPlayToEndTimeNotification";
NSString *const kAVItemFailedToPlayToEndNotification = @"AVPlayerItemFailedToPlayToEndTimeNotification";

NSString *const kMPLoadStateDidChangeNotification = @"MPMoviePlayerLoadStateDidChangeNotification";
NSString *const kMPPlaybackStateDidChangeNotification = @"MPMoviePlayerPlaybackStateDidChangeNotification";
NSString *const kMPPlaybackDidFinishNotification = @"MPMoviePlayerPlaybackDidFinishNotification";
NSString *const kMPPlaybackDidFinishReasonKey = @"MPMoviePlayerPlaybackDidFinishReasonUserInfoKey";

using VoidMethodIMP = void (*)(id, SEL);
using DoubleMethodIMP = double (*)(id, SEL);
using IntegerMethodIMP = NSInteger (*)(id, SEL);
using UIntegerMethodIMP = NSUInteger (*)(id, SEL);
using CMTimeMethodIMP = CMTime (*)(id, SEL);
using SeekToTimeIMP = void (*)(id, SEL, CMTime);
using FactoryWithObjectIMP = id (*)(id, SEL, id);

VoidMethodIMP sOrigPlay = nullptr;
VoidMethodIMP sOrigPause = nullptr;
VoidMethodIMP sOrigStop = nullptr;
VoidMethodIMP sOrigPrepareToPlay = nullptr;
DoubleMethodIMP sOrigCurrentPlaybackTime = nullptr;
IntegerMethodIMP sOrigPlaybackState = nullptr;
UIntegerMethodIMP sOrigLoadState = nullptr;

BOOL LC32LegacyAVPlayerOverlayEnabled(void) {
    const char *disable = getenv("LC32_DISABLE_AVPLAYER_OVERLAY");
    return !(disable && disable[0] != '\0' && strcmp(disable, "0") != 0);
}

BOOL LC32LoadAVPlayerClasses(Class *outItemClass,
                             Class *outPlayerClass,
                             Class *outPlayerVCClass) {
    static dispatch_once_t onceToken;
    static Class sPlayerItemClass = Nil;
    static Class sPlayerClass = Nil;
    static Class sPlayerVCClass = Nil;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/AVKit.framework/AVKit", RTLD_LAZY);
        sPlayerItemClass = NSClassFromString(@"AVPlayerItem");
        sPlayerClass = NSClassFromString(@"AVPlayer");
        sPlayerVCClass = NSClassFromString(@"AVPlayerViewController");
    });
    if (!sPlayerItemClass || !sPlayerClass || !sPlayerVCClass) return NO;
    if (outItemClass) *outItemClass = sPlayerItemClass;
    if (outPlayerClass) *outPlayerClass = sPlayerClass;
    if (outPlayerVCClass) *outPlayerVCClass = sPlayerVCClass;
    return YES;
}

void LC32RunOnMainThread(dispatch_block_t block) {
    if (!block) return;
    if (NSThread.isMainThread) {
        block();
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

UIWindowScene *LC32FindTargetWindowScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app) return nil;
    UIWindowScene *fallbackScene = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (!fallbackScene) fallbackScene = windowScene;
        if (windowScene.activationState == UISceneActivationStateForegroundActive) {
            return windowScene;
        }
    }
    return fallbackScene;
}

UIWindow *LC32FindCurrentKeyWindow(UIWindowScene *scene) {
    NSArray<UIWindow *> *windows = scene ? scene.windows : UIApplication.sharedApplication.windows;
    for (UIWindow *window in windows) {
        if (window.isKeyWindow && !window.hidden) return window;
    }
    return nil;
}

IMP LC32ReplaceNullaryMethod(Class cls, const char *selectorName,
                             const char *expectedReturnType,
                             IMP replacement) {
    if (!cls || !selectorName || !expectedReturnType || !replacement) return nullptr;
    SEL selector = sel_registerName(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 2) return nullptr;
    char returnType[16] = {};
    method_getReturnType(method, returnType, sizeof(returnType));
    if (strcmp(returnType, expectedReturnType) != 0) return nullptr;
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    return original;
}

} // namespace

@interface LC32MovieOverlayWindow : UIWindow
@property(nonatomic, assign) BOOL passThroughTouches;
@property(nonatomic, weak) UIButton *closeButton;
@end

@implementation LC32MovieOverlayWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.passThroughTouches) {
        UIButton *closeButton = self.closeButton;
        if (closeButton && !closeButton.hidden && closeButton.userInteractionEnabled) {
            CGPoint localPoint = [self convertPoint:point toView:closeButton];
            if (CGRectContainsPoint(closeButton.bounds, localPoint)) {
                return closeButton;
            }
        }
        return nil;
    }
    return [super hitTest:point withEvent:event];
}

@end

@interface LC32AVPlayerOverlaySession : NSObject
@property(nonatomic, weak) id moviePlayer;
@property(nonatomic, strong) NSURL *contentURL;
@property(nonatomic, strong) id playerItem;
@property(atomic, strong) id player;
@property(nonatomic, strong) UIViewController *playerViewController;
@property(nonatomic, strong) LC32MovieOverlayWindow *overlayWindow;
@property(nonatomic, weak) UIWindow *previousKeyWindow;
@property(nonatomic, strong) UIButton *closeButton;
@property(atomic, assign, getter=isPaused) BOOL paused;
@property(atomic, assign, getter=isFinished) BOOL finished;

- (instancetype)initWithMoviePlayer:(id)moviePlayer contentURL:(NSURL *)contentURL;
- (void)startWithItemClass:(Class)itemClass
               playerClass:(Class)playerClass
             playerVCClass:(Class)playerVCClass;
- (void)pause;
- (void)finishWithReason:(NSInteger)reason postNotification:(BOOL)postNotification;
@end

@implementation LC32AVPlayerOverlaySession

- (instancetype)initWithMoviePlayer:(id)moviePlayer contentURL:(NSURL *)contentURL {
    self = [super init];
    if (self) {
        _moviePlayer = moviePlayer;
        _contentURL = contentURL;
    }
    return self;
}

- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    LC32MovieOverlayWindow *window = _overlayWindow;
    id player = _player;
    UIViewController *playerVC = _playerViewController;
    UIButton *closeButton = _closeButton;
    if (window || player || playerVC || closeButton) {
        dispatch_block_t cleanup = ^{
            if (closeButton) {
                [closeButton removeTarget:nil
                                   action:NULL
                         forControlEvents:UIControlEventAllEvents];
                [closeButton removeFromSuperview];
            }
            if (player) {
                SEL pauseSel = @selector(pause);
                if ([player respondsToSelector:pauseSel]) {
                    ((VoidMethodIMP)objc_msgSend)(player, pauseSel);
                }
            }
            if (playerVC) {
                @try {
                    [playerVC setValue:nil forKey:@"player"];
                } @catch (NSException *) {
                }
            }
            if (window) {
                window.closeButton = nil;
                window.hidden = YES;
                window.rootViewController = nil;
            }
        };
        if (NSThread.isMainThread) {
            cleanup();
        } else {
            dispatch_async(dispatch_get_main_queue(), cleanup);
        }
    }
}

- (void)startWithItemClass:(Class)itemClass
               playerClass:(Class)playerClass
             playerVCClass:(Class)playerVCClass {
    LC32RunOnMainThread(^{
        if (self.isFinished) return;
        id moviePlayer = self.moviePlayer;
        if (!moviePlayer || !self.contentURL) {
            [self finishWithReason:1 postNotification:NO];
            return;
        }

        SEL itemFactorySel = @selector(playerItemWithURL:);
        SEL playerFactorySel = @selector(playerWithPlayerItem:);
        if (![itemClass respondsToSelector:itemFactorySel] ||
                ![playerClass respondsToSelector:playerFactorySel]) {
            [self finishWithReason:1 postNotification:YES];
            return;
        }

        id playerItem = ((FactoryWithObjectIMP)objc_msgSend)(
            itemClass, itemFactorySel, self.contentURL);
        if (!playerItem) {
            [self finishWithReason:1 postNotification:YES];
            return;
        }

        id player = ((FactoryWithObjectIMP)objc_msgSend)(
            playerClass, playerFactorySel, playerItem);
        if (!player) {
            [self finishWithReason:1 postNotification:YES];
            return;
        }

        UIViewController *playerVC = [[playerVCClass alloc] init];
        if (![playerVC isKindOfClass:UIViewController.class]) {
            [self finishWithReason:1 postNotification:YES];
            return;
        }

        @try {
            [playerVC setValue:player forKey:@"player"];
        } @catch (NSException *) {
            [self finishWithReason:1 postNotification:YES];
            return;
        }

        NSInteger controlStyle = 1;
        @try {
            id value = [moviePlayer valueForKey:@"controlStyle"];
            if ([value respondsToSelector:@selector(integerValue)]) {
                controlStyle = [value integerValue];
            }
        } @catch (NSException *) {
            controlStyle = 1;
        }
        BOOL showControls = (controlStyle != 0);
        @try {
            [playerVC setValue:@(showControls) forKey:@"showsPlaybackControls"];
        } @catch (NSException *) {
        }

        UIWindowScene *targetScene = LC32FindTargetWindowScene();
        UIWindow *currentKeyWindow = LC32FindCurrentKeyWindow(targetScene);
        self.previousKeyWindow = showControls ? currentKeyWindow : nil;

        LC32MovieOverlayWindow *overlayWindow = targetScene
            ? [[LC32MovieOverlayWindow alloc] initWithWindowScene:targetScene]
            : [[LC32MovieOverlayWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        overlayWindow.windowLevel = UIWindowLevelNormal + 1.0;
        overlayWindow.backgroundColor = UIColor.blackColor;
        overlayWindow.passThroughTouches = !showControls;
        overlayWindow.rootViewController = playerVC;

        UIButton *closeButton = nil;
        if (!showControls) {
            UIEdgeInsets safeInsets = overlayWindow.safeAreaInsets;
            if (safeInsets.top <= 0.0 && safeInsets.right <= 0.0 && currentKeyWindow) {
                safeInsets = currentKeyWindow.safeAreaInsets;
            }
            const CGFloat kCloseButtonSize = 44.0;
            CGFloat topMargin = safeInsets.top > 0.0 ? safeInsets.top + 8.0 : 16.0;
            CGFloat rightMargin = safeInsets.right > 0.0 ? safeInsets.right + 8.0 : 16.0;
            CGFloat x = CGRectGetWidth(overlayWindow.bounds) - kCloseButtonSize - rightMargin;
            if (x < 0.0) x = 0.0;

            closeButton = [UIButton buttonWithType:UIButtonTypeCustom];
            closeButton.frame = CGRectMake(x, topMargin, kCloseButtonSize, kCloseButtonSize);
            closeButton.autoresizingMask =
                UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;
            closeButton.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.55];
            closeButton.layer.cornerRadius = 22.0;
            closeButton.clipsToBounds = YES;
            closeButton.titleLabel.font =
                [UIFont systemFontOfSize:20.0 weight:UIFontWeightSemibold];
            [closeButton setTitle:@"\u2715" forState:UIControlStateNormal];
            [closeButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            closeButton.accessibilityLabel = @"Close";
            [closeButton addTarget:self
                            action:@selector(handleCloseButtonTap:)
                  forControlEvents:UIControlEventTouchUpInside];
            [overlayWindow addSubview:closeButton];
            [overlayWindow bringSubviewToFront:closeButton];
            overlayWindow.closeButton = closeButton;
        }

        self.playerItem = playerItem;
        self.player = player;
        self.playerViewController = playerVC;
        self.overlayWindow = overlayWindow;
        self.closeButton = closeButton;
        self.paused = NO;

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self
                   selector:@selector(handlePlayerItemDidFinish:)
                       name:kAVItemDidPlayToEndNotification
                     object:playerItem];
        [center addObserver:self
                   selector:@selector(handlePlayerItemDidFail:)
                       name:kAVItemFailedToPlayToEndNotification
                     object:playerItem];

        if (showControls) {
            [overlayWindow makeKeyAndVisible];
        } else {
            overlayWindow.hidden = NO;
            if (closeButton) {
                [overlayWindow bringSubviewToFront:closeButton];
            }
        }

        SEL playSel = @selector(play);
        if ([player respondsToSelector:playSel]) {
            ((VoidMethodIMP)objc_msgSend)(player, playSel);
        }

        [center postNotificationName:kMPLoadStateDidChangeNotification object:moviePlayer];
        [center postNotificationName:kMPPlaybackStateDidChangeNotification object:moviePlayer];
    });
}

- (void)pause {
    if (self.isFinished) return;
    self.paused = YES;
    LC32RunOnMainThread(^{
        if (self.isFinished) return;
        id player = self.player;
        SEL pauseSel = @selector(pause);
        if (player && [player respondsToSelector:pauseSel]) {
            ((VoidMethodIMP)objc_msgSend)(player, pauseSel);
        }
    });
}

- (void)handlePlayerItemDidFinish:(NSNotification *)notification {
    LC32RunOnMainThread(^{
        if (self.isFinished) return;
        id currentItem = self.playerItem;
        if (!currentItem || (notification.object && notification.object != currentItem)) {
            return;
        }

        NSInteger repeatMode = 0;
        id moviePlayer = self.moviePlayer;
        if (moviePlayer) {
            @try {
                id value = [moviePlayer valueForKey:@"repeatMode"];
                if ([value respondsToSelector:@selector(integerValue)]) {
                    repeatMode = [value integerValue];
                }
            } @catch (NSException *) {
                repeatMode = 0;
            }
        }

        if (repeatMode == 1) { // MPMovieRepeatModeOne
            id player = self.player;
            if (player) {
                SEL seekSel = @selector(seekToTime:);
                if ([player respondsToSelector:seekSel]) {
                    ((SeekToTimeIMP)objc_msgSend)(player, seekSel, CMTimeMake(0, 1));
                }
                self.paused = NO;
                SEL playSel = @selector(play);
                if ([player respondsToSelector:playSel]) {
                    ((VoidMethodIMP)objc_msgSend)(player, playSel);
                }
                return;
            }
        }

        [self finishWithReason:0 postNotification:YES];
    });
}

- (void)handlePlayerItemDidFail:(NSNotification *)notification {
    (void)notification;
    [self finishWithReason:1 postNotification:YES];
}

- (void)handleCloseButtonTap:(UIButton *)sender {
    (void)sender;
    [self finishWithReason:2 postNotification:YES];
}

- (void)finishWithReason:(NSInteger)reason postNotification:(BOOL)postNotification {
    LC32RunOnMainThread(^{
        if (self.isFinished) return;
        self.finished = YES;

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self name:kAVItemDidPlayToEndNotification object:nil];
        [center removeObserver:self name:kAVItemFailedToPlayToEndNotification object:nil];

        id player = self.player;
        if (player) {
            SEL pauseSel = @selector(pause);
            if ([player respondsToSelector:pauseSel]) {
                ((VoidMethodIMP)objc_msgSend)(player, pauseSel);
            }
        }

        UIViewController *playerVC = self.playerViewController;
        if (playerVC) {
            @try {
                [playerVC setValue:nil forKey:@"player"];
            } @catch (NSException *) {
            }
        }

        LC32MovieOverlayWindow *overlayWindow = self.overlayWindow;
        UIButton *closeButton = self.closeButton;
        UIWindow *previousKeyWindow = self.previousKeyWindow;
        BOOL wasKeyWindow = overlayWindow.isKeyWindow;
        if (closeButton) {
            [closeButton removeTarget:self
                               action:NULL
                     forControlEvents:UIControlEventAllEvents];
            [closeButton removeFromSuperview];
        }
        if (overlayWindow) {
            overlayWindow.closeButton = nil;
            overlayWindow.hidden = YES;
            overlayWindow.rootViewController = nil;
        }
        if (wasKeyWindow && previousKeyWindow && previousKeyWindow != overlayWindow &&
                !previousKeyWindow.hidden) {
            [previousKeyWindow makeKeyWindow];
        }

        self.closeButton = nil;
        self.overlayWindow = nil;
        self.previousKeyWindow = nil;
        self.playerViewController = nil;
        self.player = nil;
        self.playerItem = nil;

        id moviePlayer = self.moviePlayer;
        if (moviePlayer) {
            @synchronized(moviePlayer) {
                id current = objc_getAssociatedObject(moviePlayer, kSessionKey);
                if (current == self) {
                    objc_setAssociatedObject(moviePlayer, kSessionKey, nil,
                        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                }
            }
            if (postNotification) {
                [center postNotificationName:kMPPlaybackDidFinishNotification
                                      object:moviePlayer
                                    userInfo:@{kMPPlaybackDidFinishReasonKey: @(reason)}];
            }
        }
    });
}

@end

namespace {

LC32AVPlayerOverlaySession *LC32ActiveSession(id moviePlayer) {
    if (!moviePlayer) return nil;
    @synchronized(moviePlayer) {
        LC32AVPlayerOverlaySession *session =
            objc_getAssociatedObject(moviePlayer, kSessionKey);
        return (session && !session.isFinished) ? session : nil;
    }
}

void LC32MoviePlayerPlay(id self, SEL _cmd) {
    NSURL *contentURL = nil;
    @try {
        id value = [self valueForKey:@"contentURL"];
        if ([value isKindOfClass:NSURL.class]) {
            contentURL = (NSURL *)value;
        }
    } @catch (NSException *) {
        contentURL = nil;
    }

    Class itemClass = Nil;
    Class playerClass = Nil;
    Class playerVCClass = Nil;
    if (!contentURL || !LC32LoadAVPlayerClasses(&itemClass, &playerClass, &playerVCClass)) {
        if (sOrigPlay) sOrigPlay(self, _cmd);
        return;
    }

    LC32AVPlayerOverlaySession *newSession =
        [[LC32AVPlayerOverlaySession alloc] initWithMoviePlayer:self contentURL:contentURL];
    LC32AVPlayerOverlaySession *previousSession = nil;
    @synchronized(self) {
        previousSession = objc_getAssociatedObject(self, kSessionKey);
        objc_setAssociatedObject(self, kSessionKey, newSession,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (previousSession) {
        [previousSession finishWithReason:2 postNotification:NO];
    }

    [newSession startWithItemClass:itemClass playerClass:playerClass playerVCClass:playerVCClass];
}

void LC32MoviePlayerPause(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        [session pause];
        return;
    }
    if (sOrigPause) sOrigPause(self, _cmd);
}

void LC32MoviePlayerStop(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        [session finishWithReason:2 postNotification:YES];
    }
    if (sOrigStop) sOrigStop(self, _cmd);
}

void LC32MoviePlayerPrepareToPlay(id self, SEL _cmd) {
    if (sOrigPrepareToPlay) sOrigPrepareToPlay(self, _cmd);
}

NSTimeInterval LC32MoviePlayerCurrentPlaybackTime(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        id player = session.player;
        if (!player) return 0.0;
        SEL currentTimeSel = @selector(currentTime);
        if (![player respondsToSelector:currentTimeSel]) return 0.0;
        CMTime time = ((CMTimeMethodIMP)objc_msgSend)(player, currentTimeSel);
        return CMTIME_IS_NUMERIC(time) ? CMTimeGetSeconds(time) : 0.0;
    }
    return sOrigCurrentPlaybackTime ? sOrigCurrentPlaybackTime(self, _cmd) : 0.0;
}

NSInteger LC32MoviePlayerPlaybackState(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        return session.isPaused ? 2 : 1; // MPMoviePlaybackStatePaused : Playing
    }
    return sOrigPlaybackState ? sOrigPlaybackState(self, _cmd) : 0;
}

NSUInteger LC32MoviePlayerLoadState(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        return 3; // MPMovieLoadStatePlayable | MPMovieLoadStatePlaythroughOK
    }
    return sOrigLoadState ? sOrigLoadState(self, _cmd) : 0;
}

} // namespace

@interface LC32LegacyMoviePlayerHooks : NSObject
@end

@implementation LC32LegacyMoviePlayerHooks

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        if (!LC32LegacyAVPlayerOverlayEnabled()) return;
        Class mpClass = NSClassFromString(@"MPMoviePlayerController");
        if (!mpClass) return;
        sOrigPlay = (VoidMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "play", @encode(void), (IMP)LC32MoviePlayerPlay);
        sOrigPause = (VoidMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "pause", @encode(void), (IMP)LC32MoviePlayerPause);
        sOrigStop = (VoidMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "stop", @encode(void), (IMP)LC32MoviePlayerStop);
        sOrigPrepareToPlay = (VoidMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "prepareToPlay", @encode(void), (IMP)LC32MoviePlayerPrepareToPlay);
        sOrigCurrentPlaybackTime = (DoubleMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "currentPlaybackTime", @encode(double),
            (IMP)LC32MoviePlayerCurrentPlaybackTime);
        sOrigPlaybackState = (IntegerMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "playbackState", @encode(NSInteger),
            (IMP)LC32MoviePlayerPlaybackState);
        sOrigLoadState = (UIntegerMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "loadState", @encode(NSUInteger),
            (IMP)LC32MoviePlayerLoadState);
    });
}

@end

#pragma clang diagnostic pop
