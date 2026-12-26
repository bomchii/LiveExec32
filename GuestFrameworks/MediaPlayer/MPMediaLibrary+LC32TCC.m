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

@interface MPMediaQuery : NSObject <NSCopying, NSSecureCoding> {
@private
    NSSet *_filterPredicates;
    NSInteger _groupingType;
}
@property(nonatomic, retain) NSSet *filterPredicates;
@property(nonatomic, readonly) NSArray *items;
@property(nonatomic, readonly) NSArray *collections;
@property(nonatomic, assign) NSInteger groupingType;
@property(nonatomic, readonly) NSArray *itemSections;
@property(nonatomic, readonly) NSArray *collectionSections;

+ (MPMediaQuery *)albumsQuery;
+ (MPMediaQuery *)artistsQuery;
+ (MPMediaQuery *)songsQuery;
+ (MPMediaQuery *)playlistsQuery;
+ (MPMediaQuery *)podcastsQuery;
+ (MPMediaQuery *)audiobooksQuery;
+ (MPMediaQuery *)compilationsQuery;
+ (MPMediaQuery *)composersQuery;
+ (MPMediaQuery *)genresQuery;
- (instancetype)initWithFilterPredicates:(NSSet *)filterPredicates;
- (void)addFilterPredicate:(id)predicate;
- (void)removeFilterPredicate:(id)predicate;
@end

@implementation MPMediaQuery

+ (BOOL)supportsSecureCoding { return YES; }

+ (MPMediaQuery *)albumsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)artistsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)songsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)playlistsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)podcastsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)audiobooksQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)compilationsQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)composersQuery { return [[[self alloc] init] autorelease]; }
+ (MPMediaQuery *)genresQuery { return [[[self alloc] init] autorelease]; }

- (instancetype)initWithFilterPredicates:(NSSet *)filterPredicates {
    self = [super init];
    if(self) {
        _filterPredicates = [filterPredicates copy];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    (void)coder;
    return [super init];
}

- (void)encodeWithCoder:(NSCoder *)coder {
    (void)coder;
}

- (id)copyWithZone:(NSZone *)zone {
    MPMediaQuery *copy = [[[self class] allocWithZone:zone] init];
    copy->_filterPredicates = [_filterPredicates copy];
    copy->_groupingType = _groupingType;
    return copy;
}

- (void)dealloc {
    [_filterPredicates release];
    [super dealloc];
}

- (NSSet *)filterPredicates { return _filterPredicates; }
- (void)setFilterPredicates:(NSSet *)filterPredicates {
    if(_filterPredicates != filterPredicates) {
        [_filterPredicates release];
        _filterPredicates = [filterPredicates copy];
    }
}

- (NSInteger)groupingType { return _groupingType; }
- (void)setGroupingType:(NSInteger)groupingType { _groupingType = groupingType; }

- (NSArray *)items { return @[]; }
- (NSArray *)collections { return @[]; }
- (NSArray *)itemSections { return @[]; }
- (NSArray *)collectionSections { return @[]; }

- (void)addFilterPredicate:(id)predicate { (void)predicate; }
- (void)removeFilterPredicate:(id)predicate { (void)predicate; }

@end

/*
 * Guest-only TCC-safe stub for MPMediaPickerController.
 * Inherits from NSObject because guest MediaPlayer does not link UIKit.
 */
@interface MPMediaPickerController : NSObject {
@private
    NSUInteger _mediaTypes;
    id _delegate;
    BOOL _allowsPickingMultipleItems;
    BOOL _showsCloudItems;
    BOOL _showsItemsWithProtectedAssets;
    NSString *_prompt;
}
@property(nonatomic, readonly) NSUInteger mediaTypes;
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) BOOL allowsPickingMultipleItems;
@property(nonatomic, assign) BOOL showsCloudItems;
@property(nonatomic, assign) BOOL showsItemsWithProtectedAssets;
@property(nonatomic, copy) NSString *prompt;

- (instancetype)initWithMediaTypes:(NSUInteger)mediaTypes;
@end

@implementation MPMediaPickerController

- (instancetype)init {
    return [self initWithMediaTypes:0xff];
}

- (instancetype)initWithMediaTypes:(NSUInteger)mediaTypes {
    self = [super init];
    if(self) {
        _mediaTypes = mediaTypes;
    }
    return self;
}

- (void)dealloc {
    [_prompt release];
    [super dealloc];
}

- (NSUInteger)mediaTypes { return _mediaTypes; }
- (id)delegate { return _delegate; }
- (void)setDelegate:(id)delegate { _delegate = delegate; }
- (BOOL)allowsPickingMultipleItems { return _allowsPickingMultipleItems; }
- (void)setAllowsPickingMultipleItems:(BOOL)allows { _allowsPickingMultipleItems = allows; }
- (BOOL)showsCloudItems { return _showsCloudItems; }
- (void)setShowsCloudItems:(BOOL)shows { _showsCloudItems = shows; }
- (BOOL)showsItemsWithProtectedAssets { return _showsItemsWithProtectedAssets; }
- (void)setShowsItemsWithProtectedAssets:(BOOL)shows { _showsItemsWithProtectedAssets = shows; }
- (NSString *)prompt { return _prompt; }
- (void)setPrompt:(NSString *)prompt {
    if(_prompt != prompt) {
        [_prompt release];
        _prompt = [prompt copy];
    }
}

@end
