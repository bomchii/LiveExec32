@import Foundation;
@import JavaScriptCore;
#import <objc/runtime.h>

#include "bridge.h"
#include "../../GuestFrameworks/JavaScriptCore/LC32JavaScriptCoreBridge.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <limits>
#include <mutex>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

#pragma mark - Guest memory & call helpers

bool GuestRangeIsValid(u32 address, size_t byteCount) {
    return address && static_cast<uint64_t>(address) + byteCount <=
        static_cast<uint64_t>(UINT32_MAX) + 1;
}

template<typename T>
bool ReadGuestValue(u32 address, T &value) {
    return GuestRangeIsValid(address, sizeof(value)) &&
        Dynarmic_mem_1read(address, sizeof(value),
            reinterpret_cast<char *>(&value)) == 0;
}

template<typename T>
bool WriteGuestValue(u32 address, const T &value) {
    return GuestRangeIsValid(address, sizeof(value)) &&
        Dynarmic_mem_1write(address, sizeof(value),
            const_cast<char *>(reinterpret_cast<const char *>(&value))) == 0;
}

bool ReadGuestCString(u32 address, std::string &out) {
    out.clear();
    if(!address) return false;
    char chunk[128];
    size_t offset = 0;
    while(offset < LC32JavaScriptCoreMaxCStringBytes) {
        const size_t remaining = LC32JavaScriptCoreMaxCStringBytes - offset;
        const size_t toRead = std::min(sizeof(chunk), remaining);
        if(!GuestRangeIsValid(address + static_cast<u32>(offset), toRead)) {
            if(toRead > 1 &&
               GuestRangeIsValid(address + static_cast<u32>(offset), 1)) {
                char c = 0;
                if(Dynarmic_mem_1read(address + static_cast<u32>(offset),
                        1, &c) != 0) {
                    return false;
                }
                if(c == '\0') return true;
                out.push_back(c);
                offset++;
                continue;
            }
            return false;
        }
        if(Dynarmic_mem_1read(address + static_cast<u32>(offset),
                toRead, chunk) != 0) {
            return false;
        }
        const void *nul = memchr(chunk, '\0', toRead);
        if(nul) {
            const size_t len = static_cast<size_t>(
                static_cast<const char *>(nul) - chunk);
            out.append(chunk, len);
            return true;
        }
        out.append(chunk, toRead);
        offset += toRead;
    }
    return false;
}

bool ReadJavaScriptCoreCall(u32 guestAddress, LC32JavaScriptCoreCall &call) {
    struct {
        uint32_t version;
        uint32_t slotCount;
    } header = {};
    if(!ReadGuestValue(guestAddress, header) ||
       header.version != LC32JavaScriptCoreABIVersion ||
       header.slotCount > LC32JavaScriptCoreMaxSlots) {
        return false;
    }
    call = {};
    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    const uint64_t slotsAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32JavaScriptCoreCall, slots);
    if(slotsAddress > UINT32_MAX ||
       slotsAddress + byteCount > static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    return !byteCount || Dynarmic_mem_1read(static_cast<u32>(slotsAddress),
        byteCount, reinterpret_cast<char *>(call.slots)) == 0;
}

bool RequireSlots(const LC32JavaScriptCoreCall &call, uint32_t count) {
    return call.slotCount == count;
}

u32 SlotU32(const LC32JavaScriptCoreCall &call, size_t index) {
    return static_cast<u32>(call.slots[index]);
}

int32_t SlotI32(const LC32JavaScriptCoreCall &call, size_t index) {
    return static_cast<int32_t>(SlotU32(call, index));
}

