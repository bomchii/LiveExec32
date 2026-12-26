#import <UIKit/UIKit.h>
#import "../LC32/host_selector_hooks.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <unordered_set>

namespace {

bool LegacyTraitLayoutGuardEnabled() {
    const char *disable = getenv("LC32_DISABLE_LEGACY_TRAIT_LAYOUT");
    return !(disable && disable[0] != '\0' && strcmp(disable, "1") == 0);
}

void LogTraitGuardExceptionOnce(id receiver, SEL selector, NSException *exception) {
    static std::mutex mutex;
    static std::unordered_set<std::string> seen;
    const char *clsName = receiver ? class_getName(object_getClass(receiver)) : "nil";
    const char *selName = selector ? sel_getName(selector) : "unknown";
    std::string key = std::string(clsName ? clsName : "unknown") + " " +
        (selName ? selName : "unknown");
    std::lock_guard<std::mutex> lock(mutex);
    if (seen.insert(key).second) {
        NSLog(@"LC32: guarded legacy trait/layout exception in -[%s %s]: %@",
            clsName, selName, exception.reason ?: exception.name);
    }
}

bool IsValidTransitionSize(CGSize size) {
    return std::isfinite(size.width) && std::isfinite(size.height) &&
        size.width > 0 && size.height > 0;
}

bool IsValidTraitCollectionOrNil(id traitCollection) {
    return !traitCollection ||
        [traitCollection isKindOfClass:UITraitCollection.class];
}

} // namespace

@interface UIViewController (LC32LegacyTraitLayout)
- (void)lc32_safeTraitCollectionDidChange:(UITraitCollection *)previousTraitCollection;
- (void)lc32_safeViewWillTransitionToSize:(CGSize)size
                withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator;
- (void)lc32_safeWillTransitionToTraitCollection:(UITraitCollection *)newCollection
                       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator;
@end

@implementation UIViewController (LC32LegacyTraitLayout)

- (void)lc32_safeTraitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    if (!IsValidTraitCollectionOrNil(previousTraitCollection)) return;
    const SEL selector = @selector(traitCollectionDidChange:);
    IMP nativeImp = LC32NativeHostMethod(self, selector);
    if (!nativeImp) return;
    @try {
        ((void (*)(id, SEL, UITraitCollection *))nativeImp)(
            self, selector, previousTraitCollection);
    } @catch (NSException *exception) {
        LogTraitGuardExceptionOnce(self, selector, exception);
    }
}

- (void)lc32_safeViewWillTransitionToSize:(CGSize)size
                withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    if (!IsValidTransitionSize(size)) return;
    const SEL selector = @selector(viewWillTransitionToSize:withTransitionCoordinator:);
    IMP nativeImp = LC32NativeHostMethod(self, selector);
    if (!nativeImp) return;
    @try {
        ((void (*)(id, SEL, CGSize, id<UIViewControllerTransitionCoordinator>))nativeImp)(
            self, selector, size, coordinator);
    } @catch (NSException *exception) {
        LogTraitGuardExceptionOnce(self, selector, exception);
    }
}

- (void)lc32_safeWillTransitionToTraitCollection:(UITraitCollection *)newCollection
                       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    if (!newCollection || ![newCollection isKindOfClass:UITraitCollection.class]) return;
    const SEL selector = @selector(willTransitionToTraitCollection:withTransitionCoordinator:);
    IMP nativeImp = LC32NativeHostMethod(self, selector);
    if (!nativeImp) return;
    @try {
        ((void (*)(id, SEL, UITraitCollection *,
            id<UIViewControllerTransitionCoordinator>))nativeImp)(
            self, selector, newCollection, coordinator);
    } @catch (NSException *exception) {
        LogTraitGuardExceptionOnce(self, selector, exception);
    }
}

@end

@interface UIView (LC32LegacyTraitLayout)
- (void)lc32_safeViewTraitCollectionDidChange:(UITraitCollection *)previousTraitCollection;
- (void)lc32_safeLayoutSublayersOfLayer:(CALayer *)layer;
@end

@implementation UIView (LC32LegacyTraitLayout)

- (void)lc32_safeViewTraitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    if (!IsValidTraitCollectionOrNil(previousTraitCollection)) return;
    const SEL selector = @selector(traitCollectionDidChange:);
    IMP nativeImp = LC32NativeHostMethod(self, selector);
    if (!nativeImp) return;
    @try {
        ((void (*)(id, SEL, UITraitCollection *))nativeImp)(
            self, selector, previousTraitCollection);
    } @catch (NSException *exception) {
        LogTraitGuardExceptionOnce(self, selector, exception);
    }
}

// Guard theme-change trait-layout invalidations thrown inside
// -[UIView layoutSublayersOfLayer:] on iOS/iPadOS 18 (e.g. Call of Atlantis).
- (void)lc32_safeLayoutSublayersOfLayer:(CALayer *)layer {
    const SEL selector = @selector(layoutSublayersOfLayer:);
    IMP nativeImp = LC32NativeHostMethod(self, selector);
    if (!nativeImp) return;
    @try {
        ((void (*)(id, SEL, CALayer *))nativeImp)(self, selector, layer);
    } @catch (NSException *exception) {
        LogTraitGuardExceptionOnce(self, selector, exception);
    }
}

@end

@interface LC32LegacyTraitLayoutHooks : NSObject
@end

@implementation LC32LegacyTraitLayoutHooks

+ (void)load {
    if (!LegacyTraitLayoutGuardEnabled()) return;
    Class vcClass = objc_getClass("UIViewController");
    if (vcClass) {
        LC32RegisterHostSelectorHook(vcClass,
            @selector(traitCollectionDidChange:),
            {@selector(lc32_safeTraitCollectionDidChange:), nullptr});
        LC32RegisterHostSelectorHook(vcClass,
            @selector(viewWillTransitionToSize:withTransitionCoordinator:),
            {@selector(lc32_safeViewWillTransitionToSize:withTransitionCoordinator:), nullptr});
        LC32RegisterHostSelectorHook(vcClass,
            @selector(willTransitionToTraitCollection:withTransitionCoordinator:),
            {@selector(lc32_safeWillTransitionToTraitCollection:withTransitionCoordinator:), nullptr});
    }
    Class viewClass = objc_getClass("UIView");
    if (viewClass) {
        LC32RegisterHostSelectorHook(viewClass,
            @selector(traitCollectionDidChange:),
            {@selector(lc32_safeViewTraitCollectionDidChange:), nullptr});
        LC32RegisterHostSelectorHook(viewClass,
            @selector(layoutSublayersOfLayer:),
            {@selector(lc32_safeLayoutSublayersOfLayer:), nullptr});
    }
}

@end
#endif
