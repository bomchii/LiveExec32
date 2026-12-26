#import <CoreData/CoreData.h>
#import <LC32/LC32.h>

/*
 * Guest bridge for CoreData's private _NSDefaultSectionInfo class returned by
 * NSFetchedResultsController.sections. Ensures LC32HostToGuestClass resolves a
 * real guest class implementing <NSFetchedResultsSectionInfo> instead of
 * falling back to NSObject.
 * Compiled under MRC.
 */

@interface _NSDefaultSectionInfo : NSObject <NSFetchedResultsSectionInfo>
@end

@implementation _NSDefaultSectionInfo

- (NSString *)name {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self,
        LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

- (NSString *)indexTitle {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self,
        LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

- (NSUInteger)numberOfObjects {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return (NSUInteger)LC32InvokeHostSelector(
        self.host_self,
        LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0);
}

- (NSArray *)objects {
    static uint64_t hostSelector __attribute__((aligned(8)));
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self,
        LC32CachedHostSelector(&hostSelector, _cmd, NO),
        (uint64_t)0));
}

@end
