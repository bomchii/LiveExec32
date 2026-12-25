#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <mutex>

#import "../LC32/host_selector_hooks.h"

namespace {

constexpr NSInteger kLC32CKAccountStatusNoAccount = 3;
constexpr NSInteger kLC32CKApplicationPermissionStatusDenied = 2;
constexpr NSInteger kLC32CKErrorNotAuthenticated = 9;

NSError *LC32CloudKitNotAuthenticatedError(void) {
    return [NSError errorWithDomain:@"CKErrorDomain"
                               code:kLC32CKErrorNotAuthenticated
                           userInfo:nil];
}

id LC32CloudKitReadBlockProperty(id object, SEL getter) {
    if(!object || !getter || ![object respondsToSelector:getter]) {
        return nil;
    }
    using BlockGetter = id (*)(id, SEL);
    return ((BlockGetter)objc_msgSend)(object, getter);
}

void LC32CloudKitFailOperation(id operation) {
    if(!operation) return;

    using TwoArgBlock = void (^)(id, NSError *);
    using ThreeArgBlock = void (^)(id, id, NSError *);
    using BoolArgBlock = void (^)(id, BOOL, NSError *);
    using VoidBlock = void (^)(void);

    NSMutableArray<TwoArgBlock> *twoArgBlocks = [NSMutableArray array];
    NSMutableArray<ThreeArgBlock> *threeArgBlocks = [NSMutableArray array];
    NSMutableArray<BoolArgBlock> *boolArgBlocks = [NSMutableArray array];

    static const char *const kTwoArgSelectors[] = {
        "fetchRecordsCompletionBlock",
        "queryCompletionBlock",
        "fetchRecordZonesCompletionBlock",
        "fetchSubscriptionsCompletionBlock",
        "fetchNotificationChangesCompletionBlock",
        "markNotificationsReadCompletionBlock",
        "fetchWebAuthTokenCompletionBlock",
        "discoverUserInfosCompletionBlock",
        "discoverAllIdentitiesCompletionBlock",
    };
    for(const char *name : kTwoArgSelectors) {
        SEL sel = sel_registerName(name);
        id blockObj = LC32CloudKitReadBlockProperty(operation, sel);
        if(blockObj) {
            [twoArgBlocks addObject:[(TwoArgBlock)blockObj copy]];
        }
    }

    static const char *const kThreeArgSelectors[] = {
        "modifyRecordsCompletionBlock",
        "modifyRecordZonesCompletionBlock",
        "modifySubscriptionsCompletionBlock",
        "fetchRecordChangesCompletionBlock",
    };
    for(const char *name : kThreeArgSelectors) {
        SEL sel = sel_registerName(name);
        id blockObj = LC32CloudKitReadBlockProperty(operation, sel);
        if(blockObj) {
            [threeArgBlocks addObject:[(ThreeArgBlock)blockObj copy]];
        }
    }

    id dbChangesObj = LC32CloudKitReadBlockProperty(
        operation, sel_registerName("fetchDatabaseChangesCompletionBlock"));
    if(dbChangesObj) {
        [boolArgBlocks addObject:[(BoolArgBlock)dbChangesObj copy]];
    }

    id completionObj = LC32CloudKitReadBlockProperty(
        operation, @selector(completionBlock));
    VoidBlock completionBlock = completionObj
        ? [(VoidBlock)completionObj copy]
        : nil;

    if(twoArgBlocks.count == 0 && threeArgBlocks.count == 0 &&
            boolArgBlocks.count == 0 && !completionBlock) {
        return;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = LC32CloudKitNotAuthenticatedError();
        for(TwoArgBlock block in twoArgBlocks) {
            block(nil, error);
        }
        for(ThreeArgBlock block in threeArgBlocks) {
            block(nil, nil, error);
        }
        for(BoolArgBlock block in boolArgBlocks) {
            block(nil, NO, error);
        }
        if(completionBlock) {
            completionBlock();
        }
    });
}

} // namespace

@interface LC32CloudKitDatabaseStandIn : NSObject
@property(nonatomic, readonly) NSInteger databaseScope;
- (instancetype)initWithScope:(NSInteger)scope;
- (void)fetchRecordWithID:(id)recordID
        completionHandler:(void (^)(id record, NSError *error))completionHandler;
- (void)saveRecord:(id)record
    completionHandler:(void (^)(id record, NSError *error))completionHandler;
- (void)deleteRecordWithID:(id)recordID
         completionHandler:(void (^)(id recordID, NSError *error))completionHandler;
- (void)performQuery:(id)query
        inZoneWithID:(id)zoneID
    completionHandler:(void (^)(NSArray *results, NSError *error))completionHandler;
- (void)fetchAllRecordZonesWithCompletionHandler:
    (void (^)(NSArray *zones, NSError *error))completionHandler;
- (void)fetchRecordZoneWithID:(id)zoneID
            completionHandler:(void (^)(id zone, NSError *error))completionHandler;
