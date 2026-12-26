#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import "../LC32/host_selector_hooks.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include "../LC32/bridge.h"
#include "LC32NativeViewGeometry.h"
#include <cstdlib>
#include <cstring>
#include <cmath>

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void);
extern "C" bool LC32UIKitSDK8GuestLaunchesLandscape(void);

namespace {

static __weak UIWindow *gLastLiveGuestWindow = nil;

bool ParsePhoneCanvasOverride(CGSize *outPortraitSize, bool *outExplicitlyDisabled) {
    if (outExplicitlyDisabled) *outExplicitlyDisabled = false;
    const char *env = getenv("LC32_PHONE_CANVAS");
    if (!env || env[0] == '\0') return false;
    if (strcmp(env, "0") == 0 || strcmp(env, "off") == 0 ||
        strcmp(env, "native") == 0) {
        if (outExplicitlyDisabled) *outExplicitlyDisabled = true;
        return false;
    }
    if (strcmp(env, "375x667") == 0 || strcmp(env, "667") == 0) {
        if (outPortraitSize) *outPortraitSize = CGSizeMake(375.0, 667.0);
        return true;
    }
    if (strcmp(env, "320x568") == 0 || strcmp(env, "568") == 0) {
        if (outPortraitSize) *outPortraitSize = CGSizeMake(320.0, 568.0);
        return true;
    }
    if (strcmp(env, "320x480") == 0 || strcmp(env, "480") == 0) {
        if (outPortraitSize) *outPortraitSize = CGSizeMake(320.0, 480.0);
        return true;
    }
    return false;
}

bool ShouldApplyModernPhoneCanvas(CGSize *outPortraitSize) {
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) {
        return false;
    }
    bool disabled = false;
    if (ParsePhoneCanvasOverride(outPortraitSize, &disabled)) {
        return true;
    }
    if (disabled) return false;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    // Only apply automatically to SDK 8+ guests (earlier SDKs use legacy canvas).
    if (sdk < 0x00080000) return false;
    const char *env = getenv("LC32_MODERN_PHONE_CANVAS");
    if (!env || strcmp(env, "1") != 0) return false;
    if (outPortraitSize) {
        *outPortraitSize = (sdk >= 0x00080000)
            ? CGSizeMake(375.0, 667.0)
            : CGSizeMake(320.0, 568.0);
    }
    return true;
}

void ApplyLetterboxTransformToWindow(UIWindow *window, CGSize portraitCanvas) {
    if (!window || !window.windowScene) return;
    if (portraitCanvas.width <= 0.0 || portraitCanvas.height <= 0.0) return;
    const CGRect sceneBounds = window.windowScene.coordinateSpace.bounds;
    if (sceneBounds.size.width <= 0.0 || sceneBounds.size.height <= 0.0) return;

    const bool isLandscape = (sceneBounds.size.width > sceneBounds.size.height) ||
        LC32UIKitSDK8GuestLaunchesLandscape();
    const CGSize logicalSize = isLandscape
        ? CGSizeMake(portraitCanvas.height, portraitCanvas.width)
        : portraitCanvas;

    const CGFloat scaleX = sceneBounds.size.width / logicalSize.width;
    const CGFloat scaleY = sceneBounds.size.height / logicalSize.height;
    const CGFloat scale = std::fmin(scaleX, scaleY);
    if (!std::isfinite(scale) || scale <= 0.0) return;

    // Avoid redundant updates when already fitted.
    const CGRect currentBounds = LC32NativeViewBounds(window);
    if (std::fabs(currentBounds.size.width - logicalSize.width) < 0.5 &&
        std::fabs(currentBounds.size.height - logicalSize.height) < 0.5) {
        return;
    }

    const BOOL prevAutoresize = window.autoresizesSubviews;
    window.autoresizesSubviews = NO;
    @try {
        [UIView performWithoutAnimation:^{
            LC32NativeSetViewBounds(
                window, CGRectMake(0.0, 0.0, logicalSize.width, logicalSize.height));
            LC32NativeSetViewTransform(
                window, CGAffineTransformMakeScale(scale, scale));
            LC32NativeSetViewCenter(
                window, CGPointMake(CGRectGetMidX(sceneBounds),
                                    CGRectGetMidY(sceneBounds)));
            // No-op bounds assignment clears UIKit's private _isSceneSized
            // flag after placing a transformed guest window.
            window.bounds = window.bounds;
        }];
    } @finally {
        window.autoresizesSubviews = prevAutoresize;
    }
}

UIWindow *FindGuestWindowInScene(UIWindowScene *scene) {
    if (!scene) return nil;
    for (UIWindow *win in scene.windows) {
        if (!win.hidden && win.guest_selfOrNull) return win;
    }
    return nil;
}

} // namespace

@interface LC32ModernPhoneCanvas : NSObject
@end

