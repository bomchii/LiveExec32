@import Foundation;
#import "../LC32/host_selector_hooks.h"

namespace {

NSString *LC32StripEmbeddedNullCharacters(NSString *string) {
    if(!string) return nil;
    const NSUInteger length = string.length;
    if(length == 0) return string;

    NSUInteger firstNull = NSNotFound;
    for(NSUInteger i = 0; i < length; ++i) {
        if([string characterAtIndex:i] == 0) {
            firstNull = i;
            break;
        }
    }
    if(firstNull == NSNotFound) return string;
    return [string substringToIndex:firstNull];
}

} // namespace

@interface NSString (LC32LegacyResourcePath)
- (NSString *)lc32_stringByAppendingPathComponent:(NSString *)str;
@end

@implementation NSString (LC32LegacyResourcePath)

+ (void)load {
    LC32RegisterHostSelectorHook(
        self, @selector(stringByAppendingPathComponent:),
        {@selector(lc32_stringByAppendingPathComponent:), nullptr});
}

- (NSString *)lc32_stringByAppendingPathComponent:(NSString *)str {
    const SEL selector = @selector(stringByAppendingPathComponent:);
    NSString *sanitizedSelf = LC32StripEmbeddedNullCharacters(self);
    NSString *sanitizedArg = LC32StripEmbeddedNullCharacters(str);
    return ((NSString *(*)(id, SEL, NSString *))LC32NativeHostMethod(
        sanitizedSelf, selector))(sanitizedSelf, selector, sanitizedArg);
}

@end
