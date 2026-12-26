#import <StoreKit/StoreKit.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>

NSString *const SKErrorDomain = @"SKErrorDomain";

/* The public symbol's historical wire key is the short string "id". */
NSString *const SKStoreProductParameterITunesItemIdentifier = @"id";
NSString *const SKStoreProductParameterAdvertisingPartnerToken = @"advp";
NSString *const SKStoreProductParameterAffiliateToken = @"at";
NSString *const SKStoreProductParameterCampaignToken = @"ct";
NSString *const SKStoreProductParameterProviderToken = @"pt";

NSString *const SKCloudServiceCapabilitiesDidChangeNotification =
    @"SKCloudServiceCapabilitiesDidChangeNotification";
NSString *const SKStorefrontIdentifierDidChangeNotification =
    @"SKStorefrontIdentifierDidChangeNotification";

SKCloudServiceSetupOptionsKey const SKCloudServiceSetupOptionsActionKey =
    @"action";
SKCloudServiceSetupOptionsKey const
    SKCloudServiceSetupOptionsITunesItemIdentifierKey = @"iTunesItemIdentifier";
SKCloudServiceSetupOptionsKey const SKCloudServiceSetupOptionsAffiliateTokenKey =
    @"affiliateToken";
SKCloudServiceSetupOptionsKey const SKCloudServiceSetupOptionsCampaignTokenKey =
    @"campaignToken";
SKCloudServiceSetupAction const SKCloudServiceSetupActionSubscribe =
    @"subscribe";

NSString *const SKReceiptPropertyIsExpired = @"expired";
NSString *const SKReceiptPropertyIsRevoked = @"revoked";
NSString *const SKReceiptPropertyIsVolumePurchase = @"vpp";

NSTimeInterval SKDownloadTimeRemainingUnknown = -1.0;

/* Never invoke host SKTerminateForInvalidReceipt (which calls exit(173)) on
 * sideloaded 32-bit IPAs. */
void SKTerminateForInvalidReceipt(void) {
}

static BOOL LC32StoreKitOfflineMode(void) {
    const char *env = getenv("LC32_STOREKIT_OFFLINE");
    if(env && strcmp(env, "0") == 0) {
        return NO;
    }
    return YES;
}

static BOOL LC32StoreKitUnlockAll(void) {
    const char *env = getenv("LC32_STOREKIT_UNLOCK_ALL");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

static NSHashTable *LC32StoreKitObservers(void) {
    static NSHashTable *observers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        observers = [NSHashTable weakObjectsHashTable];
    });
    return observers;
}

static NSMutableArray *LC32StoreKitPendingTransactions(void) {
    static NSMutableArray *transactions;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        transactions = [[NSMutableArray alloc] init];
    });
    return transactions;
}

static NSArray *LC32StoreKitObserverSnapshot(void) {
    NSHashTable *table = LC32StoreKitObservers();
    @synchronized(table) {
        return [table allObjects];
    }
}

@interface LC32OfflinePaymentTransaction : NSObject
@property (nonatomic, strong) SKPayment *payment;
@property (nonatomic, assign) SKPaymentTransactionState transactionState;
@property (nonatomic, strong) NSError *error;
@property (nonatomic, copy) NSString *transactionIdentifier;
@property (nonatomic, strong) NSDate *transactionDate;
@property (nonatomic, strong) SKPaymentTransaction *originalTransaction;
@property (nonatomic, copy) NSArray *downloads;
@property (nonatomic, copy) NSData *transactionReceipt;
@end

