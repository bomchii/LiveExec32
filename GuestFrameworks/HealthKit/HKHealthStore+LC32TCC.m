// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stub for HKHealthStore.
 * Reports unavailable/denied without touching the host HealthKit daemon.
 * Compiled under MRC.
 */

enum {
    LC32HKAuthorizationStatusSharingDenied = 1,
};

static NSError *LC32HealthKitDeniedError(void) {
    return [NSError errorWithDomain:@"com.apple.healthkit"
                               code:4 /* HKErrorAuthorizationDenied */
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Health data access is unavailable"
    }];
}

@interface HKHealthStore : NSObject

+ (BOOL)isHealthDataAvailable;
+ (BOOL)isHealthDataSupportsCategorySamples;

- (NSInteger)authorizationStatusForType:(id)type;
- (void)requestAuthorizationToShareTypes:(NSSet *)typesToShare
                               readTypes:(NSSet *)typesToRead
                              completion:(void (^)(BOOL success, NSError *error))completion;
- (void)getRequestStatusForAuthorizationToShareTypes:(NSSet *)typesToShare
                                           readTypes:(NSSet *)typesToRead
                                          completion:(void (^)(NSInteger requestStatus, NSError *error))completion;
- (void)saveObject:(id)object
    withCompletion:(void (^)(BOOL success, NSError *error))completion;
- (void)saveObjects:(NSArray *)objects
     withCompletion:(void (^)(BOOL success, NSError *error))completion;
- (void)deleteObject:(id)object
      withCompletion:(void (^)(BOOL success, NSError *error))completion;
- (void)executeQuery:(id)query;
- (void)stopQuery:(id)query;

@end

@implementation HKHealthStore

+ (BOOL)isHealthDataAvailable {
    return NO;
}

+ (BOOL)isHealthDataSupportsCategorySamples {
    return NO;
}

- (NSInteger)authorizationStatusForType:(id)type {
    (void)type;
    return LC32HKAuthorizationStatusSharingDenied;
}

- (void)requestAuthorizationToShareTypes:(NSSet *)typesToShare
                               readTypes:(NSSet *)typesToRead
                              completion:(void (^)(BOOL success, NSError *error))completion {
    (void)typesToShare;
    (void)typesToRead;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32HealthKitDeniedError());
        [copied release];
    });
}

- (void)getRequestStatusForAuthorizationToShareTypes:(NSSet *)typesToShare
                                           readTypes:(NSSet *)typesToRead
                                          completion:(void (^)(NSInteger requestStatus, NSError *error))completion {
    (void)typesToShare;
    (void)typesToRead;
    if(!completion) return;
    void (^copied)(NSInteger, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(0, LC32HealthKitDeniedError());
        [copied release];
    });
}

- (void)saveObject:(id)object
    withCompletion:(void (^)(BOOL success, NSError *error))completion {
    (void)object;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32HealthKitDeniedError());
        [copied release];
    });
}

- (void)saveObjects:(NSArray *)objects
     withCompletion:(void (^)(BOOL success, NSError *error))completion {
    (void)objects;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32HealthKitDeniedError());
        [copied release];
    });
}

- (void)deleteObject:(id)object
      withCompletion:(void (^)(BOOL success, NSError *error))completion {
    (void)object;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32HealthKitDeniedError());
        [copied release];
    });
}

- (void)executeQuery:(id)query {
    (void)query;
}

- (void)stopQuery:(id)query {
    (void)query;
}

@end
