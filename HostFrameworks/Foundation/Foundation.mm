@import Foundation;
#import <objc/runtime.h>
#import "bridge.h"
#import "../LC32/host_selector_hooks.h"
#import "MachPort.h"
#include "filesystem.h"
#include "../../GuestFrameworks/Foundation/LC32FoundationBridge.h"

#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <limits.h>
#include <mutex>
#include <string>
#include <unistd.h>
#include <unordered_set>

namespace {

NSString *LC32GuestHomeDirectory() {
    const char *path = getenv("LC32_GUEST_HOME");
    if(path && path[0]) return [NSString stringWithUTF8String:path];
    return NSHomeDirectory();
}

NSString *LC32UserSearchPath(NSSearchPathDirectory directory,
                             BOOL expandTilde) {
    NSString *suffix = nil;
    switch(directory) {
        case NSDocumentDirectory: suffix = @"Documents"; break;
        case NSLibraryDirectory: suffix = @"Library"; break;
        case NSCachesDirectory: suffix = @"Library/Caches"; break;
        case NSApplicationSupportDirectory:
            suffix = @"Library/Application Support"; break;
        case NSAutosavedInformationDirectory:
            suffix = @"Library/Autosave Information"; break;
        case NSDesktopDirectory: suffix = @"Desktop"; break;
        case NSDownloadsDirectory: suffix = @"Downloads"; break;
        case NSInputMethodsDirectory: suffix = @"Library/Input Methods"; break;
        case NSMoviesDirectory: suffix = @"Movies"; break;
        case NSMusicDirectory: suffix = @"Music"; break;
        case NSPicturesDirectory: suffix = @"Pictures"; break;
        case NSSharedPublicDirectory: suffix = @"Public"; break;
        case NSPreferencePanesDirectory:
            suffix = @"Library/PreferencePanes"; break;
        case static_cast<NSSearchPathDirectory>(23):
            suffix = @"Library/Application Scripts"; break;
        default: break;
    }
    if(!suffix) return nil;
    NSString *base = expandTilde ? LC32GuestHomeDirectory() : @"~";
    return [base stringByAppendingPathComponent:suffix];
}

BOOL LC32ShouldSubstituteMissingArchivedClass(NSString *className) {
    if(!className || className.length == 0) return NO;
    const char *env = getenv("LC32_TOLERANT_UNARCHIVER");
    if(env && env[0]) {
        return strcmp(env, "0") != 0;
    }
    const char *name = className.UTF8String;
    if(!name || !name[0]) return NO;
    static const char *const kDeadSDKPrefixes[] = {
        "OF",
        "OpenFeint",
        "Flurry",
        "Mobclix",
        "InMobi",
        "UAirship",
        "Vungle",
        "Chartboost",
        "Tapjoy",
        "GAD",
        "AdMob",
        "PlayHaven",
        "AdWhirl",
        "Burstly",
        "AS_",
        "AltAds",
        "VGVungle",
        "FLStat",
        "Crittercism",
        "Localytics",
        "MPAd",
        "MPInterstitial",
        "MoPub",
        "AdColony",
        "RevMob",
        "MMAd",
        "MMSDK",
        "Millennial",
        "ALSdk",
        "ALInterstitial",
        "AppLovin",
        "Heyzap",
        "HZInterstitial",
        "TestFlight",
        "Crashlytics",
        "Fabric",
        "GANTracker",
        "GAI",
        "SLSession",
        "Scoreloop",
        "CrystalSession",
        "PHAPIRequest",
        "MCAdView",
        "MCBrowserViewController",
    };
    for(size_t i = 0; i < sizeof(kDeadSDKPrefixes) / sizeof(kDeadSDKPrefixes[0]); ++i) {
        const char *prefix = kDeadSDKPrefixes[i];
        if(strncmp(name, prefix, strlen(prefix)) == 0) {
            return YES;
        }
    }
    return NO;
}

void LC32LogMissingArchivedClassOnce(NSString *className) {
    const char *utf8 = className.UTF8String;
    if(!utf8 || !utf8[0]) return;
    static std::mutex *mutex = new std::mutex();
    static std::unordered_set<std::string> *logged =
        new std::unordered_set<std::string>();
    std::lock_guard<std::mutex> lock(*mutex);
    if(logged->insert(utf8).second) {
        NSLog(@"LC32: NSKeyedUnarchiver substituting missing class %@ with LC32MissingArchivedObject",
            className);
    }
}

bool LC32ParseIOSVersion(const char *raw,
                         NSOperatingSystemVersion *outVersion) {
    if(!raw || !raw[0] || !outVersion) return false;
    NSInteger parts[3] = {0, 0, 0};
    const char *cursor = raw;
    for(int index = 0; index < 3; ++index) {
        if(*cursor < '0' || *cursor > '9') return false;
        errno = 0;
        char *end = nullptr;
        const long value = strtol(cursor, &end, 10);
        if(errno != 0 || end == cursor || value < 0 || value > 999) {
            return false;
        }
        if(index == 0 && value < 1) return false;
        parts[index] = static_cast<NSInteger>(value);
        cursor = end;
        if(*cursor == '\0') {
            outVersion->majorVersion = parts[0];
            outVersion->minorVersion = parts[1];
            outVersion->patchVersion = parts[2];
            return true;
        }
        if(*cursor != '.') return false;
        ++cursor;
    }
    return false;
}

bool LC32GetSpoofedOSVersion(NSOperatingSystemVersion *outVersion) {
    // Do not latch in +load: LC32RunGuest applies bundle quirks / env files
    // after dyld finishes loading host frameworks.
    const char *env = getenv("LC32_IOS_VERSION");
    if(env && strcmp(env, "host") == 0) {
        return false;
    }
    NSOperatingSystemVersion version = {10, 3, 3};
    if(env && env[0]) {
        NSOperatingSystemVersion parsed = {0, 0, 0};
        if(LC32ParseIOSVersion(env, &parsed)) {
            version = parsed;
        }
    }
    if(outVersion) {
        *outVersion = version;
    }
    return true;
}

NSArray<NSString *> *LC32GetSpoofedPreferredLanguages() {
    const char *env = getenv("LC32_PREFERRED_LANGUAGES");
    if(!env || !env[0]) return nil;
    NSString *raw = [NSString stringWithUTF8String:env];
    if(!raw || raw.length == 0) return nil;
    NSArray<NSString *> *components =
        [raw componentsSeparatedByString:@","];
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSCharacterSet *whitespace =
        [NSCharacterSet whitespaceAndNewlineCharacterSet];
    for(NSString *item in components) {
        NSString *trimmed =
            [item stringByTrimmingCharactersInSet:whitespace];
        if(trimmed.length > 0) {
            [result addObject:trimmed];
        }
    }
    return result.count > 0 ? result : nil;
}

NSString *LC32TranslateGuestFileManagerPath(NSString *path) {
    if(!path || path.length == 0 || !sharedHandle.fs) return path;
    const char *raw = path.fileSystemRepresentation;
    if(!raw || raw[0] != '/') return path;
    char translated[PATH_MAX] = {};
    if(sharedHandle.fs->pathGuestToHost(raw, translated) &&
       translated[0] == '/' && strcmp(raw, translated) != 0) {
        return [NSString stringWithUTF8String:translated];
    }
    const char *alt = nullptr;
    std::string candidate;
    if(strncmp(raw, "/var/", 5) == 0) {
        candidate = std::string("/private") + raw;
        alt = candidate.c_str();
    } else if(strncmp(raw, "/private/var/", 13) == 0) {
        candidate = raw + 8;
        alt = candidate.c_str();
    }
    if(alt) {
        if(sharedHandle.fs->pathGuestToHost(alt, translated) &&
           translated[0] == '/' && strcmp(alt, translated) != 0) {
            return [NSString stringWithUTF8String:translated];
        }
        if(access(raw, F_OK) != 0 && access(alt, F_OK) == 0) {
            return [NSString stringWithUTF8String:alt];
        }
    }
    return path;
}

} // namespace

