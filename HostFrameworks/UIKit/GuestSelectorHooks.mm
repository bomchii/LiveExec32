#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import "../LC32/bridge.h"
#import "../LC32/LiveExec32Shared.h"
#import "../LC32/host_selector_hooks.h"
#import "LegacyNibLoading.h"
#include "LC32LegacyCanvas.h"
#if LC32_UIKIT_COMPATIBILITY
#import "LC32ClassicPresentation.h"
#endif
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>

extern "C" __attribute__((visibility("default")))
void LC32NoteSystemPromptExpected(void);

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
    if(!active && LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
    }
    SEL modern = @selector(setActive:withOptions:error:);
    if(![self respondsToSelector:modern]) return NO;
    return ((BOOL (*)(id, SEL, BOOL, NSUInteger, NSError **))objc_msgSend)(
        self, modern, active, static_cast<NSUInteger>(flags), outError);
}

// Weak-imported: W12-5 defines this symbol in AudioToolbox / AVAudioPlayer hooks.
extern "C" void LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation(void)
    __attribute__((weak_import));

static void LC32GuestAudioSessionRequestRecordPermission(
        id self, SEL _cmd, void (^response)(BOOL granted)) {
    (void)_cmd;
    if(!LC32HostHasInfoUsageDescription(@"NSMicrophoneUsageDescription")) {
        if(response) response(NO);
        return;
    }
    const SEL original = sel_registerName("requestRecordPermission:");
    using Req = void (*)(id, SEL, void (^)(BOOL));
    ((Req)LC32NativeHostMethod(self, original))(self, original, response);
}

static NSUInteger LC32GuestAudioSessionRecordPermission(id self, SEL _cmd) {
    (void)_cmd;
    if(!LC32HostHasInfoUsageDescription(@"NSMicrophoneUsageDescription")) {
        // AVAudioSessionRecordPermissionDenied == 'deny' (0x64656e79 / 1684369017)
        return (NSUInteger)0x64656e79U;
    }
    const SEL original = sel_registerName("recordPermission");
    using Getter = NSUInteger (*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, original))(self, original);
}

static BOOL LC32GuestAudioSessionSetActive(
        id self, SEL _cmd, BOOL active, NSError * __autoreleasing *error) {
    (void)_cmd;
    if(!active && LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
    }
    const SEL original = sel_registerName("setActive:error:");
    using Setter = BOOL (*)(id, SEL, BOOL, NSError * __autoreleasing *);
    return ((Setter)LC32NativeHostMethod(self, original))(
        self, original, active, error);
}

static BOOL LC32GuestAudioSessionSetActiveWithOptions(
        id self, SEL _cmd, BOOL active, NSUInteger options,
        NSError * __autoreleasing *error) {
    (void)_cmd;
    if(!active && LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
    }
    const SEL original = sel_registerName("setActive:withOptions:error:");
    using Setter = BOOL (*)(id, SEL, BOOL, NSUInteger,
        NSError * __autoreleasing *);
    return ((Setter)LC32NativeHostMethod(self, original))(
        self, original, active, options, error);
}

static BOOL LC32GuestAudioSessionSetActiveWithFlagsHook(
        id self, SEL _cmd, BOOL active, NSInteger flags,
        NSError * __autoreleasing *error) {
    (void)_cmd;
    if(!active && LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation) {
        LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation();
    }
    const SEL original = sel_registerName("setActive:withFlags:error:");
    using Setter = BOOL (*)(id, SEL, BOOL, NSInteger,
        NSError * __autoreleasing *);
    return ((Setter)LC32NativeHostMethod(self, original))(
        self, original, active, flags, error);
}

static BOOL LC32GuestAudioRecorderPrepareToRecord(id self, SEL _cmd) {
    (void)_cmd;
    if(!LC32HostHasInfoUsageDescription(@"NSMicrophoneUsageDescription")) {
        return NO;
    }
    const SEL original = sel_registerName("prepareToRecord");
    using Fn = BOOL (*)(id, SEL);
    return ((Fn)LC32NativeHostMethod(self, original))(self, original);
}

static BOOL LC32GuestAudioRecorderRecord(id self, SEL _cmd) {
    (void)_cmd;
    if(!LC32HostHasInfoUsageDescription(@"NSMicrophoneUsageDescription")) {
        return NO;
    }
    const SEL original = sel_registerName("record");
    using Fn = BOOL (*)(id, SEL);
    return ((Fn)LC32NativeHostMethod(self, original))(self, original);
}

static BOOL LC32IsBiometricLAPolicy(NSInteger policy) {
    // LAPolicyDeviceOwnerAuthenticationWithBiometrics == 1
    // LAPolicyDeviceOwnerAuthentication == 2 (may prompt Face ID)
    return policy == 1 || policy == 2;
}

static BOOL LC32GuestLAContextCanEvaluatePolicy(
        id self, SEL _cmd, NSInteger policy, NSError * __autoreleasing *error) {
    (void)_cmd;
    if(LC32IsBiometricLAPolicy(policy) &&
       !LC32HostHasInfoUsageDescription(@"NSFaceIDUsageDescription")) {
        if(error) {
            *error = [NSError errorWithDomain:@"com.apple.LocalAuthentication"
                                         code:-6 /* LAErrorBiometryNotAvailable */
                                     userInfo:@{
                NSLocalizedDescriptionKey:
                    @"Biometric authentication unavailable without NSFaceIDUsageDescription."
            }];
        }
        return NO;
    }
    const SEL original = sel_registerName("canEvaluatePolicy:error:");
    using Fn = BOOL (*)(id, SEL, NSInteger, NSError * __autoreleasing *);
    return ((Fn)LC32NativeHostMethod(self, original))(self, original, policy, error);
}

static void LC32GuestLAContextEvaluatePolicy(
        id self, SEL _cmd, NSInteger policy, NSString *localizedReason,
        void (^reply)(BOOL success, NSError *error)) {
    (void)_cmd;
    if(LC32IsBiometricLAPolicy(policy) &&
       !LC32HostHasInfoUsageDescription(@"NSFaceIDUsageDescription")) {
        if(reply) {
            NSError *err = [NSError errorWithDomain:@"com.apple.LocalAuthentication"
                                               code:-6 /* LAErrorBiometryNotAvailable */
                                           userInfo:@{
                NSLocalizedDescriptionKey:
                    @"Biometric authentication unavailable without NSFaceIDUsageDescription."
            }];
            reply(NO, err);
        }
        return;
    }
    LC32NoteSystemPromptExpected();
    const SEL original = sel_registerName("evaluatePolicy:localizedReason:reply:");
    using Fn = void (*)(id, SEL, NSInteger, NSString *,
        void (^)(BOOL, NSError *));
    ((Fn)LC32NativeHostMethod(self, original))(
        self, original, policy, localizedReason, reply);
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

    // Guard TCC microphone permission queries and stop active guest
    // AVAudioPlayers before AVAudioSession deactivation (kingfisher 4508b63).
    const struct { SEL original; const char *name; IMP imp; } avHooks[] = {
        {sel_registerName("requestRecordPermission:"),
            "lc32_guestRequestRecordPermission:",
            (IMP)LC32GuestAudioSessionRequestRecordPermission},
        {sel_registerName("recordPermission"),
            "lc32_guestRecordPermission",
            (IMP)LC32GuestAudioSessionRecordPermission},
        {sel_registerName("setActive:error:"),
            "lc32_guestSetActive:error:",
            (IMP)LC32GuestAudioSessionSetActive},
        {sel_registerName("setActive:withOptions:error:"),
            "lc32_guestSetActive:withOptions:error:",
            (IMP)LC32GuestAudioSessionSetActiveWithOptions},
        {sel_registerName("setActive:withFlags:error:"),
            "lc32_guestSetActive:withFlags:error:",
            (IMP)LC32GuestAudioSessionSetActiveWithFlagsHook},
    };
    for(const auto &hook : avHooks) {
        Method m = class_getInstanceMethod(avClass, hook.original);
        if(!m) continue;
        SEL replacement = sel_registerName(hook.name);
        class_addMethod(avClass, replacement, hook.imp,
            method_getTypeEncoding(m));
        LC32RegisterHostSelectorHook(avClass, hook.original,
            {replacement, nullptr});
    }

    if(Class recorderClass = objc_getClass("AVAudioRecorder")) {
        const struct { SEL original; const char *name; IMP imp; } recHooks[] = {
            {sel_registerName("prepareToRecord"),
                "lc32_guestPrepareToRecord",
                (IMP)LC32GuestAudioRecorderPrepareToRecord},
            {sel_registerName("record"),
                "lc32_guestRecord",
                (IMP)LC32GuestAudioRecorderRecord},
        };
        for(const auto &hook : recHooks) {
            Method m = class_getInstanceMethod(recorderClass, hook.original);
            if(!m) continue;
            SEL replacement = sel_registerName(hook.name);
            class_addMethod(recorderClass, replacement, hook.imp,
                method_getTypeEncoding(m));
            LC32RegisterHostSelectorHook(recorderClass, hook.original,
                {replacement, nullptr});
        }
    }

    (void)dlopen(
        "/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication",
        RTLD_LAZY);
    if(Class laClass = objc_getClass("LAContext")) {
        const struct { SEL original; const char *name; IMP imp; } laHooks[] = {
            {sel_registerName("canEvaluatePolicy:error:"),
                "lc32_guestCanEvaluatePolicy:error:",
                (IMP)LC32GuestLAContextCanEvaluatePolicy},
            {sel_registerName("evaluatePolicy:localizedReason:reply:"),
                "lc32_guestEvaluatePolicy:localizedReason:reply:",
                (IMP)LC32GuestLAContextEvaluatePolicy},
        };
        for(const auto &hook : laHooks) {
            Method m = class_getInstanceMethod(laClass, hook.original);
            if(!m) continue;
            SEL replacement = sel_registerName(hook.name);
            class_addMethod(laClass, replacement, hook.imp,
                method_getTypeEncoding(m));
            LC32RegisterHostSelectorHook(laClass, hook.original,
                {replacement, nullptr});
        }
    }
}
@end

