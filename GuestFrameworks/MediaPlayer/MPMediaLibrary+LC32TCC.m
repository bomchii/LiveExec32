#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stub for MPMediaLibrary.
 * Reports Denied authorization without touching the host media library daemon.
 * Compiled under MRC.
 */

enum {
    LC32MPMediaLibraryAuthorizationStatusDenied = 1,
};

@interface MPMediaLibrary : NSObject

+ (MPMediaLibrary *)defaultMediaLibrary;
+ (NSInteger)authorizationStatus;
+ (void)requestAuthorization:(void (^)(NSInteger status))handler;

- (NSDate *)lastModifiedDate;
- (void)beginGeneratingLibraryChangeNotifications;
- (void)endGeneratingLibraryChangeNotifications;
- (void)addItemWithProductID:(NSString *)productID
           completionHandler:(void (^)(NSArray *entities, NSError *error))completionHandler;
- (BOOL)hasMedia;
- (BOOL)hasSongs;
- (BOOL)hasAlbums;
- (BOOL)hasArtists;
- (BOOL)hasPlaylists;
- (BOOL)hasPodcasts;
- (BOOL)hasVideos;
- (BOOL)hasMovies;
- (BOOL)hasTVShows;
- (BOOL)hasMusicVideos;

@end

@implementation MPMediaLibrary

+ (MPMediaLibrary *)defaultMediaLibrary {
    static MPMediaLibrary *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[MPMediaLibrary alloc] init];
    });
    return shared;
}

+ (NSInteger)authorizationStatus {
    return LC32MPMediaLibraryAuthorizationStatusDenied;
}

+ (void)requestAuthorization:(void (^)(NSInteger status))handler {
    if(!handler) return;
    void (^copied)(NSInteger) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32MPMediaLibraryAuthorizationStatusDenied);
        Block_release(copied);
    });
}

- (NSDate *)lastModifiedDate {
    return [NSDate dateWithTimeIntervalSince1970:0];
}

- (void)beginGeneratingLibraryChangeNotifications {
}

- (void)endGeneratingLibraryChangeNotifications {
}

- (void)addItemWithProductID:(NSString *)productID
           completionHandler:(void (^)(NSArray *entities, NSError *error))completionHandler {
    (void)productID;
    if(!completionHandler) return;
    void (^copied)(NSArray *, NSError *) = Block_copy(completionHandler);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:@"MPErrorDomain"
                                             code:1 /* MPErrorPermissionDenied */
                                         userInfo:@{
            NSLocalizedDescriptionKey: @"Media library access is denied"
        }];
        copied(@[], error);
        Block_release(copied);
    });
}

- (BOOL)hasMedia { return NO; }
- (BOOL)hasSongs { return NO; }
- (BOOL)hasAlbums { return NO; }
- (BOOL)hasArtists { return NO; }
- (BOOL)hasPlaylists { return NO; }
- (BOOL)hasPodcasts { return NO; }
- (BOOL)hasVideos { return NO; }
- (BOOL)hasMovies { return NO; }
- (BOOL)hasTVShows { return NO; }
- (BOOL)hasMusicVideos { return NO; }

@end
