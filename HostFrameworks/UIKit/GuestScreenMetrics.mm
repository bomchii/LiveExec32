#import <UIKit/UIKit.h>
#import "../LC32/host_selector_hooks.h"
#import "LC32LegacyRotation.h"
#import "LC32ClassicPresentation.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <cstring>

@interface UIScreenMode (LC32ScreenMetricsPrivate)
- (CGSize)_sizeWithLevel:(NSInteger)level;
@end

@interface UIScreenMode (LC32GuestScreenMetrics)
- (CGSize)lc32_guestScreenModeSize;
@end

@interface UIScreen (LC32GuestScreenMetrics)
- (CGFloat)lc32_guestScreenScale;
- (CGFloat)lc32_guestScreenNativeScale;
- (CGRect)lc32_guestScreenNativeBounds;
- (CGRect)lc32_classicScreenBounds;
- (CGRect)lc32_classicApplicationFrame;
@end

namespace {
bool hasApplicationModeSize;
bool usesLegacyMetrics;
std::atomic<bool> sHasCachedMainBounds{false};
std::atomic<bool> sHasCachedMainScale{false};
std::atomic<double> sCachedMainBoundsX{0.0};
std::atomic<double> sCachedMainBoundsY{0.0};
std::atomic<double> sCachedMainBoundsW{0.0};
std::atomic<double> sCachedMainBoundsH{0.0};
std::atomic<double> sCachedMainScale{0.0};

void UpdateCachedMainBounds(UIScreen *screen, CGRect bounds) {
    if(screen == UIScreen.mainScreen &&
       std::isfinite(bounds.origin.x) && std::isfinite(bounds.origin.y) &&
       std::isfinite(bounds.size.width) && std::isfinite(bounds.size.height) &&
       bounds.size.width > 0 && bounds.size.height > 0) {
        sCachedMainBoundsX.store(bounds.origin.x, std::memory_order_relaxed);
        sCachedMainBoundsY.store(bounds.origin.y, std::memory_order_relaxed);
        sCachedMainBoundsW.store(bounds.size.width, std::memory_order_relaxed);
        sCachedMainBoundsH.store(bounds.size.height, std::memory_order_relaxed);
        sHasCachedMainBounds.store(true, std::memory_order_release);
    }
}

void UpdateCachedMainScale(UIScreen *screen, CGFloat scale) {
    if(screen == UIScreen.mainScreen && std::isfinite(scale) && scale > 0) {
        sCachedMainScale.store(scale, std::memory_order_relaxed);
        sHasCachedMainScale.store(true, std::memory_order_release);
    }
}

CGFloat NativeScale(UIScreen *screen) {
    const SEL selector = @selector(scale);
    return ((CGFloat (*)(id, SEL))LC32NativeHostMethod(screen, selector))(screen, selector);
}

CGFloat ParseScaleEnv(const char *name) {
    const char *env = getenv(name);
    if(!env || env[0] == '\0') return 0;
    if(strcmp(env, "1") == 0 || strcmp(env, "1.0") == 0) return 1.0;
    if(strcmp(env, "2") == 0 || strcmp(env, "2.0") == 0) return 2.0;
    if(strcmp(env, "3") == 0 || strcmp(env, "3.0") == 0) return 3.0;
    return 0;
}

CGFloat EnvScreenScaleOverride() {
    const CGFloat canvasScale = ParseScaleEnv("LC32_CANVAS_SCALE");
    if(canvasScale > 0) return canvasScale;
    return ParseScaleEnv("LC32_SCREEN_SCALE");
}

bool Allow3xScale() {
    if(EnvScreenScaleOverride() >= 3.0) return true;
    const char *env = getenv("LC32_ALLOW_3X_SCALE");
    return env && env[0] != '\0' && strcmp(env, "1") == 0;
}

bool IPadClassicScreenDisabled() {
    const char *env = getenv("LC32_IPAD_CLASSIC_SCREEN");
    return env && env[0] != '\0' && strcmp(env, "0") == 0;
}

CGFloat LegacyScale(UIScreen *screen, CGFloat nativeScale) {
    // New UIKit has removed the caller-sensitive application-scale API.
    // Preserve the pre-3x main-display contract (at most 2x unless explicitly
    // opted in with LC32_ALLOW_3X_SCALE=1), and honor LC32_SCREEN_SCALE
    // overrides (1 or 2). External screens remain native.
    if(screen != UIScreen.mainScreen) return nativeScale;
    const CGFloat overrideScale = EnvScreenScaleOverride();
    if(overrideScale > 0) return overrideScale;
    constexpr CGFloat legacyMaximumScale = 2.0;
    return !Allow3xScale() && std::isfinite(nativeScale) &&
        nativeScale > legacyMaximumScale ? legacyMaximumScale : nativeScale;
}
}