#if LC32_UIKIT_COMPATIBILITY
#import "LC32LegacyRotation.h"
#endif

static NSInteger LC32DisplayLinkFPSCap(void) {
    const char *env = getenv("LC32_MAX_FPS");
    if(!env || env[0] == '\0') env = getenv("LC32_LIMIT_FPS");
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
            if(@available(iOS 15.0, *)) {
                link.preferredFrameRateRange =
                    CAFrameRateRangeMake((float)fps, (float)fps, (float)fps);
            } else {
                link.preferredFramesPerSecond = fps;
            }
        }
    }
    return link;
}
@end
#pragma clang diagnostic pop

#pragma mark - UIView negative insertSubview index clamp (MRC)

@interface UIView (LC32InsertSubviewClamp)
- (void)lc32_guestInsertSubview:(UIView *)view atIndex:(NSInteger)index;
@end

@implementation UIView (LC32InsertSubviewClamp)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(insertSubview:atIndex:),
        {@selector(lc32_guestInsertSubview:atIndex:), nullptr});
}
- (void)lc32_guestInsertSubview:(UIView *)view atIndex:(NSInteger)index {
    const NSInteger clamped = index < 0 ? 0 : index;
    const SEL original = @selector(insertSubview:atIndex:);
    using InsertFn = void (*)(id, SEL, UIView *, NSInteger);
    ((InsertFn)LC32NativeHostMethod(self, original))(self, original, view, clamped);
}
@end

#pragma mark - UIApplication canOpenURL / openURL guards (MRC)

static BOOL LC32OfflineModeEnabled(void) {
    const char *env = getenv("LC32_OFFLINE_MODE");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

static BOOL LC32IsJailbreakURLScheme(NSString *lowerScheme) {
    if(!lowerScheme || lowerScheme.length == 0) return NO;
    static NSSet<NSString *> *sSchemes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sSchemes = [[NSSet alloc] initWithObjects:
            @"cydia", @"sileo", @"zebra", @"filza",
            @"undecimus", @"activator", @"ssh", nil];
    });
    return [sSchemes containsObject:lowerScheme];
}

static BOOL LC32IsDeadSocialOrAdURLScheme(NSString *lowerScheme) {
    if(!lowerScheme || lowerScheme.length == 0) return NO;
    static NSSet<NSString *> *sSchemes = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sSchemes = [[NSSet alloc] initWithObjects:
            @"fb", @"fbapi", @"fbauth", @"fbauth2", @"fbshareextension",
            @"fb-messenger", @"fb-messenger-api",
            @"twitter", @"tweetie", @"twitterrific",
            @"sinaweibo", @"weibosdk", @"weixin", @"wechat", @"instagram",
            @"openfeint", @"scoreloop", @"tapjoy", @"flurry", @"adcolony",
            @"vungle", @"chartboost", @"inmobi", @"kiip", @"heyzap",
            @"gamecenter", nil];
    });
    return [sSchemes containsObject:lowerScheme];
}

static BOOL LC32ShouldBlockGuestURL(NSURL *url) {
    if(!url || ![url isKindOfClass:NSURL.class]) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if(LC32IsJailbreakURLScheme(scheme)) return YES;
    if(LC32OfflineModeEnabled() && LC32IsDeadSocialOrAdURLScheme(scheme)) {
        return YES;
    }
    return NO;
}

@interface UIApplication (LC32URLSchemeGuards)
- (BOOL)lc32_guestCanOpenURL:(NSURL *)url;
- (BOOL)lc32_guestOpenURL:(NSURL *)url;
- (void)lc32_guestOpenURL:(NSURL *)url
                  options:(NSDictionary<UIApplicationOpenExternalURLOptionsKey, id> *)options
        completionHandler:(void (^)(BOOL success))completion;
@end

@implementation UIApplication (LC32URLSchemeGuards)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(canOpenURL:),
        {@selector(lc32_guestCanOpenURL:), nullptr});
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    LC32RegisterHostSelectorHook(self, @selector(openURL:),
        {@selector(lc32_guestOpenURL:), nullptr});
#pragma clang diagnostic pop
    LC32RegisterHostSelectorHook(self,
        @selector(openURL:options:completionHandler:),
        {@selector(lc32_guestOpenURL:options:completionHandler:), nullptr});
}
- (BOOL)lc32_guestCanOpenURL:(NSURL *)url {
    if(LC32ShouldBlockGuestURL(url)) return NO;
    const SEL original = @selector(canOpenURL:);
    using Fn = BOOL (*)(id, SEL, NSURL *);
    return ((Fn)LC32NativeHostMethod(self, original))(self, original, url);
}
- (BOOL)lc32_guestOpenURL:(NSURL *)url {
    if(LC32ShouldBlockGuestURL(url)) return NO;
    const SEL original = @selector(openURL:);
    using Fn = BOOL (*)(id, SEL, NSURL *);
    return ((Fn)LC32NativeHostMethod(self, original))(self, original, url);
}
- (void)lc32_guestOpenURL:(NSURL *)url
                  options:(NSDictionary<UIApplicationOpenExternalURLOptionsKey, id> *)options
        completionHandler:(void (^)(BOOL success))completion {
    if(LC32ShouldBlockGuestURL(url)) {
        if(completion) completion(NO);
        return;
    }
    const SEL original = @selector(openURL:options:completionHandler:);
    using Fn = void (*)(id, SEL, NSURL *,
        NSDictionary<UIApplicationOpenExternalURLOptionsKey, id> *,
        void (^)(BOOL));
    ((Fn)LC32NativeHostMethod(self, original))(
        self, original, url, options, completion);
}
@end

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

#pragma mark - Legacy keyboard userInfo synthesis (MRC)

static std::atomic<double> sSystemPromptDeadline{0.0};
static std::atomic<bool> sAppEnteredBackground{false};
static std::atomic<bool> sSuppressedResignActive{false};

extern "C" __attribute__((visibility("default")))
void LC32NoteSystemPromptExpected(void) {
    sSystemPromptDeadline.store(
        CFAbsoluteTimeGetCurrent() + 20.0, std::memory_order_release);
}

static BOOL LC32ShouldFilterSystemPromptNotification(NSNotificationName name) {
    if(!name) return NO;
    if([name isEqualToString:UIApplicationDidEnterBackgroundNotification]) {
        sAppEnteredBackground.store(true, std::memory_order_release);
        sSuppressedResignActive.store(false, std::memory_order_release);
        return NO;
    }
    if([name isEqualToString:UIApplicationWillEnterForegroundNotification]) {
        sAppEnteredBackground.store(false, std::memory_order_release);
        return NO;
    }
    if([name isEqualToString:UIApplicationWillResignActiveNotification]) {
        const double deadline =
            sSystemPromptDeadline.load(std::memory_order_acquire);
        if(!sAppEnteredBackground.load(std::memory_order_acquire) &&
           CFAbsoluteTimeGetCurrent() < deadline) {
            sSuppressedResignActive.store(true, std::memory_order_release);
            return YES;
        }
        return NO;
    }
    if([name isEqualToString:UIApplicationDidBecomeActiveNotification]) {
        if(!sAppEnteredBackground.load(std::memory_order_acquire) &&
           sSuppressedResignActive.exchange(false, std::memory_order_acq_rel)) {
            return YES;
        }
        return NO;
    }
    return NO;
}

