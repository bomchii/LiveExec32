// Safe bindings for public iOS 10 Security and SecureTransport entry points
// whose opaque objects cannot yet cross the guest/host boundary.
//
// Exporting these symbols lets optional legacy code paths fail as API calls
// instead of terminating at dyld's lazy binder.  Every out parameter is
// initialized before returning.

#import <Security/Security.h>

#include <stdbool.h>

static void LC32SecurityClearError(CFErrorRef *error) {
    if(error) *error = NULL;
}

CFTypeID SecAccessControlGetTypeID(void) {
    return 0;
}

SecAccessControlRef SecAccessControlCreateWithFlags(
    CFAllocatorRef allocator, CFTypeRef protection,
    SecAccessControlCreateFlags flags, CFErrorRef *error) {
    (void)allocator;
    (void)protection;
    (void)flags;
    LC32SecurityClearError(error);
    return NULL;
}

OSStatus SecCertificateCopyCommonName(SecCertificateRef certificate,
                                      CFStringRef *commonName) {
    (void)certificate;
    if(commonName) *commonName = NULL;
    return errSecUnimplemented;
}

OSStatus SecCertificateCopyEmailAddresses(SecCertificateRef certificate,
                                          CFArrayRef *emailAddresses) {
    (void)certificate;
    if(emailAddresses) *emailAddresses = NULL;
    return errSecUnimplemented;
}

CFDataRef SecCertificateCopyNormalizedIssuerSequence(
    SecCertificateRef certificate) {
    (void)certificate;
    return NULL;
}

CFDataRef SecCertificateCopyNormalizedSubjectSequence(
    SecCertificateRef certificate) {
    (void)certificate;
    return NULL;
}

CFDataRef SecCertificateCopySerialNumber(SecCertificateRef certificate) {
    (void)certificate;
    return NULL;
}

CFStringRef SecCreateSharedWebCredentialPassword(void) {
    return NULL;
}

OSStatus SecKeyGeneratePair(CFDictionaryRef parameters,
                            SecKeyRef *publicKey,
                            SecKeyRef *privateKey) {
    (void)parameters;
    if(publicKey) *publicKey = NULL;
    if(privateKey) *privateKey = NULL;
    return errSecUnimplemented;
}

SecKeyRef SecKeyCreateRandomKey(CFDictionaryRef parameters,
                                CFErrorRef *error) {
    (void)parameters;
    LC32SecurityClearError(error);
    return NULL;
}

CFDataRef SecKeyCopyExternalRepresentation(SecKeyRef key,
                                           CFErrorRef *error) {
    (void)key;
    LC32SecurityClearError(error);
    return NULL;
}

CFDictionaryRef SecKeyCopyAttributes(SecKeyRef key) {
    (void)key;
    return NULL;
}

SecKeyRef SecKeyCopyPublicKey(SecKeyRef key) {
    (void)key;
    return NULL;
}

CFDataRef SecKeyCreateEncryptedData(SecKeyRef key,
                                    SecKeyAlgorithm algorithm,
                                    CFDataRef plaintext,
                                    CFErrorRef *error) {
    (void)key;
    (void)algorithm;
    (void)plaintext;
    LC32SecurityClearError(error);
    return NULL;
}

CFDataRef SecKeyCreateDecryptedData(SecKeyRef key,
                                    SecKeyAlgorithm algorithm,
                                    CFDataRef ciphertext,
                                    CFErrorRef *error) {
    (void)key;
    (void)algorithm;
    (void)ciphertext;
    LC32SecurityClearError(error);
    return NULL;
}

CFDataRef SecKeyCopyKeyExchangeResult(SecKeyRef privateKey,
                                      SecKeyAlgorithm algorithm,
                                      SecKeyRef publicKey,
                                      CFDictionaryRef parameters,
                                      CFErrorRef *error) {
    (void)privateKey;
    (void)algorithm;
    (void)publicKey;
    (void)parameters;
    LC32SecurityClearError(error);
    return NULL;
}

Boolean SecKeyIsAlgorithmSupported(SecKeyRef key,
                                   SecKeyOperationType operation,
                                   SecKeyAlgorithm algorithm) {
    (void)key;
    (void)operation;
    (void)algorithm;
    return false;
}

OSStatus SecPKCS12Import(CFDataRef data, CFDictionaryRef options,
                         CFArrayRef *items) {
    (void)data;
    (void)options;
    if(items) *items = NULL;
    return errSecUnimplemented;
}

CFDictionaryRef SecPolicyCopyProperties(SecPolicyRef policy) {
    (void)policy;
    return NULL;
}

SecPolicyRef SecPolicyCreateRevocation(CFOptionFlags flags) {
    (void)flags;
    return NULL;
}

SecPolicyRef SecPolicyCreateWithProperties(CFTypeRef identifier,
                                           CFDictionaryRef properties) {
    (void)identifier;
    (void)properties;
    return NULL;
}

OSStatus SecTrustSetPolicies(SecTrustRef trust, CFTypeRef policies) {
    (void)trust;
    (void)policies;
    return errSecUnimplemented;
}

OSStatus SecTrustCopyPolicies(SecTrustRef trust, CFArrayRef *policies) {
    (void)trust;
    if(policies) *policies = NULL;
    return errSecUnimplemented;
}

OSStatus SecTrustSetNetworkFetchAllowed(SecTrustRef trust, Boolean allow) {
    (void)trust;
    (void)allow;
    return errSecUnimplemented;
}

OSStatus SecTrustGetNetworkFetchAllowed(SecTrustRef trust, Boolean *allow) {
    (void)trust;
    if(allow) *allow = false;
    return errSecUnimplemented;
}

OSStatus SecTrustCopyCustomAnchorCertificates(SecTrustRef trust,
                                              CFArrayRef *anchors) {
    (void)trust;
    if(anchors) *anchors = NULL;
    return errSecUnimplemented;
}

CFAbsoluteTime SecTrustGetVerifyTime(SecTrustRef trust) {
    (void)trust;
    return 0;
}

CFDataRef SecTrustCopyExceptions(SecTrustRef trust) {
    (void)trust;
    return NULL;
}

bool SecTrustSetExceptions(SecTrustRef trust, CFDataRef exceptions) {
    (void)trust;
    (void)exceptions;
    return false;
}

CFArrayRef SecTrustCopyProperties(SecTrustRef trust) {
    (void)trust;
    return NULL;
}

CFDictionaryRef SecTrustCopyResult(SecTrustRef trust) {
    (void)trust;
    return NULL;
}
