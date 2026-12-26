#import <CoreFoundation/CoreFoundation+LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {
    LC32MaximumDictionaryApplyEntries = 1024 * 1024,
};

@interface LC32CFDictionaryCallbackModes : NSObject {
@public
    LC32CoreFoundationCallbacksMode keyMode;
    LC32CoreFoundationCallbacksMode valueMode;
}
@end

@implementation LC32CFDictionaryCallbackModes
@end

/*
 * Guest-side backing for dictionaries created with custom retain/release/equal/hash
 * callbacks whose ARM32 function pointers cannot run inside the native host CF.
 */
@interface LC32CustomCFDictionary : NSObject {
@public
    CFDictionaryKeyCallBacks keyCallbacks;
    CFDictionaryValueCallBacks valueCallbacks;
    Boolean mutableFlag;
    size_t count;
    size_t capacity;
    const void **keys;
    const void **values;
}
@end

static Boolean LC32CustomDictionaryKeysEqual(
        LC32CustomCFDictionary *d, const void *a, const void *b) {
    if(a == b) return true;
    return d->keyCallbacks.equal ? d->keyCallbacks.equal(a, b) != 0 : false;
}

static Boolean LC32CustomDictionaryValuesEqual(
        LC32CustomCFDictionary *d, const void *a, const void *b) {
    if(a == b) return true;
    return d->valueCallbacks.equal ? d->valueCallbacks.equal(a, b) != 0 : false;
}

static CFIndex LC32CustomDictionaryFindIndex(
        LC32CustomCFDictionary *d, const void *key) {
    for(size_t i = 0; i < d->count; ++i) {
        if(LC32CustomDictionaryKeysEqual(d, d->keys[i], key))
            return (CFIndex)i;
    }
    return -1;
}

static Boolean LC32CustomDictionaryReserve(
        LC32CustomCFDictionary *d, size_t needed) {
    if(needed <= d->capacity) return true;
    size_t nextCap = d->capacity ? d->capacity * 2 : 8;
    while(nextCap < needed) {
        if(nextCap > SIZE_MAX / 2) {
            nextCap = needed;
            break;
        }
        nextCap *= 2;
    }
    if(nextCap > SIZE_MAX / sizeof(void *)) return false;
    const void **newKeys = realloc(d->keys, nextCap * sizeof(void *));
    if(!newKeys) return false;
    d->keys = newKeys;
    const void **newValues = realloc(d->values, nextCap * sizeof(void *));
    if(!newValues) return false;
    d->values = newValues;
    d->capacity = nextCap;
    return true;
}

static void LC32CustomDictionarySet(
        LC32CustomCFDictionary *d, const void *key, const void *value) {
    if(!d->mutableFlag) return;
    const CFIndex existing = LC32CustomDictionaryFindIndex(d, key);
    const void *retainedVal = (value && d->valueCallbacks.retain)
        ? d->valueCallbacks.retain(NULL, value) : value;
    if(existing >= 0) {
        const void *oldVal = d->values[existing];
        d->values[existing] = retainedVal;
        if(oldVal && d->valueCallbacks.release)
            d->valueCallbacks.release(NULL, oldVal);
        return;
    }
    if(!LC32CustomDictionaryReserve(d, d->count + 1)) {
        if(retainedVal && d->valueCallbacks.release)
            d->valueCallbacks.release(NULL, retainedVal);
        return;
    }
    const void *retainedKey = (key && d->keyCallbacks.retain)
        ? d->keyCallbacks.retain(NULL, key) : key;
    d->keys[d->count] = retainedKey;
    d->values[d->count] = retainedVal;
    ++d->count;
}

