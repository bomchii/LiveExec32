#import <LC32/LC32.h>
#import <CoreGraphics/CoreGraphics+LC32.h>
#import <UIKit/UIKit+LC32.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include "LC32LegacyCanvas.h"
#include "LC32UIKitCompatibility.h"
#include <LC32AccelRotation.h>

#include <dlfcn.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

const NSString *UIApplicationStatusBarHeightChangedNotification = @"UIApplicationStatusBarHeightChangedNotification";
UIAccessibilityTraits UIAccessibilityTraitNone = 0;
UIAccessibilityTraits UIAccessibilityTraitButton = UINT64_C(1);
UIAccessibilityTraits UIAccessibilityTraitSelected = UINT64_C(8);
UIAccessibilityTraits UIAccessibilityTraitStaticText = UINT64_C(64);
UIAccessibilityNotifications UIAccessibilityLayoutChangedNotification = 1001;

NSNotificationName const UIApplicationDidBecomeActiveNotification =
    @"UIApplicationDidBecomeActiveNotification";
NSNotificationName const UIApplicationDidChangeStatusBarOrientationNotification =
    @"UIApplicationDidChangeStatusBarOrientationNotification";
NSNotificationName const UIApplicationDidChangeStatusBarFrameNotification =
    @"UIApplicationDidChangeStatusBarFrameNotification";
NSNotificationName const UIApplicationDidFinishLaunchingNotification =
    @"UIApplicationDidFinishLaunchingNotification";
NSNotificationName const UIApplicationDidEnterBackgroundNotification =
    @"UIApplicationDidEnterBackgroundNotification";
NSNotificationName const UIApplicationDidReceiveMemoryWarningNotification =
    @"UIApplicationDidReceiveMemoryWarningNotification";
NSNotificationName const UIApplicationSignificantTimeChangeNotification =
    @"UIApplicationSignificantTimeChangeNotification";
NSNotificationName const UIApplicationWillResignActiveNotification =
    @"UIApplicationWillResignActiveNotification";
NSNotificationName const UIApplicationWillEnterForegroundNotification =
    @"UIApplicationWillEnterForegroundNotification";
NSNotificationName const UIApplicationWillTerminateNotification =
    @"UIApplicationWillTerminateNotification";
NSNotificationName const UIApplicationProtectedDataDidBecomeAvailable =
    @"UIApplicationProtectedDataDidBecomeAvailable";
NSNotificationName const UIApplicationProtectedDataWillBecomeUnavailable =
    @"UIApplicationProtectedDataWillBecomeUnavailable";
UIApplicationLaunchOptionsKey const UIApplicationLaunchOptionsLocalNotificationKey =
    @"UIApplicationLaunchOptionsLocalNotificationKey";
UIApplicationLaunchOptionsKey const UIApplicationLaunchOptionsRemoteNotificationKey =
    @"UIApplicationLaunchOptionsRemoteNotificationKey";
NSString *const UIApplicationStatusBarOrientationUserInfoKey =
    @"UIApplicationStatusBarOrientationUserInfoKey";
NSNotificationName const UIApplicationWillChangeStatusBarOrientationNotification =
    @"UIApplicationWillChangeStatusBarOrientationNotification";
NSNotificationName const UIDeviceOrientationDidChangeNotification =
    @"UIDeviceOrientationDidChangeNotification";
NSNotificationName const UIDeviceBatteryLevelDidChangeNotification =
    @"UIDeviceBatteryLevelDidChangeNotification";
NSNotificationName const UIDeviceBatteryStateDidChangeNotification =
    @"UIDeviceBatteryStateDidChangeNotification";

const UIBackgroundTaskIdentifier UIBackgroundTaskInvalid = 0;

NSString *const UIImagePickerControllerEditedImage =
    @"UIImagePickerControllerEditedImage";
NSString *const UIImagePickerControllerOriginalImage =
    @"UIImagePickerControllerOriginalImage";
NSString *const UIImagePickerControllerMediaType =
    @"UIImagePickerControllerMediaType";
NSString *const UIImagePickerControllerMediaURL =
    @"UIImagePickerControllerMediaURL";

NSString *const UILocalNotificationDefaultSoundName =
    @"UILocalNotificationDefaultSoundName";
NSNotificationName const UIMenuControllerDidHideMenuNotification =
    @"UIMenuControllerDidHideMenuNotification";

NSString *const UIKeyboardAnimationCurveUserInfoKey =
    @"UIKeyboardAnimationCurveUserInfoKey";
NSString *const UIKeyboardAnimationDurationUserInfoKey =
    @"UIKeyboardAnimationDurationUserInfoKey";
NSString *const UIKeyboardBoundsUserInfoKey =
    @"UIKeyboardBoundsUserInfoKey";
NSNotificationName const UIKeyboardDidHideNotification =
    @"UIKeyboardDidHideNotification";
NSNotificationName const UIKeyboardDidShowNotification =
    @"UIKeyboardDidShowNotification";
NSString *const UIKeyboardFrameBeginUserInfoKey =
    @"UIKeyboardFrameBeginUserInfoKey";
NSString *const UIKeyboardFrameEndUserInfoKey =
    @"UIKeyboardFrameEndUserInfoKey";
NSNotificationName const UIKeyboardWillHideNotification =
    @"UIKeyboardWillHideNotification";
NSNotificationName const UIKeyboardWillShowNotification =
    @"UIKeyboardWillShowNotification";

NSNotificationName const UIScreenDidConnectNotification =
    @"UIScreenDidConnectNotification";
NSNotificationName const UIScreenDidDisconnectNotification =
    @"UIScreenDidDisconnectNotification";

NSString *const UITextAttributeFont = @"NSFont";
NSString *const UITextAttributeTextColor = @"NSColor";
NSString *const UITextAttributeTextShadowColor = @"TextShadowColor";
NSString *const UITextAttributeTextShadowOffset = @"TextShadowOffset";
NSNotificationName const UITextFieldTextDidChangeNotification =
    @"UITextFieldTextDidChangeNotification";
NSNotificationName const UITextViewTextDidChangeNotification =
    @"UITextViewTextDidChangeNotification";

NSNotificationName const UIWindowDidBecomeVisibleNotification =
    @"UIWindowDidBecomeVisibleNotification";
NSNotificationName const UIWindowDidBecomeKeyNotification =
    @"UIWindowDidBecomeKeyNotification";

const UIEdgeInsets UIEdgeInsetsZero = {0,0,0,0};
const UIOffset UIOffsetZero = {0,0};
const UIWindowLevel UIWindowLevelAlert = 2000.0f;
const UIWindowLevel UIWindowLevelNormal = 0.0f;
const UIWindowLevel UIWindowLevelStatusBar = 1000.0f;
const CGFloat UIScrollViewDecelerationRateNormal = 0.998f;
const CGFloat UIScrollViewDecelerationRateFast = 0.99f;
NSRunLoopMode const UITrackingRunLoopMode = @"UITrackingRunLoopMode";

static pthread_once_t LC32LegacyAdMobOnce = PTHREAD_ONCE_INIT;
#if LC32_UIKIT_COMPATIBILITY
static pthread_once_t LC32LegacyCompatibilityOnce = PTHREAD_ONCE_INIT;
static BOOL LC32LegacyCompatibilityEnabled = YES;
#endif
static pthread_once_t LC32VoiceOverOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32HostUIAccessibilityIsVoiceOverRunning;
static pthread_once_t LC32AccessibilityPostOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32HostUIAccessibilityPostNotification;
static pthread_once_t LC32GuidedAccessOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32HostUIAccessibilityIsGuidedAccessEnabled;
static pthread_once_t LC32LegacyUniqueIdentifierOnce = PTHREAD_ONCE_INIT;
static NSString *LC32LegacyUniqueIdentifierFallback;
#if LC32_UIKIT_COMPATIBILITY
static pthread_once_t LC32LegacyCanvasOnce = PTHREAD_ONCE_INIT;
static BOOL LC32LegacyIPadCanvasRequired;
static BOOL LC32LegacyIPadStatusBarHidden;
static BOOL LC32LegacyPhoneCanvasRequired;

static void LC32ResolveLegacyCompatibility(void) {
    const uint64_t getter = LC32Dlsym(
        "LC32UIKitLegacyCompatibilityEnabled", YES);
    /* Older hosts do not export the experiment switch. Preserve their
     * existing behavior rather than silently disabling guest adaptations. */
    if(getter) {
        LC32LegacyCompatibilityEnabled = LC32InvokeHostCRet32(getter) != 0;
    }
}
#endif

BOOL LC32GuestUIKitLegacyCompatibilityEnabled(void) {
#if LC32_UIKIT_COMPATIBILITY
    pthread_once(&LC32LegacyCompatibilityOnce,
        LC32ResolveLegacyCompatibility);
    return LC32LegacyCompatibilityEnabled;
#else
    return NO;
#endif
}

static void LC32ResolveLegacyUniqueIdentifierFallback(void) {
    static NSString *const preferenceKey =
        @"LC32LegacyUIDeviceUniqueIdentifier";
    NSString *applicationID = NSBundle.mainBundle.bundleIdentifier;
    NSString *identifier = nil;

    if(applicationID.length) {
        CFPropertyListRef stored = CFPreferencesCopyAppValue(
            (__bridge CFStringRef)preferenceKey,
            (__bridge CFStringRef)applicationID);
        id storedObject = CFBridgingRelease(stored);
        if([storedObject isKindOfClass:NSString.class] &&
                [storedObject length]) {
            identifier = storedObject;
        }
    }

    if(!identifier.length) {
        identifier = NSUUID.UUID.UUIDString;
        if(applicationID.length && identifier.length) {
            CFPreferencesSetAppValue(
                (__bridge CFStringRef)preferenceKey,
                (__bridge CFStringRef)identifier,
                (__bridge CFStringRef)applicationID);
            CFPreferencesAppSynchronize(
                (__bridge CFStringRef)applicationID);
        }
    }

    /* NSUUID should not fail, but old callers generally assume this API can
     * never return nil and often pass UTF8String straight to strcpy. */
    LC32LegacyUniqueIdentifierFallback = [(identifier.length
        ? identifier : @"00000000-0000-0000-0000-000000000000") copy];
}

#if LC32_UIKIT_COMPATIBILITY
static void LC32ResolveLegacyCanvas(void) {
    const BOOL compatibility = LC32GuestUIKitLegacyCompatibilityEnabled();
    NSBundle *bundle = NSBundle.mainBundle;
    NSDictionary *info = bundle.infoDictionary;
    const uint64_t getter = LC32Dlsym(
        "LC32GetGuestExecutableSDKVersion", YES);
    const uint32_t sdkVersion = getter
        ? LC32InvokeHostCRet32(getter) : 0;
    const LC32LegacyIPadCanvasKind canvasKind =
        LC32BundleLegacyIPadCanvasKind(bundle, sdkVersion);
    const uint64_t canvasGetter = LC32Dlsym(
        "LC32UIKitLegacyIPadCanvasEnabled", YES);
    LC32LegacyIPadCanvasRequired = canvasGetter
        ? LC32InvokeHostCRet32(canvasGetter) != 0
        : compatibility && canvasKind != LC32LegacyIPadCanvasNone;
    LC32LegacyPhoneCanvasRequired = compatibility && getter &&
        LC32BundleUsesFixedLandscapePhoneCanvas(bundle, sdkVersion);
    LC32LegacyIPadStatusBarHidden = [[info objectForKey:
        @"UIStatusBarHidden"] boolValue];
}

static BOOL LC32RequiresLegacyIPadCanvas(void) {
    pthread_once(&LC32LegacyCanvasOnce, LC32ResolveLegacyCanvas);
    return LC32LegacyIPadCanvasRequired;
}

static BOOL LC32ScreenNeedsLegacyIPadCanvas(CGRect hostBounds) {
    if(!LC32RequiresLegacyIPadCanvas()) return NO;
    const CGFloat shortEdge = MIN(hostBounds.size.width,
                                  hostBounds.size.height);
    /* A full-size iPad canvas has never had a short edge below 600 points.
     * A smaller value means that an iPad-only guest is running inside a
     * phone/classic host scene and needs a coherent virtual canvas. */
    return shortEdge > 0 && shortEdge < 600;
}

