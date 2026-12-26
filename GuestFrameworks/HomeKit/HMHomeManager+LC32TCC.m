// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stub for HMHomeManager.
 * Reports empty homes and zero/denied state without touching the host
 * HomeKit daemon. Compiled under MRC.
 */

@interface HMHomeManager : NSObject {
@private
    id _delegate;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly) id primaryHome;
@property(nonatomic, readonly, copy) NSArray *homes;
@property(nonatomic, readonly) NSUInteger authorizationStatus;

- (void)addHomeWithName:(NSString *)homeName
      completionHandler:(void (^)(id home, NSError *error))completion;
- (void)removeHome:(id)home
 completionHandler:(void (^)(NSError *error))completion;
- (void)updatePrimaryHome:(id)home
        completionHandler:(void (^)(NSError *error))completion;

@end

static NSError *LC32HomeKitDeniedError(void) {
    return [NSError errorWithDomain:@"HMErrorDomain"
                               code:47 /* HMErrorCodeHomeAccessNotAuthorized */
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Home data access is denied"
    }];
}

@implementation HMHomeManager

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}

- (id)primaryHome {
    return nil;
}

- (NSArray *)homes {
    return @[];
}

- (NSUInteger)authorizationStatus {
    return 0;
}

- (void)addHomeWithName:(NSString *)homeName
      completionHandler:(void (^)(id home, NSError *error))completion {
    (void)homeName;
    if(!completion) return;
    void (^copied)(id, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32HomeKitDeniedError());
        [copied release];
    });
}

- (void)removeHome:(id)home
 completionHandler:(void (^)(NSError *error))completion {
    (void)home;
    if(!completion) return;
    void (^copied)(NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32HomeKitDeniedError());
        [copied release];
    });
}

- (void)updatePrimaryHome:(id)home
        completionHandler:(void (^)(NSError *error))completion {
    (void)home;
    if(!completion) return;
    void (^copied)(NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32HomeKitDeniedError());
        [copied release];
    });
}

@end