static BOOL LC32IsKeyboardNotificationName(NSNotificationName name) {
    if(!name) return NO;
    return [name isEqualToString:UIKeyboardWillShowNotification] ||
           [name isEqualToString:UIKeyboardDidShowNotification] ||
           [name isEqualToString:UIKeyboardWillHideNotification] ||
           [name isEqualToString:UIKeyboardDidHideNotification] ||
           [name isEqualToString:UIKeyboardWillChangeFrameNotification] ||
           [name isEqualToString:UIKeyboardDidChangeFrameNotification];
}

static NSDictionary *LC32AugmentKeyboardUserInfo(NSDictionary *userInfo) {
    if(!userInfo || ![userInfo isKindOfClass:NSDictionary.class]) {
        return userInfo;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    BOOL hasBounds = userInfo[UIKeyboardBoundsUserInfoKey] != nil;
    BOOL hasCenterBegin = userInfo[UIKeyboardCenterBeginUserInfoKey] != nil;
    BOOL hasCenterEnd = userInfo[UIKeyboardCenterEndUserInfoKey] != nil;

    NSValue *beginValue = userInfo[UIKeyboardFrameBeginUserInfoKey];
    NSValue *endValue = userInfo[UIKeyboardFrameEndUserInfoKey];
    NSValue *boundsValue = userInfo[UIKeyboardBoundsUserInfoKey];
    NSValue *centerBeginValue = userInfo[UIKeyboardCenterBeginUserInfoKey];
    NSValue *centerEndValue = userInfo[UIKeyboardCenterEndUserInfoKey];

    BOOL validBegin = [beginValue isKindOfClass:NSValue.class] &&
        strcmp(beginValue.objCType, @encode(CGRect)) == 0;
    BOOL validEnd = [endValue isKindOfClass:NSValue.class] &&
        strcmp(endValue.objCType, @encode(CGRect)) == 0;
    BOOL validBounds = [boundsValue isKindOfClass:NSValue.class] &&
        strcmp(boundsValue.objCType, @encode(CGRect)) == 0;
    BOOL validCenterBegin = [centerBeginValue isKindOfClass:NSValue.class] &&
        strcmp(centerBeginValue.objCType, @encode(CGPoint)) == 0;
    BOOL validCenterEnd = [centerEndValue isKindOfClass:NSValue.class] &&
        strcmp(centerEndValue.objCType, @encode(CGPoint)) == 0;

    CGFloat scaleX = 1.0;
    CGFloat scaleY = 1.0;
    CGFloat originX = 0.0;
    CGFloat originY = 0.0;
    BOOL shouldScaleRects = NO;
#if LC32_UIKIT_COMPATIBILITY
    UIApplication *app = UIApplication.sharedApplication;
    if(app) {
        UIWindow *guestWindow = nil;
        for(UIScene *scene in app.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for(UIWindow *candidate in windowScene.windows) {
                if(!candidate.hidden && candidate.guest_selfOrNull) {
                    guestWindow = candidate;
                    break;
                }
            }
            if(guestWindow) break;
        }
        if(guestWindow) {
            CGRect guestBounds = CGRectZero;
            CGRect sceneBounds = CGRectZero;
            if(LC32GetClassicWindowGeometry(guestWindow, &guestBounds, &sceneBounds) &&
               sceneBounds.size.width > 0 && sceneBounds.size.height > 0 &&
               guestBounds.size.width > 0 && guestBounds.size.height > 0) {
                scaleX = guestBounds.size.width / sceneBounds.size.width;
                scaleY = guestBounds.size.height / sceneBounds.size.height;
                if(guestWindow.windowScene &&
                   guestWindow.windowScene.coordinateSpace) {
                    CGRect canvasInScene = [guestWindow
                        convertRect:guestBounds
                  toCoordinateSpace:guestWindow.windowScene.coordinateSpace];
                    if(std::isfinite(canvasInScene.origin.x) &&
                       std::isfinite(canvasInScene.origin.y) &&
                       canvasInScene.size.width > 0 &&
                       canvasInScene.size.height > 0) {
                        originX = canvasInScene.origin.x - sceneBounds.origin.x;
                        originY = canvasInScene.origin.y - sceneBounds.origin.y;
                        scaleX = guestBounds.size.width / canvasInScene.size.width;
                        scaleY = guestBounds.size.height / canvasInScene.size.height;
                    }
                }
                shouldScaleRects =
                    (scaleX != 1.0 || scaleY != 1.0 ||
                     originX != 0.0 || originY != 0.0);
            }
        }
    }
#endif

    if(!shouldScaleRects && hasBounds && hasCenterBegin && hasCenterEnd) {
        return userInfo;
    }
    if(!shouldScaleRects && !validBegin && !validEnd) {
        return userInfo;
    }

    NSMutableDictionary *augmented = [userInfo mutableCopy];
    if(validBegin) {
        CGRect beginRect = beginValue.CGRectValue;
        if(shouldScaleRects) {
            beginRect = CGRectMake(
                (beginRect.origin.x - originX) * scaleX,
                (beginRect.origin.y - originY) * scaleY,
                beginRect.size.width * scaleX,
                beginRect.size.height * scaleY);
            augmented[UIKeyboardFrameBeginUserInfoKey] =
                [NSValue valueWithCGRect:beginRect];
        }
        if(shouldScaleRects || !hasCenterBegin) {
            CGPoint center = CGPointMake(
                CGRectGetMidX(beginRect), CGRectGetMidY(beginRect));
            augmented[UIKeyboardCenterBeginUserInfoKey] =
                [NSValue valueWithCGPoint:center];
        }
    } else if(shouldScaleRects && validCenterBegin) {
        CGPoint center = centerBeginValue.CGPointValue;
        center = CGPointMake(
            (center.x - originX) * scaleX,
            (center.y - originY) * scaleY);
        augmented[UIKeyboardCenterBeginUserInfoKey] =
            [NSValue valueWithCGPoint:center];
    }

    if(validEnd) {
        CGRect endRect = endValue.CGRectValue;
        if(shouldScaleRects) {
            endRect = CGRectMake(
                (endRect.origin.x - originX) * scaleX,
                (endRect.origin.y - originY) * scaleY,
                endRect.size.width * scaleX,
                endRect.size.height * scaleY);
            augmented[UIKeyboardFrameEndUserInfoKey] =
                [NSValue valueWithCGRect:endRect];
        }
        if(shouldScaleRects || !hasCenterEnd) {
            CGPoint center = CGPointMake(
                CGRectGetMidX(endRect), CGRectGetMidY(endRect));
            augmented[UIKeyboardCenterEndUserInfoKey] =
                [NSValue valueWithCGPoint:center];
        }
        if(shouldScaleRects || !hasBounds) {
            CGRect bounds = CGRectMake(
                0.0, 0.0, endRect.size.width, endRect.size.height);
            augmented[UIKeyboardBoundsUserInfoKey] =
                [NSValue valueWithCGRect:bounds];
        }
    } else {
        if(shouldScaleRects && validCenterEnd) {
            CGPoint center = centerEndValue.CGPointValue;
            center = CGPointMake(
                (center.x - originX) * scaleX,
                (center.y - originY) * scaleY);
            augmented[UIKeyboardCenterEndUserInfoKey] =
                [NSValue valueWithCGPoint:center];
        }
        if(shouldScaleRects && validBounds) {
            CGRect bounds = boundsValue.CGRectValue;
            bounds = CGRectMake(
                0.0, 0.0,
                bounds.size.width * scaleX,
                bounds.size.height * scaleY);
            augmented[UIKeyboardBoundsUserInfoKey] =
                [NSValue valueWithCGRect:bounds];
        }
    }
#pragma clang diagnostic pop
    return [augmented autorelease];
}

static void (*LC32OrigPostNotificationNameObjectUserInfo)(
    id, SEL, NSNotificationName, id, NSDictionary *);
static void (*LC32OrigPostNotification)(id, SEL, NSNotification *);
static void (*LC32OrigAddObserverSelectorNameObject)(
    id, SEL, id, SEL, NSNotificationName, id);

static BOOL LC32ShouldDropUnsafeUIKitObserver(
        id observer, NSNotificationName name) {
    if(!observer || !name) return NO;
    const char *className = class_getName(object_getClass(observer));
    if(!className) return NO;
    if(strcmp(className, "_UITextInteractionEditMenuAssistant") == 0) {
        if([name isEqualToString:@"UITextSelectionWillScroll"] ||
           [name isEqualToString:@"UITextSelectionDidScroll"]) {
            return YES;
        }
    } else if(strcmp(className, "UITextSelectionDisplayInteraction") == 0) {
        if([name isEqualToString:UIApplicationDidEnterBackgroundNotification] ||
           [name isEqualToString:UIApplicationWillEnterForegroundNotification]) {
            return YES;
        }
    }
    return NO;
}

static void LC32HookAddObserverSelectorNameObject(
        id self, SEL _cmd, id observer, SEL selector,
        NSNotificationName name, id object) {
    if(LC32ShouldDropUnsafeUIKitObserver(observer, name)) {
        return;
    }
    if(LC32OrigAddObserverSelectorNameObject) {
        LC32OrigAddObserverSelectorNameObject(
            self, _cmd, observer, selector, name, object);
    }
}

static void LC32HookPostNotificationNameObjectUserInfo(
        id self, SEL _cmd, NSNotificationName name, id object,
        NSDictionary *userInfo) {
    if(LC32ShouldFilterSystemPromptNotification(name)) {
        return;
    }
    if(userInfo && LC32IsKeyboardNotificationName(name)) {
        userInfo = LC32AugmentKeyboardUserInfo(userInfo);
    }
    if(LC32OrigPostNotificationNameObjectUserInfo) {
        LC32OrigPostNotificationNameObjectUserInfo(
            self, _cmd, name, object, userInfo);
    }
}

static void LC32HookPostNotification(
        id self, SEL _cmd, NSNotification *notification) {
    if(notification &&
       LC32ShouldFilterSystemPromptNotification(notification.name)) {
        return;
    }
    if(notification && notification.userInfo &&
            LC32IsKeyboardNotificationName(notification.name)) {
        NSDictionary *augmented =
            LC32AugmentKeyboardUserInfo(notification.userInfo);
        if(augmented != notification.userInfo) {
            notification = [NSNotification notificationWithName:notification.name
                                                         object:notification.object
                                                       userInfo:augmented];
        }
    }
    if(LC32OrigPostNotification) {
        LC32OrigPostNotification(self, _cmd, notification);
    }
}

@interface LC32KeyboardNotificationHooks : NSObject
@end

@implementation LC32KeyboardNotificationHooks
+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class centerClass = NSNotificationCenter.class;
        Method post3 = class_getInstanceMethod(
            centerClass, @selector(postNotificationName:object:userInfo:));
        if(post3) {
            LC32OrigPostNotificationNameObjectUserInfo =
                (void (*)(id, SEL, NSNotificationName, id, NSDictionary *))
                    method_getImplementation(post3);
            method_setImplementation(
                post3, (IMP)LC32HookPostNotificationNameObjectUserInfo);
        }
        Method post1 = class_getInstanceMethod(
            centerClass, @selector(postNotification:));
        if(post1) {
            LC32OrigPostNotification =
                (void (*)(id, SEL, NSNotification *))
                    method_getImplementation(post1);
            method_setImplementation(post1, (IMP)LC32HookPostNotification);
        }
        Method addObs = class_getInstanceMethod(
            centerClass, @selector(addObserver:selector:name:object:));
        if(addObs) {
            LC32OrigAddObserverSelectorNameObject =
                (void (*)(id, SEL, id, SEL, NSNotificationName, id))
                    method_getImplementation(addObs);
            method_setImplementation(
                addObs, (IMP)LC32HookAddObserverSelectorNameObject);
        }
    });
}
@end