double SlotDouble(const LC32JavaScriptCoreCall &call, size_t index) {
    const uint64_t bits = call.slots[index];
    double value = 0.0;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

template<typename T>
T SlotHostObject(const LC32JavaScriptCoreCall &call, size_t index) {
    return reinterpret_cast<T>(static_cast<uintptr_t>(call.slots[index]));
}

#pragma mark - Guest helper function pointers

std::mutex gHelpersMutex;
LC32JSGuestHelpersBridge gGuestHelpers = {};

LC32JSGuestHelpersBridge GetGuestHelpers() {
    std::lock_guard<std::mutex> lock(gHelpersMutex);
    return gGuestHelpers;
}

u32 GuestMallocScratch(u32 byteCount) {
    if(!byteCount || !Dynarmic_guest_thread_is_registered()) return 0;
    const LC32JSGuestHelpersBridge helpers = GetGuestHelpers();
    if(helpers.mallocFn) {
        u32 args[] = {byteCount};
        return static_cast<u32>(
            LC32InvokeGuestC(helpers.mallocFn, false, 1, args));
    }
    const u32 fn = guest_dlsym("malloc");
    if(!fn) return 0;
    u32 args[] = {byteCount};
    return static_cast<u32>(LC32InvokeGuestC(fn, false, 1, args));
}

void GuestFreeScratch(u32 guestPtr) {
    if(!guestPtr || !Dynarmic_guest_thread_is_registered()) return;
    const LC32JSGuestHelpersBridge helpers = GetGuestHelpers();
    if(helpers.freeFn) {
        u32 args[] = {guestPtr};
        (void)LC32InvokeGuestC(helpers.freeFn, false, 1, args);
        return;
    }
    (void)guest_free(guestPtr);
}

u32 GuestCreateJSString(JSStringRef hostString) {
    if(!hostString || !Dynarmic_guest_thread_is_registered()) return 0;
    const LC32JSGuestHelpersBridge helpers = GetGuestHelpers();
    if(!helpers.createString) return 0;
    const size_t length = JSStringGetLength(hostString);
    if(length > LC32JavaScriptCoreMaxStringChars) return 0;
    u32 charsGuestPtr = 0;
    if(length) {
        const size_t byteCount = length * sizeof(JSChar);
        charsGuestPtr = GuestMallocScratch(static_cast<u32>(byteCount));
        if(!charsGuestPtr) return 0;
        const JSChar *chars = JSStringGetCharactersPtr(hostString);
        if(!chars || Dynarmic_mem_1write(charsGuestPtr, byteCount,
                const_cast<char *>(reinterpret_cast<const char *>(chars))) != 0) {
            GuestFreeScratch(charsGuestPtr);
            return 0;
        }
    }
    u32 args[] = {charsGuestPtr, static_cast<u32>(length)};
    const u32 guestStr = static_cast<u32>(
        LC32InvokeGuestC(helpers.createString, false, 2, args));
    if(charsGuestPtr) GuestFreeScratch(charsGuestPtr);
    return guestStr;
}

void GuestReleaseJSString(u32 guestString) {
    if(!guestString || !Dynarmic_guest_thread_is_registered()) return;
    const LC32JSGuestHelpersBridge helpers = GetGuestHelpers();
    if(helpers.releaseString) {
        u32 args[] = {guestString};
        (void)LC32InvokeGuestC(helpers.releaseString, false, 1, args);
    }
}

#pragma mark - JSString <-> UTF-16 bridge

struct ScopedHostJSString {
    JSStringRef ref = nullptr;
    ScopedHostJSString() = default;
    explicit ScopedHostJSString(JSStringRef r) : ref(r) {}
    ~ScopedHostJSString() {
        if(ref) JSStringRelease(ref);
    }
    ScopedHostJSString(const ScopedHostJSString &) = delete;
    ScopedHostJSString &operator=(const ScopedHostJSString &) = delete;
};

bool ReadHostJSString(const LC32JSStringIn &in, ScopedHostJSString &out) {
    out.ref = nullptr;
    if(!in.hasString) return true;
    if(in.length > LC32JavaScriptCoreMaxStringChars) return false;
    if(in.length == 0) {
        out.ref = JSStringCreateWithCharacters(nullptr, 0);
        return out.ref != nullptr;
    }
    const size_t byteCount = static_cast<size_t>(in.length) * sizeof(JSChar);
    if(!GuestRangeIsValid(in.charsGuestPtr, byteCount)) return false;
    std::vector<JSChar> buffer(in.length);
    if(Dynarmic_mem_1read(in.charsGuestPtr, byteCount,
            reinterpret_cast<char *>(buffer.data())) != 0) {
        return false;
    }
    out.ref = JSStringCreateWithCharacters(buffer.data(), in.length);
    return out.ref != nullptr;
}

bool ReadHostJSStringAt(u32 guestStringInPtr, ScopedHostJSString &out) {
    out.ref = nullptr;
    if(!guestStringInPtr) return true;
    LC32JSStringIn in = {};
    if(!ReadGuestValue(guestStringInPtr, in)) return false;
    return ReadHostJSString(in, out);
}

std::string HostJSStringToUTF8(JSStringRef string) {
    if(!string) return {};
    const size_t maxBytes = JSStringGetMaximumUTF8CStringSize(string);
    if(!maxBytes) return {};
    std::vector<char> buffer(maxBytes);
    const size_t written = JSStringGetUTF8CString(string, buffer.data(), maxBytes);
    if(!written) return {};
    return std::string(buffer.data(), written - 1);
}

std::mutex gStringTransferMutex;
uint32_t gNextStringTransferToken = 1;
std::unordered_map<uint32_t, std::vector<JSChar>> gStringTransfers;

uint32_t StoreStringTransfer(std::vector<JSChar> &&chars) {
    std::lock_guard<std::mutex> lock(gStringTransferMutex);
    uint32_t token = gNextStringTransferToken++;
    if(token == 0) token = gNextStringTransferToken++;
    while(gStringTransfers.find(token) != gStringTransfers.end()) {
        token = gNextStringTransferToken++;
        if(token == 0) token = gNextStringTransferToken++;
    }
    gStringTransfers.emplace(token, std::move(chars));
    return token;
}

bool WriteHostJSStringOut(JSStringRef hostString, bool releaseHostString,
                          u32 inlineGuestPtr, u32 inlineCapacityChars,
                          u32 outGuestPtr) {
    LC32JSStringOut out = {};
    if(!hostString) {
        return WriteGuestValue(outGuestPtr, out);
    }
    const size_t length = JSStringGetLength(hostString);
    if(length > LC32JavaScriptCoreMaxStringChars) {
        if(releaseHostString) JSStringRelease(hostString);
        return false;
    }
    out.hasString = 1;
    out.length = static_cast<uint32_t>(length);
    if(length == 0) {
        out.wroteInline = 1;
        if(releaseHostString) JSStringRelease(hostString);
        return WriteGuestValue(outGuestPtr, out);
    }
    const JSChar *chars = JSStringGetCharactersPtr(hostString);
    if(!chars) {
        if(releaseHostString) JSStringRelease(hostString);
        return false;
    }
    if(inlineGuestPtr && length <= inlineCapacityChars) {
        const size_t byteCount = length * sizeof(JSChar);
        if(!GuestRangeIsValid(inlineGuestPtr, byteCount) ||
           Dynarmic_mem_1write(inlineGuestPtr, byteCount,
               const_cast<char *>(reinterpret_cast<const char *>(chars))) != 0) {
            if(releaseHostString) JSStringRelease(hostString);
            return false;
        }
        out.wroteInline = 1;
        if(releaseHostString) JSStringRelease(hostString);
        return WriteGuestValue(outGuestPtr, out);
    }
    std::vector<JSChar> copy(chars, chars + length);
    if(releaseHostString) JSStringRelease(hostString);
    out.transferToken = StoreStringTransfer(std::move(copy));
    out.wroteInline = 0;
    return WriteGuestValue(outGuestPtr, out);
}

#pragma mark - Thread-safe handle table

struct LC32JSClassTrampoline;

enum class HandleKind : uint8_t {
    ContextGroup = 1,
    Context = 2,
    Value = 3,
    Class = 4,
    PropertyNameArray = 5,
    PropertyNameAccumulator = 6,
};

struct HandleEntry {
    uint32_t token = 0;
    HandleKind kind = HandleKind::Value;
    void *hostPtr = nullptr;
    uint32_t ownedRefs = 0;
    uint32_t internalPins = 0;
    uint32_t protectCount = 0;
    uint32_t pinnedGroupToken = 0;
    LC32JSClassTrampoline *classTrampoline = nullptr;
};

struct HandleKey {
    HandleKind kind;
    const void *hostPtr;
    bool operator==(const HandleKey &other) const {
        return kind == other.kind && hostPtr == other.hostPtr;
    }
};

struct HandleKeyHash {
    size_t operator()(const HandleKey &k) const {
        const size_t h1 = std::hash<const void *>{}(k.hostPtr);
        const size_t h2 = static_cast<size_t>(k.kind) * 2654435761u;
        return h1 ^ (h2 + 0x9e3779b9u + (h1 << 6) + (h1 >> 2));
    }
};

std::mutex gHandleMutex;
uint32_t gNextHandleToken = 1;
std::unordered_map<uint32_t, HandleEntry> gHandlesByToken;
std::unordered_map<HandleKey, uint32_t, HandleKeyHash> gTokensByKey;

uint32_t AllocateTokenLocked() {
    uint32_t token = gNextHandleToken++;
    if(token == 0) token = gNextHandleToken++;
    while(gHandlesByToken.find(token) != gHandlesByToken.end()) {
        token = gNextHandleToken++;
        if(token == 0) token = gNextHandleToken++;
    }
    return token;
}

uint32_t InternHandleLocked(HandleKind kind, void *hostPtr,
                            bool addOwnedRef, bool addInternalPin,
                            LC32JSClassTrampoline *classTrampoline = nullptr) {
    if(!hostPtr) return 0;
    const HandleKey key{kind, hostPtr};
    auto it = gTokensByKey.find(key);
    if(it != gTokensByKey.end()) {
        HandleEntry &entry = gHandlesByToken[it->second];
        if(addOwnedRef) entry.ownedRefs++;
        if(addInternalPin) entry.internalPins++;
        if(classTrampoline) entry.classTrampoline = classTrampoline;
        return entry.token;
    }
    const uint32_t token = AllocateTokenLocked();
    HandleEntry entry;
    entry.token = token;
    entry.kind = kind;
    entry.hostPtr = hostPtr;
    entry.ownedRefs = addOwnedRef ? 1 : 0;
    entry.internalPins = addInternalPin ? 1 : 0;
    entry.classTrampoline = classTrampoline;
    gHandlesByToken.emplace(token, entry);
    gTokensByKey.emplace(key, token);
    return token;
}

uint32_t InternHandle(HandleKind kind, void *hostPtr,
                      bool addOwnedRef, bool addInternalPin,
                      LC32JSClassTrampoline *classTrampoline = nullptr) {
    if(!hostPtr) return 0;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    return InternHandleLocked(kind, hostPtr, addOwnedRef, addInternalPin,
        classTrampoline);
}

void EraseHandleIfUnusedLocked(uint32_t token) {
    auto it = gHandlesByToken.find(token);
    if(it == gHandlesByToken.end()) return;
    const HandleEntry &entry = it->second;
    if(entry.ownedRefs == 0 && entry.internalPins == 0) {
        const HandleKey key{entry.kind, entry.hostPtr};
        gTokensByKey.erase(key);
        gHandlesByToken.erase(it);
    }
}

void UnpinHandle(uint32_t token) {
    if(!token) return;
    uint32_t groupToUnpin = 0;
    {
        std::lock_guard<std::mutex> lock(gHandleMutex);
        auto it = gHandlesByToken.find(token);
        if(it == gHandlesByToken.end()) return;
        if(it->second.internalPins > 0) it->second.internalPins--;
        if(it->second.ownedRefs == 0 && it->second.internalPins == 0) {
            groupToUnpin = it->second.pinnedGroupToken;
            EraseHandleIfUnusedLocked(token);
        }
    }
    if(groupToUnpin) UnpinHandle(groupToUnpin);
}

void *ResolveHandle(uint32_t token, HandleKind expectedKind) {
    if(!token) return nullptr;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    auto it = gHandlesByToken.find(token);
    if(it == gHandlesByToken.end() || it->second.kind != expectedKind) {
        return nullptr;
    }
    return it->second.hostPtr;
}

JSContextGroupRef ResolveGroup(u32 token) {
    return reinterpret_cast<JSContextGroupRef>(
        ResolveHandle(token, HandleKind::ContextGroup));
}

JSGlobalContextRef ResolveGlobalContext(u32 token) {
    return reinterpret_cast<JSGlobalContextRef>(
        ResolveHandle(token, HandleKind::Context));
}

JSContextRef ResolveContext(u32 token) {
    return reinterpret_cast<JSContextRef>(
        ResolveHandle(token, HandleKind::Context));
}

JSValueRef ResolveValue(u32 token) {
    return reinterpret_cast<JSValueRef>(
        ResolveHandle(token, HandleKind::Value));
}

JSObjectRef ResolveObject(u32 token) {
    return reinterpret_cast<JSObjectRef>(
        const_cast<void *>(ResolveValue(token)));
}

JSClassRef ResolveClass(u32 token) {
    return reinterpret_cast<JSClassRef>(
        ResolveHandle(token, HandleKind::Class));
}

LC32JSClassTrampoline *ResolveClassTrampoline(u32 token) {
    if(!token) return nullptr;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    auto it = gHandlesByToken.find(token);
    if(it == gHandlesByToken.end() || it->second.kind != HandleKind::Class) {
        return nullptr;
    }
    return it->second.classTrampoline;
}

JSPropertyNameArrayRef ResolvePropertyNameArray(u32 token) {
    return reinterpret_cast<JSPropertyNameArrayRef>(
        ResolveHandle(token, HandleKind::PropertyNameArray));
}

JSPropertyNameAccumulatorRef ResolveAccumulator(u32 token) {
    return reinterpret_cast<JSPropertyNameAccumulatorRef>(
        ResolveHandle(token, HandleKind::PropertyNameAccumulator));
}

uint32_t InternValue(JSValueRef value) {
    return InternHandle(HandleKind::Value,
        const_cast<void *>(reinterpret_cast<const void *>(value)),
        false, false);
}

uint32_t InternGlobalContext(JSGlobalContextRef ctx, bool addOwnedRef) {
    if(!ctx) return 0;
    JSContextGroupRef group = JSContextGetGroup(ctx);
    std::lock_guard<std::mutex> lock(gHandleMutex);
    const uint32_t groupToken = group
        ? InternHandleLocked(HandleKind::ContextGroup,
              const_cast<void *>(reinterpret_cast<const void *>(group)),
              false, false)
        : 0;
    const uint32_t ctxToken = InternHandleLocked(HandleKind::Context,
        reinterpret_cast<void *>(ctx), addOwnedRef, false);
    HandleEntry &entry = gHandlesByToken[ctxToken];
    if(groupToken && entry.pinnedGroupToken == 0) {
        entry.pinnedGroupToken = groupToken;
        gHandlesByToken[groupToken].internalPins++;
    }
    return ctxToken;
}

struct ScopedCallbackContextPin {
    uint32_t token = 0;
    explicit ScopedCallbackContextPin(JSContextRef ctx) {
        if(ctx) {
            token = InternHandle(HandleKind::Context,
                const_cast<void *>(reinterpret_cast<const void *>(ctx)),
                false, true);
        }
    }
    ~ScopedCallbackContextPin() {
        if(token) UnpinHandle(token);
    }
    ScopedCallbackContextPin(const ScopedCallbackContextPin &) = delete;
    ScopedCallbackContextPin &operator=(const ScopedCallbackContextPin &) = delete;
};

struct ScopedCallbackAccumulatorPin {
    uint32_t token = 0;
    explicit ScopedCallbackAccumulatorPin(JSPropertyNameAccumulatorRef acc) {
        if(acc) {
            token = InternHandle(HandleKind::PropertyNameAccumulator,
                reinterpret_cast<void *>(acc), false, true);
        }
    }
    ~ScopedCallbackAccumulatorPin() {
        if(token) UnpinHandle(token);
    }
    ScopedCallbackAccumulatorPin(const ScopedCallbackAccumulatorPin &) = delete;
    ScopedCallbackAccumulatorPin &operator=(
        const ScopedCallbackAccumulatorPin &) = delete;
};

#pragma mark - Exception & argument helpers

bool WriteExceptionIfSet(u32 guestExcPtr, JSValueRef hostException) {
    if(!guestExcPtr || !hostException) return true;
    const uint32_t excToken = InternValue(hostException);
    return WriteGuestValue(guestExcPtr, excToken);
}

bool ReadValueArguments(u32 guestArrayPtr, u32 count,
                        std::vector<JSValueRef> &outValues) {
    outValues.clear();
    if(count == 0) return true;
    if(count > LC32JavaScriptCoreMaxArguments) return false;
    const size_t byteCount = static_cast<size_t>(count) * sizeof(uint32_t);
    if(!GuestRangeIsValid(guestArrayPtr, byteCount)) return false;
    std::vector<uint32_t> tokens(count);
    if(Dynarmic_mem_1read(guestArrayPtr, byteCount,
            reinterpret_cast<char *>(tokens.data())) != 0) {
        return false;
    }
    outValues.reserve(count);
    for(uint32_t token : tokens) {
        outValues.push_back(ResolveValue(token));
    }
    return true;
}

#pragma mark - Custom class trampolines & private object data

struct LC32JSStaticValueEntry {
    std::string name;
    u32 guestGetProperty = 0;
    u32 guestSetProperty = 0;
    JSPropertyAttributes attributes = 0;
};

struct LC32JSStaticFunctionEntry {
    std::string name;
    u32 guestCallAsFunction = 0;
    JSPropertyAttributes attributes = 0;
    int thunkSlot = -1;
};

struct LC32JSClassTrampoline {
    std::atomic<uint32_t> retainCount{1};
    JSClassRef hostClass = nullptr;
    LC32JSClassTrampoline *parent = nullptr;
    std::string className;
    std::vector<LC32JSStaticValueEntry> staticValues;
    std::vector<LC32JSStaticFunctionEntry> staticFunctions;
    u32 guestInitialize = 0;
    u32 guestFinalize = 0;
    u32 guestHasProperty = 0;
    u32 guestGetProperty = 0;
    u32 guestSetProperty = 0;
    u32 guestDeleteProperty = 0;
    u32 guestGetPropertyNames = 0;
    u32 guestCallAsFunction = 0;
    u32 guestCallAsConstructor = 0;
    u32 guestHasInstance = 0;
    u32 guestConvertToType = 0;
};

void RetainClassTrampoline(LC32JSClassTrampoline *cls) {
    if(cls) cls->retainCount.fetch_add(1, std::memory_order_relaxed);
}

void ReleaseStaticFunctionSlot(int slot);

void ReleaseClassTrampoline(LC32JSClassTrampoline *cls) {
    if(!cls) return;
    if(cls->retainCount.fetch_sub(1, std::memory_order_acq_rel) == 1) {
        for(const LC32JSStaticFunctionEntry &entry : cls->staticFunctions) {
            if(entry.thunkSlot >= 0) {
                ReleaseStaticFunctionSlot(entry.thunkSlot);
            }
        }
        if(cls->parent) ReleaseClassTrampoline(cls->parent);
        delete cls;
    }
}

struct LC32JSObjectPrivate {
    LC32JSClassTrampoline *cls = nullptr;
    u32 guestData = 0;
    u32 guestCallAsFunction = 0;
    u32 guestCallAsConstructor = 0;
    bool isCallbackFunction = false;
    bool isCallbackConstructor = false;
};

/* Static function trampoline slot pool (codesign-safe, no runtime JIT). */
constexpr size_t kMaxStaticFunctionSlots = 128;

struct StaticFunctionSlot {
    bool inUse = false;
    LC32JSClassTrampoline *cls = nullptr;
    u32 guestCallback = 0;
};

std::mutex gStaticFuncSlotsMutex;
StaticFunctionSlot gStaticFuncSlots[kMaxStaticFunctionSlots];

int AllocateStaticFunctionSlot(LC32JSClassTrampoline *cls, u32 guestCallback) {
    std::lock_guard<std::mutex> lock(gStaticFuncSlotsMutex);
    for(size_t i = 0; i < kMaxStaticFunctionSlots; i++) {
        if(!gStaticFuncSlots[i].inUse) {
            gStaticFuncSlots[i].inUse = true;
            gStaticFuncSlots[i].cls = cls;
            gStaticFuncSlots[i].guestCallback = guestCallback;
            return static_cast<int>(i);
        }
    }
    return -1;
}

void ReleaseStaticFunctionSlot(int slot) {
    if(slot < 0 || static_cast<size_t>(slot) >= kMaxStaticFunctionSlots) {
        return;
    }
    std::lock_guard<std::mutex> lock(gStaticFuncSlotsMutex);
    gStaticFuncSlots[slot] = {};
}

/* Forward declarations of callback invocation helpers */
JSValueRef InvokeGuestCallAsFunction(u32 guestCallback,
                                     JSContextRef ctx,
                                     JSObjectRef function,
                                     JSObjectRef thisObject,
                                     size_t argumentCount,
                                     const JSValueRef arguments[],
                                     JSValueRef *exception);

JSObjectRef InvokeGuestCallAsConstructor(u32 guestCallback,
                                         JSContextRef ctx,
                                         JSObjectRef constructor,
                                         size_t argumentCount,
                                         const JSValueRef arguments[],
                                         JSValueRef *exception);

JSValueRef DispatchStaticFunctionSlot(size_t slot,
                                      JSContextRef ctx,
                                      JSObjectRef function,
                                      JSObjectRef thisObject,
                                      size_t argumentCount,
                                      const JSValueRef arguments[],
                                      JSValueRef *exception) {
    u32 guestCallback = 0;
    {
        std::lock_guard<std::mutex> lock(gStaticFuncSlotsMutex);
        if(slot < kMaxStaticFunctionSlots && gStaticFuncSlots[slot].inUse) {
            guestCallback = gStaticFuncSlots[slot].guestCallback;
        }
    }
    if(!guestCallback) return JSValueMakeUndefined(ctx);
    return InvokeGuestCallAsFunction(guestCallback, ctx, function, thisObject,
        argumentCount, arguments, exception);
}

template<size_t... Is>
constexpr auto MakeStaticFunctionThunkTable(std::index_sequence<Is...>) {
    using Fn = JSObjectCallAsFunctionCallback;
    return std::array<Fn, sizeof...(Is)>{
        (+[](JSContextRef ctx, JSObjectRef fn, JSObjectRef thisObj,
             size_t argc, const JSValueRef argv[], JSValueRef *exc) -> JSValueRef {
            return DispatchStaticFunctionSlot(Is, ctx, fn, thisObj,
                argc, argv, exc);
        })...
    };
}

JSObjectCallAsFunctionCallback GetStaticFunctionThunk(int slot) {
    static constexpr auto kTable = MakeStaticFunctionThunkTable(
        std::make_index_sequence<kMaxStaticFunctionSlots>{});
    if(slot >= 0 && static_cast<size_t>(slot) < kMaxStaticFunctionSlots) {
        return kTable[static_cast<size_t>(slot)];
    }
    return nullptr;
}

/* Fallback static-function trampoline if all 128 template slots are busy:
 * looks up the function's "name" property against thisObject's class chain. */
JSValueRef StaticFunctionNameFallback(JSContextRef ctx,
                                      JSObjectRef function,
                                      JSObjectRef thisObject,
                                      size_t argumentCount,
                                      const JSValueRef arguments[],
                                      JSValueRef *exception) {
    if(!thisObject) return JSValueMakeUndefined(ctx);
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(thisObject));
    if(!priv || !priv->cls) return JSValueMakeUndefined(ctx);
    JSStringRef nameKey = JSStringCreateWithUTF8CString("name");
    JSValueRef nameVal = JSObjectGetProperty(ctx, function, nameKey, nullptr);
    JSStringRelease(nameKey);
    if(!nameVal || !JSValueIsString(ctx, nameVal)) {
        return JSValueMakeUndefined(ctx);
    }
    JSStringRef nameStr = JSValueToStringCopy(ctx, nameVal, nullptr);
    if(!nameStr) return JSValueMakeUndefined(ctx);
    const std::string funcName = HostJSStringToUTF8(nameStr);
    JSStringRelease(nameStr);
    for(LC32JSClassTrampoline *cls = priv->cls; cls; cls = cls->parent) {
        for(const LC32JSStaticFunctionEntry &entry : cls->staticFunctions) {
            if(entry.name == funcName && entry.guestCallAsFunction) {
                return InvokeGuestCallAsFunction(entry.guestCallAsFunction,
                    ctx, function, thisObject, argumentCount, arguments,
                    exception);
            }
        }
    }
    return JSValueMakeUndefined(ctx);
}

