#import <CoreMedia/CMTime.h>
#import <CoreMedia/CMTimeRange.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace {

const void *kSessionKey = &kSessionKey;
const void *kPreparedKey = &kPreparedKey;
const void *kPresentedMoviePlayerKey = &kPresentedMoviePlayerKey;
const void *kFallbackVolumeKey = &kFallbackVolumeKey;
void *kPlayerItemStatusContext = &kPlayerItemStatusContext;

NSString *const kAVItemDidPlayToEndNotification = @"AVPlayerItemDidPlayToEndTimeNotification";
NSString *const kAVItemFailedToPlayToEndNotification = @"AVPlayerItemFailedToPlayToEndTimeNotification";
NSString *const kAVItemPlaybackStalledNotification = @"AVPlayerItemPlaybackStalledNotification";

NSString *const kMPLoadStateDidChangeNotification = @"MPMoviePlayerLoadStateDidChangeNotification";
NSString *const kMPPlaybackStateDidChangeNotification = @"MPMoviePlayerPlaybackStateDidChangeNotification";
NSString *const kMPPlaybackDidFinishNotification = @"MPMoviePlayerPlaybackDidFinishNotification";
NSString *const kMPPlaybackDidFinishReasonKey = @"MPMoviePlayerPlaybackDidFinishReasonUserInfoKey";
NSString *const kMPThumbnailRequestDidFinishNotification =
    @"MPMoviePlayerThumbnailImageRequestDidFinishNotification";
NSString *const kMPThumbnailImageKey = @"MPMoviePlayerThumbnailImageKey";
NSString *const kMPThumbnailTimeKey = @"MPMoviePlayerThumbnailTimeKey";
NSString *const kMPThumbnailErrorKey = @"MPMoviePlayerThumbnailErrorKey";

using VoidMethodIMP = void (*)(id, SEL);
using DoubleMethodIMP = double (*)(id, SEL);
using SetDoubleMethodIMP = void (*)(id, SEL, double);
using FloatMethodIMP = float (*)(id, SEL);
using SetFloatMethodIMP = void (*)(id, SEL, float);
using BoolMethodIMP = BOOL (*)(id, SEL);
using IntegerMethodIMP = NSInteger (*)(id, SEL);
using UIntegerMethodIMP = NSUInteger (*)(id, SEL);
using ObjectMethodIMP = id (*)(id, SEL);
using SetObjectMethodIMP = void (*)(id, SEL, id);
using CMTimeMethodIMP = CMTime (*)(id, SEL);
using SeekToTimeIMP = void (*)(id, SEL, CMTime);
using FactoryWithObjectIMP = id (*)(id, SEL, id);
using FactoryWithURLOptionsIMP = id (*)(id, SEL, NSURL *, NSDictionary *);
using CopyCGImageAtTimeIMP = CGImageRef (*)(id, SEL, CMTime, CMTime *, NSError **);
using LoadValuesAsyncIMP = void (*)(id, SEL, NSArray *, void (^)(void));
using ThumbnailAtTimeIMP = id (*)(id, SEL, NSTimeInterval, NSInteger);
using RequestThumbnailsIMP = void (*)(id, SEL, NSArray *, NSInteger);

VoidMethodIMP sOrigPlay = nullptr;
VoidMethodIMP sOrigPause = nullptr;
VoidMethodIMP sOrigStop = nullptr;
VoidMethodIMP sOrigPrepareToPlay = nullptr;
DoubleMethodIMP sOrigCurrentPlaybackTime = nullptr;
SetDoubleMethodIMP sOrigSetCurrentPlaybackTime = nullptr;
DoubleMethodIMP sOrigDuration = nullptr;
DoubleMethodIMP sOrigPlayableDuration = nullptr;
BoolMethodIMP sOrigIsPreparedToPlay = nullptr;
IntegerMethodIMP sOrigPlaybackState = nullptr;
UIntegerMethodIMP sOrigLoadState = nullptr;
ThumbnailAtTimeIMP sOrigThumbnailImageAtTime = nullptr;
RequestThumbnailsIMP sOrigRequestThumbnailImagesAtTimes = nullptr;
LoadValuesAsyncIMP sOrigAVAssetTrackLoadValues = nullptr;
SetObjectMethodIMP sOrigPresentMoviePlayerVC = nullptr;
VoidMethodIMP sOrigDismissMoviePlayerVC = nullptr;
ObjectMethodIMP sOrigMediaQueryItems = nullptr;
ObjectMethodIMP sOrigMediaQueryCollections = nullptr;
ObjectMethodIMP sOrigIPodMusicPlayer = nullptr;
FloatMethodIMP sOrigMusicPlayerVolume = nullptr;
SetFloatMethodIMP sOrigSetMusicPlayerVolume = nullptr;

NSSet<NSString *> *LC32ValidAVAssetTrackKeys(void) {
    static NSSet<NSString *> *sValidKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sValidKeys = [NSSet setWithArray:@[
            @"preferredTransform",
            @"playable",
            @"naturalSize",
            @"nominalFrameRate",
            @"timeRange",
            @"formatDescriptions",
            @"tracks",
            @"duration",
        ]];
    });
    return sValidKeys;
}

void LC32AVAssetTrackLoadValuesAsynchronously(id self, SEL _cmd,
                                               NSArray *keys,
                                               void (^handler)(void)) {
    NSMutableArray<NSString *> *sanitized = [NSMutableArray array];
    NSSet<NSString *> *validKeys = LC32ValidAVAssetTrackKeys();
    NSString *const kLegacyPrefix = @"currentVideoTrack.";
    if ([keys isKindOfClass:NSArray.class]) {
        for (id item in keys) {
            if (![item isKindOfClass:NSString.class]) continue;
            NSString *key = (NSString *)item;
            if ([key hasPrefix:kLegacyPrefix]) {
                key = [key substringFromIndex:kLegacyPrefix.length];
            }
            if ([validKeys containsObject:key] && ![sanitized containsObject:key]) {
                [sanitized addObject:key];
            }
        }
    }
    if (sanitized.count == 0 || !sOrigAVAssetTrackLoadValues) {
        if (handler) handler();
        return;
    }
    @try {
        sOrigAVAssetTrackLoadValues(self, _cmd, sanitized, handler);
    } @catch (NSException *) {
        if (handler) handler();
    }
}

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