static void LC32CustomDictionaryRemove(
        LC32CustomCFDictionary *d, const void *key) {
    if(!d->mutableFlag) return;
    const CFIndex idx = LC32CustomDictionaryFindIndex(d, key);
    if(idx < 0) return;
    const void *oldKey = d->keys[idx];
    const void *oldVal = d->values[idx];
    const size_t last = d->count - 1;
    if((size_t)idx != last) {
        d->keys[idx] = d->keys[last];
        d->values[idx] = d->values[last];
    }
    --d->count;
    if(oldKey && d->keyCallbacks.release)
        d->keyCallbacks.release(NULL, oldKey);
    if(oldVal && d->valueCallbacks.release)
        d->valueCallbacks.release(NULL, oldVal);
}

static void LC32CustomDictionaryRemoveAll(LC32CustomCFDictionary *d) {
    const size_t n = d->count;
    d->count = 0;
    for(size_t i = 0; i < n; ++i) {
        if(d->keys[i] && d->keyCallbacks.release)
            d->keyCallbacks.release(NULL, d->keys[i]);
        if(d->values[i] && d->valueCallbacks.release)
            d->valueCallbacks.release(NULL, d->values[i]);
    }
}

static LC32CustomCFDictionary *LC32CustomDictionaryCreate(
        CFIndex capacity,
        const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks,
        Boolean isMutable) {
    LC32CustomCFDictionary *d = [LC32CustomCFDictionary new];
    if(!d) return nil;
    if(keyCallbacks) d->keyCallbacks = *keyCallbacks;
    if(valueCallbacks) d->valueCallbacks = *valueCallbacks;
    d->mutableFlag = isMutable;
    if(capacity > 0) (void)LC32CustomDictionaryReserve(d, (size_t)capacity);
    return d;
}

static LC32CustomCFDictionary *LC32CustomDictionaryClone(
        LC32CustomCFDictionary *src, CFIndex capacity, Boolean isMutable) {
    const size_t cap = capacity > (CFIndex)src->count
        ? (size_t)capacity : src->count;
    LC32CustomCFDictionary *dst = LC32CustomDictionaryCreate(
        (CFIndex)cap, &src->keyCallbacks, &src->valueCallbacks, true);
    if(!dst) return nil;
    for(size_t i = 0; i < src->count; ++i) {
        LC32CustomDictionarySet(dst, src->keys[i], src->values[i]);
    }
    dst->mutableFlag = isMutable;
    return dst;
}

static LC32CustomCFDictionary *LC32AsCustomDictionary(CFDictionaryRef dict) {
    if(!dict) return nil;
    return [(id)dict isKindOfClass:[LC32CustomCFDictionary class]]
        ? (LC32CustomCFDictionary *)dict : nil;
}

@implementation LC32CustomCFDictionary

- (id)copyWithZone:(NSZone *)zone {
    (void)zone;
    if(!self->mutableFlag) return [self retain];
    return LC32CustomDictionaryClone(self, (CFIndex)self->count, false);
}

- (id)mutableCopyWithZone:(NSZone *)zone {
    (void)zone;
    return LC32CustomDictionaryClone(self, (CFIndex)self->count, true);
}

- (void)dealloc {
    LC32CustomDictionaryRemoveAll(self);
    free(self->keys);
    free(self->values);
    self->keys = NULL;
    self->values = NULL;
    [super dealloc];
}

@end

static char LC32DictionaryCallbackModesAssociationKey;