static BOOL LC32RequiresFixedLandscapePhoneCanvas(void) {
    pthread_once(&LC32LegacyCanvasOnce, LC32ResolveLegacyCanvas);
    return LC32LegacyPhoneCanvasRequired;
}

#endif

static CGRect LC32HostScreenRect(UIScreen *screen, SEL selector) {
    static uint64_t boundsSelector __attribute__((aligned(8)));
    static uint64_t applicationFrameSelector __attribute__((aligned(8)));
    uint64_t *storage = selector == @selector(bounds)
        ? &boundsSelector : &applicationFrameSelector;
    const uint64_t hostSelector = LC32CachedHostSelector(
        storage, selector, YES);
    LC32Floats4_64 hostResult;
    LC32InvokeHostSelector(screen.host_self, hostSelector,
                           &hostResult, sizeof(hostResult), (uint64_t)0);
    CGRect guestResult;
    LC32Guest4Floats(&hostResult, &guestResult);
    return guestResult;
}

#if LC32_UIKIT_COMPATIBILITY
static pthread_once_t LC32LegacyScreenCoordinatesOnce = PTHREAD_ONCE_INIT;
static BOOL LC32UsesLegacyScreenCoordinates;

static void LC32ResolveLegacyScreenCoordinates(void) {
    if(!LC32GuestUIKitLegacyCompatibilityEnabled()) return;
    const uint64_t getter = LC32Dlsym(
        "LC32GetGuestExecutableSDKVersion", YES);
    const uint32_t sdkVersion = getter
        ? LC32InvokeHostCRet32(getter) : 0;
    LC32UsesLegacyScreenCoordinates =
        sdkVersion != 0 && sdkVersion < 0x00080000;
}

static BOOL LC32GuestUsesLegacyScreenCoordinates(void) {
    pthread_once(&LC32LegacyScreenCoordinatesOnce,
        LC32ResolveLegacyScreenCoordinates);
    return LC32UsesLegacyScreenCoordinates;
}

#endif

static void LC32ResolveVoiceOverFunction(void) {
    LC32HostUIAccessibilityIsVoiceOverRunning =
        LC32Dlsym("UIAccessibilityIsVoiceOverRunning", YES);
}

BOOL UIAccessibilityIsVoiceOverRunning(void) {
    pthread_once(&LC32VoiceOverOnce, LC32ResolveVoiceOverFunction);
    if(!LC32HostUIAccessibilityIsVoiceOverRunning) return NO;
    return (BOOL)LC32InvokeHostCRet32(
        LC32HostUIAccessibilityIsVoiceOverRunning);
}

static void LC32ResolveAccessibilityPostFunction(void) {
    LC32HostUIAccessibilityPostNotification =
        LC32Dlsym("LC32_UIKit_UIAccessibilityPostNotification", YES);
}

void UIAccessibilityPostNotification(
        UIAccessibilityNotifications notification, id argument) {
    pthread_once(&LC32AccessibilityPostOnce,
        LC32ResolveAccessibilityPostFunction);
    if(!LC32HostUIAccessibilityPostNotification) return;
    /* The payload is an Objective-C object, so translate its guest proxy
     * before forwarding instead of exposing the ARM32 pointer to UIKit.
     * Spell the host pointer as two words: SVC 1002 forwards only r2/r3
     * directly, then gives the wrapper the guest stack pointer. */
    const uint64_t hostArgument = [argument host_self];
    (void)LC32InvokeHostCRet32(LC32HostUIAccessibilityPostNotification,
        (uint32_t)notification, (uint32_t)hostArgument,
        (uint32_t)(hostArgument >> 32));
}

static void LC32ResolveGuidedAccessFunction(void) {
    LC32HostUIAccessibilityIsGuidedAccessEnabled =
        LC32Dlsym("UIAccessibilityIsGuidedAccessEnabled", YES);
}

BOOL UIAccessibilityIsGuidedAccessEnabled(void) {
    pthread_once(&LC32GuidedAccessOnce, LC32ResolveGuidedAccessFunction);
    if(!LC32HostUIAccessibilityIsGuidedAccessEnabled) return NO;
    return (BOOL)LC32InvokeHostCRet32(
        LC32HostUIAccessibilityIsGuidedAccessEnabled);
}

static void LC32NoopLegacyGADBannerLoadRequest(id self, SEL _cmd,
                                               id request) {
    (void)self;
    (void)_cmd;
    (void)request;
}

static void LC32NoopLegacyAdVoid(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
}

static uintptr_t LC32NoopLegacyAdZero(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 0;
}

static uint64_t LC32NoopLegacyAdZero64(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return 0;
}

static BOOL LC32NoopLegacyAdYes(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return YES;
}

static void LC32StubLegacyAdMethodYes(const char *className,
                                      const char *selectorName,
                                      BOOL isClassMethod) {
    Class cls = objc_getClass(className);
    if(!cls) return;

    SEL selector = sel_getUid(selectorName);
    if(!selector) return;

    Method method = isClassMethod
        ? class_getClassMethod(cls, selector)
        : class_getInstanceMethod(cls, selector);
    if(!method) return;

    char *returnType = method_copyReturnType(method);
    if(!returnType) return;

    const char *enc = returnType;
    while(*enc == 'r' || *enc == 'n' || *enc == 'N' ||
          *enc == 'o' || *enc == 'O' || *enc == 'R' ||
          *enc == 'V') {
        enc++;
    }

    const BOOL isBoolLike =
        (*enc == 'c' || *enc == 'C' || *enc == 'B' ||
         *enc == 'i' || *enc == 'I');
    free(returnType);

    if(!isBoolLike) return;
    method_setImplementation(method, (IMP)LC32NoopLegacyAdYes);
    printf("LC32: stubbed legacy ad SDK method %c[%s %s] -> YES\n",
           isClassMethod ? '+' : '-', className, selectorName);
}

static void LC32StubLegacyAdMethod(const char *className,
                                   const char *selectorName,
                                   BOOL isClassMethod) {
    Class cls = objc_getClass(className);
    if(!cls) return;

    SEL selector = sel_getUid(selectorName);
    if(!selector) return;

    Method method = isClassMethod
        ? class_getClassMethod(cls, selector)
        : class_getInstanceMethod(cls, selector);
    if(!method) return;

    char *returnType = method_copyReturnType(method);
    if(!returnType) return;

    const char *enc = returnType;
    while(*enc == 'r' || *enc == 'n' || *enc == 'N' ||
          *enc == 'o' || *enc == 'O' || *enc == 'R' ||
          *enc == 'V') {
        enc++;
    }

    IMP replacement = NULL;
    switch(*enc) {
        case 'v':
            replacement = (IMP)LC32NoopLegacyAdVoid;
            break;
        case 'q':
        case 'Q':
            replacement = (IMP)LC32NoopLegacyAdZero64;
            break;
        case '@':
        case '#':
        case ':':
        case 'c':
        case 'C':
        case 's':
        case 'S':
        case 'i':
        case 'I':
        case 'l':
        case 'L':
        case 'B':
        case '*':
        case '^':
            replacement = (IMP)LC32NoopLegacyAdZero;
            break;
        default:
            break;
    }
    free(returnType);

    if(!replacement) return;
    method_setImplementation(method, replacement);
    printf("LC32: disabled legacy ad SDK method %c[%s %s]\n",
           isClassMethod ? '+' : '-', className, selectorName);
}

static id LC32GetLegacyAdDelegate(id self) {
    if(!self) return nil;
    SEL delegateSel = sel_getUid("delegate");
    if(!delegateSel || ![self respondsToSelector:delegateSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(self, delegateSel);
}

static void LC32DispatchLegacyAdCloseCallbacks(id owner, id explicitDelegate,
                                                NSString *zoneOrPlacement) {
    id delegate = explicitDelegate ?: LC32GetLegacyAdDelegate(owner);
    if(!delegate) return;
    NSError *error = [NSError errorWithDomain:@"LC32LegacyAdErrorDomain"
                                         code:-1
                                     userInfo:@{
        NSLocalizedDescriptionKey: @"Legacy ad SDK disabled"
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        static const char *const kNoArgSelectors[] = {
            "adDidDismissScreen:",
            "interstitialDidDismissScreen:",
            "interstitialWillDismissScreen:",
            "onVungleAdFinished",
            "vungleSDKwillCloseAdWithViewInfo:",
            "revMobAdDismissed",
            "revMobUserClosedTheAd",
            "didDismissInterstitial",
            "didCloseInterstitial",
        };
        for(size_t i = 0;
            i < sizeof(kNoArgSelectors) / sizeof(kNoArgSelectors[0]); i++) {
            SEL sel = sel_getUid(kNoArgSelectors[i]);
            if(!sel || ![delegate respondsToSelector:sel]) continue;
            const char *name = kNoArgSelectors[i];
            if(name[strlen(name) - 1] == ':') {
                ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel, owner);
            } else {
                ((void (*)(id, SEL))objc_msgSend)(delegate, sel);
            }
        }
        static const char *const kFailWithErrorSelectors[] = {
            "adView:didFailToReceiveAdWithError:",
            "interstitial:didFailToReceiveAdWithError:",
            "didFailToLoadRewardedVideo:withError:",
            "didFailToShowAdWithError:",
            "revMobAdDidFailWithError:",
        };
        for(size_t i = 0;
            i < sizeof(kFailWithErrorSelectors) /
                sizeof(kFailWithErrorSelectors[0]); i++) {
            SEL sel = sel_getUid(kFailWithErrorSelectors[i]);
            if(!sel || ![delegate respondsToSelector:sel]) continue;
            ((void (*)(id, SEL, id, id))objc_msgSend)(
                delegate, sel, owner, error);
        }
        SEL adColonyFailSel = sel_getUid(
            "onAdColonyAdAttemptFinished:inZone:");
        if(adColonyFailSel && [delegate respondsToSelector:adColonyFailSel]) {
            ((void (*)(id, SEL, BOOL, id))objc_msgSend)(
                delegate, adColonyFailSel, NO, zoneOrPlacement);
        }
        SEL chartboostFailSel = sel_getUid(
            "didFailToLoadInterstitial:withError:");
        if(chartboostFailSel &&
           [delegate respondsToSelector:chartboostFailSel]) {
            ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
                delegate, chartboostFailSel, zoneOrPlacement ?: @"", 0);
        }
        SEL unityFinishSel = sel_getUid(
            "unityAdsDidFinish:withState:");
        if(unityFinishSel && [delegate respondsToSelector:unityFinishSel]) {
            ((void (*)(id, SEL, id, NSInteger))objc_msgSend)(
                delegate, unityFinishSel, zoneOrPlacement ?: @"", 0);
        }
        SEL adColonyLegacySel = sel_getUid(
            "adColonyNoAdAvailableInZone:");
        if(adColonyLegacySel &&
           [delegate respondsToSelector:adColonyLegacySel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                delegate, adColonyLegacySel, zoneOrPlacement ?: @"");
        }
    });
}

static void LC32NoopLegacyAdShowVoid(id self, SEL _cmd) {
    (void)_cmd;
    LC32DispatchLegacyAdCloseCallbacks(self, nil, nil);
}

static void LC32NoopLegacyAdShowObj(id self, SEL _cmd, id arg1) {
    (void)_cmd;
    NSString *zone = [arg1 isKindOfClass:[NSString class]] ? arg1 : nil;
    LC32DispatchLegacyAdCloseCallbacks(self, nil, zone);
}

static void LC32NoopLegacyAdShowObjDelegate(id self, SEL _cmd,
                                            id arg1, id delegate) {
    (void)_cmd;
    NSString *zone = [arg1 isKindOfClass:[NSString class]] ? arg1 : nil;
    LC32DispatchLegacyAdCloseCallbacks(self, delegate, zone);
}

