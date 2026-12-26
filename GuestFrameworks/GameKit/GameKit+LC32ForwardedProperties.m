#import <GameKit/GameKit.h>
#import <LC32/LC32.h>

/*
 * Forwarded GameKit properties live on internal backing objects on iOS 10+
 * and can be absent from class_copyMethodList captures. Bridge them directly
 * to the host object without guest-only synthesized storage.
 * Compiled under MRC with -Xclang -disable-objc-default-synthesize-properties.
 */

static inline id LC32GKGetObject(id self, uint64_t *cache, SEL cmd) {
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0));
}

static inline void LC32GKSetObject(id self, uint64_t *cache, SEL cmd, id val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        [val host_self], (uint64_t)0);
}

static inline BOOL LC32GKGetBool(id self, uint64_t *cache, SEL cmd) {
    return LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        (uint64_t)0) != 0;
}

static inline void LC32GKSetBool(id self, uint64_t *cache, SEL cmd, BOOL val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        (uint64_t)(val ? 1 : 0), (uint64_t)0);
}

static inline int64_t LC32GKGetInt64(id self, uint64_t *cache, SEL cmd) {
    return (int64_t)LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0);
}

static inline void LC32GKSetInt64(id self, uint64_t *cache, SEL cmd, int64_t val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        (uint64_t)val, (uint64_t)0);
}

static inline uint64_t LC32GKGetUInt64(id self, uint64_t *cache, SEL cmd) {
    return LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0);
}

static inline void LC32GKSetUInt64(id self, uint64_t *cache, SEL cmd, uint64_t val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        val, (uint64_t)0);
}

static inline NSInteger LC32GKGetInteger(id self, uint64_t *cache, SEL cmd) {
    return (NSInteger)LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0);
}

static inline void LC32GKSetInteger(id self, uint64_t *cache, SEL cmd, NSInteger val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        (uint64_t)(int64_t)val, (uint64_t)0);
}

static inline NSUInteger LC32GKGetUInteger(id self, uint64_t *cache, SEL cmd) {
    return (NSUInteger)LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0);
}

static inline void LC32GKSetUInteger(id self, uint64_t *cache, SEL cmd, NSUInteger val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        (uint64_t)val, (uint64_t)0);
}

static inline double LC32GKGetDouble(id self, uint64_t *cache, SEL cmd) {
    return LC32HostFloatingResult(LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO), (uint64_t)0));
}

static inline void LC32GKSetDouble(id self, uint64_t *cache, SEL cmd, double val) {
    LC32InvokeHostSelector(
        [self host_self], LC32CachedHostSelector(cache, cmd, NO),
        val, (uint64_t)0);
}

@implementation GKAchievement (LC32ForwardedProperties)

- (NSString *)identifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setIdentifier:(NSString *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (double)percentComplete {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetDouble(self, &c, _cmd);
}
- (void)setPercentComplete:(double)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetDouble(self, &c, _cmd, value);
}
- (BOOL)showsCompletionBanner {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetBool(self, &c, _cmd);
}
- (void)setShowsCompletionBanner:(BOOL)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetBool(self, &c, _cmd, value);
}
- (BOOL)isCompleted {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetBool(self, &c, _cmd);
}
- (NSDate *)lastReportedDate {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)playerID {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKPlayer *)player {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}

@end

@implementation GKAchievementDescription (LC32ForwardedProperties)

- (NSString *)identifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)groupIdentifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)title {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)achievedDescription {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)unachievedDescription {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSInteger)maximumPoints {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetInteger(self, &c, _cmd);
}
- (BOOL)isHidden {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetBool(self, &c, _cmd);
}
- (BOOL)isReplayable {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetBool(self, &c, _cmd);
}

@end

@implementation GKScore (LC32ForwardedProperties)

- (int64_t)value {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetInt64(self, &c, _cmd);
}
- (void)setValue:(int64_t)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetInt64(self, &c, _cmd, value);
}
- (NSString *)formattedValue {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)leaderboardIdentifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setLeaderboardIdentifier:(NSString *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (uint64_t)context {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInt64(self, &c, _cmd);
}
- (void)setContext:(uint64_t)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInt64(self, &c, _cmd, value);
}
- (NSDate *)date {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)playerID {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKPlayer *)player {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSInteger)rank {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetInteger(self, &c, _cmd);
}

