#ifndef LC32_SECURITY_BRIDGE_H
#define LC32_SECURITY_BRIDGE_H

#include <stddef.h>
#include <stdint.h>

enum {
    LC32SecurityABIVersion = 1,
    LC32SecurityMaxSlots = 6,
};

/*
 * The dispatcher returns a guest object address in r0 (owned for Create/Copy
 * opcodes, borrowed for Get opcodes) and writes the OSStatus here.  Keeping
 * the two values separate preserves the full signed status range without
 * exposing a native pointer to ARM32 code.
 */
typedef struct {
    uint32_t version;
    uint32_t slotCount;
    int32_t status;
    uint32_t reserved;
    uint64_t slots[LC32SecurityMaxSlots];
} LC32SecurityCall;

#if defined(__cplusplus)
static_assert(sizeof(LC32SecurityCall) == 64,
              "Security bridge ABI size changed");
static_assert(offsetof(LC32SecurityCall, slots) == 16,
              "Security bridge ABI slot offset changed");
#else
_Static_assert(sizeof(LC32SecurityCall) == 64,
               "Security bridge ABI size changed");
_Static_assert(offsetof(LC32SecurityCall, slots) == 16,
               "Security bridge ABI slot offset changed");
#endif

typedef enum : uint32_t {
    LC32SecurityOpItemAdd = 1,
    LC32SecurityOpItemCopyMatching = 2,
    LC32SecurityOpItemDelete = 3,
    LC32SecurityOpItemUpdate = 4,
    LC32SecurityOpTrustCopyInfo = 5,

    /* Certificates */
    LC32SecurityOpCertificateCreateWithData = 6,
    LC32SecurityOpCertificateCreateWithBytes = 7,
    LC32SecurityOpCertificateCopyData = 8,
    LC32SecurityOpCertificateCopySubjectSummary = 9,
    LC32SecurityOpCertificateCopyPublicKey = 10,
    LC32SecurityOpCertificateGetTypeID = 11,

    /* Policies */
    LC32SecurityOpPolicyCreateBasicX509 = 12,
    LC32SecurityOpPolicyCreateSSL = 13,
    LC32SecurityOpPolicyGetTypeID = 14,

    /* Trust */
    LC32SecurityOpTrustCreateWithCertificates = 15,
    LC32SecurityOpTrustEvaluate = 16,
    LC32SecurityOpTrustCopyPublicKey = 17,
    LC32SecurityOpTrustSetAnchorCertificates = 18,
    LC32SecurityOpTrustSetAnchorCertificatesOnly = 19,
    LC32SecurityOpTrustSetVerifyDate = 20,
    LC32SecurityOpTrustGetTrustResult = 21,
    LC32SecurityOpTrustGetCertificateCount = 22,
    LC32SecurityOpTrustGetCertificateAtIndex = 23,
    LC32SecurityOpTrustGetTypeID = 24,

    /* Keys */
    LC32SecurityOpKeyGetBlockSize = 25,
    LC32SecurityOpKeyEncrypt = 26,
    LC32SecurityOpKeyDecrypt = 27,
    LC32SecurityOpKeyRawSign = 28,
    LC32SecurityOpKeyRawVerify = 29,
    LC32SecurityOpKeyCreateWithData = 30,
    LC32SecurityOpKeyVerifySignature = 31,
    LC32SecurityOpKeyGetTypeID = 32,
} LC32SecurityOpcode;

#endif
