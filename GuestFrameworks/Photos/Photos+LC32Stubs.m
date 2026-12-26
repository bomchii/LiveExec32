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

@interface PHObject : NSObject
@property(nonatomic, readonly) NSString *localIdentifier;
@end

@implementation PHObject
- (NSString *)localIdentifier { return @""; }
@end

@interface PHCollection : PHObject
@property(nonatomic, readonly) BOOL canContainAssets;
@property(nonatomic, readonly) BOOL canContainCollections;
@property(nonatomic, readonly) NSString *localizedTitle;
- (BOOL)canPerformEditOperation:(NSInteger)anOperation;
+ (id)fetchCollectionsInCollectionList:(id)collectionList options:(id)options;
+ (id)fetchTopLevelUserCollectionsWithOptions:(id)options;
@end

@implementation PHCollection
- (BOOL)canContainAssets { return NO; }
- (BOOL)canContainCollections { return NO; }
- (NSString *)localizedTitle { return @""; }
- (BOOL)canPerformEditOperation:(NSInteger)anOperation {
    (void)anOperation;
    return NO;
}
+ (id)fetchCollectionsInCollectionList:(id)collectionList options:(id)options {
    (void)collectionList; (void)options;
    return nil;
}
+ (id)fetchTopLevelUserCollectionsWithOptions:(id)options {
    (void)options;
    return nil;
}
@end

@interface PHAsset : PHObject
@property(nonatomic, readonly) NSInteger mediaType;
@property(nonatomic, readonly) NSUInteger mediaSubtypes;
@property(nonatomic, readonly) NSUInteger pixelWidth;
@property(nonatomic, readonly) NSUInteger pixelHeight;
@property(nonatomic, readonly) NSDate *creationDate;
@property(nonatomic, readonly) NSDate *modificationDate;
@property(nonatomic, readonly) NSTimeInterval duration;
@property(nonatomic, readonly, getter=isHidden) BOOL hidden;
@property(nonatomic, readonly, getter=isFavorite) BOOL favorite;
- (BOOL)canPerformEditOperation:(NSInteger)editOperation;
+ (id)fetchAssetsInAssetCollection:(id)assetCollection options:(id)options;
+ (id)fetchAssetsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options;
+ (id)fetchAssetsWithMediaType:(NSInteger)mediaType options:(id)options;
+ (id)fetchAssetsWithOptions:(id)options;
@end

@implementation PHAsset
- (NSInteger)mediaType { return 0; }
- (NSUInteger)mediaSubtypes { return 0; }
- (NSUInteger)pixelWidth { return 0; }
- (NSUInteger)pixelHeight { return 0; }
- (NSDate *)creationDate { return nil; }
- (NSDate *)modificationDate { return nil; }
- (NSTimeInterval)duration { return 0.0; }
- (BOOL)isHidden { return NO; }
- (BOOL)isFavorite { return NO; }
- (BOOL)canPerformEditOperation:(NSInteger)editOperation {
    (void)editOperation;
    return NO;
}
+ (id)fetchAssetsInAssetCollection:(id)assetCollection options:(id)options {
    (void)assetCollection; (void)options;
    return nil;
}
+ (id)fetchAssetsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options {
    (void)identifiers; (void)options;
    return nil;
}
+ (id)fetchAssetsWithMediaType:(NSInteger)mediaType options:(id)options {
    (void)mediaType; (void)options;
    return nil;
}
+ (id)fetchAssetsWithOptions:(id)options {
    (void)options;
    return nil;
}
@end

@interface PHAssetCollection : PHCollection
@property(nonatomic, readonly) NSInteger assetCollectionType;
@property(nonatomic, readonly) NSInteger assetCollectionSubtype;
@property(nonatomic, readonly) NSUInteger estimatedAssetCount;
+ (id)fetchAssetCollectionsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options;
+ (id)fetchAssetCollectionsWithType:(NSInteger)type
                            subtype:(NSInteger)subtype
                            options:(id)options;
+ (id)fetchAssetCollectionsContainingAsset:(id)asset
                                  withType:(NSInteger)type
                                   options:(id)options;
@end

@implementation PHAssetCollection
- (NSInteger)assetCollectionType { return 1; }
- (NSInteger)assetCollectionSubtype { return 2; }
- (NSUInteger)estimatedAssetCount { return 0; }
+ (id)fetchAssetCollectionsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options {
    (void)identifiers; (void)options;
    return nil;
}
+ (id)fetchAssetCollectionsWithType:(NSInteger)type
                            subtype:(NSInteger)subtype
                            options:(id)options {
    (void)type; (void)subtype; (void)options;
    return nil;
}
+ (id)fetchAssetCollectionsContainingAsset:(id)asset
                                  withType:(NSInteger)type
                                   options:(id)options {
    (void)asset; (void)type; (void)options;
    return nil;
}
@end

@interface PHCollectionList : PHCollection
@property(nonatomic, readonly) NSInteger collectionListType;
@property(nonatomic, readonly) NSInteger collectionListSubtype;
+ (id)fetchCollectionListsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options;
+ (id)fetchCollectionListsWithType:(NSInteger)collectionListType
                           subtype:(NSInteger)subtype
                           options:(id)options;
