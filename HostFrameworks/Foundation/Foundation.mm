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
#include <dirent.h>
#include <limits.h>
#include <mutex>
#include <string>
#include <strings.h>
#include <unistd.h>
#include <unordered_map>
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

bool LC32EnvFlagEnabled(const char *name) {
    const char *env = getenv(name);
    return env && env[0] && strcmp(env, "0") != 0 &&
        strcasecmp(env, "false") != 0 && strcasecmp(env, "no") != 0;
}

BOOL LC32IsOfflineModeEnabled() {
    return LC32EnvFlagEnabled("LC32_OFFLINE_MODE");
}

BOOL LC32TrustExpiredCertsEnabled() {
    return LC32EnvFlagEnabled("LC32_TRUST_EXPIRED_CERTS");
}

uint64_t LC32MaxGuestDiskFreeBytes() {
    constexpr uint64_t kDefaultMaxBytes = 0x7fffffffULL;
    const char *env = getenv("LC32_DISK_FREE_MB");
    if(env && env[0]) {
        errno = 0;
        char *end = nullptr;
        const unsigned long long mb = strtoull(env, &end, 10);
        if(errno == 0 && end != env && *end == '\0' && mb > 0) {
            const uint64_t maxMB = kDefaultMaxBytes / (1024ULL * 1024ULL);
            const uint64_t clampedMB = mb > maxMB ? maxMB : static_cast<uint64_t>(mb);
            return clampedMB * 1024ULL * 1024ULL;
        }
    }
    return kDefaultMaxBytes;
}

NSDictionary<NSFileAttributeKey, id> *LC32ClampFileSystemAttributes(
        NSDictionary<NSFileAttributeKey, id> *attrs) {
    if(!attrs) return nil;
    constexpr uint64_t kMaxTotalBytes = 0x7fffffffULL;
    const uint64_t freeCap = LC32MaxGuestDiskFreeBytes();
    NSNumber *totalObj = attrs[NSFileSystemSize];
    NSNumber *freeObj = attrs[NSFileSystemFreeSize];
    uint64_t total = totalObj ? [totalObj unsignedLongLongValue] : 0;
    uint64_t freeSize = freeObj ? [freeObj unsignedLongLongValue] : 0;
    BOOL changed = NO;
    if(totalObj && total > kMaxTotalBytes) {
        total = kMaxTotalBytes;
        changed = YES;
    }
    if(freeObj && freeSize > freeCap) {
        freeSize = freeCap;
        changed = YES;
    }
    if(totalObj && freeObj && freeSize > total) {
        freeSize = total;
        changed = YES;
    }
    if(!changed) return attrs;
    NSMutableDictionary<NSFileAttributeKey, id> *copy =
        [[attrs mutableCopy] autorelease];
    if(totalObj) copy[NSFileSystemSize] = @(total);
    if(freeObj) copy[NSFileSystemFreeSize] = @(freeSize);
    return copy;
}

BOOL LC32IsVolumeAvailableCapacityKey(NSURLResourceKey key) {
    if(!key) return NO;
    return [key isEqualToString:NSURLVolumeAvailableCapacityKey] ||
           [key isEqualToString:@"NSURLVolumeAvailableCapacityForImportantUsageKey"];
}

BOOL LC32IsVolumeTotalCapacityKey(NSURLResourceKey key) {
    if(!key) return NO;
    return [key isEqualToString:NSURLVolumeTotalCapacityKey];
}

BOOL LC32IsLoopbackHost(NSString *host) {
    if(!host || host.length == 0) return NO;
    NSString *lower = host.lowercaseString;
    return [lower isEqualToString:@"127.0.0.1"] ||
           [lower isEqualToString:@"localhost"] ||
           [lower isEqualToString:@"::1"] ||
           [lower isEqualToString:@"[::1]"];
}

NSDictionary<NSFileAttributeKey, id> *LC32ClampFileProtectionAttributes(
        NSDictionary<NSFileAttributeKey, id> *attributes) {
    if(!attributes) return nil;
    id protection = attributes[NSFileProtectionKey];
    if([protection isEqual:NSFileProtectionComplete]) {
        NSMutableDictionary<NSFileAttributeKey, id> *copy =
            [[attributes mutableCopy] autorelease];
        copy[NSFileProtectionKey] =
            NSFileProtectionCompleteUntilFirstUserAuthentication;
        return copy;
    }
    return attributes;
}