- (void)saveRecordZone:(id)zone
     completionHandler:(void (^)(id zone, NSError *error))completionHandler;
- (void)deleteRecordZoneWithID:(id)zoneID
             completionHandler:(void (^)(id zoneID, NSError *error))completionHandler;
- (void)fetchAllSubscriptionsWithCompletionHandler:
    (void (^)(NSArray *subscriptions, NSError *error))completionHandler;
- (void)fetchSubscriptionWithID:(NSString *)subscriptionID
              completionHandler:(void (^)(id subscription, NSError *error))completionHandler;
- (void)saveSubscription:(id)subscription
       completionHandler:(void (^)(id subscription, NSError *error))completionHandler;
- (void)deleteSubscriptionWithID:(NSString *)subscriptionID
                 completionHandler:(void (^)(NSString *subscriptionID, NSError *error))completionHandler;
- (void)addOperation:(id)operation;
@end

@implementation LC32CloudKitDatabaseStandIn

- (instancetype)initWithScope:(NSInteger)scope {
    self = [super init];
    if(self) {
        _databaseScope = scope;
    }
    return self;
}

- (BOOL)isKindOfClass:(Class)aClass {
    Class ckDatabase = NSClassFromString(@"CKDatabase");
    if(aClass && ckDatabase && aClass == ckDatabase) {
        return YES;
    }
    return [super isKindOfClass:aClass];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %p; scope=%ld>",
        NSStringFromClass(self.class), self, (long)_databaseScope];
}

- (void)fetchRecordWithID:(id)recordID
        completionHandler:(void (^)(id record, NSError *error))completionHandler {
    (void)recordID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)saveRecord:(id)record
    completionHandler:(void (^)(id record, NSError *error))completionHandler {
    (void)record;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)deleteRecordWithID:(id)recordID
         completionHandler:(void (^)(id recordID, NSError *error))completionHandler {
    (void)recordID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)performQuery:(id)query
        inZoneWithID:(id)zoneID
    completionHandler:(void (^)(NSArray *results, NSError *error))completionHandler {
    (void)query;
    (void)zoneID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)fetchAllRecordZonesWithCompletionHandler:
    (void (^)(NSArray *zones, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)fetchRecordZoneWithID:(id)zoneID
            completionHandler:(void (^)(id zone, NSError *error))completionHandler {
    (void)zoneID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)saveRecordZone:(id)zone
     completionHandler:(void (^)(id zone, NSError *error))completionHandler {
    (void)zone;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)deleteRecordZoneWithID:(id)zoneID
             completionHandler:(void (^)(id zoneID, NSError *error))completionHandler {
    (void)zoneID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)fetchAllSubscriptionsWithCompletionHandler:
    (void (^)(NSArray *subscriptions, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)fetchSubscriptionWithID:(NSString *)subscriptionID
              completionHandler:(void (^)(id subscription, NSError *error))completionHandler {
    (void)subscriptionID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)saveSubscription:(id)subscription
       completionHandler:(void (^)(id subscription, NSError *error))completionHandler {
    (void)subscription;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)deleteSubscriptionWithID:(NSString *)subscriptionID
                 completionHandler:(void (^)(NSString *subscriptionID, NSError *error))completionHandler {
    (void)subscriptionID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)addOperation:(id)operation {
    LC32CloudKitFailOperation(operation);
}

@end

@interface LC32CloudKitContainerStandIn : NSObject
@property(nonatomic, readonly, copy) NSString *containerIdentifier;
@property(nonatomic, readonly) LC32CloudKitDatabaseStandIn *publicCloudDatabase;
@property(nonatomic, readonly) LC32CloudKitDatabaseStandIn *privateCloudDatabase;
@property(nonatomic, readonly) LC32CloudKitDatabaseStandIn *sharedCloudDatabase;
- (instancetype)initWithIdentifier:(NSString *)identifier;
- (void)accountStatusWithCompletionHandler:
    (void (^)(NSInteger accountStatus, NSError *error))completionHandler;
- (void)statusForApplicationPermission:(NSUInteger)applicationPermission
                     completionHandler:
    (void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler;
- (void)requestApplicationPermission:(NSUInteger)applicationPermission
                   completionHandler:
    (void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler;
- (void)fetchUserRecordIDWithCompletionHandler:
    (void (^)(id recordID, NSError *error))completionHandler;
- (void)discoverAllIdentitiesWithCompletionHandler:
    (void (^)(NSArray *userIdentities, NSError *error))completionHandler;
- (void)discoverAllContactUserInfosWithCompletionHandler:
    (void (^)(NSArray *userInfos, NSError *error))completionHandler;
- (void)discoverUserInfoWithEmailAddress:(NSString *)email
                       completionHandler:(void (^)(id userInfo, NSError *error))completionHandler;
- (void)discoverUserInfoWithUserRecordID:(id)userRecordID
                       completionHandler:(void (^)(id userInfo, NSError *error))completionHandler;
- (void)addOperation:(id)operation;
@end

@implementation LC32CloudKitContainerStandIn

- (instancetype)initWithIdentifier:(NSString *)identifier {
    self = [super init];
    if(self) {
        _containerIdentifier = [identifier copy];
        _publicCloudDatabase = [[LC32CloudKitDatabaseStandIn alloc] initWithScope:1];
        _privateCloudDatabase = [[LC32CloudKitDatabaseStandIn alloc] initWithScope:2];
        _sharedCloudDatabase = [[LC32CloudKitDatabaseStandIn alloc] initWithScope:3];
    }
    return self;
}

- (BOOL)isKindOfClass:(Class)aClass {
    Class ckContainer = NSClassFromString(@"CKContainer");
    if(aClass && ckContainer && aClass == ckContainer) {
        return YES;
    }
    return [super isKindOfClass:aClass];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<%@: %p; containerIdentifier=%@>",
        NSStringFromClass(self.class), self, _containerIdentifier];
}

- (void)accountStatusWithCompletionHandler:
    (void (^)(NSInteger accountStatus, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(kLC32CKAccountStatusNoAccount, nil);
    });
}

- (void)statusForApplicationPermission:(NSUInteger)applicationPermission
                     completionHandler:
    (void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(kLC32CKApplicationPermissionStatusDenied, nil);
    });
}

