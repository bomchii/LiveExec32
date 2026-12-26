#import "../LC32/bridge.h"
#include "../LC32/dynarmic_internal.h"
#include "LC32PODType.h"
#import "../LC32/host_selector_hooks.h"

#include <array>
#include <mutex>
#include <string>
#include <unordered_map>

// Tracks invocation-owned C-string copies (across 4 KB guest page boundaries)
// and original guest pointers for NSInvocation getArgument:/setArgument: round-trips.
@interface LC32InvocationCStringStore : NSObject {
@public
    std::mutex mutex;
    struct Entry {
        u32 guestPtr = 0;
        std::string hostCopy;
    };
    std::unordered_map<int32_t, Entry> arguments;
    Entry returnValue;
}
@end

@implementation LC32InvocationCStringStore
@end

static const void *kLC32InvocationCStringStoreKey = &kLC32InvocationCStringStoreKey;

static LC32InvocationCStringStore *LC32GetInvocationCStringStore(
        NSInvocation *invocation, bool createIfMissing) {
    if(!invocation) return nil;
    @synchronized(invocation) {
        LC32InvocationCStringStore *store =
            objc_getAssociatedObject(invocation, kLC32InvocationCStringStoreKey);
        if(!store && createIfMissing) {
            store = [LC32InvocationCStringStore new];
            objc_setAssociatedObject(invocation, kLC32InvocationCStringStoreKey,
                store, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
#if !__has_feature(objc_arc)
            [store release];
#endif
        }
        return store;
    }
}

static bool LC32ReadGuestCStringAcrossPages(u32 guestPtr, std::string &out) {
    out.clear();
    if(!guestPtr) return false;
    constexpr size_t kMaxCStringBytes = 1024 * 1024;
    u64 addr = guestPtr;
    while(out.size() < kMaxCStringBytes) {
        if(addr >= (UINT64_C(1) << 32)) return false;
        const size_t pageOff = static_cast<size_t>(addr & DYN_PAGE_MASK);
        const size_t chunkMax = std::min<size_t>(
            DYN_PAGE_SIZE - pageOff, kMaxCStringBytes - out.size());
        char *page = get_memory_page_with_permissions(addr, PROT_READ);
        if(!page) return false;
        const char *start = page + pageOff;
        const char *nul = static_cast<const char *>(memchr(start, '\0', chunkMax));
        if(nul) {
            out.append(start, static_cast<size_t>(nul - start));
            return true;
        }
        out.append(start, chunkMax);
        addr += chunkMax;
    }
    return false;
}

// Guest addresses are integer arguments, never native void* values. These
// methods are reached only by the guest bridge's per-class redirects.
@interface NSInvocation (LC32GuestStorage)
- (uint32_t)lc32_guestSelector;
- (void)lc32_getGuestArgument:(uint32_t)storage atIndex:(int32_t)index;
- (void)lc32_setGuestArgument:(uint32_t)storage atIndex:(int32_t)index;
- (void)lc32_getGuestReturnValue:(uint32_t)storage;
- (void)lc32_setGuestReturnValue:(uint32_t)storage;
@end

using LC32InvocationStorage = std::array<u8, LC32PODMaxSize>;

template<typename T>
static bool LC32ReadGuestInvocationValue(u32 guestStorage, T &value) {
    return guestStorage && u64(guestStorage) + sizeof(value) <= (UINT64_C(1) << 32) &&
        read_guest_memory_with_permissions(guestStorage, &value, sizeof(value), PROT_READ);
}

template<typename T>
static void LC32StoreHostInvocationValue(
        LC32InvocationStorage &storage, T value) {
    static_assert(sizeof(value) <= LC32PODMaxSize, "invocation value exceeds staging");
    memcpy(storage.data(), &value, sizeof(value));
}

/*
 * -[NSInvocation setArgument:atIndex:] copies bytes using native type sizes.
 * The supplied pointer, however, names raw ARM32 storage. Rebuild the value
 * into host-owned aligned storage instead of exposing a guest address or
 * letting Foundation read eight-byte pointers from four-byte guest values.
 */
static bool LC32IsCGFloatStructName(const char *type) {
    if(!type || *type != '{') return false;
    static constexpr const char *kNames[] = {
        "{CGPoint=", "{_CGPoint=",
        "{CGSize=", "{_CGSize=",
        "{CGRect=", "{_CGRect=",
        "{CGAffineTransform=", "{_CGAffineTransform=",
        "{CATransform3D=", "{_CATransform3D=",
        "{UIEdgeInsets=", "{_UIEdgeInsets=",
        "{CGVector=", "{_CGVector=",
        "{UIOffset=", "{_UIOffset=",
    };
    for(const char *prefix : kNames) {
        if(strncmp(type, prefix, strlen(prefix)) == 0) return true;
    }
    return false;
}

static bool LC32IsNSRangeStructName(const char *type) {
    return type && (strncmp(type, "{_NSRange=", 10) == 0 ||
                    strncmp(type, "{NSRange=", 9) == 0);
}

static bool LC32PrepareStructLayouts(const char *type,
        LC32PODType &guest, LC32PODType &host,
        bool &convertCGFloat, bool &convertRange) {
    convertCGFloat = false;
    convertRange = false;
    if(!LC32PODStructType(type, 1, &host) || !host.count) return false;
    if(LC32IsCGFloatStructName(type)) {
        bool allDouble = true;
        for(unsigned i = 0; i < host.count; ++i) {
            if(host.fields[i].kind != 'd') { allDouble = false; break; }
        }
        if(allDouble) {
            convertCGFloat = true;
            guest = {};
            guest.alignment = 4;
            for(unsigned i = 0; i < host.count; ++i) {
                guest.fields[i].kind = 'f';
                guest.fields[i].offset = i * sizeof(float);
            }
            guest.count = host.count;
            guest.size = host.count * sizeof(float);
            return true;
        }
    }
    if(LC32IsNSRangeStructName(type) && host.count == 2 &&
       host.fields[0].kind == 'Q' && host.fields[1].kind == 'Q') {
        convertRange = true;
        guest = {};
        guest.alignment = 4;
        guest.count = 2;
        guest.fields[0] = {'I', 0};
        guest.fields[1] = {'I', 4};
        guest.size = 8;
        return true;
    }
    return LC32PODStructType(type, 0, &guest) != 0;
}

static bool LC32GuestWriteBufferHasBytes(u32 guestStorage, size_t size) {
    if(!guestStorage || u64(guestStorage) + size > (UINT64_C(1) << 32))
        return false;
    return guest_memory_range_has_permissions(guestStorage, size, PROT_WRITE);
}

static bool LC32PrepareHostInvocationValue(const char *type, u32 guestStorage,
        LC32InvocationStorage &hostStorage,
        NSInvocation *invocation = nil,
        bool isReturnValue = false,
        int32_t argumentIndex = 0) {
    if(!guestStorage) return false;
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type || !*type) return false;

    if(*type == '{') {
        LC32PODType guest, host;
        bool convertCGFloat = false;
        bool convertRange = false;
        LC32InvocationStorage input = {};
        if(!LC32PrepareStructLayouts(type, guest, host, convertCGFloat, convertRange) ||
           u64(guestStorage) + guest.size > (UINT64_C(1) << 32) ||
           !read_guest_memory_with_permissions(guestStorage, input.data(), guest.size, PROT_READ))
            return false;
        hostStorage.fill(0);
        if(convertCGFloat) {
            for(unsigned i = 0; i < guest.count; ++i) {
                float narrowed = 0.0f;
                memcpy(&narrowed, input.data() + guest.fields[i].offset, sizeof(narrowed));
                const double widened = narrowed;
                memcpy(hostStorage.data() + host.fields[i].offset, &widened, sizeof(widened));
            }
        } else if(convertRange) {
            uint32_t loc32 = 0, len32 = 0;
            memcpy(&loc32, input.data(), sizeof(loc32));
            memcpy(&len32, input.data() + 4, sizeof(len32));
            const uint64_t loc64 = (loc32 == UINT32_C(0x7fffffff))
                ? UINT64_C(0x7fffffffffffffff) : loc32;
            const uint64_t len64 = len32;
            memcpy(hostStorage.data() + host.fields[0].offset, &loc64, sizeof(loc64));
            memcpy(hostStorage.data() + host.fields[1].offset, &len64, sizeof(len64));
        } else {
            for(unsigned i = 0; i < guest.count; ++i)
                memcpy(hostStorage.data() + host.fields[i].offset,
                    input.data() + guest.fields[i].offset,
                    LC32PODScalarSize(guest.fields[i].kind));
        }
        return true;
    }

    NSUInteger nativeSize = 0;
    NSUInteger nativeAlignment = 0;
    NSGetSizeAndAlignment(type, &nativeSize, &nativeAlignment);
    if(!nativeSize || nativeSize > hostStorage.size()) return false;
    hostStorage.fill(0);

    switch(*type) {
        case '@':
        case '#': {
            u32 guestObject = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestObject))
                return false;
            // NSBlock's guest host_self already creates a typed native
            // wrapper owning a heap copy. This also handles @? arguments.
            const u64 hostObject = guestObject
                ? LC32GuestToHostReturnType(
                    const_cast<char *>(type), guestObject)
                : 0;
            LC32StoreHostInvocationValue(hostStorage, hostObject);
            return nativeSize == sizeof(hostObject);
        }
        case ':': {
            u32 guestSelector = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestSelector))
                return false;
            const u64 hostSelector = guestSelector
                ? LC32GetHostSelector(guestSelector)
                : 0;
            LC32StoreHostInvocationValue(hostStorage, hostSelector);
            return nativeSize == sizeof(hostSelector);
        }
        case 'B':
        case 'C': {
            uint8_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'c': {
            int8_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'S': {
            uint16_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 's': {
            int16_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'I': {
            uint32_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'i': {
            int32_t value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'L': {
            uint32_t guestValue = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestValue))
                return false;
            // Objective-C l/L encodings remain 32-bit in native Foundation;
            // LP64 long/NSInteger methods use q/Q instead.
            const uint32_t hostValue = guestValue;
            LC32StoreHostInvocationValue(hostStorage, hostValue);
            return nativeSize == sizeof(hostValue);
        }
        case 'l': {
            int32_t guestValue = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestValue))
                return false;
            const int32_t hostValue = guestValue;
            LC32StoreHostInvocationValue(hostStorage, hostValue);
            return nativeSize == sizeof(hostValue);
        }
        case 'Q': {
            uint64_t value = 0;
            if(LC32ReadGuestInvocationValue(guestStorage, value)) {
                LC32StoreHostInvocationValue(hostStorage, value);
                return nativeSize == sizeof(value);
            }
            // Guard native-signature NSUInteger (Q) against 4-byte ARM32 uint
            // locals whose upper 4 bytes lie past a readable page boundary.
            uint32_t narrow = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, narrow))
                return false;
            value = narrow;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'q': {
            int64_t value = 0;
            if(LC32ReadGuestInvocationValue(guestStorage, value)) {
                LC32StoreHostInvocationValue(hostStorage, value);
                return nativeSize == sizeof(value);
            }
            // Guard native-signature NSInteger (q) against 4-byte ARM32 int
            // locals whose upper 4 bytes lie past a readable page boundary.
            int32_t narrow = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, narrow))
                return false;
            value = narrow;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'f': {
            float value = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, value))
                return false;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case 'd': {
            double value = 0;
            if(LC32ReadGuestInvocationValue(guestStorage, value)) {
                LC32StoreHostInvocationValue(hostStorage, value);
                return nativeSize == sizeof(value);
            }
            // Guard native-signature CGFloat (d) against 4-byte ARM32 float
            // locals when only 4 readable bytes exist at guestStorage.
            float narrow = 0.0f;
            if(!LC32ReadGuestInvocationValue(guestStorage, narrow))
                return false;
            value = narrow;
            LC32StoreHostInvocationValue(hostStorage, value);
            return nativeSize == sizeof(value);
        }
        case '*': {
            uint32_t guestPtr = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestPtr))
                return false;
            uintptr_t hostPtr = 0;
            if(guestPtr != 0) {
                std::string copy;
                if(!LC32ReadGuestCStringAcrossPages(guestPtr, copy))
                    return false;
                if(invocation) {
                    LC32InvocationCStringStore *store =
                        LC32GetInvocationCStringStore(invocation, true);
                    std::lock_guard<std::mutex> lock(store->mutex);
                    auto &entry = isReturnValue
                        ? store->returnValue
                        : store->arguments[argumentIndex];
                    entry.guestPtr = guestPtr;
                    entry.hostCopy = std::move(copy);
                    hostPtr = reinterpret_cast<uintptr_t>(entry.hostCopy.c_str());
                } else {
                    char *hostPage =
                        get_memory_page_with_permissions(guestPtr, PROT_READ);
                    if(hostPage) {
                        hostPtr = reinterpret_cast<uintptr_t>(
                            hostPage + (guestPtr & DYN_PAGE_MASK));
                    }
                }
            } else if(invocation) {
                LC32InvocationCStringStore *store =
                    LC32GetInvocationCStringStore(invocation, false);
                if(store) {
                    std::lock_guard<std::mutex> lock(store->mutex);
                    if(isReturnValue) {
                        store->returnValue = {};
                    } else {
                        store->arguments.erase(argumentIndex);
                    }
                }
            }
            LC32StoreHostInvocationValue(hostStorage, hostPtr);
            return nativeSize == sizeof(void *);
        }
        case '^': {
            uint32_t guestPtr = 0;
            if(!LC32ReadGuestInvocationValue(guestStorage, guestPtr))
                return false;
            uintptr_t hostPtr = 0;
            if(guestPtr != 0) {
                if(type[1] == '@') {
                    // An ARM32 object-pointer-to-pointer (e.g. NSError **) holds a
                    // 4-byte guest id slot, not an 8-byte host id. Passing a raw
                    // page pointer would corrupt memory; pass NULL safely.
                    hostPtr = 0;
                } else {
                    char *hostPage = get_memory_page_with_permissions(
                        guestPtr, PROT_READ | PROT_WRITE);
                    if(!hostPage) {
                        hostPage = get_memory_page_with_permissions(
                            guestPtr, PROT_READ);
                    }
                    if(hostPage) {
                        hostPtr = reinterpret_cast<uintptr_t>(
                            hostPage + (guestPtr & DYN_PAGE_MASK));
                    }
                }
            }
            LC32StoreHostInvocationValue(hostStorage, hostPtr);
            return nativeSize == sizeof(void *);
        }
        default:
            return false;
    }
}

