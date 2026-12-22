#import <CoreFoundation/CoreFoundation+LC32.h>

#include <Block.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(CFTimeInterval) == sizeof(uint64_t),
    "CFTimeInterval must retain its 64-bit ARM ABI");
_Static_assert(sizeof(CFAbsoluteTime) == sizeof(uint64_t),
    "CFAbsoluteTime must retain its 64-bit ARM ABI");
_Static_assert(sizeof(CFRunLoopRunResult) == sizeof(int32_t),
    "CFRunLoopRunResult must retain its 32-bit ARM ABI");
_Static_assert(sizeof(CFOptionFlags) == sizeof(uint32_t),
    "CFOptionFlags must retain its 32-bit ARM ABI");
_Static_assert(sizeof(CFIndex) == sizeof(int32_t),
    "CFIndex must retain its 32-bit ARM ABI");
_Static_assert(sizeof(CFRunLoopTimerContext) == 5 * sizeof(uint32_t),
    "CFRunLoopTimerContext must retain its ARM32 layout");
_Static_assert(sizeof(CFRunLoopSourceContext) == 10 * sizeof(uint32_t),
    "CFRunLoopSourceContext must retain its ARM32 layout");
_Static_assert(sizeof(CFRunLoopObserverContext) == 5 * sizeof(uint32_t),
    "CFRunLoopObserverContext must retain its ARM32 layout");

static uint64_t LC32CFRunLoopDoubleBits(double value) {
    union {
        double value;
        uint64_t bits;
    } representation = { .value = value };
    return representation.bits;
}

void CFRunLoopAddCommonMode(CFRunLoopRef runLoop, CFRunLoopMode mode) {
    if(!runLoop || !mode) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopAddCommonMode,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(mode));
}

void CFRunLoopAddSource(CFRunLoopRef runLoop, CFRunLoopSourceRef source,
                        CFRunLoopMode mode) {
    if(!runLoop || !source || !mode) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopAddSource,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(source), LC32_CF_HOST(mode));
}

void CFRunLoopAddTimer(CFRunLoopRef runLoop, CFRunLoopTimerRef timer,
                       CFRunLoopMode mode) {
    if(!runLoop || !timer || !mode) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopAddTimer,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(timer), LC32_CF_HOST(mode));
}

CFArrayRef CFRunLoopCopyAllModes(CFRunLoopRef runLoop) {
    if(!runLoop) return NULL;
    return (CFArrayRef)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopCopyAllModes,
        LC32_CF_HOST(runLoop));
}

CFRunLoopMode CFRunLoopCopyCurrentMode(CFRunLoopRef runLoop) {
    return runLoop ? (CFRunLoopMode)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopCopyCurrentMode,
        LC32_CF_HOST(runLoop)) : NULL;
}

Boolean CFRunLoopContainsSource(CFRunLoopRef runLoop,
                                CFRunLoopSourceRef source,
                                CFRunLoopMode mode) {
    return runLoop && source && mode && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopContainsSource,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(source), LC32_CF_HOST(mode));
}

Boolean CFRunLoopContainsTimer(CFRunLoopRef runLoop,
                               CFRunLoopTimerRef timer,
                               CFRunLoopMode mode) {
    return runLoop && timer && mode && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopContainsTimer,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(timer), LC32_CF_HOST(mode));
}

CFAbsoluteTime CFRunLoopGetNextTimerFireDate(
        CFRunLoopRef runLoop, CFRunLoopMode mode) {
    CFAbsoluteTime result = 0.0;
    if(!runLoop || !mode || !LC32_CF_CALL(
            LC32CoreFoundationOpRunLoopGetNextTimerFireDate,
            LC32_CF_HOST(runLoop), LC32_CF_HOST(mode),
            LC32_CF_U32((uintptr_t)&result))) return 0.0;
    return result;
}

Boolean CFRunLoopIsWaiting(CFRunLoopRef runLoop) {
    return runLoop && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopIsWaiting,
        LC32_CF_HOST(runLoop));
}

