#import <CoreFoundation/CoreFoundation+LC32.h>
#import <dispatch/dispatch.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static_assert(sizeof(CFPropertyListFormat) == sizeof(int32_t),
    "CFPropertyListFormat must use the ARM32 integer ABI");
static_assert(sizeof(CFErrorRef) == sizeof(uint32_t),
    "CFErrorRef must use the ARM32 pointer ABI");

/* Matches LC32CoreFoundationOpCollectionHasGuestWords in CoreFoundation.mm.
 * Lift into LC32CoreFoundationBridge.h in Stage 2 integration. */
static const LC32CoreFoundationOpcode
    LC32CoreFoundationOpCollectionHasGuestWordsLocal =
        (LC32CoreFoundationOpcode)1701;

extern Boolean LC32CFDictionaryHasNullCallbacks(CFDictionaryRef dictionary);

static BOOL LC32IsDispatchData(id object) {
    for(Class cls = object_getClass(object); cls;
            cls = class_getSuperclass(cls)) {
        const char *name = class_getName(cls);
        if(name && strcmp(name, "OS_dispatch_data") == 0) return YES;
    }
    return NO;
}

static BOOL LC32IsCustomCFDictionary(CFPropertyListRef value) {
    if(!value) return NO;
    Class cls = objc_getClass("LC32CustomCFDictionary");
    return cls && [(id)value isKindOfClass:cls];
}

typedef struct {
    const void **slots;
    size_t capacity;
    size_t count;
} LC32PlistVisitedSet;

static Boolean LC32PlistVisitedContains(const LC32PlistVisitedSet *set,
                                        const void *ptr) {
    if(!set->capacity) return false;
    const size_t mask = set->capacity - 1;
    size_t idx = (((uintptr_t)ptr >> 3) * 2654435761u) & mask;
    while(set->slots[idx]) {
        if(set->slots[idx] == ptr) return true;
        idx = (idx + 1) & mask;
    }
    return false;
}

static Boolean LC32PlistVisitedInsert(LC32PlistVisitedSet *set,
                                      const void *ptr) {
    if(set->count * 2 >= set->capacity) {
        size_t newCap = set->capacity ? set->capacity * 2 : 64;
        const void **newSlots = calloc(newCap, sizeof(const void *));
        if(!newSlots) return false;
        const size_t mask = newCap - 1;
        for(size_t i = 0; i < set->capacity; ++i) {
            const void *existing = set->slots[i];
            if(!existing) continue;
            size_t idx = (((uintptr_t)existing >> 3) * 2654435761u) & mask;
            while(newSlots[idx]) idx = (idx + 1) & mask;
            newSlots[idx] = existing;
        }
        free(set->slots);
        set->slots = newSlots;
        set->capacity = newCap;
    }
    const size_t mask = set->capacity - 1;
    size_t idx = (((uintptr_t)ptr >> 3) * 2654435761u) & mask;
    while(set->slots[idx]) {
        if(set->slots[idx] == ptr) return false;
        idx = (idx + 1) & mask;
    }
    set->slots[idx] = ptr;
    set->count++;
    return true;
}

static Boolean LC32CollectionContainsGuestWords(CFTypeRef collection) {
    if(!collection) return false;
    return LC32_CF_CALL(LC32CoreFoundationOpCollectionHasGuestWordsLocal,
        LC32_CF_HOST(collection)) != 0;
}

