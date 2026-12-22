#import <NewsstandKit/NewsstandKit.h>
#import <Foundation/Foundation+LC32.h>

/*
 * Keep guest exports at stable ARM32 addresses without loading the removed
 * host NewsstandKit framework, and provide guest-only compatibility stubs.
 * Compiled under MRC.
 */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

LC32_CONST_STR_DECL(NSString *const NKIssueDownloadCompletedNotification)

__attribute__((constructor)) static void LC32InitializeNewsstandKitConstants(void) {
    LC32_CONST_STR_INIT(NKIssueDownloadCompletedNotification);
}

@implementation NKLibrary

+ (NKLibrary *)sharedLibrary {
    static NKLibrary *sLibrary = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLibrary = [[NKLibrary alloc] init];
    });
    return sLibrary;
}

- (NSArray *)issues {
    return @[];
}

- (NSArray *)downloadingAssets {
    return @[];
}

- (NKIssue *)currentlyReadingIssue {
    return nil;
}

- (void)setCurrentlyReadingIssue:(NKIssue *)issue {
    (void)issue;
}

- (NKIssue *)issueWithName:(NSString *)name {
    (void)name;
    return nil;
}

- (NKIssue *)addIssueWithName:(NSString *)name date:(NSDate *)date {
    (void)name;
    (void)date;
    return nil;
}

- (void)removeIssue:(NKIssue *)issue {
    (void)issue;
}

@end

@implementation NKIssue

- (NSArray *)downloadingAssets {
    return @[];
}

- (NSURL *)contentURL {
    return nil;
}

- (NKIssueContentStatus)status {
    return NKIssueContentStatusNone;
}

- (NSString *)name {
    return nil;
}

- (NSDate *)date {
    return nil;
}

- (NKAssetDownload *)addAssetWithRequest:(NSURLRequest *)request {
    (void)request;
    return nil;
}

@end

@implementation NKAssetDownload

- (NKIssue *)issue {
    return nil;
}

- (NSString *)identifier {
    return nil;
}

- (NSDictionary *)userInfo {
    return nil;
}

- (void)setUserInfo:(NSDictionary *)userInfo {
    (void)userInfo;
}

- (NSURLRequest *)URLRequest {
    return nil;
}

- (NSURLConnection *)downloadWithDelegate:
        (id<NSURLConnectionDownloadDelegate>)delegate {
    (void)delegate;
    return nil;
}

@end

#pragma clang diagnostic pop