void CFRunLoopRemoveSource(CFRunLoopRef runLoop, CFRunLoopSourceRef source,
                           CFRunLoopMode mode) {
    if(!runLoop || !source || !mode) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopRemoveSource,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(source), LC32_CF_HOST(mode));
}

void CFRunLoopRemoveTimer(CFRunLoopRef runLoop, CFRunLoopTimerRef timer,
                          CFRunLoopMode mode) {
    if(!runLoop || !timer || !mode) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopRemoveTimer,
        LC32_CF_HOST(runLoop), LC32_CF_HOST(timer), LC32_CF_HOST(mode));
}

void CFRunLoopRun(void) {
    LC32_CF_CALL0(LC32CoreFoundationOpRunLoopRun);
}

CFRunLoopRunResult CFRunLoopRunInMode(CFRunLoopMode mode,
                                      CFTimeInterval seconds,
                                      Boolean returnAfterSourceHandled) {
    if(!mode) return kCFRunLoopRunFinished;
    return (CFRunLoopRunResult)(int32_t)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopRunInMode,
        LC32_CF_HOST(mode), LC32CFRunLoopDoubleBits(seconds),
        LC32_CF_U32(returnAfterSourceHandled != false));
}

void CFRunLoopSourceInvalidate(CFRunLoopSourceRef source) {
    if(!source) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopSourceInvalidate,
        LC32_CF_HOST(source));
}

CFRunLoopSourceRef CFRunLoopSourceCreate(
        CFAllocatorRef allocator, CFIndex order,
        CFRunLoopSourceContext *context) {
    /* Host allocators and guest callback addresses cannot be passed directly
     * to native CoreFoundation. */
    (void)allocator;
    if(!context) return NULL;

    /* Retain is arbitrary guest code: snapshot the caller-owned structure
     * before invoking it.  The host marshals perform/info/release/description;
     * allow optional equal/hash/schedule/cancel callbacks instead of failing
     * source creation outright. */
    const CFRunLoopSourceContext snapshot = *context;
    if(snapshot.version != 0) {
        return NULL;
    }
    const void *retainedInfo = snapshot.retain
        ? snapshot.retain(snapshot.info)
        : snapshot.info;

    /* The host consumes this retained context even if native creation fails. */
    return (CFRunLoopSourceRef)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopSourceCreate,
        LC32_CF_U32(order), LC32_CF_U32((uintptr_t)snapshot.perform),
        LC32_CF_U32((uintptr_t)retainedInfo),
        LC32_CF_U32((uintptr_t)snapshot.release),
        LC32_CF_U32((uintptr_t)snapshot.copyDescription));
}

void CFRunLoopSourceSignal(CFRunLoopSourceRef source) {
    if(!source) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopSourceSignal,
        LC32_CF_HOST(source));
}

CFIndex CFRunLoopSourceGetOrder(CFRunLoopSourceRef source) {
    return source ? (CFIndex)(int32_t)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopSourceGetOrder,
        LC32_CF_HOST(source)) : 0;
}

Boolean CFRunLoopSourceIsValid(CFRunLoopSourceRef source) {
    return source && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopSourceIsValid,
        LC32_CF_HOST(source));
}

void CFRunLoopStop(CFRunLoopRef runLoop) {
    if(!runLoop) return;
    const char *ignore = getenv("LC32_IGNORE_MAIN_RUNLOOP_STOP");
    if(ignore && ignore[0] != '\0' && strcmp(ignore, "0") != 0 &&
       runLoop == CFRunLoopGetMain()) {
        return;
    }
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopStop,
        LC32_CF_HOST(runLoop));
}

void CFRunLoopTimerInvalidate(CFRunLoopTimerRef timer) {
    if(!timer) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopTimerInvalidate,
        LC32_CF_HOST(timer));
}