@implementation LC32OfflinePaymentTransaction
- (BOOL)isKindOfClass:(Class)aClass {
    if(aClass == [SKPaymentTransaction class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

@interface LC32OfflineProduct : NSObject
@property (nonatomic, copy) NSString *productIdentifier;
@property (nonatomic, copy) NSString *localizedTitle;
@property (nonatomic, copy) NSString *localizedDescription;
@property (nonatomic, strong) NSDecimalNumber *price;
@property (nonatomic, strong) NSLocale *priceLocale;
@property (nonatomic, assign, getter=isDownloadable) BOOL downloadable;
@end

@implementation LC32OfflineProduct
- (BOOL)isKindOfClass:(Class)aClass {
    if(aClass == [SKProduct class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

@interface LC32OfflinePayment : NSObject <NSCopying, NSMutableCopying>
@property (nonatomic, copy) NSString *productIdentifier;
@property (nonatomic, assign) NSInteger quantity;
@property (nonatomic, copy) NSData *requestData;
@property (nonatomic, copy) NSString *applicationUsername;
@end

@interface LC32OfflineMutablePayment : LC32OfflinePayment
@end

@implementation LC32OfflinePayment
- (instancetype)init {
    self = [super init];
    if(self) {
        _quantity = 1;
    }
    return self;
}
- (BOOL)simulatesAskToBuyInSandbox {
    return NO;
}
- (id)paymentDiscount {
    return nil;
}
- (BOOL)isKindOfClass:(Class)aClass {
    if(aClass == [SKPayment class]) return YES;
    return [super isKindOfClass:aClass];
}
- (id)copyWithZone:(NSZone *)zone {
    LC32OfflinePayment *copy = [[[LC32OfflinePayment class] allocWithZone:zone] init];
    copy.productIdentifier = self.productIdentifier;
    copy.quantity = self.quantity;
    copy.requestData = self.requestData;
    copy.applicationUsername = self.applicationUsername;
    return copy;
}
- (id)mutableCopyWithZone:(NSZone *)zone {
    LC32OfflineMutablePayment *copy =
        [[[LC32OfflineMutablePayment class] allocWithZone:zone] init];
    copy.productIdentifier = self.productIdentifier;
    copy.quantity = self.quantity;
    copy.requestData = self.requestData;
    copy.applicationUsername = self.applicationUsername;
    return copy;
}
@end

@implementation LC32OfflineMutablePayment
- (BOOL)isKindOfClass:(Class)aClass {
    if(aClass == [SKMutablePayment class] || aClass == [SKPayment class]) {
        return YES;
    }
    return [super isKindOfClass:aClass];
}
@end

static const void *kLC32PaymentProductIdentifierKey = &kLC32PaymentProductIdentifierKey;
static const void *kLC32PaymentQuantityKey = &kLC32PaymentQuantityKey;
static const void *kLC32PaymentRequestDataKey = &kLC32PaymentRequestDataKey;
static const void *kLC32PaymentApplicationUsernameKey = &kLC32PaymentApplicationUsernameKey;
static const void *kLC32ReceiptPropertiesKey = &kLC32ReceiptPropertiesKey;
static const void *kLC32ReceiptCancelledKey = &kLC32ReceiptCancelledKey;

static void LC32ReplaceClassMethod(Class cls, const char *publicName,
                                   const char *adapterName) {
    Method adapter = class_getClassMethod(cls, sel_registerName(adapterName));
    if(!adapter) return;
    Class metaclass = object_getClass(cls);
    SEL publicSel = sel_registerName(publicName);
    Method original = class_getClassMethod(cls, publicSel);
    if(original) {
        class_replaceMethod(metaclass, publicSel,
            method_getImplementation(adapter),
            method_getTypeEncoding(original));
    } else {
        class_addMethod(metaclass, publicSel,
            method_getImplementation(adapter),
            method_getTypeEncoding(adapter));
    }
}

@implementation SKPayment (LC32OfflineCompatibility)

+ (void)load {
    LC32ReplaceClassMethod(self, "paymentWithProduct:",
        "lc32_paymentWithProduct:");
    LC32ReplaceClassMethod(self, "paymentWithProductIdentifier:",
        "lc32_paymentWithProductIdentifier:");
}

+ (id)lc32_paymentWithProduct:(SKProduct *)product {
    if(LC32StoreKitOfflineMode()) {
        LC32OfflinePayment *payment = [[LC32OfflinePayment alloc] init];
        payment.productIdentifier = product.productIdentifier;
        payment.quantity = 1;
        return payment;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(paymentWithProduct:), NO);
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, [product host_self], (uint64_t)0);
}

+ (id)lc32_paymentWithProductIdentifier:(NSString *)productIdentifier {
    if(LC32StoreKitOfflineMode()) {
        LC32OfflinePayment *payment = [[LC32OfflinePayment alloc] init];
        payment.productIdentifier = productIdentifier;
        payment.quantity = 1;
        return payment;
    }
    SKMutablePayment *payment = [[SKMutablePayment alloc] init];
    payment.productIdentifier = productIdentifier;
    payment.quantity = 1;
    return payment;
}

- (NSString *)productIdentifier {
    if(LC32StoreKitOfflineMode()) {
        return objc_getAssociatedObject(self, kLC32PaymentProductIdentifierKey);
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0);
}

- (NSInteger)quantity {
    if(LC32StoreKitOfflineMode()) {
        NSNumber *q = objc_getAssociatedObject(self, kLC32PaymentQuantityKey);
        return q ? q.integerValue : 1;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return (NSInteger)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0);
}

- (NSData *)requestData {
    if(LC32StoreKitOfflineMode()) {
        return objc_getAssociatedObject(self, kLC32PaymentRequestDataKey);
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0);
}

- (NSString *)applicationUsername {
    if(LC32StoreKitOfflineMode()) {
        return objc_getAssociatedObject(self, kLC32PaymentApplicationUsernameKey);
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0);
}

@end

@implementation SKMutablePayment (LC32OfflineCompatibility)

- (instancetype)init {
    if(LC32StoreKitOfflineMode()) {
        return (SKMutablePayment *)[[LC32OfflineMutablePayment alloc] init];
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0);
}

- (void)setProductIdentifier:(NSString *)productIdentifier {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32PaymentProductIdentifierKey,
            productIdentifier, OBJC_ASSOCIATION_COPY_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [productIdentifier host_self], (uint64_t)0);
}

- (void)setQuantity:(NSInteger)quantity {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32PaymentQuantityKey,
            @(quantity), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        (uint64_t)quantity, (uint64_t)0);
}

- (void)setRequestData:(NSData *)requestData {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32PaymentRequestDataKey,
            requestData, OBJC_ASSOCIATION_COPY_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [requestData host_self], (uint64_t)0);
}

- (void)setApplicationUsername:(NSString *)applicationUsername {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32PaymentApplicationUsernameKey,
            applicationUsername, OBJC_ASSOCIATION_COPY_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [applicationUsername host_self], (uint64_t)0);
}

@end

@implementation SKReceiptRefreshRequest (LC32OfflineCompatibility)

- (instancetype)initWithReceiptProperties:(NSDictionary<NSString *, id> *)properties {
    if(LC32StoreKitOfflineMode()) {
        self = [super init];
        if(self) {
            objc_setAssociatedObject(self, kLC32ReceiptPropertiesKey,
                properties, OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        return self;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector,
        [properties host_self], (uint64_t)0);
}

- (NSDictionary<NSString *, id> *)receiptProperties {
    if(LC32StoreKitOfflineMode()) {
        return objc_getAssociatedObject(self, kLC32ReceiptPropertiesKey);
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector, (uint64_t)0);
}

- (void)start {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32ReceiptCancelledKey,
            @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{
            if([objc_getAssociatedObject(
                    self, kLC32ReceiptCancelledKey) boolValue]) {
                return;
            }
            id<SKRequestDelegate> delegate = self.delegate;
            if(LC32StoreKitUnlockAll()) {
                if([delegate respondsToSelector:@selector(requestDidFinish:)]) {
                    [delegate requestDidFinish:self];
                }
            } else {
                NSError *error = [NSError errorWithDomain:SKErrorDomain
                                                     code:SKErrorUnknown
                                                 userInfo:@{
                    NSLocalizedDescriptionKey:
                        @"Receipt refresh is unavailable offline"
                }];
                if([delegate respondsToSelector:
                        @selector(request:didFailWithError:)]) {
                    [delegate request:self didFailWithError:error];
                }
            }
        });
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

- (void)cancel {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32ReceiptCancelledKey,
            @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

@end

static NSError *LC32CloudServiceDeniedError(void) {
    return [NSError errorWithDomain:SKErrorDomain
                               code:SKErrorCloudServicePermissionDenied
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Cloud service access is denied"
    }];
}

@implementation SKCloudServiceController (LC32TCCGuard)

+ (SKCloudServiceAuthorizationStatus)authorizationStatus {
    return SKCloudServiceAuthorizationStatusDenied;
}

+ (void)requestAuthorization:(void (^)(SKCloudServiceAuthorizationStatus status))handler {
    if(!handler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(SKCloudServiceAuthorizationStatusDenied);
    });
}

- (void)requestCapabilitiesWithCompletionHandler:(void (^)(SKCloudServiceCapability capabilities, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(SKCloudServiceCapabilityNone,
            LC32CloudServiceDeniedError());
    });
}

- (void)requestStorefrontIdentifierWithCompletionHandler:(void (^)(NSString *storefrontIdentifier, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudServiceDeniedError());
    });
}