@implementation UIScreenMode (LC32GuestScreenMetrics)
- (CGSize)lc32_guestScreenModeSize {
    UIScreen *main = UIScreen.mainScreen;
    LC32ClassicScreenGeometry saved;
    if(!IPadClassicScreenDisabled() &&
            self == main.currentMode && LC32GetClassicScreenGeometry(main, &saved)) {
        CGSize size = saved.modeSize;
        const CGFloat targetScale = LegacyScale(main, saved.scale);
        if(saved.scale > 0 && std::isfinite(saved.scale) && targetScale != saved.scale) {
            const CGFloat ratio = targetScale / saved.scale;
            size.width *= ratio;
            size.height *= ratio;
        }
        return size;
    }
    if(!usesLegacyMetrics || !hasApplicationModeSize) {
        const SEL selector = @selector(size);
        CGSize size = ((CGSize (*)(id, SEL))LC32NativeHostMethod(self, selector))(self, selector);
        if(self != main.currentMode && ![main.availableModes containsObject:self]) return size;
        const CGFloat nativeScale = NativeScale(main);
        const CGFloat scale = LegacyScale(main, nativeScale);
        if(nativeScale > 0 && std::isfinite(nativeScale) && scale != nativeScale) {
            const CGFloat ratio = scale / nativeScale;
            size.width *= ratio;
            size.height *= ratio;
        }
        return size;
    }
    // Level zero asks for the application's legacy scale without inspecting
    // the native caller's image. The external emulator is not the executable
    // (or a framework inside its bundle), so -size can otherwise expose 3x
    // pixels to a guest whose Classic Mode canvas is defined at 2x.
    const SEL selector = @selector(_sizeWithLevel:);
    using Getter = CGSize (*)(id, SEL, NSInteger);
    CGSize size = ((Getter)LC32NativeHostMethod(self, selector))(self, selector, 0);
    if(self == main.currentMode || [main.availableModes containsObject:self]) {
        const CGFloat nativeScale = NativeScale(main);
        const CGFloat targetScale = LegacyScale(main, nativeScale);
        const SEL sizeSel = @selector(size);
        const CGSize nativeSize = ((CGSize (*)(id, SEL))LC32NativeHostMethod(self, sizeSel))(
            self, sizeSel);
        if(nativeSize.width > 0 && size.width > 0 &&
                std::isfinite(nativeSize.width) && std::isfinite(size.width) &&
                nativeScale > 0 && std::isfinite(nativeScale)) {
            const CGFloat currentScale = nativeScale * (size.width / nativeSize.width);
            if(targetScale != currentScale &&
                    (EnvScreenScaleOverride() > 0 || (!Allow3xScale() && currentScale > 2.0))) {
                const CGFloat ratio = targetScale / currentScale;
                size.width *= ratio;
                size.height *= ratio;
            }
        }
    }
    return size;
}
@end

