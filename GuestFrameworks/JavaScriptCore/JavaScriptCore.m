#import <JavaScriptCore/JavaScriptCore.h>
#import <LC32/LC32.h>
#import "LC32JavaScriptCoreBridge.h"

#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Guest-side helpers invoked by the host trampoline on registered threads
 * (and via the serialized callback executor for deferred finalizers). */
typedef struct LC32JSFinalizeFrame {
    uint32_t objectToken;
    uint32_t privateData;
    struct LC32JSFinalizeFrame *previous;
} LC32JSFinalizeFrame;

static pthread_key_t LC32JSFinalizeKey;
static pthread_once_t LC32JSFinalizeKeyOnce = PTHREAD_ONCE_INIT;

static void LC32JSInitFinalizeKey(void) {
    pthread_key_create(&LC32JSFinalizeKey, NULL);
}

static uint32_t LC32JSFinalizeTrampoline(uint32_t guestFinalize,
                                          uint32_t objectToken,
                                          uint32_t privateData) {
    pthread_once(&LC32JSFinalizeKeyOnce, LC32JSInitFinalizeKey);
    LC32JSFinalizeFrame frame = {
        .objectToken = objectToken,
        .privateData = privateData,
        .previous = (LC32JSFinalizeFrame *)pthread_getspecific(LC32JSFinalizeKey),
    };
    pthread_setspecific(LC32JSFinalizeKey, &frame);
    if(guestFinalize) {
        JSObjectFinalizeCallback fn =
            (JSObjectFinalizeCallback)(uintptr_t)guestFinalize;
        fn((JSObjectRef)(uintptr_t)objectToken);
    }
    pthread_setspecific(LC32JSFinalizeKey, frame.previous);
    return 0;
}

static bool LC32JSLookupFinalizePrivate(uint32_t objectToken, void **outData) {
    pthread_once(&LC32JSFinalizeKeyOnce, LC32JSInitFinalizeKey);
    LC32JSFinalizeFrame *frame =
        (LC32JSFinalizeFrame *)pthread_getspecific(LC32JSFinalizeKey);
    while(frame) {
        if(frame->objectToken == objectToken) {
            if(outData) *outData = (void *)(uintptr_t)frame->privateData;
            return true;
        }
        frame = frame->previous;
    }
    return false;
}

static uint32_t LC32JSGuestCreateString(uint32_t charsPtr, uint32_t length) {
    if(length && !charsPtr) return 0;
    return (uint32_t)(uintptr_t)JSStringCreateWithCharacters(
        (const JSChar *)(uintptr_t)charsPtr, (size_t)length);
}

static uint32_t LC32JSGuestReleaseString(uint32_t stringPtr) {
    if(stringPtr) JSStringRelease((JSStringRef)(uintptr_t)stringPtr);
    return 0;
}

static uint32_t LC32JSGuestMalloc(uint32_t size) {
    return (uint32_t)(uintptr_t)malloc((size_t)size);
}

static uint32_t LC32JSGuestFree(uint32_t ptr) {
    free((void *)(uintptr_t)ptr);
    return 0;
}

static pthread_once_t LC32JSDispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32JSDispatcherAddress;

static void LC32JSResolveDispatcher(void) {
    LC32JSDispatcherAddress = LC32Dlsym("LC32_JavaScriptCore_Dispatch", YES);
    if(!LC32JSDispatcherAddress) return;

    LC32JSGuestHelpersBridge helpers = {
        .finalizeTrampoline = (uint32_t)(uintptr_t)&LC32JSFinalizeTrampoline,
        .createString = (uint32_t)(uintptr_t)&LC32JSGuestCreateString,
        .releaseString = (uint32_t)(uintptr_t)&LC32JSGuestReleaseString,
        .mallocFn = (uint32_t)(uintptr_t)&LC32JSGuestMalloc,
        .freeFn = (uint32_t)(uintptr_t)&LC32JSGuestFree,
    };
    LC32JavaScriptCoreCall call = {
        .version = LC32JavaScriptCoreABIVersion,
        .slotCount = 1,
    };
    call.slots[0] = (uint32_t)(uintptr_t)&helpers;
    (void)LC32InvokeHostCRet32(LC32JSDispatcherAddress,
        (uint32_t)LC32JSOpRegisterGuestHelpers,
        (uint32_t)(uintptr_t)&call);
}

static uint32_t LC32JSDispatch(LC32JavaScriptCoreOpcode opcode,
                               const uint64_t *slots,
                               uint32_t slotCount) {
    if(slotCount > LC32JavaScriptCoreMaxSlots) return 0;
    pthread_once(&LC32JSDispatcherOnce, LC32JSResolveDispatcher);
    if(!LC32JSDispatcherAddress) return 0;

    LC32JavaScriptCoreCall call = {
        .version = LC32JavaScriptCoreABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32JSDispatcherAddress,
        (uint32_t)opcode, (uint32_t)(uintptr_t)&call);
}

#define LC32_JS_CALL0(opcode) \
    LC32JSDispatch((opcode), NULL, 0)