static void LC32SetDictionaryCallbackModes(
        CFDictionaryRef dictionary,
        LC32CoreFoundationCallbacksMode keyMode,
        LC32CoreFoundationCallbacksMode valueMode) {
    if(!dictionary) return;
    LC32CFDictionaryCallbackModes *modes =
        [LC32CFDictionaryCallbackModes new];
    modes->keyMode = keyMode;
    modes->valueMode = valueMode;
    objc_setAssociatedObject((id)dictionary,
        &LC32DictionaryCallbackModesAssociationKey, modes,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [modes release];
}

static LC32CFDictionaryCallbackModes *LC32DictionaryCallbackModes(
        CFDictionaryRef dictionary) {
    return dictionary ? objc_getAssociatedObject((id)dictionary,
        &LC32DictionaryCallbackModesAssociationKey) : nil;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryKeyMode(
        CFDictionaryRef dictionary) {
    LC32CFDictionaryCallbackModes *modes =
        LC32DictionaryCallbackModes(dictionary);
    return modes ? modes->keyMode : LC32CoreFoundationCallbacksCFType;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryValueMode(
        CFDictionaryRef dictionary) {
    LC32CFDictionaryCallbackModes *modes =
        LC32DictionaryCallbackModes(dictionary);
    return modes ? modes->valueMode : LC32CoreFoundationCallbacksCFType;
}

Boolean LC32CFDictionaryHasNullCallbacks(CFDictionaryRef dictionary) {
    if(!dictionary || LC32AsCustomDictionary(dictionary)) return false;
    return LC32DictionaryKeyMode(dictionary) == LC32CoreFoundationCallbacksNull ||
        LC32DictionaryValueMode(dictionary) == LC32CoreFoundationCallbacksNull;
}

static uint64_t LC32DictionaryOperand(
        const void *value, LC32CoreFoundationCallbacksMode mode) {
    return mode == LC32CoreFoundationCallbacksNull
        ? LC32_CF_U32((uintptr_t)value) : LC32_CF_HOST(value);
}

static void LC32CopyObjectDictionaryEntry(
        const void *key, const void *value, void *context) {
    CFDictionarySetValue((CFMutableDictionaryRef)context, key, value);
}

CFDictionaryRef LC32CopyDictionaryWithObjectEntries(CFDictionaryRef dictionary) {
    if(!dictionary) return NULL;
    if(LC32DictionaryKeyMode(dictionary) != LC32CoreFoundationCallbacksNull &&
       LC32DictionaryValueMode(dictionary) != LC32CoreFoundationCallbacksNull)
        return (CFDictionaryRef)CFRetain(dictionary);

    // Raw CF containers must keep guest pointer identity for normal CF calls.
    // Only an explicitly object-valued consumer may request this native-object
    // snapshot. ApplyFunction decodes each side using the source's own modes;
    // SetValue then converts the guest objects using the destination's modes.
    CFMutableDictionaryRef copy = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if(copy) CFDictionaryApplyFunction(dictionary, LC32CopyObjectDictionaryEntry, copy);
    return copy;
}

extern const void *__CFTypeCollectionRetain(CFAllocatorRef allocator,
                                             const void *ptr);
extern void __CFTypeCollectionRelease(CFAllocatorRef allocator,
                                      const void *ptr);

static CFHashCode LC32CFTypeCollectionHash(const void *ptr) {
    return [(id)ptr hash];
}

const CFDictionaryKeyCallBacks kCFTypeDictionaryKeyCallBacks = {
    0,
    __CFTypeCollectionRetain,
    __CFTypeCollectionRelease,
    (CFDictionaryCopyDescriptionCallBack)CFCopyDescription,
    (CFDictionaryEqualCallBack)CFEqual,
    LC32CFTypeCollectionHash,
};

const CFDictionaryValueCallBacks kCFTypeDictionaryValueCallBacks = {
    0,
    __CFTypeCollectionRetain,
    __CFTypeCollectionRelease,
    (CFDictionaryCopyDescriptionCallBack)CFCopyDescription,
    (CFDictionaryEqualCallBack)CFEqual,
};

static LC32CoreFoundationCallbacksMode LC32DictionaryKeyCallbacksMode(
        const CFDictionaryKeyCallBacks *callbacks) {
    if(!callbacks) return LC32CoreFoundationCallbacksNull;
    const CFDictionaryKeyCallBacks zeroCallbacks = {};
    if(memcmp(callbacks, &zeroCallbacks, sizeof(*callbacks)) == 0)
        return LC32CoreFoundationCallbacksNull;
    if(callbacks == &kCFTypeDictionaryKeyCallBacks ||
       memcmp(callbacks, &kCFTypeDictionaryKeyCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCFType;
    }
    if(callbacks == &kCFCopyStringDictionaryKeyCallBacks ||
       memcmp(callbacks, &kCFCopyStringDictionaryKeyCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCopyString;
    }
    if(callbacks->version == 0 && !callbacks->retain &&
       !callbacks->release &&
       callbacks->equal == (CFDictionaryEqualCallBack)CFEqual &&
       callbacks->hash == LC32CFTypeCollectionHash) {
        if(callbacks->copyDescription ==
                (CFDictionaryCopyDescriptionCallBack)CFCopyDescription) {
            return LC32CoreFoundationCallbacksWeakCFType;
        }
        if(!callbacks->copyDescription)
            return LC32CoreFoundationCallbacksWeakCFTypeNoDescription;
    }
    return LC32CoreFoundationCallbacksInvalid;
}

CFDictionaryRef CFDictionaryCreate(
        CFAllocatorRef allocator, const void **keys, const void **values,
        CFIndex numValues, const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks) {
    if(numValues < 0 || (numValues && (!keys || !values))) return NULL;

    CFMutableDictionaryRef mutableDictionary = CFDictionaryCreateMutable(
        allocator, numValues, keyCallbacks, valueCallbacks);
    if(!mutableDictionary) return NULL;
    const Boolean isCustom = LC32AsCustomDictionary(mutableDictionary) != nil;
    for(CFIndex index = 0; index < numValues; ++index) {
        if(!isCustom && (!keys[index] || !values[index])) {
            CFRelease(mutableDictionary);
            return NULL;
        }
        CFDictionarySetValue(mutableDictionary, keys[index], values[index]);
    }

    if(isCustom) {
        LC32CustomCFDictionary *custom = LC32AsCustomDictionary(mutableDictionary);
        custom->mutableFlag = false;
        return (CFDictionaryRef)custom;
    }
    CFDictionaryRef dictionary =
        (CFDictionaryRef)[(NSDictionary *)mutableDictionary copy];
    LC32SetDictionaryCallbackModes(dictionary,
        LC32DictionaryKeyMode(mutableDictionary),
        LC32DictionaryValueMode(mutableDictionary));
    CFRelease(mutableDictionary);
    return dictionary;
}

static LC32CoreFoundationCallbacksMode LC32DictionaryValueCallbacksMode(
        const CFDictionaryValueCallBacks *callbacks) {
    if(!callbacks) return LC32CoreFoundationCallbacksNull;
    const CFDictionaryValueCallBacks zeroCallbacks = {};
    if(memcmp(callbacks, &zeroCallbacks, sizeof(*callbacks)) == 0)
        return LC32CoreFoundationCallbacksNull;
    if(callbacks == &kCFTypeDictionaryValueCallBacks ||
       memcmp(callbacks, &kCFTypeDictionaryValueCallBacks,
              sizeof(*callbacks)) == 0) {
        return LC32CoreFoundationCallbacksCFType;
    }
    if(callbacks->version == 0 && !callbacks->retain &&
       !callbacks->release &&
       callbacks->equal == (CFDictionaryEqualCallBack)CFEqual) {
        if(callbacks->copyDescription ==
                (CFDictionaryCopyDescriptionCallBack)CFCopyDescription) {
            return LC32CoreFoundationCallbacksWeakCFType;
        }
        if(!callbacks->copyDescription)
            return LC32CoreFoundationCallbacksWeakCFTypeNoDescription;
    }
    /*
     * Only bridge standard CFType retain/release callbacks directly to native
     * CF.  Arbitrary guest retain/release pointers may manage raw C structs
     * (e.g., FontLabel's FontTable cmap cache) or custom ObjC assertions
     * rather than plain CFType objects, so route them through
     * LC32CustomCFDictionary where the guest callbacks actually execute.
     */
    if(callbacks->version == 0 &&
       callbacks->retain == (CFDictionaryRetainCallBack)__CFTypeCollectionRetain &&
       callbacks->release == (CFDictionaryReleaseCallBack)__CFTypeCollectionRelease &&
       !callbacks->copyDescription && !callbacks->equal) {
        return
            LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual;
    }
    return LC32CoreFoundationCallbacksInvalid;
}

CFMutableDictionaryRef CFDictionaryCreateMutable(
        CFAllocatorRef allocator, CFIndex capacity,
        const CFDictionaryKeyCallBacks *keyCallbacks,
        const CFDictionaryValueCallBacks *valueCallbacks) {
    (void)allocator;
    if(capacity < 0) return NULL;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyCallbacksMode(keyCallbacks);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueCallbacksMode(valueCallbacks);
    if(keyMode == LC32CoreFoundationCallbacksInvalid ||
       valueMode == LC32CoreFoundationCallbacksInvalid) {
        return (CFMutableDictionaryRef)LC32CustomDictionaryCreate(
            capacity, keyCallbacks, valueCallbacks, true);
    }
    CFMutableDictionaryRef dictionary =
        (CFMutableDictionaryRef)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryCreateMutable,
        LC32_CF_U32(capacity), LC32_CF_U32(keyMode),
        LC32_CF_U32(valueMode));
    LC32SetDictionaryCallbackModes(dictionary, keyMode, valueMode);
    return dictionary;
}

CFDictionaryRef CFDictionaryCreateCopy(CFAllocatorRef allocator,
                                       CFDictionaryRef dictionary) {
    (void)allocator;
    if(!dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) return (CFDictionaryRef)[custom copy];
    CFDictionaryRef copy =
        (CFDictionaryRef)[(NSDictionary *)dictionary copy];
    LC32SetDictionaryCallbackModes(copy,
        LC32DictionaryKeyMode(dictionary),
        LC32DictionaryValueMode(dictionary));
    return copy;
}

CFMutableDictionaryRef CFDictionaryCreateMutableCopy(
        CFAllocatorRef allocator, CFIndex capacity,
        CFDictionaryRef dictionary) {
    (void)allocator;
    if(capacity < 0 || !dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        return (CFMutableDictionaryRef)LC32CustomDictionaryClone(
            custom, capacity, true);
    }
    CFMutableDictionaryRef copy = (CFMutableDictionaryRef)
        [(NSDictionary *)dictionary mutableCopy];
    LC32SetDictionaryCallbackModes(copy,
        LC32DictionaryKeyMode(dictionary),
        LC32DictionaryValueMode(dictionary));
    return copy;
}

CFIndex CFDictionaryGetCount(CFDictionaryRef dictionary) {
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) return (CFIndex)custom->count;
    return dictionary ? (CFIndex)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryGetCount,
        LC32_CF_HOST(dictionary)) : 0;
}

CFIndex CFDictionaryGetCountOfKey(CFDictionaryRef dictionary,
                                  const void *key) {
    return CFDictionaryContainsKey(dictionary, key) ? 1 : 0;
}

Boolean CFDictionaryContainsKey(CFDictionaryRef dictionary,
                                const void *key) {
    if(!dictionary) return false;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) return LC32CustomDictionaryFindIndex(custom, key) >= 0;
    if(!key) return false;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    return LC32_CF_CALL(LC32CoreFoundationOpDictionaryContainsKey,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode)) != 0;
}

