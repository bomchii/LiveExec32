#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <initializer_list>
#include <mach-o/loader.h>
#include <ptrauth.h>
#include <stdint.h>
#include <string.h>

@interface UIViewController (LC32LegacyPresentation)
- (void)presentViewController:(UIViewController *)presented
              withTransition:(int)transition completion:(void (^)(void))completion;
- (void)_windowControllerBasedPresentViewController:(UIViewController *)presented
                                    withTransition:(int)transition completion:(void (^)(void))completion;
- (void)_didFinishDismissTransition:(UIViewController *)dismissed;
- (id)_transitionCoordinator;
@end

struct LC32AlertBuildVersion { uint32_t platform, version; };
extern "C" bool dyld_program_sdk_at_least(LC32AlertBuildVersion version);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface LC32AlertViewDelegateProxy : NSObject <UIAlertViewDelegate>
@property(nonatomic, weak) id<UIAlertViewDelegate> target;
@property(nonatomic, weak) UIAlertView *alertView;
@end
#pragma clang diagnostic pop

namespace {
struct NativeMethod {
    Class owner;
    SEL selector;
    Method method;
    IMP original;
};

NativeMethod alertPolicy, publicPresent, modernPresent, viewInit, viewHosting;
NativeMethod windowPolicy, publicDismiss, privateDismiss, finishDismiss, finishDismissWithController;
NativeMethod transitionCoordinator;
NativeMethod alertAnimator, builtinDelegate, builtinDuration, builtinAnimator;
NativeMethod textEffectsSceneBounds;
NativeMethod alertViewDismiss;
const void *kLC32EarlyDismissPendingKey = &kLC32EarlyDismissPendingKey;
const void *kLC32AlertDidPresentKey = &kLC32AlertDidPresentKey;
const void *kLC32AlertDelegateProxyKey = &kLC32AlertDelegateProxyKey;
const void *kLC32AlertProgrammaticDismissKey = &kLC32AlertProgrammaticDismissKey;

void *CodeAddress(void *address) {
#if __has_feature(ptrauth_calls)
    return ptrauth_strip(address, ptrauth_key_function_pointer);
#else
    return address;
#endif
}

bool Prepare(NativeMethod &entry, Class owner, const char *name,
             const char *result, std::initializer_list<const char *> arguments,
             void *nativeImage) {
    if(!owner) return false;
    entry.owner = owner;
    entry.selector = sel_registerName(name);
    entry.method = class_getInstanceMethod(owner, entry.selector);
    if(!entry.method || method_getNumberOfArguments(entry.method) != arguments.size() + 2)
        return false;
    char type[128];
    method_getReturnType(entry.method, type, sizeof(type));
    if(strcmp(type, result)) return false;
    unsigned index = 2;
    for(const char *argument : arguments) {
        method_getArgumentType(entry.method, index++, type, sizeof(type));
        if(strcmp(type, argument)) return false;
    }
    entry.original = method_getImplementation(entry.method);
    void *address = CodeAddress((void *)entry.original);
    Dl_info info = {};
    // Require native method boundaries, not a previously installed trampoline.
    // Return-address classification below must never broaden to arbitrary code.
    return dladdr(address, &info) && info.dli_fbase == nativeImage && info.dli_saddr == address;
}

void Replace(const NativeMethod &entry, IMP replacement) {
    class_replaceMethod(entry.owner, entry.selector, replacement,
        method_getTypeEncoding(entry.method));
}

// UIKit's policy helper tail-calls this UIWindow class method. Select a modern
// branch only in the exact original native method currently handling an alert.
// Other policy reads, including window rotation/layout, retain the real SDK.
thread_local void *policyCaller;
struct PolicyScope {
    void *previous = policyCaller;
    PolicyScope(BOOL alert, const NativeMethod &method) {
        policyCaller = alert ? CodeAddress((void *)method.original) : nullptr;
    }
    ~PolicyScope() { policyCaller = previous; }
    PolicyScope(const PolicyScope &) = delete;
    PolicyScope &operator=(const PolicyScope &) = delete;
};

BOOL IsSystemKeyboardWindow(UIWindow *window) {
    if(!window) return NO;
    Class textEffectsClass = NSClassFromString(@"UITextEffectsWindow");
    if(textEffectsClass && [window isKindOfClass:textEffectsClass]) return YES;
    Class remoteKeyboardClass = NSClassFromString(@"UIRemoteKeyboardWindow");
    if(remoteKeyboardClass && [window isKindOfClass:remoteKeyboardClass]) return YES;
    NSString *className = NSStringFromClass([window class]);
    return [className isEqualToString:@"UITextEffectsWindow"] ||
           [className isEqualToString:@"UIRemoteKeyboardWindow"];
}

__attribute__((noinline)) BOOL TransformPolicy(id self, SEL selector) {
    if([self isKindOfClass:UIWindow.class] && IsSystemKeyboardWindow((UIWindow *)self)) {
        return ((BOOL (*)(id, SEL))windowPolicy.original)(self, selector);
    }
    if(policyCaller) {
        void *returnPC = CodeAddress(__builtin_extract_return_addr(__builtin_return_address(0)));
        Dl_info info = {};
        // Look inside the calling instruction, not the next function boundary.
        if(dladdr((void *)((uintptr_t)returnPC - 1), &info) && info.dli_saddr == policyCaller)
            return YES;
    }
    return ((BOOL (*)(id, SEL))windowPolicy.original)(self, selector);
}

BOOL IsAlert(id object) { return [object isKindOfClass:UIAlertController.class]; }

BOOL DismissesAlert(UIViewController *controller) {
    // An ordinary child presented by an alert is not an alert dismissal.
    UIViewController *child = controller.presentedViewController;
    return IsAlert(child ?: controller);
}

BOOL BuiltinAnimatesAlert(id animator) {
    id delegate = ((id (*)(id, SEL))objc_msgSend)(animator, builtinDelegate.selector);
    return [delegate isKindOfClass:UIPresentationController.class] &&
        IsAlert([(UIPresentationController *)delegate presentedViewController]);
}

void CleanupOrphanedAlertWindows(void) {
    Class shimWindowClass = NSClassFromString(@"_UIAlertControllerShimPresenterWindow");
    if(!shimWindowClass) return;
    UIApplication *app = UIApplication.sharedApplication;
    if(!app) return;

    NSMutableArray<UIWindow *> *allWindows = [NSMutableArray array];
    for(UIScene *scene in app.connectedScenes) {
        if([scene isKindOfClass:UIWindowScene.class]) {
            [allWindows addObjectsFromArray:((UIWindowScene *)scene).windows];
        }
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if(allWindows.count == 0 && app.windows.count > 0) {
        [allWindows addObjectsFromArray:app.windows];
    }
#pragma clang diagnostic pop

    UIWindow *fallbackKeyWindow = nil;
    for(UIWindow *window in allWindows) {
        if(![window isKindOfClass:shimWindowClass] &&
                !IsSystemKeyboardWindow(window) && !window.hidden &&
                window.windowLevel == UIWindowLevelNormal) {
            fallbackKeyWindow = window;
            break;
        }
    }

    for(UIWindow *window in allWindows) {
        if(![window isKindOfClass:shimWindowClass]) continue;
        UIViewController *root = window.rootViewController;
        UIViewController *presented = root.presentedViewController;
        BOOL hasActiveAlert = presented && IsAlert(presented) &&
            !presented.isBeingDismissed && presented.view.window != nil;
        if(!hasActiveAlert && !window.hidden) {
            BOOL wasKey = window.isKeyWindow;
            window.hidden = YES;
            if(wasKey && fallbackKeyWindow) {
                [fallbackKeyWindow makeKeyWindow];
            }
        }
    }
}

void ScheduleOrphanedAlertWindowCleanup(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        CleanupOrphanedAlertWindows();
    });
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            CleanupOrphanedAlertWindows();
        });
}