IMP LC32ReplaceUnaryMethod(Class cls, const char *selectorName,
                           const char *expectedReturnType,
                           const char *expectedArgType,
                           IMP replacement) {
    if (!cls || !selectorName || !expectedReturnType || !expectedArgType || !replacement) {
        return nullptr;
    }
    SEL selector = sel_registerName(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method || method_getNumberOfArguments(method) != 3) return nullptr;
    char returnType[16] = {};
    char argType[16] = {};
    method_getReturnType(method, returnType, sizeof(returnType));
    method_getArgumentType(method, 2, argType, sizeof(argType));
    if (strcmp(returnType, expectedReturnType) != 0 ||
        strcmp(argType, expectedArgType) != 0) {
        return nullptr;
    }
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method));
    return original;
}

IMP LC32AddOrReplaceMethod(Class cls, const char *selectorName,
                           const char *typeEncoding,
                           IMP replacement) {
    if (!cls || !selectorName || !typeEncoding || !replacement) return nullptr;
    SEL selector = sel_registerName(selectorName);
    Method method = class_getInstanceMethod(cls, selector);
    IMP original = method ? method_getImplementation(method) : nullptr;
    class_replaceMethod(cls, selector, replacement,
        method ? method_getTypeEncoding(method) : typeEncoding);
    return original;
}

