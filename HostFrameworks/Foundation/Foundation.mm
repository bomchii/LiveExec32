@import Foundation;
#import <objc/runtime.h>
#import "bridge.h"
#import "MachPort.h"
#include "filesystem.h"
#include "../../GuestFrameworks/Foundation/LC32FoundationBridge.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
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

} // namespace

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
