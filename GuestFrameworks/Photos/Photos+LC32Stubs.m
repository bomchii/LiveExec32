#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stub for PHPhotoLibrary.
 * Reports denied authorization and invokes authorization/change handlers
 * asynchronously without touching the host Photos daemon.
 * Compiled under MRC.
 */

enum {
    LC32PHAuthorizationStatusDenied = 2,
};

static NSError *LC32PhotosDeniedError(void) {
    return [NSError errorWithDomain:@"PHPhotosErrorDomain"
                               code:3311 // PHPhotosErrorAccessUserDenied
                           userInfo:@{
        NSLocalizedDescriptionKey: @"User denied access to photo library"
    }];
}

@interface PHPhotoLibrary : NSObject

+ (PHPhotoLibrary *)sharedPhotoLibrary;
+ (NSInteger)authorizationStatus;
+ (NSInteger)authorizationStatusForAccessLevel:(NSInteger)accessLevel;
+ (void)requestAuthorization:(void (^)(NSInteger status))handler;
+ (void)requestAuthorizationForAccessLevel:(NSInteger)accessLevel
                                   handler:(void (^)(NSInteger status))handler;

- (void)performChanges:(dispatch_block_t)changeBlock
     completionHandler:(void (^)(BOOL success, NSError *error))completionHandler;
- (BOOL)performChangesAndWait:(dispatch_block_t)changeBlock
                        error:(NSError **)error;
- (void)registerChangeObserver:(id)observer;
- (void)unregisterChangeObserver:(id)observer;
- (void)presentLimitedLibraryPickerFromViewController:(id)controller;
- (void)presentLimitedLibraryPickerFromViewController:(id)controller
                                    completionHandler:(void (^)(NSArray *))completionHandler;

@end

@implementation PHPhotoLibrary

+ (PHPhotoLibrary *)sharedPhotoLibrary {
    static PHPhotoLibrary *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[PHPhotoLibrary alloc] init];
    });
    return shared;
}

+ (NSInteger)authorizationStatus {
    return LC32PHAuthorizationStatusDenied;
}

+ (NSInteger)authorizationStatusForAccessLevel:(NSInteger)accessLevel {
    (void)accessLevel;
    return LC32PHAuthorizationStatusDenied;
}

+ (void)requestAuthorization:(void (^)(NSInteger status))handler {
    if(!handler) return;
    void (^copied)(NSInteger) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32PHAuthorizationStatusDenied);
        Block_release(copied);
    });
}

+ (void)requestAuthorizationForAccessLevel:(NSInteger)accessLevel
                                   handler:(void (^)(NSInteger status))handler {
    (void)accessLevel;
    [self requestAuthorization:handler];
}

- (void)performChanges:(dispatch_block_t)changeBlock
     completionHandler:(void (^)(BOOL success, NSError *error))completionHandler {
    (void)changeBlock;
    if(!completionHandler) return;
    void (^copied)(BOOL, NSError *) = Block_copy(completionHandler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, LC32PhotosDeniedError());
        Block_release(copied);
    });
}

- (BOOL)performChangesAndWait:(dispatch_block_t)changeBlock
                        error:(NSError **)error {
    (void)changeBlock;
    if(error) *error = LC32PhotosDeniedError();
    return NO;
}

- (void)registerChangeObserver:(id)observer {
    (void)observer;
}

- (void)unregisterChangeObserver:(id)observer {
    (void)observer;
}

- (void)presentLimitedLibraryPickerFromViewController:(id)controller {
    (void)controller;
}

- (void)presentLimitedLibraryPickerFromViewController:(id)controller
                                    completionHandler:(void (^)(NSArray *))completionHandler {
    (void)controller;
    if(!completionHandler) return;
    void (^copied)(NSArray *) = Block_copy(completionHandler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(@[]);
        Block_release(copied);
    });
}

@end