/* Shared helper to run a guest callback with an optional JSValueRef *exception */
u32 AllocateGuestExceptionSlot() {
    const u32 slot = GuestMallocScratch(sizeof(uint32_t));
    if(!slot) return 0;
    const uint32_t zero = 0;
    if(Dynarmic_mem_1write(slot, sizeof(zero),
            const_cast<char *>(reinterpret_cast<const char *>(&zero))) != 0) {
        GuestFreeScratch(slot);
        return 0;
    }
    return slot;
}

void ReadAndFreeGuestExceptionSlot(u32 guestExcSlot, JSValueRef *exception) {
    if(!guestExcSlot) return;
    if(exception) {
        uint32_t excToken = 0;
        if(ReadGuestValue(guestExcSlot, excToken) && excToken) {
            *exception = ResolveValue(excToken);
        }
    }
    GuestFreeScratch(guestExcSlot);
}

u32 AllocateGuestArgTokenArray(size_t count, const JSValueRef arguments[]) {
    if(!count || !arguments) return 0;
    if(count > LC32JavaScriptCoreMaxArguments) return 0;
    const size_t byteCount = count * sizeof(uint32_t);
    const u32 guestPtr = GuestMallocScratch(static_cast<u32>(byteCount));
    if(!guestPtr) return 0;
    std::vector<uint32_t> tokens(count);
    for(size_t i = 0; i < count; i++) {
        tokens[i] = InternValue(arguments[i]);
    }
    if(Dynarmic_mem_1write(guestPtr, byteCount,
            reinterpret_cast<char *>(tokens.data())) != 0) {
        GuestFreeScratch(guestPtr);
        return 0;
    }
    return guestPtr;
}