static void LC32StubLegacyAdShowMethod(const char *className,
                                       const char *selectorName,
                                       BOOL isClassMethod,
                                       int argKind) {
    Class cls = objc_getClass(className);
    if(!cls) return;
    SEL selector = sel_getUid(selectorName);
    if(!selector) return;
    Method method = isClassMethod
        ? class_getClassMethod(cls, selector)
        : class_getInstanceMethod(cls, selector);
    if(!method) return;
    char *returnType = method_copyReturnType(method);
    if(!returnType) return;
    const char *enc = returnType;
    while(*enc == 'r' || *enc == 'n' || *enc == 'N' ||
          *enc == 'o' || *enc == 'O' || *enc == 'R' ||
          *enc == 'V') {
        enc++;
    }
    const BOOL isVoid = (*enc == 'v');
    free(returnType);
    if(!isVoid) {
        LC32StubLegacyAdMethod(className, selectorName, isClassMethod);
        return;
    }
    IMP replacement = (IMP)LC32NoopLegacyAdShowVoid;
    if(argKind == 1) replacement = (IMP)LC32NoopLegacyAdShowObj;
    else if(argKind == 2) replacement = (IMP)LC32NoopLegacyAdShowObjDelegate;
    method_setImplementation(method, replacement);
    printf("LC32: stubbed legacy ad show method %c[%s %s] (async dismiss)\n",
           isClassMethod ? '+' : '-', className, selectorName);
}

static BOOL LC32ClassNameMatchesPrefix(const char *className,
                                       const char *prefix) {
    if(!className || !prefix) return NO;
    const size_t len = strlen(prefix);
    return strncmp(className, prefix, len) == 0;
}

static BOOL LC32SelectorIsSafeToStubForSDK(const char *selName) {
    if(!selName || selName[0] == '\0' || selName[0] == '.') return NO;
    if(strcmp(selName, "init") == 0 ||
       strcmp(selName, "dealloc") == 0 ||
       strcmp(selName, "retain") == 0 ||
       strcmp(selName, "release") == 0 ||
       strcmp(selName, "autorelease") == 0 ||
       strcmp(selName, "description") == 0 ||
       strcmp(selName, "hash") == 0 ||
       strcmp(selName, "isEqual:") == 0 ||
       strcmp(selName, "copyWithZone:") == 0 ||
       strcmp(selName, "mutableCopyWithZone:") == 0 ||
       strcmp(selName, "class") == 0 ||
       strcmp(selName, "superclass") == 0 ||
       strcmp(selName, "load") == 0 ||
       strcmp(selName, "initialize") == 0 ||
       strcmp(selName, "alloc") == 0 ||
       strcmp(selName, "allocWithZone:") == 0 ||
       strcmp(selName, "new") == 0) {
        return NO;
    }
    static const char *const kAllowedSubstrings[] = {
        "start", "Start", "connect", "Connect", "login", "Login",
        "initWith", "initialize", "Initialize", "request", "Request",
        "send", "Send", "upload", "Upload", "track", "Track",
        "log", "Log", "report", "Report", "fetch", "Fetch",
        "sync", "Sync", "launch", "Launch", "show", "Show",
        "present", "Present", "register", "Register", "enable", "Enable",
        "configure", "Configure", "post", "Post", "submit", "Submit",
        "update", "Update", "activate", "Activate", "loadAd", "getAd",
        "play", "Play",
    };
    for(size_t i = 0;
        i < sizeof(kAllowedSubstrings) / sizeof(kAllowedSubstrings[0]); i++) {
        if(strstr(selName, kAllowedSubstrings[i]) != NULL) return YES;
    }
    return NO;
}

static void LC32StubMethodsForClass(Class cls, BOOL isMeta) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if(!methods) return;
    const char *className = class_getName(cls);
    for(unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        const char *selName = sel_getName(sel);
        if(!LC32SelectorIsSafeToStubForSDK(selName)) continue;
        LC32StubLegacyAdMethod(className, selName, isMeta);
    }
    free(methods);
}

static void LC32StubClassesWithPrefixes(const char *const *prefixes,
                                        size_t prefixCount,
                                        BOOL requireOpenFeintUppercase) {
    if(!prefixes || prefixCount == 0) return;
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if(!classes) return;
    for(unsigned int i = 0; i < classCount; i++) {
        Class cls = classes[i];
        const char *name = class_getName(cls);
        if(!name) continue;
        BOOL matched = NO;
        if(requireOpenFeintUppercase &&
           name[0] == 'O' && name[1] == 'F' &&
           name[2] >= 'A' && name[2] <= 'Z') {
            matched = YES;
        }
        for(size_t p = 0; !matched && p < prefixCount; p++) {
            if(LC32ClassNameMatchesPrefix(name, prefixes[p])) {
                matched = YES;
            }
        }
        if(!matched) continue;
        LC32StubMethodsForClass(cls, NO);
        Class meta = object_getClass(cls);
        if(meta && meta != cls) {
            LC32StubMethodsForClass(meta, YES);
        }
    }
    free(classes);
}