#define LC32_JS_CALL(opcode, ...) \
    LC32JSDispatch((opcode), (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / sizeof(uint64_t)))
#define LC32_JS_U32(value) ((uint64_t)(uint32_t)(value))
#define LC32_JS_TOKEN(value) ((uint64_t)(uint32_t)(uintptr_t)(value))
#define LC32_JS_PTR(value) ((uint64_t)(uint32_t)(uintptr_t)(value))
#define LC32_JS_I32(value) ((uint64_t)(uint32_t)(int32_t)(value))

static uint64_t LC32JSDoubleBits(double value) {
    uint64_t bits = 0;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static void LC32JSPackStringIn(JSStringRef string, LC32JSStringIn *out) {
    if(!string) {
        out->hasString = 0;
        out->length = 0;
        out->charsGuestPtr = 0;
        out->reserved = 0;
        return;
    }
    const size_t length = JSStringGetLength(string);
    out->hasString = 1;
    out->length = length > UINT32_MAX ? UINT32_MAX : (uint32_t)length;
    out->charsGuestPtr = out->length
        ? (uint32_t)(uintptr_t)JSStringGetCharactersPtr(string) : 0;
    out->reserved = 0;
}

static JSStringRef LC32JSMaterializeStringOut(const LC32JSStringOut *out,
                                              const JSChar *inlineBuf) {
    if(!out || !out->hasString) return NULL;
    if(out->length == 0) {
        if(out->transferToken) {
            (void)LC32_JS_CALL(LC32JSOpDiscardStringBuffer,
                LC32_JS_U32(out->transferToken));
        }
        return JSStringCreateWithCharacters(NULL, 0);
    }
    if(out->wroteInline) {
        return JSStringCreateWithCharacters(inlineBuf, (size_t)out->length);
    }
    if(!out->transferToken) return NULL;
    if((size_t)out->length > SIZE_MAX / sizeof(JSChar)) {
        (void)LC32_JS_CALL(LC32JSOpDiscardStringBuffer,
            LC32_JS_U32(out->transferToken));
        return NULL;
    }
    JSChar *buffer = (JSChar *)malloc((size_t)out->length * sizeof(JSChar));
    if(!buffer) {
        (void)LC32_JS_CALL(LC32JSOpDiscardStringBuffer,
            LC32_JS_U32(out->transferToken));
        return NULL;
    }
    const uint32_t ok = LC32_JS_CALL(LC32JSOpTakeStringBuffer,
        LC32_JS_U32(out->transferToken), LC32_JS_PTR(buffer),
        LC32_JS_U32(out->length));
    JSStringRef result = ok
        ? JSStringCreateWithCharacters(buffer, (size_t)out->length) : NULL;
    free(buffer);
    return result;
}

/* Guest-side cache for borrowed JSStringRefs returned by
 * JSPropertyNameArrayGetNameAtIndex (JSC Get rule: caller must NOT release). */
typedef struct LC32JSNameArrayCache {
    uint32_t arrayToken;
    size_t count;
    JSStringRef *names;
    struct LC32JSNameArrayCache *next;
} LC32JSNameArrayCache;

static pthread_mutex_t LC32JSNameArrayCacheMutex = PTHREAD_MUTEX_INITIALIZER;
static LC32JSNameArrayCache *LC32JSNameArrayCacheHead;

static JSStringRef LC32JSNameArrayLookupOrFetch(uint32_t arrayToken,
                                                size_t index) {
    if(!arrayToken) return NULL;
    pthread_mutex_lock(&LC32JSNameArrayCacheMutex);
    LC32JSNameArrayCache *entry = LC32JSNameArrayCacheHead;
    while(entry && entry->arrayToken != arrayToken) entry = entry->next;
    if(entry && index < entry->count && entry->names[index]) {
        JSStringRef cached = entry->names[index];
        pthread_mutex_unlock(&LC32JSNameArrayCacheMutex);
        return cached;
    }
    pthread_mutex_unlock(&LC32JSNameArrayCacheMutex);

    JSChar inlineBuf[LC32JavaScriptCoreInlineStringChars];
    LC32JSStringOut out = {};
    if(!LC32_JS_CALL(LC32JSOpPropertyNameArrayGetNameAtIndex,
            LC32_JS_U32(arrayToken), LC32_JS_U32(index),
            LC32_JS_PTR(inlineBuf), LC32_JS_U32(LC32JavaScriptCoreInlineStringChars),
            LC32_JS_PTR(&out))) {
        return NULL;
    }
    JSStringRef fetched = LC32JSMaterializeStringOut(&out, inlineBuf);
    if(!fetched) return NULL;

    pthread_mutex_lock(&LC32JSNameArrayCacheMutex);
    entry = LC32JSNameArrayCacheHead;
    while(entry && entry->arrayToken != arrayToken) entry = entry->next;
    if(!entry) {
        const size_t initialCount = index + 1;
        entry = (LC32JSNameArrayCache *)calloc(1, sizeof(*entry));
        if(entry) {
            entry->names = (JSStringRef *)calloc(initialCount, sizeof(JSStringRef));
            if(entry->names) {
                entry->arrayToken = arrayToken;
                entry->count = initialCount;
                entry->next = LC32JSNameArrayCacheHead;
                LC32JSNameArrayCacheHead = entry;
            } else {
                free(entry);
                entry = NULL;
            }
        }
    } else if(index >= entry->count) {
        const size_t newCount = index + 1;
        JSStringRef *grown = (JSStringRef *)realloc(
            entry->names, newCount * sizeof(JSStringRef));
        if(grown) {
            memset(grown + entry->count, 0,
                (newCount - entry->count) * sizeof(JSStringRef));
            entry->names = grown;
            entry->count = newCount;
        } else {
            entry = NULL;
        }
    }
    JSStringRef result = fetched;
    if(entry) {
        if(entry->names[index]) {
            /* Another thread populated this slot first. */
            JSStringRelease(fetched);
            result = entry->names[index];
        } else {
            entry->names[index] = fetched;
        }
    }
    pthread_mutex_unlock(&LC32JSNameArrayCacheMutex);
    return result;
}

static void LC32JSNameArrayCacheDrop(uint32_t arrayToken) {
    if(!arrayToken) return;
    LC32JSNameArrayCache *victim = NULL;
    pthread_mutex_lock(&LC32JSNameArrayCacheMutex);
    LC32JSNameArrayCache **cursor = &LC32JSNameArrayCacheHead;
    while(*cursor) {
        if((*cursor)->arrayToken == arrayToken) {
            victim = *cursor;
            *cursor = victim->next;
            break;
        }
        cursor = &(*cursor)->next;
    }
    pthread_mutex_unlock(&LC32JSNameArrayCacheMutex);
    if(victim) {
        for(size_t i = 0; i < victim->count; i++) {
            if(victim->names[i]) JSStringRelease(victim->names[i]);
        }
        free(victim->names);
        free(victim);
    }
}

#pragma mark - Context & Script

JSContextGroupRef JSContextGroupCreate(void) {
    return (JSContextGroupRef)(uintptr_t)LC32_JS_CALL0(
        LC32JSOpContextGroupCreate);
}

JSContextGroupRef JSContextGroupRetain(JSContextGroupRef group) {
    if(!group) return NULL;
    return (JSContextGroupRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpContextGroupRetain, LC32_JS_TOKEN(group));
}

void JSContextGroupRelease(JSContextGroupRef group) {
    if(!group) return;
    (void)LC32_JS_CALL(LC32JSOpContextGroupRelease, LC32_JS_TOKEN(group));
}

JSGlobalContextRef JSGlobalContextCreate(JSClassRef globalObjectClass) {
    return (JSGlobalContextRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpGlobalContextCreate, LC32_JS_TOKEN(globalObjectClass));
}

JSGlobalContextRef JSGlobalContextCreateInGroup(JSContextGroupRef group,
                                                JSClassRef globalObjectClass) {
    return (JSGlobalContextRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpGlobalContextCreateInGroup,
        LC32_JS_TOKEN(group), LC32_JS_TOKEN(globalObjectClass));
}

JSGlobalContextRef JSGlobalContextRetain(JSGlobalContextRef ctx) {
    if(!ctx) return NULL;
    return (JSGlobalContextRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpGlobalContextRetain, LC32_JS_TOKEN(ctx));
}

void JSGlobalContextRelease(JSGlobalContextRef ctx) {
    if(!ctx) return;
    (void)LC32_JS_CALL(LC32JSOpGlobalContextRelease, LC32_JS_TOKEN(ctx));
}

JSObjectRef JSContextGetGlobalObject(JSContextRef ctx) {
    if(!ctx) return NULL;
    return (JSObjectRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpContextGetGlobalObject, LC32_JS_TOKEN(ctx));
}

JSContextGroupRef JSContextGetGroup(JSContextRef ctx) {
    if(!ctx) return NULL;
    return (JSContextGroupRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpContextGetGroup, LC32_JS_TOKEN(ctx));
}

JSStringRef JSGlobalContextCopyName(JSGlobalContextRef ctx) {
    if(!ctx) return NULL;
    JSChar inlineBuf[LC32JavaScriptCoreInlineStringChars];
    LC32JSStringOut out = {};
    if(!LC32_JS_CALL(LC32JSOpGlobalContextCopyName, LC32_JS_TOKEN(ctx),
            LC32_JS_PTR(inlineBuf), LC32_JS_U32(LC32JavaScriptCoreInlineStringChars),
            LC32_JS_PTR(&out))) {
        return NULL;
    }
    return LC32JSMaterializeStringOut(&out, inlineBuf);
}

void JSGlobalContextSetName(JSGlobalContextRef ctx, JSStringRef name) {
    if(!ctx) return;
    LC32JSStringIn nameIn;
    LC32JSPackStringIn(name, &nameIn);
    (void)LC32_JS_CALL(LC32JSOpGlobalContextSetName,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&nameIn));
}