JSValueRef InvokeGuestCallAsFunction(u32 guestCallback,
                                     JSContextRef ctx,
                                     JSObjectRef function,
                                     JSObjectRef thisObject,
                                     size_t argumentCount,
                                     const JSValueRef arguments[],
                                     JSValueRef *exception) {
    if(!guestCallback || !Dynarmic_guest_thread_is_registered()) {
        return JSValueMakeUndefined(ctx);
    }
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 fnToken = InternValue(function);
    const u32 thisToken = InternValue(thisObject);
    const u32 guestArgs = AllocateGuestArgTokenArray(argumentCount, arguments);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {
        ctxPin.token,
        fnToken,
        thisToken,
        static_cast<u32>(argumentCount),
        guestArgs,
        guestExc,
    };
    const u32 retToken = static_cast<u32>(
        LC32InvokeGuestC(guestCallback, false, 6, args));
    if(guestArgs) GuestFreeScratch(guestArgs);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    JSValueRef result = retToken ? ResolveValue(retToken) : nullptr;
    return result ? result : JSValueMakeUndefined(ctx);
}

JSObjectRef InvokeGuestCallAsConstructor(u32 guestCallback,
                                         JSContextRef ctx,
                                         JSObjectRef constructor,
                                         size_t argumentCount,
                                         const JSValueRef arguments[],
                                         JSValueRef *exception) {
    if(!guestCallback || !Dynarmic_guest_thread_is_registered()) {
        return nullptr;
    }
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 ctorToken = InternValue(constructor);
    const u32 guestArgs = AllocateGuestArgTokenArray(argumentCount, arguments);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {
        ctxPin.token,
        ctorToken,
        static_cast<u32>(argumentCount),
        guestArgs,
        guestExc,
    };
    const u32 retToken = static_cast<u32>(
        LC32InvokeGuestC(guestCallback, false, 5, args));
    if(guestArgs) GuestFreeScratch(guestArgs);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return retToken ? ResolveObject(retToken) : nullptr;
}

void ClassInitializeTrampoline(JSContextRef ctx, JSObjectRef object) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestInitialize) return;
    if(!Dynarmic_guest_thread_is_registered()) return;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    u32 args[] = {ctxPin.token, objToken};
    (void)LC32InvokeGuestC(priv->cls->guestInitialize, false, 2, args);
}

void InvokeGuestFinalizeOnObject(u32 guestFinalize,
                                 JSObjectRef object,
                                 u32 guestPrivateData) {
    if(!guestFinalize) return;
    const u32 objToken = InternValue(object);
    const LC32JSGuestHelpersBridge helpers = GetGuestHelpers();
    if(Dynarmic_guest_thread_is_registered()) {
        if(helpers.finalizeTrampoline) {
            u32 args[] = {guestFinalize, objToken, guestPrivateData};
            (void)LC32InvokeGuestC(helpers.finalizeTrampoline, false, 3, args);
        } else {
            u32 args[] = {objToken};
            (void)LC32InvokeGuestC(guestFinalize, false, 1, args);
        }
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    if(helpers.finalizeTrampoline) {
        descriptor.guestInvoke = helpers.finalizeTrampoline;
        descriptor.argumentCount = 3;
        descriptor.resultKind = LC32GuestBlockValueVoid;
        descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[0].value = guestFinalize;
        descriptor.arguments[1].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[1].value = objToken;
        descriptor.arguments[2].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[2].value = guestPrivateData;
    } else {
        descriptor.guestInvoke = guestFinalize;
        descriptor.argumentCount = 1;
        descriptor.resultKind = LC32GuestBlockValueVoid;
        descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[0].value = objToken;
    }
    if(!Dynarmic_submit_guest_function_callback(&descriptor)) {
        std::fprintf(stderr,
            "LC32: could not deliver JSObject finalize callback\n");
    }
}

void ClassFinalizeTrampoline(JSObjectRef object) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv) return;
    if(priv->cls && priv->cls->guestFinalize) {
        InvokeGuestFinalizeOnObject(
            priv->cls->guestFinalize, object, priv->guestData);
    }
    if(priv->cls) ReleaseClassTrampoline(priv->cls);
    delete priv;
}

bool ClassHasPropertyTrampoline(JSContextRef ctx, JSObjectRef object,
                                JSStringRef propertyName) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestHasProperty) return false;
    if(!Dynarmic_guest_thread_is_registered()) return false;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    u32 args[] = {ctxPin.token, objToken, guestProp};
    const u32 result = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestHasProperty, false, 3, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    return result != 0;
}

JSValueRef ClassGetPropertyTrampoline(JSContextRef ctx, JSObjectRef object,
                                      JSStringRef propertyName,
                                      JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestGetProperty) return nullptr;
    if(!Dynarmic_guest_thread_is_registered()) return nullptr;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, guestProp, guestExc};
    const u32 retToken = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestGetProperty, false, 4, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return retToken ? ResolveValue(retToken) : nullptr;
}

bool ClassSetPropertyTrampoline(JSContextRef ctx, JSObjectRef object,
                                JSStringRef propertyName, JSValueRef value,
                                JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestSetProperty) return false;
    if(!Dynarmic_guest_thread_is_registered()) return false;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    const u32 valToken = InternValue(value);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, guestProp, valToken, guestExc};
    const u32 result = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestSetProperty, false, 5, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return result != 0;
}

bool ClassDeletePropertyTrampoline(JSContextRef ctx, JSObjectRef object,
                                   JSStringRef propertyName,
                                   JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestDeleteProperty) return false;
    if(!Dynarmic_guest_thread_is_registered()) return false;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, guestProp, guestExc};
    const u32 result = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestDeleteProperty, false, 4, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return result != 0;
}

void ClassGetPropertyNamesTrampoline(
        JSContextRef ctx, JSObjectRef object,
        JSPropertyNameAccumulatorRef propertyNames) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestGetPropertyNames) return;
    if(!Dynarmic_guest_thread_is_registered()) return;
    ScopedCallbackContextPin ctxPin(ctx);
    ScopedCallbackAccumulatorPin accPin(propertyNames);
    const u32 objToken = InternValue(object);
    u32 args[] = {ctxPin.token, objToken, accPin.token};
    (void)LC32InvokeGuestC(priv->cls->guestGetPropertyNames, false, 3, args);
}

JSValueRef ClassCallAsFunctionTrampoline(JSContextRef ctx,
                                         JSObjectRef function,
                                         JSObjectRef thisObject,
                                         size_t argumentCount,
                                         const JSValueRef arguments[],
                                         JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(function));
    if(!priv || !priv->cls || !priv->cls->guestCallAsFunction) {
        return JSValueMakeUndefined(ctx);
    }
    return InvokeGuestCallAsFunction(priv->cls->guestCallAsFunction,
        ctx, function, thisObject, argumentCount, arguments, exception);
}

JSObjectRef ClassCallAsConstructorTrampoline(JSContextRef ctx,
                                             JSObjectRef constructor,
                                             size_t argumentCount,
                                             const JSValueRef arguments[],
                                             JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(constructor));
    if(!priv || !priv->cls || !priv->cls->guestCallAsConstructor) {
        return nullptr;
    }
    return InvokeGuestCallAsConstructor(priv->cls->guestCallAsConstructor,
        ctx, constructor, argumentCount, arguments, exception);
}

bool ClassHasInstanceTrampoline(JSContextRef ctx, JSObjectRef constructor,
                                JSValueRef possibleInstance,
                                JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(constructor));
    if(!priv || !priv->cls || !priv->cls->guestHasInstance) return false;
    if(!Dynarmic_guest_thread_is_registered()) return false;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 ctorToken = InternValue(constructor);
    const u32 instToken = InternValue(possibleInstance);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, ctorToken, instToken, guestExc};
    const u32 result = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestHasInstance, false, 4, args));
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return result != 0;
}

JSValueRef ClassConvertToTypeTrampoline(JSContextRef ctx, JSObjectRef object,
                                        JSType type, JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !priv->cls->guestConvertToType) return nullptr;
    if(!Dynarmic_guest_thread_is_registered()) return nullptr;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, static_cast<u32>(type), guestExc};
    const u32 retToken = static_cast<u32>(
        LC32InvokeGuestC(priv->cls->guestConvertToType, false, 4, args));
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return retToken ? ResolveValue(retToken) : nullptr;
}

JSValueRef StaticValueGetTrampoline(JSContextRef ctx, JSObjectRef object,
                                    JSStringRef propertyName,
                                    JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !propertyName) return nullptr;
    if(!Dynarmic_guest_thread_is_registered()) return nullptr;
    const std::string propName = HostJSStringToUTF8(propertyName);
    u32 guestGet = 0;
    for(LC32JSClassTrampoline *cls = priv->cls; cls; cls = cls->parent) {
        for(const LC32JSStaticValueEntry &entry : cls->staticValues) {
            if(entry.name == propName) {
                guestGet = entry.guestGetProperty;
                break;
            }
        }
        if(guestGet) break;
    }
    if(!guestGet) return nullptr;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, guestProp, guestExc};
    const u32 retToken = static_cast<u32>(
        LC32InvokeGuestC(guestGet, false, 4, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return retToken ? ResolveValue(retToken) : nullptr;
}

bool StaticValueSetTrampoline(JSContextRef ctx, JSObjectRef object,
                              JSStringRef propertyName, JSValueRef value,
                              JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(object));
    if(!priv || !priv->cls || !propertyName) return false;
    if(!Dynarmic_guest_thread_is_registered()) return false;
    const std::string propName = HostJSStringToUTF8(propertyName);
    u32 guestSet = 0;
    for(LC32JSClassTrampoline *cls = priv->cls; cls; cls = cls->parent) {
        for(const LC32JSStaticValueEntry &entry : cls->staticValues) {
            if(entry.name == propName) {
                guestSet = entry.guestSetProperty;
                break;
            }
        }
        if(guestSet) break;
    }
    if(!guestSet) return false;
    ScopedCallbackContextPin ctxPin(ctx);
    const u32 objToken = InternValue(object);
    const u32 guestProp = GuestCreateJSString(propertyName);
    const u32 valToken = InternValue(value);
    const u32 guestExc = exception ? AllocateGuestExceptionSlot() : 0;
    u32 args[] = {ctxPin.token, objToken, guestProp, valToken, guestExc};
    const u32 result = static_cast<u32>(
        LC32InvokeGuestC(guestSet, false, 5, args));
    if(guestProp) GuestReleaseJSString(guestProp);
    ReadAndFreeGuestExceptionSlot(guestExc, exception);
    return result != 0;
}