typedef struct {
    const void *candidate;
    LC32CoreFoundationCallbacksMode mode;
    CFIndex count;
} LC32CFDictionaryValueCountContext;

static Boolean LC32DictionaryValuesEqual(
        const void *first, const void *second,
        LC32CoreFoundationCallbacksMode mode) {
    if(first == second) return true;
    if(!first || !second) return false;
    switch(mode) {
        case LC32CoreFoundationCallbacksCFType:
        case LC32CoreFoundationCallbacksWeakCFType:
        case LC32CoreFoundationCallbacksWeakCFTypeNoDescription:
        case LC32CoreFoundationCallbacksCopyString:
            return CFEqual(first, second);
        case LC32CoreFoundationCallbacksNull:
        case LC32CoreFoundationCallbacksRetainedObjectNoDescriptionOrEqual:
        case LC32CoreFoundationCallbacksInvalid:
            return false;
    }
    return false;
}

static void LC32CountMatchingDictionaryValue(
        const void *key, const void *value, void *opaqueContext) {
    (void)key;
    LC32CFDictionaryValueCountContext *context = opaqueContext;
    if(LC32DictionaryValuesEqual(value, context->candidate,
                                 context->mode)) {
        ++context->count;
    }
}

CFIndex CFDictionaryGetCountOfValue(CFDictionaryRef dictionary,
                                    const void *value) {
    if(!dictionary) return 0;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        CFIndex matches = 0;
        for(size_t i = 0; i < custom->count; ++i) {
            if(LC32CustomDictionaryValuesEqual(custom, custom->values[i], value))
                ++matches;
        }
        return matches;
    }
    if(!value) return 0;
    LC32CFDictionaryValueCountContext context = {
        .candidate = value,
        .mode = LC32DictionaryValueMode(dictionary),
        .count = 0,
    };
    CFDictionaryApplyFunction(dictionary,
        LC32CountMatchingDictionaryValue, &context);
    return context.count;
}