void DismissAlertViewSafely(id self, SEL selector, NSInteger buttonIndex, BOOL animated) {
    __weak id weakSelf = self;
    void (^doDismiss)(void) = ^{
        id strongSelf = weakSelf;
        if(!strongSelf) return;
        objc_setAssociatedObject(strongSelf, kLC32EarlyDismissPendingKey,
            @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(strongSelf, kLC32AlertProgrammaticDismissKey,
            @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        if([strongSelf isKindOfClass:UIAlertView.class]) {
            UIAlertView *alertView = (UIAlertView *)strongSelf;
            id currentDelegate = alertView.delegate;
            if(currentDelegate && ![currentDelegate isKindOfClass:LC32AlertViewDelegateProxy.class]) {
                LC32AlertViewDelegateProxy *proxy = [LC32AlertViewDelegateProxy new];
                proxy.target = currentDelegate;
                proxy.alertView = alertView;
                objc_setAssociatedObject(alertView, kLC32AlertDelegateProxyKey,
                    proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                alertView.delegate = proxy;
            }
        }
#pragma clang diagnostic pop
        ((void (*)(id, SEL, NSInteger, BOOL))alertViewDismiss.original)(
            strongSelf, selector, buttonIndex, animated);
        // Keep kLC32AlertProgrammaticDismissKey set if dismissal is animated;
        // alertView:didDismissWithButtonIndex: clears it once callbacks finish.
        ScheduleOrphanedAlertWindowCleanup();
    };
    if(NSThread.isMainThread) {
        doDismiss();
    } else {
        dispatch_async(dispatch_get_main_queue(), doDismiss);
    }
}

BOOL UseModernAlertPolicy(id, SEL) { return YES; }

void ResumeLegacyPresentation(UIViewController *self, SEL, UIViewController *presented,
                              int transition, void (^completion)(void)) {
    [self presentViewController:presented withTransition:transition completion:completion];
}

void RestoreDelayedPresentation(void) {
    Class controller = UIViewController.class;
    SEL resume = @selector(_windowControllerBasedPresentViewController:withTransition:completion:);
    if([controller instancesRespondToSelector:resume]) return;
    Method present = class_getInstanceMethod(controller,
        @selector(presentViewController:withTransition:completion:));
    if(!present) return;
    // iOS 15 inlined the old method into presentViewController:withTransition:
    // completion:, but its delayed-presentation branch still builds an
    // NSInvocation for the removed selector (e.g. Game Center authentication).
    // Restore only that entry point, including its native argument encoding.
    class_addMethod(controller, resume, (IMP)ResumeLegacyPresentation,
        method_getTypeEncoding(present));
}

// Under a pre-iOS-8 SDK UIKit presents through its old window-controller path.
// On an iPad (iPadOS 18) that path still builds a page or form sheet's dimming
// view and UIDropShadowView in the window but never adds the presented view to
// them (no superview, zero frame, no presentation controller), leaving the app
// under an empty dimming view that takes every touch (Collapse 'Em All).
// Present page and form sheets full screen on both iPhone and iPad.
void PresentSheetFullScreen(UIViewController *presented) {
    if(!presented) return;
    const UIModalPresentationStyle style = presented.modalPresentationStyle;
    if(style != UIModalPresentationPageSheet && style != UIModalPresentationFormSheet)
        return;
    presented.modalPresentationStyle = UIModalPresentationFullScreen;
    static int remaining = 10;
    if(remaining > 0) {
        remaining--;
        fprintf(stderr, "LC32: %s presented full screen instead of a %s sheet\n",
            class_getName(object_getClass(presented)),
            style == UIModalPresentationPageSheet ? "page" : "form");
    }
}

void Present(id self, SEL selector, UIViewController *presented, BOOL animated,
             void (^completion)(void)) {
    // Suppress an enclosing alert scope if user completion code starts a new
    // presentation synchronously. This method needs no policy override itself.
    PolicyScope scope(NO, publicPresent);
    if(!IsAlert(presented)) {
        PresentSheetFullScreen(presented);
        ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))publicPresent.original)(
            self, selector, presented, animated, completion);
        return;
    }
    if(UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        UIAlertController *alertController = (UIAlertController *)presented;
        if(alertController.preferredStyle == UIAlertControllerStyleActionSheet) {
            UIPopoverPresentationController *popover =
                alertController.popoverPresentationController;
            if(popover && !popover.sourceView && !popover.barButtonItem) {
                UIView *anchorView = [self isKindOfClass:UIViewController.class]
                    ? ((UIViewController *)self).view : nil;
                if(!anchorView.window) {
                    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
                        if(![scene isKindOfClass:UIWindowScene.class]) continue;
                        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
                            if(!window.hidden && !IsSystemKeyboardWindow(window)) {
                                anchorView = window;
                                break;
                            }
                        }
                        if(anchorView.window) break;
                    }
                }
                if(anchorView) {
                    popover.sourceView = anchorView;
                    popover.sourceRect = CGRectMake(
                        CGRectGetMidX(anchorView.bounds),
                        CGRectGetMidY(anchorView.bounds), 1.0, 1.0);
                    popover.permittedArrowDirections = 0;
                }
            }
        }
    }
    void (^modernCompletion)(BOOL) = nil;
    if(completion) modernCompletion = ^(BOOL) { completion(); };
    ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(BOOL)))objc_msgSend)(
        self, modernPresent.selector, presented, animated, modernCompletion);
}