- (void)requestApplicationPermission:(NSUInteger)applicationPermission
                   completionHandler:
    (void (^)(NSInteger applicationPermissionStatus, NSError *error))completionHandler {
    (void)applicationPermission;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(kLC32CKApplicationPermissionStatusDenied, nil);
    });
}

- (void)fetchUserRecordIDWithCompletionHandler:
    (void (^)(id recordID, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)discoverAllIdentitiesWithCompletionHandler:
    (void (^)(NSArray *userIdentities, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)discoverAllContactUserInfosWithCompletionHandler:
    (void (^)(NSArray *userInfos, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)discoverUserInfoWithEmailAddress:(NSString *)email
                       completionHandler:(void (^)(id userInfo, NSError *error))completionHandler {
    (void)email;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)discoverUserInfoWithUserRecordID:(id)userRecordID
                       completionHandler:(void (^)(id userInfo, NSError *error))completionHandler {
    (void)userRecordID;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudKitNotAuthenticatedError());
    });
}

- (void)addOperation:(id)operation {
    LC32CloudKitFailOperation(operation);
}

@end

namespace {

LC32CloudKitContainerStandIn *LC32SharedDefaultContainer(void) {
    static LC32CloudKitContainerStandIn *container = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        container = [[LC32CloudKitContainerStandIn alloc] initWithIdentifier:nil];
    });
    return container;
}

id LC32CKDefaultContainerIMP(id self, SEL _cmd) {
    (void)self;
    (void)_cmd;
    return LC32SharedDefaultContainer();
}

id LC32CKContainerWithIdentifierIMP(id self, SEL _cmd, NSString *identifier) {
    (void)self;
    (void)_cmd;
    if(!identifier) {
        return LC32SharedDefaultContainer();
    }
    static NSMutableDictionary<NSString *, LC32CloudKitContainerStandIn *> *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [[NSMutableDictionary alloc] init];
    });
    @synchronized(cache) {
        LC32CloudKitContainerStandIn *existing = cache[identifier];
        if(!existing) {
            existing = [[LC32CloudKitContainerStandIn alloc] initWithIdentifier:identifier];
            cache[identifier] = existing;
        }
        return existing;
    }
}

} // namespace

extern "C" void LC32InstallCloudKitStandInHooks(void) {
    static std::mutex mutex;
    static bool installed = false;
    const std::lock_guard<std::mutex> lock(mutex);
    if(installed) return;

    Class ckContainerClass = NSClassFromString(@"CKContainer");
    if(!ckContainerClass) return;

    Class metaClass = object_getClass(ckContainerClass);
    if(!metaClass) return;

    SEL defaultSel = @selector(lc32_defaultContainerStandIn);
    SEL withIdSel = @selector(lc32_containerWithIdentifierStandIn:);

    class_addMethod(metaClass, defaultSel, (IMP)LC32CKDefaultContainerIMP, "@@:");
    class_addMethod(metaClass, withIdSel, (IMP)LC32CKContainerWithIdentifierIMP, "@@:@");

    LC32RegisterHostSelectorHook(metaClass, @selector(defaultContainer),
        {defaultSel, nullptr});
    LC32RegisterHostSelectorHook(metaClass, @selector(containerWithIdentifier:),
        {withIdSel, nullptr});

    installed = true;
}

@interface LC32CloudKitStandInLoader : NSObject
@end

@implementation LC32CloudKitStandInLoader
+ (void)load {
    LC32InstallCloudKitStandInHooks();
}
@end