Boolean CFDictionaryContainsValue(CFDictionaryRef dictionary,
                                  const void *value) {
    return CFDictionaryGetCountOfValue(dictionary, value) != 0;
}

const void *CFDictionaryGetValue(CFDictionaryRef dictionary,
                                 const void *key) {
    if(!dictionary) return NULL;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        const CFIndex idx = LC32CustomDictionaryFindIndex(custom, key);
        return idx >= 0 ? custom->values[idx] : NULL;
    }
    if(!key) return NULL;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueMode(dictionary);
    return (const void *)LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryGetValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode), LC32_CF_U32(valueMode));
}

Boolean CFDictionaryGetValueIfPresent(CFDictionaryRef dictionary,
                                      const void *key,
                                      const void **value) {
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        const CFIndex idx = LC32CustomDictionaryFindIndex(custom, key);
        if(idx < 0) return false;
        if(value) *value = custom->values[idx];
        return true;
    }
    const void *result = CFDictionaryGetValue(dictionary, key);
    if(!result) return false;
    if(value) *value = result;
    return true;
}

void CFDictionaryGetKeysAndValues(CFDictionaryRef dictionary,
                                  const void **keys,
                                  const void **values) {
    if(!dictionary || (!keys && !values)) return;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        if(keys && custom->count)
            memcpy(keys, custom->keys, custom->count * sizeof(void *));
        if(values && custom->count)
            memcpy(values, custom->values, custom->count * sizeof(void *));
        return;
    }
    LC32_CF_CALL(LC32CoreFoundationOpDictionaryGetKeysAndValues,
        LC32_CF_HOST(dictionary), LC32_CF_U32((uintptr_t)keys),
        LC32_CF_U32((uintptr_t)values),
        LC32_CF_U32(LC32DictionaryKeyMode(dictionary)),
        LC32_CF_U32(LC32DictionaryValueMode(dictionary)));
}