#pragma mark - SDK <8 fullscreen sheet presentation (MRC)

@interface UIViewController (LC32LegacySheetPresentation)
- (void)lc32_guestPresentViewController:(UIViewController *)viewControllerToPresent
                               animated:(BOOL)flag
                             completion:(void (^)(void))completion;
@end

@implementation UIViewController (LC32LegacySheetPresentation)
+ (void)load {
    LC32RegisterHostSelectorHook(self,
        @selector(presentViewController:animated:completion:),
        {@selector(lc32_guestPresentViewController:animated:completion:),
         nullptr});
}

- (void)lc32_guestPresentViewController:(UIViewController *)viewControllerToPresent
                               animated:(BOOL)flag
                             completion:(void (^)(void))completion {
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk != 0 && sdk < 0x00080000 && viewControllerToPresent &&
            ![viewControllerToPresent isKindOfClass:UIAlertController.class]) {
        UIModalPresentationStyle style =
            viewControllerToPresent.modalPresentationStyle;
        const BOOL isPhone =
            UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone;
        BOOL forceFullScreen = NO;
        if(@available(iOS 13.0, *)) {
            if(style == UIModalPresentationAutomatic) {
                forceFullScreen = YES;
            }
        }
        if(isPhone && (style == UIModalPresentationPageSheet ||
                       style == UIModalPresentationFormSheet)) {
            forceFullScreen = YES;
        }
        if(forceFullScreen) {
            viewControllerToPresent.modalPresentationStyle =
                UIModalPresentationFullScreen;
        }
    }
    if(viewControllerToPresent &&
       UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        BOOL needsPopoverAnchor =
            [viewControllerToPresent isKindOfClass:UIActivityViewController.class] ||
            ([viewControllerToPresent isKindOfClass:UIAlertController.class] &&
             ((UIAlertController *)viewControllerToPresent).preferredStyle ==
                 UIAlertControllerStyleActionSheet);
        if(needsPopoverAnchor) {
            UIPopoverPresentationController *popover =
                viewControllerToPresent.popoverPresentationController;
            if(popover && !popover.sourceView && !popover.barButtonItem) {
                UIView *anchorView =
                    (self.isViewLoaded ? self.view : nil) ?: LC32FallbackPresentationView();
                if(anchorView && !anchorView.window) {
                    UIView *fallback = LC32FallbackPresentationView();
                    if(fallback) anchorView = fallback;
                }
                if(anchorView) {
                    popover.sourceView = anchorView;
                    popover.sourceRect = CGRectMake(
                        CGRectGetMidX(anchorView.bounds),
                        CGRectGetMidY(anchorView.bounds),
                        1.0, 1.0);
                    popover.permittedArrowDirections = (UIPopoverArrowDirection)0;
                }
            }
        }
    }
    const SEL original = @selector(presentViewController:animated:completion:);
    using Present = void (*)(id, SEL, UIViewController *, BOOL, void (^)(void));
    ((Present)LC32NativeHostMethod(self, original))(
        self, original, viewControllerToPresent, flag, completion);
}
@end

#pragma mark - UIApplication absent-method fallbacks (MRC)

static NSUInteger LC32AppEnabledRemoteNotificationTypes(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 0;
}

static void LC32AppRegisterForRemoteNotificationTypes(
        id self, SEL _cmd, NSUInteger types) {
    (void)self;
    (void)_cmd;
    (void)types;
}

static void LC32AppSetNetworkActivityIndicatorVisible(
        id self, SEL _cmd, BOOL visible) {
    (void)self;
    (void)_cmd;
    (void)visible;
}

static BOOL LC32AppIsNetworkActivityIndicatorVisible(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return NO;
}

@interface LC32LegacyUIApplicationFallbacks : NSObject
@end

@implementation LC32LegacyUIApplicationFallbacks
+ (void)load {
    Class appClass = UIApplication.class;
    char uintTypes[16];
    char regTypes[32];
    char setVisTypes[32];
    char getVisTypes[16];
    snprintf(uintTypes, sizeof(uintTypes), "%s@:", @encode(NSUInteger));
    snprintf(regTypes, sizeof(regTypes), "v@:%s", @encode(NSUInteger));
    snprintf(setVisTypes, sizeof(setVisTypes), "v@:%s", @encode(BOOL));
    snprintf(getVisTypes, sizeof(getVisTypes), "%s@:", @encode(BOOL));

    LC32AddLegacyMethodIfAbsent(
        appClass, sel_registerName("enabledRemoteNotificationTypes"),
        reinterpret_cast<IMP>(LC32AppEnabledRemoteNotificationTypes), uintTypes);
    LC32AddLegacyMethodIfAbsent(
        appClass, sel_registerName("registerForRemoteNotificationTypes:"),
        reinterpret_cast<IMP>(LC32AppRegisterForRemoteNotificationTypes), regTypes);
    LC32AddLegacyMethodIfAbsent(
        appClass, sel_registerName("setNetworkActivityIndicatorVisible:"),
        reinterpret_cast<IMP>(LC32AppSetNetworkActivityIndicatorVisible), setVisTypes);
    LC32AddLegacyMethodIfAbsent(
        appClass, sel_registerName("isNetworkActivityIndicatorVisible"),
        reinterpret_cast<IMP>(LC32AppIsNetworkActivityIndicatorVisible), getVisTypes);
}
@end

#pragma mark - iOS 15-18 UIKit hooks & UE3 off-main-thread snapshots (MRC)

