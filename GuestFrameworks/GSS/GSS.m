#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Clean-room GSS.framework guest stub returning GSS_S_UNAVAILABLE /
 * GSS_S_FAILURE cleanly for legacy networking apps that link GSSAPI.
 */

typedef uint32_t OM_uint32;
typedef int gss_qop_t;
typedef int gss_cred_usage_t;

typedef struct gss_OID_desc_struct {
    OM_uint32 length;
    void *elements;
} gss_OID_desc, *gss_OID;

typedef struct gss_OID_set_desc_struct {
    size_t count;
    gss_OID elements;
} gss_OID_set_desc, *gss_OID_set;

typedef struct gss_buffer_desc_struct {
    size_t length;
    void *value;
} gss_buffer_desc, *gss_buffer_t;

typedef void *gss_name_t;
typedef void *gss_cred_id_t;
typedef void *gss_ctx_id_t;
typedef void *gss_channel_bindings_t;

#define GSS_S_COMPLETE    ((OM_uint32)0u)
#define GSS_S_FAILURE     ((OM_uint32)(13u << 16))
#define GSS_S_UNAVAILABLE ((OM_uint32)(16u << 16))

static const uint8_t kOidUserName[] =
    {0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x01};
static const uint8_t kOidMachineUidName[] =
    {0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x02};
static const uint8_t kOidStringUidName[] =
    {0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x03};
static const uint8_t kOidHostbasedService[] =
    {0x2a, 0x86, 0x48, 0x86, 0xf7, 0x12, 0x01, 0x02, 0x01, 0x04};
static const uint8_t kOidAnonymous[] =
    {0x2b, 0x06, 0x01, 0x05, 0x06, 0x03};
static const uint8_t kOidExportName[] =
    {0x2b, 0x06, 0x01, 0x05, 0x06, 0x04};

static gss_OID_desc kDescUserName =
    {sizeof(kOidUserName), (void *)kOidUserName};
static gss_OID_desc kDescMachineUidName =
    {sizeof(kOidMachineUidName), (void *)kOidMachineUidName};
static gss_OID_desc kDescStringUidName =
    {sizeof(kOidStringUidName), (void *)kOidStringUidName};
static gss_OID_desc kDescHostbasedService =
    {sizeof(kOidHostbasedService), (void *)kOidHostbasedService};
static gss_OID_desc kDescAnonymous =
    {sizeof(kOidAnonymous), (void *)kOidAnonymous};
static gss_OID_desc kDescExportName =
    {sizeof(kOidExportName), (void *)kOidExportName};

gss_OID GSS_C_NT_USER_NAME = &kDescUserName;
gss_OID GSS_C_NT_MACHINE_UID_NAME = &kDescMachineUidName;
gss_OID GSS_C_NT_STRING_UID_NAME = &kDescStringUidName;
gss_OID GSS_C_NT_HOSTBASED_SERVICE = &kDescHostbasedService;
gss_OID GSS_C_NT_ANONYMOUS = &kDescAnonymous;
gss_OID GSS_C_NT_EXPORT_NAME = &kDescExportName;

OM_uint32 gss_release_buffer(OM_uint32 *minor_status, gss_buffer_t buffer) {
    if(minor_status) *minor_status = 0;
    if(buffer) {
        if(buffer->value) free(buffer->value);
        buffer->value = NULL;
        buffer->length = 0;
    }
    return GSS_S_COMPLETE;
}

OM_uint32 gss_release_name(OM_uint32 *minor_status, gss_name_t *input_name) {
    if(minor_status) *minor_status = 0;
    if(input_name) *input_name = NULL;
    return GSS_S_COMPLETE;
}

OM_uint32 gss_release_cred(OM_uint32 *minor_status, gss_cred_id_t *cred_handle) {
    if(minor_status) *minor_status = 0;
    if(cred_handle) *cred_handle = NULL;
    return GSS_S_COMPLETE;
}