static bool LC32PrepareHostInvocationArgument(
        NSInvocation *invocation, u32 guestStorage, int32_t argumentIndex,
        LC32InvocationStorage &hostStorage) {
    if(!invocation || argumentIndex < 0) return false;
    NSMethodSignature *signature = invocation.methodSignature;
    return signature &&
        (NSUInteger)argumentIndex < signature.numberOfArguments &&
        LC32PrepareHostInvocationValue([signature getArgumentTypeAtIndex:
            (NSUInteger)argumentIndex], guestStorage, hostStorage,
            invocation, false, argumentIndex);
}

// NSInvocation's buffers use native ABI sizes even when the original method
// signature came from guest metadata. Numeric aggregates are copied field by
// field: ARM32's four-byte double alignment differs from native alignment.
static bool LC32CopyHostInvocationValueToGuest(const char *type,
        const LC32InvocationStorage &hostStorage, u32 guestStorage,
        NSInvocation *invocation = nil,
        bool isReturnValue = false,
        int32_t argumentIndex = 0) {
    while(type && *type && strchr("rnNoORVA", *type)) type++;
    if(!type || !*type) return false;
    if(*type == '{') {
        LC32PODType guest, host;
        bool convertCGFloat = false;
        bool convertRange = false;
        LC32InvocationStorage output = {};
        if(!LC32PrepareStructLayouts(type, guest, host, convertCGFloat, convertRange) ||
           !guestStorage ||
           u64(guestStorage) + guest.size > (UINT64_C(1) << 32)) return false;
        if(convertCGFloat) {
            for(unsigned i = 0; i < guest.count; ++i) {
                double widened = 0.0;
                memcpy(&widened, hostStorage.data() + host.fields[i].offset, sizeof(widened));
                const float narrowed = static_cast<float>(widened);
                memcpy(output.data() + guest.fields[i].offset, &narrowed, sizeof(narrowed));
            }
        } else if(convertRange) {
            uint64_t loc64 = 0, len64 = 0;
            memcpy(&loc64, hostStorage.data() + host.fields[0].offset, sizeof(loc64));
            memcpy(&len64, hostStorage.data() + host.fields[1].offset, sizeof(len64));
            uint32_t loc32, len32;
            if(loc64 == UINT64_C(0x7fffffffffffffff) || loc64 > UINT32_MAX) {
                loc32 = UINT32_C(0x7fffffff);
                len32 = (len64 > UINT32_MAX) ? 0 : static_cast<uint32_t>(len64);
            } else if(len64 > UINT32_MAX) {
                loc32 = UINT32_C(0x7fffffff);
                len32 = 0;
            } else {
                loc32 = static_cast<uint32_t>(loc64);
                len32 = static_cast<uint32_t>(len64);
            }
            memcpy(output.data(), &loc32, sizeof(loc32));
            memcpy(output.data() + 4, &len32, sizeof(len32));
        } else {
            for(unsigned i = 0; i < guest.count; ++i)
                memcpy(output.data() + guest.fields[i].offset,
                    hostStorage.data() + host.fields[i].offset,
                    LC32PODScalarSize(guest.fields[i].kind));
        }
        return write_guest_memory_with_permissions(guestStorage,
            output.data(), guest.size, PROT_WRITE);
    }
    u64 bits = 0;
    memcpy(&bits, hostStorage.data(), sizeof(bits));
    size_t guestSize;
    switch(*type) {
        case 'v': return true;
        case '@':
        case '#':
            bits = LC32GuestObjectForBorrowedHostResult((id)(uintptr_t)bits);
            guestSize = 4;
            break;
        case ':':
            bits = bits ? guest_sel_registerName(sel_getName((SEL)bits)) : 0;
            guestSize = 4;
            break;
        case 'B': case 'c': case 'C': guestSize = 1; break;
        case 's': case 'S': guestSize = 2; break;
        case 'i': case 'I': case 'l': case 'L': case 'f':
            guestSize = 4; break;
        case 'q':
        case 'Q':
        case 'd': {
            if(LC32GuestWriteBufferHasBytes(guestStorage, 8)) {
                guestSize = 8;
            } else if(LC32GuestWriteBufferHasBytes(guestStorage, 4)) {
                // Narrow safely to 4 bytes when a native q/Q/d signature writes
                // back into a 4-byte ARM32 NSInteger/NSUInteger/CGFloat local.
                if(*type == 'd') {
                    double d = 0.0;
                    memcpy(&d, hostStorage.data(), sizeof(d));
                    const float f = static_cast<float>(d);
                    memcpy(&bits, &f, sizeof(f));
                }
                guestSize = 4;
            } else {
                return false;
            }
            break;
        }
        case '*': {
            // Map invocation-owned host C-string copy back to its original
            // guest pointer for getArgument:/getReturnValue: round-trips.
            if(invocation && bits > UINT32_MAX) {
                LC32InvocationCStringStore *store =
                    LC32GetInvocationCStringStore(invocation, false);
                if(store) {
                    std::lock_guard<std::mutex> lock(store->mutex);
                    if(isReturnValue) {
                        if(reinterpret_cast<uintptr_t>(
                               store->returnValue.hostCopy.c_str()) == bits) {
                            bits = store->returnValue.guestPtr;
                        }
                    } else {
                        auto it = store->arguments.find(argumentIndex);
                        if(it != store->arguments.end() &&
                           reinterpret_cast<uintptr_t>(
                               it->second.hostCopy.c_str()) == bits) {
                            bits = it->second.guestPtr;
                        }
                    }
                }
            }
            if(bits > UINT32_MAX) bits = 0;
            guestSize = 4;
            break;
        }
        case '^':
            if(bits > UINT32_MAX) bits = 0;
            guestSize = 4;
            break;
        default: return false;
    }
    return guestStorage && u64(guestStorage) + guestSize <= (UINT64_C(1) << 32) &&
        write_guest_memory_with_permissions(guestStorage, &bits, guestSize, PROT_WRITE);
}

