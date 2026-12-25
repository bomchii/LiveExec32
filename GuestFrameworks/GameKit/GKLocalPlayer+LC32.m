#import <GameKit/GameKit.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>
#include <stdlib.h>
#include <string.h>
#if !__has_feature(objc_arc)
#include <Block.h>
#endif

static const void *kLC32AuthenticateHandlerKey = &kLC32AuthenticateHandlerKey;
static NSString *const kLC32LocalPlayerIDDefaultsKey =
    @"LC32GameCenterLocalPlayerID";
static NSString *const kLC32LocalPlayerAliasDefaultsKey =
    @"LC32GameCenterLocalAlias";

static BOOL LC32GameCenterLocalAuthEnabled(void) {
    const char *env = getenv("LC32_GAMECENTER_LOCAL_AUTH");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

static NSString *LC32LocalPlayerID(void) {
    static NSString *cachedPlayerID;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *stored = [defaults stringForKey:kLC32LocalPlayerIDDefaultsKey];
        if(!stored.length) {
            stored = @"G:LC32LOCAL";
            [defaults setObject:stored forKey:kLC32LocalPlayerIDDefaultsKey];
            [defaults synchronize];
        }
        cachedPlayerID = [stored copy];
    });
    return cachedPlayerID;
}

static NSString *LC32LocalPlayerAlias(void) {
    static NSString *cachedAlias;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        NSString *stored =
            [defaults stringForKey:kLC32LocalPlayerAliasDefaultsKey];
        if(!stored.length) {
            stored = @"Player";
            [defaults setObject:stored
                         forKey:kLC32LocalPlayerAliasDefaultsKey];
            [defaults synchronize];
        }
        cachedAlias = [stored copy];
    });
    return cachedAlias;
}

/*
 * Native GameKit is available to the host, but forwarding a guest block to
 * it requires a dedicated ARM32/ARM64 block ABI bridge.  Keep legacy games
 * running without Game Center until that bridge exists: finish authentication
 * locally as unavailable (or authenticated under LC32_GAMECENTER_LOCAL_AUTH=1)
 * and ensure block-taking leaderboard fallbacks stay entirely in guest code.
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
        const BOOL localAuth = LC32GameCenterLocalAuthEnabled();
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = localAuth
                ? nil
                : [NSError errorWithDomain:@"GKErrorDomain"
                                      code:6 /* GKErrorNotAuthenticated */
                                  userInfo:nil];
            copied(nil, error);
        });
#if !__has_feature(objc_arc)
        Block_release(copied);
#endif
    }
}

- (BOOL)isAuthenticated {
    return LC32GameCenterLocalAuthEnabled();
}

- (NSString *)playerID {
    if(LC32GameCenterLocalAuthEnabled()) {
        return LC32LocalPlayerID();
    }
    return nil;
}

- (NSString *)alias {
    if(LC32GameCenterLocalAuthEnabled()) {
        return LC32LocalPlayerAlias();
    }
    return nil;
}

- (NSString *)displayName {
    if(LC32GameCenterLocalAuthEnabled()) {
        return LC32LocalPlayerAlias();
    }
    return nil;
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
