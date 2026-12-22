// Security.framework compatibility bridge for legacy applications.
//
// Keep these values in guest memory. A legacy binary binds to the address of
// each exported variable and then dereferences it to obtain the CFStringRef;
// leaving a weak import unresolved therefore produces a NULL dictionary key
// before any Security function is called.

#import <Security/Security.h>
#import <LC32/LC32.h>

#import "LC32SecurityBridge.h"

#include <Block.h>
#include <dispatch/dispatch.h>
#include <stdlib.h>

/* Private iOS 10 Security ABI used by the bundled CoreTLS image. */
typedef enum {
    kSecECCurveNone = -1,
    kSecECCurveSecp256r1 = 23,
    kSecECCurveSecp384r1 = 24,
    kSecECCurveSecp521r1 = 25,
} SecECNamedCurve;

/*
 * These are the literal payloads exported by the iOS 10.3 Security image.
 * They are intentionally not the public C symbol spellings: Security uses
 * compact strings as the keys and values in SecItem dictionaries.
 */
const CFStringRef kSecAttrAccessible = CFSTR("pdmn");
const CFStringRef kSecAttrAccessibleAfterFirstUnlock = CFSTR("ck");
const CFStringRef kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly =
    CFSTR("cku");
const CFStringRef kSecAttrAccessibleAlways = CFSTR("dk");
const CFStringRef kSecAttrAccessibleAlwaysThisDeviceOnly = CFSTR("dku");
const CFStringRef kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly =
    CFSTR("akpu");
const CFStringRef kSecAttrAccessibleWhenUnlocked = CFSTR("ak");
const CFStringRef kSecAttrAccessibleWhenUnlockedThisDeviceOnly =
    CFSTR("aku");
const CFStringRef kSecAttrAccessGroup = CFSTR("agrp");
const CFStringRef kSecAttrAccount = CFSTR("acct");
const CFStringRef kSecAttrApplicationLabel = CFSTR("klbl");
const CFStringRef kSecAttrApplicationTag = CFSTR("atag");
const CFStringRef kSecAttrCanDecrypt = CFSTR("decr");
const CFStringRef kSecAttrCanDerive = CFSTR("drve");
const CFStringRef kSecAttrCanEncrypt = CFSTR("encr");
const CFStringRef kSecAttrCanSign = CFSTR("sign");
const CFStringRef kSecAttrCanUnwrap = CFSTR("unwp");
const CFStringRef kSecAttrCanVerify = CFSTR("vrfy");
const CFStringRef kSecAttrCanWrap = CFSTR("wrap");
const CFStringRef kSecAttrComment = CFSTR("icmt");
const CFStringRef kSecAttrCreationDate = CFSTR("cdat");
const CFStringRef kSecAttrDescription = CFSTR("desc");
const CFStringRef kSecAttrEffectiveKeySize = CFSTR("esiz");
const CFStringRef kSecAttrGeneric = CFSTR("gena");
const CFStringRef kSecAttrIsPermanent = CFSTR("perm");
const CFStringRef kSecAttrKeyClass = CFSTR("kcls");
const CFStringRef kSecAttrKeyClassPrivate = CFSTR("1");
const CFStringRef kSecAttrKeyClassPublic = CFSTR("0");
const CFStringRef kSecAttrKeyClassSymmetric = CFSTR("2");
const CFStringRef kSecAttrKeySizeInBits = CFSTR("bsiz");
const CFStringRef kSecAttrKeyType = CFSTR("type");
const CFStringRef kSecAttrKeyTypeRSA = CFSTR("42");
const CFStringRef kSecAttrLabel = CFSTR("labl");
const CFStringRef kSecAttrModificationDate = CFSTR("mdat");
const CFStringRef kSecAttrService = CFSTR("svce");
const CFStringRef kSecAttrSynchronizable = CFSTR("sync");
const CFStringRef kSecAttrSynchronizableAny = CFSTR("syna");

const CFStringRef kSecClass = CFSTR("class");
const CFStringRef kSecClassCertificate = CFSTR("cert");
const CFStringRef kSecClassGenericPassword = CFSTR("genp");
const CFStringRef kSecClassIdentity = CFSTR("idnt");
const CFStringRef kSecClassInternetPassword = CFSTR("inet");
const CFStringRef kSecClassKey = CFSTR("keys");

const CFStringRef kSecMatchLimit = CFSTR("m_Limit");
const CFStringRef kSecMatchLimitAll = CFSTR("m_LimitAll");
const CFStringRef kSecMatchLimitOne = CFSTR("m_LimitOne");

