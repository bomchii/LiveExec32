#import <CoreFoundation/CoreFoundation+LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    LC32MaximumSetEntries = 1024 * 1024,
};

/*
 * Guest-side backing for sets created with weak CFType callbacks or custom
 * retain/release/equal/hash callbacks whose ARM32 function pointers cannot run
 * inside the native host CoreFoundation.
 */
@interface LC32CustomCFSet : NSObject {
@public
    CFSetCallBacks callbacks;
    Boolean mutableFlag;
    size_t count;
    size_t capacity;
    const void **values;
}
- (CFTypeID)LC32_guestCFTypeID;
@end

static Boolean LC32CustomSetValuesEqual(
        LC32CustomCFSet *s, const void *a, const void *b) {
    if(a == b) return true;
    return s->callbacks.equal ? s->callbacks.equal(a, b) != 0 : false;
}

static CFIndex LC32CustomSetFindIndex(
        LC32CustomCFSet *s, const void *value) {
    for(size_t i = 0; i < s->count; ++i) {
        if(LC32CustomSetValuesEqual(s, s->values[i], value))
            return (CFIndex)i;
    }
    return -1;
}

static Boolean LC32CustomSetReserve(LC32CustomCFSet *s, size_t needed) {
    if(needed <= s->capacity) return true;
    size_t nextCap = s->capacity ? s->capacity * 2 : 8;
    while(nextCap < needed) {
        if(nextCap > SIZE_MAX / 2) {
            nextCap = needed;
            break;
        }
        nextCap *= 2;
    }
    if(nextCap > SIZE_MAX / sizeof(void *)) return false;
    const void **newValues = realloc(s->values, nextCap * sizeof(void *));
    if(!newValues) return false;
    s->values = newValues;
    s->capacity = nextCap;
    return true;
}

static void LC32CustomSetSet(LC32CustomCFSet *s, const void *value) {
    if(!s->mutableFlag) return;
    const CFIndex existing = LC32CustomSetFindIndex(s, value);
    const void *retainedVal = (value && s->callbacks.retain)
        ? s->callbacks.retain(NULL, value) : value;
    if(existing >= 0) {
        const void *oldVal = s->values[existing];
        s->values[existing] = retainedVal;
        if(oldVal && s->callbacks.release)
            s->callbacks.release(NULL, oldVal);
        return;
    }
    if(!LC32CustomSetReserve(s, s->count + 1)) {
        if(retainedVal && s->callbacks.release)
            s->callbacks.release(NULL, retainedVal);
        return;
    }
    s->values[s->count++] = retainedVal;
}

static void LC32CustomSetAdd(LC32CustomCFSet *s, const void *value) {
    if(!s->mutableFlag) return;
    if(LC32CustomSetFindIndex(s, value) >= 0) return;
    LC32CustomSetSet(s, value);
}

static void LC32CustomSetRemove(LC32CustomCFSet *s, const void *value) {
    if(!s->mutableFlag) return;
    const CFIndex idx = LC32CustomSetFindIndex(s, value);
    if(idx < 0) return;
    const void *oldVal = s->values[idx];
    const size_t last = s->count - 1;
    if((size_t)idx != last) s->values[idx] = s->values[last];
    --s->count;
    if(oldVal && s->callbacks.release)
        s->callbacks.release(NULL, oldVal);
}

static void LC32CustomSetRemoveAll(LC32CustomCFSet *s) {
    const size_t n = s->count;
    s->count = 0;
    for(size_t i = 0; i < n; ++i) {
        if(s->values[i] && s->callbacks.release)
            s->callbacks.release(NULL, s->values[i]);
    }
}

static LC32CustomCFSet *LC32CustomSetCreate(
        CFIndex capacity,
        const CFSetCallBacks *callbacks,
        Boolean isMutable) {
    LC32CustomCFSet *s = [LC32CustomCFSet new];
    if(!s) return nil;
    if(callbacks) s->callbacks = *callbacks;
    s->mutableFlag = isMutable;
    if(capacity > 0) (void)LC32CustomSetReserve(s, (size_t)capacity);
    return s;
}

