#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import "../LC32/bridge.h"
#import "../LC32/host_selector_hooks.h"
#import "LegacyNibLoading.h"
#include <cstdio>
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

static BOOL LC32HostHasInfoUsageDescription(NSString *key) {
    id description = [NSBundle.mainBundle objectForInfoDictionaryKey:key];
    return [description isKindOfClass:NSString.class] &&
           [(NSString *)description length] > 0;
}

static UIView *LC32FallbackPresentationView(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindow *window = nil;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    window = app.keyWindow;
    if(!window) window = app.windows.firstObject;
#pragma clang diagnostic pop
    if(!window) {
        if(@available(iOS 13.0, *)) {
            for(UIScene *scene in app.connectedScenes) {
                if([scene isKindOfClass:UIWindowScene.class]) {
                    UIWindowScene *windowScene = (UIWindowScene *)scene;
                    for(UIWindow *candidate in windowScene.windows) {
                        if(candidate.isKeyWindow) {
                            window = candidate;
                            break;
                        }
                        if(!window) window = candidate;
                    }
                    if(window) break;
                }
            }
        }
    }
    return window.rootViewController.view ?: window;
}

static void LC32RunOnMainThread(void (^block)(void)) {
    if(!block) return;
    if(NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}

static void LC32ApplyLegacyDatePickerStyle(id picker) {
    SEL setStyle = @selector(setPreferredDatePickerStyle:);
    if(picker && [picker respondsToSelector:setStyle]) {
        // UIDatePickerStyleWheels == 1 on iOS 13.4+
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            picker, setStyle, (NSInteger)1);
    }
}

@interface UIDatePicker (LC32LegacyDatePickerStyle)
- (instancetype)lc32_guestInitWithFrame:(CGRect)frame;
- (instancetype)lc32_guestInitWithCoder:(NSCoder *)coder;
@end

@implementation UIDatePicker (LC32LegacyDatePickerStyle)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:),
        {@selector(lc32_guestInitWithFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_guestInitWithCoder:), nullptr});
}
- (instancetype)lc32_guestInitWithFrame:(CGRect)frame {
    const SEL original = @selector(initWithFrame:);
    using InitFrame = id (*)(id, SEL, CGRect);
    id result = ((InitFrame)LC32NativeHostMethod(self, original))(
        self, original, frame);
    LC32ApplyLegacyDatePickerStyle(result);
    return result;
}
- (instancetype)lc32_guestInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitCoder = id (*)(id, SEL, NSCoder *);
    id result = ((InitCoder)LC32NativeHostMethod(self, original))(
        self, original, coder);
    LC32ApplyLegacyDatePickerStyle(result);
    return result;
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface UIActionSheet (LC32LegacyActionSheetPresentation)
- (void)lc32_guestShowInView:(UIView *)view;
- (void)lc32_guestShowFromToolbar:(UIToolbar *)toolbar;
- (void)lc32_guestShowFromTabBar:(UITabBar *)tabBar;
- (void)lc32_guestShowFromRect:(CGRect)rect
                        inView:(UIView *)view
                      animated:(BOOL)animated;
@end

