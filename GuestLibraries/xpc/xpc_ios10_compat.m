/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * iOS 10.3 armv7s compatibility layer for NextBSD libxpc inside LiveExec32.
 *
 * IMPORTANT: libxpc.dylib sits below CoreFoundation/Foundation in dyld's load
 * order and links ONLY against sibling libsystem/*.tbd libraries plus
 * -Wl,-upward-lobjc. Do NOT import Foundation/CoreFoundation or use @"..."
 * string literals in this file.
 */

#import <objc/NSObject.h>
#import <objc/message.h>
#import <objc/runtime.h>

#include <dispatch/dispatch.h>
#include <errno.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <uuid/uuid.h>

#include "xpc_internal.h"
#include <xpc/launchd.h>

/* Implemented by the staging patch in xpc_globals.c. */
extern void _LC32XpcPatchGlobals(void);

/* Direct Mach-O class symbol references avoid objc_msgSend during early init. */
extern char lc32_cls_OS_xpc_object __asm__("_OBJC_CLASS_$_OS_xpc_object");
extern char lc32_cls_OS_xpc_dictionary __asm__("_OBJC_CLASS_$_OS_xpc_dictionary");
extern char lc32_cls_OS_xpc_array __asm__("_OBJC_CLASS_$_OS_xpc_array");
extern char lc32_cls_OS_xpc_bool __asm__("_OBJC_CLASS_$_OS_xpc_bool");
extern char lc32_cls_OS_xpc_connection __asm__("_OBJC_CLASS_$_OS_xpc_connection");
extern char lc32_cls_OS_xpc_endpoint __asm__("_OBJC_CLASS_$_OS_xpc_endpoint");
extern char lc32_cls_OS_xpc_null __asm__("_OBJC_CLASS_$_OS_xpc_null");
extern char lc32_cls_OS_xpc_int64 __asm__("_OBJC_CLASS_$_OS_xpc_int64");
extern char lc32_cls_OS_xpc_uint64 __asm__("_OBJC_CLASS_$_OS_xpc_uint64");
extern char lc32_cls_OS_xpc_date __asm__("_OBJC_CLASS_$_OS_xpc_date");
extern char lc32_cls_OS_xpc_data __asm__("_OBJC_CLASS_$_OS_xpc_data");
extern char lc32_cls_OS_xpc_string __asm__("_OBJC_CLASS_$_OS_xpc_string");
extern char lc32_cls_OS_xpc_uuid __asm__("_OBJC_CLASS_$_OS_xpc_uuid");
extern char lc32_cls_OS_xpc_fd __asm__("_OBJC_CLASS_$_OS_xpc_fd");
extern char lc32_cls_OS_xpc_shmem __asm__("_OBJC_CLASS_$_OS_xpc_shmem");
extern char lc32_cls_OS_xpc_error __asm__("_OBJC_CLASS_$_OS_xpc_error");
extern char lc32_cls_OS_xpc_double __asm__("_OBJC_CLASS_$_OS_xpc_double");

__attribute__((visibility("default")))
void *_LC32XpcClassForType(uint8_t type) {
    switch (type) {
    case _XPC_TYPE_DICTIONARY: return &lc32_cls_OS_xpc_dictionary;
    case _XPC_TYPE_ARRAY:      return &lc32_cls_OS_xpc_array;
    case _XPC_TYPE_BOOL:       return &lc32_cls_OS_xpc_bool;
    case _XPC_TYPE_CONNECTION: return &lc32_cls_OS_xpc_connection;
    case _XPC_TYPE_ENDPOINT:   return &lc32_cls_OS_xpc_endpoint;
    case _XPC_TYPE_NULL:       return &lc32_cls_OS_xpc_null;
    case _XPC_TYPE_INT64:      return &lc32_cls_OS_xpc_int64;
    case _XPC_TYPE_UINT64:     return &lc32_cls_OS_xpc_uint64;
    case _XPC_TYPE_DATE:       return &lc32_cls_OS_xpc_date;
    case _XPC_TYPE_DATA:       return &lc32_cls_OS_xpc_data;
    case _XPC_TYPE_STRING:     return &lc32_cls_OS_xpc_string;
    case _XPC_TYPE_UUID:       return &lc32_cls_OS_xpc_uuid;
    case _XPC_TYPE_FD:         return &lc32_cls_OS_xpc_fd;
    case _XPC_TYPE_SHMEM:      return &lc32_cls_OS_xpc_shmem;
    case _XPC_TYPE_ERROR:      return &lc32_cls_OS_xpc_error;
    case _XPC_TYPE_DOUBLE:     return &lc32_cls_OS_xpc_double;
    default:                   return &lc32_cls_OS_xpc_object;
    }
}

extern id _objc_rootAutorelease(id object);

/*
 * OS_xpc_object MUST declare zero ivars so NSObject's isa slot at offset 0
 * aligns cleanly with struct xpc_object's void *isa field.
 */
__attribute__((visibility("default")))
@interface OS_xpc_object : NSObject
@end

@implementation OS_xpc_object

+ (void)load {
    _LC32XpcPatchGlobals();
}

- (instancetype)retain {
    return (id)xpc_retain(self);
}

- (oneway void)release {
    xpc_release(self);
}

- (instancetype)autorelease {
    return _objc_rootAutorelease(self);
}

- (NSUInteger)retainCount {
    struct xpc_object *xo = (struct xpc_object *)self;
    if (xo->xo_flags & _XPC_GLOBAL)
        return (NSUInteger)UINTPTR_MAX;
    return (NSUInteger)xo->xo_refcnt;
}

- (BOOL)retainWeakReference {
    struct xpc_object *xo = (struct xpc_object *)self;
    return (xo->xo_flags & _XPC_GLOBAL) ? YES : NO;
}

- (void)dealloc {
    /*
     * xpc_release() calls xpc_object_destroy() directly; never forward to
     * [super dealloc] because struct xpc_object is allocated with malloc().
     */
    xpc_object_destroy((struct xpc_object *)self);
    /* Suppress -Wobjc-missing-super-calls */
    if (0) {
        [super dealloc];
    }
}

- (BOOL)isEqual:(id)object {
    if (!object)
        return NO;
    return xpc_equal(self, object) ? YES : NO;
}