static std::atomic<BOOL> sHasCachedAppState{NO};
static std::atomic<NSInteger> sCachedAppState{0};
static std::atomic<BOOL> sHasCachedStatusBarOrientation{NO};
static std::atomic<NSInteger> sCachedStatusBarOrientation{0};
static std::atomic<BOOL> sHasCachedDeviceOrientation{NO};
static std::atomic<NSInteger> sCachedDeviceOrientation{0};

static BOOL LC32BypassAssertQueueEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("LC32_BYPASS_ASSERT_QUEUE");
        enabled = (env && env[0] != '\0' && strcmp(env, "0") != 0);
    });
    return enabled;
}

static UIWindow *LC32FindActiveGuestWindow(UIApplication *app) {
    if(!app) return nil;
    UIWindow *fallback = nil;
    if(@available(iOS 13.0, *)) {
        UIWindowScene *activeScene = nil;
        for(UIScene *scene in app.connectedScenes) {
            if(![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindowScene *ws = (UIWindowScene *)scene;
            if(ws.activationState == UISceneActivationStateForegroundActive) {
                activeScene = ws;
                break;
            }
            if(!activeScene) activeScene = ws;
        }
        if(activeScene) {
            for(UIWindow *win in activeScene.windows) {
                if(win.hidden) continue;
                BOOL isGuest = NO;
#if LC32_UIKIT_COMPATIBILITY
                isGuest = (win.guest_selfOrNull != nil);
#endif
                if(win.isKeyWindow && isGuest) return win;
                if(isGuest && !fallback) fallback = win;
            }
            for(UIWindow *win in activeScene.windows) {
                if(!win.hidden && win.isKeyWindow) {
                    if(!fallback) fallback = win;
                    break;
                }
            }
        }
    }
    return fallback;
}

@interface UIApplication (LC32ModernCompatHooks)
- (UIWindow *)lc32_guestKeyWindow;
- (UIApplicationState)lc32_guestApplicationState;
- (UIInterfaceOrientation)lc32_guestStatusBarOrientation;
@end

@implementation UIApplication (LC32ModernCompatHooks)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(keyWindow),
        {@selector(lc32_guestKeyWindow), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(applicationState),
        {@selector(lc32_guestApplicationState), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(statusBarOrientation),
        {@selector(lc32_guestStatusBarOrientation), nullptr});
}

- (UIWindow *)lc32_guestKeyWindow {
    UIWindow *guestWindow = LC32FindActiveGuestWindow(self);
    if(guestWindow) return guestWindow;
    const SEL original = @selector(keyWindow);
    using Getter = UIWindow *(*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, original))(self, original);
}

- (UIApplicationState)lc32_guestApplicationState {
    if(!NSThread.isMainThread &&
       (sHasCachedAppState.load(std::memory_order_acquire) ||
        LC32BypassAssertQueueEnabled())) {
        return static_cast<UIApplicationState>(
            sCachedAppState.load(std::memory_order_relaxed));
    }
    const SEL original = @selector(applicationState);
    using Getter = UIApplicationState (*)(id, SEL);
    UIApplicationState state =
        ((Getter)LC32NativeHostMethod(self, original))(self, original);
    sCachedAppState.store(static_cast<NSInteger>(state), std::memory_order_relaxed);
    sHasCachedAppState.store(YES, std::memory_order_release);
    return state;
}

- (UIInterfaceOrientation)lc32_guestStatusBarOrientation {
    if(!NSThread.isMainThread &&
       (sHasCachedStatusBarOrientation.load(std::memory_order_acquire) ||
        LC32BypassAssertQueueEnabled())) {
        NSInteger cached = sCachedStatusBarOrientation.load(std::memory_order_relaxed);
        return cached != 0
            ? static_cast<UIInterfaceOrientation>(cached)
            : UIInterfaceOrientationPortrait;
    }
    const SEL original = @selector(statusBarOrientation);
    using Getter = UIInterfaceOrientation (*)(id, SEL);
    UIInterfaceOrientation orientation =
        ((Getter)LC32NativeHostMethod(self, original))(self, original);
    sCachedStatusBarOrientation.store(
        static_cast<NSInteger>(orientation), std::memory_order_relaxed);
    sHasCachedStatusBarOrientation.store(YES, std::memory_order_release);
    return orientation;
}
@end

@interface UIDevice (LC32CachedOrientationHook)
- (UIDeviceOrientation)lc32_guestDeviceOrientation;
@end

@implementation UIDevice (LC32CachedOrientationHook)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(orientation),
        {@selector(lc32_guestDeviceOrientation), nullptr});
}

- (UIDeviceOrientation)lc32_guestDeviceOrientation {
    if(!NSThread.isMainThread &&
       (sHasCachedDeviceOrientation.load(std::memory_order_acquire) ||
        LC32BypassAssertQueueEnabled())) {
        return static_cast<UIDeviceOrientation>(
            sCachedDeviceOrientation.load(std::memory_order_relaxed));
    }
    const SEL original = @selector(orientation);
    using Getter = UIDeviceOrientation (*)(id, SEL);
    UIDeviceOrientation orientation =
        ((Getter)LC32NativeHostMethod(self, original))(self, original);
    sCachedDeviceOrientation.store(
        static_cast<NSInteger>(orientation), std::memory_order_relaxed);
    sHasCachedDeviceOrientation.store(YES, std::memory_order_release);
    return orientation;
}
@end

static void LC32ApplyOpaqueBarAppearance(id bar) {
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk == 0 || sdk >= 0x000f0000) return;
    if(@available(iOS 15.0, *)) {
        if([bar isKindOfClass:UINavigationBar.class]) {
            UINavigationBar *navBar = (UINavigationBar *)bar;
            UINavigationBarAppearance *appearance =
                [[UINavigationBarAppearance alloc] init];
            [appearance configureWithOpaqueBackground];
            navBar.standardAppearance = appearance;
            navBar.scrollEdgeAppearance = appearance;
            [appearance release];
        } else if([bar isKindOfClass:UITabBar.class]) {
            UITabBar *tabBar = (UITabBar *)bar;
            UITabBarAppearance *appearance =
                [[UITabBarAppearance alloc] init];
            [appearance configureWithOpaqueBackground];
            tabBar.standardAppearance = appearance;
            tabBar.scrollEdgeAppearance = appearance;
            [appearance release];
        }
    }
}

@interface UINavigationBar (LC32LegacyScrollEdgeAppearance)
- (instancetype)lc32_navBarInitWithFrame:(CGRect)frame;
- (instancetype)lc32_navBarInitWithCoder:(NSCoder *)coder;
@end

@implementation UINavigationBar (LC32LegacyScrollEdgeAppearance)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:),
        {@selector(lc32_navBarInitWithFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_navBarInitWithCoder:), nullptr});
}
- (instancetype)lc32_navBarInitWithFrame:(CGRect)frame {
    const SEL original = @selector(initWithFrame:);
    using InitFrame = id (*)(id, SEL, CGRect);
    id result = ((InitFrame)LC32NativeHostMethod(self, original))(
        self, original, frame);
    LC32ApplyOpaqueBarAppearance(result);
    return result;
}
- (instancetype)lc32_navBarInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitCoder = id (*)(id, SEL, NSCoder *);
    id result = ((InitCoder)LC32NativeHostMethod(self, original))(
        self, original, coder);
    LC32ApplyOpaqueBarAppearance(result);
    return result;
}
@end

@interface UITabBar (LC32LegacyScrollEdgeAppearance)
- (instancetype)lc32_tabBarInitWithFrame:(CGRect)frame;
- (instancetype)lc32_tabBarInitWithCoder:(NSCoder *)coder;
@end

@implementation UITabBar (LC32LegacyScrollEdgeAppearance)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:),
        {@selector(lc32_tabBarInitWithFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_tabBarInitWithCoder:), nullptr});
}
- (instancetype)lc32_tabBarInitWithFrame:(CGRect)frame {
    const SEL original = @selector(initWithFrame:);
    using InitFrame = id (*)(id, SEL, CGRect);
    id result = ((InitFrame)LC32NativeHostMethod(self, original))(
        self, original, frame);
    LC32ApplyOpaqueBarAppearance(result);
    return result;
}
- (instancetype)lc32_tabBarInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitCoder = id (*)(id, SEL, NSCoder *);
    id result = ((InitCoder)LC32NativeHostMethod(self, original))(
        self, original, coder);
    LC32ApplyOpaqueBarAppearance(result);
    return result;
}
@end

@interface UIViewController (LC32ModernRotationHook)
+ (void)lc32_guestAttemptRotationToDeviceOrientation;
@end

@implementation UIViewController (LC32ModernRotationHook)
+ (void)load {
    LC32RegisterHostSelectorHook(object_getClass(self),
        @selector(attemptRotationToDeviceOrientation),
        {@selector(lc32_guestAttemptRotationToDeviceOrientation), nullptr});
}

