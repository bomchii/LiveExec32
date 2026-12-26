@import Foundation;
#import <objc/runtime.h>
#import "../LC32/LiveExec32Shared.h"
#import "../LC32/host_selector_hooks.h"

#include <cstdlib>
#include <cstring>

namespace {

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

BOOL LC32IsScriptSubtag(NSString *subtag) {
    if(subtag.length != 4) return NO;
    for(NSUInteger i = 0; i < subtag.length; ++i) {
        const unichar c = [subtag characterAtIndex:i];
        if(!((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z'))) {
            return NO;
        }
    }
    return YES;
}

BOOL LC32IsRegionSubtag(NSString *subtag) {
    if(subtag.length == 2) {
        const unichar c0 = [subtag characterAtIndex:0];
        const unichar c1 = [subtag characterAtIndex:1];
        return ((c0 >= 'A' && c0 <= 'Z') || (c0 >= 'a' && c0 <= 'z')) &&
               ((c1 >= 'A' && c1 <= 'Z') || (c1 >= 'a' && c1 <= 'z'));
    }
    if(subtag.length == 3) {
        for(NSUInteger i = 0; i < 3; ++i) {
            const unichar c = [subtag characterAtIndex:i];
            if(c < '0' || c > '9') return NO;
        }
        return YES;
    }
    return NO;
}

NSString *LC32StripRegionSuffix(NSString *identifier) {
    if(!identifier || identifier.length == 0) return identifier;
    NSString *separator = [identifier containsString:@"-"] ? @"-" :
        ([identifier containsString:@"_"] ? @"_" : nil);
    if(!separator) return identifier;

    NSArray<NSString *> *parts = [identifier componentsSeparatedByString:separator];
    if(parts.count == 2 && LC32IsRegionSubtag(parts[1])) {
        return parts[0];
    }
    if(parts.count >= 3 && LC32IsScriptSubtag(parts[1]) &&
       LC32IsRegionSubtag(parts[2])) {
        return [NSString stringWithFormat:@"%@%@%@",
            parts[0], separator, parts[1]];
    }
    if(parts.count >= 3 && LC32IsRegionSubtag(parts[1])) {
        return parts[0];
    }
    return identifier;
}

NSArray<NSString *> *LC32NormalizePreferredLanguagesForLegacySDK(
        NSArray<NSString *> *languages) {
    if(!languages || languages.count == 0) return languages;
    const uint32_t sdkVersion = LC32GetGuestExecutableSDKVersion();
    if(sdkVersion == 0 || sdkVersion >= 0x00090000) {
        return languages;
    }

    NSMutableArray<NSString *> *normalized =
        [NSMutableArray arrayWithCapacity:languages.count];
    for(NSString *language in languages) {
        NSString *stripped = LC32StripRegionSuffix(language);
        if(stripped.length > 0 && ![normalized containsObject:stripped]) {
            [normalized addObject:stripped];
        }
    }
    return normalized.count > 0 ? normalized : languages;
}

} // namespace

@interface NSLocale (LC32LegacyPreferredLanguages)
+ (NSArray<NSString *> *)lc32_guestPreferredLanguages;
@end

@implementation NSLocale (LC32LegacyPreferredLanguages)

+ (void)load {
    LC32RegisterHostSelectorHook(
        object_getClass(self), @selector(preferredLanguages),
        {@selector(lc32_guestPreferredLanguages), nullptr});
}

+ (NSArray<NSString *> *)lc32_guestPreferredLanguages {
    NSArray<NSString *> *overrideLanguages = LC32GetSpoofedPreferredLanguages();
    if(overrideLanguages) {
        return LC32NormalizePreferredLanguagesForLegacySDK(overrideLanguages);
    }
    const SEL selector = @selector(preferredLanguages);
    NSArray<NSString *> *nativeLanguages =
        ((NSArray<NSString *> *(*)(id, SEL))LC32NativeHostMethod(
            self, selector))(self, selector);
    return LC32NormalizePreferredLanguagesForLegacySDK(nativeLanguages);
}

@end