+ (id)fetchCollectionListsContainingCollection:(id)collection options:(id)options;
@end

@implementation PHCollectionList
- (NSInteger)collectionListType { return 1; }
- (NSInteger)collectionListSubtype { return 1; }
+ (id)fetchCollectionListsWithLocalIdentifiers:(NSArray *)identifiers options:(id)options {
    (void)identifiers; (void)options;
    return nil;
}
+ (id)fetchCollectionListsWithType:(NSInteger)collectionListType
                           subtype:(NSInteger)subtype
                           options:(id)options {
    (void)collectionListType; (void)subtype; (void)options;
    return nil;
}
+ (id)fetchCollectionListsContainingCollection:(id)collection options:(id)options {
    (void)collection; (void)options;
    return nil;
}
@end

@interface PHImageManager : NSObject
+ (PHImageManager *)defaultManager;
- (int32_t)requestImageForAsset:(id)asset
                     targetSize:(struct { double w; double h; })targetSize
                    contentMode:(NSInteger)contentMode
                        options:(id)options
                  resultHandler:(void (^)(id result, NSDictionary *info))resultHandler;
- (int32_t)requestImageDataForAsset:(id)asset
                            options:(id)options
                      resultHandler:(void (^)(NSData *imageData, NSString *dataUTI, NSInteger orientation, NSDictionary *info))resultHandler;
- (int32_t)requestImageDataAndOrientationForAsset:(id)asset
                                          options:(id)options
                                    resultHandler:(void (^)(NSData *imageData, NSString *dataUTI, NSInteger orientation, NSDictionary *info))resultHandler;
- (void)cancelImageRequest:(int32_t)requestID;
@end

@implementation PHImageManager

+ (PHImageManager *)defaultManager {
    static PHImageManager *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[PHImageManager alloc] init];
    });
    return shared;
}

- (int32_t)requestImageForAsset:(id)asset
                     targetSize:(struct { double w; double h; })targetSize
                    contentMode:(NSInteger)contentMode
                        options:(id)options
                  resultHandler:(void (^)(id result, NSDictionary *info))resultHandler {
    (void)asset; (void)targetSize; (void)contentMode; (void)options;
    if(resultHandler) {
        void (^copied)(id, NSDictionary *) = Block_copy(resultHandler);
        dispatch_async(dispatch_get_main_queue(), ^{
            copied(nil, @{@"PHImageErrorKey": LC32PhotosDeniedError()});
            Block_release(copied);
        });
    }
    return 0;
}

- (int32_t)requestImageDataForAsset:(id)asset
                            options:(id)options
                      resultHandler:(void (^)(NSData *, NSString *, NSInteger, NSDictionary *))resultHandler {
    (void)asset; (void)options;
    if(resultHandler) {
        void (^copied)(NSData *, NSString *, NSInteger, NSDictionary *) = Block_copy(resultHandler);
        dispatch_async(dispatch_get_main_queue(), ^{
            copied(nil, nil, 0, @{@"PHImageErrorKey": LC32PhotosDeniedError()});
            Block_release(copied);
        });
    }
    return 0;
}

- (int32_t)requestImageDataAndOrientationForAsset:(id)asset
                                          options:(id)options
                                    resultHandler:(void (^)(NSData *, NSString *, NSInteger, NSDictionary *))resultHandler {
    return [self requestImageDataForAsset:asset options:options resultHandler:resultHandler];
}

- (void)cancelImageRequest:(int32_t)requestID {
    (void)requestID;
}

@end

@interface PHCachingImageManager : PHImageManager {
@private
    BOOL _allowsCachingHighQualityImages;
}
@property(nonatomic, assign) BOOL allowsCachingHighQualityImages;
- (void)startCachingImagesForAssets:(NSArray *)assets
                         targetSize:(struct { double w; double h; })targetSize
                        contentMode:(NSInteger)contentMode
                            options:(id)options;
- (void)stopCachingImagesForAssets:(NSArray *)assets
                        targetSize:(struct { double w; double h; })targetSize
                       contentMode:(NSInteger)contentMode
                           options:(id)options;
- (void)stopCachingImagesForAllAssets;
@end

@implementation PHCachingImageManager

- (BOOL)allowsCachingHighQualityImages {
    return _allowsCachingHighQualityImages;
}

- (void)setAllowsCachingHighQualityImages:(BOOL)allows {
    _allowsCachingHighQualityImages = allows;
}

- (void)startCachingImagesForAssets:(NSArray *)assets
                         targetSize:(struct { double w; double h; })targetSize
                        contentMode:(NSInteger)contentMode
                            options:(id)options {
    (void)assets; (void)targetSize; (void)contentMode; (void)options;
}

- (void)stopCachingImagesForAssets:(NSArray *)assets
                        targetSize:(struct { double w; double h; })targetSize
                       contentMode:(NSInteger)contentMode
                           options:(id)options {
    (void)assets; (void)targetSize; (void)contentMode; (void)options;
}

- (void)stopCachingImagesForAllAssets {
}

@end