void CFDictionaryApplyFunction(CFDictionaryRef dictionary,
                               CFDictionaryApplierFunction applier,
                               void *context) {
    if(!dictionary || !applier) return;

    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        const size_t n = custom->count;
        if(!n) return;
        const size_t bytes = n * sizeof(void *);
        const void **snapshot = calloc(2, bytes);
        if(!snapshot) {
            CRSetCrashLogMessage(
                "LC32: CFDictionaryApplyFunction allocation failed");
            HALT;
        }
        const void **keys = snapshot;
        const void **values = (const void **)((uint8_t *)snapshot + bytes);
        memcpy(keys, custom->keys, bytes);
        memcpy(values, custom->values, bytes);
        CFRetain(dictionary);
        for(size_t i = 0; i < n; ++i) applier(keys[i], values[i], context);
        CFRelease(dictionary);
        free(snapshot);
        return;
    }

    const CFIndex count = CFDictionaryGetCount(dictionary);
    if(count <= 0) return;
    if((uint64_t)count > LC32MaximumDictionaryApplyEntries ||
       (uint64_t)count > SIZE_MAX / (2 * sizeof(void *))) {
        CRSetCrashLogMessage(
            "LC32: CFDictionaryApplyFunction collection is too large");
        HALT;
    }

    /*
     * The applier is an ARM32 function pointer, so it must never cross the
     * bridge into the native CoreFoundation implementation.  Snapshot the
     * bridged guest object pointers, then invoke the callback in guest code.
     */
    const size_t bytes = (size_t)count * sizeof(void *);
    const void **entries = calloc(1, bytes * 2);
    if(!entries) {
        CRSetCrashLogMessage(
            "LC32: CFDictionaryApplyFunction allocation failed");
        HALT;
    }
    const void **keys = entries;
    const void **values = (const void **)((uint8_t *)entries + bytes);

    CFRetain(dictionary);
    const uint32_t snapshotOK = LC32_CF_CALL(
        LC32CoreFoundationOpDictionaryGetKeysAndValues,
        LC32_CF_HOST(dictionary), LC32_CF_U32((uintptr_t)keys),
        LC32_CF_U32((uintptr_t)values),
        LC32_CF_U32(LC32DictionaryKeyMode(dictionary)),
        LC32_CF_U32(LC32DictionaryValueMode(dictionary)));
    if(!snapshotOK) {
        CFRelease(dictionary);
        free(entries);
        CRSetCrashLogMessage(
            "LC32: CFDictionaryApplyFunction snapshot failed");
        HALT;
    }
    for(CFIndex index = 0; index < count; ++index)
        applier(keys[index], values[index], context);
    CFRelease(dictionary);
    free(entries);
}