@implementation LC32ModernPhoneCanvas

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        if (@available(iOS 13.0, *)) {
            [center addObserver:self
                       selector:@selector(handleSceneDidDisconnect:)
                           name:UISceneDidDisconnectNotification
                         object:nil];
            [center addObserver:self
                       selector:@selector(handleSceneDidActivate:)
                           name:UISceneDidActivateNotification
                         object:nil];
        }
        [center addObserver:self
                   selector:@selector(handleWindowDidBecomeKey:)
                       name:UIWindowDidBecomeKeyNotification
                     object:nil];
        [center addObserver:self
                   selector:@selector(handleAppDidBecomeActive:)
                       name:UIApplicationDidBecomeActiveNotification
                     object:nil];
        if (@available(iOS 13.0, *)) {
            [center addObserver:self
                       selector:@selector(handleSceneWillEnterForeground:)
                           name:UISceneWillEnterForegroundNotification
                         object:nil];
        }
    });
}

+ (void)refitConnectedScenes {
    // Leaving the app on iPad can transiently shrink the scene for the app
    // switcher snapshot without re-triggering layoutSubviews on return
    // (kingfisher5656/liveexec32 58562c3, ALONE).
    CGSize canvas = CGSizeZero;
    if (!ShouldApplyModernPhoneCanvas(&canvas)) return;
    void (^refit)(void) = ^{
        if (@available(iOS 13.0, *)) {
            for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                if (![scene isKindOfClass:UIWindowScene.class]) continue;
                for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                    if (win.guest_selfOrNull) {
                        gLastLiveGuestWindow = win;
                        ApplyLetterboxTransformToWindow(win, canvas);
                    }
                }
            }
        }
    };
    if (NSThread.isMainThread) refit();
    dispatch_async(dispatch_get_main_queue(), refit);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), refit);
}

+ (void)handleAppDidBecomeActive:(NSNotification *)notification {
    (void)notification;
    [self refitConnectedScenes];
}

+ (void)handleSceneWillEnterForeground:(NSNotification *)notification {
    (void)notification;
    [self refitConnectedScenes];
}

+ (void)handleSceneDidDisconnect:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        id sceneObj = notification.object;
        if (![sceneObj isKindOfClass:UIWindowScene.class]) return;
        UIWindow *guestWindow = FindGuestWindowInScene((UIWindowScene *)sceneObj);
        if (guestWindow) {
            gLastLiveGuestWindow = guestWindow;
        }
    }
}

+ (void)handleSceneDidActivate:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        id sceneObj = notification.object;
        if (![sceneObj isKindOfClass:UIWindowScene.class]) return;
        UIWindowScene *scene = (UIWindowScene *)sceneObj;
        UIWindow *last = gLastLiveGuestWindow;
        if (last && !last.windowScene) {
            last.windowScene = scene;
            [last makeKeyAndVisible];
        }
        CGSize canvas = CGSizeZero;
        if (!ShouldApplyModernPhoneCanvas(&canvas)) return;
        UIWindow *guestWindow = FindGuestWindowInScene(scene) ?: last;
        if (guestWindow) {
            gLastLiveGuestWindow = guestWindow;
            dispatch_async(dispatch_get_main_queue(), ^{
                ApplyLetterboxTransformToWindow(guestWindow, canvas);
            });
        }
    }
}

+ (void)handleWindowDidBecomeKey:(NSNotification *)notification {
    id obj = notification.object;
    if (![obj isKindOfClass:UIWindow.class]) return;
    UIWindow *window = (UIWindow *)obj;
    if (!window.guest_selfOrNull) return;
    gLastLiveGuestWindow = window;
    CGSize canvas = CGSizeZero;
    if (!ShouldApplyModernPhoneCanvas(&canvas)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ApplyLetterboxTransformToWindow(window, canvas);
    });
}

@end

// Preserve the last live guest UIWindow in UIApplication.windows after iOS 13+
// disconnects the UIWindowScene during app close or background teardown
// (kingfisher5656/liveexec32 6459f08, Real Racing).
@interface UIApplication (LC32ModernPhoneCanvasWindows)
- (NSArray<UIWindow *> *)lc32_modernCanvasWindows;
@end

@implementation UIApplication (LC32ModernPhoneCanvasWindows)

+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(windows),
        {@selector(lc32_modernCanvasWindows), nullptr});
}

- (NSArray<UIWindow *> *)lc32_modernCanvasWindows {
    const SEL original = @selector(windows);
    using Getter = NSArray<UIWindow *> *(*)(id, SEL);
    NSArray<UIWindow *> *windows =
        ((Getter)LC32NativeHostMethod(self, original))(self, original);
    if (windows.count) {
        UIWindow *current = gLastLiveGuestWindow;
        if (!current || ![windows containsObject:current]) {
            for (UIWindow *window in windows) {
                if (window.guest_selfOrNull) {
                    gLastLiveGuestWindow = window;
                    break;
                }
            }
        }
        return windows;
    }
    UIWindow *fallback = gLastLiveGuestWindow;
    if (fallback) {
        if (@available(iOS 13.0, *)) {
            UIWindowScene *scene = fallback.windowScene;
            if (!scene ||
                scene.activationState == UISceneActivationStateUnattached ||
                ![self.connectedScenes containsObject:scene]) {
                return @[fallback];
            }
        } else {
            return @[fallback];
        }
    }
    return windows;
}

@end
#endif