static bool LC32TransferHostInvocationValue(NSInvocation *invocation,
        SEL selector, u32 guestStorage, int32_t argumentIndex) {
    const bool argument = selector == @selector(getArgument:atIndex:);
    NSMethodSignature *signature = invocation.methodSignature;
    if(!signature || (argument && (argumentIndex < 0 ||
            (NSUInteger)argumentIndex >= signature.numberOfArguments))) return false;
    const char *type = argument ? [signature getArgumentTypeAtIndex:argumentIndex]
        : signature.methodReturnType;
    const char *unqualified = type;
    while(unqualified && *unqualified && strchr("rnNoORVA", *unqualified)) unqualified++;
    if(!argument && unqualified && *unqualified == 'v') return true;
    if(!unqualified || !*unqualified || !strchr("@#:BcCsSiIlLqQfd{^*", *unqualified))
        return false;
    NSUInteger size = 0;
    NSGetSizeAndAlignment(type, &size, nullptr);
    alignas(16) LC32InvocationStorage storage = {};
    if(!size || size > storage.size()) return false;
    if(selector == @selector(setReturnValue:)) {
        if(!LC32PrepareHostInvocationValue(type, guestStorage, storage,
                                           invocation, true, 0)) return false;
        [invocation setReturnValue:storage.data()];
        return true;
    }
    if(argument) [invocation getArgument:storage.data() atIndex:argumentIndex];
    else [invocation getReturnValue:storage.data()];
    return LC32CopyHostInvocationValueToGuest(type, storage, guestStorage,
        invocation, !argument, argumentIndex);
}