static LC32CustomCFSet *LC32CustomSetClone(
        LC32CustomCFSet *src, CFIndex capacity, Boolean isMutable) {
    const size_t cap = capacity > (CFIndex)src->count
        ? (size_t)capacity : src->count;
    LC32CustomCFSet *dst = LC32CustomSetCreate(
        (CFIndex)cap, &src->callbacks, true);
    if(!dst) return nil;
    for(size_t i = 0; i < src->count; ++i) {
        LC32CustomSetAdd(dst, src->values[i]);
    }
    dst->mutableFlag = isMutable;
    return dst;
}

static LC32CustomCFSet *LC32AsCustomSet(CFSetRef set) {
    if(!set) return nil;
    return [(id)set isKindOfClass:[LC32CustomCFSet class]]
        ? (LC32CustomCFSet *)set : nil;
}

@implementation LC32CustomCFSet

- (CFTypeID)LC32_guestCFTypeID {
    return CFSetGetTypeID();
}

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    if(!self->mutableFlag) return [self retain];
    return LC32CustomSetClone(self, (CFIndex)self->count, false);
}

- (id)mutableCopyWithZone:(NSZone *)zone {
    (void)zone;
    return LC32CustomSetClone(self, (CFIndex)self->count, true);
}

- (void)dealloc {
    LC32CustomSetRemoveAll(self);
    free(self->values);
    self->values = NULL;
    [super dealloc];
}

@end

static Boolean LC32SetUsesCFTypeCallbacks(
        const CFSetCallBacks *callbacks) {
    return callbacks &&
        (callbacks == &kCFTypeSetCallBacks ||
         memcmp(callbacks, &kCFTypeSetCallBacks,
                sizeof(*callbacks)) == 0);
}

static Boolean LC32SetUsesWeakCFTypeCallbacks(
        const CFSetCallBacks *callbacks) {
    if(!callbacks) return false;
    return callbacks->version == 0 &&
        !callbacks->retain &&
        !callbacks->release &&
        callbacks->equal == (CFSetEqualCallBack)CFEqual &&
        (callbacks->copyDescription == NULL ||
         callbacks->copyDescription ==
             (CFSetCopyDescriptionCallBack)CFCopyDescription);
}

static LC32CoreFoundationCallbacksMode LC32SetCallbacksMode(
        const CFSetCallBacks *callbacks) {
    if(!callbacks) return LC32CoreFoundationCallbacksNull;
    const CFSetCallBacks zeroCallbacks = {};
    if(memcmp(callbacks, &zeroCallbacks, sizeof(*callbacks)) == 0)
        return LC32CoreFoundationCallbacksNull;
    if(LC32SetUsesCFTypeCallbacks(callbacks))
        return LC32CoreFoundationCallbacksCFType;
    if(LC32SetUsesWeakCFTypeCallbacks(callbacks))
        return LC32CoreFoundationCallbacksWeakCFType;
    return LC32CoreFoundationCallbacksInvalid;
}

static Boolean LC32SetValidCount(CFIndex count) {
    return count >= 0 && (uint64_t)count <= LC32MaximumSetEntries;
}

static uint64_t *LC32CopySetHostValues(const void **values,
                                        CFIndex count) {
    if(!count) return NULL;
    if(!values || !LC32SetValidCount(count) ||
       (uint64_t)count > SIZE_MAX / sizeof(uint64_t)) return NULL;

    uint64_t *hostValues = malloc((size_t)count * sizeof(*hostValues));
    if(!hostValues) return NULL;
    for(CFIndex index = 0; index < count; ++index) {
        if(!values[index] ||
           !(hostValues[index] = LC32_CF_HOST(values[index]))) {
            free(hostValues);
            return NULL;
        }
    }
    return hostValues;
}