const CFStringRef kSecReturnData = CFSTR("r_Data");
const CFStringRef kSecReturnAttributes = CFSTR("r_Attributes");
const CFStringRef kSecReturnPersistentRef = CFSTR("r_PersistentRef");
const CFStringRef kSecReturnRef = CFSTR("r_Ref");
const CFStringRef kSecValueData = CFSTR("v_Data");
const CFStringRef kSecValuePersistentRef = CFSTR("v_PersistentRef");
const CFStringRef kSecValueRef = CFSTR("v_Ref");

const CFStringRef kSecUseNoAuthenticationUI = CFSTR("u_NoAuthUI");
const CFStringRef kSecUseOperationPrompt = CFSTR("u_OpPrompt");

/* Eager data binds used by the bundled iOS 10 CoreTLS dependency closure. */
const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA1 =
    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA1");
const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA256 =
    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA256");
const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA384 =
    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA384");
const SecKeyAlgorithm kSecKeyAlgorithmRSASignatureDigestPKCS1v15SHA512 =
    CFSTR("algid:sign:RSA:digest-PKCS1v15:SHA512");

/* The default generator is represented by NULL in the original framework. */
const SecRandomRef kSecRandomDefault = NULL;

uint32_t LC32SecurityDispatch(LC32SecurityOpcode opcode,
                              const uint64_t *slots,
                              uint32_t slotCount,
                              OSStatus *status);

static inline uint64_t LC32SecurityHostObject(const void *object) {
    return object ? [(id)object host_self] : 0;
}

#define LC32_SECURITY_CALL(opcode, status, ...) \
    LC32SecurityDispatch((opcode), \
        (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / \
                   sizeof(uint64_t)), (status))
#define LC32_SECURITY_CALL0(opcode, status) \
    LC32SecurityDispatch((opcode), NULL, 0, (status))
#define LC32_SECURITY_HOST(value) \
    LC32SecurityHostObject((const void *)(value))

static OSStatus LC32SecurityFinishItemResult(OSStatus status,
                                              uint32_t guestResult,
                                              CFTypeRef *result) {
    if(status == errSecSuccess && result) {
        *result = (CFTypeRef)(uintptr_t)guestResult;
    } else if(guestResult) {
        /* Balance the native and guest +1s if status copyout failed. */
        CFRelease((CFTypeRef)(uintptr_t)guestResult);
    }
    return status;
}

static CFTypeRef LC32SecurityFinishOwnedObject(OSStatus status,
                                               uint32_t guestResult) {
    if(status == errSecSuccess) {
        return (CFTypeRef)(uintptr_t)guestResult;
    }
    if(guestResult) {
        CFRelease((CFTypeRef)(uintptr_t)guestResult);
    }
    return NULL;
}

static CFTypeID LC32SecurityCallTypeID(LC32SecurityOpcode opcode) {
    uint32_t typeID = 0;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(opcode, &status,
        (uint64_t)(uintptr_t)&typeID);
    return status == errSecSuccess ? (CFTypeID)typeID : 0;
}

OSStatus SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if(result) *result = NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpItemAdd, &status,
        LC32_SECURITY_HOST(attributes), (uint64_t)(result != NULL));
    return LC32SecurityFinishItemResult(status, guestResult, result);
}

OSStatus SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if(result) *result = NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpItemCopyMatching, &status,
        LC32_SECURITY_HOST(query), (uint64_t)(result != NULL));
    return LC32SecurityFinishItemResult(status, guestResult, result);
}

OSStatus SecItemDelete(CFDictionaryRef query) {
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(LC32SecurityOpItemDelete, &status,
        LC32_SECURITY_HOST(query));
    return status;
}

OSStatus SecItemUpdate(CFDictionaryRef query,
                       CFDictionaryRef attributesToUpdate) {
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(LC32SecurityOpItemUpdate, &status,
        LC32_SECURITY_HOST(query),
        LC32_SECURITY_HOST(attributesToUpdate));
    return status;
}