JSValueRef JSEvaluateScript(JSContextRef ctx, JSStringRef script,
                            JSObjectRef thisObject, JSStringRef sourceURL,
                            int startingLineNumber, JSValueRef *exception) {
    if(!ctx || !script) return NULL;
    LC32JSStringIn scriptIn;
    LC32JSStringIn sourceURLIn;
    LC32JSPackStringIn(script, &scriptIn);
    LC32JSPackStringIn(sourceURL, &sourceURLIn);
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpEvaluateScript,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&scriptIn), LC32_JS_TOKEN(thisObject),
        LC32_JS_PTR(&sourceURLIn), LC32_JS_I32(startingLineNumber),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSValueRef)(uintptr_t)result;
}

bool JSCheckScriptSyntax(JSContextRef ctx, JSStringRef script,
                         JSStringRef sourceURL, int startingLineNumber,
                         JSValueRef *exception) {
    if(!ctx || !script) return false;
    LC32JSStringIn scriptIn;
    LC32JSStringIn sourceURLIn;
    LC32JSPackStringIn(script, &scriptIn);
    LC32JSPackStringIn(sourceURL, &sourceURLIn);
    uint32_t excToken = 0;
    const uint32_t ok = LC32_JS_CALL(LC32JSOpCheckScriptSyntax,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&scriptIn), LC32_JS_PTR(&sourceURLIn),
        LC32_JS_I32(startingLineNumber),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return ok != 0;
}

