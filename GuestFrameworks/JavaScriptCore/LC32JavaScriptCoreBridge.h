#ifndef LC32_JAVASCRIPTCORE_BRIDGE_H
#define LC32_JAVASCRIPTCORE_BRIDGE_H

#include <stdint.h>

enum {
    LC32JavaScriptCoreABIVersion = 1,
    LC32JavaScriptCoreMaxSlots = 16,
    LC32JavaScriptCoreInlineStringChars = 256,
    LC32JavaScriptCoreMaxStringChars = 16 * 1024 * 1024,
    LC32JavaScriptCoreMaxArguments = 65536,
    LC32JavaScriptCoreMaxClassMembers = 4096,
    LC32JavaScriptCoreMaxCStringBytes = 4096,
};

typedef struct {
    uint32_t version;
    uint32_t slotCount;
    uint64_t slots[LC32JavaScriptCoreMaxSlots];
} LC32JavaScriptCoreCall;

typedef struct {
    uint32_t hasString;
    uint32_t length;
    uint32_t charsGuestPtr;
    uint32_t reserved;
} LC32JSStringIn;

typedef struct {
    uint32_t hasString;
    uint32_t length;
    uint32_t transferToken;
    uint32_t wroteInline;
} LC32JSStringOut;

typedef struct {
    uint32_t nameGuestPtr;
    uint32_t getPropertyGuestPtr;
    uint32_t setPropertyGuestPtr;
    uint32_t attributes;
} LC32JSStaticValueBridge;

typedef struct {
    uint32_t nameGuestPtr;
    uint32_t callAsFunctionGuestPtr;
    uint32_t attributes;
    uint32_t reserved;
} LC32JSStaticFunctionBridge;

typedef struct {
    uint32_t version;
    uint32_t attributes;
    uint32_t classNameGuestPtr;
    uint32_t parentClassToken;
    uint32_t staticValuesGuestPtr;
    uint32_t staticValueCount;
    uint32_t staticFunctionsGuestPtr;
    uint32_t staticFunctionCount;
    uint32_t initializeGuestPtr;
    uint32_t finalizeGuestPtr;
    uint32_t hasPropertyGuestPtr;
    uint32_t getPropertyGuestPtr;
    uint32_t setPropertyGuestPtr;
    uint32_t deletePropertyGuestPtr;
    uint32_t getPropertyNamesGuestPtr;
    uint32_t callAsFunctionGuestPtr;
    uint32_t callAsConstructorGuestPtr;
    uint32_t hasInstanceGuestPtr;
    uint32_t convertToTypeGuestPtr;
    uint32_t reserved;
} LC32JSClassDefinitionBridge;

typedef struct {
    uint32_t finalizeTrampoline;
    uint32_t createString;
    uint32_t releaseString;
    uint32_t mallocFn;
    uint32_t freeFn;
} LC32JSGuestHelpersBridge;

typedef enum : uint32_t {
    /* Internal bridge helpers */
    LC32JSOpRegisterGuestHelpers = 1,
    LC32JSOpTakeStringBuffer = 2,
    LC32JSOpDiscardStringBuffer = 3,

    /* Context & Script */
    LC32JSOpContextGroupCreate = 10,
    LC32JSOpContextGroupRetain = 11,
    LC32JSOpContextGroupRelease = 12,
    LC32JSOpGlobalContextCreate = 13,
    LC32JSOpGlobalContextCreateInGroup = 14,
    LC32JSOpGlobalContextRetain = 15,
    LC32JSOpGlobalContextRelease = 16,
    LC32JSOpContextGetGlobalObject = 17,
    LC32JSOpContextGetGroup = 18,
    LC32JSOpGlobalContextCopyName = 19,
    LC32JSOpGlobalContextSetName = 20,
    LC32JSOpEvaluateScript = 21,
    LC32JSOpCheckScriptSyntax = 22,
    LC32JSOpGarbageCollect = 23,

    /* Values */
    LC32JSOpValueGetType = 30,
    LC32JSOpValueIsUndefined = 31,
    LC32JSOpValueIsNull = 32,
    LC32JSOpValueIsBoolean = 33,
    LC32JSOpValueIsNumber = 34,
    LC32JSOpValueIsString = 35,
    LC32JSOpValueIsObject = 36,
    LC32JSOpValueIsObjectOfClass = 37,
    LC32JSOpValueIsEqual = 38,
    LC32JSOpValueIsStrictEqual = 39,
    LC32JSOpValueIsInstanceOfConstructor = 40,
    LC32JSOpValueMakeUndefined = 41,
    LC32JSOpValueMakeNull = 42,
    LC32JSOpValueMakeBoolean = 43,
    LC32JSOpValueMakeNumber = 44,
    LC32JSOpValueMakeString = 45,
    LC32JSOpValueMakeFromJSONString = 46,
    LC32JSOpValueCreateJSONString = 47,
    LC32JSOpValueToBoolean = 48,
    LC32JSOpValueToNumber = 49,
    LC32JSOpValueToStringCopy = 50,
    LC32JSOpValueToObject = 51,
    LC32JSOpValueProtect = 52,
    LC32JSOpValueUnprotect = 53,

    /* Objects & Properties */
    LC32JSOpObjectMake = 60,
    LC32JSOpObjectMakeFunctionWithCallback = 61,
    LC32JSOpObjectMakeConstructor = 62,
    LC32JSOpObjectMakeArray = 63,
    LC32JSOpObjectMakeDate = 64,
    LC32JSOpObjectMakeError = 65,
    LC32JSOpObjectMakeRegExp = 66,
    LC32JSOpObjectMakeFunction = 67,
    LC32JSOpObjectGetPrototype = 68,
    LC32JSOpObjectSetPrototype = 69,
    LC32JSOpObjectHasProperty = 70,
    LC32JSOpObjectGetProperty = 71,
    LC32JSOpObjectSetProperty = 72,
    LC32JSOpObjectDeleteProperty = 73,
    LC32JSOpObjectGetPropertyAtIndex = 74,
    LC32JSOpObjectSetPropertyAtIndex = 75,
    LC32JSOpObjectGetPrivate = 76,
    LC32JSOpObjectSetPrivate = 77,
    LC32JSOpObjectIsFunction = 78,
    LC32JSOpObjectCallAsFunction = 79,
    LC32JSOpObjectIsConstructor = 80,
    LC32JSOpObjectCallAsConstructor = 81,
    LC32JSOpObjectCopyPropertyNames = 82,
    LC32JSOpPropertyNameArrayRetain = 83,
    LC32JSOpPropertyNameArrayRelease = 84,
    LC32JSOpPropertyNameArrayGetCount = 85,
    LC32JSOpPropertyNameArrayGetNameAtIndex = 86,
    LC32JSOpPropertyNameAccumulatorAddName = 87,

    /* Custom Classes */
    LC32JSOpClassCreate = 90,
    LC32JSOpClassRetain = 91,
    LC32JSOpClassRelease = 92,

    /* ObjC Interop */
    LC32JSOpObjCContextGetGlobalContextRef = 100,
    LC32JSOpObjCValueGetValueRef = 101,
    LC32JSOpObjCValueWithValueRefInContext = 102,
} LC32JavaScriptCoreOpcode;

#endif
