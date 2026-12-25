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