/* Wrapper class for JSObjectMakeFunctionWithCallback and JSObjectMakeConstructor */
JSValueRef CallbackFunctionTrampoline(JSContextRef ctx,
                                      JSObjectRef function,
                                      JSObjectRef thisObject,
                                      size_t argumentCount,
                                      const JSValueRef arguments[],
                                      JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(function));
    if(!priv || !priv->guestCallAsFunction) {
        return JSValueMakeUndefined(ctx);
    }
    return InvokeGuestCallAsFunction(priv->guestCallAsFunction,
        ctx, function, thisObject, argumentCount, arguments, exception);
}

JSObjectRef CallbackConstructorTrampoline(JSContextRef ctx,
                                          JSObjectRef constructor,
                                          size_t argumentCount,
                                          const JSValueRef arguments[],
                                          JSValueRef *exception) {
    auto *priv = static_cast<LC32JSObjectPrivate *>(
        JSObjectGetPrivate(constructor));
    if(!priv || !priv->guestCallAsConstructor) {
        return nullptr;
    }
    return InvokeGuestCallAsConstructor(priv->guestCallAsConstructor,
        ctx, constructor, argumentCount, arguments, exception);
}

JSClassRef GetCallbackWrapperClass(bool isConstructor) {
    static std::once_flag once;
    static JSClassRef fnClass = nullptr;
    static JSClassRef ctorClass = nullptr;
    std::call_once(once, [] {
        JSClassDefinition fnDef = kJSClassDefinitionEmpty;
        fnDef.className = "LC32CallbackFunction";
        fnDef.finalize = ClassFinalizeTrampoline;
        fnDef.callAsFunction = CallbackFunctionTrampoline;
        fnClass = JSClassCreate(&fnDef);

        JSClassDefinition ctorDef = kJSClassDefinitionEmpty;
        ctorDef.className = "LC32CallbackConstructor";
        ctorDef.finalize = ClassFinalizeTrampoline;
        ctorDef.callAsConstructor = CallbackConstructorTrampoline;
        ctorClass = JSClassCreate(&ctorDef);
    });
    return isConstructor ? ctorClass : fnClass;
}

#pragma mark - ObjC JSContext lifetime watcher

static char kLC32JSContextTokenWatcherKey;

} // namespace

@interface LC32JSContextTokenWatcher : NSObject {
@public
    uint32_t _contextToken;
}
@end

@implementation LC32JSContextTokenWatcher
- (void)dealloc {
    if(_contextToken) {
        UnpinHandle(_contextToken);
        _contextToken = 0;
    }
    [super dealloc];
}
@end

__BEGIN_DECLS