BOOL LC32HasMediaLibraryAuthorization(void) {
    id description = [NSBundle.mainBundle
        objectForInfoDictionaryKey:@"NSAppleMusicUsageDescription"];
    if (![description isKindOfClass:NSString.class] ||
        [(NSString *)description length] == 0) {
        return NO;
    }
    Class mediaLibraryClass = NSClassFromString(@"MPMediaLibrary");
    SEL authSel = @selector(authorizationStatus);
    if (!mediaLibraryClass || ![mediaLibraryClass respondsToSelector:authSel]) {
        return NO;
    }
    NSInteger status = ((IntegerMethodIMP)objc_msgSend)(mediaLibraryClass, authSel);
    return status == 3; // MPMediaLibraryAuthorizationStatusAuthorized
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
@property(nonatomic, strong) id endTimeObserver;
@property(nonatomic, strong) UIViewController *playerViewController;
@property(nonatomic, strong) UIView *embeddedContainerView;
@property(nonatomic, strong) LC32MovieOverlayWindow *overlayWindow;
@property(nonatomic, weak) UIWindow *previousKeyWindow;
@property(nonatomic, strong) UIButton *closeButton;
@property(atomic, assign, getter=isPaused) BOOL paused;
@property(atomic, assign, getter=isFinished) BOOL finished;
@property(atomic, assign) BOOL observingStatus;
@property(atomic, assign) BOOL stallWatchdogArmed;
@property(atomic, assign) NSUInteger stallGeneration;

- (instancetype)initWithMoviePlayer:(id)moviePlayer contentURL:(NSURL *)contentURL;
- (void)startWithItemClass:(Class)itemClass
               playerClass:(Class)playerClass
             playerVCClass:(Class)playerVCClass;
- (void)pause;
- (void)stopObservingPlayerItemStatus;
- (void)finishWithReason:(NSInteger)reason postNotification:(BOOL)postNotification;
@end

@interface LC32MovieEmbeddedHostView : UIView
@property(nonatomic, weak) LC32AVPlayerOverlaySession *session;
@end

@implementation LC32MovieEmbeddedHostView
- (void)willMoveToSuperview:(UIView *)newSuperview {
    [super willMoveToSuperview:newSuperview];
    if (!newSuperview && self.superview) {
        LC32AVPlayerOverlaySession *session = self.session;
        if (session && !session.isFinished) {
            [session finishWithReason:2 postNotification:YES];
        }
    }
}
@end

static NSString *LC32VideoGravityForScalingMode(NSInteger scalingMode) {
    switch (scalingMode) {
        case 0: // MPMovieScalingModeNone
        case 1: // MPMovieScalingModeAspectFit
            return @"AVLayerVideoGravityResizeAspect";
        case 2: // MPMovieScalingModeAspectFill
            return @"AVLayerVideoGravityResizeAspectFill";
        case 3: // MPMovieScalingModeFill
            return @"AVLayerVideoGravityResize";
        default:
            return @"AVLayerVideoGravityResizeAspect";
    }
}

@implementation LC32AVPlayerOverlaySession

- (instancetype)initWithMoviePlayer:(id)moviePlayer contentURL:(NSURL *)contentURL {
    self = [super init];
    if (self) {
        _moviePlayer = moviePlayer;
        _contentURL = contentURL;
    }
    return self;
}

- (void)stopObservingPlayerItemStatus {
    id playerItem = _playerItem;
    if (self.observingStatus && playerItem) {
        self.observingStatus = NO;
        @try {
            [playerItem removeObserver:self
                            forKeyPath:@"status"
                               context:kPlayerItemStatusContext];
        } @catch (NSException *) {
        }
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath
                      ofObject:(id)object
                        change:(NSDictionary<NSKeyValueChangeKey, id> *)change
                       context:(void *)context {
    if (context != kPlayerItemStatusContext) {
        [super observeValueForKeyPath:keyPath
                             ofObject:object
                               change:change
                              context:context];
        return;
    }
    if (self.isFinished) return;
    NSInteger status = 0;
    id newValue = change[NSKeyValueChangeNewKey];
    if ([newValue respondsToSelector:@selector(integerValue)]) {
        status = [newValue integerValue];
    } else if (object) {
        @try {
            id value = [object valueForKey:@"status"];
            if ([value respondsToSelector:@selector(integerValue)]) {
                status = [value integerValue];
            }
        } @catch (NSException *) {
            status = 0;
        }
    }
    if (status == 2) { // AVPlayerItemStatusFailed
        [self finishWithReason:1 postNotification:YES];
    }
}

- (void)dealloc {
    [self stopObservingPlayerItemStatus];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    LC32MovieOverlayWindow *window = _overlayWindow;
    UIView *embeddedContainer = _embeddedContainerView;
    id player = _player;
    id endTimeObserver = _endTimeObserver;
    UIViewController *playerVC = _playerViewController;
    UIButton *closeButton = _closeButton;
    if (window || embeddedContainer || player || endTimeObserver || playerVC || closeButton) {
        dispatch_block_t cleanup = ^{
            if (closeButton) {
                [closeButton removeTarget:nil
                                   action:NULL
                         forControlEvents:UIControlEventAllEvents];
                [closeButton removeFromSuperview];
            }
            if (player && endTimeObserver) {
                SEL removeObsSel = @selector(removeTimeObserver:);
                if ([player respondsToSelector:removeObsSel]) {
                    ((SetObjectMethodIMP)objc_msgSend)(player, removeObsSel, endTimeObserver);
                }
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
                [playerVC.view removeFromSuperview];
            }
            if (embeddedContainer) {
                if ([embeddedContainer isKindOfClass:LC32MovieEmbeddedHostView.class]) {
                    ((LC32MovieEmbeddedHostView *)embeddedContainer).session = nil;
                }
                [embeddedContainer removeFromSuperview];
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

        if (self.contentURL.isFileURL) {
            NSString *path = self.contentURL.path;
            if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self finishWithReason:1 postNotification:YES];
                });
                return;
            }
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
        NSInteger scalingMode = 1;
        @try {
            id value = [moviePlayer valueForKey:@"scalingMode"];
            if ([value respondsToSelector:@selector(integerValue)]) {
                scalingMode = [value integerValue];
            }
        } @catch (NSException *) {
            scalingMode = 1;
        }
        @try {
            [playerVC setValue:LC32VideoGravityForScalingMode(scalingMode)
                        forKey:@"videoGravity"];
        } @catch (NSException *) {
        }
        if (!showControls) {
            playerVC.view.userInteractionEnabled = NO;
        }

        UIView *embeddedTargetView = nil;
        BOOL isFullscreen = NO;
        @try {
            id fsVal = [moviePlayer valueForKey:@"fullscreen"];
            if ([fsVal respondsToSelector:@selector(boolValue)]) {
                isFullscreen = [fsVal boolValue];
            }
        } @catch (NSException *) {
            isFullscreen = NO;
        }
        if (!isFullscreen) {
            @try {
                id mv = [moviePlayer valueForKey:@"view"];
                if ([mv isKindOfClass:UIView.class] && [(UIView *)mv superview]) {
                    embeddedTargetView = (UIView *)mv;
                }
            } @catch (NSException *) {
                embeddedTargetView = nil;
            }
        }

        LC32MovieOverlayWindow *overlayWindow = nil;
        UIButton *closeButton = nil;
        UIWindow *currentKeyWindow = nil;
        LC32MovieEmbeddedHostView *embeddedContainer = nil;

        if (embeddedTargetView) {
            embeddedContainer = [[LC32MovieEmbeddedHostView alloc]
                initWithFrame:embeddedTargetView.bounds];
            embeddedContainer.autoresizingMask =
                UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            embeddedContainer.backgroundColor = UIColor.blackColor;
            embeddedContainer.session = self;
            playerVC.view.frame = embeddedContainer.bounds;
            playerVC.view.autoresizingMask =
                UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            [embeddedContainer addSubview:playerVC.view];
            [embeddedTargetView addSubview:embeddedContainer];
        } else {
            UIWindowScene *targetScene = LC32FindTargetWindowScene();
            currentKeyWindow = LC32FindCurrentKeyWindow(targetScene);
            self.previousKeyWindow = showControls ? currentKeyWindow : nil;

            overlayWindow = targetScene
                ? [[LC32MovieOverlayWindow alloc] initWithWindowScene:targetScene]
                : [[LC32MovieOverlayWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            overlayWindow.windowLevel = UIWindowLevelNormal + 1.0;
            overlayWindow.backgroundColor = UIColor.blackColor;
            overlayWindow.passThroughTouches = !showControls;
            overlayWindow.rootViewController = playerVC;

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
        }

        self.playerItem = playerItem;
        self.player = player;
        self.playerViewController = playerVC;
        self.embeddedContainerView = embeddedContainer;
        self.overlayWindow = overlayWindow;
        self.closeButton = closeButton;
        self.paused = NO;

        // Fast-fail immediately if AVPlayerItem is already failed before KVO.
        NSInteger initialItemStatus = 0;
        @try {
            id statusVal = [playerItem valueForKey:@"status"];
            if ([statusVal respondsToSelector:@selector(integerValue)]) {
                initialItemStatus = [statusVal integerValue];
            }
            if (initialItemStatus == 2 || [playerItem valueForKey:@"error"] != nil) {
                [self finishWithReason:1 postNotification:YES];
                return;
            }
        } @catch (NSException *) {
        }

        @try {
            [playerItem addObserver:self
                         forKeyPath:@"status"
                            options:NSKeyValueObservingOptionInitial | NSKeyValueObservingOptionNew
                            context:kPlayerItemStatusContext];
            self.observingStatus = YES;
        } @catch (NSException *) {
            self.observingStatus = NO;
        }
        if (self.isFinished) return;

        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self
                   selector:@selector(handlePlayerItemDidFinish:)
                       name:kAVItemDidPlayToEndNotification
                     object:playerItem];
        [center addObserver:self
                   selector:@selector(handlePlayerItemDidFail:)
                       name:kAVItemFailedToPlayToEndNotification
                     object:playerItem];
        [center addObserver:self
                   selector:@selector(handlePlayerItemPlaybackStalled:)
                       name:kAVItemPlaybackStalledNotification
                     object:playerItem];

        // Watchdog for failed/stalled AVPlayerItems that never transition out
        // of AVPlayerItemStatusUnknown (e.g. unsupported legacy codecs).
        __weak LC32AVPlayerOverlaySession *weakSelf = self;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                LC32AVPlayerOverlaySession *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.isFinished || strongSelf.isPaused) return;
                id item = strongSelf.playerItem;
                if (!item) return;
                NSInteger status = 0;
                @try {
                    id val = [item valueForKey:@"status"];
                    if ([val respondsToSelector:@selector(integerValue)]) {
                        status = [val integerValue];
                    }
                } @catch (NSException *) {
                    status = 2;
                }
                if (status != 1) { // Not AVPlayerItemStatusReadyToPlay
                    [strongSelf finishWithReason:1 postNotification:YES];
                }
            });

        if (overlayWindow) {
            if (showControls) {
                [overlayWindow makeKeyAndVisible];
            } else {
                overlayWindow.hidden = NO;
                if (closeButton) {
                    [overlayWindow bringSubviewToFront:closeButton];
                }
            }
        }

        double initialPlaybackTime = 0.0;
        @try {
            id value = [moviePlayer valueForKey:@"initialPlaybackTime"];
            if ([value respondsToSelector:@selector(doubleValue)]) {
                initialPlaybackTime = [value doubleValue];
            }
        } @catch (NSException *) {
            initialPlaybackTime = 0.0;
        }
        if (isfinite(initialPlaybackTime) && initialPlaybackTime > 0.0) {
            SEL seekSel = @selector(seekToTime:);
            if ([player respondsToSelector:seekSel]) {
                ((SeekToTimeIMP)objc_msgSend)(
                    player, seekSel, CMTimeMakeWithSeconds(initialPlaybackTime, 600));
            }
        }

        double endPlaybackTime = -1.0;
        @try {
            id value = [moviePlayer valueForKey:@"endPlaybackTime"];
            if ([value respondsToSelector:@selector(doubleValue)]) {
                endPlaybackTime = [value doubleValue];
            }
        } @catch (NSException *) {
            endPlaybackTime = -1.0;
        }
        if (isfinite(endPlaybackTime) && endPlaybackTime > 0.0) {
            SEL boundarySel = @selector(addBoundaryTimeObserverForTimes:queue:usingBlock:);
            if ([player respondsToSelector:boundarySel]) {
                CMTime endTime = CMTimeMakeWithSeconds(endPlaybackTime, 600);
                NSValue *timeValue = [NSValue valueWithBytes:&endTime
                                                    objCType:@encode(CMTime)];
                if (timeValue) {
                    __weak LC32AVPlayerOverlaySession *weakEndSelf = self;
                    using BoundaryIMP = id (*)(id, SEL, NSArray *, dispatch_queue_t, dispatch_block_t);
                    self.endTimeObserver = ((BoundaryIMP)objc_msgSend)(
                        player, boundarySel, @[timeValue], dispatch_get_main_queue(), ^{
                            LC32AVPlayerOverlaySession *strongEndSelf = weakEndSelf;
                            if (strongEndSelf && !strongEndSelf.isFinished) {
                                [strongEndSelf finishWithReason:0 postNotification:YES];
                            }
                        });
                }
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

- (void)handlePlayerItemPlaybackStalled:(NSNotification *)notification {
    (void)notification;
    LC32RunOnMainThread(^{
        if (self.isFinished || self.isPaused) return;
        id item = self.playerItem;
        if (!item) return;
        NSUInteger generation = ++self.stallGeneration;
        self.stallWatchdogArmed = YES;
        double startTime = 0.0;
        id player = self.player;
        SEL currentTimeSel = @selector(currentTime);
        if (player && [player respondsToSelector:currentTimeSel]) {
            CMTime ct = ((CMTimeMethodIMP)objc_msgSend)(player, currentTimeSel);
            if (CMTIME_IS_NUMERIC(ct)) startTime = CMTimeGetSeconds(ct);
        }
        __weak LC32AVPlayerOverlaySession *weakSelf = self;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                LC32AVPlayerOverlaySession *strongSelf = weakSelf;
                if (!strongSelf || strongSelf.isFinished || strongSelf.isPaused) return;
                if (strongSelf.stallGeneration != generation) return;
                id curItem = strongSelf.playerItem;
                id curPlayer = strongSelf.player;
                if (!curItem || !curPlayer) {
                    [strongSelf finishWithReason:1 postNotification:YES];
                    return;
                }
                double nowTime = startTime;
                if ([curPlayer respondsToSelector:currentTimeSel]) {
                    CMTime ct = ((CMTimeMethodIMP)objc_msgSend)(curPlayer, currentTimeSel);
                    if (CMTIME_IS_NUMERIC(ct)) nowTime = CMTimeGetSeconds(ct);
                }
                BOOL likelyToKeepUp = YES;
                @try {
                    id val = [curItem valueForKey:@"playbackLikelyToKeepUp"];
                    if ([val respondsToSelector:@selector(boolValue)]) {
                        likelyToKeepUp = [val boolValue];
                    }
                } @catch (NSException *) {
                }
                if (!likelyToKeepUp && fabs(nowTime - startTime) < 0.05) {
                    [strongSelf finishWithReason:1 postNotification:YES];
                }
            });
    });
}

- (void)handleCloseButtonTap:(UIButton *)sender {
    (void)sender;
    [self finishWithReason:2 postNotification:YES];
}

- (void)finishWithReason:(NSInteger)reason postNotification:(BOOL)postNotification {
    LC32RunOnMainThread(^{
        if (self.isFinished) return;
        self.finished = YES;

        [self stopObservingPlayerItemStatus];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self name:kAVItemDidPlayToEndNotification object:nil];
        [center removeObserver:self name:kAVItemFailedToPlayToEndNotification object:nil];
        [center removeObserver:self name:kAVItemPlaybackStalledNotification object:nil];

        id player = self.player;
        id endTimeObserver = self.endTimeObserver;
        if (player && endTimeObserver) {
            SEL removeObsSel = @selector(removeTimeObserver:);
            if ([player respondsToSelector:removeObsSel]) {
                ((SetObjectMethodIMP)objc_msgSend)(player, removeObsSel, endTimeObserver);
            }
        }
        self.endTimeObserver = nil;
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
            [playerVC.view removeFromSuperview];
        }

        UIView *embeddedContainer = self.embeddedContainerView;
        if (embeddedContainer) {
            if ([embeddedContainer isKindOfClass:LC32MovieEmbeddedHostView.class]) {
                ((LC32MovieEmbeddedHostView *)embeddedContainer).session = nil;
            }
            [embeddedContainer removeFromSuperview];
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
        self.embeddedContainerView = nil;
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

    objc_setAssociatedObject(self, kPreparedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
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
        return;
    }
    if (sOrigStop) sOrigStop(self, _cmd);
}

void LC32MoviePlayerPrepareToPlay(id self, SEL _cmd) {
    objc_setAssociatedObject(self, kPreparedKey, @YES,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (sOrigPrepareToPlay) sOrigPrepareToPlay(self, _cmd);
    BOOL shouldAutoplay = NO;
    @try {
        id val = [self valueForKey:@"shouldAutoplay"];
        if ([val respondsToSelector:@selector(boolValue)]) {
            shouldAutoplay = [val boolValue];
        }
    } @catch (NSException *) {
        shouldAutoplay = NO;
    }
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        id strongSelf = weakSelf;
        if (!strongSelf) return;
        [NSNotificationCenter.defaultCenter
            postNotificationName:kMPLoadStateDidChangeNotification
                          object:strongSelf];
        if (shouldAutoplay && !LC32ActiveSession(strongSelf)) {
            LC32MoviePlayerPlay(strongSelf, @selector(play));
        }
    });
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

void LC32MoviePlayerSetCurrentPlaybackTime(id self, SEL _cmd, NSTimeInterval playbackTime) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        id player = session.player;
        SEL seekSel = @selector(seekToTime:);
        if (player && [player respondsToSelector:seekSel]) {
            NSTimeInterval clamped = (isfinite(playbackTime) && playbackTime > 0.0)
                ? playbackTime : 0.0;
            ((SeekToTimeIMP)objc_msgSend)(
                player, seekSel, CMTimeMakeWithSeconds(clamped, 600));
        }
        return;
    }
    if (sOrigSetCurrentPlaybackTime) sOrigSetCurrentPlaybackTime(self, _cmd, playbackTime);
}

NSTimeInterval LC32MoviePlayerDuration(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        id playerItem = session.playerItem;
        SEL durationSel = @selector(duration);
        if (playerItem && [playerItem respondsToSelector:durationSel]) {
            CMTime duration = ((CMTimeMethodIMP)objc_msgSend)(playerItem, durationSel);
            if (CMTIME_IS_NUMERIC(duration)) {
                double seconds = CMTimeGetSeconds(duration);
                return (isfinite(seconds) && seconds > 0.0) ? seconds : 0.0;
            }
        }
        return 0.0;
    }
    return sOrigDuration ? sOrigDuration(self, _cmd) : 0.0;
}