CFSetRef CFSetCreate(CFAllocatorRef allocator, const void **values,
                     CFIndex numValues,
                     const CFSetCallBacks *callbacks) {
    (void)allocator;
    if(!LC32SetValidCount(numValues) || (numValues && !values))
        return NULL;

    const LC32CoreFoundationCallbacksMode mode =
        LC32SetCallbacksMode(callbacks);
    if(mode == LC32CoreFoundationCallbacksWeakCFType ||
       mode == LC32CoreFoundationCallbacksInvalid) {
        LC32CustomCFSet *custom = LC32CustomSetCreate(
            numValues, callbacks, true);
        if(!custom) return NULL;
        for(CFIndex index = 0; index < numValues; ++index) {
            LC32CustomSetAdd(custom, values[index]);
        }
        custom->mutableFlag = false;
        return (CFSetRef)custom;
    }

    uint64_t *hostValues = LC32CopySetHostValues(values, numValues);
    if(numValues && !hostValues) return NULL;
    CFSetRef result = (CFSetRef)LC32_CF_CALL(
        LC32CoreFoundationOpSetCreate,
        LC32_CF_U32((uintptr_t)hostValues), LC32_CF_U32(numValues),
        LC32_CF_U32(mode));
    free(hostValues);
    return result;
}

CFSetRef CFSetCreateCopy(CFAllocatorRef allocator, CFSetRef set) {
    (void)allocator;
    if(!set) return NULL;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) return (CFSetRef)[custom copy];
    return (CFSetRef)LC32_CF_CALL(
        LC32CoreFoundationOpSetCreateCopy, LC32_CF_HOST(set));
}

CFMutableSetRef CFSetCreateMutable(CFAllocatorRef allocator,
                                   CFIndex capacity,
                                   const CFSetCallBacks *callbacks) {
    (void)allocator;
    if(!LC32SetValidCount(capacity)) return NULL;
    const LC32CoreFoundationCallbacksMode mode =
        LC32SetCallbacksMode(callbacks);
    if(mode == LC32CoreFoundationCallbacksWeakCFType ||
       mode == LC32CoreFoundationCallbacksInvalid) {
        return (CFMutableSetRef)LC32CustomSetCreate(
            capacity, callbacks, true);
    }
    CFMutableSetRef result = (CFMutableSetRef)LC32_CF_CALL(
        LC32CoreFoundationOpSetCreateMutable,
        LC32_CF_U32(capacity), LC32_CF_U32(mode));
    return result;
}

CFMutableSetRef CFSetCreateMutableCopy(CFAllocatorRef allocator,
                                       CFIndex capacity, CFSetRef set) {
    (void)allocator;
    if(!set || !LC32SetValidCount(capacity)) return NULL;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        return (CFMutableSetRef)LC32CustomSetClone(
            custom, capacity, true);
    }
    return (CFMutableSetRef)LC32_CF_CALL(
        LC32CoreFoundationOpSetCreateMutableCopy,
        LC32_CF_U32(capacity), LC32_CF_HOST(set));
}

CFIndex CFSetGetCount(CFSetRef set) {
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) return (CFIndex)custom->count;
    return set ? (CFIndex)LC32_CF_CALL(
        LC32CoreFoundationOpSetGetCount, LC32_CF_HOST(set)) : 0;
}

Boolean CFSetContainsValue(CFSetRef set, const void *value) {
    if(!set) return false;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) return LC32CustomSetFindIndex(custom, value) >= 0;
    return value && LC32_CF_CALL(
        LC32CoreFoundationOpSetContainsValue,
        LC32_CF_HOST(set), LC32_CF_HOST(value)) != 0;
}

CFIndex CFSetGetCountOfValue(CFSetRef set, const void *value) {
    return CFSetContainsValue(set, value) ? 1 : 0;
}

const void *CFSetGetValue(CFSetRef set, const void *value) {
    if(!set) return NULL;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        const CFIndex idx = LC32CustomSetFindIndex(custom, value);
        return idx >= 0 ? custom->values[idx] : NULL;
    }
    if(!value) return NULL;
    return (const void *)LC32_CF_CALL(LC32CoreFoundationOpSetGetValue,
        LC32_CF_HOST(set), LC32_CF_HOST(value));
}