void JSGarbageCollect(JSContextRef ctx) {
    if(!ctx) return;
    (void)LC32_JS_CALL(LC32JSOpGarbageCollect, LC32_JS_TOKEN(ctx));
}

#pragma mark - Values

JSType JSValueGetType(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return kJSTypeUndefined;
    return (JSType)LC32_JS_CALL(LC32JSOpValueGetType,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value));
}

bool JSValueIsUndefined(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsUndefined,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsNull(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsNull,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsBoolean(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsBoolean,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsNumber(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsNumber,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsString(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsString,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsObject(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueIsObject,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

bool JSValueIsObjectOfClass(JSContextRef ctx, JSValueRef value,
                            JSClassRef jsClass) {
    if(!ctx || !value || !jsClass) return false;
    return LC32_JS_CALL(LC32JSOpValueIsObjectOfClass,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value), LC32_JS_TOKEN(jsClass)) != 0;
}

bool JSValueIsEqual(JSContextRef ctx, JSValueRef a, JSValueRef b,
                    JSValueRef *exception) {
    if(!ctx || !a || !b) return false;
    uint32_t excToken = 0;
    const uint32_t eq = LC32_JS_CALL(LC32JSOpValueIsEqual,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(a), LC32_JS_TOKEN(b),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return eq != 0;
}

bool JSValueIsStrictEqual(JSContextRef ctx, JSValueRef a, JSValueRef b) {
    if(!ctx || !a || !b) return false;
    return LC32_JS_CALL(LC32JSOpValueIsStrictEqual,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(a), LC32_JS_TOKEN(b)) != 0;
}

bool JSValueIsInstanceOfConstructor(JSContextRef ctx, JSValueRef value,
                                    JSObjectRef constructor,
                                    JSValueRef *exception) {
    if(!ctx || !value || !constructor) return false;
    uint32_t excToken = 0;
    const uint32_t ok = LC32_JS_CALL(LC32JSOpValueIsInstanceOfConstructor,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value), LC32_JS_TOKEN(constructor),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return ok != 0;
}

JSValueRef JSValueMakeUndefined(JSContextRef ctx) {
    if(!ctx) return NULL;
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeUndefined, LC32_JS_TOKEN(ctx));
}

JSValueRef JSValueMakeNull(JSContextRef ctx) {
    if(!ctx) return NULL;
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeNull, LC32_JS_TOKEN(ctx));
}

JSValueRef JSValueMakeBoolean(JSContextRef ctx, bool boolean) {
    if(!ctx) return NULL;
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeBoolean, LC32_JS_TOKEN(ctx),
        LC32_JS_U32(boolean ? 1 : 0));
}

JSValueRef JSValueMakeNumber(JSContextRef ctx, double number) {
    if(!ctx) return NULL;
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeNumber, LC32_JS_TOKEN(ctx), LC32JSDoubleBits(number));
}

JSValueRef JSValueMakeString(JSContextRef ctx, JSStringRef string) {
    if(!ctx) return NULL;
    LC32JSStringIn stringIn;
    LC32JSPackStringIn(string, &stringIn);
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeString, LC32_JS_TOKEN(ctx), LC32_JS_PTR(&stringIn));
}

JSValueRef JSValueMakeFromJSONString(JSContextRef ctx, JSStringRef string) {
    if(!ctx || !string) return NULL;
    LC32JSStringIn stringIn;
    LC32JSPackStringIn(string, &stringIn);
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpValueMakeFromJSONString,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&stringIn));
}