typedef id (*ViewInitializer)(id __attribute__((ns_consumed)), SEL, CGRect)
    __attribute__((ns_returns_retained));
id InitializeAlertView(id self __attribute__((ns_consumed)), SEL selector,
                       CGRect frame) __attribute__((ns_returns_retained));
id InitializeAlertView(id self __attribute__((ns_consumed)), SEL selector, CGRect frame) {
    self = ((ViewInitializer)viewInit.original)(self, selector, frame);
    if(self) {
        // Match this native alert root's modern initialization. Its pre-iOS-8
        // host/autoresizing setup otherwise stretches an empty action-sheet
        // header across the window. Stop hosting before setting TAMIC to NO.
        ((void (*)(id, SEL, BOOL))objc_msgSend)(self, viewHosting.selector, NO);
        [(UIView *)self setTranslatesAutoresizingMaskIntoConstraints:NO];
        [(UIView *)self setAutoresizingMask:UIViewAutoresizingNone];
    }
    return self;
}

void Dismiss(UIViewController *self, SEL selector, int transition, void (^completion)(void)) {
    if(!self) {
        if(completion) completion();
        return;
    }
    BOOL isAlert = DismissesAlert(self);
    PolicyScope scope(isAlert, publicDismiss);
    @try {
        ((void (*)(id, SEL, int, void (^)(void)))publicDismiss.original)(
            self, selector, transition, completion);
    } @catch (NSException *exception) {
        NSLog(@"LC32: Guarded legacy modal dismiss exception on %@: %@", self, exception);
        if(completion) completion();
    }
    if(isAlert) {
        ScheduleOrphanedAlertWindowCleanup();
    }
}

