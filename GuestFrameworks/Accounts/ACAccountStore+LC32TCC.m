// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stub for ACAccountStore.
 * Reports empty accounts and denied access without touching host Accounts.
 * Compiled under MRC.
 */

static NSError *LC32AccountsDeniedError(void) {
    return [NSError errorWithDomain:@"com.apple.accounts"
                               code:6 /* ACErrorPermissionDenied */
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Account access is denied"
    }];
}

@interface ACAccountStore : NSObject

@property(nonatomic, readonly) NSArray *accounts;

- (id)accountWithIdentifier:(NSString *)identifier;
- (id)accountTypeWithAccountTypeIdentifier:(NSString *)typeIdentifier;
- (NSArray *)accountsWithAccountType:(id)accountType;
- (void)requestAccessToAccountsWithType:(id)accountType
                                options:(NSDictionary *)options
                             completion:(void (^)(BOOL granted, NSError *error))completion;
- (void)requestAccessToAccountsWithType:(id)accountType
                  withCompletionHandler:(void (^)(BOOL granted, NSError *error))handler;
- (void)saveAccount:(id)account
withCompletionHandler:(void (^)(BOOL success, NSError *error))completionHandler;
- (void)renewCredentialsForAccount:(id)account
                        completion:(void (^)(NSInteger renewResult, NSError *error))completionHandler;
- (void)removeAccount:(id)account
withCompletionHandler:(void (^)(BOOL success, NSError *error))completionHandler;

@end

@implementation ACAccountStore

- (NSArray *)accounts {
    return @[];
}

- (id)accountWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return nil;
}

- (id)accountTypeWithAccountTypeIdentifier:(NSString *)typeIdentifier {
    (void)typeIdentifier;
    return nil;
}

- (NSArray *)accountsWithAccountType:(id)accountType {
    (void)accountType;
    return @[];
}

- (void)requestAccessToAccountsWithType:(id)accountType
                                options:(NSDictionary *)options
                             completion:(void (^)(BOOL granted, NSError *error))completion {
    (void)accountType;
    (void)options;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32AccountsDeniedError());
        [copied release];
    });
}

- (void)requestAccessToAccountsWithType:(id)accountType
                  withCompletionHandler:(void (^)(BOOL granted, NSError *error))handler {
    [self requestAccessToAccountsWithType:accountType
                                  options:nil
                               completion:handler];
}

- (void)saveAccount:(id)account
withCompletionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    (void)account;
    if(!completionHandler) return;
    void (^copied)(BOOL, NSError *) = [completionHandler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32AccountsDeniedError());
        [copied release];
    });
}

- (void)renewCredentialsForAccount:(id)account
                        completion:(void (^)(NSInteger renewResult, NSError *error))completionHandler {
    (void)account;
    if(!completionHandler) return;
    void (^copied)(NSInteger, NSError *) = [completionHandler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(2 /* ACAccountCredentialRenewResultFailed */,
               LC32AccountsDeniedError());
        [copied release];
    });
}

- (void)removeAccount:(id)account
withCompletionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    (void)account;
    if(!completionHandler) return;
    void (^copied)(BOOL, NSError *) = [completionHandler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32AccountsDeniedError());
        [copied release];
    });
}

@end
