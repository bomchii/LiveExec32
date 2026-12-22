#import <UIKit/UIKit.h>
#import "../LC32/bridge.h"
#import "../LC32/host_selector_hooks.h"
#import "LegacyNibLoading.h"
#include <cstdlib>

@interface NSBundle (LC32GuestNibLoading)
- (NSArray *)lc32_guestLoadNibNamed:(NSString *)name owner:(id)owner
    options:(NSDictionary *)options;
@end

@implementation NSBundle (LC32GuestNibLoading)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(loadNibNamed:owner:options:),
        {@selector(lc32_guestLoadNibNamed:owner:options:), nullptr});
}

- (NSArray *)lc32_guestLoadNibNamed:(NSString *)name owner:(id)owner
        options:(NSDictionary *)options {
    if(![(id)object_getClass(self) isGuestClass])
        return LC32LoadGuestNib(self, name, owner, options);
    // Preserve the old guest-subclass/super dispatch and its exception policy.
    const SEL original = @selector(loadNibNamed:owner:options:);
    using LoadNib = NSArray *(*)(id, SEL, NSString *, id, NSDictionary *);
    return ((LoadNib)LC32NativeHostMethod(self, original))(self, original,
        name, owner, options);
}
@end

@interface UIViewController (LC32GuestViewLoading)
- (UIView *)lc32_guestView;
@end

@implementation UIViewController (LC32GuestViewLoading)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(view), {@selector(lc32_guestView), nullptr});
}

- (UIView *)lc32_guestView {
    id loadedView = nil;
    if(LC32UIKitGetViewDuringGuestLoad(self, &loadedView)) return loadedView;
    const SEL original = @selector(view);
    using GetView = UIView *(*)(id, SEL);
    return ((GetView)LC32NativeHostMethod(self, original))(self, original);
}
@end

@interface UIAlertView (LC32GuestAlertPresentation)
- (void)lc32_guestShow;
@end

@implementation UIAlertView (LC32GuestAlertPresentation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(show), {@selector(lc32_guestShow), nullptr});
}

- (void)lc32_guestShow {
    // Some legacy games report loading/network errors from a worker thread.
    // Modern alert windows must attach to their scene on the main thread.
    // Schedule only guest show requests; native UIKit calls remain untouched.
    void (^show)(void) = ^{
        if(self.numberOfButtons == 0) {
            // Prevent non-dismissible legacy alerts from deadlocking the user.
            [self addButtonWithTitle:@"OK"];
        }
        const SEL original = @selector(show);
        ((void (*)(id, SEL))LC32NativeHostMethod(self, original))(self, original);
    };
    if(NSThread.isMainThread) show();
    else dispatch_async(dispatch_get_main_queue(), show);
}
@end

#if LC32_UIKIT_COMPATIBILITY
#import "LC32LegacyRotation.h"
#endif

static NSInteger LC32DisplayLinkFPSCap(void) {
    const char *env = getenv("LC32_LIMIT_FPS");
    if(env && env[0] != '\0') {
        char *end = nullptr;
        long parsed = strtol(env, &end, 10);
        if(end != env && parsed >= 0 && parsed <= 120) {
            return static_cast<NSInteger>(parsed);
        }
    }
    return 60;
}

static NSInteger LC32ClampDisplayLinkFPS(NSInteger desiredFPS) {
    NSInteger cap = LC32DisplayLinkFPSCap();
    if(cap == 0) return 0; // Explicitly opted out of clamping.
    NSInteger base = desiredFPS > 0 ? desiredFPS : 60;
    return base > cap ? cap : base;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@implementation CADisplayLink (LC32GuestInitialPresentation)
+ (void)load {
    LC32RegisterHostSelectorHook(object_getClass(self), @selector(displayLinkWithTarget:selector:),
        {@selector(lc32_guestDisplayLinkWithTarget:selector:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setFrameInterval:),
        {@selector(lc32_guestSetFrameInterval:), nullptr});
}
+ (CADisplayLink *)lc32_guestDisplayLinkWithTarget:(id)target selector:(SEL)action {
#if LC32_UIKIT_COMPATIBILITY
    target = LC32LegacyStartupDisplayLinkTarget(target, &action);
#endif
    SEL original = @selector(displayLinkWithTarget:selector:);
    using Factory = CADisplayLink *(*)(id, SEL, id, SEL);
    CADisplayLink *link = ((Factory)LC32NativeHostMethod(self, original))(
        self, original, target, action);
    if(link) {
        NSInteger fps = LC32ClampDisplayLinkFPS(60);
        if(fps > 0) {
            link.preferredFramesPerSecond = fps;
        }
    }
    return link;
}
- (void)lc32_guestSetFrameInterval:(NSInteger)frameInterval {
    NSInteger cap = LC32DisplayLinkFPSCap();
    if(cap == 0) {
        const SEL original = @selector(setFrameInterval:);
        using Setter = void (*)(id, SEL, NSInteger);
        ((Setter)LC32NativeHostMethod(self, original))(self, original, frameInterval);
        return;
    }
    NSInteger safeInterval = frameInterval > 1 ? frameInterval : 1;
    NSInteger desired = 60 / safeInterval;
    if(desired < 1) desired = 1;
    self.preferredFramesPerSecond = LC32ClampDisplayLinkFPS(desired);
}
@end
#pragma clang diagnostic pop

#if LC32_UIKIT_COMPATIBILITY
@interface LC32GuestViewMutationHooks : NSObject
@end
@implementation LC32GuestViewMutationHooks
+ (void)load {
    // Run after the complete guest setter (including native subclass overrides),
    // never for setters issued by UIKit's own layout or compatibility code.
    auto geometryChanged = [](id view, const uint64_t *) {
        LC32UIKitScheduleLegacyOverlayLayout(view, nil);
    };
    const SEL geometry[] = {@selector(setTransform:), @selector(setBounds:),
        @selector(setCenter:), @selector(setFrame:)};
    for(SEL selector : geometry)
        LC32RegisterHostSelectorHook(UIView.class, selector, {nullptr, geometryChanged});
    LC32RegisterHostSelectorHook(UIView.class, @selector(addSubview:),
        {nullptr, [](id view, const uint64_t *args) {
            LC32UIKitScheduleLegacyOverlayLayout(view, (__bridge id)(void *)(uintptr_t)args[0]);
        }});
    LC32RegisterHostSelectorHook(UIView.class, @selector(setAutoresizingMask:),
        {nullptr, [](id view, const uint64_t *) {
            LC32UIKitDidSetGuestAutoresizingMask(view);
        }});
}
@end
#endif