CFRunLoopTimerRef CFRunLoopTimerCreate(
        CFAllocatorRef allocator, CFAbsoluteTime fireDate,
        CFTimeInterval interval, CFOptionFlags flags, CFIndex order,
        CFRunLoopTimerCallBack callout, CFRunLoopTimerContext *context) {
    /* Host allocators cannot be used with guest context storage. */
    (void)allocator;
    if(!callout) return NULL;

    /* The retain callback is arbitrary guest code and may mutate or free the
     * caller's context storage, so snapshot every field before invoking it. */
    CFRunLoopTimerContext snapshot = {};
    if(context) {
        snapshot = *context;
        if(snapshot.version != 0) return NULL;
    }
    const void *retainedInfo = snapshot.retain
        ? snapshot.retain(snapshot.info)
        : snapshot.info;

    /* This call transfers the retained context to the host dispatcher even
     * when native CFRunLoopTimerCreate rejects the timer. */
    return (CFRunLoopTimerRef)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopTimerCreate,
        LC32CFRunLoopDoubleBits(fireDate),
        LC32CFRunLoopDoubleBits(interval), LC32_CF_U32(flags),
        LC32_CF_U32(order), LC32_CF_U32((uintptr_t)callout),
        LC32_CF_U32((uintptr_t)retainedInfo),
        LC32_CF_U32((uintptr_t)snapshot.release),
        LC32_CF_U32((uintptr_t)snapshot.copyDescription));
}

void CFRunLoopTimerSetNextFireDate(CFRunLoopTimerRef timer,
                                   CFAbsoluteTime fireDate) {
    if(!timer) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopTimerSetNextFireDate,
        LC32_CF_HOST(timer), LC32CFRunLoopDoubleBits(fireDate));
}

static CFTimeInterval LC32CFRunLoopTimerGetTimeValue(
        CFRunLoopTimerRef timer, LC32CoreFoundationOpcode opcode) {
    CFTimeInterval result = 0.0;
    if(!timer || !LC32CoreFoundationDispatch(opcode,
            (const uint64_t[]){
                LC32_CF_HOST(timer),
                LC32_CF_U32((uintptr_t)&result),
            }, 2)) return 0.0;
    return result;
}

CFAbsoluteTime CFRunLoopTimerGetNextFireDate(CFRunLoopTimerRef timer) {
    return LC32CFRunLoopTimerGetTimeValue(
        timer, LC32CoreFoundationOpRunLoopTimerGetNextFireDate);
}

CFTimeInterval CFRunLoopTimerGetInterval(CFRunLoopTimerRef timer) {
    return LC32CFRunLoopTimerGetTimeValue(
        timer, LC32CoreFoundationOpRunLoopTimerGetInterval);
}

Boolean CFRunLoopTimerDoesRepeat(CFRunLoopTimerRef timer) {
    return timer && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopTimerDoesRepeat,
        LC32_CF_HOST(timer));
}

CFIndex CFRunLoopTimerGetOrder(CFRunLoopTimerRef timer) {
    return timer ? (CFIndex)(int32_t)LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopTimerGetOrder,
        LC32_CF_HOST(timer)) : 0;
}

Boolean CFRunLoopTimerIsValid(CFRunLoopTimerRef timer) {
    return timer && LC32_CF_CALL(
        LC32CoreFoundationOpRunLoopTimerIsValid,
        LC32_CF_HOST(timer));
}

CFTimeInterval CFRunLoopTimerGetTolerance(CFRunLoopTimerRef timer) {
    return LC32CFRunLoopTimerGetTimeValue(
        timer, LC32CoreFoundationOpRunLoopTimerGetTolerance);
}

void CFRunLoopTimerSetTolerance(CFRunLoopTimerRef timer,
                                CFTimeInterval tolerance) {
    if(!timer) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopTimerSetTolerance,
        LC32_CF_HOST(timer), LC32CFRunLoopDoubleBits(tolerance));
}