JSStringRef JSValueCreateJSONString(JSContextRef ctx, JSValueRef value,
                                    unsigned indent, JSValueRef *exception) {
    if(!ctx || !value) return NULL;
    JSChar inlineBuf[LC32JavaScriptCoreInlineStringChars];
    LC32JSStringOut out = {};
    uint32_t excToken = 0;
    if(!LC32_JS_CALL(LC32JSOpValueCreateJSONString,
            LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value), LC32_JS_U32(indent),
            LC32_JS_PTR(inlineBuf), LC32_JS_U32(LC32JavaScriptCoreInlineStringChars),
            LC32_JS_PTR(&out), LC32_JS_PTR(exception ? &excToken : NULL))) {
        if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
        return NULL;
    }
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return LC32JSMaterializeStringOut(&out, inlineBuf);
}

bool JSValueToBoolean(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return false;
    return LC32_JS_CALL(LC32JSOpValueToBoolean,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value)) != 0;
}

double JSValueToNumber(JSContextRef ctx, JSValueRef value,
                       JSValueRef *exception) {
    if(!ctx || !value) return 0.0;
    double result = 0.0;
    uint32_t excToken = 0;
    (void)LC32_JS_CALL(LC32JSOpValueToNumber,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value),
        LC32_JS_PTR(&result), LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return result;
}

JSStringRef JSValueToStringCopy(JSContextRef ctx, JSValueRef value,
                                JSValueRef *exception) {
    if(!ctx || !value) return NULL;
    JSChar inlineBuf[LC32JavaScriptCoreInlineStringChars];
    LC32JSStringOut out = {};
    uint32_t excToken = 0;
    if(!LC32_JS_CALL(LC32JSOpValueToStringCopy,
            LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value),
            LC32_JS_PTR(inlineBuf), LC32_JS_U32(LC32JavaScriptCoreInlineStringChars),
            LC32_JS_PTR(&out), LC32_JS_PTR(exception ? &excToken : NULL))) {
        if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
        return NULL;
    }
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return LC32JSMaterializeStringOut(&out, inlineBuf);
}

JSObjectRef JSValueToObject(JSContextRef ctx, JSValueRef value,
                            JSValueRef *exception) {
    if(!ctx || !value) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpValueToObject,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

void JSValueProtect(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return;
    (void)LC32_JS_CALL(LC32JSOpValueProtect,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value));
}

void JSValueUnprotect(JSContextRef ctx, JSValueRef value) {
    if(!ctx || !value) return;
    (void)LC32_JS_CALL(LC32JSOpValueUnprotect,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(value));
}

#pragma mark - Objects & Properties

static uint32_t *LC32JSPackValueTokens(size_t count, const JSValueRef values[],
                                       uint32_t *stackBuf, size_t stackCap,
                                       bool *didAlloc) {
    *didAlloc = false;
    if(!count) return NULL;
    if(!values || count > LC32JavaScriptCoreMaxArguments) return NULL;
    uint32_t *tokens = stackBuf;
    if(count > stackCap) {
        tokens = (uint32_t *)malloc(count * sizeof(uint32_t));
        if(!tokens) return NULL;
        *didAlloc = true;
    }
    for(size_t i = 0; i < count; i++) {
        tokens[i] = (uint32_t)(uintptr_t)values[i];
    }
    return tokens;
}

JSObjectRef JSObjectMake(JSContextRef ctx, JSClassRef jsClass, void *data) {
    if(!ctx) return NULL;
    return (JSObjectRef)(uintptr_t)LC32_JS_CALL(LC32JSOpObjectMake,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(jsClass), LC32_JS_PTR(data));
}

JSObjectRef JSObjectMakeFunctionWithCallback(
        JSContextRef ctx, JSStringRef name,
        JSObjectCallAsFunctionCallback callAsFunction) {
    if(!ctx) return NULL;
    LC32JSStringIn nameIn;
    LC32JSPackStringIn(name, &nameIn);
    return (JSObjectRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjectMakeFunctionWithCallback,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&nameIn), LC32_JS_PTR(callAsFunction));
}

JSObjectRef JSObjectMakeConstructor(
        JSContextRef ctx, JSClassRef jsClass,
        JSObjectCallAsConstructorCallback callAsConstructor) {
    if(!ctx) return NULL;
    return (JSObjectRef)(uintptr_t)LC32_JS_CALL(LC32JSOpObjectMakeConstructor,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(jsClass),
        LC32_JS_PTR(callAsConstructor));
}