Boolean CFSetGetValueIfPresent(CFSetRef set, const void *candidate,
                               const void **value) {
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        const CFIndex idx = LC32CustomSetFindIndex(custom, candidate);
        if(idx < 0) return false;
        if(value) *value = custom->values[idx];
        return true;
    }
    const void *result = CFSetGetValue(set, candidate);
    if(!result) return false;
    if(value) *value = result;
    return true;
}

void CFSetGetValues(CFSetRef set, const void **values) {
    if(!set || !values) return;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        if(custom->count)
            memcpy(values, custom->values, custom->count * sizeof(void *));
        return;
    }
    LC32_CF_CALL(LC32CoreFoundationOpSetGetValues,
        LC32_CF_HOST(set), LC32_CF_U32((uintptr_t)values));
}

void CFSetApplyFunction(CFSetRef set, CFSetApplierFunction applier,
                        void *context) {
    if(!set || !applier) return;

    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        const size_t n = custom->count;
        if(!n) return;
        const void **snapshot = malloc(n * sizeof(void *));
        if(!snapshot) return;
        memcpy(snapshot, custom->values, n * sizeof(void *));
        CFRetain(set);
        for(size_t i = 0; i < n; ++i)
            applier(snapshot[i], context);
        CFRelease(set);
        free(snapshot);
        return;
    }

    /*
     * The callback is ARM32 code and cannot be forwarded to native CF.  Take
     * a guest-pointer snapshot through the existing bridge, then invoke the
     * callback entirely on the guest side.
     */
    const CFIndex count = CFSetGetCount(set);
    if(count <= 0) return;
    if(!LC32SetValidCount(count) ||
       (uint64_t)count > SIZE_MAX / sizeof(void *)) return;

    const void **values = calloc((size_t)count, sizeof(*values));
    if(!values) return;
    CFSetGetValues(set, values);

    /* kCFTypeSetCallBacks cannot hold NULL, so a zero entry means the host
     * bridge declined or could not complete the snapshot. */
    for(CFIndex index = 0; index < count; ++index) {
        if(!values[index]) {
            free(values);
            return;
        }
    }
    for(CFIndex index = 0; index < count; ++index)
        applier(values[index], context);
    free(values);
}

void CFSetAddValue(CFMutableSetRef set, const void *value) {
    if(!set) return;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        LC32CustomSetAdd(custom, value);
        return;
    }
    if(!value) return;
    LC32_CF_CALL(LC32CoreFoundationOpSetAddValue,
        LC32_CF_HOST(set), LC32_CF_HOST(value));
}

void CFSetReplaceValue(CFMutableSetRef set, const void *value) {
    if(CFSetContainsValue(set, value)) CFSetSetValue(set, value);
}

void CFSetSetValue(CFMutableSetRef set, const void *value) {
    if(!set) return;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        LC32CustomSetSet(custom, value);
        return;
    }
    if(!value) return;
    LC32_CF_CALL(LC32CoreFoundationOpSetSetValue,
        LC32_CF_HOST(set), LC32_CF_HOST(value));
}

void CFSetRemoveValue(CFMutableSetRef set, const void *value) {
    if(!set) return;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        LC32CustomSetRemove(custom, value);
        return;
    }
    if(!value) return;
    LC32_CF_CALL(LC32CoreFoundationOpSetRemoveValue,
        LC32_CF_HOST(set), LC32_CF_HOST(value));
}

void CFSetRemoveAllValues(CFMutableSetRef set) {
    if(!set) return;
    LC32CustomCFSet *custom = LC32AsCustomSet(set);
    if(custom) {
        if(custom->mutableFlag) LC32CustomSetRemoveAll(custom);
        return;
    }
    LC32_CF_CALL(LC32CoreFoundationOpSetRemoveAllValues,
        LC32_CF_HOST(set));
}
