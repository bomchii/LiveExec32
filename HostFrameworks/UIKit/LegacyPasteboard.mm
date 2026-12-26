#import <UIKit/UIKit.h>
#import "../LC32/host_selector_hooks.h"
#include <cstdlib>
#include <cstring>

// Named pasteboard isolation (pasteboardWithName:create: and
// removePasteboardWithName:) is already implemented in LegacyNibClasses.mm.
// This file provides an additive, opt-in in-memory general pasteboard cache
// (LC32_ISOLATE_GENERAL_PASTEBOARD=1) so legacy games querying generalPasteboard
// strings never trigger repeated iOS 16+ system paste permission banners.

namespace {

NSString *sCachedGeneralString = nil;
dispatch_queue_t GeneralPasteboardQueue(void) {
    static dispatch_queue_t sQueue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sQueue = dispatch_queue_create("lc32.pasteboard.cache", DISPATCH_QUEUE_SERIAL);
    });
    return sQueue;
}

bool ShouldIsolateGeneralPasteboard(void) {
    static bool enabled = false;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("LC32_ISOLATE_GENERAL_PASTEBOARD");
        enabled = (env && strcmp(env, "1") == 0);
    });
    return enabled;
}

} // namespace

@interface UIPasteboard (LC32GeneralPasteboardCache)
- (NSString *)lc32_cachedGeneralString;
- (void)lc32_setCachedGeneralString:(NSString *)string;
@end

@implementation UIPasteboard (LC32GeneralPasteboardCache)

+ (void)load {
    if (!ShouldIsolateGeneralPasteboard()) return;
    LC32RegisterHostSelectorHook(self, @selector(string),
        {@selector(lc32_cachedGeneralString), nullptr});
    LC32RegisterHostSelectorHook(self, @selector(setString:),
        {@selector(lc32_setCachedGeneralString:), nullptr});
}

- (NSString *)lc32_cachedGeneralString {
    if (ShouldIsolateGeneralPasteboard() && self == UIPasteboard.generalPasteboard) {
        __block NSString *value = nil;
        dispatch_sync(GeneralPasteboardQueue(), ^{
            value = [sCachedGeneralString copy];
        });
        return value;
    }
    const SEL original = @selector(string);
    using Getter = NSString *(*)(id, SEL);
    return ((Getter)LC32NativeHostMethod(self, original))(self, original);
}

- (void)lc32_setCachedGeneralString:(NSString *)string {
    if (ShouldIsolateGeneralPasteboard() && self == UIPasteboard.generalPasteboard) {
        NSString *copied = [string copy];
        dispatch_sync(GeneralPasteboardQueue(), ^{
            sCachedGeneralString = copied;
        });
        return;
    }
    const SEL original = @selector(setString:);
    using Setter = void (*)(id, SEL, NSString *);
    ((Setter)LC32NativeHostMethod(self, original))(self, original, string);
}

@end