JSObjectRef JSObjectMakeArray(JSContextRef ctx, size_t argumentCount,
                              const JSValueRef arguments[],
                              JSValueRef *exception) {
    if(!ctx) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectMakeArray,
        LC32_JS_TOKEN(ctx), LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSObjectRef JSObjectMakeDate(JSContextRef ctx, size_t argumentCount,
                             const JSValueRef arguments[],
                             JSValueRef *exception) {
    if(!ctx) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectMakeDate,
        LC32_JS_TOKEN(ctx), LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSObjectRef JSObjectMakeError(JSContextRef ctx, size_t argumentCount,
                              const JSValueRef arguments[],
                              JSValueRef *exception) {
    if(!ctx) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectMakeError,
        LC32_JS_TOKEN(ctx), LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSObjectRef JSObjectMakeRegExp(JSContextRef ctx, size_t argumentCount,
                               const JSValueRef arguments[],
                               JSValueRef *exception) {
    if(!ctx) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectMakeRegExp,
        LC32_JS_TOKEN(ctx), LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSObjectRef JSObjectMakeFunction(JSContextRef ctx, JSStringRef name,
                                 unsigned parameterCount,
                                 const JSStringRef parameterNames[],
                                 JSStringRef body, JSStringRef sourceURL,
                                 int startingLineNumber,
                                 JSValueRef *exception) {
    if(!ctx || !body) return NULL;
    if(parameterCount && !parameterNames) return NULL;
    if(parameterCount > LC32JavaScriptCoreMaxArguments) return NULL;

    LC32JSStringIn nameIn, bodyIn, sourceURLIn;
    LC32JSPackStringIn(name, &nameIn);
    LC32JSPackStringIn(body, &bodyIn);
    LC32JSPackStringIn(sourceURL, &sourceURLIn);

    LC32JSStringIn stackParams[16];
    LC32JSStringIn *paramsIn = NULL;
    bool didAlloc = false;
    if(parameterCount) {
        if(parameterCount <= 16) {
            paramsIn = stackParams;
        } else {
            paramsIn = (LC32JSStringIn *)malloc(
                parameterCount * sizeof(LC32JSStringIn));
            if(!paramsIn) return NULL;
            didAlloc = true;
        }
        for(unsigned i = 0; i < parameterCount; i++) {
            LC32JSPackStringIn(parameterNames[i], &paramsIn[i]);
        }
    }

    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectMakeFunction,
        LC32_JS_TOKEN(ctx), LC32_JS_PTR(&nameIn),
        LC32_JS_U32(parameterCount), LC32_JS_PTR(paramsIn),
        LC32_JS_PTR(&bodyIn), LC32_JS_PTR(&sourceURLIn),
        LC32_JS_I32(startingLineNumber),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(paramsIn);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSValueRef JSObjectGetPrototype(JSContextRef ctx, JSObjectRef object) {
    if(!ctx || !object) return NULL;
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjectGetPrototype, LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object));
}

void JSObjectSetPrototype(JSContextRef ctx, JSObjectRef object,
                          JSValueRef value) {
    if(!ctx || !object) return;
    (void)LC32_JS_CALL(LC32JSOpObjectSetPrototype,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_TOKEN(value));
}

bool JSObjectHasProperty(JSContextRef ctx, JSObjectRef object,
                         JSStringRef propertyName) {
    if(!ctx || !object || !propertyName) return false;
    LC32JSStringIn propIn;
    LC32JSPackStringIn(propertyName, &propIn);
    return LC32_JS_CALL(LC32JSOpObjectHasProperty,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object),
        LC32_JS_PTR(&propIn)) != 0;
}

JSValueRef JSObjectGetProperty(JSContextRef ctx, JSObjectRef object,
                               JSStringRef propertyName,
                               JSValueRef *exception) {
    if(!ctx || !object || !propertyName) return NULL;
    LC32JSStringIn propIn;
    LC32JSPackStringIn(propertyName, &propIn);
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectGetProperty,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_PTR(&propIn),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSValueRef)(uintptr_t)result;
}

void JSObjectSetProperty(JSContextRef ctx, JSObjectRef object,
                         JSStringRef propertyName, JSValueRef value,
                         JSPropertyAttributes attributes,
                         JSValueRef *exception) {
    if(!ctx || !object || !propertyName) return;
    LC32JSStringIn propIn;
    LC32JSPackStringIn(propertyName, &propIn);
    uint32_t excToken = 0;
    (void)LC32_JS_CALL(LC32JSOpObjectSetProperty,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_PTR(&propIn),
        LC32_JS_TOKEN(value), LC32_JS_U32(attributes),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
}

bool JSObjectDeleteProperty(JSContextRef ctx, JSObjectRef object,
                            JSStringRef propertyName, JSValueRef *exception) {
    if(!ctx || !object || !propertyName) return false;
    LC32JSStringIn propIn;
    LC32JSPackStringIn(propertyName, &propIn);
    uint32_t excToken = 0;
    const uint32_t ok = LC32_JS_CALL(LC32JSOpObjectDeleteProperty,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_PTR(&propIn),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return ok != 0;
}

JSValueRef JSObjectGetPropertyAtIndex(JSContextRef ctx, JSObjectRef object,
                                      unsigned propertyIndex,
                                      JSValueRef *exception) {
    if(!ctx || !object) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectGetPropertyAtIndex,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_U32(propertyIndex),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSValueRef)(uintptr_t)result;
}

void JSObjectSetPropertyAtIndex(JSContextRef ctx, JSObjectRef object,
                                unsigned propertyIndex, JSValueRef value,
                                JSValueRef *exception) {
    if(!ctx || !object) return;
    uint32_t excToken = 0;
    (void)LC32_JS_CALL(LC32JSOpObjectSetPropertyAtIndex,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_U32(propertyIndex),
        LC32_JS_TOKEN(value), LC32_JS_PTR(exception ? &excToken : NULL));
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
}

void *JSObjectGetPrivate(JSObjectRef object) {
    if(!object) return NULL;
    const uint32_t token = (uint32_t)(uintptr_t)object;
    void *finalizeData = NULL;
    if(LC32JSLookupFinalizePrivate(token, &finalizeData)) {
        return finalizeData;
    }
    return (void *)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjectGetPrivate, LC32_JS_U32(token));
}

bool JSObjectSetPrivate(JSObjectRef object, void *data) {
    if(!object) return false;
    return LC32_JS_CALL(LC32JSOpObjectSetPrivate,
        LC32_JS_TOKEN(object), LC32_JS_PTR(data)) != 0;
}

bool JSObjectIsFunction(JSContextRef ctx, JSObjectRef object) {
    if(!ctx || !object) return false;
    return LC32_JS_CALL(LC32JSOpObjectIsFunction,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object)) != 0;
}