u32 LC32_JavaScriptCore_Dispatch(u32 opcode, u32 guestCall, u32) {
    LC32JavaScriptCoreCall call;
    if(!ReadJavaScriptCoreCall(guestCall, call)) return 0;

    switch(static_cast<LC32JavaScriptCoreOpcode>(opcode)) {
        #pragma mark Internal bridge helpers

        case LC32JSOpRegisterGuestHelpers: {
            if(!RequireSlots(call, 1)) return 0;
            LC32JSGuestHelpersBridge helpers = {};
            if(!ReadGuestValue(SlotU32(call, 0), helpers)) return 0;
            std::lock_guard<std::mutex> lock(gHelpersMutex);
            gGuestHelpers = helpers;
            return 1;
        }

        case LC32JSOpTakeStringBuffer: {
            if(!RequireSlots(call, 3)) return 0;
            const uint32_t transferToken = SlotU32(call, 0);
            const u32 guestBuffer = SlotU32(call, 1);
            const uint32_t expectedLen = SlotU32(call, 2);
            std::vector<JSChar> chars;
            {
                std::lock_guard<std::mutex> lock(gStringTransferMutex);
                auto it = gStringTransfers.find(transferToken);
                if(it == gStringTransfers.end()) return 0;
                chars = std::move(it->second);
                gStringTransfers.erase(it);
            }
            if(chars.size() != expectedLen) return 0;
            const size_t byteCount = chars.size() * sizeof(JSChar);
            return GuestRangeIsValid(guestBuffer, byteCount) &&
                (!byteCount || Dynarmic_mem_1write(guestBuffer, byteCount,
                    reinterpret_cast<char *>(chars.data())) == 0);
        }

        case LC32JSOpDiscardStringBuffer: {
            if(!RequireSlots(call, 1)) return 0;
            std::lock_guard<std::mutex> lock(gStringTransferMutex);
            gStringTransfers.erase(SlotU32(call, 0));
            return 1;
        }

        #pragma mark Context & Script

        case LC32JSOpContextGroupCreate: {
            if(!RequireSlots(call, 0)) return 0;
            JSContextGroupRef group = JSContextGroupCreate();
            return InternHandle(HandleKind::ContextGroup,
                const_cast<void *>(reinterpret_cast<const void *>(group)),
                true, false);
        }

        case LC32JSOpContextGroupRetain: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSContextGroupRef group = ResolveGroup(token);
            if(!group) return 0;
            JSContextGroupRetain(group);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(token);
            if(it != gHandlesByToken.end()) it->second.ownedRefs++;
            return token;
        }

        case LC32JSOpContextGroupRelease: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSContextGroupRef group = nullptr;
            {
                std::lock_guard<std::mutex> lock(gHandleMutex);
                auto it = gHandlesByToken.find(token);
                if(it == gHandlesByToken.end() ||
                   it->second.kind != HandleKind::ContextGroup ||
                   it->second.ownedRefs == 0) {
                    return 0;
                }
                group = reinterpret_cast<JSContextGroupRef>(it->second.hostPtr);
                it->second.ownedRefs--;
                EraseHandleIfUnusedLocked(token);
            }
            if(group) JSContextGroupRelease(group);
            return 1;
        }

        case LC32JSOpGlobalContextCreate: {
            if(!RequireSlots(call, 1)) return 0;
            JSClassRef globalClass = ResolveClass(SlotU32(call, 0));
            JSGlobalContextRef ctx = JSGlobalContextCreate(globalClass);
            return InternGlobalContext(ctx, true);
        }

        case LC32JSOpGlobalContextCreateInGroup: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextGroupRef group = ResolveGroup(SlotU32(call, 0));
            JSClassRef globalClass = ResolveClass(SlotU32(call, 1));
            JSGlobalContextRef ctx = JSGlobalContextCreateInGroup(group, globalClass);
            return InternGlobalContext(ctx, true);
        }

        case LC32JSOpGlobalContextRetain: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSGlobalContextRef ctx = ResolveGlobalContext(token);
            if(!ctx) return 0;
            JSGlobalContextRetain(ctx);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(token);
            if(it != gHandlesByToken.end()) it->second.ownedRefs++;
            return token;
        }

        case LC32JSOpGlobalContextRelease: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSGlobalContextRef ctx = nullptr;
            uint32_t groupToUnpin = 0;
            {
                std::lock_guard<std::mutex> lock(gHandleMutex);
                auto it = gHandlesByToken.find(token);
                if(it == gHandlesByToken.end() ||
                   it->second.kind != HandleKind::Context ||
                   it->second.ownedRefs == 0) {
                    return 0;
                }
                ctx = reinterpret_cast<JSGlobalContextRef>(it->second.hostPtr);
                it->second.ownedRefs--;
                if(it->second.ownedRefs == 0 && it->second.internalPins == 0) {
                    groupToUnpin = it->second.pinnedGroupToken;
                    EraseHandleIfUnusedLocked(token);
                }
            }
            if(ctx) JSGlobalContextRelease(ctx);
            if(groupToUnpin) UnpinHandle(groupToUnpin);
            return 1;
        }

        case LC32JSOpContextGetGlobalObject: {
            if(!RequireSlots(call, 1)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            JSObjectRef globalObj = JSContextGetGlobalObject(ctx);
            return InternValue(globalObj);
        }

        case LC32JSOpContextGetGroup: {
            if(!RequireSlots(call, 1)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            JSContextGroupRef group = JSContextGetGroup(ctx);
            return InternHandle(HandleKind::ContextGroup,
                const_cast<void *>(reinterpret_cast<const void *>(group)),
                false, false);
        }

        case LC32JSOpGlobalContextCopyName: {
            if(!RequireSlots(call, 4)) return 0;
            JSGlobalContextRef ctx = ResolveGlobalContext(SlotU32(call, 0));
            if(!ctx) return 0;
            JSStringRef name = JSGlobalContextCopyName(ctx);
            return WriteHostJSStringOut(name, true,
                SlotU32(call, 1), SlotU32(call, 2), SlotU32(call, 3));
        }

        case LC32JSOpGlobalContextSetName: {
            if(!RequireSlots(call, 2)) return 0;
            JSGlobalContextRef ctx = ResolveGlobalContext(SlotU32(call, 0));
            ScopedHostJSString name;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), name)) return 0;
            JSGlobalContextSetName(ctx, name.ref);
            return 1;
        }

        case LC32JSOpEvaluateScript: {
            if(!RequireSlots(call, 6)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString script, sourceURL;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), script) ||
               !script.ref ||
               !ReadHostJSStringAt(SlotU32(call, 3), sourceURL)) {
                return 0;
            }
            JSObjectRef thisObject = ResolveObject(SlotU32(call, 2));
            const u32 guestExcPtr = SlotU32(call, 5);
            JSValueRef hostExc = nullptr;
            JSValueRef result = JSEvaluateScript(ctx, script.ref, thisObject,
                sourceURL.ref, SlotI32(call, 4),
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(result);
        }

        case LC32JSOpCheckScriptSyntax: {
            if(!RequireSlots(call, 5)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString script, sourceURL;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), script) ||
               !script.ref ||
               !ReadHostJSStringAt(SlotU32(call, 2), sourceURL)) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 4);
            JSValueRef hostExc = nullptr;
            const bool ok = JSCheckScriptSyntax(ctx, script.ref, sourceURL.ref,
                SlotI32(call, 3), guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return ok ? 1 : 0;
        }

        case LC32JSOpGarbageCollect: {
            if(!RequireSlots(call, 1)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            JSGarbageCollect(ctx);
            return 1;
        }

        #pragma mark Values

        case LC32JSOpValueGetType: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val) ? static_cast<u32>(JSValueGetType(ctx, val))
                                : static_cast<u32>(kJSTypeUndefined);
        }

        case LC32JSOpValueIsUndefined: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsUndefined(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsNull: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsNull(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsBoolean: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsBoolean(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsNumber: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsNumber(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsString: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsString(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsObject: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueIsObject(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueIsObjectOfClass: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            JSClassRef jsClass = ResolveClass(SlotU32(call, 2));
            return (ctx && val && jsClass &&
                    JSValueIsObjectOfClass(ctx, val, jsClass)) ? 1 : 0;
        }

        case LC32JSOpValueIsEqual: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef a = ResolveValue(SlotU32(call, 1));
            JSValueRef b = ResolveValue(SlotU32(call, 2));
            if(!ctx || !a || !b) return 0;
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            const bool eq = JSValueIsEqual(ctx, a, b,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return eq ? 1 : 0;
        }

        case LC32JSOpValueIsStrictEqual: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef a = ResolveValue(SlotU32(call, 1));
            JSValueRef b = ResolveValue(SlotU32(call, 2));
            return (ctx && a && b && JSValueIsStrictEqual(ctx, a, b)) ? 1 : 0;
        }

        case LC32JSOpValueIsInstanceOfConstructor: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            JSObjectRef ctor = ResolveObject(SlotU32(call, 2));
            if(!ctx || !val || !ctor) return 0;
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            const bool ok = JSValueIsInstanceOfConstructor(ctx, val, ctor,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return ok ? 1 : 0;
        }

        case LC32JSOpValueMakeUndefined: {
            if(!RequireSlots(call, 1)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            return ctx ? InternValue(JSValueMakeUndefined(ctx)) : 0;
        }

        case LC32JSOpValueMakeNull: {
            if(!RequireSlots(call, 1)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            return ctx ? InternValue(JSValueMakeNull(ctx)) : 0;
        }

        case LC32JSOpValueMakeBoolean: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            return ctx ? InternValue(
                JSValueMakeBoolean(ctx, SlotU32(call, 1) != 0)) : 0;
        }

        case LC32JSOpValueMakeNumber: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            return ctx ? InternValue(
                JSValueMakeNumber(ctx, SlotDouble(call, 1))) : 0;
        }

        case LC32JSOpValueMakeString: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString str;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), str)) return 0;
            return InternValue(JSValueMakeString(ctx, str.ref));
        }

        case LC32JSOpValueMakeFromJSONString: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString str;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), str) || !str.ref) {
                return 0;
            }
            return InternValue(JSValueMakeFromJSONString(ctx, str.ref));
        }

        case LC32JSOpValueCreateJSONString: {
            if(!RequireSlots(call, 7)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            if(!ctx || !val) return 0;
            const u32 guestExcPtr = SlotU32(call, 6);
            JSValueRef hostExc = nullptr;
            JSStringRef json = JSValueCreateJSONString(ctx, val,
                SlotU32(call, 2), guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            if(!json) return 0;
            return WriteHostJSStringOut(json, true,
                SlotU32(call, 3), SlotU32(call, 4), SlotU32(call, 5));
        }

        case LC32JSOpValueToBoolean: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            return (ctx && val && JSValueToBoolean(ctx, val)) ? 1 : 0;
        }

        case LC32JSOpValueToNumber: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            if(!ctx || !val) return 0;
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            const double num = JSValueToNumber(ctx, val,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return WriteGuestValue(SlotU32(call, 2), num);
        }

        case LC32JSOpValueToStringCopy: {
            if(!RequireSlots(call, 6)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            if(!ctx || !val) return 0;
            const u32 guestExcPtr = SlotU32(call, 5);
            JSValueRef hostExc = nullptr;
            JSStringRef str = JSValueToStringCopy(ctx, val,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            if(!str) return 0;
            return WriteHostJSStringOut(str, true,
                SlotU32(call, 2), SlotU32(call, 3), SlotU32(call, 4));
        }

        case LC32JSOpValueToObject: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSValueRef val = ResolveValue(SlotU32(call, 1));
            if(!ctx || !val) return 0;
            const u32 guestExcPtr = SlotU32(call, 2);
            JSValueRef hostExc = nullptr;
            JSObjectRef obj = JSValueToObject(ctx, val,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(obj);
        }

        case LC32JSOpValueProtect: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            const u32 valToken = SlotU32(call, 1);
            JSValueRef val = ResolveValue(valToken);
            if(!ctx || !val) return 0;
            JSValueProtect(ctx, val);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(valToken);
            if(it != gHandlesByToken.end()) it->second.protectCount++;
            return 1;
        }

        case LC32JSOpValueUnprotect: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            const u32 valToken = SlotU32(call, 1);
            JSValueRef val = ResolveValue(valToken);
            if(!ctx || !val) return 0;
            JSValueUnprotect(ctx, val);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(valToken);
            if(it != gHandlesByToken.end() && it->second.protectCount > 0) {
                it->second.protectCount--;
            }
            return 1;
        }

        #pragma mark Objects & Properties

        case LC32JSOpObjectMake: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            const u32 classToken = SlotU32(call, 1);
            const u32 guestData = SlotU32(call, 2);
            LC32JSClassTrampoline *cls = ResolveClassTrampoline(classToken);
            if(!cls) {
                return InternValue(JSObjectMake(ctx, nullptr, nullptr));
            }
            RetainClassTrampoline(cls);
            auto *priv = new LC32JSObjectPrivate();
            priv->cls = cls;
            priv->guestData = guestData;
            JSObjectRef obj = JSObjectMake(ctx, cls->hostClass, priv);
            if(!obj) {
                ReleaseClassTrampoline(cls);
                delete priv;
                return 0;
            }
            return InternValue(obj);
        }

        case LC32JSOpObjectMakeFunctionWithCallback: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString name;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), name)) return 0;
            const u32 guestCallback = SlotU32(call, 2);
            JSClassRef wrapperClass = GetCallbackWrapperClass(false);
            if(!wrapperClass) return 0;
            auto *priv = new LC32JSObjectPrivate();
            priv->guestCallAsFunction = guestCallback;
            priv->isCallbackFunction = true;
            JSObjectRef fn = JSObjectMake(ctx, wrapperClass, priv);
            if(!fn) {
                delete priv;
                return 0;
            }
            if(name.ref) {
                JSStringRef nameKey = JSStringCreateWithUTF8CString("name");
                JSObjectSetProperty(ctx, fn, nameKey,
                    JSValueMakeString(ctx, name.ref),
                    kJSPropertyAttributeReadOnly | kJSPropertyAttributeDontEnum,
                    nullptr);
                JSStringRelease(nameKey);
            }
            return InternValue(fn);
        }

        case LC32JSOpObjectMakeConstructor: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            JSClassRef jsClass = ResolveClass(SlotU32(call, 1));
            const u32 guestCtor = SlotU32(call, 2);
            if(!guestCtor) {
                return InternValue(JSObjectMakeConstructor(ctx, jsClass, nullptr));
            }
            JSClassRef wrapperClass = GetCallbackWrapperClass(true);
            if(!wrapperClass) return 0;
            auto *priv = new LC32JSObjectPrivate();
            priv->guestCallAsConstructor = guestCtor;
            priv->isCallbackConstructor = true;
            JSObjectRef ctor = JSObjectMake(ctx, wrapperClass, priv);
            if(!ctor) {
                delete priv;
                return 0;
            }
            return InternValue(ctor);
        }

        case LC32JSOpObjectMakeArray:
        case LC32JSOpObjectMakeDate:
        case LC32JSOpObjectMakeError:
        case LC32JSOpObjectMakeRegExp: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            if(!ctx) return 0;
            std::vector<JSValueRef> args;
            if(!ReadValueArguments(SlotU32(call, 2), SlotU32(call, 1), args)) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            JSValueRef *excPtr = guestExcPtr ? &hostExc : nullptr;
            JSObjectRef obj = nullptr;
            switch(static_cast<LC32JavaScriptCoreOpcode>(opcode)) {
                case LC32JSOpObjectMakeArray:
                    obj = JSObjectMakeArray(ctx, args.size(),
                        args.empty() ? nullptr : args.data(), excPtr);
                    break;
                case LC32JSOpObjectMakeDate:
                    obj = JSObjectMakeDate(ctx, args.size(),
                        args.empty() ? nullptr : args.data(), excPtr);
                    break;
                case LC32JSOpObjectMakeError:
                    obj = JSObjectMakeError(ctx, args.size(),
                        args.empty() ? nullptr : args.data(), excPtr);
                    break;
                default:
                    obj = JSObjectMakeRegExp(ctx, args.size(),
                        args.empty() ? nullptr : args.data(), excPtr);
                    break;
            }
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(obj);
        }

        case LC32JSOpObjectMakeFunction: {
            if(!RequireSlots(call, 8)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            ScopedHostJSString name, body, sourceURL;
            if(!ctx || !ReadHostJSStringAt(SlotU32(call, 1), name) ||
               !ReadHostJSStringAt(SlotU32(call, 4), body) || !body.ref ||
               !ReadHostJSStringAt(SlotU32(call, 5), sourceURL)) {
                return 0;
            }
            const u32 paramCount = SlotU32(call, 2);
            if(paramCount > LC32JavaScriptCoreMaxArguments) return 0;
            const u32 paramsGuestPtr = SlotU32(call, 3);
            std::vector<ScopedHostJSString> ownedParams(paramCount);
            std::vector<JSStringRef> paramRefs(paramCount);
            if(paramCount) {
                const size_t byteCount =
                    static_cast<size_t>(paramCount) * sizeof(LC32JSStringIn);
                if(!GuestRangeIsValid(paramsGuestPtr, byteCount)) return 0;
                std::vector<LC32JSStringIn> rawParams(paramCount);
                if(Dynarmic_mem_1read(paramsGuestPtr, byteCount,
                        reinterpret_cast<char *>(rawParams.data())) != 0) {
                    return 0;
                }
                for(u32 i = 0; i < paramCount; i++) {
                    if(!ReadHostJSString(rawParams[i], ownedParams[i])) {
                        return 0;
                    }
                    paramRefs[i] = ownedParams[i].ref;
                }
            }
            const u32 guestExcPtr = SlotU32(call, 7);
            JSValueRef hostExc = nullptr;
            JSObjectRef fn = JSObjectMakeFunction(ctx, name.ref, paramCount,
                paramCount ? paramRefs.data() : nullptr, body.ref,
                sourceURL.ref, SlotI32(call, 6),
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(fn);
        }

        case LC32JSOpObjectGetPrototype: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            return (ctx && obj) ? InternValue(JSObjectGetPrototype(ctx, obj)) : 0;
        }

        case LC32JSOpObjectSetPrototype: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            JSValueRef val = ResolveValue(SlotU32(call, 2));
            if(!ctx || !obj || !val) return 0;
            JSObjectSetPrototype(ctx, obj, val);
            return 1;
        }

        case LC32JSOpObjectHasProperty: {
            if(!RequireSlots(call, 3)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            ScopedHostJSString prop;
            if(!ctx || !obj || !ReadHostJSStringAt(SlotU32(call, 2), prop) ||
               !prop.ref) {
                return 0;
            }
            return JSObjectHasProperty(ctx, obj, prop.ref) ? 1 : 0;
        }

        case LC32JSOpObjectGetProperty: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            ScopedHostJSString prop;
            if(!ctx || !obj || !ReadHostJSStringAt(SlotU32(call, 2), prop) ||
               !prop.ref) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            JSValueRef result = JSObjectGetProperty(ctx, obj, prop.ref,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(result);
        }

        case LC32JSOpObjectSetProperty: {
            if(!RequireSlots(call, 6)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            ScopedHostJSString prop;
            JSValueRef val = ResolveValue(SlotU32(call, 3));
            if(!ctx || !obj || !val ||
               !ReadHostJSStringAt(SlotU32(call, 2), prop) || !prop.ref) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 5);
            JSValueRef hostExc = nullptr;
            JSObjectSetProperty(ctx, obj, prop.ref, val,
                static_cast<JSPropertyAttributes>(SlotU32(call, 4)),
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return 1;
        }

        case LC32JSOpObjectDeleteProperty: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            ScopedHostJSString prop;
            if(!ctx || !obj || !ReadHostJSStringAt(SlotU32(call, 2), prop) ||
               !prop.ref) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            const bool ok = JSObjectDeleteProperty(ctx, obj, prop.ref,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return ok ? 1 : 0;
        }

        case LC32JSOpObjectGetPropertyAtIndex: {
            if(!RequireSlots(call, 4)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            if(!ctx || !obj) return 0;
            const u32 guestExcPtr = SlotU32(call, 3);
            JSValueRef hostExc = nullptr;
            JSValueRef result = JSObjectGetPropertyAtIndex(ctx, obj,
                SlotU32(call, 2), guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(result);
        }

        case LC32JSOpObjectSetPropertyAtIndex: {
            if(!RequireSlots(call, 5)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            JSValueRef val = ResolveValue(SlotU32(call, 3));
            if(!ctx || !obj || !val) return 0;
            const u32 guestExcPtr = SlotU32(call, 4);
            JSValueRef hostExc = nullptr;
            JSObjectSetPropertyAtIndex(ctx, obj, SlotU32(call, 2), val,
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return 1;
        }

        case LC32JSOpObjectGetPrivate: {
            if(!RequireSlots(call, 1)) return 0;
            JSObjectRef obj = ResolveObject(SlotU32(call, 0));
            if(!obj) return 0;
            auto *priv = static_cast<LC32JSObjectPrivate *>(
                JSObjectGetPrivate(obj));
            if(!priv || priv->isCallbackFunction ||
               priv->isCallbackConstructor) {
                return 0;
            }
            return priv->guestData;
        }

        case LC32JSOpObjectSetPrivate: {
            if(!RequireSlots(call, 2)) return 0;
            JSObjectRef obj = ResolveObject(SlotU32(call, 0));
            if(!obj) return 0;
            auto *priv = static_cast<LC32JSObjectPrivate *>(
                JSObjectGetPrivate(obj));
            if(!priv || priv->isCallbackFunction ||
               priv->isCallbackConstructor) {
                return 0;
            }
            priv->guestData = SlotU32(call, 1);
            return 1;
        }

        case LC32JSOpObjectIsFunction: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            return (ctx && obj && JSObjectIsFunction(ctx, obj)) ? 1 : 0;
        }

        case LC32JSOpObjectCallAsFunction: {
            if(!RequireSlots(call, 6)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            JSObjectRef thisObj = ResolveObject(SlotU32(call, 2));
            if(!ctx || !obj) return 0;
            std::vector<JSValueRef> args;
            if(!ReadValueArguments(SlotU32(call, 4), SlotU32(call, 3), args)) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 5);
            JSValueRef hostExc = nullptr;
            JSValueRef result = JSObjectCallAsFunction(ctx, obj, thisObj,
                args.size(), args.empty() ? nullptr : args.data(),
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(result);
        }

        case LC32JSOpObjectIsConstructor: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            return (ctx && obj && JSObjectIsConstructor(ctx, obj)) ? 1 : 0;
        }

        case LC32JSOpObjectCallAsConstructor: {
            if(!RequireSlots(call, 5)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            if(!ctx || !obj) return 0;
            std::vector<JSValueRef> args;
            if(!ReadValueArguments(SlotU32(call, 3), SlotU32(call, 2), args)) {
                return 0;
            }
            const u32 guestExcPtr = SlotU32(call, 4);
            JSValueRef hostExc = nullptr;
            JSObjectRef result = JSObjectCallAsConstructor(ctx, obj,
                args.size(), args.empty() ? nullptr : args.data(),
                guestExcPtr ? &hostExc : nullptr);
            WriteExceptionIfSet(guestExcPtr, hostExc);
            return InternValue(result);
        }

        case LC32JSOpObjectCopyPropertyNames: {
            if(!RequireSlots(call, 2)) return 0;
            JSContextRef ctx = ResolveContext(SlotU32(call, 0));
            JSObjectRef obj = ResolveObject(SlotU32(call, 1));
            if(!ctx || !obj) return 0;
            JSPropertyNameArrayRef array = JSObjectCopyPropertyNames(ctx, obj);
            return InternHandle(HandleKind::PropertyNameArray,
                reinterpret_cast<void *>(array), true, false);
        }

        case LC32JSOpPropertyNameArrayRetain: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSPropertyNameArrayRef array = ResolvePropertyNameArray(token);
            if(!array) return 0;
            JSPropertyNameArrayRetain(array);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(token);
            if(it != gHandlesByToken.end()) it->second.ownedRefs++;
            return token;
        }

        case LC32JSOpPropertyNameArrayRelease: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSPropertyNameArrayRef array = nullptr;
            bool destroyed = false;
            {
                std::lock_guard<std::mutex> lock(gHandleMutex);
                auto it = gHandlesByToken.find(token);
                if(it == gHandlesByToken.end() ||
                   it->second.kind != HandleKind::PropertyNameArray ||
                   it->second.ownedRefs == 0) {
                    return 0;
                }
                array = reinterpret_cast<JSPropertyNameArrayRef>(
                    it->second.hostPtr);
                it->second.ownedRefs--;
                if(it->second.ownedRefs == 0 && it->second.internalPins == 0) {
                    destroyed = true;
                    EraseHandleIfUnusedLocked(token);
                }
            }
            if(array) JSPropertyNameArrayRelease(array);
            return destroyed ? 1 : 0;
        }

        case LC32JSOpPropertyNameArrayGetCount: {
            if(!RequireSlots(call, 1)) return 0;
            JSPropertyNameArrayRef array =
                ResolvePropertyNameArray(SlotU32(call, 0));
            return array ? static_cast<u32>(JSPropertyNameArrayGetCount(array))
                         : 0;
        }

        case LC32JSOpPropertyNameArrayGetNameAtIndex: {
            if(!RequireSlots(call, 5)) return 0;
            JSPropertyNameArrayRef array =
                ResolvePropertyNameArray(SlotU32(call, 0));
            if(!array) return 0;
            const size_t count = JSPropertyNameArrayGetCount(array);
            const size_t index = SlotU32(call, 1);
            if(index >= count) return 0;
            JSStringRef name = JSPropertyNameArrayGetNameAtIndex(array, index);
            return WriteHostJSStringOut(name, false,
                SlotU32(call, 2), SlotU32(call, 3), SlotU32(call, 4));
        }

        case LC32JSOpPropertyNameAccumulatorAddName: {
            if(!RequireSlots(call, 2)) return 0;
            JSPropertyNameAccumulatorRef acc =
                ResolveAccumulator(SlotU32(call, 0));
            ScopedHostJSString prop;
            if(!acc || !ReadHostJSStringAt(SlotU32(call, 1), prop) ||
               !prop.ref) {
                return 0;
            }
            JSPropertyNameAccumulatorAddName(acc, prop.ref);
            return 1;
        }

        #pragma mark Custom Classes

        case LC32JSOpClassCreate: {
            if(!RequireSlots(call, 1)) return 0;
            LC32JSClassDefinitionBridge bridge = {};
            if(!ReadGuestValue(SlotU32(call, 0), bridge)) return 0;
            if(bridge.staticValueCount > LC32JavaScriptCoreMaxClassMembers ||
               bridge.staticFunctionCount > LC32JavaScriptCoreMaxClassMembers) {
                return 0;
            }

            auto *trampoline = new LC32JSClassTrampoline();
            if(bridge.classNameGuestPtr) {
                ReadGuestCString(bridge.classNameGuestPtr,
                    trampoline->className);
            }
            if(bridge.parentClassToken) {
                LC32JSClassTrampoline *parent =
                    ResolveClassTrampoline(bridge.parentClassToken);
                if(parent) {
                    RetainClassTrampoline(parent);
                    trampoline->parent = parent;
                }
            }
            trampoline->guestInitialize = bridge.initializeGuestPtr;
            trampoline->guestFinalize = bridge.finalizeGuestPtr;
            trampoline->guestHasProperty = bridge.hasPropertyGuestPtr;
            trampoline->guestGetProperty = bridge.getPropertyGuestPtr;
            trampoline->guestSetProperty = bridge.setPropertyGuestPtr;
            trampoline->guestDeleteProperty = bridge.deletePropertyGuestPtr;
            trampoline->guestGetPropertyNames = bridge.getPropertyNamesGuestPtr;
            trampoline->guestCallAsFunction = bridge.callAsFunctionGuestPtr;
            trampoline->guestCallAsConstructor =
                bridge.callAsConstructorGuestPtr;
            trampoline->guestHasInstance = bridge.hasInstanceGuestPtr;
            trampoline->guestConvertToType = bridge.convertToTypeGuestPtr;

            std::vector<JSStaticValue> hostStaticValues;
            if(bridge.staticValueCount) {
                const size_t byteCount =
                    static_cast<size_t>(bridge.staticValueCount) *
                    sizeof(LC32JSStaticValueBridge);
                if(!GuestRangeIsValid(bridge.staticValuesGuestPtr, byteCount)) {
                    ReleaseClassTrampoline(trampoline);
                    return 0;
                }
                std::vector<LC32JSStaticValueBridge> raw(
                    bridge.staticValueCount);
                if(Dynarmic_mem_1read(bridge.staticValuesGuestPtr, byteCount,
                        reinterpret_cast<char *>(raw.data())) != 0) {
                    ReleaseClassTrampoline(trampoline);
                    return 0;
                }
                trampoline->staticValues.reserve(bridge.staticValueCount);
                hostStaticValues.reserve(bridge.staticValueCount + 1);
                for(const LC32JSStaticValueBridge &sv : raw) {
                    LC32JSStaticValueEntry entry;
                    if(!ReadGuestCString(sv.nameGuestPtr, entry.name)) continue;
                    entry.guestGetProperty = sv.getPropertyGuestPtr;
                    entry.guestSetProperty = sv.setPropertyGuestPtr;
                    entry.attributes = static_cast<JSPropertyAttributes>(
                        sv.attributes);
                    trampoline->staticValues.push_back(std::move(entry));
                }
                for(const LC32JSStaticValueEntry &entry :
                    trampoline->staticValues) {
                    JSStaticValue hsv = {};
                    hsv.name = entry.name.c_str();
                    hsv.getProperty = entry.guestGetProperty
                        ? StaticValueGetTrampoline : nullptr;
                    hsv.setProperty = entry.guestSetProperty
                        ? StaticValueSetTrampoline : nullptr;
                    hsv.attributes = entry.attributes;
                    hostStaticValues.push_back(hsv);
                }
                hostStaticValues.push_back({});
            }

            std::vector<JSStaticFunction> hostStaticFunctions;
            if(bridge.staticFunctionCount) {
                const size_t byteCount =
                    static_cast<size_t>(bridge.staticFunctionCount) *
                    sizeof(LC32JSStaticFunctionBridge);
                if(!GuestRangeIsValid(bridge.staticFunctionsGuestPtr,
                        byteCount)) {
                    ReleaseClassTrampoline(trampoline);
                    return 0;
                }
                std::vector<LC32JSStaticFunctionBridge> raw(
                    bridge.staticFunctionCount);
                if(Dynarmic_mem_1read(bridge.staticFunctionsGuestPtr, byteCount,
                        reinterpret_cast<char *>(raw.data())) != 0) {
                    ReleaseClassTrampoline(trampoline);
                    return 0;
                }
                trampoline->staticFunctions.reserve(bridge.staticFunctionCount);
                hostStaticFunctions.reserve(bridge.staticFunctionCount + 1);
                for(const LC32JSStaticFunctionBridge &sf : raw) {
                    LC32JSStaticFunctionEntry entry;
                    if(!ReadGuestCString(sf.nameGuestPtr, entry.name)) continue;
                    entry.guestCallAsFunction = sf.callAsFunctionGuestPtr;
                    entry.attributes = static_cast<JSPropertyAttributes>(
                        sf.attributes);
                    if(entry.guestCallAsFunction) {
                        entry.thunkSlot = AllocateStaticFunctionSlot(
                            trampoline, entry.guestCallAsFunction);
                    }
                    trampoline->staticFunctions.push_back(std::move(entry));
                }
                for(const LC32JSStaticFunctionEntry &entry :
                    trampoline->staticFunctions) {
                    JSStaticFunction hsf = {};
                    hsf.name = entry.name.c_str();
                    if(entry.guestCallAsFunction) {
                        JSObjectCallAsFunctionCallback thunk =
                            GetStaticFunctionThunk(entry.thunkSlot);
                        hsf.callAsFunction = thunk
                            ? thunk : StaticFunctionNameFallback;
                    }
                    hsf.attributes = entry.attributes;
                    hostStaticFunctions.push_back(hsf);
                }
                hostStaticFunctions.push_back({});
            }

            JSClassDefinition hostDef = kJSClassDefinitionEmpty;
            hostDef.version = static_cast<int>(bridge.version);
            hostDef.attributes = static_cast<JSClassAttributes>(
                bridge.attributes);
            hostDef.className = trampoline->className.empty()
                ? nullptr : trampoline->className.c_str();
            hostDef.parentClass = trampoline->parent
                ? trampoline->parent->hostClass : nullptr;
            hostDef.staticValues = hostStaticValues.empty()
                ? nullptr : hostStaticValues.data();
            hostDef.staticFunctions = hostStaticFunctions.empty()
                ? nullptr : hostStaticFunctions.data();
            hostDef.initialize = trampoline->guestInitialize
                ? ClassInitializeTrampoline : nullptr;
            hostDef.finalize = ClassFinalizeTrampoline;
            hostDef.hasProperty = trampoline->guestHasProperty
                ? ClassHasPropertyTrampoline : nullptr;
            hostDef.getProperty = trampoline->guestGetProperty
                ? ClassGetPropertyTrampoline : nullptr;
            hostDef.setProperty = trampoline->guestSetProperty
                ? ClassSetPropertyTrampoline : nullptr;
            hostDef.deleteProperty = trampoline->guestDeleteProperty
                ? ClassDeletePropertyTrampoline : nullptr;
            hostDef.getPropertyNames = trampoline->guestGetPropertyNames
                ? ClassGetPropertyNamesTrampoline : nullptr;
            hostDef.callAsFunction = trampoline->guestCallAsFunction
                ? ClassCallAsFunctionTrampoline : nullptr;
            hostDef.callAsConstructor = trampoline->guestCallAsConstructor
                ? ClassCallAsConstructorTrampoline : nullptr;
            hostDef.hasInstance = trampoline->guestHasInstance
                ? ClassHasInstanceTrampoline : nullptr;
            hostDef.convertToType = trampoline->guestConvertToType
                ? ClassConvertToTypeTrampoline : nullptr;

            JSClassRef hostClass = JSClassCreate(&hostDef);
            if(!hostClass) {
                ReleaseClassTrampoline(trampoline);
                return 0;
            }
            trampoline->hostClass = hostClass;
            return InternHandle(HandleKind::Class,
                reinterpret_cast<void *>(hostClass), true, false, trampoline);
        }

        case LC32JSOpClassRetain: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSClassRef jsClass = ResolveClass(token);
            if(!jsClass) return 0;
            JSClassRetain(jsClass);
            std::lock_guard<std::mutex> lock(gHandleMutex);
            auto it = gHandlesByToken.find(token);
            if(it != gHandlesByToken.end()) it->second.ownedRefs++;
            return token;
        }

        case LC32JSOpClassRelease: {
            if(!RequireSlots(call, 1)) return 0;
            const u32 token = SlotU32(call, 0);
            JSClassRef jsClass = nullptr;
            LC32JSClassTrampoline *trampoline = nullptr;
            {
                std::lock_guard<std::mutex> lock(gHandleMutex);
                auto it = gHandlesByToken.find(token);
                if(it == gHandlesByToken.end() ||
                   it->second.kind != HandleKind::Class ||
                   it->second.ownedRefs == 0) {
                    return 0;
                }
                jsClass = reinterpret_cast<JSClassRef>(it->second.hostPtr);
                it->second.ownedRefs--;
                if(it->second.ownedRefs == 0 && it->second.internalPins == 0) {
                    trampoline = it->second.classTrampoline;
                    EraseHandleIfUnusedLocked(token);
                }
            }
            if(jsClass) JSClassRelease(jsClass);
            if(trampoline) ReleaseClassTrampoline(trampoline);
            return 1;
        }

        #pragma mark Objective-C Interop

        case LC32JSOpObjCContextGetGlobalContextRef: {
            if(!RequireSlots(call, 1)) return 0;
            JSContext *ctx = SlotHostObject<JSContext *>(call, 0);
            if(!ctx) return 0;
            @synchronized(ctx) {
                LC32JSContextTokenWatcher *existing = objc_getAssociatedObject(
                    ctx, &kLC32JSContextTokenWatcherKey);
                if(existing && existing->_contextToken) {
                    return existing->_contextToken;
                }
                JSGlobalContextRef globalRef = [ctx JSGlobalContextRef];
                if(!globalRef) return 0;
                const uint32_t token = InternGlobalContext(globalRef, false);
                if(!token) return 0;
                {
                    std::lock_guard<std::mutex> lock(gHandleMutex);
                    auto it = gHandlesByToken.find(token);
                    if(it != gHandlesByToken.end()) it->second.internalPins++;
                }
                LC32JSContextTokenWatcher *watcher =
                    [[LC32JSContextTokenWatcher alloc] init];
                watcher->_contextToken = token;
                objc_setAssociatedObject(ctx, &kLC32JSContextTokenWatcherKey,
                    watcher, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                [watcher release];
                return token;
            }
        }

        case LC32JSOpObjCValueGetValueRef: {
            if(!RequireSlots(call, 1)) return 0;
            JSValue *value = SlotHostObject<JSValue *>(call, 0);
            if(!value) return 0;
            return InternValue([value JSValueRef]);
        }

        case LC32JSOpObjCValueWithValueRefInContext: {
            if(!RequireSlots(call, 2)) return 0;
            JSValueRef valRef = ResolveValue(SlotU32(call, 0));
            JSContext *ctx = SlotHostObject<JSContext *>(call, 1);
            if(!valRef || !ctx) return 0;
            JSValue *result = [JSValue valueWithJSValueRef:valRef inContext:ctx];
            return result ? LC32GuestObjectForBorrowedHostResult(result) : 0;
        }
    }
    return 0;
}

__END_DECLS