/* Private Security SPI used by legacy receipt-validation code. */
CFDictionaryRef SecTrustCopyInfo(SecTrustRef trust) {
    if(!trust) return NULL;

    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpTrustCopyInfo, &status,
        LC32_SECURITY_HOST(trust));
    return (CFDictionaryRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

/*
 * SecureTransport cannot be forwarded by pointer: SSLSetIOFuncs receives
 * ARM32 callbacks and an opaque guest connection token.  Export the legacy
 * entry points with explicit failure semantics until that callback bridge is
 * implemented, so a lazy bind fails as an API call rather than terminating
 * the process for a missing symbol.
 */
SSLContextRef SSLCreateContext(CFAllocatorRef allocator,
                               SSLProtocolSide side,
                               SSLConnectionType type) {
    (void)allocator;
    (void)side;
    (void)type;
    return NULL;
}

#define LC32_SSL_UNIMPLEMENTED1(name, type1, arg1) \
    OSStatus name(type1 arg1) { \
        (void)arg1; \
        return errSecUnimplemented; \
    }

LC32_SSL_UNIMPLEMENTED1(SSLClose, SSLContextRef, context)
LC32_SSL_UNIMPLEMENTED1(SSLHandshake, SSLContextRef, context)
#undef LC32_SSL_UNIMPLEMENTED1

OSStatus SSLGetBufferedReadSize(SSLContextRef context, size_t *bufferSize) {
    (void)context;
    if(bufferSize) *bufferSize = 0;
    return errSecUnimplemented;
}

OSStatus SSLRead(SSLContextRef context, void *data, size_t dataLength,
                 size_t *processed) {
    (void)context;
    (void)data;
    (void)dataLength;
    if(processed) *processed = 0;
    return errSecUnimplemented;
}

OSStatus SSLWrite(SSLContextRef context, const void *data,
                  size_t dataLength, size_t *processed) {
    (void)context;
    (void)data;
    (void)dataLength;
    if(processed) *processed = 0;
    return errSecUnimplemented;
}

OSStatus SSLSetCertificate(SSLContextRef context, CFArrayRef certificates) {
    (void)context;
    (void)certificates;
    return errSecUnimplemented;
}

OSStatus SSLSetConnection(SSLContextRef context,
                          SSLConnectionRef connection) {
    (void)context;
    (void)connection;
    return errSecUnimplemented;
}

OSStatus SSLSetEnabledCiphers(SSLContextRef context,
                              const SSLCipherSuite *ciphers,
                              size_t cipherCount) {
    (void)context;
    (void)ciphers;
    (void)cipherCount;
    return errSecUnimplemented;
}

OSStatus SSLSetIOFuncs(SSLContextRef context, SSLReadFunc readFunction,
                       SSLWriteFunc writeFunction) {
    (void)context;
    (void)readFunction;
    (void)writeFunction;
    return errSecUnimplemented;
}

OSStatus SSLSetPeerDomainName(SSLContextRef context, const char *peerName,
                              size_t peerNameLength) {
    (void)context;
    (void)peerName;
    (void)peerNameLength;
    return errSecUnimplemented;
}

OSStatus SSLSetProtocolVersionMax(SSLContextRef context,
                                  SSLProtocol maximumVersion) {
    (void)context;
    (void)maximumVersion;
    return errSecUnimplemented;
}

OSStatus SSLSetProtocolVersionMin(SSLContextRef context,
                                  SSLProtocol minimumVersion) {
    (void)context;
    (void)minimumVersion;
    return errSecUnimplemented;
}

/* ---- Certificates (bridged to host Security.framework) ---- */

SecCertificateRef SecCertificateCreateWithData(CFAllocatorRef allocator,
                                               CFDataRef data) {
    (void)allocator;
    if(!data) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpCertificateCreateWithData, &status,
        LC32_SECURITY_HOST(data));
    return (SecCertificateRef)LC32SecurityFinishOwnedObject(
        status, guestResult);
}

SecCertificateRef SecCertificateCreateWithBytes(CFAllocatorRef allocator,
                                                const UInt8 *bytes,
                                                CFIndex length) {
    (void)allocator;
    if(!bytes || length <= 0) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpCertificateCreateWithBytes, &status,
        (uint64_t)(uintptr_t)bytes,
        (uint64_t)(uint32_t)length);
    return (SecCertificateRef)LC32SecurityFinishOwnedObject(
        status, guestResult);
}

