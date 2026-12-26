#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include "../LC32/bridge.h"
#include "LC32NativeViewGeometry.h"
#include <cmath>
#include <cstdlib>
#include <cstring>

namespace {

constexpr CGFloat kClassicIPadWidth = 768.0;
constexpr CGFloat kClassicIPadHeight = 1024.0;

bool IPadClassicScreenEnabled(void) {
    const char *env = getenv("LC32_IPAD_CLASSIC_SCREEN");
    return env && strcmp(env, "1") == 0;
}

void LockSceneSizeRestrictions(UIWindowScene *scene, bool isLandscape) {
    if (@available(iOS 13.0, *)) {
        if (!scene) return;
        UISceneSizeRestrictions *restrictions = scene.sizeRestrictions;
        if (!restrictions) return;
        const CGSize lockedSize = isLandscape
            ? CGSizeMake(kClassicIPadHeight, kClassicIPadWidth)
            : CGSizeMake(kClassicIPadWidth, kClassicIPadHeight);
        if ([restrictions respondsToSelector:@selector(setMinimumSize:)]) {
            restrictions.minimumSize = lockedSize;
        }
        if ([restrictions respondsToSelector:@selector(setMaximumSize:)]) {
            restrictions.maximumSize = lockedSize;
        }
    }
}

void ApplyClassicIPadRootTransform(UIWindow *window) {
    if (!window || !window.guest_selfOrNull || !window.windowScene) return;
    if (UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPad) return;

    const CGRect sceneBounds = window.windowScene.coordinateSpace.bounds;
    if (sceneBounds.size.width <= 0.0 || sceneBounds.size.height <= 0.0) return;

    const bool isLandscape = sceneBounds.size.width > sceneBounds.size.height;
    LockSceneSizeRestrictions(window.windowScene, isLandscape);

    const CGSize logicalSize = isLandscape
        ? CGSizeMake(kClassicIPadHeight, kClassicIPadWidth)
        : CGSizeMake(kClassicIPadWidth, kClassicIPadHeight);

    const CGFloat scaleX = sceneBounds.size.width / logicalSize.width;
    const CGFloat scaleY = sceneBounds.size.height / logicalSize.height;
    const CGFloat scale = std::fmin(scaleX, scaleY);
    if (!std::isfinite(scale) || scale <= 0.0) return;

    CALayer *rootLayer = LC32NativeViewLayer(window);
    if (!rootLayer) return;

    const CGRect currentBounds = LC32NativeViewBounds(window);
    if (std::fabs(currentBounds.size.width - logicalSize.width) < 0.5 &&
        std::fabs(currentBounds.size.height - logicalSize.height) < 0.5 &&
        std::fabs(rootLayer.transform.m11 - scale) < 0.001) {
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
    if (@available(iOS 11.0, *)) {
        UIViewController *root = window.rootViewController;
        if (root) {
            [root setNeedsUpdateOfScreenEdgesDeferringSystemGestures];
            [root setNeedsUpdateOfHomeIndicatorAutoHidden];
        }
    }
}

} // namespace

@interface LC32LegacyIPadRootLayer : NSObject
@end

@implementation LC32LegacyIPadRootLayer

+ (void)load {
    if (!IPadClassicScreenEnabled()) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        if (@available(iOS 13.0, *)) {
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

+ (void)handleSceneDidActivate:(NSNotification *)notification {
    if (@available(iOS 13.0, *)) {
        id sceneObj = notification.object;
        if (![sceneObj isKindOfClass:UIWindowScene.class]) return;
        UIWindowScene *scene = (UIWindowScene *)sceneObj;
        const CGRect bounds = scene.coordinateSpace.bounds;
        const bool isLandscape = bounds.size.width > bounds.size.height;
        LockSceneSizeRestrictions(scene, isLandscape);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (UIWindow *win in scene.windows) {
                if (win.guest_selfOrNull) {
                    ApplyClassicIPadRootTransform(win);
                }
            }
        });
    }
}

+ (void)handleWindowDidBecomeKey:(NSNotification *)notification {
    id obj = notification.object;
    if (![obj isKindOfClass:UIWindow.class]) return;
    UIWindow *window = (UIWindow *)obj;
    if (!window.guest_selfOrNull) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ApplyClassicIPadRootTransform(window);
    });
}

@end
#endif