@implementation UIScreen (LC32GuestScreenMetrics)
- (CGFloat)lc32_guestScreenScale {
    if(!NSThread.isMainThread && self == UIScreen.mainScreen &&
       sHasCachedMainScale.load(std::memory_order_acquire)) {
        return static_cast<CGFloat>(sCachedMainScale.load(std::memory_order_relaxed));
    }
    LC32ClassicScreenGeometry saved;
    CGFloat result;
    if(!IPadClassicScreenDisabled() && LC32GetClassicScreenGeometry(self, &saved)) {
        result = LegacyScale(self, saved.scale);
        UpdateCachedMainScale(self, result);
        return result;
    }
    const CGFloat scale = NativeScale(self);
    if(!usesLegacyMetrics || !hasApplicationModeSize) {
        result = LegacyScale(self, scale);
        UpdateCachedMainScale(self, result);
        return result;
    }
    const SEL modeSelector = @selector(currentMode);
    using ModeGetter = UIScreenMode *(*)(id, SEL);
    UIScreenMode *mode = ((ModeGetter)LC32NativeHostMethod(self, modeSelector))(
        self, modeSelector);
    if(!mode) {
        result = LegacyScale(self, scale);
        UpdateCachedMainScale(self, result);
        return result;
    }

    // Read both unadapted getters from this same native image, so their
    // caller-dependent scale cancels. Do not derive pixels from window bounds
    // or hard-code an iPhone resolution/scale: UIKit owns the main/external
    // display and iPad policy, and a mode need not match a window's extent.
    using SizeGetter = CGSize (*)(id, SEL);
    const SEL sizeSelector = @selector(size);
    const CGSize nativeSize = ((SizeGetter)LC32NativeHostMethod(mode, sizeSelector))(
        mode, sizeSelector);
    const CGSize appSize = [mode lc32_guestScreenModeSize];
    if(nativeSize.width <= 0 || appSize.width <= 0 ||
            !std::isfinite(nativeSize.width) || !std::isfinite(appSize.width)) {
        result = LegacyScale(self, scale);
        UpdateCachedMainScale(self, result);
        return result;
    }
    result = LegacyScale(self, scale * (appSize.width / nativeSize.width));
    UpdateCachedMainScale(self, result);
    return result;
}
- (CGFloat)lc32_guestScreenNativeScale {
    LC32ClassicScreenGeometry saved;
    const CGFloat nativeScale = NativeScale(self);
    if(usesLegacyMetrics ||
            (!IPadClassicScreenDisabled() && LC32GetClassicScreenGeometry(self, &saved)) ||
            LegacyScale(self, nativeScale) != nativeScale) {
        return [self lc32_guestScreenScale];
    }
    const SEL selector = @selector(nativeScale);
    return ((CGFloat (*)(id, SEL))LC32NativeHostMethod(self, selector))(self, selector);
}
- (CGRect)lc32_guestScreenNativeBounds {
    const SEL selector = @selector(nativeBounds);
    auto nativeGetter = (CGRect (*)(id, SEL))LC32NativeHostMethod(self, selector);
    LC32ClassicScreenGeometry saved;
    if(!IPadClassicScreenDisabled() && LC32GetClassicScreenGeometry(self, &saved)) {
        const CGFloat targetScale = LegacyScale(self, saved.scale);
        const CGFloat ratio = (saved.scale > 0 && std::isfinite(saved.scale) &&
            targetScale != saved.scale) ? (targetScale / saved.scale) : 1.0;
        const CGFloat mw = saved.modeSize.width * ratio;
        const CGFloat mh = saved.modeSize.height * ratio;
        if(mw > 0 && mh > 0 && std::isfinite(mw) && std::isfinite(mh)) {
            const CGFloat w = std::min(mw, mh);
            const CGFloat h = std::max(mw, mh);
            return CGRectMake(0, 0, w, h);
        }
        return nativeGetter(self, selector);
    }
    const CGRect nativeBounds = nativeGetter(self, selector);
    const CGFloat nativeScale = NativeScale(self);
    const CGFloat guestScale = [self lc32_guestScreenScale];
    if(nativeScale > 0 && std::isfinite(nativeScale) &&
            guestScale > 0 && std::isfinite(guestScale) &&
            (usesLegacyMetrics || guestScale != nativeScale)) {
        const CGFloat ratio = guestScale / nativeScale;
        return CGRectMake(nativeBounds.origin.x * ratio,
            nativeBounds.origin.y * ratio,
            nativeBounds.size.width * ratio,
            nativeBounds.size.height * ratio);
    }
    return nativeBounds;
}
- (CGRect)lc32_classicScreenBounds {
    if(!NSThread.isMainThread && self == UIScreen.mainScreen &&
       sHasCachedMainBounds.load(std::memory_order_acquire)) {
        return CGRectMake(
            sCachedMainBoundsX.load(std::memory_order_relaxed),
            sCachedMainBoundsY.load(std::memory_order_relaxed),
            sCachedMainBoundsW.load(std::memory_order_relaxed),
            sCachedMainBoundsH.load(std::memory_order_relaxed));
    }
    LC32ClassicScreenGeometry saved;
    if(!IPadClassicScreenDisabled() && LC32GetClassicScreenGeometry(self, &saved)) {
        UpdateCachedMainBounds(self, saved.bounds);
        return saved.bounds;
    }
    const SEL selector = @selector(bounds);
    CGRect bounds = ((CGRect (*)(id, SEL))LC32NativeHostMethod(self, selector))(self, selector);
    UpdateCachedMainBounds(self, bounds);
    return bounds;
}
- (CGRect)lc32_classicApplicationFrame {
    LC32ClassicScreenGeometry saved;
    if(!IPadClassicScreenDisabled() && LC32GetClassicScreenGeometry(self, &saved)) return saved.applicationFrame;
    const SEL selector = @selector(applicationFrame);
    return ((CGRect (*)(id, SEL))LC32NativeHostMethod(self, selector))(self, selector);
}
@end

