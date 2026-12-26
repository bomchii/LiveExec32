#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include "../LC32/bridge.h"
#include "LC32NativeViewGeometry.h"
#include <cstdlib>
#include <cstring>
#include <cmath>

extern "C" uint32_t LC32GetGuestExecutableSDKVersion(void);

namespace {

static UIWindow *sLastGuestWindow = nil;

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

    const bool isLandscape = sceneBounds.size.width > sceneBounds.size.height;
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
    });
}

+ (void)handleSceneDidDisconnect:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        id sceneObj = notification.object;
        if (![sceneObj isKindOfClass:UIWindowScene.class]) return;
        UIWindow *guestWindow = FindGuestWindowInScene((UIWindowScene *)sceneObj);
        if (guestWindow) {
            sLastGuestWindow = guestWindow;
        }
    }
}

+ (void)handleSceneDidActivate:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        id sceneObj = notification.object;
        if (![sceneObj isKindOfClass:UIWindowScene.class]) return;
        UIWindowScene *scene = (UIWindowScene *)sceneObj;
        if (sLastGuestWindow && !sLastGuestWindow.windowScene) {
            sLastGuestWindow.windowScene = scene;
            [sLastGuestWindow makeKeyAndVisible];
        }
        CGSize canvas = CGSizeZero;
        if (!ShouldApplyModernPhoneCanvas(&canvas)) return;
        UIWindow *guestWindow = FindGuestWindowInScene(scene) ?: sLastGuestWindow;
        if (guestWindow) {
            sLastGuestWindow = guestWindow;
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
    sLastGuestWindow = window;
    CGSize canvas = CGSizeZero;
    if (!ShouldApplyModernPhoneCanvas(&canvas)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ApplyLetterboxTransformToWindow(window, canvas);
    });
}

@end
#endif