+ (void)lc32_guestAttemptRotationToDeviceOrientation {
    if(@available(iOS 16.0, *)) {
        LC32RunOnMainThread(^{
            UIApplication *app = UIApplication.sharedApplication;
            if(!app) return;
            UIWindow *window = LC32FindActiveGuestWindow(app);
            UIWindowScene *scene = window.windowScene;
            UIViewController *rootVC = window.rootViewController;
            if(rootVC &&
               [rootVC respondsToSelector:@selector(setNeedsUpdateOfSupportedInterfaceOrientations)]) {
                [rootVC setNeedsUpdateOfSupportedInterfaceOrientations];
            }
            if(scene && rootVC &&
               [scene respondsToSelector:@selector(requestGeometryUpdateWithPreferences:errorHandler:)]) {
                UIInterfaceOrientationMask mask =
                    rootVC.supportedInterfaceOrientations;
                if(mask != 0) {
                    UIWindowSceneGeometryPreferencesIOS *prefs =
                        [[UIWindowSceneGeometryPreferencesIOS alloc]
                            initWithInterfaceOrientations:mask];
                    [scene requestGeometryUpdateWithPreferences:prefs
                                                   errorHandler:^(NSError *error) {
                        (void)error;
                    }];
                    [prefs release];
                }
            }
        });
        return;
    }
    const SEL original = @selector(attemptRotationToDeviceOrientation);
    using Attempt = void (*)(id, SEL);
    ((Attempt)LC32NativeHostMethod(self, original))(self, original);
}
@end

#pragma mark - Guest screen size helper (MRC)

static CGRect LC32EffectiveGuestApplicationFrame(void) {
#if LC32_UIKIT_COMPATIBILITY
    LC32ClassicScreenGeometry saved;
    if(LC32GetClassicScreenGeometry(UIScreen.mainScreen, &saved) &&
       saved.applicationFrame.size.width > 0 &&
       saved.applicationFrame.size.height > 0) {
        return saved.applicationFrame;
    }
#endif
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGRect frame = UIScreen.mainScreen.applicationFrame;
#pragma clang diagnostic pop
    if(frame.size.width > 0 && frame.size.height > 0) {
        return frame;
    }
    return UIScreen.mainScreen.bounds;
}

static CGFloat LC32EffectiveGuestScreenWidth(void) {
#if LC32_UIKIT_COMPATIBILITY
    LC32ClassicScreenGeometry saved;
    if(LC32GetClassicScreenGeometry(UIScreen.mainScreen, &saved) &&
       saved.bounds.size.width > 0) {
        return saved.bounds.size.width;
    }
#endif
    return UIScreen.mainScreen.bounds.size.width;
}

#pragma mark - UITableViewController & UITableView era defaults (MRC)

static BOOL LC32ShouldApplyTableViewEraDefaults(id tableView) {
    if(!tableView) return NO;
    const char *clsName = class_getName(object_getClass(tableView));
    if(!clsName) return NO;
    if(clsName[0] == '_') return NO;
    if(strncmp(clsName, "UI", 2) == 0 && strcmp(clsName, "UITableView") != 0) {
        return NO;
    }
    return YES;
}

@interface UITableViewController (LC32LegacyLoadView)
- (void)lc32_guestLoadView;
@end

@implementation UITableViewController (LC32LegacyLoadView)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(loadView),
        {@selector(lc32_guestLoadView), nullptr});
}
- (void)lc32_guestLoadView {
    const SEL original = @selector(loadView);
    using LoadViewFn = void (*)(id, SEL);
    ((LoadViewFn)LC32NativeHostMethod(self, original))(self, original);
    if(!self.isViewLoaded) return;
    UIView *loaded = self.view;
    if(![loaded isKindOfClass:UITableView.class]) return;
    if((loaded.frame.size.width == 0.0 || loaded.frame.size.height == 0.0) &&
       !loaded.superview &&
       !self.parentViewController &&
       !self.navigationController &&
       !self.tabBarController) {
        CGRect appFrame = LC32EffectiveGuestApplicationFrame();
        if(appFrame.size.width > 0.0 && appFrame.size.height > 0.0) {
            loaded.frame = CGRectMake(
                0.0, 0.0, appFrame.size.width, appFrame.size.height);
        }
    }
}
@end

@interface UITableView (LC32LegacyEraDefaults)
- (instancetype)lc32_tableInitWithFrame:(CGRect)frame style:(UITableViewStyle)style;
- (instancetype)lc32_tableInitWithCoder:(NSCoder *)coder;
@end

@implementation UITableView (LC32LegacyEraDefaults)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:style:),
        {@selector(lc32_tableInitWithFrame:style:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_tableInitWithCoder:), nullptr});
}
- (instancetype)lc32_tableInitWithFrame:(CGRect)frame style:(UITableViewStyle)style {
    const SEL original = @selector(initWithFrame:style:);
    using InitFn = id (*)(id, SEL, CGRect, UITableViewStyle);
    UITableView *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, frame, style);
    if(result && LC32ShouldApplyTableViewEraDefaults(result)) {
        result.estimatedRowHeight = 0.0;
        result.estimatedSectionHeaderHeight = 0.0;
        result.estimatedSectionFooterHeight = 0.0;
    }
    return result;
}
- (instancetype)lc32_tableInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitFn = id (*)(id, SEL, NSCoder *);
    UITableView *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, coder);
    if(result && LC32ShouldApplyTableViewEraDefaults(result)) {
        if(result.estimatedRowHeight < 0.0) {
            result.estimatedRowHeight = 0.0;
        }
        if(result.estimatedSectionHeaderHeight < 0.0) {
            result.estimatedSectionHeaderHeight = 0.0;
        }
        if(result.estimatedSectionFooterHeight < 0.0) {
            result.estimatedSectionFooterHeight = 0.0;
        }
    }
    return result;
}
@end

#pragma mark - iOS 16-26 UITextView / UITextField fixes (MRC)

static void LC32DisableModernTextFeatures(id control) {
    if(!control) return;
    SEL setInlineSel = @selector(setInlinePredictionType:);
    if([control respondsToSelector:setInlineSel]) {
#if defined(__IPHONE_17_0)
        NSInteger disabled = 1; // UITextInlinePredictionTypeNo
        if(@available(iOS 17.0, *)) {
            disabled = static_cast<NSInteger>(UITextInlinePredictionTypeNo);
        }
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            control, setInlineSel, disabled);
#else
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            control, setInlineSel, (NSInteger)1);
#endif
    }
    SEL setWritingToolsSel = @selector(setWritingToolsBehavior:);
    if([control respondsToSelector:setWritingToolsSel]) {
#if defined(__IPHONE_18_0)
        NSInteger disabled = -1; // UIWritingToolsBehaviorNone
        if(@available(iOS 18.0, *)) {
            disabled = static_cast<NSInteger>(UIWritingToolsBehaviorNone);
        }
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            control, setWritingToolsSel, disabled);
#else
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(
            control, setWritingToolsSel, (NSInteger)-1);
#endif
    }
}

static void LC32ConfigureLegacyTextView(UITextView *tv) {
    if(!tv) return;
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if(sdk < 0x00100000) {
        // Engage TextKit 1 layout manager for pre-iOS 16 guests.
        (void)[tv layoutManager];
    }
    LC32DisableModernTextFeatures(tv);
}

@interface UITextView (LC32ModernTextCompat)
- (instancetype)lc32_textViewInitWithFrame:(CGRect)frame;
- (instancetype)lc32_textViewInitWithCoder:(NSCoder *)coder;
- (UIFont *)lc32_textViewFont;
@end

@implementation UITextView (LC32ModernTextCompat)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:),
        {@selector(lc32_textViewInitWithFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_textViewInitWithCoder:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(font),
        {@selector(lc32_textViewFont), nullptr});
}
- (instancetype)lc32_textViewInitWithFrame:(CGRect)frame {
    const SEL original = @selector(initWithFrame:);
    using InitFn = id (*)(id, SEL, CGRect);
    UITextView *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, frame);
    LC32ConfigureLegacyTextView(result);
    return result;
}
- (instancetype)lc32_textViewInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitFn = id (*)(id, SEL, NSCoder *);
    UITextView *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, coder);
    LC32ConfigureLegacyTextView(result);
    return result;
}
- (UIFont *)lc32_textViewFont {
    const SEL original = @selector(font);
    using FontFn = UIFont *(*)(id, SEL);
    UIFont *font = ((FontFn)LC32NativeHostMethod(self, original))(
        self, original);
    if(!font && self.text.length > 0) {
        return [UIFont fontWithName:@"Helvetica" size:12.0];
    }
    return font;
}
@end