void CFDictionaryAddValue(CFMutableDictionaryRef dictionary,
                          const void *key, const void *value) {
    if(!CFDictionaryContainsKey(dictionary, key))
        CFDictionarySetValue(dictionary, key, value);
}

void CFDictionarySetValue(CFMutableDictionaryRef dictionary,
                          const void *key, const void *value) {
    if(!dictionary) return;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionarySet(custom, key, value);
        return;
    }
    if(!key || !value) return;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    const LC32CoreFoundationCallbacksMode valueMode =
        LC32DictionaryValueMode(dictionary);
    LC32_CF_CALL(LC32CoreFoundationOpDictionarySetValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode), LC32_CF_U32(valueMode),
        LC32DictionaryOperand(value, valueMode));
}

void CFDictionaryReplaceValue(CFMutableDictionaryRef dictionary,
                              const void *key, const void *value) {
    if(CFDictionaryContainsKey(dictionary, key))
        CFDictionarySetValue(dictionary, key, value);
}

void CFDictionaryRemoveValue(CFMutableDictionaryRef dictionary,
                             const void *key) {
    if(!dictionary) return;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        LC32CustomDictionaryRemove(custom, key);
        return;
    }
    if(!key) return;
    const LC32CoreFoundationCallbacksMode keyMode =
        LC32DictionaryKeyMode(dictionary);
    LC32_CF_CALL(LC32CoreFoundationOpDictionaryRemoveValue,
        LC32_CF_HOST(dictionary), LC32_CF_U32(keyMode),
        LC32DictionaryOperand(key, keyMode));
}

void CFDictionaryRemoveAllValues(CFMutableDictionaryRef dictionary) {
    if(!dictionary) return;
    LC32CustomCFDictionary *custom = LC32AsCustomDictionary(dictionary);
    if(custom) {
        if(custom->mutableFlag) LC32CustomDictionaryRemoveAll(custom);
        return;
    }
    [(NSMutableDictionary *)dictionary removeAllObjects];
}