- (NSUInteger)hash {
    return (NSUInteger)xpc_hash(self);
}

- (id)description {
    char *desc = xpc_copy_description(self);
    if (!desc)
        return nil;
    Class strCls = objc_getClass("NSString");
    id result = nil;
    if (strCls) {
        SEL sel = sel_registerName("stringWithUTF8String:");
        result = ((id (*)(id, SEL, const char *))objc_msgSend)(strCls, sel, desc);
    }
    free(desc);
    return result;
}

- (id)debugDescription {
    return [self description];
}

@end

#define LC32_DEFINE_XPC_CLASS(name, supername) \
    __attribute__((visibility("default"))) \
    @interface name : supername \
    @end \
    @implementation name \
    @end

LC32_DEFINE_XPC_CLASS(OS_xpc_null,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_bool,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_int64,            OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_uint64,           OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_double,           OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_date,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_data,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_string,           OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_uuid,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_fd,               OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_shmem,            OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_array,            OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_dictionary,       OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_error,            OS_xpc_dictionary)
LC32_DEFINE_XPC_CLASS(OS_xpc_connection,       OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_endpoint,         OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_activity,         OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_bundle,           OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_mach_recv,        OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_mach_send,        OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_pipe,             OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_pointer,          OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_serializer,       OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_service,          OS_xpc_object)
LC32_DEFINE_XPC_CLASS(OS_xpc_service_instance, OS_xpc_object)

__attribute__((visibility("default")))
@interface OS_os_transaction : NSObject {
@public
    char *_name;
}
@end

@implementation OS_os_transaction

- (void)dealloc {
    free(_name);
    _name = NULL;
    [super dealloc];
}

- (id)description {
    Class strCls = objc_getClass("NSString");
    if (!strCls || !_name)
        return nil;
    SEL sel = sel_registerName("stringWithUTF8String:");
    return ((id (*)(id, SEL, const char *))objc_msgSend)(strCls, sel, _name);
}

@end

/* =========================================================================
 * Library initializer and fork hooks
 * ========================================================================= */

__attribute__((visibility("default")))
void _libxpc_initializer(void) {
    _LC32XpcPatchGlobals();
}

__attribute__((visibility("default")))
void libxpc_initializer(void) {
    _libxpc_initializer();
}

__attribute__((visibility("default")))
void xpc_atfork_prepare(void) {}

__attribute__((visibility("default")))
void xpc_atfork_parent(void) {}

__attribute__((visibility("default")))
void xpc_atfork_child(void) {}

/* =========================================================================
 * Missing _xpc_type_* tokens and XPC_ACTIVITY_* constants for iOS 10.3
 * ========================================================================= */

struct _xpc_type_s {
    /* Type tokens are compared by address; empty C structs can alias. */
    char identity;
};

#define LC32_XPC_TYPE_TOKEN(name) \
    __attribute__((visibility("default"))) \
    const struct _xpc_type_s name = { 0 }

LC32_XPC_TYPE_TOKEN(_xpc_type_activity);
LC32_XPC_TYPE_TOKEN(_xpc_type_bundle);
LC32_XPC_TYPE_TOKEN(_xpc_type_file_transfer);
LC32_XPC_TYPE_TOKEN(_xpc_type_mach_recv);
LC32_XPC_TYPE_TOKEN(_xpc_type_mach_send);
LC32_XPC_TYPE_TOKEN(_xpc_type_pipe);
LC32_XPC_TYPE_TOKEN(_xpc_type_pointer);
LC32_XPC_TYPE_TOKEN(_xpc_type_serializer);
LC32_XPC_TYPE_TOKEN(_xpc_type_service);
LC32_XPC_TYPE_TOKEN(_xpc_type_service_instance);

__attribute__((visibility("default")))
const char *const _xpc_event_key_stream_name = "XPCStreamName";

#define LC32_ACTIVITY_KEY(sym, val) \
    __attribute__((visibility("default"))) \
    const char *sym = val

LC32_ACTIVITY_KEY(XPC_ACTIVITY_COMMUNICATES_WITH_PAIRED_DEVICE, "CommunicatesWithPairedDevice");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_CPU_INTENSIVE, "CPUIntensive");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_DISK_INTENSIVE, "DiskIntensive");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_DUET_ATTRIBUTE_COST, "DuetAttributeCost");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_DUET_ATTRIBUTE_NAME, "DuetAttributeName");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_DUET_ATTRIBUTE_VALUE, "DuetAttributeValue");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_DUET_RELATED_APPLICATIONS, "DuetRelatedApplications");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_EXPECTED_DURATION, "ExpectedDuration");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_MAY_REBOOT_DEVICE, "MayRebootDevice");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_MEMORY_INTENSIVE, "MemoryIntensive");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_POST_INSTALL, "PostInstall");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_POWER_NAP, "PowerNap");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_PREVENT_DEVICE_SLEEP, "PreventDeviceSleep");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRE_INEXPENSIVE_NETWORK_CONNECTIVITY, "RequireInexpensiveNetworkConnectivity");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRE_NETWORK_CONNECTIVITY, "RequireNetworkConnectivity");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRE_SIGNIFICANT_USER_INACTIVITY, "RequireSignificantUserInactivity");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRES_CLASS_A, "RequiresClassA");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRES_CLASS_B, "RequiresClassB");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_REQUIRES_CLASS_C, "RequiresClassC");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_SEQUENCE_NUMBER, "SequenceNumber");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_SHOULD_WAKE_DEVICE, "ShouldWakeDevice");
LC32_ACTIVITY_KEY(XPC_ACTIVITY_USES_DUET_POWER_BUDGETING, "UsesDuetPowerBudgeting");

/* =========================================================================
 * bootstrap_* stubs (no launchd daemon inside guest)
 * ========================================================================= */

#define LC32_BOOTSTRAP_SUCCESS          0
#define LC32_BOOTSTRAP_UNKNOWN_SERVICE  1102

#ifdef LC32_DEFINE_BOOTSTRAP_PORT
__attribute__((visibility("default")))
mach_port_t bootstrap_port = MACH_PORT_NULL;
#endif

__attribute__((visibility("default")))
void bootstrap_init(void) {}