static void LC32DisableLegacyAdMobNetworking(void) {
    /*
     * A few old games statically embedded a Google Mobile Ads release whose
     * HTTP/UIWebView stack no longer interoperates with current iOS.  Let the
     * banner remain a normal UIView, but do not start its obsolete request
     * machinery.  Resolve this at UIApplicationMain rather than in +load so
     * classes supplied by the main executable have already been registered.
     */
    Class bannerClass = objc_getClass("GADBannerView");
    if(bannerClass) {
        Method loadRequest = class_getInstanceMethod(
            bannerClass, sel_registerName("loadRequest:"));
        if(loadRequest) {
            method_setImplementation(
                loadRequest, (IMP)LC32NoopLegacyGADBannerLoadRequest);
            printf("LC32: disabled obsolete GADBannerView networking\n");
        }
    }

    const char *disableLegacyAds = getenv("LC32_DISABLE_LEGACY_ADS");
    if(disableLegacyAds && strcmp(disableLegacyAds, "0") == 0) {
        return;
    }

    static const struct {
        const char *className;
        const char *selectorName;
        BOOL isClassMethod;
    } kLegacyAdTargets[] = {
        { "Flurry", "startSession:", YES },
        { "Flurry", "startSession:withOptions:", YES },
        { "Flurry", "logEvent:", YES },
        { "Flurry", "logEvent:withParameters:", YES },
        { "FlurryAnalytics", "startSession:", YES },
        { "FlurryAnalytics", "startSession:withOptions:", YES },
        { "FlurryAnalytics", "logEvent:", YES },
        { "FlurryAnalytics", "logEvent:withParameters:", YES },
        { "Mobclix", "start", YES },
        { "Mobclix", "startWithApplicationId:", YES },
        { "InMobi", "initialize:", YES },
        { "IMAdView", "loadIMAd", NO },
        { "VungleSDK", "startWithAppId:", NO },
        { "Chartboost", "startWithAppId:appSignature:delegate:", YES },
        { "Chartboost", "startSession", NO },
        { "Chartboost", "showInterstitial:", NO },
        { "UAirship", "takeOff:", YES },
        { "UAirship", "takeOff", YES },
        { "Tapjoy", "requestTapjoyConnect:", YES },
        { "Tapjoy", "connect:", YES },
        { "TapjoyConnect", "requestTapjoyConnect:", YES },
        { "TapjoyConnect", "connect:", YES },
        { "OpenFeint", "hasUserApprovedFeint", YES },
        { "OpenFeint", "isOnline", YES },
        { "OpenFeint", "hasUserLoggedIn", YES },
        { "OpenFeint", "initializeWithProductKey:andSecret:andDisplayName:andSettings:andDelegates:", YES },
        { "OpenFeint", "initializeWithProductKey:andSecret:andDisplayName:andSettings:", YES },
        { "OpenFeint", "launchDashboard", YES },
        { "OpenFeint", "launchDashboardWithHighScorePage:", YES },
        { "OpenFeint", "launchDashboardWithListLeaderboardsPage", YES },
        { "OpenFeint", "launchDashboardWithAchievementsPage", YES },
        { "OpenFeint", "launchDashboardWithDelegate:", YES },
        { "OpenFeint", "launchDashboardWithOpenFeintPage:", YES },
        { "VGVunglePub", "startWithPubAppID:", YES },
        { "VGVunglePub", "startWithPubAppID:userData:", YES },
        { "VGVunglePub", "playModalAd:animated:", YES },
        { "VungleManager", "startWithAppId:", NO },
        { "AdMobView", "requestAdWithDelegate:", YES },
        { "GADInterstitial", "loadRequest:", NO },
        { "GADInterstitial", "presentFromRootViewController:", NO },
        { "GADRequest", "loadRequest:", NO },
        { "GADRequest", "presentFromRootViewController:", NO },
        { "AdWhirlView", "requestAdWhirlViewWithDelegate:", YES },
        { "AdWhirlView", "requestFreshAd", NO },
        { "BurstlyAnchor", "showAd", NO },
        { "BurstlyAnchor", "requestAd", NO },
        { "BurstlyAdWrapperView", "showAd", NO },
        { "BurstlyAdWrapperView", "requestAd", NO },
        { "AS_AdView", "showAd", NO },
        { "AS_AdView", "requestAd", NO },
        { "PHPublisherContentRequest", "send", NO },
        { "PHPublisherContentRequest", "preload", NO },
        { "PHPublisherOpenRequest", "send", NO },
        { "PHPublisherOpenRequest", "preload", NO },
        { "Crittercism", "enableWithAppID:", YES },
        { "Crittercism", "enableWithAppID:andDelegate:", YES },
        { "MCConfig", "start", NO },
        { "MCSession", "start", NO },
        { "MCSessionTracking", "start", NO },
        { "MCCrashReportController", "start", NO },
        { "LocalyticsSession", "startSession:", NO },
        { "LocalyticsSession", "tagEvent:", NO },
        { "LocalyticsSession", "tagEvent:attributes:", NO },
        { "LocalyticsSession", "upload", NO },
        { "LocalyticsSession", "resume", NO },
        { "LocalyticsSession", "close", NO },
        { "Localytics", "integrate:", YES },
        { "Localytics", "integrate:launchOptions:", YES },
        { "Localytics", "tagEvent:", YES },
        { "Localytics", "tagEvent:attributes:", YES },
        { "Localytics", "upload", YES },
        { "Localytics", "openSession", YES },
        { "Localytics", "closeSession", YES },
        { "MPAdView", "loadAd", NO },
        { "MPAdView", "forceRefreshAd", NO },
        { "MPAdView", "startAutomaticallyRefreshingContents", NO },
        { "MPInterstitialAdController", "loadAd", NO },
        { "MPInterstitialAdController", "showFromViewController:", NO },
        { "MoPub", "initializeSdkWithConfiguration:completion:", YES },
        { "MoPub", "start", YES },
        { "AdColony", "configureWithAppID:zoneIDs:delegate:logging:", YES },
        { "AdColony", "playVideoAdForZone:withDelegate:", YES },
        { "AdColony", "takeoverReturnedVideoAdForZone:", YES },
        { "RevMobAds", "startSessionWithAppID:", YES },
        { "RevMobAds", "startSessionWithAppID:andDelegate:", YES },
        { "RevMobAds", "showFullscreen", NO },
        { "RevMobAds", "showBanner", NO },
        { "RevMobAds", "showPopup", NO },
        { "RevMobFullscreen", "loadAd", NO },
        { "RevMobFullscreen", "showAd", NO },
        { "RevMobBanner", "loadAd", NO },
        { "RevMobBanner", "showAd", NO },
        { "MMAdView", "getAd", NO },
        { "MMAdView", "start", NO },
        { "MMSDK", "initialize", YES },
        { "MillennialMedia", "initialize", YES },
        { "MillennialMedia", "start", YES },
        { "ALSdk", "initializeSdk", YES },
        { "ALSdk", "initializeSdkWithCompletionHandler:", YES },
        { "ALInterstitialAd", "show", YES },
        { "ALInterstitialAd", "showOver:", NO },
        { "AppLovin", "initializeSdk", YES },
        { "HeyzapAds", "startWithPublisherID:", YES },
        { "HeyzapAds", "startWithPublisherID:andOptions:", YES },
        { "HZInterstitialAd", "fetch", YES },
        { "HZInterstitialAd", "show", YES },
        { "HZInterstitialAd", "showFromViewController:", YES },
        { "TestFlight", "takeOff:", YES },
        { "TestFlight", "passCheckpoint:", YES },
        { "TestFlight", "submitFeedback:", YES },
        { "Crashlytics", "startWithAPIKey:", YES },
        { "Crashlytics", "startWithAPIKey:delegate:", YES },
        { "Fabric", "with:", YES },
        { "GANTracker", "startTrackerWithAccountID:dispatchPeriod:delegate:", NO },
        { "GANTracker", "trackEvent:action:label:value:withError:", NO },
        { "GANTracker", "trackPageview:withError:", NO },
        { "GANTracker", "dispatch", NO },
        { "GAI", "trackerWithTrackingId:", NO },
        { "GAI", "dispatch", NO },
        { "SLSession", "start", NO },
        { "SLSession", "authenticate", NO },
        { "Scoreloop", "start", YES },
        { "CrystalSession", "initCrystalWithAppID:version:theme:secretKey:", YES },
        { "CrystalSession", "activateCrystalUI", YES },
        { "CrystalSession", "postLeaderboardResult:forLeaderboardId:lowestValFirst:", YES },
        { "PHAPIRequest", "send", NO },
        { "PHAPIRequest", "cancel", NO },
        { "Mobclix", "startWithApplicationId:delegate:", YES },
        { "Mobclix", "updateLocation", YES },
        { "Mobclix", "sync", YES },
        { "MobclixAdView", "getAd", NO },
        { "MobclixAdView", "resumeAdAutoRefresh", NO },
        { "MCAdView", "getAd", NO },
        { "MCAdView", "loadAd", NO },
        { "MCAdView", "resumeAdAutoRefresh", NO },
        { "MCBrowserViewController", "loadURL:", NO },
        { "MCBrowserViewController", "show", NO },
        { "MobclixFullScreenAdViewController", "requestAd", NO },
        { "MobclixFullScreenAdViewController", "displayAdFromViewController:", NO },
        { "UnityAds", "initialize:delegate:", YES },
        { "UnityAds", "initialize:delegate:testMode:", YES },
        { "UnityAds", "show:placementId:", YES },
        { "UnityAds", "show:", YES },
        { "UnityAds", "isReady", YES },
        { "UnityAds", "isReady:", YES },
        { "UnityAds", "canShow", YES },
        { "UnityAds", "startWithGameId:", NO },
        { "UnityAds", "startWithGameId:andViewController:", NO },
        { "Upsight", "initialize", YES },
        { "Upsight", "sendEvent:", YES },
        { "Upsight", "recordAnalyticsEventWithName:", YES },
        { "Upsight", "recordAnalyticsEventWithName:properties:", YES },
        { "Everyplay", "initWithDelegate:", YES },
        { "Everyplay", "initWithDelegate:andParentViewController:", YES },
        { "Everyplay", "setClientId:clientSecret:redirectURI:", YES },
        { "Everyplay", "showEveryplay", NO },
        { "Everyplay", "startRecording", NO },
        { "Everyplay", "stopRecording", NO },
        { "Kamcord", "setDeveloperKey:developerSecret:appName:parentViewController:", YES },
        { "Kamcord", "startRecording", YES },
        { "Kamcord", "stopRecording", YES },
        { "Kamcord", "showView", YES },
        { "SOMABannerView", "asyncLoadNewBanner", NO },
        { "SOMABannerView", "setAutoReloadEnabled:", NO },
        { "SOMAAdDownloader", "asyncLoadNewBanner", NO },
        { "SOMAAdDownloader", "setAutoReloadEnabled:", NO },
        { "SOMAAdDownloader", "loadAd", NO },
        { "Kiip", "initWithAppKey:andSecret:", NO },
        { "Kiip", "saveMoment:withCompletionHandler:", NO },
        { "Kiip", "startSession:", NO },
        { "KPManager", "initWithKey:secret:", NO },
        { "KPManager", "unlockAchievement:", NO },
        { "Swrve", "sharedInstanceWithAppID:apiKey:", YES },
        { "Swrve", "sharedInstanceWithAppID:apiKey:config:", YES },
        { "Swrve", "event:", NO },
        { "Swrve", "event:payload:", NO },
        { "Swrve", "sendQueuedEvents", NO },
        { "SwrveTalk", "showMessage:", NO },
        { "SwrveTalk", "start", NO },
        { "Kontagent", "startSession:mode:", YES },
        { "Kontagent", "customEvent:optionalParams:", YES },
        { "Kontagent", "applicationAdded:", YES },
        { "GSAdEngine", "startupWithAppID:", YES },
        { "GSAdEngine", "startupWithAppID:adSlotDescriptions:", YES },
        { "GSAdEngine", "fetchAdForSlotNamed:", YES },
        { "GSMobileBannerAdView", "adViewWithDelegate:", YES },
        { "GSMobileBannerAdView", "loadAd", NO },
        { "SponsorPaySDK", "startWithAppId:userId:securityToken:", YES },
        { "SponsorPaySDK", "showBrandEngageOffer:", YES },
        { "SponsorPaySDK", "requestBrandEngageOffersNotifyingDelegate:", YES },
        { "FYBSDK", "startWithOptions:", YES },
        { "FYBSDK", "start", YES },
        { "OFHighScoreService", "setHighScore:forLeaderboard:onSuccess:onFailure:", YES },
        { "OFHighScoreService", "setHighScore:withDisplayText:forLeaderboard:onSuccess:onFailure:", YES },
        { "OFHighScoreService", "getPage:forLeaderboard:onSuccess:onFailure:", YES },
        { "OFAchievementService", "unlockAchievement:onSuccess:onFailure:", YES },
        { "OFAchievementService", "updateAchievement:andPercentComplete:andShowNotification:onSuccess:onFailure:", YES },
        { "OFAchievementService", "getAchievementsForApplication:onSuccess:onFailure:", YES },
        { "MCEGOHTTPFormRequest", "startAsynchronous", NO },
        { "MCEGOHTTPFormRequest", "startSynchronous", NO },
        { "MCEGOHTTPRequest", "startAsynchronous", NO },
        { "MCEGOHTTPRequest", "startSynchronous", NO },
        { "MCEnvironment", "start", NO },
        { "MCHTTPFormRequest", "start", NO },
        { "MCHTTPFormRequest", "send", NO },
        { "MCHTTPRequest", "start", NO },
        { "MCHTTPRequest", "send", NO },
        { "MCLogs", "sendLogs", YES },
        { "MCLogs", "upload", YES },
        { "MCResourcesController", "start", NO },
        { "MCResourcesController", "downloadResources", NO },
        { "PlusPlatform", "initialize", YES },
        { "PlusPlatform", "start", YES },
        { "PlusPlatform", "login", NO },
        { "PlusManager", "start", YES },
        { "PlusManager", "initialize", YES },
        { "PlusSession", "start", NO },
        { "PlusSession", "resume", NO },
        { "PlusLoginViewController", "show", NO },
        { "OriginSDK", "initialize", YES },
        { "OriginSDK", "startup", YES },
        { "OriginSDK", "login", YES },
        { "Parse", "setApplicationId:clientKey:", YES },
        { "PFAnalytics", "trackAppOpenedWithLaunchOptions:", YES },
        { "PFAnalytics", "trackEvent:", YES },
        { "PFAnalytics", "trackEvent:dimensions:", YES },
        { "PFInstallation", "saveInBackground", NO },
        { "PFPush", "sendPushMessageToChannelInBackground:withMessage:", YES },
        { "PFPush", "subscribeToChannelInBackground:", YES },
        { "KochavaTracker", "initKochavaWithParams:", NO },
        { "KochavaTracker", "trackEvent:value:", NO },
        { "AppsFlyerTracker", "trackAppLaunch", NO },
        { "AppsFlyerTracker", "trackEvent:withValues:", NO },
        { "AppsFlyerLib", "start", NO },
        { "AppsFlyerLib", "logEvent:withValues:", NO },
        { "Adjust", "appDidLaunch:", YES },
        { "Adjust", "trackEvent:", YES },
        { "FBSDKApplicationDelegate", "application:didFinishLaunchingWithOptions:", NO },
        { "FBSDKApplicationDelegate", "application:openURL:sourceApplication:annotation:", NO },
        { "FBSDKApplicationDelegate", "application:openURL:options:", NO },
        { "FBSDKAppEvents", "activateApp", YES },
        { "FBSDKAppEvents", "logEvent:", YES },
        { "FBSDKAppEvents", "logEvent:parameters:", YES },
        { "FBSDKAppEvents", "logPurchase:currency:", YES },
        { "FBSDKSettings", "setAppID:", YES },
        { "FBSession", "openActiveSessionWithReadPermissions:allowLoginUI:completionHandler:", YES },
        { "FBSession", "openActiveSessionWithAllowLoginUI:", YES },
        { "FBSession", "renewSystemCredentials:", YES },
        { "FBRequestConnection", "start", NO },
        { "FBRequestConnection", "startWithCompletionHandler:", NO },
        { "FBRequestConnection", "startForMeWithCompletionHandler:", YES },
        { "FBAppCall", "handleDidBecomeActive", YES },
        { "FBAppCall", "handleOpenURL:sourceApplication:", YES },
        { "Facebook", "authorize:", NO },
        { "Facebook", "requestWithGraphPath:andDelegate:", NO },
        { "Facebook", "requestWithParams:andDelegate:", NO },
        { "PLCrashReporter", "enableCrashReporter", NO },
        { "PLCrashReporter", "enableCrashReporterAndReturnError:", NO },
        { "KSCrash", "install", NO },
        { "BITHockeyManager", "configureWithIdentifier:", NO },
        { "BITHockeyManager", "configureWithIdentifier:delegate:", NO },
        { "BITHockeyManager", "startManager", NO },
        { "BITCrashManager", "startManager", NO },
        { "Bugsnag", "startBugsnagWithApiKey:", YES },
        { "Bugsnag", "startBugsnagWithConfiguration:", YES },
        { "BugsnagNotifier", "start", NO },
    };

    const size_t targetCount =
        sizeof(kLegacyAdTargets) / sizeof(kLegacyAdTargets[0]);
    for(size_t i = 0; i < targetCount; i++) {
        LC32StubLegacyAdMethod(
            kLegacyAdTargets[i].className,
            kLegacyAdTargets[i].selectorName,
            kLegacyAdTargets[i].isClassMethod);
    }

    LC32StubLegacyAdShowMethod("Chartboost", "showInterstitial:", NO, 1);
    LC32StubLegacyAdShowMethod("VGVunglePub", "playModalAd:animated:", YES, 1);
    LC32StubLegacyAdShowMethod("AdColony", "playVideoAdForZone:withDelegate:", YES, 2);
    LC32StubLegacyAdShowMethod("GADInterstitial", "presentFromRootViewController:", NO, 1);
    LC32StubLegacyAdShowMethod("MPInterstitialAdController", "showFromViewController:", NO, 1);
    LC32StubLegacyAdShowMethod("RevMobAds", "showFullscreen", NO, 0);
    LC32StubLegacyAdShowMethod("RevMobFullscreen", "showAd", NO, 0);
    LC32StubLegacyAdShowMethod("ALInterstitialAd", "show", YES, 0);
    LC32StubLegacyAdShowMethod("ALInterstitialAd", "showOver:", NO, 1);
    LC32StubLegacyAdShowMethod("HZInterstitialAd", "show", YES, 0);
    LC32StubLegacyAdShowMethod("HZInterstitialAd", "showFromViewController:", YES, 1);
    LC32StubLegacyAdShowMethod("UnityAds", "show:placementId:", YES, 1);
    LC32StubLegacyAdShowMethod("UnityAds", "show:", YES, 1);
    LC32StubLegacyAdShowMethod("MobclixFullScreenAdViewController", "displayAdFromViewController:", NO, 1);

    LC32StubLegacyAdMethodYes("OpenFeint", "hasUserSetFeintAccess", YES);

    static const char *const kLegacySDKPrefixes[] = {
        "GLive",
        "GLLive",
        "GameloftLive",
        "GLTracking",
        "GLPushNotification",
        "EACore",
        "Chillingo",
        "Crystal",
        "Beeline",
        "CapcomSocial",
    };
    const BOOL hasOpenFeint = (objc_getClass("OpenFeint") != Nil);
    LC32StubClassesWithPrefixes(
        kLegacySDKPrefixes,
        sizeof(kLegacySDKPrefixes) / sizeof(kLegacySDKPrefixes[0]),
        hasOpenFeint);
}