CFDataRef SecCertificateCopyData(SecCertificateRef certificate) {
    if(!certificate) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpCertificateCopyData, &status,
        LC32_SECURITY_HOST(certificate));
    return (CFDataRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

CFStringRef SecCertificateCopySubjectSummary(SecCertificateRef certificate) {
    if(!certificate) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpCertificateCopySubjectSummary, &status,
        LC32_SECURITY_HOST(certificate));
    return (CFStringRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

SecKeyRef SecCertificateCopyPublicKey(SecCertificateRef certificate) {
    if(!certificate) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpCertificateCopyPublicKey, &status,
        LC32_SECURITY_HOST(certificate));
    return (SecKeyRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

CFTypeID SecCertificateGetTypeID(void) {
    return LC32SecurityCallTypeID(LC32SecurityOpCertificateGetTypeID);
}

const UInt8 *SecCertificateGetBytePtr(SecCertificateRef certificate) {
    (void)certificate;
    return NULL;
}

CFIndex SecCertificateGetLength(SecCertificateRef certificate) {
    (void)certificate;
    return 0;
}

/* ---- Policies (bridged to host Security.framework) ---- */

SecPolicyRef SecPolicyCreateBasicX509(void) {
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL0(
        LC32SecurityOpPolicyCreateBasicX509, &status);
    return (SecPolicyRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

SecPolicyRef SecPolicyCreateSSL(Boolean server, CFStringRef hostname) {
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpPolicyCreateSSL, &status,
        (uint64_t)(server ? 1 : 0),
        LC32_SECURITY_HOST(hostname));
    return (SecPolicyRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

CFTypeID SecPolicyGetTypeID(void) {
    return LC32SecurityCallTypeID(LC32SecurityOpPolicyGetTypeID);
}

/* ---- Trust (bridged to host Security.framework) ---- */

OSStatus SecTrustCreateWithCertificates(CFTypeRef certificates,
                                        CFTypeRef policies,
                                        SecTrustRef *trust) {
    if(trust) *trust = NULL;
    if(!certificates || !trust) return errSecParam;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpTrustCreateWithCertificates, &status,
        LC32_SECURITY_HOST(certificates),
        LC32_SECURITY_HOST(policies));
    return LC32SecurityFinishItemResult(
        status, guestResult, (CFTypeRef *)trust);
}

OSStatus SecTrustEvaluate(SecTrustRef trust, SecTrustResultType *result) {
    if(result) *result = kSecTrustResultInvalid;
    if(!trust) return errSecParam;
    uint32_t outResult = (uint32_t)kSecTrustResultInvalid;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustEvaluate, &status,
        LC32_SECURITY_HOST(trust),
        (uint64_t)(uintptr_t)(result ? &outResult : NULL));
    if(status == errSecSuccess && result) {
        *result = (SecTrustResultType)outResult;
    }
    return status;
}

OSStatus SecTrustEvaluateAsync(SecTrustRef trust, dispatch_queue_t queue,
                               SecTrustCallback result) {
    if(!trust || !queue || !result) return errSecParam;
    SecTrustCallback resultCopy = Block_copy(result);
    if(!resultCopy) return errSecAllocate;
    CFRetain(trust);
    dispatch_async(queue, ^{
        SecTrustResultType trustResult = kSecTrustResultInvalid;
        (void)SecTrustEvaluate(trust, &trustResult);
        resultCopy(trust, trustResult);
        Block_release(resultCopy);
        CFRelease(trust);
    });
    return errSecSuccess;
}

SecKeyRef SecTrustCopyPublicKey(SecTrustRef trust) {
    if(!trust) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpTrustCopyPublicKey, &status,
        LC32_SECURITY_HOST(trust));
    return (SecKeyRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

OSStatus SecTrustSetAnchorCertificates(SecTrustRef trust,
                                       CFArrayRef anchors) {
    if(!trust) return errSecParam;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustSetAnchorCertificates, &status,
        LC32_SECURITY_HOST(trust),
        LC32_SECURITY_HOST(anchors));
    return status;
}

OSStatus SecTrustSetAnchorCertificatesOnly(SecTrustRef trust,
                                           Boolean anchorsOnly) {
    if(!trust) return errSecParam;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustSetAnchorCertificatesOnly, &status,
        LC32_SECURITY_HOST(trust),
        (uint64_t)(anchorsOnly ? 1 : 0));
    return status;
}

OSStatus SecTrustSetVerifyDate(SecTrustRef trust, CFDateRef verifyDate) {
    if(!trust || !verifyDate) return errSecParam;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustSetVerifyDate, &status,
        LC32_SECURITY_HOST(trust),
        LC32_SECURITY_HOST(verifyDate));
    return status;
}

OSStatus SecTrustGetTrustResult(SecTrustRef trust,
                                SecTrustResultType *result) {
    if(result) *result = kSecTrustResultInvalid;
    if(!trust || !result) return errSecParam;
    uint32_t outResult = (uint32_t)kSecTrustResultInvalid;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustGetTrustResult, &status,
        LC32_SECURITY_HOST(trust),
        (uint64_t)(uintptr_t)&outResult);
    if(status == errSecSuccess) {
        *result = (SecTrustResultType)outResult;
    }
    return status;
}

CFIndex SecTrustGetCertificateCount(SecTrustRef trust) {
    if(!trust) return 0;
    int32_t count = 0;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpTrustGetCertificateCount, &status,
        LC32_SECURITY_HOST(trust),
        (uint64_t)(uintptr_t)&count);
    return status == errSecSuccess ? (CFIndex)count : 0;
}