@interface UITextField (LC32ModernTextCompat)
- (instancetype)lc32_textFieldInitWithFrame:(CGRect)frame;
- (instancetype)lc32_textFieldInitWithCoder:(NSCoder *)coder;
@end

@implementation UITextField (LC32ModernTextCompat)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithFrame:),
        {@selector(lc32_textFieldInitWithFrame:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithCoder:),
        {@selector(lc32_textFieldInitWithCoder:), nullptr});
}
- (instancetype)lc32_textFieldInitWithFrame:(CGRect)frame {
    const SEL original = @selector(initWithFrame:);
    using InitFn = id (*)(id, SEL, CGRect);
    UITextField *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, frame);
    LC32DisableModernTextFeatures(result);
    return result;
}
- (instancetype)lc32_textFieldInitWithCoder:(NSCoder *)coder {
    const SEL original = @selector(initWithCoder:);
    using InitFn = id (*)(id, SEL, NSCoder *);
    UITextField *result = ((InitFn)LC32NativeHostMethod(self, original))(
        self, original, coder);
    LC32DisableModernTextFeatures(result);
    return result;
}
@end

#pragma mark - Windowless UISearchBar / UITabBar -sizeThatFits: (MRC)

@interface UISearchBar (LC32LegacySizeThatFits)
- (CGSize)lc32_searchBarSizeThatFits:(CGSize)size;
@end

@implementation UISearchBar (LC32LegacySizeThatFits)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(sizeThatFits:),
        {@selector(lc32_searchBarSizeThatFits:), nullptr});
}
- (CGSize)lc32_searchBarSizeThatFits:(CGSize)size {
    const SEL original = @selector(sizeThatFits:);
    using SizeFn = CGSize (*)(id, SEL, CGSize);
    if(self.superview != nil) {
        return ((SizeFn)LC32NativeHostMethod(self, original))(
            self, original, size);
    }
    const CGFloat guestWidth = LC32EffectiveGuestScreenWidth();
    const CGFloat hostWidth = UIScreen.mainScreen.bounds.size.width;
    CGSize query = size;
    if(query.width <= 0.0 && guestWidth > 0.0) {
        query.width = guestWidth;
    }
    CGSize result = ((SizeFn)LC32NativeHostMethod(self, original))(
        self, original, query);
    if(guestWidth > 0.0 &&
       (std::fabs(result.width - hostWidth) < 1.0 || result.width > guestWidth)) {
        result.width = guestWidth;
    }
    return result;
}
@end

@interface UITabBar (LC32LegacySizeThatFits)
- (CGSize)lc32_tabBarSizeThatFits:(CGSize)size;
@end

@implementation UITabBar (LC32LegacySizeThatFits)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(sizeThatFits:),
        {@selector(lc32_tabBarSizeThatFits:), nullptr});
}
- (CGSize)lc32_tabBarSizeThatFits:(CGSize)size {
    const SEL original = @selector(sizeThatFits:);
    using SizeFn = CGSize (*)(id, SEL, CGSize);
    if(self.superview != nil) {
        return ((SizeFn)LC32NativeHostMethod(self, original))(
            self, original, size);
    }
    const CGFloat guestWidth = LC32EffectiveGuestScreenWidth();
    const CGFloat hostWidth = UIScreen.mainScreen.bounds.size.width;
    CGSize query = size;
    if(query.width <= 0.0 && guestWidth > 0.0) {
        query.width = guestWidth;
    }
    CGSize result = ((SizeFn)LC32NativeHostMethod(self, original))(
        self, original, query);
    if(guestWidth > 0.0 &&
       (std::fabs(result.width - hostWidth) < 1.0 || result.width > guestWidth)) {
        result.width = guestWidth;
    }
    const CGFloat bottomInset = self.safeAreaInsets.bottom;
    if(bottomInset > 0.0 && result.height > 49.0) {
        CGFloat stripped = result.height - bottomInset;
        result.height = stripped < 49.0 ? 49.0 : stripped;
    } else if(result.height > 49.0 && self.window == nil) {
        result.height = 49.0;
    }
    return result;
}
@end

#pragma mark - iOS 26+ UITabBar icon clipping & iOS 27.1+ preferredVerticalBarBehavior (MRC)

static NSInteger (*LC32OrigPreferredVerticalBarBehavior)(id, SEL);
static NSInteger LC32HookPreferredVerticalBarBehavior(id self, SEL _cmd) {
    const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
    if((sdk != 0 && sdk < 0x001b0000) ||
       [(id)object_getClass(self) isGuestClass]) {
        return 0; // UIVerticalBarBehaviorDisabled
    }
    if(LC32OrigPreferredVerticalBarBehavior) {
        return LC32OrigPreferredVerticalBarBehavior(self, _cmd);
    }
    return 0;
}

static void (*LC32OrigTabBarLayoutSubviews)(id, SEL);

static void LC32AdjustTabBarButtonSubviews(
        UIView *container, NSUInteger depth, UITabBarItem *item) {
    if(!container || depth > 4) return;
    UIImageView *imgView = nil;
    UILabel *label = nil;
    for(UIView *sub in container.subviews) {
        if(!imgView && [sub isKindOfClass:UIImageView.class]) {
            imgView = (UIImageView *)sub;
        } else if(!label && [sub isKindOfClass:UILabel.class]) {
            label = (UILabel *)sub;
        }
    }
    if(imgView && label) {
        CGRect imgFrame = imgView.frame;
        CGRect lblFrame = label.frame;
        const CGFloat maxIconDim = 30.0;
        if(imgFrame.size.width > maxIconDim || imgFrame.size.height > maxIconDim) {
            const CGFloat targetDim = 28.0;
            const CGFloat centerX = CGRectGetMidX(imgFrame);
            const CGFloat bottomY = CGRectGetMaxY(imgFrame);
            const CGFloat newMaxY =
                (lblFrame.size.height > 0.0 && bottomY > CGRectGetMinY(lblFrame) - 1.0)
                    ? (CGRectGetMinY(lblFrame) - 2.0)
                    : bottomY;
            imgView.contentMode = UIViewContentModeScaleAspectFit;
            imgView.frame = CGRectMake(
                centerX - targetDim * 0.5,
                newMaxY - targetDim,
                targetDim,
                targetDim);
            if(item &&
               UIOffsetEqualToOffset(item.titlePositionAdjustment, UIOffsetZero) &&
               CGRectGetMaxY(imgView.frame) > CGRectGetMinY(lblFrame)) {
                item.titlePositionAdjustment = UIOffsetMake(0.0, 2.0);
            }
        }
        return;
    }
    for(UIView *sub in container.subviews) {
        LC32AdjustTabBarButtonSubviews(sub, depth + 1, item);
    }
}

static void LC32HookTabBarLayoutSubviews(id self, SEL _cmd) {
    if(LC32OrigTabBarLayoutSubviews) {
        LC32OrigTabBarLayoutSubviews(self, _cmd);
    }
    if(@available(iOS 26.0, *)) {
        const uint32_t sdk = LC32GetGuestExecutableSDKVersion();
        if(sdk >= 0x001a0000) return;
        UITabBar *tabBar = (UITabBar *)self;
        NSArray<UITabBarItem *> *items = tabBar.items;
        NSUInteger buttonIndex = 0;
        for(UIView *sub in tabBar.subviews) {
            const char *clsName = class_getName(object_getClass(sub));
            if(!clsName) continue;
            if(strstr(clsName, "TabBarButton") == nullptr &&
               strstr(clsName, "TabButton") == nullptr) {
                continue;
            }
            UITabBarItem *item =
                buttonIndex < items.count ? items[buttonIndex] : nil;
            LC32AdjustTabBarButtonSubviews(sub, 0, item);
            ++buttonIndex;
        }
    }
}

@interface LC32ModernBarCompatHooks : NSObject
@end

@implementation LC32ModernBarCompatHooks
+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL pvbbSel = sel_registerName("preferredVerticalBarBehavior");
        Method pvbbMethod = class_getInstanceMethod(
            UIViewController.class, pvbbSel);
        if(pvbbMethod) {
            LC32OrigPreferredVerticalBarBehavior =
                (NSInteger (*)(id, SEL))method_getImplementation(pvbbMethod);
            method_setImplementation(
                pvbbMethod, (IMP)LC32HookPreferredVerticalBarBehavior);
        }
        Method layoutMethod = class_getInstanceMethod(
            UITabBar.class, @selector(layoutSubviews));
        if(layoutMethod) {
            LC32OrigTabBarLayoutSubviews =
                (void (*)(id, SEL))method_getImplementation(layoutMethod);
            method_setImplementation(
                layoutMethod, (IMP)LC32HookTabBarLayoutSubviews);
        }
    });
}
@end

