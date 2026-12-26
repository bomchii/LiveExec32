#import <Foundation/Foundation.h>
#import <CoreTelephony/CTCarrier.h>
#import <objc/runtime.h>

/*
 * Modern iOS redacts CTCarrier properties to "--" / "65535". Provide
 * non-redacted fallbacks when the host returns those placeholder values.
 * Compiled under MRC.
 */

typedef NSString *(*LC32CarrierStringIMP)(id, SEL);

static LC32CarrierStringIMP LC32OrigCarrierName;
static LC32CarrierStringIMP LC32OrigMobileCountryCode;
static LC32CarrierStringIMP LC32OrigMobileNetworkCode;
static LC32CarrierStringIMP LC32OrigISOCountryCode;

static BOOL LC32CarrierValueIsRedacted(NSString *value) {
    return !value || value.length == 0 ||
        [value isEqualToString:@"--"] ||
        [value isEqualToString:@"65535"];
}

static NSString *LC32CarrierNameHook(id self, SEL _cmd) {
    NSString *value = LC32OrigCarrierName ? LC32OrigCarrierName(self, _cmd) : nil;
    return LC32CarrierValueIsRedacted(value) ? @"Carrier" : value;
}

static NSString *LC32MobileCountryCodeHook(id self, SEL _cmd) {
    NSString *value = LC32OrigMobileCountryCode
        ? LC32OrigMobileCountryCode(self, _cmd) : nil;
    return LC32CarrierValueIsRedacted(value) ? @"310" : value;
}

static NSString *LC32MobileNetworkCodeHook(id self, SEL _cmd) {
    NSString *value = LC32OrigMobileNetworkCode
        ? LC32OrigMobileNetworkCode(self, _cmd) : nil;
    return LC32CarrierValueIsRedacted(value) ? @"410" : value;
}

static NSString *LC32ISOCountryCodeHook(id self, SEL _cmd) {
    NSString *value = LC32OrigISOCountryCode
        ? LC32OrigISOCountryCode(self, _cmd) : nil;
    return LC32CarrierValueIsRedacted(value) ? @"us" : value;
}

static void LC32SwizzleCarrierGetter(Class cls, SEL sel, IMP replacement,
                                     LC32CarrierStringIMP *origOut) {
    Method method = class_getInstanceMethod(cls, sel);
    if(method) {
        if(origOut) {
            *origOut = (LC32CarrierStringIMP)method_getImplementation(method);
        }
        method_setImplementation(method, replacement);
    } else {
        class_addMethod(cls, sel, replacement, "@@:");
    }
}

@implementation CTCarrier (LC32Compat)

+ (void)load {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LC32SwizzleCarrierGetter(self, @selector(carrierName),
            (IMP)LC32CarrierNameHook, &LC32OrigCarrierName);
        LC32SwizzleCarrierGetter(self, @selector(mobileCountryCode),
            (IMP)LC32MobileCountryCodeHook, &LC32OrigMobileCountryCode);
        LC32SwizzleCarrierGetter(self, @selector(mobileNetworkCode),
            (IMP)LC32MobileNetworkCodeHook, &LC32OrigMobileNetworkCode);
        LC32SwizzleCarrierGetter(self, @selector(isoCountryCode),
            (IMP)LC32ISOCountryCodeHook, &LC32OrigISOCountryCode);
    });
}

@end
