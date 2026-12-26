#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stub for CNContactStore.
 * Reports denied authorization and returns empty results without touching
 * the host Contacts daemon or triggering TCC aborts.
 * Compiled under MRC.
 */

enum {
    LC32CNAuthorizationStatusDenied = 2,
    LC32CNErrorAuthorizationDenied = 100,
};

static NSError *LC32ContactsDeniedError(void) {
    return [NSError errorWithDomain:@"CNErrorDomain"
                               code:LC32CNErrorAuthorizationDenied
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Access to contacts is denied"
    }];
}

@interface CNContactStore : NSObject

+ (NSInteger)authorizationStatusForEntityType:(NSInteger)entityType;

- (void)requestAccessForEntityType:(NSInteger)entityType
                 completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler;
- (BOOL)requestAccessForEntityType:(NSInteger)entityType;
- (NSArray *)unifiedContactsMatchingPredicate:(id)predicate
                                  keysToFetch:(NSArray *)keys
                                        error:(NSError **)error;
- (id)unifiedContactWithIdentifier:(NSString *)identifier
                       keysToFetch:(NSArray *)keys
                             error:(NSError **)error;
- (id)unifiedMeContactWithKeysToFetch:(NSArray *)keys
                                error:(NSError **)error;
- (BOOL)enumerateContactsWithFetchRequest:(id)fetchRequest
                                    error:(NSError **)error
                               usingBlock:(void (^)(id contact, BOOL *stop))block;
- (NSArray *)groupsMatchingPredicate:(id)predicate
                               error:(NSError **)error;
- (NSArray *)containersMatchingPredicate:(id)predicate
                                   error:(NSError **)error;
- (NSString *)defaultContainerIdentifier;
- (BOOL)executeSaveRequest:(id)saveRequest
                     error:(NSError **)error;
- (NSArray *)contactIdentifiersForFetchRequest:(id)fetchRequest
                                         error:(NSError **)error;
- (NSNumber *)unifiedContactCountWithError:(NSError **)error;

@end

@implementation CNContactStore

+ (NSInteger)authorizationStatusForEntityType:(NSInteger)entityType {
    (void)entityType;
    return LC32CNAuthorizationStatusDenied;
}

- (void)requestAccessForEntityType:(NSInteger)entityType
                 completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    (void)entityType;
    if(!completionHandler) return;
    void (^copied)(BOOL, NSError *) = Block_copy(completionHandler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32ContactsDeniedError());
        Block_release(copied);
    });
}

- (BOOL)requestAccessForEntityType:(NSInteger)entityType {
    (void)entityType;
    return NO;
}

- (NSArray *)unifiedContactsMatchingPredicate:(id)predicate
                                  keysToFetch:(NSArray *)keys
                                        error:(NSError **)error {
    (void)predicate;
    (void)keys;
    if(error) *error = LC32ContactsDeniedError();
    return @[];
}

- (id)unifiedContactWithIdentifier:(NSString *)identifier
                       keysToFetch:(NSArray *)keys
                             error:(NSError **)error {
    (void)identifier;
    (void)keys;
    if(error) *error = LC32ContactsDeniedError();
    return nil;
}

- (id)unifiedMeContactWithKeysToFetch:(NSArray *)keys
                                error:(NSError **)error {
    (void)keys;
    if(error) *error = LC32ContactsDeniedError();
    return nil;
}

- (BOOL)enumerateContactsWithFetchRequest:(id)fetchRequest
                                    error:(NSError **)error
                               usingBlock:(void (^)(id contact, BOOL *stop))block {
    (void)fetchRequest;
    (void)block;
    if(error) *error = LC32ContactsDeniedError();
    return NO;
}

- (NSArray *)groupsMatchingPredicate:(id)predicate
                               error:(NSError **)error {
    (void)predicate;
    if(error) *error = LC32ContactsDeniedError();
    return @[];
}

- (NSArray *)containersMatchingPredicate:(id)predicate
                                   error:(NSError **)error {
    (void)predicate;
    if(error) *error = LC32ContactsDeniedError();
    return @[];
}

- (NSString *)defaultContainerIdentifier {
    return nil;
}

- (BOOL)executeSaveRequest:(id)saveRequest
                     error:(NSError **)error {
    (void)saveRequest;
    if(error) *error = LC32ContactsDeniedError();
    return NO;
}

- (NSArray *)contactIdentifiersForFetchRequest:(id)fetchRequest
                                         error:(NSError **)error {
    (void)fetchRequest;
    if(error) *error = LC32ContactsDeniedError();
    return @[];
}

- (NSNumber *)unifiedContactCountWithError:(NSError **)error {
    if(error) *error = LC32ContactsDeniedError();
    return nil;
}

@end
