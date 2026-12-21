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

static NSHashTable *LC32StoreKitObservers(void) {
    static NSHashTable *observers;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        observers = [NSHashTable weakObjectsHashTable];
    });
    return observers;
}

@implementation SKPaymentQueue (LC32OfflineCompatibility)

+ (BOOL)canMakePayments {
    if(LC32StoreKitOfflineMode()) {
        return NO;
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
        return @[];
    }
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
}

- (void)addPayment:(SKPayment *)payment {
    if(!payment || LC32StoreKitOfflineMode()) return;
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [payment host_self], (uint64_t)0);
}

- (void)finishTransaction:(SKPaymentTransaction *)transaction {
    if(!transaction || LC32StoreKitOfflineMode()) return;
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    LC32InvokeHostSelector(self.host_self, selector,
        [transaction host_self], (uint64_t)0);
}

- (void)restoreCompletedTransactions {
    if(LC32StoreKitOfflineMode()) {
        NSHashTable *table = LC32StoreKitObservers();
        NSArray *snapshot = nil;
        @synchronized(table) {
            snapshot = [table allObjects];
        }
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
        response.products = @[];
        response.invalidProductIdentifiers = identifiers
            ? [identifiers allObjects] : @[];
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