static CFPropertyListRef LC32ConvertCustomPlistNode(
        CFPropertyListRef node, unsigned depth,
        LC32PlistVisitedSet *cleanContainers,
        BOOL *didConvert, BOOL *outInvalid) {
    if(!node || depth > 512) {
        if(outInvalid) *outInvalid = YES;
        return NULL;
    }
    if(cleanContainers && LC32PlistVisitedContains(cleanContainers, node)) {
        return (CFPropertyListRef)CFRetain(node);
    }
    if(LC32IsCustomCFDictionary(node)) {
        const CFIndex count = CFDictionaryGetCount((CFDictionaryRef)node);
        CFMutableDictionaryRef out = CFDictionaryCreateMutable(
            kCFAllocatorDefault, count,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if(!out) {
            if(outInvalid) *outInvalid = YES;
            return NULL;
        }
        if(count > 0) {
            const void **keys = calloc((size_t)count, sizeof(void *));
            const void **vals = calloc((size_t)count, sizeof(void *));
            if(!keys || !vals) {
                free(keys);
                free(vals);
                CFRelease(out);
                if(outInvalid) *outInvalid = YES;
                return NULL;
            }
            CFDictionaryGetKeysAndValues(
                (CFDictionaryRef)node, keys, vals);
            for(CFIndex i = 0; i < count; ++i) {
                if(!keys[i] || !vals[i]) {
                    free(keys);
                    free(vals);
                    CFRelease(out);
                    if(outInvalid) *outInvalid = YES;
                    return NULL;
                }
                BOOL keyChanged = NO;
                BOOL valChanged = NO;
                BOOL childInvalid = NO;
                CFPropertyListRef convertedKey =
                    LC32ConvertCustomPlistNode(
                        keys[i], depth + 1, cleanContainers,
                        &keyChanged, &childInvalid);
                if(childInvalid) {
                    if(convertedKey) CFRelease(convertedKey);
                    free(keys);
                    free(vals);
                    CFRelease(out);
                    if(outInvalid) *outInvalid = YES;
                    return NULL;
                }
                CFPropertyListRef convertedVal =
                    LC32ConvertCustomPlistNode(
                        vals[i], depth + 1, cleanContainers,
                        &valChanged, &childInvalid);
                if(childInvalid) {
                    if(convertedKey) CFRelease(convertedKey);
                    if(convertedVal) CFRelease(convertedVal);
                    free(keys);
                    free(vals);
                    CFRelease(out);
                    if(outInvalid) *outInvalid = YES;
                    return NULL;
                }
                if(convertedKey && convertedVal) {
                    CFDictionarySetValue(out, convertedKey, convertedVal);
                }
                if(convertedKey) CFRelease(convertedKey);
                if(convertedVal) CFRelease(convertedVal);
            }
            free(keys);
            free(vals);
        }
        if(didConvert) *didConvert = YES;
        return out;
    }

    const CFTypeID typeID = CFGetTypeID(node);
    if(typeID == CFDictionaryGetTypeID()) {
        if(LC32CFDictionaryHasNullCallbacks((CFDictionaryRef)node)) {
            if(LC32CollectionContainsGuestWords(node)) {
                if(outInvalid) *outInvalid = YES;
                return NULL;
            }
            /* NULL-callback dictionary holds native objects only; pass unchanged. */
            if(cleanContainers) LC32PlistVisitedInsert(cleanContainers, node);
            return (CFPropertyListRef)CFRetain(node);
        }
        NSDictionary *dict = (NSDictionary *)node;
        BOOL anyChanged = NO;
        CFMutableDictionaryRef out = nil;
        for(id key in dict) {
            id val = [dict objectForKey:key];
            BOOL childChanged = NO;
            BOOL childInvalid = NO;
            CFPropertyListRef convertedVal =
                LC32ConvertCustomPlistNode(
                    val, depth + 1, cleanContainers,
                    &childChanged, &childInvalid);
            if(childInvalid) {
                if(convertedVal) CFRelease(convertedVal);
                if(out) CFRelease(out);
                if(outInvalid) *outInvalid = YES;
                return NULL;
            }
            if(childChanged) {
                if(!anyChanged) {
                    out = CFDictionaryCreateMutableCopy(
                        kCFAllocatorDefault, 0, (CFDictionaryRef)dict);
                    anyChanged = YES;
                }
                if(out && convertedVal) {
                    CFDictionarySetValue(out, key, convertedVal);
                }
            }
            if(convertedVal) CFRelease(convertedVal);
        }
        if(anyChanged && out) {
            if(didConvert) *didConvert = YES;
            return out;
        }
        if(out) CFRelease(out);
        if(cleanContainers) LC32PlistVisitedInsert(cleanContainers, node);
        return (CFPropertyListRef)CFRetain(node);
    }

    if(typeID == CFArrayGetTypeID()) {
        if(LC32CollectionContainsGuestWords(node)) {
            if(outInvalid) *outInvalid = YES;
            return NULL;
        }
        NSArray *array = (NSArray *)node;
        const NSUInteger count = array.count;
        BOOL anyChanged = NO;
        CFMutableArrayRef out = NULL;
        for(NSUInteger i = 0; i < count; ++i) {
            id item = [array objectAtIndex:i];
            BOOL childChanged = NO;
            BOOL childInvalid = NO;
            CFPropertyListRef convertedItem =
                LC32ConvertCustomPlistNode(
                    item, depth + 1, cleanContainers,
                    &childChanged, &childInvalid);
            if(childInvalid) {
                if(convertedItem) CFRelease(convertedItem);
                if(out) CFRelease(out);
                if(outInvalid) *outInvalid = YES;
                return NULL;
            }
            if(childChanged) {
                if(!anyChanged) {
                    out = CFArrayCreateMutableCopy(
                        kCFAllocatorDefault, 0, (CFArrayRef)array);
                    anyChanged = YES;
                }
                if(out && convertedItem) {
                    CFArraySetValueAtIndex(out, (CFIndex)i, convertedItem);
                }
            }
            if(convertedItem) CFRelease(convertedItem);
        }
        if(anyChanged && out) {
            if(didConvert) *didConvert = YES;
            return out;
        }
        if(out) CFRelease(out);
        if(cleanContainers) LC32PlistVisitedInsert(cleanContainers, node);
        return (CFPropertyListRef)CFRetain(node);
    }

    return (CFPropertyListRef)CFRetain(node);
}

Boolean LC32PreparePropertyListForBridge(
        CFPropertyListRef *propertyList,
        CFPropertyListRef *ownedReplacement) {
    if(ownedReplacement) *ownedReplacement = NULL;
    if(!propertyList || !*propertyList) return true;
    LC32PlistVisitedSet cleanContainers = {};
    BOOL changed = NO;
    BOOL invalid = NO;
    CFPropertyListRef converted = LC32ConvertCustomPlistNode(
        *propertyList, 0, &cleanContainers, &changed, &invalid);
    free(cleanContainers.slots);
    if(invalid || !converted) {
        if(converted) CFRelease(converted);
        return false;
    }
    if(changed) {
        *propertyList = converted;
        if(ownedReplacement) *ownedReplacement = converted;
    } else {
        CFRelease(converted);
    }
    return true;
}

static CFPropertyListRef LC32CopySanitizedPropertyList(
        CFPropertyListRef propertyList) {
    if(!propertyList) return NULL;
    CFPropertyListRef effective = propertyList;
    CFPropertyListRef owned = NULL;
    if(!LC32PreparePropertyListForBridge(&effective, &owned)) {
        return NULL;
    }
    return owned ? owned : (CFPropertyListRef)CFRetain(propertyList);
}

CFPropertyListRef CFPropertyListCreateDeepCopy(
        CFAllocatorRef allocator, CFPropertyListRef propertyList,
        CFOptionFlags mutabilityOption) {
    (void)allocator;
    if(!propertyList ||
       mutabilityOption > kCFPropertyListMutableContainersAndLeaves) {
        return NULL;
    }
    CFPropertyListRef sanitized = LC32CopySanitizedPropertyList(propertyList);
    if(!sanitized) return NULL;
    CFPropertyListRef result = (CFPropertyListRef)LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListCreateDeepCopy,
        LC32_CF_HOST(sanitized), LC32_CF_U32(mutabilityOption));
    CFRelease(sanitized);
    return result;
}

