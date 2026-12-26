// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stub for INPreferences.
 * Reports Denied Siri authorization without touching host Intents/Siri.
 * Compiled under MRC.
 */

enum {
    LC32INSiriAuthorizationStatusDenied = 2,
};

@interface INPreferences : NSObject

+ (NSInteger)siriAuthorizationStatus;
+ (void)requestSiriAuthorization:(void (^)(NSInteger status))handler;
+ (NSString *)siriLanguageCode;

@end

@implementation INPreferences

+ (NSInteger)siriAuthorizationStatus {
    return LC32INSiriAuthorizationStatusDenied;
}

+ (void)requestSiriAuthorization:(void (^)(NSInteger status))handler {
    if(!handler) return;
    void (^copied)(NSInteger) = [handler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32INSiriAuthorizationStatusDenied);
        [copied release];
    });
}

+ (NSString *)siriLanguageCode {
    return nil;
}

@end
