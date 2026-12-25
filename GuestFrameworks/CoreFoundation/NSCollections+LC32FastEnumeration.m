#import <Foundation/Foundation.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

typedef struct LC32FastEnumEntry {
    NSFastEnumerationState *state;
    NSEnumerator *enumerator;
    BOOL onStack;
    struct LC32FastEnumEntry *next;
} LC32FastEnumEntry;

static pthread_once_t LC32FastEnumKeyOnce = PTHREAD_ONCE_INIT;
static pthread_key_t LC32FastEnumKey;

static void LC32FastEnumDestroyThreadList(void *raw) {
    LC32FastEnumEntry *entry = (LC32FastEnumEntry *)raw;
    while(entry) {
        LC32FastEnumEntry *next = entry->next;
        NSEnumerator *enumerator = entry->enumerator;
        free(entry);
        [enumerator release];
        entry = next;
    }
}

static void LC32FastEnumInitKey(void) {
    pthread_key_create(&LC32FastEnumKey, LC32FastEnumDestroyThreadList);
}

static void LC32FastEnumStackBounds(uintptr_t *outLow, uintptr_t *outHigh) {
    pthread_t self = pthread_self();
    uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self);
    size_t size = pthread_get_stacksize_np(self);
    if(top && size && top >= size) {
        *outLow = top - size;
        *outHigh = top;
    } else {
        *outLow = 0;
        *outHigh = 0;
    }
}

static void LC32FastEnumRetireFrames(uintptr_t currentSP,
                                     NSFastEnumerationState *restartingState) {
    pthread_once(&LC32FastEnumKeyOnce, LC32FastEnumInitKey);
    LC32FastEnumEntry *head = (LC32FastEnumEntry *)pthread_getspecific(
        LC32FastEnumKey);
    if(!head) return;

    uintptr_t stackLow = 0, stackHigh = 0;
    LC32FastEnumStackBounds(&stackLow, &stackHigh);

    LC32FastEnumEntry *retired = NULL;
    LC32FastEnumEntry **link = &head;
    while(*link) {
        LC32FastEnumEntry *entry = *link;
        uintptr_t stateAddr = (uintptr_t)entry->state;
        BOOL frameReturned = entry->onStack && stackLow && stackHigh &&
            currentSP >= stackLow && currentSP < stackHigh &&
            stateAddr >= stackLow && stateAddr < currentSP;
        BOOL slotReused = (restartingState && entry->state == restartingState);
        if(frameReturned || slotReused) {
            *link = entry->next;
            entry->next = retired;
            retired = entry;
        } else {
            link = &entry->next;
        }
    }
    pthread_setspecific(LC32FastEnumKey, head);

    while(retired) {
        LC32FastEnumEntry *next = retired->next;
        NSEnumerator *enumerator = retired->enumerator;
        free(retired);
        [enumerator release];
        retired = next;
    }
}

static void LC32FastEnumTrack(NSFastEnumerationState *state,
                              NSEnumerator *enumerator) {
    pthread_once(&LC32FastEnumKeyOnce, LC32FastEnumInitKey);
    LC32FastEnumEntry *entry = (LC32FastEnumEntry *)malloc(sizeof(*entry));
    if(!entry) return;
    uintptr_t stackLow = 0, stackHigh = 0;
    LC32FastEnumStackBounds(&stackLow, &stackHigh);
    uintptr_t stateAddr = (uintptr_t)state;
    entry->state = state;
    entry->enumerator = enumerator;
    entry->onStack = (stackLow && stackHigh &&
                      stateAddr >= stackLow && stateAddr < stackHigh);
    entry->next = (LC32FastEnumEntry *)pthread_getspecific(LC32FastEnumKey);
    pthread_setspecific(LC32FastEnumKey, entry);
}

static void LC32FastEnumUntrack(NSFastEnumerationState *state,
                                NSEnumerator *enumerator) {
    pthread_once(&LC32FastEnumKeyOnce, LC32FastEnumInitKey);
    LC32FastEnumEntry *head = (LC32FastEnumEntry *)pthread_getspecific(
        LC32FastEnumKey);
    LC32FastEnumEntry **link = &head;
    while(*link) {
        LC32FastEnumEntry *entry = *link;
        if(entry->state == state && entry->enumerator == enumerator) {
            *link = entry->next;
            pthread_setspecific(LC32FastEnumKey, head);
            free(entry);
            return;
        }
        link = &entry->next;
    }
}

// NSFastEnumerationState contains NSUInteger values and pointers, so its host
// and guest layouts cannot be shared. Keep the state in ARM32 guest memory and
// drive an ordinary bridged NSEnumerator one object at a time instead.
static NSUInteger LC32CountByEnumerating(
        NSEnumerator *enumerator,
        NSFastEnumerationState *state,
        id __unsafe_unretained objects[],
        NSUInteger count) {
    volatile uint8_t stackMarker = 0;
    (void)stackMarker;
    if(!state || !objects || !count) return 0;

    LC32FastEnumRetireFrames((uintptr_t)&stackMarker,
                             state->state == 0 ? state : NULL);

    if(state->state == 0) {
        NSEnumerator *retained = [enumerator retain];
        state->state = 1;
        state->extra[0] = (NSUInteger)(uintptr_t)retained;
        // The host collection's mutation counter is not guest-addressable.
        // Use a stable guest sentinel while the host enumerator performs its
        // own mutation checks at each nextObject fetch.
        state->extra[4] = 1;
        enumerator = retained;
        LC32FastEnumTrack(state, retained);
    } else {
        enumerator = (NSEnumerator *)(uintptr_t)state->extra[0];
    }

    state->itemsPtr = objects;
    state->mutationsPtr = &state->extra[4];

    // A guest mutation sentinel cannot mirror the host collection's internal
    // counter. Returning one object per batch forces the next host-enumerator
    // fetch between guest loop iterations, preserving its mutation checks.
    count = MIN(count, (NSUInteger)1);
    NSUInteger produced = 0;
    BOOL exhausted = NO;
    while(produced < count) {
        id object = [enumerator nextObject];
        if(!object) {
            exhausted = YES;
            break;
        }
        objects[produced++] = object;
    }
    state->state += produced;
    if(exhausted) {
        LC32FastEnumUntrack(state, enumerator);
        [enumerator release];
        state->extra[0] = 0;
    }
    return produced;
}

@implementation NSArray (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSDictionary (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    // NSDictionary fast enumeration yields keys.
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self keyEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSSet (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSOrderedSet (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32CountByEnumerating(enumerator, state, objects, count);
}
@end

@implementation NSEnumerator (LC32FastEnumeration)
- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    return LC32CountByEnumerating(self, state, objects, count);
}
@end