@end

@implementation GKLeaderboard (LC32ForwardedProperties)

- (NSString *)identifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setIdentifier:(NSString *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (NSString *)groupIdentifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)title {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKLeaderboardTimeScope)timeScope {
    static uint64_t c __attribute__((aligned(8)));
    return (GKLeaderboardTimeScope)LC32GKGetInteger(self, &c, _cmd);
}
- (void)setTimeScope:(GKLeaderboardTimeScope)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetInteger(self, &c, _cmd, (NSInteger)value);
}
- (GKLeaderboardPlayerScope)playerScope {
    static uint64_t c __attribute__((aligned(8)));
    return (GKLeaderboardPlayerScope)LC32GKGetInteger(self, &c, _cmd);
}
- (void)setPlayerScope:(GKLeaderboardPlayerScope)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetInteger(self, &c, _cmd, (NSInteger)value);
}
- (NSUInteger)maxRange {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInteger(self, &c, _cmd);
}
- (NSArray *)scores {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKScore *)localPlayerScore {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (BOOL)isLoading {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetBool(self, &c, _cmd);
}

@end

@implementation GKLeaderboardSet (LC32ForwardedProperties)

- (NSString *)identifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)groupIdentifier {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)title {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}

@end

@implementation GKMatchRequest (LC32ForwardedProperties)

- (NSUInteger)minPlayers {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInteger(self, &c, _cmd);
}
- (void)setMinPlayers:(NSUInteger)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInteger(self, &c, _cmd, value);
}
- (NSUInteger)maxPlayers {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInteger(self, &c, _cmd);
}
- (void)setMaxPlayers:(NSUInteger)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInteger(self, &c, _cmd, value);
}
- (NSUInteger)playerGroup {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInteger(self, &c, _cmd);
}
- (void)setPlayerGroup:(NSUInteger)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInteger(self, &c, _cmd, value);
}
- (uint32_t)playerAttributes {
    static uint64_t c __attribute__((aligned(8)));
    return (uint32_t)LC32GKGetUInteger(self, &c, _cmd);
}
- (void)setPlayerAttributes:(uint32_t)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInteger(self, &c, _cmd, value);
}
- (NSArray *)playersToInvite {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setPlayersToInvite:(NSArray *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (NSString *)inviteMessage {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setInviteMessage:(NSString *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (NSUInteger)defaultNumberOfPlayers {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetUInteger(self, &c, _cmd);
}
- (void)setDefaultNumberOfPlayers:(NSUInteger)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetUInteger(self, &c, _cmd, value);
}

@end

@implementation GKPlayer (LC32ForwardedProperties)

- (NSString *)playerID {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)alias {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)displayName {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}

@end

@implementation GKTurnBasedMatch (LC32ForwardedProperties)

- (NSString *)matchID {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSArray *)participants {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKTurnBasedParticipant *)currentParticipant {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSData *)matchData {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSString *)message {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (void)setMessage:(NSString *)value {
    static uint64_t c __attribute__((aligned(8)));
    LC32GKSetObject(self, &c, _cmd, value);
}
- (GKTurnBasedMatchStatus)status {
    static uint64_t c __attribute__((aligned(8)));
    return (GKTurnBasedMatchStatus)LC32GKGetInteger(self, &c, _cmd);
}

@end

@implementation GKTurnBasedParticipant (LC32ForwardedProperties)

- (NSString *)playerID {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKPlayer *)player {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (NSDate *)lastTurnDate {
    static uint64_t c __attribute__((aligned(8)));
    return LC32GKGetObject(self, &c, _cmd);
}
- (GKTurnBasedParticipantStatus)status {
    static uint64_t c __attribute__((aligned(8)));
    return (GKTurnBasedParticipantStatus)LC32GKGetInteger(self, &c, _cmd);
}

@end