NSTimeInterval LC32MoviePlayerPlayableDuration(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        id playerItem = session.playerItem;
        if (playerItem) {
            @try {
                id ranges = [playerItem valueForKey:@"loadedTimeRanges"];
                if ([ranges isKindOfClass:NSArray.class] && [(NSArray *)ranges count] > 0) {
                    NSValue *first = [(NSArray *)ranges firstObject];
                    if ([first isKindOfClass:NSValue.class]) {
                        CMTimeRange range = kCMTimeRangeInvalid;
                        [first getValue:&range];
                        if (CMTIMERANGE_IS_VALID(range) &&
                            CMTIME_IS_NUMERIC(range.start) &&
                            CMTIME_IS_NUMERIC(range.duration)) {
                            CMTime end = CMTimeAdd(range.start, range.duration);
                            double seconds = CMTimeGetSeconds(end);
                            if (isfinite(seconds) && seconds >= 0.0) return seconds;
                        }
                    }
                }
            } @catch (NSException *) {
            }
        }
        return LC32MoviePlayerDuration(self, @selector(duration));
    }
    return sOrigPlayableDuration ? sOrigPlayableDuration(self, _cmd) : 0.0;
}

BOOL LC32MoviePlayerIsPreparedToPlay(id self, SEL _cmd) {
    if (LC32ActiveSession(self)) return YES;
    NSNumber *prepared = objc_getAssociatedObject(self, kPreparedKey);
    if (prepared.boolValue) return YES;
    return sOrigIsPreparedToPlay ? sOrigIsPreparedToPlay(self, _cmd) : NO;
}