LC32ClassicScreenGeometry LC32CaptureGuestScreenGeometry(UIScreen *screen) {
    // Preserve the effective application scale, including older UIKit's
    // caller-sensitive mode API; do not reconstruct it from the native scale
    // after the host has changed presentation.
    return {screen.bounds, screen.applicationFrame,
        [screen.currentMode lc32_guestScreenModeSize], [screen lc32_guestScreenScale]};
}

@interface LC32GuestScreenMetricsHooks : NSObject
@end
@implementation LC32GuestScreenMetricsHooks
+ (void)load {
    LC32RegisterHostSelectorHook(objc_getClass("UIScreen"), @selector(bounds),
        {@selector(lc32_classicScreenBounds), nullptr});
    LC32RegisterHostSelectorHook(objc_getClass("UIScreen"), @selector(applicationFrame),
        {@selector(lc32_classicApplicationFrame), nullptr});
    usesLegacyMetrics = LC32NativeLegacyRotationEnabled();
    // Runtime lookups avoid initializing UIScreen during the runtime's dlopen.
    Class mode = objc_getClass("UIScreenMode");
    hasApplicationModeSize = class_getInstanceMethod(mode, @selector(_sizeWithLevel:)) != nullptr;
    LC32RegisterHostSelectorHook(mode, @selector(size),
        {@selector(lc32_guestScreenModeSize), nullptr});
    Class screenClass = objc_getClass("UIScreen");
    LC32RegisterHostSelectorHook(screenClass, @selector(scale),
        {@selector(lc32_guestScreenScale), nullptr});
    if(class_getInstanceMethod(screenClass, @selector(nativeScale)) != nullptr) {
        LC32RegisterHostSelectorHook(screenClass, @selector(nativeScale),
            {@selector(lc32_guestScreenNativeScale), nullptr});
    }
    if(class_getInstanceMethod(screenClass, @selector(nativeBounds)) != nullptr) {
        LC32RegisterHostSelectorHook(screenClass, @selector(nativeBounds),
            {@selector(lc32_guestScreenNativeBounds), nullptr});
    }
}
@end
#endif