void CFRunLoopWakeUp(CFRunLoopRef runLoop) {
    if(!runLoop) return;
    LC32_CF_CALL(LC32CoreFoundationOpRunLoopWakeUp,
        LC32_CF_HOST(runLoop));
}

/*
 * Guest-side CFRunLoopObserver support (compiled under MRC).
 * Backed by an Objective-C object (NSObject from libobjc) and a C linked list
 * so CFRetain/CFRelease/CFEqual/CFHash work without linking Foundation.
 */

@interface LC32CFRunLoopObserver : NSObject {
@public
    CFOptionFlags _activities;
    Boolean _repeats;
    CFIndex _order;
    Boolean _valid;
    CFRunLoopObserverCallBack _callout;
    void *_info;
    CFAllocatorReleaseCallBack _releaseCallback;
    CFAllocatorCopyDescriptionCallBack _copyDescriptionCallback;
    void (^_block)(CFRunLoopObserverRef observer, CFRunLoopActivity activity);
}
- (void)lc32_releaseContext;
@end

@implementation LC32CFRunLoopObserver
- (void)lc32_releaseContext {
    void *info = _info;
    CFAllocatorReleaseCallBack releaseCb = _releaseCallback;
    void (^block)(CFRunLoopObserverRef, CFRunLoopActivity) = _block;
    _info = NULL;
    _releaseCallback = NULL;
    _copyDescriptionCallback = NULL;
    _callout = NULL;
    _block = NULL;
    if(block) {
        Block_release(block);
    }
    if(releaseCb) {
        releaseCb(info);
    }
}

- (void)dealloc {
    _valid = false;
    [self lc32_releaseContext];
    [super dealloc];
}
@end

typedef struct LC32CFRunLoopObserverEntry {
    CFRunLoopRef runLoop;
    CFStringRef mode;
    LC32CFRunLoopObserver *observer;
    struct LC32CFRunLoopObserverEntry *next;
} LC32CFRunLoopObserverEntry;

static pthread_mutex_t LC32CFRunLoopObserverLock = PTHREAD_MUTEX_INITIALIZER;
static LC32CFRunLoopObserverEntry *LC32CFRunLoopObserverHead = NULL;

static void LC32CFRunLoopObserverFreeEntries(
        LC32CFRunLoopObserverEntry *head) {
    while(head) {
        LC32CFRunLoopObserverEntry *next = head->next;
        if(head->mode) CFRelease(head->mode);
        if(head->observer) [head->observer release];
        free(head);
        head = next;
    }
}

CFRunLoopObserverRef CFRunLoopObserverCreate(
        CFAllocatorRef allocator, CFOptionFlags activities,
        Boolean repeats, CFIndex order, CFRunLoopObserverCallBack callout,
        CFRunLoopObserverContext *context) {
    (void)allocator;
    if(!callout) return NULL;
    CFRunLoopObserverContext snapshot = {};
    if(context) {
        snapshot = *context;
        if(snapshot.version != 0) return NULL;
    }
    void *retainedInfo = (void *)(snapshot.retain
        ? snapshot.retain(snapshot.info)
        : snapshot.info);
    LC32CFRunLoopObserver *observer = [[LC32CFRunLoopObserver alloc] init];
    if(!observer) {
        if(snapshot.release) snapshot.release(retainedInfo);
        return NULL;
    }
    observer->_activities = activities;
    observer->_repeats = repeats != false;
    observer->_order = order;
    observer->_valid = true;
    observer->_callout = callout;
    observer->_info = retainedInfo;
    observer->_releaseCallback = snapshot.release;
    observer->_copyDescriptionCallback = snapshot.copyDescription;
    return (CFRunLoopObserverRef)observer;
}