NSInteger LC32MoviePlayerPlaybackState(id self, SEL _cmd) {
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(self);
    if (session) {
        return session.isPaused ? 2 : 1; // MPMoviePlaybackStatePaused : Playing
    }
    return sOrigPlaybackState ? sOrigPlaybackState(self, _cmd) : 0;
}

NSUInteger LC32MoviePlayerLoadState(id self, SEL _cmd) {
    if (LC32ActiveSession(self)) {
        return 3; // MPMovieLoadStatePlayable | MPMovieLoadStatePlaythroughOK
    }
    NSNumber *prepared = objc_getAssociatedObject(self, kPreparedKey);
    if (prepared.boolValue) {
        return 3; // MPMovieLoadStatePlayable | MPMovieLoadStatePlaythroughOK
    }
    return sOrigLoadState ? sOrigLoadState(self, _cmd) : 0;
}

UIImage *LC32GenerateMovieThumbnail(id moviePlayer,
                                    NSTimeInterval playbackTime,
                                    NSInteger timeOption,
                                    NSError **outError) {
    if (!moviePlayer) return nil;
    LC32LoadAVPlayerClasses(nullptr, nullptr, nullptr);
    Class genClass = NSClassFromString(@"AVAssetImageGenerator");
    Class urlAssetClass = NSClassFromString(@"AVURLAsset");
    if (!genClass || !urlAssetClass) return nil;

    id asset = nil;
    LC32AVPlayerOverlaySession *session = LC32ActiveSession(moviePlayer);
    if (session && session.playerItem) {
        @try {
            asset = [session.playerItem valueForKey:@"asset"];
        } @catch (NSException *) {
            asset = nil;
        }
    }
    if (!asset) {
        NSURL *contentURL = nil;
        @try {
            id value = [moviePlayer valueForKey:@"contentURL"];
            if ([value isKindOfClass:NSURL.class]) contentURL = (NSURL *)value;
        } @catch (NSException *) {
            contentURL = nil;
        }
        if (!contentURL) return nil;
        SEL factorySel = @selector(URLAssetWithURL:options:);
        if (![urlAssetClass respondsToSelector:factorySel]) return nil;
        asset = ((FactoryWithURLOptionsIMP)objc_msgSend)(
            urlAssetClass, factorySel, contentURL, nil);
    }
    if (!asset) return nil;

    SEL genSel = @selector(assetImageGeneratorWithAsset:);
    if (![genClass respondsToSelector:genSel]) return nil;
    id generator = ((FactoryWithObjectIMP)objc_msgSend)(genClass, genSel, asset);
    if (!generator) return nil;

    @try {
        [generator setValue:@YES forKey:@"appliesPreferredTrackTransform"];
        if (timeOption == 1) { // MPMovieTimeOptionExact
            SEL valueSel = @selector(valueWithCMTime:);
            if ([NSValue respondsToSelector:valueSel]) {
                using ValueWithCMTimeIMP = NSValue *(*)(Class, SEL, CMTime);
                NSValue *zero = ((ValueWithCMTimeIMP)objc_msgSend)(
                    NSValue.class, valueSel, kCMTimeZero);
                if (zero) {
                    [generator setValue:zero forKey:@"requestedTimeToleranceBefore"];
                    [generator setValue:zero forKey:@"requestedTimeToleranceAfter"];
                }
            }
        }
    } @catch (NSException *) {
    }

    SEL copySel = @selector(copyCGImageAtTime:actualTime:error:);
    if (![generator respondsToSelector:copySel]) return nil;
    double seconds = (isfinite(playbackTime) && playbackTime > 0.0) ? playbackTime : 0.0;
    CMTime targetTime = CMTimeMakeWithSeconds(seconds, 600);
    CMTime actualTime = kCMTimeInvalid;
    NSError *localError = nil;
    CGImageRef cgImage = NULL;
    @try {
        cgImage = ((CopyCGImageAtTimeIMP)objc_msgSend)(
            generator, copySel, targetTime, &actualTime, &localError);
    } @catch (NSException *) {
        cgImage = NULL;
    }
    if (!cgImage) {
        if (outError) *outError = localError;
        return nil;
    }
    UIImage *image = [UIImage imageWithCGImage:cgImage];
    CGImageRelease(cgImage);
    return image;
}