/*
 * Sentinel returned by the host UIApplicationMain shim when the host run
 * loop was interrupted by a guest-debugger all-stop. Keep in sync with
 * HostFrameworks/UIKit/UIKit.mm.
 */
#define LC32_UIKIT_RUNLOOP_DEBUGGER_STOP 0x1C32DEAD

int UIApplicationMain(int argc, char * argv[], NSString *
principalClassName, NSString *delegateClassName) {
    pthread_once(&LC32LegacyAdMobOnce, LC32DisableLegacyAdMobNetworking);
    static uint64_t hostPtr = 0;
    if(!hostPtr) hostPtr = LC32Dlsym("LC32_UIKit_UIApplicationMain", YES);
    for(;;) {
        const int result = LC32InvokeHostCRet32(
            hostPtr, argc, argv,
            principalClassName.host_self, delegateClassName.host_self);
        if(result != LC32_UIKIT_RUNLOOP_DEBUGGER_STOP) {
            return result;
        }
        /* The host run loop returned because the guest debugger stopped the
         * process. The guest JIT halts at this host call; when the debugger
         * resumes, re-enter the host run loop so the app keeps running. */
    }
}

static pthread_once_t LC32UIImageCGImageOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32UIImageCGImageSelector;
static pthread_once_t LC32UIKitGeometryOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32UIKitNSStringFromCGSize;
static uint64_t LC32UIKitNSStringFromCGPoint;
static uint64_t LC32UIKitCGSizeFromString;
static uint64_t LC32UIKitCGRectFromString;
static uint64_t LC32UIKitBeginImageContext;
static uint64_t LC32UIKitBeginImageContextWithOptions;
static uint64_t LC32UIKitEndImageContext;
static uint64_t LC32UIKitPushContext;
static uint64_t LC32UIKitPopContext;
static uint64_t LC32UIKitGetCurrentContext;
static uint64_t LC32UIKitGetImageFromCurrentImageContext;
static uint64_t LC32UIKitJPEGRepresentation;
static uint64_t LC32UIKitPNGRepresentation;
static uint64_t LC32UIKitWriteImageToSavedPhotosAlbum;
static uint64_t LC32UIKitNSStringFromCGRect;
static uint64_t LC32UIKitGetWindowRootViewController;
static uint64_t LC32UIKitSetWindowRootViewController;
static void LC32UIImageResolveCGImageSelector(void) {
    LC32UIImageCGImageSelector = LC32GetHostSelector(@selector(CGImage));
}

static void LC32UIKitResolveGeometryFunctions(void) {
    LC32UIKitNSStringFromCGSize =
        LC32Dlsym("LC32_UIKit_NSStringFromCGSize", YES);
    LC32UIKitNSStringFromCGPoint =
        LC32Dlsym("LC32_UIKit_NSStringFromCGPoint", YES);
    LC32UIKitCGSizeFromString =
        LC32Dlsym("LC32_UIKit_CGSizeFromString", YES);
    LC32UIKitCGRectFromString =
        LC32Dlsym("LC32_UIKit_CGRectFromString", YES);
    LC32UIKitBeginImageContext =
        LC32Dlsym("LC32_UIKit_UIGraphicsBeginImageContext", YES);
    LC32UIKitBeginImageContextWithOptions = LC32Dlsym(
        "LC32_UIKit_UIGraphicsBeginImageContextWithOptions", YES);
    LC32UIKitEndImageContext =
        LC32Dlsym("LC32_UIKit_UIGraphicsEndImageContext", YES);
    LC32UIKitPushContext =
        LC32Dlsym("LC32_UIKit_UIGraphicsPushContext", YES);
    LC32UIKitPopContext =
        LC32Dlsym("LC32_UIKit_UIGraphicsPopContext", YES);
    LC32UIKitGetCurrentContext =
        LC32Dlsym("LC32_UIKit_UIGraphicsGetCurrentContext", YES);
    LC32UIKitGetImageFromCurrentImageContext = LC32Dlsym(
        "LC32_UIKit_UIGraphicsGetImageFromCurrentImageContext", YES);
    LC32UIKitJPEGRepresentation =
        LC32Dlsym("LC32_UIKit_UIImageJPEGRepresentation", YES);
    LC32UIKitPNGRepresentation =
        LC32Dlsym("LC32_UIKit_UIImagePNGRepresentation", YES);
    LC32UIKitWriteImageToSavedPhotosAlbum = LC32Dlsym(
        "LC32_UIKit_UIImageWriteToSavedPhotosAlbum", YES);
    LC32UIKitNSStringFromCGRect =
        LC32Dlsym("LC32_UIKit_NSStringFromCGRect", YES);
    LC32UIKitGetWindowRootViewController = LC32Dlsym(
        "LC32_UIKit_GetWindowRootViewController", YES);
    LC32UIKitSetWindowRootViewController = LC32Dlsym(
        "LC32_UIKit_SetWindowRootViewController", YES);
}

static uint32_t LC32UIKitFloatBits(CGFloat value) {
    union {
        float value;
        uint32_t bits;
    } converted = { .value = (float)value };
    return converted.bits;
}

NSString *NSStringFromCGSize(CGSize size) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitNSStringFromCGSize) return nil;
    const uint32_t guestString = LC32InvokeHostCRet32(
        LC32UIKitNSStringFromCGSize,
        LC32UIKitFloatBits(size.width),
        LC32UIKitFloatBits(size.height));
    return (__bridge NSString *)(void *)(uintptr_t)guestString;
}

NSString *NSStringFromCGPoint(CGPoint point) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitNSStringFromCGPoint) return nil;
    const uint32_t guestString = LC32InvokeHostCRet32(
        LC32UIKitNSStringFromCGPoint,
        LC32UIKitFloatBits(point.x),
        LC32UIKitFloatBits(point.y));
    return (__bridge NSString *)(void *)(uintptr_t)guestString;
}

NSString *NSStringFromCGRect(CGRect rect) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitNSStringFromCGRect) return nil;
    const uint32_t guestString = LC32InvokeHostCRet32(
        LC32UIKitNSStringFromCGRect,
        LC32UIKitFloatBits(rect.origin.x),
        LC32UIKitFloatBits(rect.origin.y),
        LC32UIKitFloatBits(rect.size.width),
        LC32UIKitFloatBits(rect.size.height));
    return (__bridge NSString *)(void *)(uintptr_t)guestString;
}

CGSize CGSizeFromString(NSString *string) {
    CGSize result = CGSizeZero;
    if(!string) return result;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitCGSizeFromString) return result;
    const uint32_t guestResult = (uint32_t)(uintptr_t)&result;
    if(!LC32InvokeHostCRet32(LC32UIKitCGSizeFromString,
            string.host_self, (uint64_t)guestResult)) {
        return CGSizeZero;
    }
    return result;
}

CGRect CGRectFromString(NSString *string) {
    CGRect result = CGRectZero;
    if(!string) return result;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitCGRectFromString) return result;
    const uint32_t guestResult = (uint32_t)(uintptr_t)&result;
    if(!LC32InvokeHostCRet32(LC32UIKitCGRectFromString,
            string.host_self, (uint64_t)guestResult)) {
        return CGRectZero;
    }
    return result;
}

void UIGraphicsBeginImageContext(CGSize size) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitBeginImageContext) return;
    LC32InvokeHostCRet32(LC32UIKitBeginImageContext,
        LC32UIKitFloatBits(size.width),
        LC32UIKitFloatBits(size.height));
}

void UIGraphicsBeginImageContextWithOptions(CGSize size, BOOL opaque,
                                             CGFloat scale) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitBeginImageContextWithOptions) return;
    LC32InvokeHostCRet32(LC32UIKitBeginImageContextWithOptions,
        LC32UIKitFloatBits(size.width),
        LC32UIKitFloatBits(size.height),
        (uint32_t)opaque, LC32UIKitFloatBits(scale));
}

void UIGraphicsEndImageContext(void) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(LC32UIKitEndImageContext)
        LC32InvokeHostCRet32(LC32UIKitEndImageContext);
}

void UIGraphicsPushContext(CGContextRef context) {
    if(!context) return;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(LC32UIKitPushContext) {
        LC32InvokeHostCRet32(LC32UIKitPushContext,
            [(__bridge id)context host_self]);
    }
}

void UIGraphicsPopContext(void) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(LC32UIKitPopContext)
        LC32InvokeHostCRet32(LC32UIKitPopContext);
}

CGContextRef UIGraphicsGetCurrentContext(void) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    return LC32UIKitGetCurrentContext
        ? (CGContextRef)LC32InvokeHostCRet32(LC32UIKitGetCurrentContext)
        : NULL;
}

@interface LC32UIGraphicsPDFContextState : NSObject
@property(nonatomic, assign) CGContextRef context;
@property(nonatomic, assign) CGRect bounds;
@property(nonatomic, assign) BOOL pageOpen;
@end

@implementation LC32UIGraphicsPDFContextState
- (void)dealloc {
    if(_context) {
        CGContextRelease(_context);
        _context = NULL;
    }
}
@end

static NSString *const LC32UIGraphicsPDFContextStackKey =
    @"LC32UIGraphicsPDFContextStack";

static NSMutableArray *LC32UIGraphicsPDFContextStack(BOOL create) {
    NSMutableDictionary *dict = NSThread.currentThread.threadDictionary;
    NSMutableArray *stack = [dict objectForKey:LC32UIGraphicsPDFContextStackKey];
    if(!stack && create) {
        stack = [NSMutableArray array];
        [dict setObject:stack forKey:LC32UIGraphicsPDFContextStackKey];
    }
    return stack;
}

static CGRect LC32UIGraphicsEffectivePDFBounds(CGRect bounds) {
    return CGRectIsEmpty(bounds) ? CGRectMake(0.0f, 0.0f, 612.0f, 792.0f)
                                 : bounds;
}

BOOL UIGraphicsBeginPDFContextToFile(NSString *path, CGRect bounds,
                                    NSDictionary *documentInfo) {
    const CGRect mediaBox = LC32UIGraphicsEffectivePDFBounds(bounds);
    NSURL *url = path.length ? [NSURL fileURLWithPath:path] : nil;
    if(!url) return NO;
    CGContextRef context = CGPDFContextCreateWithURL(
        (__bridge CFURLRef)url, &mediaBox,
        (__bridge CFDictionaryRef)documentInfo);
    if(!context) return NO;
    LC32UIGraphicsPDFContextState *state =
        [[LC32UIGraphicsPDFContextState alloc] init];
    state.context = context;
    state.bounds = mediaBox;
    state.pageOpen = NO;
    [LC32UIGraphicsPDFContextStack(YES) addObject:state];
    UIGraphicsPushContext(context);
    return YES;
}

