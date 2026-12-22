#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stub for ALAssetsLibrary.
 * Reports denied authorization and invokes failure/completion blocks
 * asynchronously without touching the host Photo Library.  Compiled under MRC.
 */

enum {
    LC32ALAuthorizationStatusDenied = 2,
    LC32ALAssetsLibraryAccessUserDeniedError = -3311,
};

static NSError *LC32AssetsLibraryDeniedError(void) {
    return [NSError errorWithDomain:@"ALAssetsLibraryErrorDomain"
                               code:LC32ALAssetsLibraryAccessUserDeniedError
                           userInfo:@{
        NSLocalizedDescriptionKey: @"User denied access to photo library"
    }];
}

static void LC32InvokeFailureBlock(void (^failureBlock)(NSError *error)) {
    if(!failureBlock) return;
    void (^copied)(NSError *) = Block_copy(failureBlock);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32AssetsLibraryDeniedError());
        Block_release(copied);
    });
}

static void LC32InvokeWriteCompletionBlock(
        void (^completionBlock)(NSURL *assetURL, NSError *error)) {
    if(!completionBlock) return;
    void (^copied)(NSURL *, NSError *) = Block_copy(completionBlock);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32AssetsLibraryDeniedError());
        Block_release(copied);
    });
}

@interface ALAssetsLibrary : NSObject

+ (NSInteger)authorizationStatus;
+ (void)disableSharedPhotoStreamsSupport;
- (void)enumerateGroupsWithTypes:(NSUInteger)types
                      usingBlock:(void (^)(id group, BOOL *stop))enumerationBlock
                    failureBlock:(void (^)(NSError *error))failureBlock;
- (void)assetForURL:(NSURL *)assetURL
        resultBlock:(void (^)(id asset))resultBlock
       failureBlock:(void (^)(NSError *error))failureBlock;
- (void)groupForURL:(NSURL *)groupURL
        resultBlock:(void (^)(id group))resultBlock
       failureBlock:(void (^)(NSError *error))failureBlock;
- (void)addAssetsGroupAlbumWithName:(NSString *)name
                        resultBlock:(void (^)(id group))resultBlock
                       failureBlock:(void (^)(NSError *error))failureBlock;
- (void)writeImageToSavedPhotosAlbum:(const void *)imageRef
                         orientation:(NSInteger)orientation
                     completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock;
- (void)writeImageToSavedPhotosAlbum:(const void *)imageRef
                            metadata:(NSDictionary *)metadata
                     completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock;
- (void)writeImageDataToSavedPhotosAlbum:(NSData *)imageData
                                metadata:(NSDictionary *)metadata
                         completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock;
- (void)writeVideoAtPathToSavedPhotosAlbum:(NSURL *)videoPathURL
                           completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock;
- (BOOL)videoAtPathIsCompatibleWithSavedPhotosAlbum:(NSURL *)videoPathURL;

@end

@implementation ALAssetsLibrary

+ (NSInteger)authorizationStatus {
    return LC32ALAuthorizationStatusDenied;
}

+ (void)disableSharedPhotoStreamsSupport {
}

- (void)enumerateGroupsWithTypes:(NSUInteger)types
                      usingBlock:(void (^)(id group, BOOL *stop))enumerationBlock
                    failureBlock:(void (^)(NSError *error))failureBlock {
    (void)types;
    (void)enumerationBlock;
    LC32InvokeFailureBlock(failureBlock);
}

- (void)assetForURL:(NSURL *)assetURL
        resultBlock:(void (^)(id asset))resultBlock
       failureBlock:(void (^)(NSError *error))failureBlock {
    (void)assetURL;
    (void)resultBlock;
    LC32InvokeFailureBlock(failureBlock);
}

- (void)groupForURL:(NSURL *)groupURL
        resultBlock:(void (^)(id group))resultBlock
       failureBlock:(void (^)(NSError *error))failureBlock {
    (void)groupURL;
    (void)resultBlock;
    LC32InvokeFailureBlock(failureBlock);
}

- (void)addAssetsGroupAlbumWithName:(NSString *)name
                        resultBlock:(void (^)(id group))resultBlock
                       failureBlock:(void (^)(NSError *error))failureBlock {
    (void)name;
    (void)resultBlock;
    LC32InvokeFailureBlock(failureBlock);
}

- (void)writeImageToSavedPhotosAlbum:(const void *)imageRef
                         orientation:(NSInteger)orientation
                     completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock {
    (void)imageRef;
    (void)orientation;
    LC32InvokeWriteCompletionBlock(completionBlock);
}

- (void)writeImageToSavedPhotosAlbum:(const void *)imageRef
                            metadata:(NSDictionary *)metadata
                     completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock {
    (void)imageRef;
    (void)metadata;
    LC32InvokeWriteCompletionBlock(completionBlock);
}

- (void)writeImageDataToSavedPhotosAlbum:(NSData *)imageData
                                metadata:(NSDictionary *)metadata
                         completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock {
    (void)imageData;
    (void)metadata;
    LC32InvokeWriteCompletionBlock(completionBlock);
}

- (void)writeVideoAtPathToSavedPhotosAlbum:(NSURL *)videoPathURL
                           completionBlock:(void (^)(NSURL *assetURL, NSError *error))completionBlock {
    (void)videoPathURL;
    LC32InvokeWriteCompletionBlock(completionBlock);
}

- (BOOL)videoAtPathIsCompatibleWithSavedPhotosAlbum:(NSURL *)videoPathURL {
    (void)videoPathURL;
    return NO;
}

@end