- (void)requestStorefrontCountryCodeWithCompletionHandler:(void (^)(NSString *countryCode, NSError *error))completionHandler {
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudServiceDeniedError());
    });
}

- (void)requestUserTokenForDeveloperToken:(NSString *)developerToken
                        completionHandler:(void (^)(NSString *userToken, NSError *error))completionHandler {
    (void)developerToken;
    if(!completionHandler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completionHandler(nil, LC32CloudServiceDeniedError());
    });
}

@end

@implementation SKPaymentQueue (LC32OfflineCompatibility)

+ (BOOL)canMakePayments {
    if(LC32StoreKitOfflineMode()) {
        return LC32StoreKitUnlockAll();
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return (BOOL)LC32InvokeHostSelector(
        self.host_self, selector, (uint64_t)0);
}

- (void)addTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    if(!observer) return;
    if(LC32StoreKitOfflineMode()) {
        NSHashTable *observers = LC32StoreKitObservers();
        @synchronized(observers) {
            [observers addObject:observer];
        }
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [(id)observer host_self], (uint64_t)0);
}

- (void)removeTransactionObserver:(id<SKPaymentTransactionObserver>)observer {
    if(!observer) return;
    if(LC32StoreKitOfflineMode()) {
        NSHashTable *observers = LC32StoreKitObservers();
        @synchronized(observers) {
            [observers removeObject:observer];
        }
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [(id)observer host_self], (uint64_t)0);
}

