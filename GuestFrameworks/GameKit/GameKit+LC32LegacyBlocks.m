#import <GameKit/GameKit.h>
#import <LC32/LC32.h>
#import <dispatch/dispatch.h>
#include <stdlib.h>
#include <string.h>
#if !__has_feature(objc_arc)
#include <Block.h>
#endif

static BOOL LC32GameKitLocalAuthEnabled(void) {
    const char *env = getenv("LC32_GAMECENTER_LOCAL_AUTH");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

static NSString *const kLC32AchievementsDefaultsKey =
    @"LC32GameCenterAchievements";
static NSString *const kLC32ScoresDefaultsKey =
    @"LC32GameCenterScores";

/*
 * Some games built with early Apple LLVM versions set BLOCK_HAS_SIGNATURE on
 * these callbacks while leaving the descriptor's signature pointer null.
 * GameKit already specifies each callback ABI, so capture the legacy block in
 * a current-compiler wrapper whose descriptor the generic host bridge can
 * parse.  Invoking the captured block in guest code does not inspect its
 * descriptor, and the wrapper's copy helper preserves its normal lifetime.
 */

static void LC32GameKitInvokeCompletion(
        void (^completionHandler)(NSError *error), NSError *error) {
    if(!completionHandler) return;
#if __has_feature(objc_arc)
    void (^copied)(NSError *) = [completionHandler copy];
    NSError *retainedError = error;
#else
    void (^copied)(NSError *) = Block_copy(completionHandler);
    NSError *retainedError = [error retain];
#endif
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(retainedError);
#if !__has_feature(objc_arc)
        [retainedError release];
        Block_release(copied);
#endif
    });
}

static void LC32GameKitInvokeArrayCompletion(
        void (^completionHandler)(NSArray *items, NSError *error),
        NSArray *items, NSError *error) {
    if(!completionHandler) return;
#if __has_feature(objc_arc)
    void (^copied)(NSArray *, NSError *) = [completionHandler copy];
    NSArray *retainedItems = items;
    NSError *retainedError = error;
#else
    void (^copied)(NSArray *, NSError *) = Block_copy(completionHandler);
    NSArray *retainedItems = [items retain];
    NSError *retainedError = [error retain];
#endif
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(retainedItems, retainedError);
#if !__has_feature(objc_arc)
        [retainedItems release];
        [retainedError release];
        Block_release(copied);
#endif
    });
}

static void LC32GameKitInvokeNotAuthenticated(
        void (^completionHandler)(NSError *error)) {
    NSError *error = [NSError errorWithDomain:@"GKErrorDomain"
                                         code:6 /* GKErrorNotAuthenticated */
                                     userInfo:nil];
    LC32GameKitInvokeCompletion(completionHandler, error);
}

static void LC32GameKitInvokeNotAuthenticatedArray(
        void (^completionHandler)(NSArray *items, NSError *error)) {
    NSError *error = [NSError errorWithDomain:@"GKErrorDomain"
                                         code:6 /* GKErrorNotAuthenticated */
                                     userInfo:nil];
    LC32GameKitInvokeArrayCompletion(completionHandler, nil, error);
}

static void LC32GameKitPersistAchievements(NSArray *achievements) {
    if(!achievements.count) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *existing =
        [defaults dictionaryForKey:kLC32AchievementsDefaultsKey];
    NSMutableDictionary *stored = existing
        ? [existing mutableCopy]
        : [[NSMutableDictionary alloc] init];
    for(id item in achievements) {
        if(![item isKindOfClass:[GKAchievement class]]) continue;
        GKAchievement *achievement = (GKAchievement *)item;
        NSString *identifier = achievement.identifier;
        if(!identifier.length) continue;
        double current = achievement.percentComplete;
        NSNumber *prev = [stored objectForKey:identifier];
        if(!prev || current > prev.doubleValue) {
            [stored setObject:@(current) forKey:identifier];
        }
    }
    [defaults setObject:stored forKey:kLC32AchievementsDefaultsKey];
    [defaults synchronize];
#if !__has_feature(objc_arc)
    [stored release];
#endif
}

