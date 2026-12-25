#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <xpc/xpc.h>

extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *sp);
extern void *os_transaction_create(const char *description);
extern char *os_transaction_copy_description(void *transaction);
struct lc32_os_version {
    unsigned int major;
    unsigned int minor;
    unsigned int patch;
};
extern int os_system_version_get_current_version(struct lc32_os_version *ver);

static int check(int condition, const char *message) {
    if (!condition) {
        fprintf(stderr, "FAIL: %s\n", message);
        return 0;
    }
    return 1;
}

int main(void) {
    int passed = 1;

    @autoreleasepool {
        /* 1. Bool singletons */
        xpc_object_t t = xpc_bool_create(true);
        xpc_object_t f = xpc_bool_create(false);
        passed &= check(t == XPC_BOOL_TRUE, "xpc_bool_create(true) == XPC_BOOL_TRUE");
        passed &= check(f == XPC_BOOL_FALSE, "xpc_bool_create(false) == XPC_BOOL_FALSE");
        passed &= check(xpc_bool_get_value(t) == true, "xpc_bool_get_value(true)");
        passed &= check(xpc_bool_get_value(f) == false, "xpc_bool_get_value(false)");
        xpc_release(t);
        xpc_release(f);
        passed &= check(xpc_bool_get_value(XPC_BOOL_TRUE) == true, "global bool survives release");

        /* 2. Primitives and dictionary/array round-trip */
        xpc_object_t dict = xpc_dictionary_create(NULL, NULL, 0);
        passed &= check(dict != NULL, "xpc_dictionary_create");
        passed &= check(xpc_get_type(dict) == XPC_TYPE_DICTIONARY, "dict type");
        xpc_dictionary_set_int64(dict, "answer", 42);
        xpc_dictionary_set_uint64(dict, "magic", UINT64_C(0x123456789abcdef0));
        xpc_dictionary_set_bool(dict, "ok", true);
        xpc_dictionary_set_string(dict, "greeting", "hello");
        passed &= check(xpc_dictionary_get_int64(dict, "answer") == 42, "dict int64");
        passed &= check(xpc_dictionary_get_uint64(dict, "magic") == UINT64_C(0x123456789abcdef0), "dict uint64");
        passed &= check(xpc_dictionary_get_bool(dict, "ok") == true, "dict bool");
        passed &= check(strcmp(xpc_dictionary_get_string(dict, "greeting"), "hello") == 0, "dict string");
        passed &= check(xpc_dictionary_get_count(dict) == 4, "dict count == 4");

        xpc_object_t arr = xpc_array_create(NULL, 0);
        xpc_array_append_value(arr, xpc_int64_create(7));
        xpc_array_append_value(arr, xpc_string_create("item"));
        passed &= check(xpc_array_get_count(arr) == 2, "array count == 2");
        passed &= check(xpc_array_get_int64(arr, 0) == 7, "array[0] == 7");
        passed &= check(strcmp(xpc_array_get_string(arr, 1), "item") == 0, "array[1] == item");

        char *desc = xpc_copy_description(dict);
        passed &= check(desc != NULL && strlen(desc) > 0, "xpc_copy_description non-empty");
        free(desc);

        /* 3. ObjC isa / class / method forwarding */
        Class xpcBase = objc_getClass("OS_xpc_object");
        Class xpcDict = objc_getClass("OS_xpc_dictionary");
        passed &= check(xpcBase != Nil && xpcDict != Nil, "OS_xpc_object/OS_xpc_dictionary classes exist");
        id objcDict = (id)dict;
        passed &= check([objcDict isKindOfClass:xpcBase], "dict isKindOfClass:OS_xpc_object");
        passed &= check([objcDict isKindOfClass:xpcDict], "dict isKindOfClass:OS_xpc_dictionary");
        passed &= check([objcDict isEqual:objcDict], "dict isEqual:self");
        passed &= check([objcDict description] != nil, "dict ObjC description non-nil");

        xpc_release(arr);
        xpc_release(dict);

        /* 4. Global errors */
        passed &= check(xpc_get_type(XPC_ERROR_CONNECTION_INVALID) == XPC_TYPE_ERROR, "invalid error type");
        passed &= check(xpc_dictionary_get_string(XPC_ERROR_CONNECTION_INVALID, XPC_ERROR_KEY_DESCRIPTION) != NULL,
                        "invalid error description");
        xpc_release(XPC_ERROR_CONNECTION_INVALID);
        passed &= check(xpc_get_type(XPC_ERROR_CONNECTION_INVALID) == XPC_TYPE_ERROR,
                        "global error survives release");

        /* 5. bootstrap_*, os_transaction_*, os_system_version */
        mach_port_t sp = 123;
        kern_return_t kr = bootstrap_look_up(MACH_PORT_NULL, "com.example.missing", &sp);
        passed &= check(kr == 1102 && sp == MACH_PORT_NULL, "bootstrap_look_up returns BOOTSTRAP_UNKNOWN_SERVICE (1102)");

        id tx = (id)os_transaction_create("smoke-tx");
        passed &= check(tx != nil, "os_transaction_create non-nil");
        passed &= check([tx isKindOfClass:objc_getClass("OS_os_transaction")],
                        "tx isKindOfClass:OS_os_transaction");
        char *txDesc = os_transaction_copy_description(tx);
        passed &= check(txDesc != NULL && strcmp(txDesc, "smoke-tx") == 0,
                        "os_transaction_copy_description matches");
        free(txDesc);
        [tx release];

        struct lc32_os_version ver = {0, 0, 0};
        passed &= check(os_system_version_get_current_version(&ver) == 0 &&
                        ver.major == 10 && ver.minor == 3 && ver.patch == 3,
                        "os_system_version_get_current_version == 10.3.3");
    }

    if (passed) {
        puts("PASS: guest libxpc smoke test");
    }
    return passed ? 0 : 1;
}