SecCertificateRef SecTrustGetCertificateAtIndex(SecTrustRef trust,
                                                CFIndex index) {
    if(!trust || index < 0) return NULL;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpTrustGetCertificateAtIndex, &status,
        LC32_SECURITY_HOST(trust),
        (uint64_t)(uint32_t)index);
    /* SecTrustGetCertificateAtIndex follows the Core Foundation Get rule. */
    return status == errSecSuccess
        ? (SecCertificateRef)(uintptr_t)guestResult : NULL;
}

CFTypeID SecTrustGetTypeID(void) {
    return LC32SecurityCallTypeID(LC32SecurityOpTrustGetTypeID);
}

OSStatus SecTrustSetOCSPResponse(SecTrustRef trust,
                                 CFTypeRef responseData) {
    (void)trust;
    (void)responseData;
    return errSecUnimplemented;
}

OSStatus SecTrustSetSignedCertificateTimestamps(SecTrustRef trust,
                                                 CFArrayRef sctArray) {
    (void)trust;
    (void)sctArray;
    return errSecUnimplemented;
}

/* ---- Keys (bridged to host Security.framework) ---- */

size_t SecKeyGetBlockSize(SecKeyRef key) {
    if(!key) return 0;
    uint32_t blockSize = 0;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyGetBlockSize, &status,
        LC32_SECURITY_HOST(key),
        (uint64_t)(uintptr_t)&blockSize);
    return status == errSecSuccess ? (size_t)blockSize : 0;
}

OSStatus SecKeyEncrypt(SecKeyRef key, SecPadding padding,
                       const uint8_t *plainText, size_t plainTextLen,
                       uint8_t *cipherText, size_t *cipherTextLen) {
    if(!key || !cipherTextLen) return errSecParam;
    if(plainTextLen && !plainText) return errSecParam;
    uint32_t ioLen = (uint32_t)(*cipherTextLen);
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyEncrypt, &status,
        LC32_SECURITY_HOST(key),
        (uint64_t)(uint32_t)padding,
        (uint64_t)(uintptr_t)plainText,
        (uint64_t)(uint32_t)plainTextLen,
        (uint64_t)(uintptr_t)cipherText,
        (uint64_t)(uintptr_t)&ioLen);
    *cipherTextLen = (size_t)ioLen;
    return status;
}

OSStatus SecKeyDecrypt(SecKeyRef key, SecPadding padding,
                       const uint8_t *cipherText, size_t cipherTextLen,
                       uint8_t *plainText, size_t *plainTextLen) {
    if(!key || !plainTextLen) return errSecParam;
    if(cipherTextLen && !cipherText) return errSecParam;
    uint32_t ioLen = (uint32_t)(*plainTextLen);
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyDecrypt, &status,
        LC32_SECURITY_HOST(key),
        (uint64_t)(uint32_t)padding,
        (uint64_t)(uintptr_t)cipherText,
        (uint64_t)(uint32_t)cipherTextLen,
        (uint64_t)(uintptr_t)plainText,
        (uint64_t)(uintptr_t)&ioLen);
    *plainTextLen = (size_t)ioLen;
    return status;
}

OSStatus SecKeyRawSign(SecKeyRef key, SecPadding padding,
                       const uint8_t *dataToSign, size_t dataToSignLen,
                       uint8_t *signature, size_t *signatureLen) {
    if(!key || !signatureLen) return errSecParam;
    if(dataToSignLen && !dataToSign) return errSecParam;
    uint32_t ioLen = (uint32_t)(*signatureLen);
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyRawSign, &status,
        LC32_SECURITY_HOST(key),
        (uint64_t)(uint32_t)padding,
        (uint64_t)(uintptr_t)dataToSign,
        (uint64_t)(uint32_t)dataToSignLen,
        (uint64_t)(uintptr_t)signature,
        (uint64_t)(uintptr_t)&ioLen);
    *signatureLen = (size_t)ioLen;
    return status;
}