@interface NSFileManager (LC32GuestPathTranslation)
- (BOOL)lc32_fileExistsAtPath:(NSString *)path;
- (BOOL)lc32_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory;
- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfItemAtPath:(NSString *)path error:(NSError **)error;
- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfFileSystemForPath:(NSString *)path error:(NSError **)error;
- (NSArray<NSString *> *)lc32_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)lc32_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes error:(NSError **)error;
- (BOOL)lc32_removeItemAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)lc32_createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary<NSFileAttributeKey, id> *)attr;
- (BOOL)lc32_copyItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL)lc32_moveItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL)lc32_linkItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error;
- (BOOL)lc32_isReadableFileAtPath:(NSString *)path;
- (BOOL)lc32_isWritableFileAtPath:(NSString *)path;
- (BOOL)lc32_isExecutableFileAtPath:(NSString *)path;
- (BOOL)lc32_isDeletableFileAtPath:(NSString *)path;
@end

@implementation NSFileManager (LC32GuestPathTranslation)

+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(fileExistsAtPath:),
        {@selector(lc32_fileExistsAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(fileExistsAtPath:isDirectory:),
        {@selector(lc32_fileExistsAtPath:isDirectory:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(attributesOfItemAtPath:error:),
        {@selector(lc32_attributesOfItemAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(attributesOfFileSystemForPath:error:),
        {@selector(lc32_attributesOfFileSystemForPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(contentsOfDirectoryAtPath:error:),
        {@selector(lc32_contentsOfDirectoryAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:),
        {@selector(lc32_createDirectoryAtPath:withIntermediateDirectories:attributes:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(removeItemAtPath:error:),
        {@selector(lc32_removeItemAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(createFileAtPath:contents:attributes:),
        {@selector(lc32_createFileAtPath:contents:attributes:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(copyItemAtPath:toPath:error:),
        {@selector(lc32_copyItemAtPath:toPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(moveItemAtPath:toPath:error:),
        {@selector(lc32_moveItemAtPath:toPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(linkItemAtPath:toPath:error:),
        {@selector(lc32_linkItemAtPath:toPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(isReadableFileAtPath:),
        {@selector(lc32_isReadableFileAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(isWritableFileAtPath:),
        {@selector(lc32_isWritableFileAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(isExecutableFileAtPath:),
        {@selector(lc32_isExecutableFileAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(isDeletableFileAtPath:),
        {@selector(lc32_isDeletableFileAtPath:), nullptr});
}

- (BOOL)lc32_fileExistsAtPath:(NSString *)path {
    const SEL selector = @selector(fileExistsAtPath:);
    return ((BOOL (*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (BOOL)lc32_fileExistsAtPath:(NSString *)path isDirectory:(BOOL *)isDirectory {
    const SEL selector = @selector(fileExistsAtPath:isDirectory:);
    return ((BOOL (*)(id, SEL, NSString *, BOOL *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), isDirectory);
}

- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfItemAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(attributesOfItemAtPath:error:);
    return ((NSDictionary<NSFileAttributeKey, id> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (NSDictionary<NSFileAttributeKey, id> *)lc32_attributesOfFileSystemForPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(attributesOfFileSystemForPath:error:);
    return ((NSDictionary<NSFileAttributeKey, id> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (NSArray<NSString *> *)lc32_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(contentsOfDirectoryAtPath:error:);
    return ((NSArray<NSString *> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes error:(NSError **)error {
    const SEL selector = @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:);
    return ((BOOL (*)(id, SEL, NSString *, BOOL, NSDictionary<NSFileAttributeKey, id> *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), createIntermediates, attributes, error);
}

- (BOOL)lc32_removeItemAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(removeItemAtPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary<NSFileAttributeKey, id> *)attr {
    const SEL selector = @selector(createFileAtPath:contents:attributes:);
    return ((BOOL (*)(id, SEL, NSString *, NSData *, NSDictionary<NSFileAttributeKey, id> *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), data, attr);
}

- (BOOL)lc32_copyItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    const SEL selector = @selector(copyItemAtPath:toPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(srcPath), LC32TranslateGuestFileManagerPath(dstPath), error);
}

- (BOOL)lc32_moveItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    const SEL selector = @selector(moveItemAtPath:toPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(srcPath), LC32TranslateGuestFileManagerPath(dstPath), error);
}

- (BOOL)lc32_linkItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    const SEL selector = @selector(linkItemAtPath:toPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(srcPath), LC32TranslateGuestFileManagerPath(dstPath), error);
}

- (BOOL)lc32_isReadableFileAtPath:(NSString *)path {
    const SEL selector = @selector(isReadableFileAtPath:);
    return ((BOOL (*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (BOOL)lc32_isWritableFileAtPath:(NSString *)path {
    const SEL selector = @selector(isWritableFileAtPath:);
    return ((BOOL (*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (BOOL)lc32_isExecutableFileAtPath:(NSString *)path {
    const SEL selector = @selector(isExecutableFileAtPath:);
    return ((BOOL (*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (BOOL)lc32_isDeletableFileAtPath:(NSString *)path {
    const SEL selector = @selector(isDeletableFileAtPath:);
    return ((BOOL (*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

@end

@interface NSURLSessionConfiguration (LC32ContainerIdentifier)
- (void)lc32_setSharedContainerIdentifier:(NSString *)identifier;
@end

@implementation NSURLSessionConfiguration (LC32ContainerIdentifier)

+ (void)load {
    LC32RegisterHostSelectorHook(
        self, @selector(setSharedContainerIdentifier:),
        {@selector(lc32_setSharedContainerIdentifier:), nullptr});
}

- (void)lc32_setSharedContainerIdentifier:(NSString *)identifier {
    const SEL selector = @selector(setSharedContainerIdentifier:);
    const char *env = getenv("LC32_DISABLE_SHARED_CONTAINER_REWRITE");
    if(identifier && !(env && env[0] && strcmp(env, "0") != 0)) {
        NSLog(@"LC32: clearing NSURLSessionConfiguration sharedContainerIdentifier %@ for standalone execution",
              identifier);
        identifier = nil;
    }
    ((void (*)(id, SEL, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, identifier);
}

@end

@interface NSProcessInfo (LC32SpoofedOSVersion)
- (NSOperatingSystemVersion)lc32_guestOperatingSystemVersion;
- (NSString *)lc32_guestOperatingSystemVersionString;
- (BOOL)lc32_guestIsOperatingSystemAtLeastVersion:
    (NSOperatingSystemVersion)version;
@end

@implementation NSProcessInfo (LC32SpoofedOSVersion)

+ (void)load {
    LC32RegisterHostSelectorHook(
        self, @selector(operatingSystemVersion),
        {@selector(lc32_guestOperatingSystemVersion), nullptr});
    LC32RegisterHostSelectorHook(
        self, @selector(operatingSystemVersionString),
        {@selector(lc32_guestOperatingSystemVersionString), nullptr});
    LC32RegisterHostSelectorHook(
        self, @selector(isOperatingSystemAtLeastVersion:),
        {@selector(lc32_guestIsOperatingSystemAtLeastVersion:), nullptr});
}

- (NSOperatingSystemVersion)lc32_guestOperatingSystemVersion {
    NSOperatingSystemVersion version = {10, 3, 3};
    if(LC32GetSpoofedOSVersion(&version)) return version;
    const SEL selector = @selector(operatingSystemVersion);
    return ((NSOperatingSystemVersion (*)(id, SEL))LC32NativeHostMethod(
        self, selector))(self, selector);
}

- (NSString *)lc32_guestOperatingSystemVersionString {
    NSOperatingSystemVersion version = {10, 3, 3};
    if(LC32GetSpoofedOSVersion(&version)) {
        return [NSString stringWithFormat:@"Version %ld.%ld.%ld (Build 14G60)",
            static_cast<long>(version.majorVersion),
            static_cast<long>(version.minorVersion),
            static_cast<long>(version.patchVersion)];
    }
    const SEL selector = @selector(operatingSystemVersionString);
    return ((NSString *(*)(id, SEL))LC32NativeHostMethod(
        self, selector))(self, selector);
}

- (BOOL)lc32_guestIsOperatingSystemAtLeastVersion:
        (NSOperatingSystemVersion)version {
    NSOperatingSystemVersion spoofed = {10, 3, 3};
    if(!LC32GetSpoofedOSVersion(&spoofed)) {
        const SEL selector = @selector(isOperatingSystemAtLeastVersion:);
        return ((BOOL (*)(id, SEL, NSOperatingSystemVersion))
            LC32NativeHostMethod(self, selector))(self, selector, version);
    }
    if(spoofed.majorVersion != version.majorVersion) {
        return spoofed.majorVersion > version.majorVersion;
    }
    if(spoofed.minorVersion != version.minorVersion) {
        return spoofed.minorVersion > version.minorVersion;
    }
    return spoofed.patchVersion >= version.patchVersion;
}

@end

@interface NSLocale (LC32PreferredLanguages)
+ (NSArray<NSString *> *)lc32_guestPreferredLanguages;
@end

@implementation NSLocale (LC32PreferredLanguages)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(preferredLanguages),
        {@selector(lc32_guestPreferredLanguages), nullptr});
}

+ (NSArray<NSString *> *)lc32_guestPreferredLanguages {
    NSArray<NSString *> *overrideLanguages = LC32GetSpoofedPreferredLanguages();
    if(overrideLanguages) return overrideLanguages;
    const SEL selector = @selector(preferredLanguages);
    return ((NSArray<NSString *> *(*)(id, SEL))LC32NativeHostMethod(
        self, selector))(self, selector);
}

@end

@interface LC32MissingArchivedObject : NSObject <NSCoding>
@end

@implementation LC32MissingArchivedObject

- (instancetype)initWithCoder:(NSCoder *)coder {
    (void)coder;
    return [super init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    (void)coder;
}

- (id)valueForUndefinedKey:(NSString *)key {
    (void)key;
    return nil;
}

- (void)setValue:(id)value forUndefinedKey:(NSString *)key {
    (void)value;
    (void)key;
}

@end

@implementation NSKeyedUnarchiver (LC32TolerantMissingClasses)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Method original = class_getInstanceMethod(
            self, @selector(classForClassName:));
        Method replacement = class_getInstanceMethod(
            self, @selector(lc32_classForClassName:));
        if(original && replacement) {
            method_exchangeImplementations(original, replacement);
        }
    });
}

- (Class)lc32_classForClassName:(NSString *)codedName {
    Class mapped = [self lc32_classForClassName:codedName];
    if(mapped || !codedName || codedName.length == 0) return mapped;
    if([[self class] classForClassName:codedName]) return nil;
    if([NSKeyedUnarchiver classForClassName:codedName]) return nil;
    const char *utf8 = codedName.UTF8String;
    if(!utf8 || !utf8[0] || objc_lookUpClass(utf8)) return nil;
    if(!LC32ShouldSubstituteMissingArchivedClass(codedName)) return nil;
    LC32LogMissingArchivedClassOnce(codedName);
    return [LC32MissingArchivedObject class];
}

@end

__BEGIN_DECLS

void LC32MountFoundationTemporaryDirectory() {
    // Foundation can cache a temp directory outside the selected guest home
    // (notably LiveContainer's own container on the simulator). POSIX users of
    // NSTemporaryDirectory must reach the same files as native Foundation.
    NSString *directory = [NSTemporaryDirectory() stringByStandardizingPath];
    const char *path = directory.fileSystemRepresentation;
    if(path && path[0] == '/') {
        sharedHandle.fs->addMountpoint(path, path);
    }
}

u32 LC32_Foundation_AllocateMachPortPeer(void) {
    return LC32GuestObjectForOwnedHostObject((CFTypeRef)LC32AllocateMachPortPeer());
}

u32 LC32_Foundation_NSTemporaryDirectory() {
    return NSTemporaryDirectory().guest_self;
}

u32 LC32_Foundation_NSHomeDirectory() {
    return LC32GuestHomeDirectory().guest_self;
}

u32 LC32_Foundation_NSClassFromString(u32 low, u32 high, u32) {
    NSString *name = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(low | (static_cast<u64>(high) << 32)));
    return name ? guest_objc_getClass(name.UTF8String) : 0;
}

u32 LC32_Foundation_NSSelectorFromString(u32 low, u32 high, u32) {
    NSString *name = reinterpret_cast<NSString *>(
        static_cast<uintptr_t>(low | (static_cast<u64>(high) << 32)));
    return name ? guest_sel_registerName(name.UTF8String) : 0;
}

u32 LC32_Foundation_NSSearchPathForDirectoriesInDomains(
        u32 directoryValue, u32 domainMaskValue, u32 stack) {
    const BOOL expandTilde =
        Dynarmic_current_user_callbacks()->MemoryRead32(stack) != 0;
    const NSSearchPathDirectory directory =
        static_cast<NSSearchPathDirectory>(directoryValue);
    const NSSearchPathDomainMask domainMask =
        static_cast<NSSearchPathDomainMask>(domainMaskValue);

    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    if(domainMask & NSUserDomainMask) {
        NSString *userPath = LC32UserSearchPath(directory, expandTilde);
        if(userPath) [paths addObject:userPath];
    }
    const NSSearchPathDomainMask remaining =
        domainMask & ~NSUserDomainMask;
    if(remaining) {
        [paths addObjectsFromArray:
            NSSearchPathForDirectoriesInDomains(
                directory, remaining, expandTilde)];
    }
    if(paths.count == 0 && (domainMask & NSUserDomainMask)) {
        [paths addObjectsFromArray:
            NSSearchPathForDirectoriesInDomains(
                directory, NSUserDomainMask, expandTilde)];
    }
    return paths.guest_self;
}

u32 LC32_Foundation_CreateDelayedTimer(u32 guestCall, u32, u32) {
    LC32FoundationDelayedTimerCall call = {};
    if(!guestCall ||
       Dynarmic_mem_1read(guestCall, sizeof(call),
           reinterpret_cast<char *>(&call)) != 0 ||
       call.version != LC32FoundationDelayedTimerABIVersion ||
       call.slotCount != LC32FoundationDelayedTimerSlotCount) {
        return 0;
    }

    id target = reinterpret_cast<id>(static_cast<uintptr_t>(
        call.slots[LC32FoundationDelayedTimerTargetSlot]));
    SEL selector = reinterpret_cast<SEL>(static_cast<uintptr_t>(
        call.slots[LC32FoundationDelayedTimerSelectorSlot]));
    NSTimeInterval interval;
    static_assert(sizeof(interval) == sizeof(uint64_t));
    memcpy(&interval,
        &call.slots[LC32FoundationDelayedTimerIntervalSlot],
        sizeof(interval));
    if(!target || !selector) return 0;

    NSTimer *timer = [NSTimer timerWithTimeInterval:interval
        target:target selector:selector userInfo:nil repeats:NO];
    return timer.guest_self;
}

__END_DECLS
