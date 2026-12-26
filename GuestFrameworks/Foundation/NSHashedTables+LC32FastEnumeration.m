#import <Foundation/Foundation.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>

/*
 * NSFastEnumerationState contains NSUInteger values and pointers, so host and
 * guest layouts cannot be shared. Mirror NSCollections+LC32FastEnumeration.m
 * for NSMapTable and NSHashTable by driving a bridged NSEnumerator one object
 * at a time in guest memory. Compiled under MRC.
 */

typedef struct LC32TableFastEnumEntry {
    NSFastEnumerationState *state;
    NSEnumerator *enumerator;
    BOOL onStack;
    struct LC32TableFastEnumEntry *next;
} LC32TableFastEnumEntry;

static pthread_once_t LC32TableFastEnumKeyOnce = PTHREAD_ONCE_INIT;
static pthread_key_t LC32TableFastEnumKey;

static void LC32TableFastEnumDestroyThreadList(void *raw) {
    LC32TableFastEnumEntry *entry = (LC32TableFastEnumEntry *)raw;
    while(entry) {
        LC32TableFastEnumEntry *next = entry->next;
        NSEnumerator *enumerator = entry->enumerator;
        free(entry);
        [enumerator release];
        entry = next;
    }
}

static void LC32TableFastEnumInitKey(void) {
    pthread_key_create(&LC32TableFastEnumKey,
        LC32TableFastEnumDestroyThreadList);
}

static void LC32TableFastEnumStackBounds(uintptr_t *outLow,
                                         uintptr_t *outHigh) {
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

static void LC32TableFastEnumRetireFrames(
        uintptr_t currentSP, NSFastEnumerationState *restartingState) {
    pthread_once(&LC32TableFastEnumKeyOnce, LC32TableFastEnumInitKey);
    LC32TableFastEnumEntry *head = (LC32TableFastEnumEntry *)
        pthread_getspecific(LC32TableFastEnumKey);
    if(!head) return;

    uintptr_t stackLow = 0, stackHigh = 0;
    LC32TableFastEnumStackBounds(&stackLow, &stackHigh);

    LC32TableFastEnumEntry *retired = NULL;
    LC32TableFastEnumEntry **link = &head;
    while(*link) {
        LC32TableFastEnumEntry *entry = *link;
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
    pthread_setspecific(LC32TableFastEnumKey, head);

    while(retired) {
        LC32TableFastEnumEntry *next = retired->next;
        NSEnumerator *enumerator = retired->enumerator;
        free(retired);
        [enumerator release];
        retired = next;
    }
}

static void LC32TableFastEnumTrack(NSFastEnumerationState *state,
                                   NSEnumerator *enumerator) {
    pthread_once(&LC32TableFastEnumKeyOnce, LC32TableFastEnumInitKey);
    LC32TableFastEnumEntry *entry =
        (LC32TableFastEnumEntry *)malloc(sizeof(*entry));
    if(!entry) return;
    uintptr_t stackLow = 0, stackHigh = 0;
    LC32TableFastEnumStackBounds(&stackLow, &stackHigh);
    uintptr_t stateAddr = (uintptr_t)state;
    entry->state = state;
    entry->enumerator = enumerator;
    entry->onStack = (stackLow && stackHigh &&
                      stateAddr >= stackLow && stateAddr < stackHigh);
    entry->next = (LC32TableFastEnumEntry *)
        pthread_getspecific(LC32TableFastEnumKey);
    pthread_setspecific(LC32TableFastEnumKey, entry);
}

static void LC32TableFastEnumUntrack(NSFastEnumerationState *state,
                                     NSEnumerator *enumerator) {
    pthread_once(&LC32TableFastEnumKeyOnce, LC32TableFastEnumInitKey);
    LC32TableFastEnumEntry *head = (LC32TableFastEnumEntry *)
        pthread_getspecific(LC32TableFastEnumKey);
    LC32TableFastEnumEntry **link = &head;
    while(*link) {
        LC32TableFastEnumEntry *entry = *link;
        if(entry->state == state && entry->enumerator == enumerator) {
            *link = entry->next;
            pthread_setspecific(LC32TableFastEnumKey, head);
            free(entry);
            return;
        }
        link = &entry->next;
    }
}

static NSUInteger LC32TableCountByEnumerating(
        NSEnumerator *enumerator,
        NSFastEnumerationState *state,
        id __unsafe_unretained objects[],
        NSUInteger count) {
    volatile uint8_t stackMarker = 0;
    (void)stackMarker;
    if(!state || !objects || !count) return 0;

    LC32TableFastEnumRetireFrames((uintptr_t)&stackMarker,
                                  state->state == 0 ? state : NULL);

    if(state->state == 0) {
        NSEnumerator *retained = [enumerator retain];
        state->state = 1;
        state->extra[0] = (NSUInteger)(uintptr_t)retained;
        state->extra[4] = 1;
        enumerator = retained;
        LC32TableFastEnumTrack(state, retained);
    } else {
        enumerator = (NSEnumerator *)(uintptr_t)state->extra[0];
    }

    state->itemsPtr = objects;
    state->mutationsPtr = &state->extra[4];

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
        LC32TableFastEnumUntrack(state, enumerator);
        [enumerator release];
        state->extra[0] = 0;
    }
    return produced;
}

@implementation NSMapTable (LC32FastEnumeration)

- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self keyEnumerator];
    return LC32TableCountByEnumerating(enumerator, state, objects, count);
}

@end

@implementation NSHashTable (LC32FastEnumeration)

- (NSUInteger)countByEnumeratingWithState:(NSFastEnumerationState *)state
                                  objects:(id __unsafe_unretained [])objects
                                    count:(NSUInteger)count {
    NSEnumerator *enumerator = state && state->state
        ? (NSEnumerator *)(uintptr_t)state->extra[0]
        : [self objectEnumerator];
    return LC32TableCountByEnumerating(enumerator, state, objects, count);
}

@end
