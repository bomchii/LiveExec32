#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

/*
 * Guest-only compatibility stub for SKStoreProductViewController.
 * Compiled under ARC (StoreKit_CFLAGS = -fobjc-arc).
 * SKStoreProductParameterITunesItemIdentifier is exported by StoreKit.m.
 */

@interface SKStoreProductViewController : UIViewController

@property(nonatomic, assign) id delegate;

- (void)loadProductWithParameters:(NSDictionary *)parameters
                  completionBlock:(void (^)(BOOL result, NSError *error))block;

@end

@implementation SKStoreProductViewController

- (void)loadProductWithParameters:(NSDictionary *)parameters
                  completionBlock:(void (^)(BOOL result, NSError *error))block {
    (void)parameters;
    if(!block) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:@"SKErrorDomain"
                                             code:0
                                         userInfo:nil];
        block(NO, error);
    });
}

@end