void DismissFrom(UIViewController *self, SEL selector, int transition,
                 UIViewController *from, void (^completion)(void)) {
    if(!self) {
        if(completion) completion();
        return;
    }
    BOOL isAlert = from ? IsAlert(from) : DismissesAlert(self);
    PolicyScope scope(isAlert, privateDismiss);
    @try {
        ((void (*)(id, SEL, int, UIViewController *, void (^)(void)))privateDismiss.original)(
            self, selector, transition, from, completion);
    } @catch (NSException *exception) {
        NSLog(@"LC32: Guarded legacy modal dismissFrom exception on %@: %@", self, exception);
        if(completion) completion();
    }
    if(isAlert) {
        ScheduleOrphanedAlertWindowCleanup();
    }
}

void FinishDismiss(UIViewController *self, SEL selector) {
    if(!self) return;
    BOOL isAlert = DismissesAlert(self);
    PolicyScope scope(isAlert, finishDismiss);
    @try {
        ((void (*)(id, SEL))finishDismiss.original)(self, selector);
    } @catch (NSException *exception) {
        NSLog(@"LC32: Guarded legacy finishDismiss exception on %@: %@", self, exception);
    }
    if(isAlert) {
        ScheduleOrphanedAlertWindowCleanup();
    }
}

void FinishDismissWithController(UIViewController *self, SEL selector, UIViewController *dismissed) {
    if(!self) return;
    // Newer UIKit passes the dismissed child explicitly; the old no-argument
    // selector is only a notification there. Older releases use the latter.
    BOOL isAlert = IsAlert(dismissed);
    PolicyScope scope(isAlert, finishDismissWithController);
    @try {
        ((void (*)(id, SEL, UIViewController *))finishDismissWithController.original)(self, selector, dismissed);
    } @catch (NSException *exception) {
        NSLog(@"LC32: Guarded legacy finishDismissWithController exception on %@: %@", self, exception);
    }
    if(isAlert) {
        ScheduleOrphanedAlertWindowCleanup();
    }
}