void UIGraphicsBeginPDFContextToData(NSMutableData *data, CGRect bounds,
                                     NSDictionary *documentInfo) {
    const CGRect mediaBox = LC32UIGraphicsEffectivePDFBounds(bounds);
    NSMutableData *target = data ?: [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData(
        (__bridge CFMutableDataRef)target);
    if(!consumer) return;
    CGContextRef context = CGPDFContextCreate(
        consumer, &mediaBox, (__bridge CFDictionaryRef)documentInfo);
    CGDataConsumerRelease(consumer);
    if(!context) return;
    LC32UIGraphicsPDFContextState *state =
        [[LC32UIGraphicsPDFContextState alloc] init];
    state.context = context;
    state.bounds = mediaBox;
    state.pageOpen = NO;
    [LC32UIGraphicsPDFContextStack(YES) addObject:state];
    UIGraphicsPushContext(context);
}

void UIGraphicsBeginPDFPageWithInfo(CGRect bounds, NSDictionary *pageInfo) {
    LC32UIGraphicsPDFContextState *state =
        [LC32UIGraphicsPDFContextStack(NO) lastObject];
    if(!state || !state.context) return;
    if(state.pageOpen) {
        CGPDFContextEndPDFPage(state.context);
        state.pageOpen = NO;
    }
    const CGRect mediaBox = CGRectIsEmpty(bounds) ? state.bounds : bounds;
    state.bounds = mediaBox;
    NSMutableDictionary *merged = pageInfo
        ? [pageInfo mutableCopy]
        : [NSMutableDictionary dictionary];
    NSString *mediaBoxKey = (__bridge NSString *)kCGPDFContextMediaBox;
    if(mediaBoxKey && ![merged objectForKey:mediaBoxKey]) {
        NSData *boxData = [NSData dataWithBytes:&mediaBox
                                         length:sizeof(mediaBox)];
        [merged setObject:boxData forKey:mediaBoxKey];
    }
    CGPDFContextBeginPDFPage(state.context,
        (__bridge CFDictionaryRef)merged);
    state.pageOpen = YES;
}

void UIGraphicsBeginPDFPage(void) {
    LC32UIGraphicsPDFContextState *state =
        [LC32UIGraphicsPDFContextStack(NO) lastObject];
    if(!state) return;
    UIGraphicsBeginPDFPageWithInfo(state.bounds, nil);
}

void UIGraphicsEndPDFContext(void) {
    NSMutableArray *stack = LC32UIGraphicsPDFContextStack(NO);
    LC32UIGraphicsPDFContextState *state = [stack lastObject];
    if(!state) return;
    if(state.pageOpen && state.context) {
        CGPDFContextEndPDFPage(state.context);
        state.pageOpen = NO;
    }
    if(state.context) {
        CGPDFContextClose(state.context);
    }
    UIGraphicsPopContext();
    [stack removeLastObject];
}

CGRect UIGraphicsGetPDFContextBounds(void) {
    LC32UIGraphicsPDFContextState *state =
        [LC32UIGraphicsPDFContextStack(NO) lastObject];
    return state ? state.bounds : CGRectZero;
}

void UIRectFill(CGRect rect) {
    CGContextRef context = UIGraphicsGetCurrentContext();
    if(context) CGContextFillRect(context, rect);
}

UIImage *UIGraphicsGetImageFromCurrentImageContext(void) {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitGetImageFromCurrentImageContext) return nil;
    const uint32_t guestImage = LC32InvokeHostCRet32(
        LC32UIKitGetImageFromCurrentImageContext);
    return (__bridge UIImage *)(void *)(uintptr_t)guestImage;
}

NSData *UIImageJPEGRepresentation(UIImage *image,
                                  CGFloat compressionQuality) {
    if(!image) return nil;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitJPEGRepresentation) return nil;
    const uint32_t guestData = LC32InvokeHostCRet32(
        LC32UIKitJPEGRepresentation, image.host_self,
        LC32UIKitFloatBits(compressionQuality));
    return (__bridge NSData *)(void *)(uintptr_t)guestData;
}

NSData *UIImagePNGRepresentation(UIImage *image) {
    if(!image) return nil;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitPNGRepresentation) return nil;
    const uint32_t guestData = LC32InvokeHostCRet32(
        LC32UIKitPNGRepresentation, image.host_self);
    return (__bridge NSData *)(void *)(uintptr_t)guestData;
}

void UIImageWriteToSavedPhotosAlbum(UIImage *image,
                                    id completionTarget,
                                    SEL completionSelector,
                                    void *contextInfo) {
    if(!image) return;
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitWriteImageToSavedPhotosAlbum) return;
    const uint64_t hostSelector = completionSelector
        ? LC32GetHostSelector(completionSelector) : 0;
    LC32InvokeHostCRet32(LC32UIKitWriteImageToSavedPhotosAlbum,
        image.host_self,
        [completionTarget host_self],
        hostSelector,
        (uint32_t)(uintptr_t)contextInfo);
}

@implementation UIWindow (LC32MainThreadRootViewController)

#if LC32_UIKIT_COMPATIBILITY
- (void)addSubview:(UIView *)view {
    /* setRootViewController: already owns and installs this view. Some old
     * applications redundantly add it to the window immediately afterwards;
     * moving it out of LiveExec32's compatibility container would violate
     * UIKit's controller-parent invariant. */
    if(LC32GuestUIKitLegacyCompatibilityEnabled() ||
            LC32RequiresLegacyIPadCanvas()) {
        UIViewController *rootController = self.rootViewController;
        if(view && rootController.isViewLoaded &&
                rootController.view == view && view.superview != self) return;
    }
    [super addSubview:view];
}
#endif

- (UIViewController *)rootViewController {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitGetWindowRootViewController) return nil;
    const uint32_t guestController = LC32InvokeHostCRet32(
        LC32UIKitGetWindowRootViewController, self.host_self);
    return (__bridge UIViewController *)(void *)(uintptr_t)guestController;
}

- (void)setRootViewController:(UIViewController *)rootViewController {
    pthread_once(&LC32UIKitGeometryOnce,
        LC32UIKitResolveGeometryFunctions);
    if(!LC32UIKitSetWindowRootViewController) return;
    LC32InvokeHostCRet32(LC32UIKitSetWindowRootViewController,
        self.host_self, [rootViewController host_self]);
}

@end

static NSString *LC32FindCaseInsensitiveBundleImagePath(NSBundle *bundle,
                                                        NSString *name) {
    NSString *resourcePath = bundle.resourcePath;
    if(!resourcePath.length || !name.length) return nil;
    static NSDictionary<NSString *, NSString *> *cachedMap;
    static NSString *cachedResourcePath;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cachedResourcePath = [resourcePath copy];
        NSArray<NSString *> *entries = [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:resourcePath error:nil];
        NSMutableDictionary<NSString *, NSString *> *map =
            [NSMutableDictionary dictionaryWithCapacity:entries.count];
        for(NSString *entry in entries) {
            NSString *lower = entry.lowercaseString;
            if(lower.length && !map[lower]) {
                map[lower] = [resourcePath
                    stringByAppendingPathComponent:entry];
            }
        }
        cachedMap = [map copy];
    });
    if(!cachedResourcePath || ![cachedResourcePath isEqualToString:resourcePath]) {
        return nil;
    }
    NSString *lowerName = name.lowercaseString;
    NSString *direct = cachedMap[lowerName];
    if(direct) return direct;
    if(![name pathExtension].length) {
        NSString *png = cachedMap[[lowerName stringByAppendingString:@".png"]];
        if(png) return png;
        NSString *jpg = cachedMap[[lowerName stringByAppendingString:@".jpg"]];
        if(jpg) return jpg;
    }
    return nil;
}

@implementation UIImage (LC32CoreGraphics)

+ (UIImage *)imageNamed:(NSString *)name {
    if(!name || name.length == 0) return nil;

    /*
     * UIKit's native +imageNamed: searches LiveContainer's bundle.  Route
     * the convenience API through its bundle-aware form using the guest's
     * scale/idiom traits so resources are loaded from the selected guest
     * application instead.
     */
    NSBundle *bundle = NSBundle.mainBundle;
    UITraitCollection *traits = nil;
    UIScreen *screen = UIScreen.mainScreen;
    UIDevice *device = UIDevice.currentDevice;
    NSMutableArray<UITraitCollection *> *components =
        [NSMutableArray arrayWithCapacity:2];
    if(screen) {
        [components addObject:
            [UITraitCollection traitCollectionWithDisplayScale:screen.scale]];
    }
    if(device) {
        [components addObject:
            [UITraitCollection traitCollectionWithUserInterfaceIdiom:
                device.userInterfaceIdiom]];
    }
    if(components.count) {
        traits = [UITraitCollection
            traitCollectionWithTraitsFromCollections:components];
    }

    UIImage *image = [self imageNamed:name
                             inBundle:bundle
        compatibleWithTraitCollection:traits];
    if(!image && traits) {
        image = [self imageNamed:name
                        inBundle:bundle
   compatibleWithTraitCollection:nil];
    }
    if(!image) {
        NSString *path = LC32FindCaseInsensitiveBundleImagePath(bundle, name);
        if(path) {
            image = [self imageWithContentsOfFile:path];
        }
    }
    return image;
}

+ (UIImage *)imageWithCGImage:(CGImageRef)image {
    if(!image) return nil;

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    const uint64_t hostImage = [(__bridge id)image host_self];
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, hostImage, (uint64_t)0);
}

+ (UIImage *)imageWithCGImage:(CGImageRef)image
                        scale:(CGFloat)scale
                  orientation:(UIImageOrientation)orientation {
    if(!image) return nil;

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    const uint64_t hostImage = [(__bridge id)image host_self];
    /*
     * CGFloat is float in this ARM32 framework and double in the ARM64 host
     * UIKit.  Variadic promotion stores this value as an IEEE-754 double;
     * LC32InvokeHostSelector uses the host method encoding to place it in d0.
     */
    const double hostScale = (double)scale;
    const uint64_t hostOrientation = (uint64_t)(int64_t)orientation;
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, hostImage, hostScale, hostOrientation,
        (uint64_t)0);
}

- (CGImageRef)CGImage {
    pthread_once(&LC32UIImageCGImageOnce,
        LC32UIImageResolveCGImageSelector);
    CFTypeRef result = (__bridge CFTypeRef)LC32InvokeHostObjectSelector(
        self.host_self, LC32UIImageCGImageSelector);
    return (CGImageRef)LC32AnchorBorrowedCFObject(self, result);
}

@end

static NSString *(*LC32OriginalUIDeviceSystemVersion)(id, SEL);
static NSString *(*LC32OriginalUIDeviceSystemName)(id, SEL);
static float (*LC32OriginalUIDeviceBatteryLevel)(id, SEL);
static UIDeviceBatteryState (*LC32OriginalUIDeviceBatteryState)(id, SEL);
static NSString *LC32SpoofedUIDeviceSystemVersionValue;
static NSString *LC32SpoofedUIDeviceSystemNameValue;

static int LC32MajorVersionFromString(NSString *version) {
    if(!version.length) return -1;
    const char *raw = version.UTF8String;
    if(!raw) return -1;
    errno = 0;
    char *end = NULL;
    const long major = strtol(raw, &end, 10);
    if(errno != 0 || end == raw || major < 0 || major > 999) {
        return -1;
    }
    return (int)major;
}

static NSString *LC32SpoofedUIDeviceSystemName(id self, SEL _cmd) {
    if(LC32SpoofedUIDeviceSystemNameValue) {
        return LC32SpoofedUIDeviceSystemNameValue;
    }
    return LC32OriginalUIDeviceSystemName
        ? LC32OriginalUIDeviceSystemName(self, _cmd)
        : @"iOS";
}

static float LC32SafeUIDeviceBatteryLevel(id self, SEL _cmd) {
    const float level = LC32OriginalUIDeviceBatteryLevel
        ? LC32OriginalUIDeviceBatteryLevel(self, _cmd)
        : -1.0f;
    return level < 0.0f ? 1.0f : level;
}

static UIDeviceBatteryState LC32SafeUIDeviceBatteryState(id self, SEL _cmd) {
    const UIDeviceBatteryState state = LC32OriginalUIDeviceBatteryState
        ? LC32OriginalUIDeviceBatteryState(self, _cmd)
        : UIDeviceBatteryStateUnknown;
    return state == UIDeviceBatteryStateUnknown
        ? UIDeviceBatteryStateCharging
        : state;
}