CFRunLoopObserverRef CFRunLoopObserverCreateWithHandler(
        CFAllocatorRef allocator, CFOptionFlags activities,
        Boolean repeats, CFIndex order,
        void (^block)(CFRunLoopObserverRef observer,
                      CFRunLoopActivity activity)) {
    (void)allocator;
    if(!block) return NULL;
    LC32CFRunLoopObserver *observer = [[LC32CFRunLoopObserver alloc] init];
    if(!observer) return NULL;
    observer->_activities = activities;
    observer->_repeats = repeats != false;
    observer->_order = order;
    observer->_valid = true;
    observer->_block = Block_copy(block);
    return (CFRunLoopObserverRef)observer;
}

void CFRunLoopAddObserver(CFRunLoopRef runLoop,
                          CFRunLoopObserverRef observer,
                          CFRunLoopMode mode) {
    if(!runLoop || !observer || !mode) return;
    LC32CFRunLoopObserver *obs = (LC32CFRunLoopObserver *)observer;
    CFStringRef modeCopy = CFStringCreateCopy(kCFAllocatorDefault, mode);
    if(!modeCopy) return;
    LC32CFRunLoopObserverEntry *newEntry =
        (LC32CFRunLoopObserverEntry *)malloc(sizeof(*newEntry));
    if(!newEntry) {
        CFRelease(modeCopy);
        return;
    }
    Boolean inserted = false;
    pthread_mutex_lock(&LC32CFRunLoopObserverLock);
    if(obs->_valid) {
        Boolean exists = false;
        for(LC32CFRunLoopObserverEntry *entry = LC32CFRunLoopObserverHead;
                entry; entry = entry->next) {
            if(entry->runLoop == runLoop && entry->observer == obs &&
               entry->mode && CFEqual(entry->mode, modeCopy)) {
                exists = true;
                break;
            }
        }
        if(!exists) {
            newEntry->runLoop = runLoop;
            newEntry->mode = modeCopy;
            newEntry->observer = [obs retain];
            newEntry->next = LC32CFRunLoopObserverHead;
            LC32CFRunLoopObserverHead = newEntry;
            inserted = true;
        }
    }
    pthread_mutex_unlock(&LC32CFRunLoopObserverLock);
    if(!inserted) {
        CFRelease(modeCopy);
        free(newEntry);
    }
}

void CFRunLoopRemoveObserver(CFRunLoopRef runLoop,
                             CFRunLoopObserverRef observer,
                             CFRunLoopMode mode) {
    if(!runLoop || !observer || !mode) return;
    LC32CFRunLoopObserver *obs = (LC32CFRunLoopObserver *)observer;
    LC32CFRunLoopObserverEntry *removed = NULL;
    pthread_mutex_lock(&LC32CFRunLoopObserverLock);
    LC32CFRunLoopObserverEntry **link = &LC32CFRunLoopObserverHead;
    while(*link) {
        LC32CFRunLoopObserverEntry *entry = *link;
        if(entry->runLoop == runLoop && entry->observer == obs &&
           entry->mode && CFEqual(entry->mode, mode)) {
            *link = entry->next;
            entry->next = removed;
            removed = entry;
        } else {
            link = &entry->next;
        }
    }
    pthread_mutex_unlock(&LC32CFRunLoopObserverLock);
    LC32CFRunLoopObserverFreeEntries(removed);
}

Boolean CFRunLoopContainsObserver(CFRunLoopRef runLoop,
                                  CFRunLoopObserverRef observer,
                                  CFRunLoopMode mode) {
    if(!runLoop || !observer || !mode) return false;
    LC32CFRunLoopObserver *obs = (LC32CFRunLoopObserver *)observer;
    Boolean found = false;
    pthread_mutex_lock(&LC32CFRunLoopObserverLock);
    for(LC32CFRunLoopObserverEntry *entry = LC32CFRunLoopObserverHead;
            entry; entry = entry->next) {
        if(entry->runLoop == runLoop && entry->observer == obs &&
           entry->mode && CFEqual(entry->mode, mode)) {
            found = true;
            break;
        }
    }
    pthread_mutex_unlock(&LC32CFRunLoopObserverLock);
    return found;
}