JSValueRef JSObjectCallAsFunction(JSContextRef ctx, JSObjectRef object,
                                  JSObjectRef thisObject, size_t argumentCount,
                                  const JSValueRef arguments[],
                                  JSValueRef *exception) {
    if(!ctx || !object) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectCallAsFunction,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object), LC32_JS_TOKEN(thisObject),
        LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSValueRef)(uintptr_t)result;
}

bool JSObjectIsConstructor(JSContextRef ctx, JSObjectRef object) {
    if(!ctx || !object) return false;
    return LC32_JS_CALL(LC32JSOpObjectIsConstructor,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object)) != 0;
}

JSObjectRef JSObjectCallAsConstructor(JSContextRef ctx, JSObjectRef object,
                                      size_t argumentCount,
                                      const JSValueRef arguments[],
                                      JSValueRef *exception) {
    if(!ctx || !object) return NULL;
    if(argumentCount && !arguments) return NULL;
    uint32_t stackBuf[16];
    bool didAlloc = false;
    uint32_t *tokens = LC32JSPackValueTokens(
        argumentCount, arguments, stackBuf, 16, &didAlloc);
    if(argumentCount && !tokens) return NULL;
    uint32_t excToken = 0;
    const uint32_t result = LC32_JS_CALL(LC32JSOpObjectCallAsConstructor,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object),
        LC32_JS_U32(argumentCount), LC32_JS_PTR(tokens),
        LC32_JS_PTR(exception ? &excToken : NULL));
    if(didAlloc) free(tokens);
    if(exception && excToken) *exception = (JSValueRef)(uintptr_t)excToken;
    return (JSObjectRef)(uintptr_t)result;
}

JSPropertyNameArrayRef JSObjectCopyPropertyNames(JSContextRef ctx,
                                                 JSObjectRef object) {
    if(!ctx || !object) return NULL;
    return (JSPropertyNameArrayRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjectCopyPropertyNames,
        LC32_JS_TOKEN(ctx), LC32_JS_TOKEN(object));
}

JSPropertyNameArrayRef JSPropertyNameArrayRetain(JSPropertyNameArrayRef array) {
    if(!array) return NULL;
    return (JSPropertyNameArrayRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpPropertyNameArrayRetain, LC32_JS_TOKEN(array));
}

void JSPropertyNameArrayRelease(JSPropertyNameArrayRef array) {
    if(!array) return;
    const uint32_t token = (uint32_t)(uintptr_t)array;
    const uint32_t destroyed = LC32_JS_CALL(
        LC32JSOpPropertyNameArrayRelease, LC32_JS_U32(token));
    if(destroyed) {
        LC32JSNameArrayCacheDrop(token);
    }
}

size_t JSPropertyNameArrayGetCount(JSPropertyNameArrayRef array) {
    if(!array) return 0;
    return (size_t)LC32_JS_CALL(
        LC32JSOpPropertyNameArrayGetCount, LC32_JS_TOKEN(array));
}

JSStringRef JSPropertyNameArrayGetNameAtIndex(JSPropertyNameArrayRef array,
                                              size_t index) {
    if(!array) return NULL;
    return LC32JSNameArrayLookupOrFetch((uint32_t)(uintptr_t)array, index);
}

void JSPropertyNameAccumulatorAddName(
        JSPropertyNameAccumulatorRef accumulator, JSStringRef propertyName) {
    if(!accumulator || !propertyName) return;
    LC32JSStringIn propIn;
    LC32JSPackStringIn(propertyName, &propIn);
    (void)LC32_JS_CALL(LC32JSOpPropertyNameAccumulatorAddName,
        LC32_JS_TOKEN(accumulator), LC32_JS_PTR(&propIn));
}

#pragma mark - Custom Classes

