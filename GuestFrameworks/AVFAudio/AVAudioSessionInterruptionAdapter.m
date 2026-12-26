#import <AVFAudio/AVFAudio.h>
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <stdio.h>

/*
 * Guest-side legacy audio-interruption adapter (AUD-01 + AUD-03).
 * Ported from dai-1228/LiveExec32 (commit 3ea9618, Apache-2.0).
 *
 * Legacy titles drive audio interruptions through the deprecated
 * AVAudioSessionDelegate protocol: CDAudioManager init calls
 * [AVAudioSession sharedInstance] + setDelegate: as its first audio
 * calls, and beginInterruption/endInterruption then suspend and
 * restore the OpenAL context and the AVAudioPlayer music.
 *
 * Keep the session delegate guest-local: setDelegate: records the
 * delegate here instead of forwarding, and a relay object observes
 * AVAudioSessionInterruptionNotification through the ordinary
 * forwarding shims. The relay converts the notification back into
 * the legacy delegate vocabulary: type 1 (Began) -> beginInterruption,
 * type 0 (Ended) -> endInterruptionWithFlags:0 when implemented,
 * else endInterruption.
 *
 * The AVAudioPlayer half still forwards setDelegate: to the host so
 * audioPlayerDidFinishPlaying:successfully: keeps working, and records
 * (player, delegate) pairs in weak slots to deliver
 * audioPlayerBeginInterruption:/audioPlayerEndInterruption:.
 *
 * The relay is armed lazily from both adapters rather than from a
 * framework constructor so no unsafe constructor-time guest allocation
 * or host-mirror interaction occurs.
 *
 * Compiled with Manual Retain-Release (MRC), matching AVFAudio.
 */

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"

/* ------------------------------------------------------------------ */
/* Session delegate slot and player registry                           */
/* ------------------------------------------------------------------ */

static id LC32SessionDelegateSlot;

enum { LC32InterruptionRegistryCapacity = 16 };

static id LC32PlayerSlots[LC32InterruptionRegistryCapacity];
static id LC32PlayerDelegateSlots[LC32InterruptionRegistryCapacity];

static void LC32ClearRegistryEntry(unsigned index) {
    objc_storeWeak(&LC32PlayerSlots[index], nil);
    objc_storeWeak(&LC32PlayerDelegateSlots[index], nil);
    LC32PlayerSlots[index] = nil;
    LC32PlayerDelegateSlots[index] = nil;
}

static void LC32RegisterPlayerDelegate(AVAudioPlayer *player, id delegate) {
    if(!player) return;
    for(unsigned index = 0; index < LC32InterruptionRegistryCapacity;
            index++) {
        if(!LC32PlayerSlots[index]) continue;
        AVAudioPlayer *registered =
            objc_loadWeak(&LC32PlayerSlots[index]);
        if(!registered) {
            LC32ClearRegistryEntry(index);
            continue;
        }
        if(registered != player) continue;
        if(delegate) {
            objc_storeWeak(&LC32PlayerDelegateSlots[index], delegate);
        } else {
            LC32ClearRegistryEntry(index);
        }
        return;
    }
    if(!delegate) return;
    for(unsigned index = 0; index < LC32InterruptionRegistryCapacity;
            index++) {
        if(LC32PlayerSlots[index]) continue;
        objc_storeWeak(&LC32PlayerSlots[index], player);
        objc_storeWeak(&LC32PlayerDelegateSlots[index], delegate);
        return;
    }
    fprintf(stderr, "LC32: AVAudioPlayer interruption registry is full; "
            "dropping interruption delivery for one player\n");
}

static void LC32DeliverPlayerInterruption(BOOL began) {
    for(unsigned index = 0; index < LC32InterruptionRegistryCapacity;
            index++) {
        if(!LC32PlayerSlots[index]) continue;
        AVAudioPlayer *player = objc_loadWeak(&LC32PlayerSlots[index]);
        id delegate = objc_loadWeak(&LC32PlayerDelegateSlots[index]);
        if(!player || !delegate) {
            LC32ClearRegistryEntry(index);
            continue;
        }
        if(began) {
            if([delegate
                    respondsToSelector:@selector(audioPlayerBeginInterruption:)]) {
                [delegate audioPlayerBeginInterruption:player];
            }
        } else {
            if([delegate
                    respondsToSelector:@selector(audioPlayerEndInterruption:)]) {
                [delegate audioPlayerEndInterruption:player];
            }
        }
    }
}

/* ------------------------------------------------------------------ */
/* Interruption notification relay                                     */
/* ------------------------------------------------------------------ */

@interface LC32AudioSessionInterruptionRelay : NSObject
- (void)lc32_sessionInterrupted:(NSNotification *)notification;
@end

static LC32AudioSessionInterruptionRelay *LC32InterruptionRelay;
static pthread_once_t LC32InterruptionRelayOnce = PTHREAD_ONCE_INIT;