void CFRunLoopObserverInvalidate(CFRunLoopObserverRef observer) {
    if(!observer) return;
    LC32CFRunLoopObserver *obs = (LC32CFRunLoopObserver *)observer;
    [obs retain];
    LC32CFRunLoopObserverEntry *removed = NULL;
    pthread_mutex_lock(&LC32CFRunLoopObserverLock);
    obs->_valid = false;
    LC32CFRunLoopObserverEntry **link = &LC32CFRunLoopObserverHead;
    while(*link) {
        LC32CFRunLoopObserverEntry *entry = *link;
        if(entry->observer == obs) {
            *link = entry->next;
            entry->next = removed;
            removed = entry;
        } else {
            link = &entry->next;
        }
    }
    pthread_mutex_unlock(&LC32CFRunLoopObserverLock);
    LC32CFRunLoopObserverFreeEntries(removed);
    [obs lc32_releaseContext];
    [obs release];
}

static void LC32CFRunLoopReleaseBlockContext(const void *info) {
    if(info) {
        Block_release(info);
    }
}

static void LC32CFRunLoopBlockTimerCallout(CFRunLoopTimerRef timer, void *info) {
    void (^block)(void) = (void (^)(void))info;
    if(block) block();
    if(timer) CFRunLoopTimerInvalidate(timer);
}

static void LC32CFRunLoopHandlerTimerCallout(CFRunLoopTimerRef timer, void *info) {
    void (^block)(CFRunLoopTimerRef) = (void (^)(CFRunLoopTimerRef))info;
    if(block) block(timer);
}

void CFRunLoopPerformBlock(CFRunLoopRef rl, CFTypeRef mode, void (^block)(void)) {
    if(!rl || !mode || !block) return;
    void (^copied)(void) = Block_copy(block);
    CFRunLoopTimerContext context = {
        .version = 0,
        .info = (void *)copied,
        .retain = NULL,
        .release = LC32CFRunLoopReleaseBlockContext,
        .copyDescription = NULL,
    };
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
        kCFAllocatorDefault, CFAbsoluteTimeGetCurrent(), 0.0, 0, 0,
        LC32CFRunLoopBlockTimerCallout, &context);
    if(!timer) return;

    Boolean added = false;
    const CFTypeID modeTypeID = CFGetTypeID(mode);
    if(modeTypeID == CFStringGetTypeID()) {
        CFRunLoopAddTimer(rl, timer, (CFRunLoopMode)mode);
        added = true;
    } else if(modeTypeID == CFArrayGetTypeID()) {
        CFArrayRef modes = (CFArrayRef)mode;
        const CFIndex count = CFArrayGetCount(modes);
        for(CFIndex index = 0; index < count; ++index) {
            CFTypeRef item = CFArrayGetValueAtIndex(modes, index);
            if(item && CFGetTypeID(item) == CFStringGetTypeID()) {
                CFRunLoopAddTimer(rl, timer, (CFRunLoopMode)item);
                added = true;
            }
        }
    }
    if(added) {
        CFRunLoopWakeUp(rl);
    } else {
        CFRunLoopTimerInvalidate(timer);
    }
    CFRelease(timer);
}

CFRunLoopTimerRef CFRunLoopTimerCreateWithHandler(
        CFAllocatorRef allocator, CFAbsoluteTime fireDate,
        CFTimeInterval interval, CFOptionFlags flags, CFIndex order,
        void (^block)(CFRunLoopTimerRef timer)) {
    if(!block) return NULL;
    void (^copied)(CFRunLoopTimerRef) = Block_copy(block);
    CFRunLoopTimerContext context = {
        .version = 0,
        .info = (void *)copied,
        .retain = NULL,
        .release = LC32CFRunLoopReleaseBlockContext,
        .copyDescription = NULL,
    };
    return CFRunLoopTimerCreate(allocator, fireDate, interval, flags, order,
                                LC32CFRunLoopHandlerTimerCallout, &context);
}