JSClassRef JSClassCreate(const JSClassDefinition *definition) {
    if(!definition) {
        definition = &kJSClassDefinitionEmpty;
    }

    uint32_t staticValueCount = 0;
    LC32JSStaticValueBridge *staticValues = NULL;
    if(definition->staticValues) {
        while(definition->staticValues[staticValueCount].name &&
              staticValueCount < LC32JavaScriptCoreMaxClassMembers) {
            staticValueCount++;
        }
        if(staticValueCount) {
            staticValues = (LC32JSStaticValueBridge *)calloc(
                staticValueCount, sizeof(*staticValues));
            if(!staticValues) return NULL;
            for(uint32_t i = 0; i < staticValueCount; i++) {
                const JSStaticValue *src = &definition->staticValues[i];
                staticValues[i].nameGuestPtr = (uint32_t)(uintptr_t)src->name;
                staticValues[i].getPropertyGuestPtr =
                    (uint32_t)(uintptr_t)src->getProperty;
                staticValues[i].setPropertyGuestPtr =
                    (uint32_t)(uintptr_t)src->setProperty;
                staticValues[i].attributes = (uint32_t)src->attributes;
            }
        }
    }

    uint32_t staticFunctionCount = 0;
    LC32JSStaticFunctionBridge *staticFunctions = NULL;
    if(definition->staticFunctions) {
        while(definition->staticFunctions[staticFunctionCount].name &&
              staticFunctionCount < LC32JavaScriptCoreMaxClassMembers) {
            staticFunctionCount++;
        }
        if(staticFunctionCount) {
            staticFunctions = (LC32JSStaticFunctionBridge *)calloc(
                staticFunctionCount, sizeof(*staticFunctions));
            if(!staticFunctions) {
                free(staticValues);
                return NULL;
            }
            for(uint32_t i = 0; i < staticFunctionCount; i++) {
                const JSStaticFunction *src = &definition->staticFunctions[i];
                staticFunctions[i].nameGuestPtr = (uint32_t)(uintptr_t)src->name;
                staticFunctions[i].callAsFunctionGuestPtr =
                    (uint32_t)(uintptr_t)src->callAsFunction;
                staticFunctions[i].attributes = (uint32_t)src->attributes;
                staticFunctions[i].reserved = 0;
            }
        }
    }

    LC32JSClassDefinitionBridge bridge = {
        .version = (uint32_t)definition->version,
        .attributes = (uint32_t)definition->attributes,
        .classNameGuestPtr = (uint32_t)(uintptr_t)definition->className,
        .parentClassToken = (uint32_t)(uintptr_t)definition->parentClass,
        .staticValuesGuestPtr = (uint32_t)(uintptr_t)staticValues,
        .staticValueCount = staticValueCount,
        .staticFunctionsGuestPtr = (uint32_t)(uintptr_t)staticFunctions,
        .staticFunctionCount = staticFunctionCount,
        .initializeGuestPtr = (uint32_t)(uintptr_t)definition->initialize,
        .finalizeGuestPtr = (uint32_t)(uintptr_t)definition->finalize,
        .hasPropertyGuestPtr = (uint32_t)(uintptr_t)definition->hasProperty,
        .getPropertyGuestPtr = (uint32_t)(uintptr_t)definition->getProperty,
        .setPropertyGuestPtr = (uint32_t)(uintptr_t)definition->setProperty,
        .deletePropertyGuestPtr = (uint32_t)(uintptr_t)definition->deleteProperty,
        .getPropertyNamesGuestPtr =
            (uint32_t)(uintptr_t)definition->getPropertyNames,
        .callAsFunctionGuestPtr = (uint32_t)(uintptr_t)definition->callAsFunction,
        .callAsConstructorGuestPtr =
            (uint32_t)(uintptr_t)definition->callAsConstructor,
        .hasInstanceGuestPtr = (uint32_t)(uintptr_t)definition->hasInstance,
        .convertToTypeGuestPtr = (uint32_t)(uintptr_t)definition->convertToType,
        .reserved = 0,
    };

    const uint32_t result = LC32_JS_CALL(
        LC32JSOpClassCreate, LC32_JS_PTR(&bridge));
    free(staticValues);
    free(staticFunctions);
    return (JSClassRef)(uintptr_t)result;
}

JSClassRef JSClassRetain(JSClassRef jsClass) {
    if(!jsClass) return NULL;
    return (JSClassRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpClassRetain, LC32_JS_TOKEN(jsClass));
}

void JSClassRelease(JSClassRef jsClass) {
    if(!jsClass) return;
    (void)LC32_JS_CALL(LC32JSOpClassRelease, LC32_JS_TOKEN(jsClass));
}

#pragma mark - Objective-C Interop

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wobjc-protocol-method-implementation"

@implementation JSContext (LC32JavaScriptCoreBridge)

- (JSGlobalContextRef)JSGlobalContextRef {
    return (JSGlobalContextRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjCContextGetGlobalContextRef, self.host_self);
}

@end

@implementation JSValue (LC32JavaScriptCoreBridge)

- (JSValueRef)JSValueRef {
    return (JSValueRef)(uintptr_t)LC32_JS_CALL(
        LC32JSOpObjCValueGetValueRef, self.host_self);
}

+ (JSValue *)valueWithJSValueRef:(JSValueRef)value
                       inContext:(JSContext *)context {
    if(!context) return nil;
    const uint32_t guestPtr = LC32_JS_CALL(
        LC32JSOpObjCValueWithValueRefInContext,
        LC32_JS_TOKEN(value), context.host_self);
    return guestPtr
        ? LC32ReturnBorrowedGuestObject((JSValue *)(uintptr_t)guestPtr)
        : nil;
}

@end

#pragma clang diagnostic pop