@implementation UIActionSheet (LC32LegacyActionSheetPresentation)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(showInView:),
        {@selector(lc32_guestShowInView:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(showFromToolbar:),
        {@selector(lc32_guestShowFromToolbar:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(showFromTabBar:),
        {@selector(lc32_guestShowFromTabBar:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(showFromRect:inView:animated:),
        {@selector(lc32_guestShowFromRect:inView:animated:), nullptr});
}
- (void)lc32_guestShowInView:(UIView *)view {
    LC32RunOnMainThread(^{
        UIView *targetView = view ?: LC32FallbackPresentationView();
        if(!targetView) return;
        const SEL original = @selector(showInView:);
        using ShowInView = void (*)(id, SEL, UIView *);
        ((ShowInView)LC32NativeHostMethod(self, original))(
            self, original, targetView);
    });
}
- (void)lc32_guestShowFromToolbar:(UIToolbar *)toolbar {
    LC32RunOnMainThread(^{
        if(toolbar) {
            const SEL original = @selector(showFromToolbar:);
            using ShowFromToolbar = void (*)(id, SEL, UIToolbar *);
            ((ShowFromToolbar)LC32NativeHostMethod(self, original))(
                self, original, toolbar);
            return;
        }
        UIView *targetView = LC32FallbackPresentationView();
        if(!targetView) return;
        const SEL fallback = @selector(showInView:);
        using ShowInView = void (*)(id, SEL, UIView *);
        ((ShowInView)LC32NativeHostMethod(self, fallback))(
            self, fallback, targetView);
    });
}
- (void)lc32_guestShowFromTabBar:(UITabBar *)tabBar {
    LC32RunOnMainThread(^{
        if(tabBar) {
            const SEL original = @selector(showFromTabBar:);
            using ShowFromTabBar = void (*)(id, SEL, UITabBar *);
            ((ShowFromTabBar)LC32NativeHostMethod(self, original))(
                self, original, tabBar);
            return;
        }
        UIView *targetView = LC32FallbackPresentationView();
        if(!targetView) return;
        const SEL fallback = @selector(showInView:);
        using ShowInView = void (*)(id, SEL, UIView *);
        ((ShowInView)LC32NativeHostMethod(self, fallback))(
            self, fallback, targetView);
    });
}
- (void)lc32_guestShowFromRect:(CGRect)rect
                        inView:(UIView *)view
                      animated:(BOOL)animated {
    LC32RunOnMainThread(^{
        UIView *targetView = view ?: LC32FallbackPresentationView();
        if(!targetView) return;
        const SEL original = @selector(showFromRect:inView:animated:);
        using ShowFromRect = void (*)(id, SEL, CGRect, UIView *, BOOL);
        ((ShowFromRect)LC32NativeHostMethod(self, original))(
            self, original, rect, targetView, animated);
    });
}
@end

@interface NSObject (LC32LegacyPopoverPresentation)
- (void)lc32_guestPresentPopoverFromRect:(CGRect)rect
                                  inView:(UIView *)view
                permittedArrowDirections:(UIPopoverArrowDirection)arrowDirections
                                animated:(BOOL)animated;
- (void)lc32_guestPresentPopoverFromBarButtonItem:(UIBarButtonItem *)item
                         permittedArrowDirections:(UIPopoverArrowDirection)arrowDirections
                                         animated:(BOOL)animated;
@end

@implementation NSObject (LC32LegacyPopoverPresentation)
- (void)lc32_guestPresentPopoverFromRect:(CGRect)rect
                                  inView:(UIView *)view
                permittedArrowDirections:(UIPopoverArrowDirection)arrowDirections
                                animated:(BOOL)animated {
    LC32RunOnMainThread(^{
        if(UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
            return;
        }
        UIView *targetView = view ?: LC32FallbackPresentationView();
        if(!targetView || !targetView.window) return;
        const SEL original =
            @selector(presentPopoverFromRect:inView:permittedArrowDirections:animated:);
        using PresentRect =
            void (*)(id, SEL, CGRect, UIView *, UIPopoverArrowDirection, BOOL);
        ((PresentRect)LC32NativeHostMethod(self, original))(
            self, original, rect, targetView, arrowDirections, animated);
    });
}
- (void)lc32_guestPresentPopoverFromBarButtonItem:(UIBarButtonItem *)item
                         permittedArrowDirections:(UIPopoverArrowDirection)arrowDirections
                                         animated:(BOOL)animated {
    LC32RunOnMainThread(^{
        if(!item ||
           UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
            return;
        }
        const SEL original =
            @selector(presentPopoverFromBarButtonItem:permittedArrowDirections:animated:);
        using PresentItem =
            void (*)(id, SEL, UIBarButtonItem *, UIPopoverArrowDirection, BOOL);
        ((PresentItem)LC32NativeHostMethod(self, original))(
            self, original, item, arrowDirections, animated);
    });
}
@end

@interface LC32LegacyPopoverHooks : NSObject
@end

@implementation LC32LegacyPopoverHooks
+ (void)load {
    Class popoverClass = objc_getClass("UIPopoverController");
    if(!popoverClass) return;
    LC32RegisterHostSelectorHook(popoverClass,
        @selector(presentPopoverFromRect:inView:permittedArrowDirections:animated:),
        {@selector(lc32_guestPresentPopoverFromRect:inView:permittedArrowDirections:animated:),
         nullptr});
    LC32RegisterHostSelectorHook(popoverClass,
        @selector(presentPopoverFromBarButtonItem:permittedArrowDirections:animated:),
        {@selector(lc32_guestPresentPopoverFromBarButtonItem:permittedArrowDirections:animated:),
         nullptr});
}
@end
#pragma clang diagnostic pop

@interface UIImagePickerController (LC32TCCAvailabilityGuard)
+ (BOOL)lc32_guestIsSourceTypeAvailable:(UIImagePickerControllerSourceType)sourceType;
@end

@implementation UIImagePickerController (LC32TCCAvailabilityGuard)
+ (void)load {
    LC32RegisterHostSelectorHook(object_getClass(self),
        @selector(isSourceTypeAvailable:),
        {@selector(lc32_guestIsSourceTypeAvailable:), nullptr});
}
+ (BOOL)lc32_guestIsSourceTypeAvailable:(UIImagePickerControllerSourceType)sourceType {
    if(sourceType == UIImagePickerControllerSourceTypeCamera &&
       !LC32HostHasInfoUsageDescription(@"NSCameraUsageDescription")) {
        return NO;
    }
    if((sourceType == UIImagePickerControllerSourceTypePhotoLibrary ||
        sourceType == UIImagePickerControllerSourceTypeSavedPhotosAlbum) &&
       !LC32HostHasInfoUsageDescription(@"NSPhotoLibraryUsageDescription")) {
        return NO;
    }
    const SEL original = @selector(isSourceTypeAvailable:);
    using IsAvailable = BOOL (*)(id, SEL, UIImagePickerControllerSourceType);
    return ((IsAvailable)LC32NativeHostMethod(self, original))(
        self, original, sourceType);
}
@end

@interface LC32LegacyAVAudioSessionHooks : NSObject
@end

static const void *const kLC32AVAudioSessionDelegateKey =
    &kLC32AVAudioSessionDelegateKey;

static id LC32AVAudioSessionDelegate(id self, SEL _cmd) {
    (void)_cmd;
    return objc_getAssociatedObject(self, kLC32AVAudioSessionDelegateKey);
}

static void LC32AVAudioSessionSetDelegate(id self, SEL _cmd, id delegate) {
    (void)_cmd;
    objc_setAssociatedObject(self, kLC32AVAudioSessionDelegateKey,
                             delegate, OBJC_ASSOCIATION_ASSIGN);
}

static BOOL LC32AVAudioSessionInputIsAvailable(id self, SEL _cmd) {
    (void)_cmd;
    SEL modern = @selector(isInputAvailable);
    if(![self respondsToSelector:modern]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(self, modern);
}

static double LC32AVAudioSessionCurrentHardwareSampleRate(id self, SEL _cmd) {
    (void)_cmd;
    SEL modern = @selector(sampleRate);
    if(![self respondsToSelector:modern]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(self, modern);
}

static double LC32AVAudioSessionPreferredHardwareSampleRate(id self, SEL _cmd) {
    (void)_cmd;
    SEL modern = @selector(preferredSampleRate);
    if(![self respondsToSelector:modern]) return 0.0;
    return ((double (*)(id, SEL))objc_msgSend)(self, modern);
}

static BOOL LC32AVAudioSessionSetPreferredHardwareSampleRate(
        id self, SEL _cmd, double sampleRate, NSError **outError) {
    (void)_cmd;
    SEL modern = @selector(setPreferredSampleRate:error:);
    if(![self respondsToSelector:modern]) return NO;
    return ((BOOL (*)(id, SEL, double, NSError **))objc_msgSend)(
        self, modern, sampleRate, outError);
}

static NSInteger LC32AVAudioSessionCurrentHardwareInputChannels(
        id self, SEL _cmd) {
    (void)_cmd;
    SEL modern = @selector(inputNumberOfChannels);
    if(![self respondsToSelector:modern]) return 0;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(self, modern);
}

static NSInteger LC32AVAudioSessionCurrentHardwareOutputChannels(
        id self, SEL _cmd) {
    (void)_cmd;
    SEL modern = @selector(outputNumberOfChannels);
    if(![self respondsToSelector:modern]) return 0;
    return ((NSInteger (*)(id, SEL))objc_msgSend)(self, modern);
}

static BOOL LC32AVAudioSessionSetActiveWithFlags(
        id self, SEL _cmd, BOOL active, NSInteger flags, NSError **outError) {
    (void)_cmd;
    SEL modern = @selector(setActive:withOptions:error:);
    if(![self respondsToSelector:modern]) return NO;
    return ((BOOL (*)(id, SEL, BOOL, NSUInteger, NSError **))objc_msgSend)(
        self, modern, active, static_cast<NSUInteger>(flags), outError);
}

static void LC32AddLegacyMethodIfAbsent(Class cls, SEL sel, IMP imp,
                                        const char *types) {
    if(!cls || !sel || !imp || !types) return;
    if(class_getInstanceMethod(cls, sel)) return;
    class_addMethod(cls, sel, imp, types);
}

@implementation LC32LegacyAVAudioSessionHooks
+ (void)load {
    if(!dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio",
               RTLD_LAZY)) {
        (void)dlopen(
            "/System/Library/Frameworks/AVFoundation.framework/AVFoundation",
            RTLD_LAZY);
    }
    Class avClass = objc_getClass("AVAudioSession");
    if(!avClass) return;

    char boolTypes[16];
    char intTypes[16];
    char doubleTypes[16];
    char setRateTypes[32];
    char setActiveTypes[32];
    snprintf(boolTypes, sizeof(boolTypes), "%s@:", @encode(BOOL));
    snprintf(intTypes, sizeof(intTypes), "%s@:", @encode(NSInteger));
    snprintf(doubleTypes, sizeof(doubleTypes), "%s@:", @encode(double));
    snprintf(setRateTypes, sizeof(setRateTypes), "%s@:%s^@",
             @encode(BOOL), @encode(double));
    snprintf(setActiveTypes, sizeof(setActiveTypes), "%s@:%s%s^@",
             @encode(BOOL), @encode(BOOL), @encode(NSInteger));

    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("delegate"),
        reinterpret_cast<IMP>(LC32AVAudioSessionDelegate), "@@:");
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("setDelegate:"),
        reinterpret_cast<IMP>(LC32AVAudioSessionSetDelegate), "v@:@");
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("inputIsAvailable"),
        reinterpret_cast<IMP>(LC32AVAudioSessionInputIsAvailable), boolTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("currentHardwareSampleRate"),
        reinterpret_cast<IMP>(LC32AVAudioSessionCurrentHardwareSampleRate),
        doubleTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("preferredHardwareSampleRate"),
        reinterpret_cast<IMP>(LC32AVAudioSessionPreferredHardwareSampleRate),
        doubleTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("setPreferredHardwareSampleRate:error:"),
        reinterpret_cast<IMP>(LC32AVAudioSessionSetPreferredHardwareSampleRate),
        setRateTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("currentHardwareInputNumberOfChannels"),
        reinterpret_cast<IMP>(LC32AVAudioSessionCurrentHardwareInputChannels),
        intTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("currentHardwareOutputNumberOfChannels"),
        reinterpret_cast<IMP>(LC32AVAudioSessionCurrentHardwareOutputChannels),
        intTypes);
    LC32AddLegacyMethodIfAbsent(
        avClass, sel_registerName("setActive:withFlags:error:"),
        reinterpret_cast<IMP>(LC32AVAudioSessionSetActiveWithFlags),
        setActiveTypes);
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