@implementation NSInvocation (LC32GuestStorage)

+ (void)load {
    const SEL original[] = {@selector(selector), @selector(getArgument:atIndex:),
        @selector(setArgument:atIndex:), @selector(getReturnValue:), @selector(setReturnValue:)};
    const SEL replacement[] = {@selector(lc32_guestSelector), @selector(lc32_getGuestArgument:atIndex:),
        @selector(lc32_setGuestArgument:atIndex:), @selector(lc32_getGuestReturnValue:),
        @selector(lc32_setGuestReturnValue:)};
    for(unsigned i = 0; i < sizeof(original) / sizeof(*original); ++i)
        LC32RegisterHostSelectorHook(self, original[i], {replacement[i], nullptr});
}

// Only guest shims call these entry points. Foundation's public NSInvocation
// methods always keep their native buffers and native selector return value.
- (uint32_t)lc32_guestSelector {
    SEL selector = self.selector;
    return selector ? guest_sel_registerName(sel_getName(selector)) : 0;
}

- (void)lc32_getGuestArgument:(uint32_t)storage atIndex:(int32_t)index {
    if(!LC32TransferHostInvocationValue(self, @selector(getArgument:atIndex:), storage, index))
        [NSException raise:NSInvalidArgumentException
            format:@"LC32: unsupported type or invalid guest buffer for NSInvocation getArgument:atIndex:"];
}

- (void)lc32_getGuestReturnValue:(uint32_t)storage {
    if(!LC32TransferHostInvocationValue(self, @selector(getReturnValue:), storage, 0))
        [NSException raise:NSInvalidArgumentException
            format:@"LC32: unsupported type or invalid guest buffer for NSInvocation getReturnValue:"];
}

- (void)lc32_setGuestReturnValue:(uint32_t)storage {
    if(!LC32TransferHostInvocationValue(self, @selector(setReturnValue:), storage, 0))
        [NSException raise:NSInvalidArgumentException
            format:@"LC32: unsupported type or invalid guest buffer for NSInvocation setReturnValue:"];
}

- (void)lc32_setGuestArgument:(uint32_t)address atIndex:(int32_t)index {
    alignas(16) LC32InvocationStorage storage = {};
    if(!LC32PrepareHostInvocationArgument(self, address, index, storage))
        [NSException raise:NSInvalidArgumentException
            format:@"LC32: unsupported type or invalid guest buffer for NSInvocation argument %d", index];
    const SEL original = @selector(setArgument:atIndex:);
    using SetArgument = void (*)(id, SEL, void *, NSInteger);
    ((SetArgument)LC32NativeHostMethod(self, original))(self, original, storage.data(), index);
}

@end