CFPropertyListRef CFPropertyListCreateWithData(
        CFAllocatorRef allocator, CFDataRef data, CFOptionFlags options,
        CFPropertyListFormat *format, CFErrorRef *error) {
    /* Host allocators cannot be used with guest objects. */
    (void)allocator;
    if(!data) {
        if(error) *error = NULL;
        return NULL;
    }

    const void *bytes = NULL;
    size_t length = 0;
    dispatch_data_t mappedData = NULL;
    if(LC32IsDispatchData((id)data)) {
        /*
         * Security on iOS 10 passes dispatch_data_t to this API. That object
         * is native to the guest libdispatch and has no host Objective-C
         * peer; asking for host_self would manufacture an uninitialized
         * OS_dispatch_data on the host. Flatten it while the returned map is
         * alive, then let the synchronous bridge copy those guest bytes.
         */
        mappedData = dispatch_data_create_map(
            (dispatch_data_t)data, &bytes, &length);
        if(!mappedData) {
            if(error) *error = NULL;
            return NULL;
        }
    } else {
        const CFIndex dataLength = CFDataGetLength(data);
        if(dataLength < 0) {
            if(error) *error = NULL;
            return NULL;
        }
        length = (size_t)dataLength;
        bytes = CFDataGetBytePtr(data);
    }

    CFPropertyListRef result = NULL;
    if(length <= UINT32_MAX && (!length || bytes)) {
        result = (CFPropertyListRef)LC32_CF_CALL(
            LC32CoreFoundationOpPropertyListCreateWithData,
            LC32_CF_U32((uintptr_t)bytes), LC32_CF_U32(length),
            LC32_CF_U32(options), LC32_CF_U32((uintptr_t)format),
            LC32_CF_U32((uintptr_t)error));
    } else if(error) {
        *error = NULL;
    }

    if(mappedData) dispatch_release(mappedData);
    return result;
}