static BOOL LC32IsValidIOSVersionString(const char *raw) {
    if(!raw || raw[0] == '\0') return NO;
    const char *cursor = raw;
    for(int part = 0; part < 3; part++) {
        if(*cursor < '0' || *cursor > '9') return NO;
        errno = 0;
        char *end = NULL;
        const long value = strtol(cursor, &end, 10);
        if(errno != 0 || end == cursor || value < 0 || value > 999) {
            return NO;
        }
        if(part == 0 && value < 1) return NO;
        cursor = end;
        if(*cursor == '\0') return YES;
        if(*cursor != '.') return NO;
        cursor++;
    }
    return NO;
}

static NSString *LC32SpoofedUIDeviceSystemVersion(id self, SEL _cmd) {
    if(LC32SpoofedUIDeviceSystemVersionValue) {
        return LC32SpoofedUIDeviceSystemVersionValue;
    }
    return LC32OriginalUIDeviceSystemVersion
        ? LC32OriginalUIDeviceSystemVersion(self, _cmd)
        : @"10.3.3";
}

static void LC32UIApplicationTerminate(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    _exit(0);
}

@implementation UIApplication (LC32Terminate)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const SEL selectors[] = {
            @selector(terminate),
            @selector(terminateWithSuccess),
        };
        for(size_t i = 0;
                i < sizeof(selectors) / sizeof(selectors[0]); i++) {
            if(!class_addMethod(self, selectors[i],
                    (IMP)LC32UIApplicationTerminate, "v@:")) {
                Method method = class_getInstanceMethod(self, selectors[i]);
                if(method) {
                    method_setImplementation(
                        method, (IMP)LC32UIApplicationTerminate);
                }
            }
        }
    });
}

@end

@implementation UIDevice (LC32LegacyUniqueIdentifier)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("LC32_IOS_VERSION");
        if(env && strcmp(env, "host") == 0) {
            return;
        }
        NSString *spoofed = @"10.3.3";
        if(env && env[0] != '\0' && LC32IsValidIOSVersionString(env)) {
            NSString *parsed = [NSString stringWithUTF8String:env];
            if(parsed.length > 0) {
                spoofed = parsed;
            }
        }
        LC32SpoofedUIDeviceSystemVersionValue = [spoofed copy];
        const int major = LC32MajorVersionFromString(spoofed);
        LC32SpoofedUIDeviceSystemNameValue =
            (major >= 0 && major < 10) ? @"iPhone OS" : @"iOS";
        Method method = class_getInstanceMethod(
            self, @selector(systemVersion));
        if(method) {
            LC32OriginalUIDeviceSystemVersion =
                (NSString *(*)(id, SEL))method_getImplementation(method);
            method_setImplementation(
                method, (IMP)LC32SpoofedUIDeviceSystemVersion);
        }
        Method nameMethod = class_getInstanceMethod(
            self, @selector(systemName));
        if(nameMethod) {
            LC32OriginalUIDeviceSystemName =
                (NSString *(*)(id, SEL))method_getImplementation(nameMethod);
            method_setImplementation(
                nameMethod, (IMP)LC32SpoofedUIDeviceSystemName);
        }
        Method batteryLevelMethod = class_getInstanceMethod(
            self, @selector(batteryLevel));
        if(batteryLevelMethod) {
            LC32OriginalUIDeviceBatteryLevel =
                (float (*)(id, SEL))method_getImplementation(batteryLevelMethod);
            method_setImplementation(
                batteryLevelMethod, (IMP)LC32SafeUIDeviceBatteryLevel);
        }
        Method batteryStateMethod = class_getInstanceMethod(
            self, @selector(batteryState));
        if(batteryStateMethod) {
            LC32OriginalUIDeviceBatteryState =
                (UIDeviceBatteryState (*)(id, SEL))method_getImplementation(
                    batteryStateMethod);
            method_setImplementation(
                batteryStateMethod, (IMP)LC32SafeUIDeviceBatteryState);
        }
    });
}

- (NSString *)model {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32RequiresLegacyIPadCanvas()) {
        return @"iPad";
    }
#endif

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
}

- (NSString *)localizedModel {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32RequiresLegacyIPadCanvas()) {
        return @"iPad";
    }
#endif

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
}

- (UIUserInterfaceIdiom)userInterfaceIdiom {
#if LC32_UIKIT_COMPATIBILITY
    if(LC32RequiresLegacyIPadCanvas()) {
        return UIUserInterfaceIdiomPad;
    }
#endif

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return (UIUserInterfaceIdiom)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0);
}

- (NSString *)uniqueIdentifier {
    /* uniqueIdentifier was removed from UIDevice in iOS 7. Legacy apps call
     * it to fingerprint the install; synthesize one from the modern
     * identifierForVendor (stable per vendor per device), which both
     * forwarding shims already provide for the guest. Ad-hoc injected apps
     * can receive nil here, so persist a per-app fallback for those hosts. */
    NSString *identifier = self.identifierForVendor.UUIDString;
    if(identifier != nil) return identifier;

    pthread_once(&LC32LegacyUniqueIdentifierOnce,
        LC32ResolveLegacyUniqueIdentifierFallback);
    return LC32LegacyUniqueIdentifierFallback;
}

@end

@implementation UIScreen (LC32LegacyCanvas)

- (CGRect)bounds {
    CGRect bounds = LC32HostScreenRect(self, _cmd);
#if LC32_UIKIT_COMPATIBILITY
    /* Before iOS 8, UIScreen coordinates remained portrait-oriented.
     * Legacy landscape apps transpose this size themselves, so undo modern
     * UIKit's orientation-aware ordering while retaining point units. */
    if(LC32GuestUsesLegacyScreenCoordinates() &&
            bounds.size.width > bounds.size.height) {
        const CGFloat width = bounds.size.width;
        bounds.size.width = bounds.size.height;
        bounds.size.height = width;
    }
    if(LC32ScreenNeedsLegacyIPadCanvas(bounds)) {
        /* Legacy UIScreen coordinates remain portrait-oriented even when the
         * application supports only landscape. Engines such as PopCap's
         * apply their own quarter-turn from statusBarOrientation. */
        bounds = CGRectMake(0, 0, 768, 1024);
    } else if(LC32RequiresFixedLandscapePhoneCanvas()) {
        /* Pre-iOS-8 UIScreen coordinates stay portrait-oriented. Legacy GL
         * engines rotate within this surface while the host wrapper presents
         * it as a 480x320 landscape canvas. */
        bounds = CGRectMake(0, 0, 320, 480);
    }
#endif
    return bounds;
}

- (CGRect)applicationFrame {
    CGRect frame = LC32HostScreenRect(self, _cmd);
#if LC32_UIKIT_COMPATIBILITY
    if(LC32ScreenNeedsLegacyIPadCanvas(frame)) {
        /* iOS 3.x iPad applications laid out below a 20-point status bar.
         * Preserve it when visible; full-screen apps use -bounds instead. */
        frame = LC32LegacyIPadStatusBarHidden
            ? CGRectMake(0, 0, 768, 1024)
            : CGRectMake(0, 20, 768, 1004);
    } else if(LC32RequiresFixedLandscapePhoneCanvas()) {
        frame = LC32LegacyIPadStatusBarHidden
            ? CGRectMake(0, 0, 320, 480)
            : CGRectMake(0, 20, 320, 460);
    }
#endif
    return frame;
}

- (CGFloat)scale {
#if LC32_UIKIT_COMPATIBILITY
    const CGRect bounds = LC32HostScreenRect(self, @selector(bounds));
    if(LC32ScreenNeedsLegacyIPadCanvas(bounds)) {
        return 1.0f;
    }
#endif

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    CGFloat scale = (CGFloat)LC32HostFloatingResult(LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0));
#if LC32_UIKIT_COMPATIBILITY
    if(LC32RequiresFixedLandscapePhoneCanvas() && scale > 2.0f) {
        scale = 2.0f;
    }
#endif
    return scale;
}

@end

@implementation UIView (LC32LegacyAnimationContext)

+ (void)beginAnimations:(NSString *)animationID context:(void *)context {
    static uint64_t hostSelector;
    if(!hostSelector) {
        hostSelector = LC32GetHostSelector(_cmd);
    }
    /*
     * The context is an opaque token, not a buffer for UIKit to dereference.
     * Preserve its 32-bit guest value so an animation-delegate callback can
     * receive the same token rather than exposing guest memory to the host.
     */
    LC32InvokeHostSelector(self.host_self, hostSelector,
                           animationID.host_self,
                           (uint64_t)(uint32_t)(uintptr_t)context,
                           (uint64_t)0);
}

@end

@interface LC32SyntheticAcceleration : NSObject
@property (nonatomic, assign) NSTimeInterval timestamp;
@property (nonatomic, assign) double x;
@property (nonatomic, assign) double y;
@property (nonatomic, assign) double z;
@end

@implementation LC32SyntheticAcceleration
@end

typedef struct LC32CMAcceleration {
    double x;
    double y;
    double z;
} LC32CMAcceleration;

@interface LC32SyntheticAccelerometerState : NSObject
@property (nonatomic, weak) id delegate;
@property (nonatomic, assign) NSTimeInterval updateInterval;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) id motionManager;
@property (nonatomic, strong) NSOperationQueue *motionQueue;
@property (nonatomic, strong) id owner;
- (void)rescheduleTimer;
- (void)stopTimer;
- (void)fireTick:(NSTimer *)timer;
- (void)dispatchSampleX:(double)x y:(double)y z:(double)z
              timestamp:(NSTimeInterval)timestamp;
@end

static BOOL LC32ForceSyntheticAccelerometer(void);

static BOOL LC32CMMotionAccelerometerDisabled(void) {
    const char *env = getenv("LC32_ACCEL_CMMOTION");
    return env && strcmp(env, "0") == 0;
}

static Class LC32ResolveCMMotionManagerClass(void) {
    Class cls = NSClassFromString(@"CMMotionManager");
    if(cls) return cls;
    LC32LoadHostFramework("CoreMotion");
    (void)dlopen(
        "/System/Library/Frameworks/CoreMotion.framework/CoreMotion",
        RTLD_LAZY);
    return NSClassFromString(@"CMMotionManager");
}

@implementation LC32SyntheticAccelerometerState