id LC32MoviePlayerThumbnailImageAtTime(id self, SEL _cmd,
                                       NSTimeInterval playbackTime,
                                       NSInteger timeOption) {
    UIImage *image = LC32GenerateMovieThumbnail(self, playbackTime, timeOption, nullptr);
    if (image) return image;
    return sOrigThumbnailImageAtTime
        ? sOrigThumbnailImageAtTime(self, _cmd, playbackTime, timeOption) : nil;
}

void LC32MoviePlayerRequestThumbnailImagesAtTimes(id self, SEL _cmd,
                                                  NSArray *playbackTimes,
                                                  NSInteger timeOption) {
    (void)_cmd;
    if (![playbackTimes isKindOfClass:NSArray.class] || playbackTimes.count == 0) {
        return;
    }
    NSArray *timesCopy = [playbackTimes copy];
    __weak id weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        for (id item in timesCopy) {
            id strongSelf = weakSelf;
            if (!strongSelf) break;
            if (![item respondsToSelector:@selector(doubleValue)]) continue;
            NSTimeInterval requestedTime = [item doubleValue];
            NSError *error = nil;
            UIImage *image = LC32GenerateMovieThumbnail(
                strongSelf, requestedTime, timeOption, &error);
            NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
            userInfo[kMPThumbnailTimeKey] = @(requestedTime);
            if (image) {
                userInfo[kMPThumbnailImageKey] = image;
            } else if (error) {
                userInfo[kMPThumbnailErrorKey] = error;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                id target = weakSelf;
                if (!target) return;
                [NSNotificationCenter.defaultCenter
                    postNotificationName:kMPThumbnailRequestDidFinishNotification
                                  object:target
                                userInfo:userInfo];
            });
        }
    });
}