NSDataWritingOptions LC32ClampDataWritingOptions(NSDataWritingOptions options) {
    if((options & NSDataWritingFileProtectionMask) ==
       NSDataWritingFileProtectionComplete) {
        return (options & ~NSDataWritingFileProtectionMask) |
            NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication;
    }
    return options;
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

NSURL *LC32TranslateGuestFileManagerURL(NSURL *url) {
    if(!url || !url.isFileURL) return url;
    NSString *originalPath = url.path;
    if(!originalPath || originalPath.length == 0) return url;
    NSString *translatedPath = LC32TranslateGuestFileManagerPath(originalPath);
    if(translatedPath == originalPath ||
       [translatedPath isEqualToString:originalPath]) {
        return url;
    }
    return [NSURL fileURLWithPath:translatedPath isDirectory:url.hasDirectoryPath];
}

NSString *LC32LookupCaseInsensitiveEntry(NSString *directory,
                                          NSString *component) {
    if(!directory || directory.length == 0 ||
       !component || component.length == 0) {
        return nil;
    }
    const char *dirPath = directory.fileSystemRepresentation;
    if(!dirPath || dirPath[0] == '\0') return nil;
    NSString *lowerTarget = component.lowercaseString;
    if(!lowerTarget || lowerTarget.length == 0) return nil;
    const char *lowerUTF8 = lowerTarget.UTF8String;
    if(!lowerUTF8) return nil;

    static std::mutex *cacheMutex = new std::mutex();
    static auto *dirCache = new std::unordered_map<
        std::string, std::unordered_map<std::string, std::string>>();
    constexpr size_t kMaxCachedDirectories = 512;

    std::string actualName;
    {
        std::lock_guard<std::mutex> lock(*cacheMutex);
        auto it = dirCache->find(dirPath);
        if(it == dirCache->end()) {
            DIR *dir = opendir(dirPath);
            if(!dir) return nil;
            std::unordered_map<std::string, std::string> entries;
            while(struct dirent *entry = readdir(dir)) {
                if(!entry->d_name[0] ||
                   strcmp(entry->d_name, ".") == 0 ||
                   strcmp(entry->d_name, "..") == 0) {
                    continue;
                }
                NSString *name = [NSString stringWithUTF8String:entry->d_name];
                if(!name) continue;
                NSString *lower = name.lowercaseString;
                if(!lower || !lower.UTF8String) continue;
                entries.emplace(lower.UTF8String, entry->d_name);
            }
            closedir(dir);
            if(dirCache->size() >= kMaxCachedDirectories) {
                dirCache->clear();
            }
            auto inserted = dirCache->emplace(dirPath, std::move(entries));
            it = inserted.first;
        }
        auto entryIt = it->second.find(lowerUTF8);
        if(entryIt != it->second.end()) {
            actualName = entryIt->second;
        }
    }
    if(actualName.empty()) return nil;
    return [NSString stringWithUTF8String:actualName.c_str()];
}

NSString *LC32ResolveCaseInsensitivePath(NSString *path) {
    if(!path || path.length == 0) return nil;
    if(access(path.fileSystemRepresentation, F_OK) == 0) {
        return path;
    }
    NSString *parent = [path stringByDeletingLastPathComponent];
    NSString *last = [path lastPathComponent];
    if(!parent || parent.length == 0 || !last || last.length == 0 ||
       [parent isEqualToString:path]) {
        return nil;
    }
    NSString *resolvedParent = parent;
    if(access(parent.fileSystemRepresentation, F_OK) != 0) {
        resolvedParent = LC32ResolveCaseInsensitivePath(parent);
        if(!resolvedParent) return nil;
    }
    NSString *matched = LC32LookupCaseInsensitiveEntry(resolvedParent, last);
    if(!matched) return nil;
    return [resolvedParent stringByAppendingPathComponent:matched];
}

void LC32RegisterLegacyUnarchiverAliases(NSKeyedUnarchiver *unarchiver) {
    struct AliasEntry {
        NSString *legacyName;
        const char *targetClassName;
    };
    static const AliasEntry kAliases[] = {
        {@"UIDeviceRGBColor", "UIColor"},
        {@"UICachedDeviceRGBColor", "UIColor"},
        {@"UIDeviceWhiteColor", "UIColor"},
        {@"UIThreePartImageView", "UIImageView"},
    };
    for(const AliasEntry &entry : kAliases) {
        Class target = objc_lookUpClass(entry.targetClassName);
        if(!target) continue;
        if(unarchiver) {
            [unarchiver setClass:target forClassName:entry.legacyName];
        } else {
            [NSKeyedUnarchiver setClass:target forClassName:entry.legacyName];
        }
    }
}

Class LC32LookupLegacyUnarchiverAlias(NSString *codedName) {
    if(!codedName) return Nil;
    if([codedName isEqualToString:@"UIDeviceRGBColor"] ||
       [codedName isEqualToString:@"UICachedDeviceRGBColor"] ||
       [codedName isEqualToString:@"UIDeviceWhiteColor"]) {
        return objc_lookUpClass("UIColor");
    }
    if([codedName isEqualToString:@"UIThreePartImageView"]) {
        return objc_lookUpClass("UIImageView");
    }
    return Nil;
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
- (NSArray<NSURL *> *)lc32_contentsOfDirectoryAtURL:(NSURL *)url includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys options:(NSDirectoryEnumerationOptions)mask error:(NSError **)error;
- (BOOL)lc32_createDirectoryAtURL:(NSURL *)url withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes error:(NSError **)error;
- (BOOL)lc32_removeItemAtURL:(NSURL *)url error:(NSError **)error;
- (BOOL)lc32_copyItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL)lc32_moveItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL)lc32_linkItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error;
- (BOOL)lc32_replaceItemAtURL:(NSURL *)originalItemURL withItemAtURL:(NSURL *)newItemURL backupItemName:(NSString *)backupItemName options:(NSFileManagerItemReplacementOptions)options resultingItemURL:(NSURL **)resultingURL error:(NSError **)error;
- (NSDirectoryEnumerator<NSURL *> *)lc32_enumeratorAtURL:(NSURL *)url includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys options:(NSDirectoryEnumerationOptions)mask errorHandler:(BOOL (^)(NSURL *url, NSError *error))handler;
- (BOOL)lc32_setAttributes:(NSDictionary<NSFileAttributeKey, id> *)attributes ofItemAtPath:(NSString *)path error:(NSError **)error;
- (NSString *)lc32_destinationOfSymbolicLinkAtPath:(NSString *)path error:(NSError **)error;
- (BOOL)lc32_createSymbolicLinkAtPath:(NSString *)path withDestinationPath:(NSString *)destPath error:(NSError **)error;
- (NSData *)lc32_contentsAtPath:(NSString *)path;
- (NSArray<NSString *> *)lc32_subpathsAtPath:(NSString *)path;
- (NSArray<NSString *> *)lc32_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)error;
- (NSDirectoryEnumerator<NSString *> *)lc32_enumeratorAtPath:(NSString *)path;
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
    LC32RegisterHostSelectorHook(self, @selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:),
        {@selector(lc32_contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(createDirectoryAtURL:withIntermediateDirectories:attributes:error:),
        {@selector(lc32_createDirectoryAtURL:withIntermediateDirectories:attributes:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(removeItemAtURL:error:),
        {@selector(lc32_removeItemAtURL:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(copyItemAtURL:toURL:error:),
        {@selector(lc32_copyItemAtURL:toURL:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(moveItemAtURL:toURL:error:),
        {@selector(lc32_moveItemAtURL:toURL:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(linkItemAtURL:toURL:error:),
        {@selector(lc32_linkItemAtURL:toURL:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:),
        {@selector(lc32_replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:),
        {@selector(lc32_enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setAttributes:ofItemAtPath:error:),
        {@selector(lc32_setAttributes:ofItemAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(destinationOfSymbolicLinkAtPath:error:),
        {@selector(lc32_destinationOfSymbolicLinkAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(createSymbolicLinkAtPath:withDestinationPath:error:),
        {@selector(lc32_createSymbolicLinkAtPath:withDestinationPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(contentsAtPath:),
        {@selector(lc32_contentsAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(subpathsAtPath:),
        {@selector(lc32_subpathsAtPath:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(subpathsOfDirectoryAtPath:error:),
        {@selector(lc32_subpathsOfDirectoryAtPath:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(enumeratorAtPath:),
        {@selector(lc32_enumeratorAtPath:), nullptr});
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
    NSDictionary<NSFileAttributeKey, id> *attrs =
        ((NSDictionary<NSFileAttributeKey, id> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
            self, selector, LC32TranslateGuestFileManagerPath(path), error);
    return LC32ClampFileSystemAttributes(attrs);
}

- (NSArray<NSString *> *)lc32_contentsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(contentsOfDirectoryAtPath:error:);
    return ((NSArray<NSString *> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes error:(NSError **)error {
    const SEL selector = @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:);
    return ((BOOL (*)(id, SEL, NSString *, BOOL, NSDictionary<NSFileAttributeKey, id> *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), createIntermediates,
        LC32ClampFileProtectionAttributes(attributes), error);
}

- (BOOL)lc32_removeItemAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(removeItemAtPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createFileAtPath:(NSString *)path contents:(NSData *)data attributes:(NSDictionary<NSFileAttributeKey, id> *)attr {
    const SEL selector = @selector(createFileAtPath:contents:attributes:);
    return ((BOOL (*)(id, SEL, NSString *, NSData *, NSDictionary<NSFileAttributeKey, id> *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), data,
        LC32ClampFileProtectionAttributes(attr));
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

- (NSArray<NSURL *> *)lc32_contentsOfDirectoryAtURL:(NSURL *)url includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys options:(NSDirectoryEnumerationOptions)mask error:(NSError **)error {
    const SEL selector = @selector(contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:);
    return ((NSArray<NSURL *> *(*)(id, SEL, NSURL *, NSArray<NSURLResourceKey> *, NSDirectoryEnumerationOptions, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(url), keys, mask, error);
}

- (BOOL)lc32_createDirectoryAtURL:(NSURL *)url withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey, id> *)attributes error:(NSError **)error {
    const SEL selector = @selector(createDirectoryAtURL:withIntermediateDirectories:attributes:error:);
    return ((BOOL (*)(id, SEL, NSURL *, BOOL, NSDictionary<NSFileAttributeKey, id> *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(url), createIntermediates,
        LC32ClampFileProtectionAttributes(attributes), error);
}

- (BOOL)lc32_removeItemAtURL:(NSURL *)url error:(NSError **)error {
    const SEL selector = @selector(removeItemAtURL:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(url), error);
}

- (BOOL)lc32_copyItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    const SEL selector = @selector(copyItemAtURL:toURL:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSURL *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(srcURL),
        LC32TranslateGuestFileManagerURL(dstURL), error);
}

- (BOOL)lc32_moveItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    const SEL selector = @selector(moveItemAtURL:toURL:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSURL *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(srcURL),
        LC32TranslateGuestFileManagerURL(dstURL), error);
}

- (BOOL)lc32_linkItemAtURL:(NSURL *)srcURL toURL:(NSURL *)dstURL error:(NSError **)error {
    const SEL selector = @selector(linkItemAtURL:toURL:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSURL *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(srcURL),
        LC32TranslateGuestFileManagerURL(dstURL), error);
}

- (BOOL)lc32_replaceItemAtURL:(NSURL *)originalItemURL withItemAtURL:(NSURL *)newItemURL backupItemName:(NSString *)backupItemName options:(NSFileManagerItemReplacementOptions)options resultingItemURL:(NSURL **)resultingURL error:(NSError **)error {
    const SEL selector = @selector(replaceItemAtURL:withItemAtURL:backupItemName:options:resultingItemURL:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSURL *, NSString *, NSFileManagerItemReplacementOptions, NSURL **, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(originalItemURL),
        LC32TranslateGuestFileManagerURL(newItemURL), backupItemName, options, resultingURL, error);
}

- (NSDirectoryEnumerator<NSURL *> *)lc32_enumeratorAtURL:(NSURL *)url includingPropertiesForKeys:(NSArray<NSURLResourceKey> *)keys options:(NSDirectoryEnumerationOptions)mask errorHandler:(BOOL (^)(NSURL *url, NSError *error))handler {
    const SEL selector = @selector(enumeratorAtURL:includingPropertiesForKeys:options:errorHandler:);
    return ((NSDirectoryEnumerator<NSURL *> *(*)(id, SEL, NSURL *, NSArray<NSURLResourceKey> *, NSDirectoryEnumerationOptions, BOOL (^)(NSURL *, NSError *)))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerURL(url), keys, mask, handler);
}

- (BOOL)lc32_setAttributes:(NSDictionary<NSFileAttributeKey, id> *)attributes ofItemAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(setAttributes:ofItemAtPath:error:);
    return ((BOOL (*)(id, SEL, NSDictionary<NSFileAttributeKey, id> *, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32ClampFileProtectionAttributes(attributes),
        LC32TranslateGuestFileManagerPath(path), error);
}

- (NSString *)lc32_destinationOfSymbolicLinkAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(destinationOfSymbolicLinkAtPath:error:);
    return ((NSString *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (BOOL)lc32_createSymbolicLinkAtPath:(NSString *)path withDestinationPath:(NSString *)destPath error:(NSError **)error {
    const SEL selector = @selector(createSymbolicLinkAtPath:withDestinationPath:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path),
        LC32TranslateGuestFileManagerPath(destPath), error);
}

- (NSData *)lc32_contentsAtPath:(NSString *)path {
    const SEL selector = @selector(contentsAtPath:);
    return ((NSData *(*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (NSArray<NSString *> *)lc32_subpathsAtPath:(NSString *)path {
    const SEL selector = @selector(subpathsAtPath:);
    return ((NSArray<NSString *> *(*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

- (NSArray<NSString *> *)lc32_subpathsOfDirectoryAtPath:(NSString *)path error:(NSError **)error {
    const SEL selector = @selector(subpathsOfDirectoryAtPath:error:);
    return ((NSArray<NSString *> *(*)(id, SEL, NSString *, NSError **))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path), error);
}

- (NSDirectoryEnumerator<NSString *> *)lc32_enumeratorAtPath:(NSString *)path {
    const SEL selector = @selector(enumeratorAtPath:);
    return ((NSDirectoryEnumerator<NSString *> *(*)(id, SEL, NSString *))LC32NativeHostMethod(self, selector))(
        self, selector, LC32TranslateGuestFileManagerPath(path));
}

@end

@interface LC32OfflineURLProtocol : NSURLProtocol
@end

@implementation LC32OfflineURLProtocol

+ (void)load {
    [NSURLProtocol registerClass:self];
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if(!LC32IsOfflineModeEnabled()) return NO;
    NSURL *url = request.URL;
    if(!url) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if([scheme isEqualToString:@"file"] ||
       [scheme isEqualToString:@"data"] ||
       [scheme isEqualToString:@"about"]) {
        return NO;
    }
    NSString *host = url.host;
    if(host && LC32IsLoopbackHost(host)) {
        return NO;
    }
    return host.length > 0 ||
           [scheme isEqualToString:@"http"] ||
           [scheme isEqualToString:@"https"] ||
           [scheme isEqualToString:@"ws"] ||
           [scheme isEqualToString:@"wss"] ||
           [scheme isEqualToString:@"ftp"];
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSMutableDictionary *userInfo = [NSMutableDictionary dictionary];
    userInfo[NSLocalizedDescriptionKey] = @"Offline mode is enabled";
    if(self.request.URL) {
        userInfo[NSURLErrorFailingURLErrorKey] = self.request.URL;
    }
    NSError *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorNotConnectedToInternet
                                     userInfo:userInfo];
    [self.client URLProtocol:self didFailWithError:error];
}

- (void)stopLoading {
}

@end

@interface LC32TrustAllDelegateProxy : NSObject <NSURLSessionDelegate, NSURLSessionTaskDelegate, NSURLConnectionDelegate>
@property(nonatomic, retain) id target;
- (instancetype)initWithTarget:(id)target;
@end

@implementation LC32TrustAllDelegateProxy

- (instancetype)initWithTarget:(id)target {
    self = [super init];
    if(self) {
        _target = [target retain];
    }
    return self;
}

- (void)dealloc {
    [_target release];
    [super dealloc];
}

- (BOOL)respondsToSelector:(SEL)aSelector {
    if(aSelector == @selector(URLSession:didReceiveChallenge:completionHandler:) ||
       aSelector == @selector(URLSession:task:didReceiveChallenge:completionHandler:) ||
       aSelector == @selector(connection:canAuthenticateAgainstProtectionSpace:) ||
       aSelector == @selector(connection:willSendRequestForAuthenticationChallenge:) ||
       aSelector == @selector(connection:didReceiveAuthenticationChallenge:)) {
        return YES;
    }
    return [super respondsToSelector:aSelector] ||
           [_target respondsToSelector:aSelector];
}

- (id)forwardingTargetForSelector:(SEL)aSelector {
    if([_target respondsToSelector:aSelector]) {
        return _target;
    }
    return [super forwardingTargetForSelector:aSelector];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)aSelector {
    return [super methodSignatureForSelector:aSelector]
        ?: [_target methodSignatureForSelector:aSelector];
}

- (void)forwardInvocation:(NSInvocation *)anInvocation {
    if([_target respondsToSelector:anInvocation.selector]) {
        [anInvocation invokeWithTarget:_target];
    } else {
        [super forwardInvocation:anInvocation];
    }
}

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
       challenge.protectionSpace.serverTrust != NULL) {
        NSURLCredential *credential =
            [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        completionHandler(NSURLSessionAuthChallengeUseCredential, credential);
        return;
    }
    if([_target respondsToSelector:_cmd]) {
        [_target URLSession:session didReceiveChallenge:challenge completionHandler:completionHandler];
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential *))completionHandler {
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
       challenge.protectionSpace.serverTrust != NULL) {
        NSURLCredential *credential =
            [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        completionHandler(NSURLSessionAuthChallengeUseCredential, credential);
        return;
    }
    if([_target respondsToSelector:_cmd]) {
        [_target URLSession:session task:task didReceiveChallenge:challenge completionHandler:completionHandler];
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (BOOL)connection:(NSURLConnection *)connection
canAuthenticateAgainstProtectionSpace:(NSURLProtectionSpace *)protectionSpace {
    if([protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust]) {
        return YES;
    }
    if([_target respondsToSelector:_cmd]) {
        return [_target connection:connection canAuthenticateAgainstProtectionSpace:protectionSpace];
    }
    return NO;
}

- (void)connection:(NSURLConnection *)connection
willSendRequestForAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge {
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
       challenge.protectionSpace.serverTrust != NULL) {
        NSURLCredential *credential =
            [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        [challenge.sender useCredential:credential forAuthenticationChallenge:challenge];
        return;
    }
    if([_target respondsToSelector:_cmd]) {
        [_target connection:connection willSendRequestForAuthenticationChallenge:challenge];
        return;
    }
    [challenge.sender performDefaultHandlingForAuthenticationChallenge:challenge];
}

- (void)connection:(NSURLConnection *)connection
didReceiveAuthenticationChallenge:(NSURLAuthenticationChallenge *)challenge {
    if([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] &&
       challenge.protectionSpace.serverTrust != NULL) {
        NSURLCredential *credential =
            [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        [challenge.sender useCredential:credential forAuthenticationChallenge:challenge];
        return;
    }
    if([_target respondsToSelector:_cmd]) {
        [_target connection:connection didReceiveAuthenticationChallenge:challenge];
        return;
    }
    [challenge.sender performDefaultHandlingForAuthenticationChallenge:challenge];
}
#pragma clang diagnostic pop

@end

@interface NSURLSession (LC32TrustExpiredCerts)
+ (NSURLSession *)lc32_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                       delegate:(id<NSURLSessionDelegate>)delegate
                                  delegateQueue:(NSOperationQueue *)queue;
@end

@implementation NSURLSession (LC32TrustExpiredCerts)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self),
        @selector(sessionWithConfiguration:delegate:delegateQueue:),
        {@selector(lc32_sessionWithConfiguration:delegate:delegateQueue:), nullptr});
}

+ (NSURLSession *)lc32_sessionWithConfiguration:(NSURLSessionConfiguration *)configuration
                                       delegate:(id<NSURLSessionDelegate>)delegate
                                  delegateQueue:(NSOperationQueue *)queue {
    const SEL selector = @selector(sessionWithConfiguration:delegate:delegateQueue:);
    if(LC32TrustExpiredCertsEnabled()) {
        delegate = [[[LC32TrustAllDelegateProxy alloc] initWithTarget:delegate] autorelease];
    }
    return ((NSURLSession *(*)(id, SEL, NSURLSessionConfiguration *, id<NSURLSessionDelegate>, NSOperationQueue *))LC32NativeHostMethod(
        self, selector))(self, selector, configuration, delegate, queue);
}

@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface NSURLConnection (LC32TrustExpiredCerts)
- (instancetype)lc32_initWithRequest:(NSURLRequest *)request delegate:(id)delegate;
- (instancetype)lc32_initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)startImmediately;
@end

@implementation NSURLConnection (LC32TrustExpiredCerts)

+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(initWithRequest:delegate:),
        {@selector(lc32_initWithRequest:delegate:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(initWithRequest:delegate:startImmediately:),
        {@selector(lc32_initWithRequest:delegate:startImmediately:), nullptr});
}

- (instancetype)lc32_initWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    const SEL selector = @selector(initWithRequest:delegate:);
    if(LC32TrustExpiredCertsEnabled()) {
        delegate = [[[LC32TrustAllDelegateProxy alloc] initWithTarget:delegate] autorelease];
    }
    return ((id (*)(id, SEL, NSURLRequest *, id))LC32NativeHostMethod(
        self, selector))(self, selector, request, delegate);
}

- (instancetype)lc32_initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)startImmediately {
    const SEL selector = @selector(initWithRequest:delegate:startImmediately:);
    if(LC32TrustExpiredCertsEnabled()) {
        delegate = [[[LC32TrustAllDelegateProxy alloc] initWithTarget:delegate] autorelease];
    }
    return ((id (*)(id, SEL, NSURLRequest *, id, BOOL))LC32NativeHostMethod(
        self, selector))(self, selector, request, delegate, startImmediately);
}

@end
#pragma clang diagnostic pop

@interface NSBundle (LC32CaseInsensitiveResources)
- (NSString *)lc32_pathForResource:(NSString *)name ofType:(NSString *)ext;
- (NSString *)lc32_pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)subpath;
@end

@implementation NSBundle (LC32CaseInsensitiveResources)

+ (void)load {
    LC32RegisterHostSelectorHook(self, @selector(pathForResource:ofType:),
        {@selector(lc32_pathForResource:ofType:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(pathForResource:ofType:inDirectory:),
        {@selector(lc32_pathForResource:ofType:inDirectory:), nullptr});
}

- (NSString *)lc32_fallbackCaseInsensitiveResource:(NSString *)name
                                            ofType:(NSString *)ext
                                       inDirectory:(NSString *)subpath {
    if(!name || name.length == 0) return nil;
    NSString *resourcePath = self.resourcePath;
    if(!resourcePath || resourcePath.length == 0) return nil;
    NSString *filename = (ext && ext.length > 0)
        ? [name stringByAppendingPathExtension:ext]
        : name;
    NSString *base = (subpath && subpath.length > 0)
        ? [resourcePath stringByAppendingPathComponent:subpath]
        : resourcePath;
    NSString *candidate = [base stringByAppendingPathComponent:filename];
    return LC32ResolveCaseInsensitivePath(candidate);
}

- (NSString *)lc32_pathForResource:(NSString *)name ofType:(NSString *)ext {
    const SEL selector = @selector(pathForResource:ofType:);
    NSString *result = ((NSString *(*)(id, SEL, NSString *, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, name, ext);
    if(result) return result;
    return [self lc32_fallbackCaseInsensitiveResource:name ofType:ext inDirectory:nil];
}

- (NSString *)lc32_pathForResource:(NSString *)name ofType:(NSString *)ext inDirectory:(NSString *)subpath {
    const SEL selector = @selector(pathForResource:ofType:inDirectory:);
    NSString *result = ((NSString *(*)(id, SEL, NSString *, NSString *, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, name, ext, subpath);
    if(result) return result;
    return [self lc32_fallbackCaseInsensitiveResource:name ofType:ext inDirectory:subpath];
}

@end

@interface NSData (LC32LegacyFileHandling)
+ (instancetype)lc32_dataWithContentsOfFile:(NSString *)path;
- (BOOL)lc32_writeToFile:(NSString *)path options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr;
- (BOOL)lc32_writeToURL:(NSURL *)url options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr;
- (NSString *)lc32_legacyDescription;
@end

@implementation NSData (LC32LegacyFileHandling)

+ (void)load {
    LC32RegisterHostSelectorHook(object_getClass(self), @selector(dataWithContentsOfFile:),
        {@selector(lc32_dataWithContentsOfFile:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(writeToFile:options:error:),
        {@selector(lc32_writeToFile:options:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(writeToURL:options:error:),
        {@selector(lc32_writeToURL:options:error:), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(description),
        {@selector(lc32_legacyDescription), nullptr});
}

- (NSString *)lc32_legacyDescription {
    const char *env = getenv("LC32_LEGACY_DATA_DESCRIPTION");
    if(env && strcmp(env, "0") == 0) {
        const SEL selector = @selector(description);
        return ((NSString *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    }
    const NSUInteger length = self.length;
    if(length == 0) {
        return @"<>";
    }
    static const char kHexDigits[] = "0123456789abcdef";
    const uint8_t *bytes = static_cast<const uint8_t *>(self.bytes);
    if(!bytes) {
        return @"<>";
    }
    const NSUInteger numSpaces = (length - 1) / 4;
    const NSUInteger charCount = 2 + length * 2 + numSpaces;
    NSMutableString *result = [NSMutableString stringWithCapacity:charCount];
    [result appendString:@"<"];
    char chunk[10];
    NSUInteger offset = 0;
    while(offset < length) {
        NSUInteger pos = 0;
        if(offset != 0) {
            chunk[pos++] = ' ';
        }
        const NSUInteger groupEnd =
            (offset + 4 < length) ? (offset + 4) : length;
        while(offset < groupEnd) {
            const uint8_t byte = bytes[offset++];
            chunk[pos++] = kHexDigits[(byte >> 4) & 0x0f];
            chunk[pos++] = kHexDigits[byte & 0x0f];
        }
        chunk[pos] = '\0';
        CFStringAppendCString(
            (__bridge CFMutableStringRef)result, chunk, kCFStringEncodingASCII);
    }
    [result appendString:@">"];
    return result;
}

+ (instancetype)lc32_dataWithContentsOfFile:(NSString *)path {
    const SEL selector = @selector(dataWithContentsOfFile:);
    NSString *translated = LC32TranslateGuestFileManagerPath(path);
    NSData *result = ((NSData *(*)(id, SEL, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, translated);
    if(result || !translated || translated.length == 0) return result;
    NSString *fallback = LC32ResolveCaseInsensitivePath(translated);
    if(!fallback || [fallback isEqualToString:translated]) return nil;
    return ((NSData *(*)(id, SEL, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, fallback);
}

- (BOOL)lc32_writeToFile:(NSString *)path options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr {
    const SEL selector = @selector(writeToFile:options:error:);
    return ((BOOL (*)(id, SEL, NSString *, NSDataWritingOptions, NSError **))LC32NativeHostMethod(
        self, selector))(self, selector, LC32TranslateGuestFileManagerPath(path),
            LC32ClampDataWritingOptions(writeOptionsMask), errorPtr);
}

- (BOOL)lc32_writeToURL:(NSURL *)url options:(NSDataWritingOptions)writeOptionsMask error:(NSError **)errorPtr {
    const SEL selector = @selector(writeToURL:options:error:);
    return ((BOOL (*)(id, SEL, NSURL *, NSDataWritingOptions, NSError **))LC32NativeHostMethod(
        self, selector))(self, selector, LC32TranslateGuestFileManagerURL(url),
            LC32ClampDataWritingOptions(writeOptionsMask), errorPtr);
}

@end

@interface LC32CoreDataReadOnlyBundleFix : NSObject
@end

@implementation LC32CoreDataReadOnlyBundleFix

static id LC32CoreDataAddPersistentStoreHook(id self, SEL _cmd, NSString *storeType,
                                            NSString *configuration, NSURL *storeURL,
                                            NSDictionary *options, NSError **error) {
    NSURL *effectiveURL = LC32TranslateGuestFileManagerURL(storeURL);
    NSDictionary *effectiveOptions = options;
    if(effectiveURL && effectiveURL.isFileURL) {
        NSString *bundlePath = [NSBundle.mainBundle.bundlePath stringByStandardizingPath];
        NSString *storePath = [effectiveURL.path stringByStandardizingPath];
        if(bundlePath.length > 0 && storePath.length > 0) {
            NSString *prefix = [bundlePath hasSuffix:@"/"]
                ? bundlePath
                : [bundlePath stringByAppendingString:@"/"];
            if([storePath hasPrefix:prefix] || [storePath isEqualToString:bundlePath]) {
                NSMutableDictionary *mutableOptions = options
                    ? [[options mutableCopy] autorelease]
                    : [NSMutableDictionary dictionary];
                mutableOptions[@"NSReadOnlyPersistentStoreOption"] = @YES;
                NSMutableDictionary *pragmas =
                    [mutableOptions[@"NSSQLitePragmasOption"] isKindOfClass:[NSDictionary class]]
                        ? [[mutableOptions[@"NSSQLitePragmasOption"] mutableCopy] autorelease]
                        : [NSMutableDictionary dictionary];
                pragmas[@"journal_mode"] = @"DELETE";
                mutableOptions[@"NSSQLitePragmasOption"] = pragmas;
                effectiveOptions = mutableOptions;
            }
        }
    }
    const SEL nativeSelector =
        @selector(addPersistentStoreWithType:configuration:URL:options:error:);
    (void)_cmd;
    return ((id (*)(id, SEL, NSString *, NSString *, NSURL *, NSDictionary *, NSError **))
        LC32NativeHostMethod(self, nativeSelector))(
            self, nativeSelector, storeType, configuration,
            effectiveURL, effectiveOptions, error);
}

+ (BOOL)installHookIfLoaded {
    static BOOL installed = NO;
    if(installed) return YES;
    Class coordinatorClass = NSClassFromString(@"NSPersistentStoreCoordinator");
    if(!coordinatorClass) return NO;
    const SEL origSel =
        @selector(addPersistentStoreWithType:configuration:URL:options:error:);
    const SEL hookSel =
        @selector(lc32_addPersistentStoreWithType:configuration:URL:options:error:);
    Method origMethod = class_getInstanceMethod(coordinatorClass, origSel);
    if(!origMethod) return NO;
    if(!class_addMethod(coordinatorClass, hookSel,
            (IMP)LC32CoreDataAddPersistentStoreHook,
            method_getTypeEncoding(origMethod))) {
        return NO;
    }
    LC32RegisterHostSelectorHook(coordinatorClass, origSel, {hookSel, nullptr});
    installed = YES;
    return YES;
}

+ (void)load {
    if([self installHookIfLoaded]) return;
    __block id observer = nil;
    observer = [[NSNotificationCenter defaultCenter]
        addObserverForName:NSBundleDidLoadNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
                    (void)note;
                    if([LC32CoreDataReadOnlyBundleFix installHookIfLoaded] && observer) {
                        [[NSNotificationCenter defaultCenter] removeObserver:observer];
                        observer = nil;
                    }
                }];
}

@end

@interface NSURLSessionConfiguration (LC32ContainerIdentifier)
+ (NSURLSessionConfiguration *)lc32_defaultSessionConfiguration;
+ (NSURLSessionConfiguration *)lc32_ephemeralSessionConfiguration;
- (void)lc32_setSharedContainerIdentifier:(NSString *)identifier;
@end

@implementation NSURLSessionConfiguration (LC32ContainerIdentifier)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(defaultSessionConfiguration),
        {@selector(lc32_defaultSessionConfiguration), nullptr});
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(ephemeralSessionConfiguration),
        {@selector(lc32_ephemeralSessionConfiguration), nullptr});
    LC32RegisterHostSelectorHook(
        self, @selector(setSharedContainerIdentifier:),
        {@selector(lc32_setSharedContainerIdentifier:), nullptr});
}

+ (NSURLSessionConfiguration *)lc32_attachOfflineProtocol:(NSURLSessionConfiguration *)config {
    if(config && LC32IsOfflineModeEnabled()) {
        NSMutableArray<Class> *protocols = config.protocolClasses
            ? [[config.protocolClasses mutableCopy] autorelease]
            : [NSMutableArray array];
        if(![protocols containsObject:[LC32OfflineURLProtocol class]]) {
            [protocols insertObject:[LC32OfflineURLProtocol class] atIndex:0];
            config.protocolClasses = protocols;
        }
    }
    return config;
}

+ (NSURLSessionConfiguration *)lc32_defaultSessionConfiguration {
    const SEL selector = @selector(defaultSessionConfiguration);
    NSURLSessionConfiguration *config =
        ((NSURLSessionConfiguration *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    return [self lc32_attachOfflineProtocol:config];
}

+ (NSURLSessionConfiguration *)lc32_ephemeralSessionConfiguration {
    const SEL selector = @selector(ephemeralSessionConfiguration);
    NSURLSessionConfiguration *config =
        ((NSURLSessionConfiguration *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    return [self lc32_attachOfflineProtocol:config];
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

@interface NSKeyedUnarchiver (LC32TolerantMissingClasses)
- (instancetype)lc32_initForReadingFromData:(NSData *)data error:(NSError **)error;
+ (id)lc32_unarchiveObjectWithData:(NSData *)data;
+ (id)lc32_unarchiveObjectWithFile:(NSString *)path;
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
        LC32RegisterHostSelectorHook(
            self, @selector(initForReadingFromData:error:),
            {@selector(lc32_initForReadingFromData:error:), nullptr});
        LC32RegisterHostSelectorHook(
            object_getClass(self), @selector(unarchiveObjectWithData:),
            {@selector(lc32_unarchiveObjectWithData:), nullptr});
        LC32RegisterHostSelectorHook(
            object_getClass(self), @selector(unarchiveObjectWithFile:),
            {@selector(lc32_unarchiveObjectWithFile:), nullptr});
    });
}

- (instancetype)lc32_initForReadingFromData:(NSData *)data error:(NSError **)error {
    const SEL selector = @selector(initForReadingFromData:error:);
    NSKeyedUnarchiver *result =
        ((NSKeyedUnarchiver *(*)(id, SEL, NSData *, NSError **))LC32NativeHostMethod(
            self, selector))(self, selector, data, error);
    if(result) {
        if([result respondsToSelector:@selector(setRequiresSecureCoding:)]) {
            [result setRequiresSecureCoding:NO];
        }
        LC32RegisterLegacyUnarchiverAliases(result);
    }
    return result;
}

+ (id)lc32_unarchiveObjectWithData:(NSData *)data {
    LC32RegisterLegacyUnarchiverAliases(nil);
    const SEL selector = @selector(unarchiveObjectWithData:);
    return ((id (*)(id, SEL, NSData *))LC32NativeHostMethod(
        self, selector))(self, selector, data);
}

+ (id)lc32_unarchiveObjectWithFile:(NSString *)path {
    LC32RegisterLegacyUnarchiverAliases(nil);
    const SEL selector = @selector(unarchiveObjectWithFile:);
    NSString *translated = LC32TranslateGuestFileManagerPath(path);
    id result = ((id (*)(id, SEL, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, translated);
    if(result || !translated || translated.length == 0) return result;
    NSString *fallback = LC32ResolveCaseInsensitivePath(translated);
    if(!fallback || [fallback isEqualToString:translated]) return nil;
    return ((id (*)(id, SEL, NSString *))LC32NativeHostMethod(
        self, selector))(self, selector, fallback);
}

- (Class)lc32_classForClassName:(NSString *)codedName {
    Class mapped = [self lc32_classForClassName:codedName];
    if(mapped || !codedName || codedName.length == 0) return mapped;
    Class alias = LC32LookupLegacyUnarchiverAlias(codedName);
    if(alias) return alias;
    if([[self class] classForClassName:codedName]) return nil;
    if([NSKeyedUnarchiver classForClassName:codedName]) return nil;
    const char *utf8 = codedName.UTF8String;
    if(!utf8 || !utf8[0] || objc_lookUpClass(utf8)) return nil;
    if(!LC32ShouldSubstituteMissingArchivedClass(codedName)) return nil;
    LC32LogMissingArchivedClassOnce(codedName);
    return [LC32MissingArchivedObject class];
}

@end

@interface NSURL (LC32GuestDiskSpaceClamp)
- (BOOL)lc32_getResourceValue:(out id *)value forKey:(NSURLResourceKey)key error:(out NSError **)error;
- (NSDictionary<NSURLResourceKey, id> *)lc32_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error;
@end

@implementation NSURL (LC32GuestDiskSpaceClamp)

+ (void)load {
    LC32RegisterHostSelectorHook(
        self, @selector(getResourceValue:forKey:error:),
        {@selector(lc32_getResourceValue:forKey:error:), nullptr});
    LC32RegisterHostSelectorHook(
        self, @selector(resourceValuesForKeys:error:),
        {@selector(lc32_resourceValuesForKeys:error:), nullptr});
}

- (BOOL)lc32_getResourceValue:(out id *)value forKey:(NSURLResourceKey)key error:(out NSError **)error {
    const SEL selector = @selector(getResourceValue:forKey:error:);
    const BOOL ok = ((BOOL (*)(id, SEL, id *, NSURLResourceKey, NSError **))LC32NativeHostMethod(
        self, selector))(self, selector, value, key, error);
    if(ok && value && *value && [*value isKindOfClass:[NSNumber class]]) {
        if(LC32IsVolumeAvailableCapacityKey(key)) {
            const uint64_t cap = LC32MaxGuestDiskFreeBytes();
            const uint64_t raw = [*value unsignedLongLongValue];
            if(raw > cap) {
                *value = @(cap);
            }
        } else if(LC32IsVolumeTotalCapacityKey(key)) {
            constexpr uint64_t kMaxTotalBytes = 0x7fffffffULL;
            const uint64_t raw = [*value unsignedLongLongValue];
            if(raw > kMaxTotalBytes) {
                *value = @(kMaxTotalBytes);
            }
        }
    }
    return ok;
}

- (NSDictionary<NSURLResourceKey, id> *)lc32_resourceValuesForKeys:(NSArray<NSURLResourceKey> *)keys error:(NSError **)error {
    const SEL selector = @selector(resourceValuesForKeys:error:);
    NSDictionary<NSURLResourceKey, id> *values =
        ((NSDictionary<NSURLResourceKey, id> *(*)(id, SEL, NSArray<NSURLResourceKey> *, NSError **))LC32NativeHostMethod(
            self, selector))(self, selector, keys, error);
    if(!values || values.count == 0) return values;
    constexpr uint64_t kMaxTotalBytes = 0x7fffffffULL;
    const uint64_t freeCap = LC32MaxGuestDiskFreeBytes();
    NSMutableDictionary<NSURLResourceKey, id> *copy = nil;
    NSNumber *totalObj = values[NSURLVolumeTotalCapacityKey];
    uint64_t clampedTotal = 0;
    BOOL hasTotal = totalObj && [totalObj isKindOfClass:[NSNumber class]];
    if(hasTotal) {
        const uint64_t rawTotal = [totalObj unsignedLongLongValue];
        clampedTotal = rawTotal > kMaxTotalBytes ? kMaxTotalBytes : rawTotal;
        if(clampedTotal != rawTotal) {
            copy = [[values mutableCopy] autorelease];
            copy[NSURLVolumeTotalCapacityKey] = @(clampedTotal);
        }
    }
    for(NSURLResourceKey key in values) {
        if(!LC32IsVolumeAvailableCapacityKey(key)) continue;
        id obj = values[key];
        if(![obj isKindOfClass:[NSNumber class]]) continue;
        const uint64_t rawFree = [obj unsignedLongLongValue];
        uint64_t clampedFree = rawFree > freeCap ? freeCap : rawFree;
        if(hasTotal && clampedFree > clampedTotal) {
            clampedFree = clampedTotal;
        }
        if(clampedFree != rawFree) {
            if(!copy) copy = [[values mutableCopy] autorelease];
            copy[key] = @(clampedFree);
        }
    }
    return copy ? copy : values;
}

@end

@interface NSDate (LC32FakeDate)
+ (NSTimeInterval)lc32_timeIntervalSinceReferenceDate;
+ (instancetype)lc32_date;
@end

extern "C" int64_t LC32FakeDateOffsetSeconds(void);

@implementation NSDate (LC32FakeDate)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(timeIntervalSinceReferenceDate),
        {@selector(lc32_timeIntervalSinceReferenceDate), nullptr});
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(date),
        {@selector(lc32_date), nullptr});
}

+ (NSTimeInterval)lc32_timeIntervalSinceReferenceDate {
    const SEL selector = @selector(timeIntervalSinceReferenceDate);
    const NSTimeInterval native =
        ((NSTimeInterval (*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    const int64_t offset = LC32FakeDateOffsetSeconds();
    return offset != 0 ? native + static_cast<NSTimeInterval>(offset) : native;
}

+ (instancetype)lc32_date {
    const SEL selector = @selector(date);
    NSDate *native =
        ((NSDate *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    const int64_t offset = LC32FakeDateOffsetSeconds();
    if(offset != 0 && native) {
        return [native dateByAddingTimeInterval:static_cast<NSTimeInterval>(offset)];
    }
    return native;
}

@end

@interface LC32LocalUbiquitousKeyValueStore : NSObject {
    std::mutex _mutex;
    NSMutableDictionary<NSString *, id> *_store;
    NSString *_filePath;
    BOOL _dirty;
}
+ (instancetype)sharedStore;
@end

@implementation LC32LocalUbiquitousKeyValueStore

+ (instancetype)sharedStore {
    static LC32LocalUbiquitousKeyValueStore *sInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInstance = [[LC32LocalUbiquitousKeyValueStore alloc] init];
    });
    return sInstance;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        NSString *prefsDir = [LC32GuestHomeDirectory()
            stringByAppendingPathComponent:@"Library/Preferences"];
        _filePath = [[prefsDir
            stringByAppendingPathComponent:@".lc32_ubiquitous_kvstore.plist"] retain];
        _store = [[NSMutableDictionary alloc] init];
        NSData *data = [NSData dataWithContentsOfFile:_filePath];
        if(data.length > 0) {
            id parsed = [NSPropertyListSerialization
                propertyListWithData:data
                             options:NSPropertyListMutableContainersAndLeaves
                              format:NULL
                               error:NULL];
            if([parsed isKindOfClass:[NSMutableDictionary class]]) {
                [_store addEntriesFromDictionary:(NSDictionary *)parsed];
            }
        }
        _dirty = NO;
    }
    return self;
}

- (void)dealloc {
    [_store release];
    [_filePath release];
    [super dealloc];
}

- (BOOL)isKindOfClass:(Class)aClass {
    if([super isKindOfClass:aClass]) return YES;
    Class kvClass = [NSUbiquitousKeyValueStore class];
    return kvClass && aClass == kvClass;
}

- (id)objectForKey:(NSString *)aKey {
    if(!aKey) return nil;
    std::lock_guard<std::mutex> lock(_mutex);
    id value = _store[aKey];
    return [[value retain] autorelease];
}

- (void)setObject:(id)anObject forKey:(NSString *)aKey {
    if(!aKey) return;
    std::lock_guard<std::mutex> lock(_mutex);
    if(anObject) {
        id copied = [anObject conformsToProtocol:@protocol(NSCopying)]
            ? [[anObject copy] autorelease]
            : anObject;
        _store[aKey] = copied;
    } else {
        [_store removeObjectForKey:aKey];
    }
    _dirty = YES;
}

- (void)removeObjectForKey:(NSString *)aKey {
    if(!aKey) return;
    std::lock_guard<std::mutex> lock(_mutex);
    if(_store[aKey] != nil) {
        [_store removeObjectForKey:aKey];
        _dirty = YES;
    }
}

- (NSString *)stringForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

- (NSArray *)arrayForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    return [value isKindOfClass:[NSArray class]] ? value : nil;
}

- (NSDictionary<NSString *, id> *)dictionaryForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    return [value isKindOfClass:[NSDictionary class]] ? value : nil;
}

- (NSData *)dataForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    return [value isKindOfClass:[NSData class]] ? value : nil;
}

- (long long)longLongForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    if([value isKindOfClass:[NSNumber class]] ||
       [value isKindOfClass:[NSString class]]) {
        return [value longLongValue];
    }
    return 0;
}

- (double)doubleForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    if([value isKindOfClass:[NSNumber class]] ||
       [value isKindOfClass:[NSString class]]) {
        return [value doubleValue];
    }
    return 0.0;
}

- (BOOL)boolForKey:(NSString *)aKey {
    id value = [self objectForKey:aKey];
    if([value isKindOfClass:[NSNumber class]] ||
       [value isKindOfClass:[NSString class]]) {
        return [value boolValue];
    }
    return NO;
}

- (void)setString:(NSString *)aString forKey:(NSString *)aKey {
    [self setObject:aString forKey:aKey];
}

- (void)setArray:(NSArray *)anArray forKey:(NSString *)aKey {
    [self setObject:anArray forKey:aKey];
}

- (void)setDictionary:(NSDictionary<NSString *, id> *)aDictionary forKey:(NSString *)aKey {
    [self setObject:aDictionary forKey:aKey];
}

- (void)setData:(NSData *)aData forKey:(NSString *)aKey {
    [self setObject:aData forKey:aKey];
}

- (void)setLongLong:(long long)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (void)setDouble:(double)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (void)setBool:(BOOL)value forKey:(NSString *)aKey {
    [self setObject:@(value) forKey:aKey];
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    std::lock_guard<std::mutex> lock(_mutex);
    return [[_store copy] autorelease];
}

- (BOOL)synchronize {
    NSDictionary<NSString *, id> *snapshot = nil;
    NSString *path = nil;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        if(!_dirty) return YES;
        snapshot = [_store copy];
        path = [_filePath retain];
        _dirty = NO;
    }
    BOOL ok = NO;
    @autoreleasepool {
        NSString *dir = [path stringByDeletingLastPathComponent];
        [[NSFileManager defaultManager]
            createDirectoryAtPath:dir
            withIntermediateDirectories:YES
            attributes:nil
            error:nil];
        NSError *error = nil;
        NSData *data = [NSPropertyListSerialization
            dataWithPropertyList:snapshot
                          format:NSPropertyListBinaryFormat_v1_0
                         options:0
                           error:&error];
        if(data && !error) {
            ok = [data writeToFile:path options:NSDataWritingAtomic error:nil];
        }
    }
    [snapshot release];
    [path release];
    if(!ok) {
        std::lock_guard<std::mutex> lock(_mutex);
        _dirty = YES;
    }
    return ok;
}

@end

@interface NSUbiquitousKeyValueStore (LC32OfflineKVStore)
+ (NSUbiquitousKeyValueStore *)lc32_defaultStore;
@end

@implementation NSUbiquitousKeyValueStore (LC32OfflineKVStore)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(defaultStore),
        {@selector(lc32_defaultStore), nullptr});
}

+ (NSUbiquitousKeyValueStore *)lc32_defaultStore {
    const char *env = getenv("LC32_USE_HOST_ICLOUD_KV");
    if(env && strcmp(env, "1") == 0) {
        const SEL selector = @selector(defaultStore);
        return ((NSUbiquitousKeyValueStore *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    }
    return (NSUbiquitousKeyValueStore *)[LC32LocalUbiquitousKeyValueStore sharedStore];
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