- (NSArray<SKPaymentTransaction *> *)transactions {
    if(LC32StoreKitOfflineMode()) {
        NSMutableArray *pending = LC32StoreKitPendingTransactions();
        @synchronized(pending) {
            return [pending copy];
        }
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
}

- (void)addPayment:(SKPayment *)payment {
    if(!payment) return;
    if(LC32StoreKitOfflineMode()) {
        LC32OfflinePaymentTransaction *transaction =
            [[LC32OfflinePaymentTransaction alloc] init];
        transaction.payment = payment;
        transaction.transactionDate = [NSDate date];
        transaction.transactionIdentifier = [[NSUUID UUID] UUIDString];
        transaction.downloads = @[];
        if(LC32StoreKitUnlockAll()) {
            transaction.transactionState = SKPaymentTransactionStatePurchased;
            transaction.error = nil;
            transaction.transactionReceipt = [NSData data];
        } else {
            transaction.transactionState = SKPaymentTransactionStateFailed;
            transaction.error = [NSError errorWithDomain:SKErrorDomain
                                                    code:SKErrorPaymentCancelled
                                                userInfo:@{
                NSLocalizedDescriptionKey:
                    @"In-app purchases are unavailable offline"
            }];
        }

        NSMutableArray *pending = LC32StoreKitPendingTransactions();
        @synchronized(pending) {
            [pending addObject:transaction];
        }

        NSArray *snapshot = LC32StoreKitObserverSnapshot();
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *updated = @[(SKPaymentTransaction *)transaction];
            for(id observer in snapshot) {
                if([observer respondsToSelector:
                        @selector(paymentQueue:updatedTransactions:)]) {
                    [observer paymentQueue:self updatedTransactions:updated];
                }
            }
        });
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [payment host_self], (uint64_t)0);
}