void LC32PresentMoviePlayerViewControllerAnimated(id self, SEL _cmd, id moviePlayerVC) {
    id moviePlayer = nil;
    if (moviePlayerVC) {
        @try {
            moviePlayer = [moviePlayerVC valueForKey:@"moviePlayer"];
        } @catch (NSException *) {
            moviePlayer = nil;
        }
    }
    NSURL *contentURL = nil;
    if (moviePlayer) {
        @try {
            id value = [moviePlayer valueForKey:@"contentURL"];
            if ([value isKindOfClass:NSURL.class]) contentURL = (NSURL *)value;
        } @catch (NSException *) {
            contentURL = nil;
        }
    }
    if (moviePlayer && contentURL) {
        objc_setAssociatedObject(self, kPresentedMoviePlayerKey, moviePlayer,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SEL playSel = @selector(play);
        if ([moviePlayer respondsToSelector:playSel]) {
            ((VoidMethodIMP)objc_msgSend)(moviePlayer, playSel);
        }
        return;
    }
    if (sOrigPresentMoviePlayerVC) {
        sOrigPresentMoviePlayerVC(self, _cmd, moviePlayerVC);
    }
}

void LC32DismissMoviePlayerViewControllerAnimated(id self, SEL _cmd) {
    id moviePlayer = objc_getAssociatedObject(self, kPresentedMoviePlayerKey);
    if (moviePlayer) {
        objc_setAssociatedObject(self, kPresentedMoviePlayerKey, nil,
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        SEL stopSel = @selector(stop);
        if ([moviePlayer respondsToSelector:stopSel]) {
            ((VoidMethodIMP)objc_msgSend)(moviePlayer, stopSel);
        }
        return;
    }
    if (sOrigDismissMoviePlayerVC) {
        sOrigDismissMoviePlayerVC(self, _cmd);
    }
}

id LC32MediaQueryItems(id self, SEL _cmd) {
    if (!LC32HasMediaLibraryAuthorization()) return @[];
    return sOrigMediaQueryItems ? sOrigMediaQueryItems(self, _cmd) : @[];
}

id LC32MediaQueryCollections(id self, SEL _cmd) {
    if (!LC32HasMediaLibraryAuthorization()) return @[];
    return sOrigMediaQueryCollections ? sOrigMediaQueryCollections(self, _cmd) : @[];
}

id LC32MusicPlayerIPodMusicPlayer(id self, SEL _cmd) {
    if (!LC32HasMediaLibraryAuthorization()) return nil;
    return sOrigIPodMusicPlayer ? sOrigIPodMusicPlayer(self, _cmd) : nil;
}

float LC32MusicPlayerVolume(id self, SEL _cmd) {
    if (!LC32HasMediaLibraryAuthorization()) {
        NSNumber *stored = objc_getAssociatedObject(self, kFallbackVolumeKey);
        return stored ? stored.floatValue : 1.0f;
    }
    return sOrigMusicPlayerVolume ? sOrigMusicPlayerVolume(self, _cmd) : 1.0f;
}

void LC32MusicPlayerSetVolume(id self, SEL _cmd, float volume) {
    if (!LC32HasMediaLibraryAuthorization()) {
        float clamped = isfinite(volume) ? volume : 0.0f;
        if (clamped < 0.0f) clamped = 0.0f;
        if (clamped > 1.0f) clamped = 1.0f;
        objc_setAssociatedObject(self, kFallbackVolumeKey, @(clamped),
            OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    if (sOrigSetMusicPlayerVolume) sOrigSetMusicPlayerVolume(self, _cmd, volume);
}

} // namespace

@interface LC32LegacyMoviePlayerHooks : NSObject
@end

@implementation LC32LegacyMoviePlayerHooks

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MediaPlayer.framework/MediaPlayer", RTLD_LAZY);

        Class avAssetTrackClass = NSClassFromString(@"AVAssetTrack");
        if (avAssetTrackClass) {
            SEL loadSel = @selector(loadValuesAsynchronouslyForKeys:completionHandler:);
            Method method = class_getInstanceMethod(avAssetTrackClass, loadSel);
            if (method && method_getNumberOfArguments(method) == 4) {
                sOrigAVAssetTrackLoadValues =
                    (LoadValuesAsyncIMP)method_getImplementation(method);
                class_replaceMethod(avAssetTrackClass, loadSel,
                    (IMP)LC32AVAssetTrackLoadValuesAsynchronously,
                    method_getTypeEncoding(method));
            }
        }

        Class mediaQueryClass = NSClassFromString(@"MPMediaQuery");
        if (mediaQueryClass) {
            sOrigMediaQueryItems = (ObjectMethodIMP)LC32ReplaceNullaryMethod(
                mediaQueryClass, "items", @encode(id), (IMP)LC32MediaQueryItems);
            sOrigMediaQueryCollections = (ObjectMethodIMP)LC32ReplaceNullaryMethod(
                mediaQueryClass, "collections", @encode(id), (IMP)LC32MediaQueryCollections);
        }

        Class musicPlayerClass = NSClassFromString(@"MPMusicPlayerController");
        if (musicPlayerClass) {
            Class musicPlayerMeta = object_getClass(musicPlayerClass);
            if (musicPlayerMeta) {
                sOrigIPodMusicPlayer = (ObjectMethodIMP)LC32ReplaceNullaryMethod(
                    musicPlayerMeta, "iPodMusicPlayer", @encode(id),
                    (IMP)LC32MusicPlayerIPodMusicPlayer);
            }
            sOrigMusicPlayerVolume = (FloatMethodIMP)LC32ReplaceNullaryMethod(
                musicPlayerClass, "volume", @encode(float), (IMP)LC32MusicPlayerVolume);
            sOrigSetMusicPlayerVolume = (SetFloatMethodIMP)LC32ReplaceUnaryMethod(
                musicPlayerClass, "setVolume:", @encode(void), @encode(float),
                (IMP)LC32MusicPlayerSetVolume);
        }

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
        sOrigSetCurrentPlaybackTime = (SetDoubleMethodIMP)LC32ReplaceUnaryMethod(
            mpClass, "setCurrentPlaybackTime:", @encode(void), @encode(double),
            (IMP)LC32MoviePlayerSetCurrentPlaybackTime);
        sOrigDuration = (DoubleMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "duration", @encode(double), (IMP)LC32MoviePlayerDuration);
        sOrigPlayableDuration = (DoubleMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "playableDuration", @encode(double),
            (IMP)LC32MoviePlayerPlayableDuration);
        sOrigIsPreparedToPlay = (BoolMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "isPreparedToPlay", @encode(BOOL),
            (IMP)LC32MoviePlayerIsPreparedToPlay);
        sOrigPlaybackState = (IntegerMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "playbackState", @encode(NSInteger),
            (IMP)LC32MoviePlayerPlaybackState);
        sOrigLoadState = (UIntegerMethodIMP)LC32ReplaceNullaryMethod(
            mpClass, "loadState", @encode(NSUInteger),
            (IMP)LC32MoviePlayerLoadState);
        sOrigThumbnailImageAtTime = (ThumbnailAtTimeIMP)LC32AddOrReplaceMethod(
            mpClass, "thumbnailImageAtTime:timeOption:", "@@:dq",
            (IMP)LC32MoviePlayerThumbnailImageAtTime);
        sOrigRequestThumbnailImagesAtTimes =
            (RequestThumbnailsIMP)LC32AddOrReplaceMethod(
                mpClass, "requestThumbnailImagesAtTimes:timeOption:", "v@:@q",
                (IMP)LC32MoviePlayerRequestThumbnailImagesAtTimes);

        sOrigPresentMoviePlayerVC = (SetObjectMethodIMP)LC32AddOrReplaceMethod(
            UIViewController.class, "presentMoviePlayerViewControllerAnimated:",
            "v@:@", (IMP)LC32PresentMoviePlayerViewControllerAnimated);
        sOrigDismissMoviePlayerVC = (VoidMethodIMP)LC32AddOrReplaceMethod(
            UIViewController.class, "dismissMoviePlayerViewControllerAnimated",
            "v@:", (IMP)LC32DismissMoviePlayerViewControllerAnimated);
    });
}