- (instancetype)init {
    self = [super init];
    if(self) {
        _updateInterval = 1.0 / 30.0;
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    if(_motionManager) {
        SEL stopSel = sel_registerName("stopAccelerometerUpdates");
        if([_motionManager respondsToSelector:stopSel]) {
            ((void (*)(id, SEL))objc_msgSend)(_motionManager, stopSel);
        }
    }
}

- (void)stopTimer {
    [self.timer invalidate];
    self.timer = nil;
    if(self.motionManager) {
        SEL stopSel = sel_registerName("stopAccelerometerUpdates");
        if([self.motionManager respondsToSelector:stopSel]) {
            ((void (*)(id, SEL))objc_msgSend)(self.motionManager, stopSel);
        }
        self.motionManager = nil;
    }
    if(self.motionQueue) {
        [self.motionQueue cancelAllOperations];
        self.motionQueue = nil;
    }
}

- (void)dispatchSampleX:(double)x y:(double)y z:(double)z
              timestamp:(NSTimeInterval)timestamp {
    id delegate = self.delegate;
    id owner = self.owner;
    if(!delegate || !owner) {
        [self stopTimer];
        return;
    }
    SEL callback = sel_registerName("accelerometer:didAccelerate:");
    if(![delegate respondsToSelector:callback]) return;

    double gx = x;
    double gy = y;
    double gz = z;
    if(!LC32GetGamepadTilt(&gx, &gy, &gz)) {
        LC32ApplyAccelRotation(&gx, &gy, &gz);
    }

    LC32SyntheticAcceleration *sample = [[LC32SyntheticAcceleration alloc] init];
    sample.timestamp = timestamp > 0.0 ? timestamp : CFAbsoluteTimeGetCurrent();
    sample.x = gx;
    sample.y = gy;
    sample.z = gz;
    ((void (*)(id, SEL, id, id))objc_msgSend)(
        delegate, callback, owner, sample);
}

- (BOOL)startCMMotionWithInterval:(NSTimeInterval)interval {
    if(LC32CMMotionAccelerometerDisabled() ||
       LC32ForceSyntheticAccelerometer()) {
        return NO;
    }
    Class mmClass = LC32ResolveCMMotionManagerClass();
    if(!mmClass) return NO;

    id manager = [[mmClass alloc] init];
    if(!manager) return NO;

    SEL availSel = sel_registerName("isAccelerometerAvailable");
    SEL setIntervalSel = sel_registerName("setAccelerometerUpdateInterval:");
    SEL startSel = sel_registerName("startAccelerometerUpdatesToQueue:withHandler:");
    SEL stopSel = sel_registerName("stopAccelerometerUpdates");
    if(![manager respondsToSelector:availSel] ||
       ![manager respondsToSelector:setIntervalSel] ||
       ![manager respondsToSelector:startSel] ||
       ![manager respondsToSelector:stopSel]) {
        return NO;
    }
    if(!((BOOL (*)(id, SEL))objc_msgSend)(manager, availSel)) {
        return NO;
    }

    ((void (*)(id, SEL, NSTimeInterval))objc_msgSend)(
        manager, setIntervalSel, interval);
    NSOperationQueue *queue = [[NSOperationQueue alloc] init];
    queue.maxConcurrentOperationCount = 1;
    queue.name = @"LC32UIAccelerometerCMMotion";

    __weak typeof(self) weakSelf = self;
    void (^handler)(id, NSError *) = ^(id data, NSError *error) {
        if(!data || error) return;
        double x = 0.0;
        double y = -1.0;
        double z = 0.0;
        static uint64_t accelHostSel __attribute__((aligned(8)));
        const uint64_t hostSel = LC32CachedHostSelector(
            &accelHostSel, @selector(acceleration), YES);
        const uint64_t hostData = [data host_self];
        if(hostData && hostSel) {
            LC32CMAcceleration accel = {0.0, 0.0, 0.0};
            LC32InvokeHostSelector(
                hostData, hostSel, &accel, sizeof(accel), (uint64_t)0);
            x = accel.x;
            y = accel.y;
            z = accel.z;
        }
        NSTimeInterval timestamp = CFAbsoluteTimeGetCurrent();
        SEL tsSel = sel_registerName("timestamp");
        if([data respondsToSelector:tsSel]) {
            timestamp = ((NSTimeInterval (*)(id, SEL))objc_msgSend)(
                data, tsSel);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if(!strongSelf) return;
            [strongSelf dispatchSampleX:x y:y z:z timestamp:timestamp];
        });
    };

    self.motionManager = manager;
    self.motionQueue = queue;
    ((void (*)(id, SEL, id, id))objc_msgSend)(
        manager, startSel, queue, handler);
    return YES;
}

- (void)rescheduleTimer {
    dispatch_block_t update = ^{
        [self stopTimer];
        if(!self.delegate) return;
        NSTimeInterval interval = self.updateInterval;
        if(interval <= 0.0) interval = 1.0 / 30.0;
        if(interval < 0.01) interval = 0.01;
        if(interval > 1.0) interval = 1.0;
        if([self startCMMotionWithInterval:interval]) {
            return;
        }
        NSTimer *timer = [NSTimer timerWithTimeInterval:interval
                                                 target:self
                                               selector:@selector(fireTick:)
                                               userInfo:nil
                                                repeats:YES];
        self.timer = timer;
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
    };
    if(NSThread.isMainThread) {
        update();
    } else {
        dispatch_async(dispatch_get_main_queue(), update);
    }
}

- (void)fireTick:(NSTimer *)timer {
    (void)timer;
    double gx = 0.0;
    double gy = -1.0;
    double gz = 0.0;
    UIInterfaceOrientation orientation = UIInterfaceOrientationPortrait;
    UIApplication *app = UIApplication.sharedApplication;
    if(app) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        orientation = app.statusBarOrientation;
#pragma clang diagnostic pop
    }
    switch(orientation) {
        case UIInterfaceOrientationPortraitUpsideDown:
            gx = 0.0; gy = 1.0;
            break;
        case UIInterfaceOrientationLandscapeLeft:
            gx = 1.0; gy = 0.0;
            break;
        case UIInterfaceOrientationLandscapeRight:
            gx = -1.0; gy = 0.0;
            break;
        case UIInterfaceOrientationPortrait:
        default:
            gx = 0.0; gy = -1.0;
            break;
    }

    [self dispatchSampleX:gx y:gy z:gz
                timestamp:CFAbsoluteTimeGetCurrent()];
}

@end

static BOOL LC32ForceSyntheticAccelerometer(void) {
    const char *env = getenv("LC32_SYNTHETIC_ACCELEROMETER");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

static BOOL LC32SyntheticAccelerometerDisabled(void) {
    const char *env = getenv("LC32_SYNTHETIC_ACCELEROMETER");
    return env && strcmp(env, "0") == 0;
}

static LC32SyntheticAccelerometerState *LC32SharedSyntheticAccelerometerState(void) {
    static LC32SyntheticAccelerometerState *state;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        state = [[LC32SyntheticAccelerometerState alloc] init];
    });
    return state;
}

static id (*LC32OrigAccelerometerShared)(id, SEL);
static id (*LC32OrigAccelerometerDelegate)(id, SEL);
static void (*LC32OrigAccelerometerSetDelegate)(id, SEL, id);
static NSTimeInterval (*LC32OrigAccelerometerUpdateInterval)(id, SEL);
static void (*LC32OrigAccelerometerSetUpdateInterval)(id, SEL, NSTimeInterval);
static BOOL LC32UsingSyntheticAccelerometer;

static id LC32AccelSharedHook(id self, SEL _cmd) {
    if(LC32ForceSyntheticAccelerometer()) {
        LC32UsingSyntheticAccelerometer = YES;
        LC32SyntheticAccelerometerState *state =
            LC32SharedSyntheticAccelerometerState();
        if(!state.owner) {
            id instance = [[self alloc] init];
            state.owner = instance;
            return instance;
        }
        return state.owner;
    }
    id result = LC32OrigAccelerometerShared
        ? LC32OrigAccelerometerShared(self, _cmd) : nil;
    if(!result && !LC32SyntheticAccelerometerDisabled()) {
        LC32UsingSyntheticAccelerometer = YES;
        LC32SyntheticAccelerometerState *state =
            LC32SharedSyntheticAccelerometerState();
        if(!state.owner) {
            id instance = [[self alloc] init];
            state.owner = instance;
            return instance;
        }
        return state.owner;
    }
    return result;
}

static id LC32AccelDelegateHook(id self, SEL _cmd) {
    if(LC32UsingSyntheticAccelerometer) {
        return LC32SharedSyntheticAccelerometerState().delegate;
    }
    return LC32OrigAccelerometerDelegate
        ? LC32OrigAccelerometerDelegate(self, _cmd) : nil;
}

static void LC32AccelSetDelegateHook(id self, SEL _cmd, id delegate) {
    if(LC32UsingSyntheticAccelerometer || LC32ForceSyntheticAccelerometer()) {
        LC32UsingSyntheticAccelerometer = YES;
        LC32SyntheticAccelerometerState *state =
            LC32SharedSyntheticAccelerometerState();
        state.owner = self;
        state.delegate = delegate;
        if(delegate) {
            [state rescheduleTimer];
        } else {
            [state stopTimer];
        }
        return;
    }
    if(LC32OrigAccelerometerSetDelegate) {
        LC32OrigAccelerometerSetDelegate(self, _cmd, delegate);
    }
}

static NSTimeInterval LC32AccelUpdateIntervalHook(id self, SEL _cmd) {
    if(LC32UsingSyntheticAccelerometer) {
        return LC32SharedSyntheticAccelerometerState().updateInterval;
    }
    return LC32OrigAccelerometerUpdateInterval
        ? LC32OrigAccelerometerUpdateInterval(self, _cmd) : (1.0 / 30.0);
}

static void LC32AccelSetUpdateIntervalHook(id self, SEL _cmd, NSTimeInterval interval) {
    if(LC32UsingSyntheticAccelerometer || LC32ForceSyntheticAccelerometer()) {
        LC32UsingSyntheticAccelerometer = YES;
        LC32SyntheticAccelerometerState *state =
            LC32SharedSyntheticAccelerometerState();
        state.owner = self;
        state.updateInterval = interval;
        if(state.delegate) {
            [state rescheduleTimer];
        }
        return;
    }
    if(LC32OrigAccelerometerSetUpdateInterval) {
        LC32OrigAccelerometerSetUpdateInterval(self, _cmd, interval);
    }
}

@interface LC32SyntheticAccelerometerInstaller : NSObject
@end

@implementation LC32SyntheticAccelerometerInstaller

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class accelClass = objc_getClass("UIAccelerometer");
        if(!accelClass) return;

        Class metaClass = object_getClass(accelClass);
        SEL sharedSel = sel_registerName("sharedAccelerometer");
        Method sharedMethod = class_getClassMethod(accelClass, sharedSel);
        if(sharedMethod) {
            LC32OrigAccelerometerShared =
                (id (*)(id, SEL))method_getImplementation(sharedMethod);
            method_setImplementation(sharedMethod, (IMP)LC32AccelSharedHook);
        } else if(metaClass) {
            class_addMethod(metaClass, sharedSel,
                (IMP)LC32AccelSharedHook, "@@:");
        }

        SEL delegateSel = sel_registerName("delegate");
        Method delegateMethod = class_getInstanceMethod(accelClass, delegateSel);
        if(delegateMethod) {
            LC32OrigAccelerometerDelegate =
                (id (*)(id, SEL))method_getImplementation(delegateMethod);
            method_setImplementation(delegateMethod, (IMP)LC32AccelDelegateHook);
        } else {
            class_addMethod(accelClass, delegateSel,
                (IMP)LC32AccelDelegateHook, "@@:");
        }

        SEL setDelegateSel = sel_registerName("setDelegate:");
        Method setDelegateMethod = class_getInstanceMethod(accelClass, setDelegateSel);
        if(setDelegateMethod) {
            LC32OrigAccelerometerSetDelegate =
                (void (*)(id, SEL, id))method_getImplementation(setDelegateMethod);
            method_setImplementation(setDelegateMethod, (IMP)LC32AccelSetDelegateHook);
        } else {
            class_addMethod(accelClass, setDelegateSel,
                (IMP)LC32AccelSetDelegateHook, "v@:@");
        }

        SEL intervalSel = sel_registerName("updateInterval");
        Method intervalMethod = class_getInstanceMethod(accelClass, intervalSel);
        if(intervalMethod) {
            LC32OrigAccelerometerUpdateInterval =
                (NSTimeInterval (*)(id, SEL))method_getImplementation(intervalMethod);
            method_setImplementation(intervalMethod, (IMP)LC32AccelUpdateIntervalHook);
        } else {
            class_addMethod(accelClass, intervalSel,
                (IMP)LC32AccelUpdateIntervalHook, "d@:");
        }

        SEL setIntervalSel = sel_registerName("setUpdateInterval:");
        Method setIntervalMethod = class_getInstanceMethod(accelClass, setIntervalSel);
        if(setIntervalMethod) {
            LC32OrigAccelerometerSetUpdateInterval =
                (void (*)(id, SEL, NSTimeInterval))method_getImplementation(setIntervalMethod);
            method_setImplementation(setIntervalMethod, (IMP)LC32AccelSetUpdateIntervalHook);
        } else {
            class_addMethod(accelClass, setIntervalSel,
                (IMP)LC32AccelSetUpdateIntervalHook, "v@:d");
        }

        if(LC32ForceSyntheticAccelerometer()) {
            LC32UsingSyntheticAccelerometer = YES;
        }
    });
}

@end