- (void)finishTransaction:(SKPaymentTransaction *)transaction {
    if(!transaction) return;
    if(LC32StoreKitOfflineMode()) {
        NSMutableArray *pending = LC32StoreKitPendingTransactions();
        @synchronized(pending) {
            [pending removeObject:transaction];
        }
        NSArray *snapshot = LC32StoreKitObserverSnapshot();
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *removed = @[transaction];
            for(id observer in snapshot) {
                if([observer respondsToSelector:
                        @selector(paymentQueue:removedTransactions:)]) {
                    [observer paymentQueue:self removedTransactions:removed];
                }
            }
        });
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [transaction host_self], (uint64_t)0);
}

- (void)restoreCompletedTransactions {
    if(LC32StoreKitOfflineMode()) {
        NSArray *snapshot = LC32StoreKitObserverSnapshot();
        dispatch_async(dispatch_get_main_queue(), ^{
            for(id observer in snapshot) {
                if([observer respondsToSelector:
                        @selector(paymentQueueRestoreCompletedTransactionsFinished:)]) {
                    [observer paymentQueueRestoreCompletedTransactionsFinished:self];
                }
            }
        });
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

- (void)restoreCompletedTransactionsWithApplicationUsername:
        (NSString *)username {
    if(LC32StoreKitOfflineMode()) {
        [self restoreCompletedTransactions];
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [username host_self], (uint64_t)0);
}

@end

@interface LC32OfflineProductsResponse : NSObject
@property (nonatomic, copy) NSArray *products;
@property (nonatomic, copy) NSArray *invalidProductIdentifiers;
@end

@implementation LC32OfflineProductsResponse
- (BOOL)isKindOfClass:(Class)aClass {
    if(aClass == [SKProductsResponse class]) return YES;
    return [super isKindOfClass:aClass];
}
@end

static const void *kLC32ProductIdentifiersKey = &kLC32ProductIdentifiersKey;
static const void *kLC32RequestCancelledKey = &kLC32RequestCancelledKey;

@implementation SKProductsRequest (LC32OfflineCompatibility)

- (instancetype)initWithProductIdentifiers:
        (NSSet<NSString *> *)productIdentifiers {
    if(LC32StoreKitOfflineMode()) {
        self = [super init];
        if(self) {
            objc_setAssociatedObject(self, kLC32ProductIdentifiersKey,
                [productIdentifiers copy], OBJC_ASSOCIATION_COPY_NONATOMIC);
        }
        return self;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(self.host_self, selector,
        [productIdentifiers host_self], (uint64_t)0);
}

- (void)start {
    if(LC32StoreKitOfflineMode()) {
        NSSet *identifiers = objc_getAssociatedObject(
            self, kLC32ProductIdentifiersKey);
        LC32OfflineProductsResponse *response =
            [[LC32OfflineProductsResponse alloc] init];
        if(LC32StoreKitUnlockAll()) {
            NSMutableArray *products =
                [NSMutableArray arrayWithCapacity:identifiers.count];
            NSLocale *locale = [NSLocale currentLocale];
            for(NSString *identifier in identifiers) {
                LC32OfflineProduct *product =
                    [[LC32OfflineProduct alloc] init];
                product.productIdentifier = identifier;
                product.localizedTitle = identifier;
                product.localizedDescription = @"";
                product.price = [NSDecimalNumber zero];
                product.priceLocale = locale;
                product.downloadable = NO;
                [products addObject:product];
            }
            response.products = products;
            response.invalidProductIdentifiers = @[];
        } else {
            response.products = @[];
            response.invalidProductIdentifiers = identifiers
                ? [identifiers allObjects] : @[];
        }
        objc_setAssociatedObject(self, kLC32RequestCancelledKey,
            @NO, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        dispatch_async(dispatch_get_main_queue(), ^{
            if([objc_getAssociatedObject(
                    self, kLC32RequestCancelledKey) boolValue]) {
                return;
            }
            id<SKProductsRequestDelegate> delegate = self.delegate;
            if([delegate respondsToSelector:
                    @selector(productsRequest:didReceiveResponse:)]) {
                [delegate productsRequest:self
                       didReceiveResponse:(SKProductsResponse *)response];
            }
            if([delegate respondsToSelector:@selector(requestDidFinish:)]) {
                [delegate requestDidFinish:self];
            }
        });
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

- (void)cancel {
    if(LC32StoreKitOfflineMode()) {
        objc_setAssociatedObject(self, kLC32RequestCancelledKey,
            @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return;
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

@end