// Modern alert presentations run through UIPresentationController, whose active
// transition coordinator is only queried when _transitionCoordinator takes its
// modern policy branch. Under a pre-iOS-8 SDK it looks up UIWindowController's
// legacy transition controller instead and returns nil, so
// _UIAlertControllerShimPresenter skips animateAlongsideTransition:completion:
// and dismisses while the alert is still presenting, leaving short-lived
// UIAlertView spinners stuck on screen (Scribble Hero).
id TransitionCoordinator(UIViewController *self, SEL selector) {
    PolicyScope scope(DismissesAlert(self), transitionCoordinator);
    return ((id (*)(id, SEL))transitionCoordinator.original)(self, selector);
}

// Scope modern scene bounds to native UITextEffectsWindow operations so a
// focused text field shows its keyboard cleanly under a spoofed pre-iOS-8 SDK
// (pengubow/LiveExec32 6cc88e8).
CGRect TextEffectsSceneBounds(id self, SEL selector) {
    PolicyScope scope(YES, textEffectsSceneBounds);
    return ((CGRect (*)(id, SEL))textEffectsSceneBounds.original)(self, selector);
}

void AnimateAlert(id self, SEL selector, id<UIViewControllerContextTransitioning> context,
                   void (^completion)(BOOL)) {
    BOOL alert = IsAlert([context viewControllerForKey:UITransitionContextFromViewControllerKey]) ||
        IsAlert([context viewControllerForKey:UITransitionContextToViewControllerKey]);
    PolicyScope scope(alert, alertAnimator);
    // The modern context deliberately returns no underlying presenter view.
    // The legacy animator instead grabs toViewController.view during dismissal,
    // reparents it into its temporary container and leaves the app invisible.
    ((void (*)(id, SEL, id, void (^)(BOOL)))alertAnimator.original)(self, selector, context, completion);
}

CGFloat BuiltinDuration(id self, SEL selector, int transition) {
    PolicyScope scope(BuiltinAnimatesAlert(self), builtinDuration);
    return ((CGFloat (*)(id, SEL, int))builtinDuration.original)(self, selector, transition);
}

void AnimateBuiltin(id self, SEL selector, id context) {
    PolicyScope scope(BuiltinAnimatesAlert(self), builtinAnimator);
    // Native nonanimated alerts use this animator too. Both its duration and
    // animation phases must use the modern context, not legacy view/delegate
    // callbacks that a UIAlertController presentation controller cannot serve.
    ((void (*)(id, SEL, id))builtinAnimator.original)(self, selector, context);
}