OSStatus SecKeyRawVerify(SecKeyRef key, SecPadding padding,
                         const uint8_t *signedData,
                         size_t signedDataLength,
                         const uint8_t *signature,
                         size_t signatureLength) {
    if(!key) return errSecParam;
    if((signedDataLength && !signedData) ||
       (signatureLength && !signature)) {
        return errSecParam;
    }
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyRawVerify, &status,
        LC32_SECURITY_HOST(key),
        (uint64_t)(uint32_t)padding,
        (uint64_t)(uintptr_t)signedData,
        (uint64_t)(uint32_t)signedDataLength,
        (uint64_t)(uintptr_t)signature,
        (uint64_t)(uint32_t)signatureLength);
    return status;
}

SecKeyRef SecKeyCreateWithData(CFDataRef keyData,
                               CFDictionaryRef attributes,
                               CFErrorRef *error) {
    if(error) *error = NULL;
    if(!keyData || !attributes) return NULL;
    uint32_t guestError = 0;
    OSStatus status = errSecUnimplemented;
    const uint32_t guestResult = LC32_SECURITY_CALL(
        LC32SecurityOpKeyCreateWithData, &status,
        LC32_SECURITY_HOST(keyData),
        LC32_SECURITY_HOST(attributes),
        (uint64_t)(uintptr_t)(error ? &guestError : NULL));
    if(error && guestError) {
        *error = (CFErrorRef)(uintptr_t)guestError;
    }
    return (SecKeyRef)LC32SecurityFinishOwnedObject(status, guestResult);
}

Boolean SecKeyVerifySignature(SecKeyRef key, SecKeyAlgorithm algorithm,
                              CFDataRef signedData, CFDataRef signature,
                              CFErrorRef *error) {
    if(error) *error = NULL;
    if(!key || !algorithm || !signedData || !signature) return false;
    uint32_t guestError = 0;
    uint8_t verified = 0;
    OSStatus status = errSecUnimplemented;
    (void)LC32_SECURITY_CALL(
        LC32SecurityOpKeyVerifySignature, &status,
        LC32_SECURITY_HOST(key),
        LC32_SECURITY_HOST(algorithm),
        LC32_SECURITY_HOST(signedData),
        LC32_SECURITY_HOST(signature),
        (uint64_t)(uintptr_t)(error ? &guestError : NULL),
        (uint64_t)(uintptr_t)&verified);
    if(error && guestError) {
        *error = (CFErrorRef)(uintptr_t)guestError;
    }
    return status == errSecSuccess && verified != 0;
}

CFTypeID SecKeyGetTypeID(void) {
    return LC32SecurityCallTypeID(LC32SecurityOpKeyGetTypeID);
}

/* Remaining CoreTLS / Identity lazy-bind stubs. */

CFDataRef SecECKeyCopyPublicBits(SecKeyRef key) {
    (void)key;
    return NULL;
}

SecECNamedCurve SecECKeyGetNamedCurve(SecKeyRef key) {
    (void)key;
    return kSecECCurveNone;
}

OSStatus SecIdentityCopyCertificate(SecIdentityRef identity,
                                    SecCertificateRef *certificate) {
    (void)identity;
    if(certificate) *certificate = NULL;
    return errSecUnimplemented;
}

OSStatus SecIdentityCopyPrivateKey(SecIdentityRef identity,
                                   SecKeyRef *privateKey) {
    (void)identity;
    if(privateKey) *privateKey = NULL;
    return errSecUnimplemented;
}

CFTypeID SecIdentityGetTypeID(void) {
    return 0;
}

CFDataRef SecKeyCopyExponent(SecKeyRef key) {
    (void)key;
    return NULL;
}

CFDataRef SecKeyCopyModulus(SecKeyRef key) {
    (void)key;
    return NULL;
}

CFDataRef SecKeyCreateSignature(SecKeyRef key,
                                SecKeyAlgorithm algorithm,
                                CFDataRef dataToSign,
                                CFErrorRef *error) {
    (void)key;
    (void)algorithm;
    (void)dataToSign;
    if(error) *error = NULL;
    return NULL;
}

CFIndex SecKeyGetAlgorithmId(SecKeyRef key) {
    (void)key;
    return 0;
}

int SecRandomCopyBytes(SecRandomRef random, size_t count, uint8_t *bytes) {
    (void)random;
    if(count && !bytes) return -1;
    arc4random_buf(bytes, count);
    return 0;
}

void LC32SecurityCompatibilityStub(void) {
}
