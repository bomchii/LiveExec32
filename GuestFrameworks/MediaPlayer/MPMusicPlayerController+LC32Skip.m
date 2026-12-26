#import <MediaPlayer/MediaPlayer.h>
#import <LC32/LC32.h>

/*
 * Legacy MPMusicPlayerController skip selectors omitted from generated.plist.
 * Forward directly to the host when available, falling back to
 * currentPlaybackTime reset for -skipToBeginning.
 * Compiled under MRC.
 */

static void LC32InvokeMusicPlayerSkip(MPMusicPlayerController *player,
                                      SEL selector,
                                      uint64_t *cache) {
    const uint64_t hostSelector = LC32CachedHostSelector(cache, selector, NO);
    if(!hostSelector) return;
    LC32InvokeHostSelector(player.host_self, hostSelector, (uint64_t)0);
}

@implementation MPMusicPlayerController (LC32Skip)

- (void)skipToNextItem {
    static uint64_t hostSelector __attribute__((aligned(8)));
    if([self respondsToSelector:@selector(skipInDirection:error:)]) {
        static uint64_t dirSelector __attribute__((aligned(8)));
        const uint64_t cmd = LC32CachedHostSelector(
            &dirSelector, @selector(skipInDirection:error:), NO);
        if(cmd) {
            LC32InvokeHostSelector(self.host_self, cmd,
                (uint64_t)1, (uint64_t)0, (uint64_t)0);
            return;
        }
    }
    LC32InvokeMusicPlayerSkip(self, _cmd, &hostSelector);
}

- (void)skipToPreviousItem {
    static uint64_t hostSelector __attribute__((aligned(8)));
    if([self respondsToSelector:@selector(skipInDirection:error:)]) {
        static uint64_t dirSelector __attribute__((aligned(8)));
        const uint64_t cmd = LC32CachedHostSelector(
            &dirSelector, @selector(skipInDirection:error:), NO);
        if(cmd) {
            LC32InvokeHostSelector(self.host_self, cmd,
                (uint64_t)(int64_t)-1, (uint64_t)0, (uint64_t)0);
            return;
        }
    }
    LC32InvokeMusicPlayerSkip(self, _cmd, &hostSelector);
}

- (void)skipToBeginning {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t cmd = LC32CachedHostSelector(
        &hostSelector, _cmd, NO);
    if(cmd) {
        LC32InvokeHostSelector(self.host_self, cmd, (uint64_t)0);
        return;
    }
    if([self respondsToSelector:@selector(setCurrentPlaybackTime:)]) {
        self.currentPlaybackTime = 0.0;
    }
}

@end
