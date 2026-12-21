#import <GameKit/GameKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#if !__has_feature(objc_arc)
#include <Block.h>
#endif

static const void *kLC32AuthenticateHandlerKey = &kLC32AuthenticateHandlerKey;

/*
 * Native GameKit is available to the host, but forwarding a guest block to
 * it requires a dedicated ARM32/ARM64 block ABI bridge.  Keep legacy games
 * running without Game Center until that bridge exists: finish authentication
 * locally as unavailable and ensure block-taking leaderboard fallbacks stay
 * entirely in guest code.
 */
@implementation GKLocalPlayer (LC32BlockCompatibility)

- (void)setAuthenticateHandler:(void (^)(UIViewController *, NSError *))handler {
#if __has_feature(objc_arc)
    void (^copied)(UIViewController *, NSError *) =
        handler ? [handler copy] : nil;
#else
    void (^copied)(UIViewController *, NSError *) =
        handler ? Block_copy(handler) : nil;
#endif
    objc_setAssociatedObject(self, kLC32AuthenticateHandlerKey,
        copied, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if(copied) {
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = [NSError errorWithDomain:@"GKErrorDomain"
                                                 code:2
                                             userInfo:nil];
            copied(nil, error);
        });
#if !__has_feature(objc_arc)
        Block_release(copied);
#endif
    }
}

- (BOOL)isAuthenticated {
    return NO;
}

- (void)loadDefaultLeaderboardCategoryIDWithCompletionHandler:
        (void (^)(NSString *, NSError *))completionHandler {
    if(completionHandler) completionHandler(nil, nil);
}

- (void)loadDefaultLeaderboardIdentifierWithCompletionHandler:
        (void (^)(NSString *, NSError *))completionHandler {
    if(completionHandler) completionHandler(nil, nil);
}

@end