OM_uint32 gss_delete_sec_context(OM_uint32 *minor_status,
                                 gss_ctx_id_t *context_handle,
                                 gss_buffer_t output_token) {
    if(minor_status) *minor_status = 0;
    if(context_handle) *context_handle = NULL;
    if(output_token) {
        output_token->length = 0;
        output_token->value = NULL;
    }
    return GSS_S_COMPLETE;
}

OM_uint32 gss_display_status(OM_uint32 *minor_status,
                             OM_uint32 status_value,
                             int status_type,
                             const gss_OID mech_type,
                             OM_uint32 *message_context,
                             gss_buffer_t status_string) {
    (void)status_value;
    (void)status_type;
    (void)mech_type;
    if(minor_status) *minor_status = 0;
    if(message_context) *message_context = 0;
    if(status_string) {
        static const char msg[] = "GSSAPI unavailable";
        char *copy = (char *)malloc(sizeof(msg));
        if(copy) {
            memcpy(copy, msg, sizeof(msg));
            status_string->value = copy;
            status_string->length = sizeof(msg) - 1;
        } else {
            status_string->value = NULL;
            status_string->length = 0;
            return GSS_S_FAILURE;
        }
    }
    return GSS_S_COMPLETE;
}

OM_uint32 gss_import_name(OM_uint32 *minor_status,
                          const gss_buffer_t input_name_buffer,
                          const gss_OID input_name_type,
                          gss_name_t *output_name) {
    (void)input_name_buffer;
    (void)input_name_type;
    if(minor_status) *minor_status = 0;
    if(output_name) *output_name = NULL;
    return GSS_S_UNAVAILABLE;
}

OM_uint32 gss_init_sec_context(OM_uint32 *minor_status,
                               const gss_cred_id_t initiator_cred_handle,
                               gss_ctx_id_t *context_handle,
                               const gss_name_t target_name,
                               const gss_OID mech_type,
                               OM_uint32 req_flags,
                               OM_uint32 time_req,
                               const gss_channel_bindings_t input_chan_bindings,
                               const gss_buffer_t input_token,
                               gss_OID *actual_mech_type,
                               gss_buffer_t output_token,
                               OM_uint32 *ret_flags,
                               OM_uint32 *time_rec) {
    (void)initiator_cred_handle;
    (void)context_handle;
    (void)target_name;
    (void)mech_type;
    (void)req_flags;
    (void)time_req;
    (void)input_chan_bindings;
    (void)input_token;
    if(minor_status) *minor_status = 0;
    if(actual_mech_type) *actual_mech_type = NULL;
    if(output_token) {
        output_token->length = 0;
        output_token->value = NULL;
    }
    if(ret_flags) *ret_flags = 0;
    if(time_rec) *time_rec = 0;
    return GSS_S_UNAVAILABLE;
}

OM_uint32 gss_accept_sec_context(OM_uint32 *minor_status,
                                 gss_ctx_id_t *context_handle,
                                 const gss_cred_id_t acceptor_cred_handle,
                                 const gss_buffer_t input_token_buffer,
                                 const gss_channel_bindings_t input_chan_bindings,
                                 gss_name_t *src_name,
                                 gss_OID *mech_type,
                                 gss_buffer_t output_token,
                                 OM_uint32 *ret_flags,
                                 OM_uint32 *time_rec,
                                 gss_cred_id_t *delegated_cred_handle) {
    (void)context_handle;
    (void)acceptor_cred_handle;
    (void)input_token_buffer;
    (void)input_chan_bindings;
    if(minor_status) *minor_status = 0;
    if(src_name) *src_name = NULL;
    if(mech_type) *mech_type = NULL;
    if(output_token) {
        output_token->length = 0;
        output_token->value = NULL;
    }
    if(ret_flags) *ret_flags = 0;
    if(time_rec) *time_rec = 0;
    if(delegated_cred_handle) *delegated_cred_handle = NULL;
    return GSS_S_UNAVAILABLE;
}