__attribute__((visibility("default")))
kern_return_t bootstrap_check_in(mach_port_t bp, const char *service_name, mach_port_t *sp) {
    (void)bp; (void)service_name;
    if (sp) *sp = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_check_in2(mach_port_t bp, const char *service_name, mach_port_t *sp, uint64_t flags) {
    (void)flags;
    return bootstrap_check_in(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_check_in3(mach_port_t bp, const char *service_name, mach_port_t *sp, uuid_t instance_id, uint64_t flags) {
    (void)instance_id; (void)flags;
    return bootstrap_check_in(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *sp) {
    (void)bp; (void)service_name;
    if (sp) *sp = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_look_up2(mach_port_t bp, const char *service_name, mach_port_t *sp, pid_t target_pid, uint64_t flags) {
    (void)target_pid; (void)flags;
    return bootstrap_look_up(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_look_up3(mach_port_t bp, const char *service_name, mach_port_t *sp, pid_t target_pid, const uuid_t instance_id, uint64_t flags) {
    (void)target_pid; (void)instance_id; (void)flags;
    return bootstrap_look_up(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_look_up_per_user(mach_port_t bp, const char *service_name, uid_t target_user, mach_port_t *sp) {
    (void)target_user;
    return bootstrap_look_up(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_create_service(mach_port_t bp, const char *service_name, mach_port_t *sp) {
    (void)bp; (void)service_name;
    if (sp) *sp = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_create_server(mach_port_t bp, char *server_cmd, uid_t server_uid, boolean_t on_demand, mach_port_t *server_port) {
    (void)bp; (void)server_cmd; (void)server_uid; (void)on_demand;
    if (server_port) *server_port = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_register(mach_port_t bp, const char *service_name, mach_port_t sp) {
    (void)bp; (void)service_name; (void)sp;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_register2(mach_port_t bp, const char *service_name, mach_port_t sp, uint64_t flags) {
    (void)flags;
    return bootstrap_register(bp, service_name, sp);
}

__attribute__((visibility("default")))
kern_return_t bootstrap_status(mach_port_t bp, const char *service_name, boolean_t *active) {
    (void)bp; (void)service_name;
    if (active) *active = 0;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_info(mach_port_t bp, void *service_names, unsigned int *service_names_cnt, void *server_names, unsigned int *server_names_cnt, void *service_active, unsigned int *service_active_cnt) {
    (void)bp; (void)service_names; (void)server_names; (void)service_active;
    if (service_names_cnt) *service_names_cnt = 0;
    if (server_names_cnt) *server_names_cnt = 0;
    if (service_active_cnt) *service_active_cnt = 0;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_subset(mach_port_t bp, mach_port_t requestor_port, mach_port_t *subset_port) {
    (void)bp; (void)requestor_port;
    if (subset_port) *subset_port = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_parent(mach_port_t bp, mach_port_t *parent_port) {
    (void)bp;
    if (parent_port) *parent_port = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_get_root(mach_port_t bp, mach_port_t *root_port) {
    (void)bp;
    if (root_port) *root_port = MACH_PORT_NULL;
    return LC32_BOOTSTRAP_UNKNOWN_SERVICE;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_unprivileged(mach_port_t bp, mach_port_t *unpriv_port) {
    if (unpriv_port) *unpriv_port = bp;
    return LC32_BOOTSTRAP_SUCCESS;
}

__attribute__((visibility("default")))
const char *bootstrap_strerror(kern_return_t r) {
    switch (r) {
    case LC32_BOOTSTRAP_SUCCESS:         return "Success";
    case LC32_BOOTSTRAP_UNKNOWN_SERVICE: return "Unknown service name";
    default:                             return "Bootstrap error";
    }
}

/* =========================================================================
 * os_transaction_*
 * ========================================================================= */

__attribute__((visibility("default")))
void *os_transaction_create(const char *description) {
    OS_os_transaction *tx = class_createInstance([OS_os_transaction class], 0);
    if (!tx)
        return NULL;
    tx->_name = description ? strdup(description) : strdup("unnamed");
    return tx;
}

__attribute__((visibility("default")))
char *os_transaction_copy_description(void *transaction) {
    OS_os_transaction *tx = (OS_os_transaction *)transaction;
    if (!tx || !tx->_name)
        return NULL;
    return strdup(tx->_name);
}

__attribute__((visibility("default")))
void os_transaction_needs_more_time(void *transaction) {
    (void)transaction;
}

__attribute__((visibility("default")))
const char *_os_transaction_get_name(void *transaction) {
    OS_os_transaction *tx = (OS_os_transaction *)transaction;
    return (tx && tx->_name) ? tx->_name : NULL;
}

/* =========================================================================
 * xpc_pipe_* (supplementing xpc_misc.c)
 * ========================================================================= */

__attribute__((visibility("default")))
xpc_object_t xpc_pipe_create(const char *name, uint64_t flags) {
    (void)name; (void)flags;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_pipe_create_from_port(mach_port_t port, uint64_t flags) {
    (void)port; (void)flags;
    return NULL;
}

__attribute__((visibility("default")))
int xpc_pipe_routine(xpc_object_t pipe, xpc_object_t message, xpc_object_t *reply) {
    (void)pipe; (void)message;
    if (reply) *reply = NULL;
    return EPIPE;
}

__attribute__((visibility("default")))
int xpc_pipe_routine_with_flags(xpc_object_t pipe, xpc_object_t message, xpc_object_t *reply, uint64_t flags) {
    (void)flags;
    return xpc_pipe_routine(pipe, message, reply);
}

__attribute__((visibility("default")))
int xpc_pipe_routine_forward(xpc_object_t pipe, xpc_object_t message) {
    (void)pipe; (void)message;
    return EPIPE;
}

__attribute__((visibility("default")))
int xpc_pipe_routine_async(xpc_object_t pipe, xpc_object_t message, mach_port_t local_reply_port) {
    (void)pipe; (void)message; (void)local_reply_port;
    return EPIPE;
}

__attribute__((visibility("default")))
int xpc_pipe_simpleroutine(xpc_object_t pipe, xpc_object_t message) {
    (void)pipe; (void)message;
    return EPIPE;
}

__attribute__((visibility("default")))
void xpc_pipe_invalidate(xpc_object_t pipe) {
    (void)pipe;
}

__attribute__((visibility("default")))
int xpc_pipe_interface_routine(xpc_object_t pipe, uint64_t routine, xpc_object_t message, xpc_object_t *reply, uint64_t flags) {
    (void)pipe; (void)routine; (void)message; (void)flags;
    if (reply) *reply = NULL;
    return EPIPE;
}

__attribute__((visibility("default")))
int _xpc_pipe_interface_routine(xpc_object_t pipe, uint64_t routine, xpc_object_t message, xpc_object_t *reply, uint64_t flags) {
    return xpc_pipe_interface_routine(pipe, routine, message, reply, flags);
}

/* =========================================================================
 * xpc_activity_*
 * ========================================================================= */

__attribute__((visibility("default")))
void xpc_activity_register(const char *identifier, xpc_object_t criteria, xpc_activity_handler_t handler) {
    (void)identifier; (void)criteria; (void)handler;
}

__attribute__((visibility("default")))
void xpc_activity_unregister(const char *identifier) {
    (void)identifier;
}

__attribute__((visibility("default")))
xpc_object_t xpc_activity_copy_criteria(xpc_activity_t activity) {
    (void)activity;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_activity_set_criteria(xpc_activity_t activity, xpc_object_t criteria) {
    (void)activity; (void)criteria;
}

__attribute__((visibility("default")))
xpc_activity_state_t xpc_activity_get_state(xpc_activity_t activity) {
    (void)activity;
    return XPC_ACTIVITY_STATE_WAIT;
}

__attribute__((visibility("default")))
bool xpc_activity_set_state(xpc_activity_t activity, xpc_activity_state_t state) {
    (void)activity; (void)state;
    return false;
}

__attribute__((visibility("default")))
bool xpc_activity_should_defer(xpc_activity_t activity) {
    (void)activity;
    return false;
}

__attribute__((visibility("default")))
double xpc_activity_get_percentage(xpc_activity_t activity) {
    (void)activity;
    return 0.0;
}

__attribute__((visibility("default")))
void xpc_activity_set_completion_status(xpc_activity_t activity, int64_t status) {
    (void)activity; (void)status;
}

__attribute__((visibility("default")))
void xpc_activity_debug(const char *identifier, int command) {
    (void)identifier; (void)command;
}

__attribute__((visibility("default")))
xpc_object_t xpc_activity_list(void) {
    return xpc_array_create(NULL, 0);
}

__attribute__((visibility("default")))
void _xpc_activity_set_criteria(xpc_activity_t activity, xpc_object_t criteria) {
    xpc_activity_set_criteria(activity, criteria);
}

__attribute__((visibility("default")))
void _xpc_activity_dispatch(void *ctx) {
    (void)ctx;
}

/* =========================================================================
 * xpc_transaction_* (supplementing xpc_connection.c)
 * ========================================================================= */

__attribute__((visibility("default")))
void xpc_transaction_exit_clean(void) {}

__attribute__((visibility("default")))
void xpc_transaction_try_exit(int status) {
    (void)status;
}

__attribute__((visibility("default")))
void xpc_transaction_interrupt_clean_exit(void) {}

__attribute__((visibility("default")))
void xpc_transactions_enable(void) {}

__attribute__((visibility("default")))
void _xpc_transactions_enable(void) {}

__attribute__((visibility("default")))
void _xpc_transaction_begin(void) {
    xpc_transaction_begin();
}

__attribute__((visibility("default")))
void _xpc_transaction_end(void) {
    xpc_transaction_end();
}

/* =========================================================================
 * Event streams, runtime, plist/format, entitlements,misc helpers
 * ========================================================================= */

__attribute__((visibility("default")))
void xpc_set_event_stream_handler(const char *stream, dispatch_queue_t targetq, xpc_handler_t handler) {
    (void)stream; (void)targetq; (void)handler;
}

__attribute__((visibility("default")))
void xpc_set_event(const char *stream, const char *name, xpc_object_t descriptor) {
    (void)stream; (void)name; (void)descriptor;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_event(const char *stream, const char *name) {
    (void)stream; (void)name;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_track_activity(void) {}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_bootstrap(void) {
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_entitlement_for_self(const char *key) {
    (void)key;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_entitlements_for_self(void) {
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_code_signing_identity_for_token(audit_token_t token) {
    (void)token;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_create_from_plist(const void *data, size_t size) {
    (void)data; (void)size;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_create_with_format(const char *format, ...) {
    (void)format;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_create_with_format_and_arguments(const char *format, va_list ap) {
    (void)format; (void)ap;
    return NULL;
}

const char *xpc_debugger_api_misuse_info(void) {
    return NULL;
}

__attribute__((visibility("default")))
const char *xpc_exit_reason_get_label(void) {
    return NULL;
}

__attribute__((visibility("default")))
const char *_xpc_exit_reason_get_label(void) {
    return NULL;
}

__attribute__((visibility("default")))
bool _xpc_runtime_is_app_sandboxed(void) {
    return false;
}

__attribute__((visibility("default")))
xpc_object_t _xpc_runtime_get_entitlements_data(void) {
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t _xpc_runtime_get_self_entitlement(const char *key) {
    (void)key;
    return NULL;
}

__attribute__((visibility("default")))
void _xpc_runtime_set_domain(const char *domain) {
    (void)domain;
}

__attribute__((visibility("default")))
void _xpc_runtime_debug(const char *msg) {
    (void)msg;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy_domain(void) {
    return NULL;
}

__attribute__((visibility("default")))
void xpc_generate_audit_token(audit_token_t *token) {
    if (token)
        memset(token, 0, sizeof(*token));
}

__attribute__((visibility("default")))
const char *xpc_get_instance(xpc_connection_t connection) {
    (void)connection;
    return NULL;
}

__attribute__((visibility("default")))
int xpc_test_symbols_exported(void) {
    return 0;
}

__attribute__((visibility("default")))
bool xpc_is_testing(void) {
    return false;
}

__attribute__((visibility("default")))
xpc_object_t xpc_copy(xpc_object_t object) {
    return object ? xpc_retain(object) : NULL;
}

__attribute__((visibility("default")))
char *xpc_copy_clean_description(xpc_object_t object) {
    return xpc_copy_description(object);
}

__attribute__((visibility("default")))
char *xpc_dictionary_copy_basic_description(xpc_object_t dict) {
    return xpc_copy_description(dict);
}

__attribute__((visibility("default")))
xpc_object_t xpc_string_create_no_copy(const char *string) {
    return string ? xpc_string_create(string) : NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_shmem_create(void *region, size_t length) {
    (void)region; (void)length;
    return NULL;
}

__attribute__((visibility("default")))
size_t xpc_shmem_map(xpc_object_t xshmem, void **region) {
    (void)xshmem;
    if (region) *region = NULL;
    return 0;
}

__attribute__((visibility("default")))
void xpc_add_bundle(const char *path, int flags) {
    (void)path; (void)flags;
}

__attribute__((visibility("default")))
xpc_object_t xpc_bundle_create_main(void) {
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_bundle_create(const char *path, int flags) {
    (void)path; (void)flags;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_bundle_get_info_dictionary(xpc_object_t bundle) {
    (void)bundle;
    return NULL;
}

__attribute__((visibility("default")))
const char *xpc_bundle_get_executable_path(xpc_object_t bundle) {
    (void)bundle;
    return NULL;
}

__attribute__((visibility("default")))
const char *xpc_bundle_get_path(xpc_object_t bundle) {
    (void)bundle;
    return NULL;
}

__attribute__((visibility("default")))
int xpc_bundle_get_error(xpc_object_t bundle) {
    (void)bundle;
    return ENOENT;
}

__attribute__((visibility("default")))
void xpc_bundle_resolve(xpc_object_t bundle, dispatch_queue_t q, void (^handler)(int)) {
    (void)bundle; (void)q;
    if (handler) handler(ENOENT);
}

__attribute__((visibility("default")))
void xpc_bundle_populate(xpc_object_t bundle, xpc_object_t dict, xpc_object_t overlay) {
    (void)bundle; (void)dict; (void)overlay;
}

__attribute__((visibility("default")))
xpc_object_t xpc_coalition_copy_info(uint64_t cid) {
    (void)cid;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_coalition_history_pipe_async(uint64_t cid, xpc_object_t msg, dispatch_queue_t q, xpc_handler_t handler) {
    (void)cid; (void)msg; (void)q; (void)handler;
}

__attribute__((visibility("default")))
bool xpc_user_sessions_enabled(void) {
    return false;
}

__attribute__((visibility("default")))
uid_t xpc_user_sessions_get_foreground_uid(void) {
    return 501;
}

/* =========================================================================
 * xpc_connection_* / xpc_dictionary_* / xpc_array_* iOS 10.3 helpers
 * ========================================================================= */

__attribute__((visibility("default")))
void xpc_connection_activate(xpc_connection_t connection) {
    if (connection)
        xpc_connection_resume(connection);
}

__attribute__((visibility("default")))
void xpc_connection_set_bootstrap(xpc_connection_t connection, xpc_object_t bootstrap) {
    (void)connection; (void)bootstrap;
}

__attribute__((visibility("default")))
void xpc_connection_set_legacy(xpc_connection_t connection) {
    (void)connection;
}

__attribute__((visibility("default")))
void xpc_connection_set_privileged(xpc_connection_t connection) {
    (void)connection;
}

__attribute__((visibility("default")))
void xpc_connection_set_instance(xpc_connection_t connection, const uuid_t instance) {
    (void)connection; (void)instance;
}

__attribute__((visibility("default")))
void xpc_connection_set_oneshot_instance(xpc_connection_t connection, const uuid_t instance) {
    (void)connection; (void)instance;
}

__attribute__((visibility("default")))
void xpc_connection_enable_termination_imminent_event(xpc_connection_t connection) {
    (void)connection;
}

__attribute__((visibility("default")))
void xpc_connection_enable_simpleroutine(xpc_connection_t connection) {
    (void)connection;
}

__attribute__((visibility("default")))
void xpc_connection_get_audit_token(xpc_connection_t connection, audit_token_t *token) {
    (void)connection;
    if (token)
        memset(token, 0, sizeof(*token));
}

__attribute__((visibility("default")))
int xpc_connection_get_bs_type(xpc_connection_t connection) {
    (void)connection;
    return 0;
}

__attribute__((visibility("default")))
xpc_object_t xpc_connection_copy_entitlement_value(xpc_connection_t connection, const char *entitlement) {
    (void)connection; (void)entitlement;
    return NULL;
}

__attribute__((visibility("default")))
char *xpc_connection_copy_invalidation_reason(xpc_connection_t connection) {
    (void)connection;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_connection_send_notification(xpc_connection_t connection, xpc_object_t message) {
    if (connection && message)
        xpc_connection_send_message(connection, message);
}

__attribute__((visibility("default")))
void xpc_connection_kill(xpc_connection_t connection, int signal) {
    (void)connection; (void)signal;
}

__attribute__((visibility("default")))
xpc_endpoint_t xpc_connection_get_endpoint(xpc_connection_t connection) {
    (void)connection;
    return NULL;
}

__attribute__((visibility("default")))
bool xpc_connection_is_extension(xpc_connection_t connection) {
    (void)connection;
    return false;
}

__attribute__((visibility("default")))
void xpc_connection_set_non_launching(xpc_connection_t connection) {
    (void)connection;
}

__attribute__((visibility("default")))
void xpc_connection_set_target_uid(xpc_connection_t connection, uid_t uid) {
    (void)connection; (void)uid;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_double(xpc_object_t xdict, const char *key, double value) {
    xpc_object_t v = xpc_double_create(value);
    if (v) {
        xpc_dictionary_set_value(xdict, key, v);
        xpc_release(v);
    }
}

__attribute__((visibility("default")))
double xpc_dictionary_get_double(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_DOUBLE) ? xpc_double_get_value(v) : 0.0;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_date(xpc_object_t xdict, const char *key, int64_t value) {
    xpc_object_t v = xpc_date_create(value);
    if (v) {
        xpc_dictionary_set_value(xdict, key, v);
        xpc_release(v);
    }
}

__attribute__((visibility("default")))
int64_t xpc_dictionary_get_date(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_DATE) ? xpc_date_get_value(v) : 0;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_uuid(xpc_object_t xdict, const char *key, const uuid_t uuid) {
    xpc_object_t v = xpc_uuid_create(uuid);
    if (v) {
        xpc_dictionary_set_value(xdict, key, v);
        xpc_release(v);
    }
}

__attribute__((visibility("default")))
const uint8_t *xpc_dictionary_get_uuid(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_UUID) ? xpc_uuid_get_bytes(v) : NULL;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_fd(xpc_object_t xdict, const char *key, int fd) {
    xpc_object_t v = xpc_fd_create(fd);
    if (v) {
        xpc_dictionary_set_value(xdict, key, v);
        xpc_release(v);
    }
}

__attribute__((visibility("default")))
int xpc_dictionary_dup_fd(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_FD) ? xpc_fd_dup(v) : -1;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_connection(xpc_object_t xdict, const char *key, xpc_connection_t connection) {
    if (connection)
        xpc_dictionary_set_value(xdict, key, connection);
}

__attribute__((visibility("default")))
xpc_connection_t xpc_dictionary_create_connection(xpc_object_t xdict, const char *key) {
    (void)xdict; (void)key;
    return NULL;
}

__attribute__((visibility("default")))
mach_port_t xpc_dictionary_copy_mach_recv(xpc_object_t xdict, const char *key) {
    (void)xdict; (void)key;
    return MACH_PORT_NULL;
}

__attribute__((visibility("default")))
mach_port_t xpc_dictionary_extract_mach_recv(xpc_object_t xdict, const char *key) {
    (void)xdict; (void)key;
    return MACH_PORT_NULL;
}

__attribute__((visibility("default")))
xpc_connection_t xpc_dictionary_get_remote_connection(xpc_object_t xdict) {
    (void)xdict;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_dictionary_get_dictionary(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_DICTIONARY) ? v : NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_dictionary_get_array(xpc_object_t xdict, const char *key) {
    xpc_object_t v = xpc_dictionary_get_value(xdict, key);
    return (v && xpc_get_type(v) == XPC_TYPE_ARRAY) ? v : NULL;
}

__attribute__((visibility("default")))
int xpc_dictionary_send_reply(xpc_object_t reply) {
    (void)reply;
    return EPIPE;
}

__attribute__((visibility("default")))
bool xpc_dictionary_expects_reply(xpc_object_t xdict) {
    (void)xdict;
    return false;
}

__attribute__((visibility("default")))
xpc_connection_t xpc_array_create_connection(xpc_object_t xarray, size_t index) {
    (void)xarray; (void)index;
    return NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_array_get_dictionary(xpc_object_t xarray, size_t index) {
    xpc_object_t v = xpc_array_get_value(xarray, index);
    return (v && xpc_get_type(v) == XPC_TYPE_DICTIONARY) ? v : NULL;
}

__attribute__((visibility("default")))
xpc_object_t xpc_array_get_array(xpc_object_t xarray, size_t index) {
    xpc_object_t v = xpc_array_get_value(xarray, index);
    return (v && xpc_get_type(v) == XPC_TYPE_ARRAY) ? v : NULL;
}

/* =========================================================================
 * launch_* stubs (no launchd daemon inside guest)
 * ========================================================================= */

__attribute__((visibility("default")))
launch_data_t launch_data_alloc(launch_data_type_t type) {
    (void)type;
    return NULL;
}

__attribute__((visibility("default")))
void launch_data_free(launch_data_t data) {
    (void)data;
}

__attribute__((visibility("default")))
launch_data_type_t launch_data_get_type(const launch_data_t data) {
    (void)data;
    return LAUNCH_DATA_ERRNO;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_string(const char *val) {
    (void)val;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_opaque(const void *bytes, size_t sz) {
    (void)bytes; (void)sz;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_integer(long long val) {
    (void)val;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_bool(bool val) {
    (void)val;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_real(double val) {
    (void)val;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_fd(int fd) {
    (void)fd;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_machport(mach_port_t val) {
    (void)val;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_data_new_errno(int e) {
    (void)e;
    return NULL;
}

__attribute__((visibility("default")))
const char *launch_data_get_string(const launch_data_t data) {
    (void)data;
    return NULL;
}

__attribute__((visibility("default")))
void *launch_data_get_opaque(const launch_data_t data) {
    (void)data;
    return NULL;
}

__attribute__((visibility("default")))
size_t launch_data_get_opaque_size(const launch_data_t data) {
    (void)data;
    return 0;
}

__attribute__((visibility("default")))
long long launch_data_get_integer(const launch_data_t data) {
    (void)data;
    return 0;
}

__attribute__((visibility("default")))
bool launch_data_get_bool(const launch_data_t data) {
    (void)data;
    return false;
}

__attribute__((visibility("default")))
double launch_data_get_real(const launch_data_t data) {
    (void)data;
    return 0.0;
}

__attribute__((visibility("default")))
int launch_data_get_fd(const launch_data_t data) {
    (void)data;
    return -1;
}

__attribute__((visibility("default")))
mach_port_t launch_data_get_machport(const launch_data_t data) {
    (void)data;
    return MACH_PORT_NULL;
}

__attribute__((visibility("default")))
int launch_data_get_errno(const launch_data_t data) {
    (void)data;
    return ENOSYS;
}

__attribute__((visibility("default")))
bool launch_data_dict_insert(launch_data_t dict, const launch_data_t what, const char *key) {
    (void)dict; (void)what; (void)key;
    return false;
}

__attribute__((visibility("default")))
launch_data_t launch_data_dict_lookup(const launch_data_t dict, const char *key) {
    (void)dict; (void)key;
    return NULL;
}

__attribute__((visibility("default")))
bool launch_data_dict_remove(launch_data_t dict, const char *key) {
    (void)dict; (void)key;
    return false;
}

__attribute__((visibility("default")))
void launch_data_dict_iterate(const launch_data_t dict, void (*cb)(const launch_data_t, const char *, void *), void *ctx) {
    (void)dict; (void)cb; (void)ctx;
}

__attribute__((visibility("default")))
size_t launch_data_dict_get_count(const launch_data_t dict) {
    (void)dict;
    return 0;
}

__attribute__((visibility("default")))
bool launch_data_array_set_index(launch_data_t where, const launch_data_t what, size_t ind) {
    (void)where; (void)what; (void)ind;
    return false;
}

__attribute__((visibility("default")))
launch_data_t launch_data_array_get_index(const launch_data_t where, size_t ind) {
    (void)where; (void)ind;
    return NULL;
}

__attribute__((visibility("default")))
size_t launch_data_array_get_count(const launch_data_t where) {
    (void)where;
    return 0;
}

__attribute__((visibility("default")))
launch_data_t launch_data_copy(const launch_data_t data) {
    (void)data;
    return NULL;
}

__attribute__((visibility("default")))
launch_data_t launch_msg(const launch_data_t msg) {
    (void)msg;
    return NULL;
}

__attribute__((visibility("default")))
int launch_activate_socket(const char *name, int **fds, size_t *cnt) {
    (void)name;
    if (fds) *fds = NULL;
    if (cnt) *cnt = 0;
    return ESRCH;
}

__attribute__((visibility("default")))
int launch_get_fd(void) {
    return -1;
}

__attribute__((visibility("default")))
int launch_socket_service_check_in(void) {
    return ESRCH;
}

__attribute__((visibility("default")))
const char *launch_extension_property_path(void) {
    return NULL;
}

__attribute__((visibility("default")))
const char *launch_extension_property_host_pid(void) {
    return NULL;
}

__attribute__((visibility("default")))
int launch_add_external_service(int fd, const char *path) {
    (void)fd; (void)path;
    return ENOSYS;
}

__attribute__((visibility("default")))
void _launch_data_set_errno(launch_data_t data, int e) {
    (void)data; (void)e;
}

/* =========================================================================
 * vproc_* / _vproc_* / _vprocmgr_* (vproc_transaction_{begin,end} in stubs.c)
 * ========================================================================= */

__attribute__((visibility("default")))
void *vproc_swap_integer(vproc_t vp, int oper, int64_t *inval, int64_t *outval) {
    (void)vp; (void)oper; (void)inval;
    if (outval) *outval = 0;
    return NULL;
}

__attribute__((visibility("default")))
void *vproc_swap_string(vproc_t vp, int oper, const char *inval, char **outval) {
    (void)vp; (void)oper; (void)inval;
    if (outval) *outval = NULL;
    return NULL;
}

__attribute__((visibility("default")))
void *vproc_swap_complex(vproc_t vp, int oper, launch_data_t inval, launch_data_t *outval) {
    (void)vp; (void)oper; (void)inval;
    if (outval) *outval = NULL;
    return NULL;
}

__attribute__((visibility("default")))
void *vproc_standby_begin(vproc_t vp) {
    (void)vp;
    return NULL;
}

__attribute__((visibility("default")))
void vproc_standby_end(vproc_t vp, void *handle) {
    (void)vp; (void)handle;
}

__attribute__((visibility("default")))
int _vproc_get_last_exit_status(int *status) {
    if (status) *status = 0;
    return 0;
}

__attribute__((visibility("default")))
mach_port_t _vproc_grab_subset(mach_port_t bp) {
    (void)bp;
    return MACH_PORT_NULL;
}

__attribute__((visibility("default")))
void *_vproc_kickstart_by_label(const char *label, pid_t *out_pid, mach_port_t *out_port_name, mach_port_t *out_obsrvr_port, int flags) {
    (void)label; (void)flags;
    if (out_pid) *out_pid = -1;
    if (out_port_name) *out_port_name = MACH_PORT_NULL;
    if (out_obsrvr_port) *out_obsrvr_port = MACH_PORT_NULL;
    return NULL;
}

__attribute__((visibility("default")))
void _vproc_log(int pri, const char *msg, ...) {
    (void)pri; (void)msg;
}

__attribute__((visibility("default")))
void _vproc_log_error(int pri, const char *msg, ...) {
    (void)pri; (void)msg;
}

__attribute__((visibility("default")))
void _vproc_log_legacy(int pri, const char *msg, ...) {
    (void)pri; (void)msg;
}

__attribute__((visibility("default")))
bool _vproc_pid_is_managed(pid_t p) {
    (void)p;
    return false;
}

__attribute__((visibility("default")))
void _vproc_post_fork_ping(void) {}

__attribute__((visibility("default")))
void *_vproc_send_signal_by_label(const char *label, int sig) {
    (void)label; (void)sig;
    return NULL;
}

__attribute__((visibility("default")))
void _vproc_set_global_on_demand(bool val) {
    (void)val;
}

__attribute__((visibility("default")))
size_t _vproc_standby_count(void) {
    return 0;
}

__attribute__((visibility("default")))
size_t _vproc_standby_timeout(void) {
    return 0;
}

__attribute__((visibility("default")))
vproc_transaction_t _vproc_transaction_begin(vproc_t vp) {
    return vproc_transaction_begin(vp);
}

__attribute__((visibility("default")))
void _vproc_transaction_end(vproc_t vp, vproc_transaction_t txn) {
    vproc_transaction_end(vp, txn);
}

__attribute__((visibility("default")))
size_t _vproc_transaction_count(void) {
    return 0;
}

__attribute__((visibility("default")))
int _vproc_transaction_count_for_pid(pid_t p, int32_t *count, bool *is_managed) {
    (void)p;
    if (count) *count = 0;
    if (is_managed) *is_managed = false;
    return 0;
}

__attribute__((visibility("default")))
void _vproc_transaction_set_clean_callback(dispatch_queue_t q, dispatch_block_t callback) {
    (void)q; (void)callback;
}

__attribute__((visibility("default")))
void _vproc_transaction_try_exit(int status) {
    (void)status;
}

__attribute__((visibility("default")))
void _vproc_transactions_enable(void) {}

__attribute__((visibility("default")))
bool _vproc_transactions_enabled(void) {
    return false;
}

__attribute__((visibility("default")))
void *_vprocmgr_detach_from_console(int flags) {
    (void)flags;
    return NULL;
}

__attribute__((visibility("default")))
int _vprocmgr_getsocket(char *buf) {
    if (buf) buf[0] = '\0';
    return -1;
}

__attribute__((visibility("default")))
void _vprocmgr_init(const char *session_type) {
    (void)session_type;
}

__attribute__((visibility("default")))
void *_vprocmgr_log_drain(vproc_t vp, pthread_mutex_t *mutex, void *out) {
    (void)vp; (void)mutex; (void)out;
    return NULL;
}

__attribute__((visibility("default")))
void *_vprocmgr_log_forward(mach_port_t mp, void *msgs, size_t nmsgs) {
    (void)mp; (void)msgs; (void)nmsgs;
    return NULL;
}

__attribute__((visibility("default")))
void *_vprocmgr_move_subset_to_user(uid_t target_user, const char *session_type, uint64_t flags) {
    (void)target_user; (void)session_type; (void)flags;
    return NULL;
}

__attribute__((visibility("default")))
void *_vprocmgr_switch_to_session(const char *target_session, int flags) {
    (void)target_session; (void)flags;
    return NULL;
}

/* =========================================================================
 * os_system_version_get_current_version
 * ========================================================================= */

struct lc32_os_system_version {
    unsigned int major;
    unsigned int minor;
    unsigned int patch;
};

__attribute__((visibility("default")))
int os_system_version_get_current_version(struct lc32_os_system_version *ver) {
    if (!ver)
        return -1;
    ver->major = 10;
    ver->minor = 3;
    ver->patch = 3;
    return 0;
}

/* =========================================================================
 * Legacy liblaunch / vproc / mpm / xpc_pointer stubs imported by libSystem
 * ========================================================================= */

__attribute__((visibility("default")))
pid_t _spawn_via_launchd(const char *label, const char *const *argv, const void *spawnd) {
    (void)label; (void)argv; (void)spawnd;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
void _vproc_logv(int pri, int err, const char *msg, va_list ap) {
    (void)pri; (void)err; (void)msg; (void)ap;
}

__attribute__((visibility("default")))
void *_vproc_standby_begin(vproc_t vp) {
    (void)vp;
    return NULL;
}

__attribute__((visibility("default")))
void _vproc_standby_end(vproc_t vp, void *handle) {
    (void)vp; (void)handle;
}

__attribute__((visibility("default")))
kern_return_t bootstrap_lookup_children(mach_port_t bp, void *children, void *names, void *types, mach_msg_type_number_t *ncnt) {
    (void)bp; (void)children; (void)names; (void)types;
    if (ncnt) *ncnt = 0;
    return KERN_FAILURE;
}

__attribute__((visibility("default")))
int create_and_switch_to_per_session_launchd(const char *login, unsigned int flags, ...) {
    (void)login; (void)flags;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
size_t launch_data_pack(launch_data_t d, void *where, size_t len, int *fd_where, size_t *fd_cnt) {
    (void)d; (void)where; (void)len; (void)fd_where;
    if (fd_cnt) *fd_cnt = 0;
    return 0;
}

__attribute__((visibility("default")))
bool launch_data_set_bool(launch_data_t ld, bool val) {
    (void)ld; (void)val;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_errno(launch_data_t ld, int e) {
    (void)ld; (void)e;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_fd(launch_data_t ld, int fd) {
    (void)ld; (void)fd;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_integer(launch_data_t ld, long long val) {
    (void)ld; (void)val;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_machport(launch_data_t ld, mach_port_t mp) {
    (void)ld; (void)mp;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_opaque(launch_data_t ld, const void *bytes, size_t sz) {
    (void)ld; (void)bytes; (void)sz;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_real(launch_data_t ld, double val) {
    (void)ld; (void)val;
    return false;
}

__attribute__((visibility("default")))
bool launch_data_set_string(launch_data_t ld, const char *val) {
    (void)ld; (void)val;
    return false;
}

__attribute__((visibility("default")))
launch_data_t launch_data_unpack(void *data, size_t data_size, int *fds, size_t fd_cnt, size_t *data_offset, size_t *fd_offset) {
    (void)data; (void)data_size; (void)fds; (void)fd_cnt; (void)data_offset; (void)fd_offset;
    return NULL;
}

__attribute__((visibility("default")))
pid_t launch_wait(mach_port_t port) {
    (void)port;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
int launchd_close(void *l, void (*closefunc)(int)) {
    (void)l; (void)closefunc;
    return -1;
}

__attribute__((visibility("default")))
void *launchd_fdopen(int fd, int msg_type) {
    (void)fd; (void)msg_type;
    return NULL;
}

__attribute__((visibility("default")))
int launchd_getfd(void *l) {
    (void)l;
    return -1;
}

__attribute__((visibility("default")))
int launchd_msg_recv(void *l, void (*c)(void *, void *), void *context) {
    (void)l; (void)c; (void)context;
    return -1;
}

__attribute__((visibility("default")))
int launchd_msg_send(void *l, void *d) {
    (void)l; (void)d;
    return -1;
}

__attribute__((visibility("default")))
int load_launchd_jobs_at_loginwindow_prompt(int flags, ...) {
    (void)flags;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
int mpm_uncork_fork(mach_port_t port) {
    (void)port;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
int mpm_wait(mach_port_t port, int *status) {
    (void)port;
    if (status) *status = 0;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
int reboot2(uint64_t flags) {
    (void)flags;
    errno = ENOSYS;
    return -1;
}

__attribute__((visibility("default")))
void vproc_release(vproc_t vp) {
    (void)vp;
}

__attribute__((visibility("default")))
vproc_t vproc_retain(vproc_t vp) {
    return vp;
}

__attribute__((visibility("default")))
vproc_t vprocmgr_lookup_vproc(const char *label) {
    (void)label;
    return NULL;
}

__attribute__((visibility("default")))
void *xpc_array_get_pointer(xpc_object_t xarray, size_t index) {
    (void)xarray; (void)index;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_array_set_pointer(xpc_object_t xarray, size_t index, void *value) {
    (void)xarray; (void)index; (void)value;
}

__attribute__((visibility("default")))
int64_t xpc_date_get_value_absolute(xpc_object_t xdate) {
    (void)xdate;
    return 0;
}

__attribute__((visibility("default")))
void *xpc_dictionary_get_pointer(xpc_object_t xdict, const char *key) {
    (void)xdict; (void)key;
    return NULL;
}

__attribute__((visibility("default")))
void xpc_dictionary_set_pointer(xpc_object_t xdict, const char *key, void *value) {
    (void)xdict; (void)key; (void)value;
}

__attribute__((visibility("default")))
void *xpc_pointer_get_value(xpc_object_t xptr) {
    (void)xptr;
    return NULL;
}