@implementation LC32AudioSessionInterruptionRelay

- (void)lc32_sessionInterrupted:(NSNotification *)notification {
    NSDictionary *userInfo = notification.userInfo;
    if(!userInfo) return;
    NSNumber *typeValue =
        [userInfo objectForKey:AVAudioSessionInterruptionTypeKey];
    if(!typeValue) return;
    const int interruptionType = [typeValue intValue];
    id sessionDelegate = LC32SessionDelegateSlot;
    if(interruptionType == 1) { /* AVAudioSessionInterruptionTypeBegan */
        if([sessionDelegate respondsToSelector:@selector(beginInterruption)]) {
            [sessionDelegate beginInterruption];
        }
        LC32DeliverPlayerInterruption(YES);
    } else if(interruptionType == 0) { /* AVAudioSessionInterruptionTypeEnded */
        if([sessionDelegate
                respondsToSelector:@selector(endInterruptionWithFlags:)]) {
            [sessionDelegate endInterruptionWithFlags:0];
        } else if([sessionDelegate
                respondsToSelector:@selector(endInterruption)]) {
            [sessionDelegate endInterruption];
        }
        LC32DeliverPlayerInterruption(NO);
    }
}

@end

static void LC32InstallInterruptionRelay(void) {
    LC32InterruptionRelay = [[LC32AudioSessionInterruptionRelay alloc] init];
    [[NSNotificationCenter defaultCenter]
        addObserver:LC32InterruptionRelay
               selector:@selector(lc32_sessionInterrupted:)
                   name:AVAudioSessionInterruptionNotification
                 object:nil];
}

static void LC32ArmInterruptionRelay(void) {
    pthread_once(&LC32InterruptionRelayOnce, LC32InstallInterruptionRelay);
}

/* ------------------------------------------------------------------ */
/* AVAudioSession: guest-local legacy delegate                         */
/* ------------------------------------------------------------------ */

@interface AVAudioSession (LC32SessionInterruptionAdapter)
- (void)lc32_setDelegate:(id)delegate;
- (id)lc32_delegate;
@end

@implementation AVAudioSession (LC32SessionInterruptionAdapter)

+ (void)load {
    static const char *const publicNames[] = {
        "setDelegate:",
        "delegate",
    };
    static const char *const adapterNames[] = {
        "lc32_setDelegate:",
        "lc32_delegate",
    };
    for(size_t index = 0;
            index < sizeof(publicNames) / sizeof(publicNames[0]);
            index++) {
        SEL publicSelector = sel_registerName(publicNames[index]);
        Method original = class_getInstanceMethod(self, publicSelector);
        Method adapter = class_getInstanceMethod(
            self, sel_registerName(adapterNames[index]));
        if(!adapter) continue;
        if(original) {
            class_replaceMethod(self, publicSelector,
                method_getImplementation(adapter),
                method_getTypeEncoding(original));
        } else {
            class_addMethod(self, publicSelector,
                method_getImplementation(adapter),
                method_getTypeEncoding(adapter));
        }
    }
}

- (void)lc32_setDelegate:(id)delegate {
    LC32ArmInterruptionRelay();
    if(LC32SessionDelegateSlot != delegate) {
        [delegate retain];
        [LC32SessionDelegateSlot release];
        LC32SessionDelegateSlot = delegate;
    }
}

- (id)lc32_delegate {
    return LC32SessionDelegateSlot;
}

@end

/* ------------------------------------------------------------------ */
/* AVAudioPlayer: forward AND record for player-level resume           */
/* ------------------------------------------------------------------ */

@interface AVAudioPlayer (LC32PlayerInterruptionAdapter)
- (void)lc32_setDelegate:(id)delegate;
@end

@implementation AVAudioPlayer (LC32PlayerInterruptionAdapter)

+ (void)load {
    static const char *const publicName = "setDelegate:";
    static const char *const adapterName = "lc32_setDelegate:";
    SEL publicSelector = sel_registerName(publicName);
    Method original = class_getInstanceMethod(self, publicSelector);
    Method adapter = class_getInstanceMethod(
        self, sel_registerName(adapterName));
    if(!adapter) return;
    if(original) {
        class_replaceMethod(self, publicSelector,
            method_getImplementation(adapter),
            method_getTypeEncoding(original));
    } else {
        class_addMethod(self, publicSelector,
            method_getImplementation(adapter),
            method_getTypeEncoding(adapter));
    }
}

- (void)lc32_setDelegate:(id)delegate {
    LC32ArmInterruptionRelay();
    LC32RegisterPlayerDelegate(self, delegate);
    static uint64_t hostCommand __attribute__((aligned(8)));
    const uint64_t command = LC32CachedHostSelector(
        &hostCommand, @selector(setDelegate:), NO);
    LC32InvokeHostSelector(
        self.host_self, command, [delegate host_self], (uint64_t)0);
}

@end

#pragma clang diagnostic pop