bool PrepareHooks(void) {
    Dl_info image = {};
    if(!dladdr((__bridge const void *)UIViewController.class, &image)) return false;
    void *nativeImage = image.dli_fbase;
    Class controller = UIViewController.class;
    Class alertView = NSClassFromString(@"_UIAlertControllerPhoneTVMacView");
    Class animator = NSClassFromString(@"_UIAlertControllerAnimatedTransitioning");
    Class builtin = NSClassFromString(@"UIViewControllerBuiltinTransitionViewAnimator");
    if(!Prepare(alertPolicy, object_getClass(UIAlertController.class), "_shouldUsePresentationController", "B", {}, nativeImage) ||
       !Prepare(publicPresent, controller, "presentViewController:animated:completion:", "v", {"@", "B", "@?"}, nativeImage) ||
       !Prepare(modernPresent, controller, "_presentViewController:animated:completion:", "v", {"@", "B", "@?"}, nativeImage) ||
       !Prepare(viewInit, alertView, "initWithFrame:", "@", {@encode(CGRect)}, nativeImage) ||
       !Prepare(viewHosting, alertView, "_setHostsLayoutEngine:", "v", {"B"}, nativeImage) ||
       !Prepare(windowPolicy, object_getClass(UIWindow.class), "_transformLayerRotationsAreEnabled", "B", {}, nativeImage) ||
       !Prepare(publicDismiss, controller, "dismissViewControllerWithTransition:completion:", "v", {"i", "@?"}, nativeImage) ||
       !Prepare(privateDismiss, controller, "_dismissViewControllerWithTransition:from:completion:", "v", {"i", "@", "@?"}, nativeImage) ||
       !Prepare(finishDismiss, controller, "_didFinishDismissTransition", "v", {}, nativeImage) ||
       !Prepare(alertAnimator, animator, "_animateTransition:completionBlock:", "v", {"@", "@?"}, nativeImage) ||
       !Prepare(builtinDelegate, builtin, "delegate", "@", {}, nativeImage) ||
       !Prepare(builtinDuration, builtin, "durationForTransition:", @encode(CGFloat), {"i"}, nativeImage) ||
       !Prepare(builtinAnimator, builtin, "animateTransition:", "v", {"@"}, nativeImage)) return false;
    if([controller instancesRespondToSelector:@selector(_didFinishDismissTransition:)] &&
       !Prepare(finishDismissWithController, controller, "_didFinishDismissTransition:", "v", {"@"}, nativeImage))
        return false;
    if([controller instancesRespondToSelector:@selector(_transitionCoordinator)] &&
       !Prepare(transitionCoordinator, controller, "_transitionCoordinator", "@", {}, nativeImage))
        return false;
    return true;
}
} // namespace

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@implementation LC32AlertViewDelegateProxy
- (BOOL)respondsToSelector:(SEL)aSelector {
    if(aSelector == @selector(didPresentAlertView:) ||
       aSelector == @selector(alertView:clickedButtonAtIndex:) ||
       aSelector == @selector(alertView:willDismissWithButtonIndex:) ||
       aSelector == @selector(alertView:didDismissWithButtonIndex:)) {
        return [super respondsToSelector:aSelector] || [self.target respondsToSelector:aSelector];
    }
    return [self.target respondsToSelector:aSelector] || [super respondsToSelector:aSelector];
}
- (id)forwardingTargetForSelector:(SEL)aSelector {
    return self.target;
}
- (void)didPresentAlertView:(UIAlertView *)alertView {
    objc_setAssociatedObject(alertView, kLC32AlertDidPresentKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if([self.target respondsToSelector:@selector(didPresentAlertView:)]) {
        [self.target didPresentAlertView:alertView];
    }
}
- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)buttonIndex {
    // Programmatic dismissWithClickedButtonIndex:animated: must never fire clickedButtonAtIndex:.
    if([objc_getAssociatedObject(alertView, kLC32AlertProgrammaticDismissKey) boolValue]) {
        return;
    }
    if([self.target respondsToSelector:@selector(alertView:clickedButtonAtIndex:)]) {
        [self.target alertView:alertView clickedButtonAtIndex:buttonIndex];
    }
}
- (void)alertView:(UIAlertView *)alertView willDismissWithButtonIndex:(NSInteger)buttonIndex {
    if(![objc_getAssociatedObject(alertView, kLC32AlertDidPresentKey) boolValue]) {
        objc_setAssociatedObject(alertView, kLC32AlertDidPresentKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if([self.target respondsToSelector:@selector(didPresentAlertView:)]) {
            [self.target didPresentAlertView:alertView];
        }
    }
    if([self.target respondsToSelector:@selector(alertView:willDismissWithButtonIndex:)]) {
        [self.target alertView:alertView willDismissWithButtonIndex:buttonIndex];
    }
}
- (void)alertView:(UIAlertView *)alertView didDismissWithButtonIndex:(NSInteger)buttonIndex {
    if(![objc_getAssociatedObject(alertView, kLC32AlertDidPresentKey) boolValue]) {
        objc_setAssociatedObject(alertView, kLC32AlertDidPresentKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if([self.target respondsToSelector:@selector(didPresentAlertView:)]) {
            [self.target didPresentAlertView:alertView];
        }
    }
    objc_setAssociatedObject(alertView, kLC32AlertProgrammaticDismissKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if([self.target respondsToSelector:@selector(alertView:didDismissWithButtonIndex:)]) {
        [self.target alertView:alertView didDismissWithButtonIndex:buttonIndex];
    }
}
@end
#pragma clang diagnostic pop

@interface LC32LegacyAlerts : NSObject
@end
@implementation LC32LegacyAlerts
+ (void)load {
    if(dyld_program_sdk_at_least({PLATFORM_IOS, 0x00080000})) return;
    // This missing-selector repair does not depend on the alert-specific
    // presentation/layout hooks being available on this UIKit release.
    RestoreDelayedPresentation();
    // Presentation, layout and dismissal are a matched native flow. Install
    // nothing if this UIKit version (or an earlier hook) lacks a prerequisite.
    if(!PrepareHooks()) return;
    // UIAlertView presents through a native, separate window. The modern
    // presentation controller lays out in window coordinates, so that window
    // must rotate its backing rather than only its root controller's view.
    // Override the subclass policy, leaving every game window's SDK policy
    // unchanged. UIKit supplies the geometry and touch-coordinate conversion.
    NativeMethod shimWindowPolicy = {};
    Dl_info nativeImage = {};
    dladdr((__bridge const void *)UIViewController.class, &nativeImage);
    if(Prepare(shimWindowPolicy,
               object_getClass(NSClassFromString(@"_UIAlertControllerShimPresenterWindow")),
               "_transformLayerRotationsAreEnabled", "B", {}, nativeImage.dli_fbase))
        Replace(shimWindowPolicy, (IMP)UseModernAlertPolicy);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if(Prepare(alertViewDismiss,
               UIAlertView.class,
               "dismissWithClickedButtonIndex:animated:",
               "v", {@encode(NSInteger), "B"}, nativeImage.dli_fbase))
        Replace(alertViewDismiss, (IMP)DismissAlertViewSafely);
#pragma clang diagnostic pop
    Replace(alertPolicy, (IMP)UseModernAlertPolicy);
    Replace(publicPresent, (IMP)Present);
    Replace(viewInit, (IMP)InitializeAlertView);
    Replace(windowPolicy, (IMP)TransformPolicy);
    Replace(publicDismiss, (IMP)Dismiss);
    Replace(privateDismiss, (IMP)DismissFrom);
    Replace(finishDismiss, (IMP)FinishDismiss);
    if(finishDismissWithController.method)
        Replace(finishDismissWithController, (IMP)FinishDismissWithController);
    if(transitionCoordinator.method)
        Replace(transitionCoordinator, (IMP)TransitionCoordinator);
    if(Prepare(textEffectsSceneBounds,
               NSClassFromString(@"UITextEffectsWindow"),
               "_sceneBounds", @encode(CGRect), {}, nativeImage.dli_fbase))
        Replace(textEffectsSceneBounds, (IMP)TextEffectsSceneBounds);
    Replace(alertAnimator, (IMP)AnimateAlert);
    Replace(builtinDuration, (IMP)BuiltinDuration);
    Replace(builtinAnimator, (IMP)AnimateBuiltin);
}
@end