#pragma mark - System prompt suppression triggers (Bluetooth / Local Network) (MRC)

static id LC32PromptHookInitDelegateQueue(
        id self, SEL _cmd, id delegate, dispatch_queue_t queue) {
    LC32NoteSystemPromptExpected();
    using Fn = id (*)(id, SEL, id, dispatch_queue_t);
    return ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, delegate, queue);
}

static id LC32PromptHookInitDelegateQueueOptions(
        id self, SEL _cmd, id delegate, dispatch_queue_t queue,
        NSDictionary *options) {
    LC32NoteSystemPromptExpected();
    using Fn = id (*)(id, SEL, id, dispatch_queue_t, NSDictionary *);
    return ((Fn)LC32NativeHostMethod(self, _cmd))(
        self, _cmd, delegate, queue, options);
}

static void LC32PromptHookScanForPeripherals(
        id self, SEL _cmd, NSArray *services, NSDictionary *options) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL, NSArray *, NSDictionary *);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, services, options);
}

static void LC32PromptHookStartAdvertising(
        id self, SEL _cmd, NSDictionary *data) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL, NSDictionary *);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, data);
}

static void LC32PromptHookVoidNoArg(id self, SEL _cmd) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd);
}

static void LC32PromptHookNSUIntegerArg(id self, SEL _cmd, NSUInteger arg) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL, NSUInteger);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, arg);
}

static void LC32PromptHookDoubleArg(id self, SEL _cmd, double arg) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL, double);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, arg);
}

static void LC32PromptHookSearchForServices(
        id self, SEL _cmd, NSString *type, NSString *domain) {
    LC32NoteSystemPromptExpected();
    using Fn = void (*)(id, SEL, NSString *, NSString *);
    ((Fn)LC32NativeHostMethod(self, _cmd))(self, _cmd, type, domain);
}

static void LC32InstallPromptTriggerHook(
        Class cls, const char *origName, const char *replName, IMP imp) {
    if(!cls || !origName || !replName || !imp) return;
    SEL original = sel_registerName(origName);
    Method m = class_getInstanceMethod(cls, original);
    if(!m) return;
    SEL replacement = sel_registerName(replName);
    class_addMethod(cls, replacement, imp, method_getTypeEncoding(m));
    LC32RegisterHostSelectorHook(cls, original, {replacement, nullptr});
}

@interface LC32SystemPromptTriggerHooks : NSObject
@end

@implementation LC32SystemPromptTriggerHooks
+ (void)load {
    if(Class central = NSClassFromString(@"CBCentralManager")) {
        LC32InstallPromptTriggerHook(
            central, "initWithDelegate:queue:",
            "lc32_promptInitWithDelegate:queue:",
            (IMP)LC32PromptHookInitDelegateQueue);
        LC32InstallPromptTriggerHook(
            central, "initWithDelegate:queue:options:",
            "lc32_promptInitWithDelegate:queue:options:",
            (IMP)LC32PromptHookInitDelegateQueueOptions);
        LC32InstallPromptTriggerHook(
            central, "scanForPeripheralsWithServices:options:",
            "lc32_promptScanForPeripheralsWithServices:options:",
            (IMP)LC32PromptHookScanForPeripherals);
    }
    if(Class peripheral = NSClassFromString(@"CBPeripheralManager")) {
        LC32InstallPromptTriggerHook(
            peripheral, "initWithDelegate:queue:",
            "lc32_promptPeripInitWithDelegate:queue:",
            (IMP)LC32PromptHookInitDelegateQueue);
        LC32InstallPromptTriggerHook(
            peripheral, "initWithDelegate:queue:options:",
            "lc32_promptPeripInitWithDelegate:queue:options:",
            (IMP)LC32PromptHookInitDelegateQueueOptions);
        LC32InstallPromptTriggerHook(
            peripheral, "startAdvertising:",
            "lc32_promptStartAdvertising:",
            (IMP)LC32PromptHookStartAdvertising);
    }
    if(Class netService = NSClassFromString(@"NSNetService")) {
        LC32InstallPromptTriggerHook(
            netService, "publish",
            "lc32_promptPublish",
            (IMP)LC32PromptHookVoidNoArg);
        LC32InstallPromptTriggerHook(
            netService, "publishWithOptions:",
            "lc32_promptPublishWithOptions:",
            (IMP)LC32PromptHookNSUIntegerArg);
        LC32InstallPromptTriggerHook(
            netService, "resolveWithTimeout:",
            "lc32_promptResolveWithTimeout:",
            (IMP)LC32PromptHookDoubleArg);
    }
    if(Class netBrowser = NSClassFromString(@"NSNetServiceBrowser")) {
        LC32InstallPromptTriggerHook(
            netBrowser, "searchForServicesOfType:inDomain:",
            "lc32_promptSearchForServicesOfType:inDomain:",
            (IMP)LC32PromptHookSearchForServices);
    }
}
@end

#pragma mark - UIImagePickerController cameraOverlayView & UIDevice proximityMonitoringEnabled (MRC)

static const void *const kLC32HasCameraOverlayKey = &kLC32HasCameraOverlayKey;
static const void *const kLC32CameraOverlayViewKey = &kLC32CameraOverlayViewKey;

@interface UIImagePickerController (LC32CameraOverlayNilSemantics)
- (UIView *)lc32_guestCameraOverlayView;
- (void)lc32_guestSetCameraOverlayView:(UIView *)cameraOverlayView;
@end

@implementation UIImagePickerController (LC32CameraOverlayNilSemantics)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(cameraOverlayView),
        {@selector(lc32_guestCameraOverlayView), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setCameraOverlayView:),
        {@selector(lc32_guestSetCameraOverlayView:), nullptr});
}
- (UIView *)lc32_guestCameraOverlayView {
    if(!objc_getAssociatedObject(self, kLC32HasCameraOverlayKey)) {
        return nil;
    }
    return objc_getAssociatedObject(self, kLC32CameraOverlayViewKey);
}
- (void)lc32_guestSetCameraOverlayView:(UIView *)cameraOverlayView {
    objc_setAssociatedObject(self, kLC32HasCameraOverlayKey,
                             @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, kLC32CameraOverlayViewKey,
                             cameraOverlayView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const SEL original = @selector(setCameraOverlayView:);
    using Setter = void (*)(id, SEL, UIView *);
    ((Setter)LC32NativeHostMethod(self, original))(
        self, original, cameraOverlayView);
}
@end

static const void *const kLC32ProximityEnabledKey = &kLC32ProximityEnabledKey;

@interface UIDevice (LC32ProximityMonitoringShadow)
- (BOOL)lc32_guestIsProximityMonitoringEnabled;
- (void)lc32_guestSetProximityMonitoringEnabled:(BOOL)enabled;
@end

@implementation UIDevice (LC32ProximityMonitoringShadow)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(isProximityMonitoringEnabled),
        {@selector(lc32_guestIsProximityMonitoringEnabled), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setProximityMonitoringEnabled:),
        {@selector(lc32_guestSetProximityMonitoringEnabled:), nullptr});
}
- (BOOL)lc32_guestIsProximityMonitoringEnabled {
    NSNumber *shadow = objc_getAssociatedObject(self, kLC32ProximityEnabledKey);
    if(shadow != nil) {
        return shadow.boolValue;
    }
    const SEL original = @selector(isProximityMonitoringEnabled);
    using Getter = BOOL (*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, original))(self, original);
}
- (void)lc32_guestSetProximityMonitoringEnabled:(BOOL)enabled {
    objc_setAssociatedObject(self, kLC32ProximityEnabledKey,
                             @(enabled), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const SEL original = @selector(setProximityMonitoringEnabled:);
    using Setter = void (*)(id, SEL, BOOL);
    ((Setter)LC32NativeHostMethod(self, original))(self, original, enabled);
}
@end

#pragma mark - Fixed-landscape UIView -frame hook (kingfisher 79b51db, MRC)

@interface UIView (LC32FixedLandscapeFrameHook)
- (CGRect)lc32_guestFrame;
@end

@implementation UIView (LC32FixedLandscapeFrameHook)
+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(frame),
        {@selector(lc32_guestFrame), nullptr});
}
- (CGRect)lc32_guestFrame {
    const SEL original = @selector(frame);
    using FrameFn = CGRect (*)(id, SEL);
    CGRect frame = ((FrameFn)LC32NativeHostMethod(self, original))(
        self, original);
    if(!LC32ShouldUseLegacyPortraitFrameForFixedLandscapeView(self)) {
        return frame;
    }
    return LC32ConvertFixedLandscapeViewFrame(self, frame);
}
@end