CFDataRef CFPropertyListCreateData(
        CFAllocatorRef allocator, CFPropertyListRef propertyList,
        CFPropertyListFormat format, CFOptionFlags options,
        CFErrorRef *error) {
    (void)allocator;
    if(!propertyList) {
        if(error) *error = NULL;
        return NULL;
    }
    CFPropertyListRef sanitized = LC32CopySanitizedPropertyList(propertyList);
    if(!sanitized) {
        if(error) *error = NULL;
        return NULL;
    }
    CFDataRef data = (CFDataRef)LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListCreateData,
        LC32_CF_HOST(sanitized), LC32_CF_U32(format),
        LC32_CF_U32(options), LC32_CF_U32((uintptr_t)error));
    CFRelease(sanitized);
    return data;
}

Boolean CFPropertyListIsValid(CFPropertyListRef propertyList,
                              CFPropertyListFormat format) {
    if(!propertyList) return false;
    CFPropertyListRef sanitized = LC32CopySanitizedPropertyList(propertyList);
    if(!sanitized) return false;
    const Boolean valid = LC32_CF_CALL(
        LC32CoreFoundationOpPropertyListIsValid,
        LC32_CF_HOST(sanitized), LC32_CF_U32(format));
    CFRelease(sanitized);
    return valid;
}

CFDataRef CFPropertyListCreateXMLData(CFAllocatorRef allocator,
                                      CFPropertyListRef propertyList) {
    return CFPropertyListCreateData(allocator, propertyList,
        kCFPropertyListXMLFormat_v1_0, 0, NULL);
}

CFPropertyListRef CFPropertyListCreateFromXMLData(
        CFAllocatorRef allocator, CFDataRef data,
        CFOptionFlags mutabilityOption, CFStringRef *errorString) {
    if(errorString) *errorString = NULL;

    CFErrorRef error = NULL;
    CFPropertyListRef propertyList = CFPropertyListCreateWithData(
        allocator, data, mutabilityOption, NULL, &error);
    if(error) {
        if(errorString) *errorString = CFErrorCopyDescription(error);
        CFRelease(error);
    }
    return propertyList;
}