static void LC32GameKitPersistScores(NSArray *scores) {
    if(!scores.count) return;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSDictionary *existing =
        [defaults dictionaryForKey:kLC32ScoresDefaultsKey];
    NSMutableDictionary *stored = existing
        ? [existing mutableCopy]
        : [[NSMutableDictionary alloc] init];
    for(id item in scores) {
        if(![item isKindOfClass:[GKScore class]]) continue;
        GKScore *score = (GKScore *)item;
        NSString *identifier = score.leaderboardIdentifier;
        if(!identifier.length) continue;
        int64_t current = score.value;
        NSNumber *prev = [stored objectForKey:identifier];
        if(!prev || current > prev.longLongValue) {
            [stored setObject:@(current) forKey:identifier];
        }
    }
    [defaults setObject:stored forKey:kLC32ScoresDefaultsKey];
    [defaults synchronize];
#if !__has_feature(objc_arc)
    [stored release];
#endif
}

@implementation GKAchievement (LC32LegacyBlockCompatibility)

+ (void)loadAchievementsWithCompletionHandler:
        (void (^)(NSArray<GKAchievement *> *achievements,
                  NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        NSDictionary *stored = [[NSUserDefaults standardUserDefaults]
            dictionaryForKey:kLC32AchievementsDefaultsKey];
        NSMutableArray *result = [[NSMutableArray alloc] init];
        for(NSString *identifier in stored) {
            NSNumber *percent = [stored objectForKey:identifier];
            if(![percent isKindOfClass:[NSNumber class]]) continue;
            GKAchievement *achievement =
                [[GKAchievement alloc] initWithIdentifier:identifier];
            if(!achievement) continue;
            achievement.percentComplete = percent.doubleValue;
            [result addObject:achievement];
#if !__has_feature(objc_arc)
            [achievement release];
#endif
        }
        LC32GameKitInvokeArrayCompletion(completionHandler, result, nil);
#if !__has_feature(objc_arc)
        [result release];
#endif
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticatedArray(completionHandler);
        return;
    }

    void (^typedHandler)(NSArray *, NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSArray *achievements, NSError *error) {
            completionHandler(achievements, error);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

+ (void)reportAchievements:(NSArray<GKAchievement *> *)achievements
     withCompletionHandler:(void (^)(NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        LC32GameKitPersistAchievements(achievements);
        LC32GameKitInvokeCompletion(completionHandler, nil);
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticated(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSError *error) {
            completionHandler(error);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [achievements host_self], [typedHandler host_self], (uint64_t)0);
}

- (void)reportAchievementWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        LC32GameKitPersistAchievements(@[self]);
        LC32GameKitInvokeCompletion(completionHandler, nil);
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticated(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSError *error) {
            completionHandler(error);
        };
    }

    /* Modern GameKit replaces the deprecated instance API with this batch
     * class method.  Preserve the legacy one-achievement behavior. */
    [GKAchievement reportAchievements:@[self]
                 withCompletionHandler:typedHandler];
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    NSString *identifier = [coder decodeObjectForKey:@"identifier"];
    self = identifier ? [self initWithIdentifier:identifier] : [self init];
    if(self) {
        if([coder containsValueForKey:@"percentComplete"]) {
            self.percentComplete = [coder decodeDoubleForKey:@"percentComplete"];
        }
        if([coder containsValueForKey:@"showsCompletionBanner"]) {
            self.showsCompletionBanner =
                [coder decodeBoolForKey:@"showsCompletionBanner"];
        }
    }
    return self;
}

- (void)encodeWithCoder:(NSCoder *)coder {
    if(self.identifier) {
        [coder encodeObject:self.identifier forKey:@"identifier"];
    }
    [coder encodeDouble:self.percentComplete forKey:@"percentComplete"];
    [coder encodeBool:self.showsCompletionBanner
               forKey:@"showsCompletionBanner"];
    if(self.lastReportedDate) {
        [coder encodeObject:self.lastReportedDate forKey:@"lastReportedDate"];
    }
    [coder encodeBool:self.isCompleted forKey:@"completed"];
}

@end

@implementation GKLeaderboard (LC32LegacyPropertyCompatibility)

- (NSString *)category {
    return self.identifier;
}

- (void)setCategory:(NSString *)category {
    self.identifier = category;
}

- (void)loadScoresWithCompletionHandler:
        (void (^)(NSArray<GKScore *> *scores,
                  NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        NSString *identifier = self.identifier;
        NSDictionary *stored = [[NSUserDefaults standardUserDefaults]
            dictionaryForKey:kLC32ScoresDefaultsKey];
        NSMutableArray *result = [[NSMutableArray alloc] init];
        if(identifier.length) {
            NSNumber *val = [stored objectForKey:identifier];
            if([val isKindOfClass:[NSNumber class]]) {
                GKScore *score =
                    [[GKScore alloc] initWithLeaderboardIdentifier:identifier];
                if(score) {
                    score.value = val.longLongValue;
                    [result addObject:score];
#if !__has_feature(objc_arc)
                    [score release];
#endif
                }
            }
        } else {
            for(NSString *key in stored) {
                NSNumber *val = [stored objectForKey:key];
                if(![val isKindOfClass:[NSNumber class]]) continue;
                GKScore *score =
                    [[GKScore alloc] initWithLeaderboardIdentifier:key];
                if(score) {
                    score.value = val.longLongValue;
                    [result addObject:score];
#if !__has_feature(objc_arc)
                    [score release];
#endif
                }
            }
        }
        LC32GameKitInvokeArrayCompletion(completionHandler, result, nil);
#if !__has_feature(objc_arc)
        [result release];
#endif
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticatedArray(completionHandler);
        return;
    }

    void (^typedHandler)(NSArray *, NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSArray *scores, NSError *error) {
            completionHandler(scores, error);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end

@implementation GKScore (LC32LegacyPropertyCompatibility)

+ (void)reportScores:(NSArray<GKScore *> *)scores
    withCompletionHandler:(void (^)(NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        LC32GameKitPersistScores(scores);
        LC32GameKitInvokeCompletion(completionHandler, nil);
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticated(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSError *error) {
            completionHandler(error);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [scores host_self], [typedHandler host_self], (uint64_t)0);
}

- (NSString *)category {
    return self.leaderboardIdentifier;
}

- (void)setCategory:(NSString *)category {
    self.leaderboardIdentifier = category;
}

- (void)reportScoreWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        LC32GameKitPersistScores(@[self]);
        LC32GameKitInvokeCompletion(completionHandler, nil);
        return;
    }
    if(![GKLocalPlayer localPlayer].isAuthenticated) {
        LC32GameKitInvokeNotAuthenticated(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSError *error) {
            completionHandler(error);
        };
    }
    [GKScore reportScores:@[self] withCompletionHandler:typedHandler];
}

@end

@implementation GKLocalPlayer (LC32LegacyBlockCompatibility)

- (void)authenticateWithCompletionHandler:
        (void (^)(NSError *error))completionHandler {
    if(LC32GameKitLocalAuthEnabled()) {
        LC32GameKitInvokeCompletion(completionHandler, nil);
        return;
    }
    if(!self.isAuthenticated) {
        LC32GameKitInvokeNotAuthenticated(completionHandler);
        return;
    }

    void (^typedHandler)(NSError *) = nil;
    if(completionHandler) {
        typedHandler = ^(NSError *error) {
            completionHandler(error);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end

@implementation GKMatchmaker (LC32LegacyBlockCompatibility)

- (void)setInviteHandler:
        (void (^)(GKInvite *acceptedInvite,
                  NSArray *playerIDsToInvite))inviteHandler {
    void (^typedHandler)(GKInvite *, NSArray *) = nil;
    if(inviteHandler) {
        typedHandler = ^(GKInvite *acceptedInvite,
                         NSArray *playerIDsToInvite) {
            inviteHandler(acceptedInvite, playerIDsToInvite);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end

@implementation GKVoiceChat (LC32LegacyBlockCompatibility)

- (void)setPlayerStateUpdateHandler:
        (void (^)(NSString *playerID,
                  GKVoiceChatPlayerState state))playerStateUpdateHandler {
    void (^typedHandler)(NSString *, GKVoiceChatPlayerState) = nil;
    if(playerStateUpdateHandler) {
        typedHandler = ^(NSString *playerID, GKVoiceChatPlayerState state) {
            playerStateUpdateHandler(playerID, state);
        };
    }

    static uint64_t hostCommand __attribute__((aligned(8)));
    LC32InvokeHostSelector(
        self.host_self, LC32CachedHostSelector(&hostCommand, _cmd, NO),
        [typedHandler host_self], (uint64_t)0);
}

@end
