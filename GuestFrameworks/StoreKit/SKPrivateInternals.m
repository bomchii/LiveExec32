// SPDX-License-Identifier: Apache-2.0
#import <StoreKit/StoreKit.h>
#import <LC32/LC32.h>

/*
 * Private StoreKit internal state read via KVC by legacy IAP shims.
 * StoreKit is built with ARC, so strong ivars are released by
 * compiler-generated destruction (no hand-written .cxx_destruct).
 * Adapted from Dante102324/liveexec32 (3c8b715, 8d2f785, Apache-2.0).
 */

@interface SKProductsResponseInternal : NSObject {
@public
    id _invalidIdentifiers;
    id _products;
}
@end

@implementation SKProductsResponseInternal
@end

@interface SKProductsRequestInternal : NSObject {
@public
    id _productIdentifiers;
}
@end

@implementation SKProductsRequestInternal
@end