@end

// Rootless classic iPad movie tap-skip (kingfisher5656/liveexec32 58562c3,
// N.O.V.A. HD). When a presented MPMoviePlayerViewController runs inline inside
// a legacy iPad window with hidden AVKit controls, taps pause instead of
// skipping. Disable AVKit's hidden controls and install a tap-to-stop gesture.
@interface LC32RootlessMovieSkipTarget : NSObject <UIGestureRecognizerDelegate>
@property(nonatomic, weak) id lc32_player;
- (void)lc32_skip:(UITapGestureRecognizer *)gesture;
@end

@implementation LC32RootlessMovieSkipTarget
- (void)lc32_skip:(UITapGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateEnded) return;
    id player = self.lc32_player;
    if (player && [player respondsToSelector:@selector(stop)]) {
        ((VoidMethodIMP)objc_msgSend)(player, @selector(stop));
    }
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
       shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    (void)gestureRecognizer;
    (void)other;
    return YES;
}
@end

static const void *const kLC32RootlessMovieSkipTargetKey =
    &kLC32RootlessMovieSkipTargetKey;

extern "C" void LC32UIKitAttachRootlessIPadMovieTapSkip(UIView *view) {
    if (!view || objc_getAssociatedObject(view, kLC32RootlessMovieSkipTargetKey)) {
        return;
    }
    if (LC32GetGuestExecutableSDKVersion() >= 0x00080000) return;
    UIResponder *next = view.nextResponder;
    Class movieController = NSClassFromString(@"MPMoviePlayerViewController");
    if (!movieController || ![next isKindOfClass:movieController]) return;
    UIViewController *controller = (UIViewController *)next;
    if (!controller.presentingViewController) return;
    id player = nil;
    @try {
        player = [controller valueForKey:@"moviePlayer"];
    } @catch (NSException *) {
        player = nil;
    }
    if (!player) return;
    SEL controlStyleSel = @selector(controlStyle);
    NSInteger controlStyle = 0;
    if ([player respondsToSelector:controlStyleSel]) {
        controlStyle = ((IntegerMethodIMP)objc_msgSend)(player, controlStyleSel);
    }
    if (controlStyle == 0 /* None */) return;
    SEL setControlStyleSel = @selector(setControlStyle:);
    if ([player respondsToSelector:setControlStyleSel]) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            player, setControlStyleSel, 0 /* None */);
    }
    LC32RootlessMovieSkipTarget *target = [LC32RootlessMovieSkipTarget new];
    target.lc32_player = player;
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:target action:@selector(lc32_skip:)];
    tap.delegate = target;
    tap.cancelsTouchesInView = NO;
    view.userInteractionEnabled = YES;
    [view addGestureRecognizer:tap];
    objc_setAssociatedObject(view, kLC32RootlessMovieSkipTargetKey, target,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    SEL playerVCSel = sel_registerName("playerViewController");
    if ([player respondsToSelector:playerVCSel]) {
        UIViewController *playback =
            ((ObjectMethodIMP)objc_msgSend)(player, playerVCSel);
        UIView *playbackView = playback.viewIfLoaded;
        if (playbackView && [playbackView isDescendantOfView:view] &&
            playbackView.userInteractionEnabled) {
            playbackView.userInteractionEnabled = NO;
        }
    }
    fprintf(stderr, "LC32: presented %s in rootless iPad window, tap skips\n",
        object_getClassName(controller));
}

#pragma clang diagnostic pop
