// SecureTransport implementation backed by Mbed TLS 3.6.8 LTS (Apache-2.0)
// with X.509 trust evaluation bridged to host Security.framework.
//
// Compiled under MRC (Security.framework does not use -fobjc-arc).

#import <Foundation/Foundation.h>
#import <Security/SecureTransport.h>
#import <Security/Security.h>
#import <LC32/LC32.h>

#include <limits.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/pk.h"
#include "mbedtls/ssl.h"
#include "mbedtls/x509_crt.h"
#include "psa/crypto.h"

/* TLS 1.3 protocol constant absent from the iOS 10.3 SDK headers. */
#define kLC32TLSProtocol13 ((SSLProtocol)10)

/* Session option added after iOS 10.3 SDK. */
#define kLC32SSLSessionOptionAllowRenegotiation ((SSLSessionOption)8)

/* Distinct guest-only CFTypeID value outside CoreFoundation's small ID table. */
static const CFTypeID kLC32SSLContextTypeID = (CFTypeID)0x4C53534CUL;

/* Hardware entropy source required by MBEDTLS_ENTROPY_HARDWARE_ALT. */
int mbedtls_hardware_poll(void *data, unsigned char *output,
                          size_t len, size_t *olen) {
    (void)data;
    if (!olen) {
        return MBEDTLS_ERR_ENTROPY_SOURCE_FAILED;
    }
    if (len > 0 && !output) {
        *olen = 0;
        return MBEDTLS_ERR_ENTROPY_SOURCE_FAILED;
    }
    if (len > 0) {
        arc4random_buf(output, len);
    }
    *olen = len;
    return 0;
}

static pthread_once_t LC32PSACryptoOnce = PTHREAD_ONCE_INIT;
static psa_status_t LC32PSACryptoInitStatus = PSA_ERROR_GENERIC_ERROR;

static void LC32PSACryptoInitOnce(void) {
    LC32PSACryptoInitStatus = psa_crypto_init();
}

static bool LC32EnsurePSACryptoInitialized(void) {
    pthread_once(&LC32PSACryptoOnce, LC32PSACryptoInitOnce);
    return LC32PSACryptoInitStatus == PSA_SUCCESS;
}

static bool LC32SSLProtocolToMbedTLS(SSLProtocol protocol,
                                     mbedtls_ssl_protocol_version *outVersion) {
    if (protocol == kTLSProtocol12) {
        if (outVersion) *outVersion = MBEDTLS_SSL_VERSION_TLS1_2;
        return true;
    }
    if (protocol == kLC32TLSProtocol13) {
        if (outVersion) *outVersion = MBEDTLS_SSL_VERSION_TLS1_3;
        return true;
    }
    return false;
}

static SSLProtocol LC32MbedTLSToSSLProtocol(mbedtls_ssl_protocol_version v) {
    switch (v) {
        case MBEDTLS_SSL_VERSION_TLS1_2:
            return kTLSProtocol12;
        case MBEDTLS_SSL_VERSION_TLS1_3:
            return kLC32TLSProtocol13;
        default:
            return kSSLProtocolUnknown;
    }
}

static size_t LC32CountSupportedCiphers(void) {
    const int *list = mbedtls_ssl_list_ciphersuites();
    size_t count = 0;
    while (list && list[count] != 0) {
        ++count;
    }
    return count;
}

static bool LC32CipherIsSupported(int cipherID) {
    const int *list = mbedtls_ssl_list_ciphersuites();
    for (size_t i = 0; list && list[i] != 0; ++i) {
        if (list[i] == cipherID) {
            return true;
        }
    }
    return false;
}

@interface LC32SSLContext : LC32GuestBuffer {
@public
    mbedtls_ssl_context ssl;
    mbedtls_ssl_config conf;
    mbedtls_entropy_context entropy;
    mbedtls_ctr_drbg_context ctrDrbg;
    bool cryptoInitialized;
    bool configured;

    SSLProtocolSide side;
    SSLConnectionType connectionType;
    SSLSessionState sessionState;
    SSLClientCertificateState clientCertState;
    SSLAuthenticate clientAuth;

    SSLReadFunc readFunc;
    SSLWriteFunc writeFunc;
    SSLConnectionRef connection;
    OSStatus lastIOStatus;

    SSLProtocol minProtocol;
    SSLProtocol maxProtocol;

    char *peerDomainName;
    size_t peerDomainNameLen;
    unsigned char *peerID;
    size_t peerIDLen;

    int *enabledCiphers;
    size_t enabledCipherCount;

    size_t maxDatagramRecordSize;

    Boolean optionBreakOnServerAuth;
    Boolean optionBreakOnCertRequested;
    Boolean optionBreakOnClientAuth;
    Boolean optionFalseStart;
    Boolean optionSendOneByteRecord;
    Boolean optionAllowServerIdentityChange;
    Boolean optionFallback;
    Boolean optionBreakOnClientHello;
    Boolean optionAllowRenegotiation;

    BOOL peerAuthPending;
    BOOL peerAuthReported;
    OSStatus verifyStatus;

    SecTrustRef peerTrust;
    CFArrayRef ownCertificates;
    CFArrayRef encryptionCertificates;
    NSMutableArray *distinguishedNames;
    CFStringRef sessionConfig;
}
- (CFTypeID)LC32_guestCFTypeID;
@end

@implementation LC32SSLContext

- (CFTypeID)LC32_guestCFTypeID {
    return kLC32SSLContextTypeID;
}

- (instancetype)initWithSide:(SSLProtocolSide)sideValue
                        type:(SSLConnectionType)typeValue {
    self = [super init];
    if (!self) {
        return nil;
    }
    if (!LC32EnsurePSACryptoInitialized()) {
        [self release];
        return nil;
    }

    mbedtls_ssl_init(&ssl);
    mbedtls_ssl_config_init(&conf);
    mbedtls_entropy_init(&entropy);
    mbedtls_ctr_drbg_init(&ctrDrbg);
    cryptoInitialized = true;

    static const unsigned char kPers[] = "lc32-securetransport";
    if (mbedtls_ctr_drbg_seed(&ctrDrbg, mbedtls_entropy_func, &entropy,
                              kPers, sizeof(kPers) - 1) != 0) {
        [self release];
        return nil;
    }

    side = sideValue;
    connectionType = typeValue;
    sessionState = kSSLIdle;
    clientCertState = kSSLClientCertNone;
    clientAuth = kNeverAuthenticate;
    minProtocol = kTLSProtocol12;
    maxProtocol = kLC32TLSProtocol13;
    lastIOStatus = noErr;
    verifyStatus = noErr;
    optionAllowRenegotiation = true;
    return self;
}

- (void)dealloc {
    if (cryptoInitialized) {
        mbedtls_ssl_free(&ssl);
        mbedtls_ssl_config_free(&conf);
        mbedtls_ctr_drbg_free(&ctrDrbg);
        mbedtls_entropy_free(&entropy);
        cryptoInitialized = false;
    }
    free(peerDomainName);
    peerDomainName = NULL;
    free(peerID);
    peerID = NULL;
    free(enabledCiphers);
    enabledCiphers = NULL;
    if (peerTrust) {
        CFRelease(peerTrust);
        peerTrust = NULL;
    }
    if (ownCertificates) {
        CFRelease(ownCertificates);
        ownCertificates = NULL;
    }
    if (encryptionCertificates) {
        CFRelease(encryptionCertificates);
        encryptionCertificates = NULL;
    }
    if (distinguishedNames) {
        [distinguishedNames release];
        distinguishedNames = nil;
    }
    if (sessionConfig) {
        CFRelease(sessionConfig);
        sessionConfig = NULL;
    }
    [super dealloc];
}

@end

static inline LC32SSLContext *LC32SSLFromContext(SSLContextRef context) {
    return (LC32SSLContext *)context;
}

static OSStatus LC32SSLMapMbedTLSError(LC32SSLContext *ctx, int ret) {
    if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
        ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
        return errSSLWouldBlock;
    }
    if (ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
        return errSSLClosedGraceful;
    }
    if (ret == MBEDTLS_ERR_SSL_CONN_EOF) {
        return errSSLClosedNoNotify;
    }
    if (ret == MBEDTLS_ERR_SSL_INTERNAL_ERROR &&
        ctx && ctx->lastIOStatus != noErr &&
        ctx->lastIOStatus != errSSLWouldBlock) {
        return ctx->lastIOStatus;
    }
    switch (ret) {
        case MBEDTLS_ERR_SSL_BAD_PROTOCOL_VERSION:
            return errSSLProtocol;
        case MBEDTLS_ERR_SSL_FATAL_ALERT_MESSAGE:
            return errSSLClosedAbort;
        case MBEDTLS_ERR_SSL_HANDSHAKE_FAILURE:
        case MBEDTLS_ERR_SSL_UNSUPPORTED_EXTENSION:
            return errSSLNegotiation;
        case MBEDTLS_ERR_SSL_BAD_CERTIFICATE:
        case MBEDTLS_ERR_X509_CERT_VERIFY_FAILED:
            return errSSLXCertChainInvalid;
        case MBEDTLS_ERR_SSL_ALLOC_FAILED:
            return errSecAllocate;
        case MBEDTLS_ERR_SSL_BAD_INPUT_DATA:
            return errSecParam;
        case MBEDTLS_ERR_SSL_CLIENT_RECONNECT:
        case MBEDTLS_ERR_SSL_UNEXPECTED_MESSAGE:
            return errSSLProtocol;
        case MBEDTLS_ERR_SSL_NO_CLIENT_CERTIFICATE:
            return errSSLBadCert;
        case MBEDTLS_ERR_SSL_CA_CHAIN_REQUIRED:
            return errSSLXCertChainInvalid;
        default:
            return errSSLInternal;
    }
}

static int lc32_bio_send(void *p_ctx, const unsigned char *buf, size_t len) {
    LC32SSLContext *ctx = (LC32SSLContext *)p_ctx;
    if (!ctx || !ctx->writeFunc) {
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    }
    size_t ioLen = len;
    OSStatus status = ctx->writeFunc(ctx->connection, buf, &ioLen);
    ctx->lastIOStatus = status;
    if (status == noErr) {
        if (ioLen > (size_t)INT_MAX) {
            return INT_MAX;
        }
        if (ioLen == 0 && len > 0) {
            return MBEDTLS_ERR_SSL_WANT_WRITE;
        }
        return (int)ioLen;
    }
    if (status == errSSLWouldBlock) {
        if (ioLen > 0) {
            return (int)(ioLen > (size_t)INT_MAX ? INT_MAX : ioLen);
        }
        return MBEDTLS_ERR_SSL_WANT_WRITE;
    }
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

static int lc32_bio_recv(void *p_ctx, unsigned char *buf, size_t len) {
    LC32SSLContext *ctx = (LC32SSLContext *)p_ctx;
    if (!ctx || !ctx->readFunc) {
        return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
    }
    size_t ioLen = len;
    OSStatus status = ctx->readFunc(ctx->connection, buf, &ioLen);
    ctx->lastIOStatus = status;
    if (status == noErr) {
        if (ioLen > 0) {
            return (int)(ioLen > (size_t)INT_MAX ? INT_MAX : ioLen);
        }
        return (len == 0) ? 0 : MBEDTLS_ERR_SSL_CONN_EOF;
    }
    if (status == errSSLWouldBlock) {
        if (ioLen > 0) {
            return (int)(ioLen > (size_t)INT_MAX ? INT_MAX : ioLen);
        }
        return MBEDTLS_ERR_SSL_WANT_READ;
    }
    if (status == errSSLClosedGraceful || status == errSSLClosedNoNotify) {
        if (ioLen > 0) {
            return (int)(ioLen > (size_t)INT_MAX ? INT_MAX : ioLen);
        }
        return MBEDTLS_ERR_SSL_CONN_EOF;
    }
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

static OSStatus LC32SSLBuildTrustFromChain(LC32SSLContext *ctx,
                                           const mbedtls_x509_crt *chain,
                                           SecTrustRef *outTrust) {
    if (outTrust) *outTrust = NULL;
    if (!ctx || !chain || !outTrust) {
        return errSSLXCertChainInvalid;
    }

    NSMutableArray *certs = [[NSMutableArray alloc] init];
    for (const mbedtls_x509_crt *c = chain; c != NULL; c = c->next) {
        if (c->raw.p && c->raw.len > 0 && c->raw.len <= (size_t)LONG_MAX) {
            CFDataRef certData = CFDataCreate(
                kCFAllocatorDefault, c->raw.p, (CFIndex)c->raw.len);
            if (certData) {
                SecCertificateRef cert = SecCertificateCreateWithData(
                    kCFAllocatorDefault, certData);
                CFRelease(certData);
                if (cert) {
                    [certs addObject:(id)cert];
                    CFRelease(cert);
                }
            }
        }
    }

    if ([certs count] == 0) {
        [certs release];
        return errSSLXCertChainInvalid;
    }

    CFStringRef hostname = NULL;
    if (ctx->peerDomainName && ctx->peerDomainNameLen > 0) {
        hostname = CFStringCreateWithBytes(
            kCFAllocatorDefault,
            (const UInt8 *)ctx->peerDomainName,
            (CFIndex)ctx->peerDomainNameLen,
            kCFStringEncodingUTF8,
            false);
    }

    Boolean serverSidePolicy = (ctx->side == kSSLClientSide);
    SecPolicyRef policy = SecPolicyCreateSSL(serverSidePolicy, hostname);
    if (hostname) {
        CFRelease(hostname);
    }
    if (!policy) {
        [certs release];
        return errSSLInternal;
    }

    SecTrustRef trust = NULL;
    OSStatus status = SecTrustCreateWithCertificates(
        (CFArrayRef)certs, policy, &trust);
    CFRelease(policy);
    [certs release];
    if (status != noErr || !trust) {
        return (status != noErr) ? status : errSSLInternal;
    }
    *outTrust = trust;
    return noErr;
}

static int lc32_ssl_verify_cb(void *p_ctx, mbedtls_x509_crt *crt,
                              int depth, uint32_t *flags) {
    LC32SSLContext *ctx = (LC32SSLContext *)p_ctx;
    if (flags) {
        *flags = 0;
    }
    if (!ctx || depth != 0) {
        return 0;
    }

    const char *trustExpiredEnv = getenv("LC32_TRUST_EXPIRED_CERTS");
    const BOOL trustExpired = trustExpiredEnv &&
        trustExpiredEnv[0] != '\0' &&
        strcmp(trustExpiredEnv, "0") != 0;

    if (ctx->peerTrust) {
        CFRelease(ctx->peerTrust);
        ctx->peerTrust = NULL;
    }

    SecTrustRef trust = NULL;
    OSStatus buildStatus = LC32SSLBuildTrustFromChain(ctx, crt, &trust);
    if (buildStatus == noErr && trust) {
        ctx->peerTrust = trust;
    }

    if ((ctx->side == kSSLClientSide && ctx->optionBreakOnServerAuth) ||
        (ctx->side == kSSLServerSide && ctx->optionBreakOnClientAuth)) {
        ctx->peerAuthPending = YES;
        return 0;
    }

    if (buildStatus != noErr || !trust) {
        ctx->verifyStatus = trustExpired ? noErr : errSSLXCertChainInvalid;
        return 0;
    }

    SecTrustResultType result = kSecTrustResultInvalid;
    OSStatus evalStatus = SecTrustEvaluate(trust, &result);
    if (evalStatus == noErr &&
        (result == kSecTrustResultProceed ||
         result == kSecTrustResultUnspecified)) {
        ctx->verifyStatus = noErr;
        return 0;
    }
    if (trustExpired) {
        /* Retry verification pinned to mid-2015 for legacy game certs. */
        CFDateRef verifyDate = CFDateCreate(
            kCFAllocatorDefault, (CFAbsoluteTime)454809600.0);
        if (verifyDate) {
            SecTrustSetVerifyDate(trust, verifyDate);
            CFRelease(verifyDate);
            result = kSecTrustResultInvalid;
            evalStatus = SecTrustEvaluate(trust, &result);
            if (evalStatus == noErr &&
                (result == kSecTrustResultProceed ||
                 result == kSecTrustResultUnspecified)) {
                ctx->verifyStatus = noErr;
                return 0;
            }
        }
        /* Still untrusted (e.g. legacy root removed from modern trust store). */
        ctx->verifyStatus = noErr;
        return 0;
    }
    ctx->verifyStatus = errSSLXCertChainInvalid;
    return 0;
}

static OSStatus LC32SSLConfigureIfNeeded(LC32SSLContext *ctx) {
    if (ctx->configured) {
        return noErr;
    }
    if (!ctx->readFunc || !ctx->writeFunc) {
        return errSecBadReq;
    }

    int endpoint = (ctx->side == kSSLServerSide)
        ? MBEDTLS_SSL_IS_SERVER
        : MBEDTLS_SSL_IS_CLIENT;
    int transport = (ctx->connectionType == kSSLDatagramType)
        ? MBEDTLS_SSL_TRANSPORT_DATAGRAM
        : MBEDTLS_SSL_TRANSPORT_STREAM;
    if (transport == MBEDTLS_SSL_TRANSPORT_DATAGRAM) {
        return errSecUnimplemented;
    }

    int ret = mbedtls_ssl_config_defaults(
        &ctx->conf, endpoint, transport, MBEDTLS_SSL_PRESET_DEFAULT);
    if (ret != 0) {
        return LC32SSLMapMbedTLSError(ctx, ret);
    }

    mbedtls_ssl_conf_rng(&ctx->conf, mbedtls_ctr_drbg_random, &ctx->ctrDrbg);
    mbedtls_ssl_conf_verify(&ctx->conf, lc32_ssl_verify_cb, ctx);

    /*
     * Use VERIFY_OPTIONAL with a NULL mbedTLS CA chain so lc32_ssl_verify_cb
     * always runs and delegates trust evaluation to host Security.framework
     * (or defers to errSSLPeerAuthCompleted for BreakOnServerAuth/ClientAuth).
     */
    if (ctx->side == kSSLClientSide) {
        mbedtls_ssl_conf_authmode(&ctx->conf, MBEDTLS_SSL_VERIFY_OPTIONAL);
    } else if (ctx->clientAuth == kAlwaysAuthenticate ||
               ctx->clientAuth == kTryAuthenticate) {
        mbedtls_ssl_conf_authmode(&ctx->conf, MBEDTLS_SSL_VERIFY_OPTIONAL);
    } else {
        mbedtls_ssl_conf_authmode(&ctx->conf, MBEDTLS_SSL_VERIFY_NONE);
    }

    mbedtls_ssl_protocol_version minVer = MBEDTLS_SSL_VERSION_TLS1_2;
    mbedtls_ssl_protocol_version maxVer = MBEDTLS_SSL_VERSION_TLS1_3;
    if (!LC32SSLProtocolToMbedTLS(ctx->minProtocol, &minVer)) {
        minVer = MBEDTLS_SSL_VERSION_TLS1_2;
    }
    if (!LC32SSLProtocolToMbedTLS(ctx->maxProtocol, &maxVer)) {
        maxVer = MBEDTLS_SSL_VERSION_TLS1_3;
    }
    if (minVer > maxVer) {
        return errSSLProtocol;
    }
    mbedtls_ssl_conf_min_tls_version(&ctx->conf, minVer);
    mbedtls_ssl_conf_max_tls_version(&ctx->conf, maxVer);

    mbedtls_ssl_conf_renegotiation(
        &ctx->conf,
        ctx->optionAllowRenegotiation
            ? MBEDTLS_SSL_RENEGOTIATION_ENABLED
            : MBEDTLS_SSL_RENEGOTIATION_DISABLED);

    if (ctx->enabledCiphers && ctx->enabledCipherCount > 0) {
        mbedtls_ssl_conf_ciphersuites(&ctx->conf, ctx->enabledCiphers);
    }

    ret = mbedtls_ssl_setup(&ctx->ssl, &ctx->conf);
    if (ret != 0) {
        return LC32SSLMapMbedTLSError(ctx, ret);
    }

    if (ctx->peerDomainName && ctx->peerDomainNameLen > 0) {
        ret = mbedtls_ssl_set_hostname(&ctx->ssl, ctx->peerDomainName);
        if (ret != 0) {
            return LC32SSLMapMbedTLSError(ctx, ret);
        }
    }

    mbedtls_ssl_set_bio(&ctx->ssl, ctx, lc32_bio_send, lc32_bio_recv, NULL);
    ctx->configured = true;
    return noErr;
}

/* ---- Context lifecycle ---- */

CFTypeID SSLContextGetTypeID(void) {
    return kLC32SSLContextTypeID;
}

SSLContextRef SSLCreateContext(CFAllocatorRef allocator,
                               SSLProtocolSide side,
                               SSLConnectionType type) {
    (void)allocator;
    LC32SSLContext *ctx = [[LC32SSLContext alloc] initWithSide:side type:type];
    return (SSLContextRef)ctx;
}

OSStatus SSLNewContext(Boolean isServer, SSLContextRef *contextPtr) {
    if (!contextPtr) {
        return errSecParam;
    }
    *contextPtr = NULL;
    SSLContextRef ctx = SSLCreateContext(
        kCFAllocatorDefault,
        isServer ? kSSLServerSide : kSSLClientSide,
        kSSLStreamType);
    if (!ctx) {
        return errSecAllocate;
    }
    *contextPtr = ctx;
    return noErr;
}

OSStatus SSLDisposeContext(SSLContextRef context) {
    if (!context) {
        return errSecParam;
    }
    CFRelease(context);
    return noErr;
}

/* ---- Session state & options ---- */

OSStatus SSLGetSessionState(SSLContextRef context, SSLSessionState *state) {
    if (state) *state = kSSLIdle;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !state) {
        return errSecParam;
    }
    *state = ctx->sessionState;
    return noErr;
}

OSStatus SSLSetSessionOption(SSLContextRef context, SSLSessionOption option,
                             Boolean value) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    switch (option) {
        case kSSLSessionOptionBreakOnServerAuth:
            ctx->optionBreakOnServerAuth = value;
            return noErr;
        case kSSLSessionOptionBreakOnCertRequested:
            ctx->optionBreakOnCertRequested = value;
            return noErr;
        case kSSLSessionOptionBreakOnClientAuth:
            ctx->optionBreakOnClientAuth = value;
            return noErr;
        case kSSLSessionOptionFalseStart:
            ctx->optionFalseStart = value;
            return noErr;
        case kSSLSessionOptionSendOneByteRecord:
            ctx->optionSendOneByteRecord = value;
            return noErr;
        case kSSLSessionOptionAllowServerIdentityChange:
            ctx->optionAllowServerIdentityChange = value;
            return noErr;
        case kSSLSessionOptionFallback:
            ctx->optionFallback = value;
            return noErr;
        case kSSLSessionOptionBreakOnClientHello:
            ctx->optionBreakOnClientHello = value;
            return noErr;
        case kLC32SSLSessionOptionAllowRenegotiation:
            ctx->optionAllowRenegotiation = value;
            if (ctx->configured) {
                mbedtls_ssl_conf_renegotiation(
                    &ctx->conf,
                    value ? MBEDTLS_SSL_RENEGOTIATION_ENABLED
                          : MBEDTLS_SSL_RENEGOTIATION_DISABLED);
            }
            return noErr;
        default:
            return errSecParam;
    }
}

OSStatus SSLGetSessionOption(SSLContextRef context, SSLSessionOption option,
                             Boolean *value) {
    if (value) *value = false;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !value) {
        return errSecParam;
    }
    switch (option) {
        case kSSLSessionOptionBreakOnServerAuth:
            *value = ctx->optionBreakOnServerAuth;
            return noErr;
        case kSSLSessionOptionBreakOnCertRequested:
            *value = ctx->optionBreakOnCertRequested;
            return noErr;
        case kSSLSessionOptionBreakOnClientAuth:
            *value = ctx->optionBreakOnClientAuth;
            return noErr;
        case kSSLSessionOptionFalseStart:
            *value = ctx->optionFalseStart;
            return noErr;
        case kSSLSessionOptionSendOneByteRecord:
            *value = ctx->optionSendOneByteRecord;
            return noErr;
        case kSSLSessionOptionAllowServerIdentityChange:
            *value = ctx->optionAllowServerIdentityChange;
            return noErr;
        case kSSLSessionOptionFallback:
            *value = ctx->optionFallback;
            return noErr;
        case kSSLSessionOptionBreakOnClientHello:
            *value = ctx->optionBreakOnClientHello;
            return noErr;
        case kLC32SSLSessionOptionAllowRenegotiation:
            *value = ctx->optionAllowRenegotiation;
            return noErr;
        default:
            return errSecParam;
    }
}

OSStatus SSLSetSessionConfig(SSLContextRef context, CFStringRef config) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (ctx->sessionConfig) {
        CFRelease(ctx->sessionConfig);
        ctx->sessionConfig = NULL;
    }
    if (config) {
        ctx->sessionConfig = CFStringCreateCopy(kCFAllocatorDefault, config);
    }
    return noErr;
}

/* ---- IO and connection ---- */

OSStatus SSLSetIOFuncs(SSLContextRef context, SSLReadFunc readFunction,
                       SSLWriteFunc writeFunction) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !readFunction || !writeFunction) {
        return errSecParam;
    }
    ctx->readFunc = readFunction;
    ctx->writeFunc = writeFunction;
    return noErr;
}

OSStatus SSLSetConnection(SSLContextRef context,
                          SSLConnectionRef connection) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    ctx->connection = connection;
    return noErr;
}

OSStatus SSLGetConnection(SSLContextRef context,
                          SSLConnectionRef *connection) {
    if (connection) *connection = NULL;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !connection) {
        return errSecParam;
    }
    *connection = ctx->connection;
    return noErr;
}

/* ---- Protocol versions ---- */

OSStatus SSLSetProtocolVersionMin(SSLContextRef context,
                                  SSLProtocol minimumVersion) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (minimumVersion == kSSLProtocolUnknown ||
        minimumVersion == kSSLProtocol2 ||
        minimumVersion == kSSLProtocol3 ||
        minimumVersion == kSSLProtocol3Only ||
        minimumVersion == kTLSProtocol1 ||
        minimumVersion == kTLSProtocol1Only ||
        minimumVersion == kTLSProtocol11) {
        ctx->minProtocol = kTLSProtocol12;
    } else if (minimumVersion == kTLSProtocol12 ||
               minimumVersion == kLC32TLSProtocol13) {
        ctx->minProtocol = minimumVersion;
    } else {
        return errSecParam;
    }
    if (ctx->configured) {
        mbedtls_ssl_protocol_version minVer = MBEDTLS_SSL_VERSION_TLS1_2;
        if (LC32SSLProtocolToMbedTLS(ctx->minProtocol, &minVer)) {
            mbedtls_ssl_conf_min_tls_version(&ctx->conf, minVer);
        }
    }
    return noErr;
}

OSStatus SSLGetProtocolVersionMin(SSLContextRef context,
                                  SSLProtocol *version) {
    if (version) *version = kSSLProtocolUnknown;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !version) {
        return errSecParam;
    }
    *version = ctx->minProtocol;
    return noErr;
}

OSStatus SSLSetProtocolVersionMax(SSLContextRef context,
                                  SSLProtocol maximumVersion) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (maximumVersion == kTLSProtocol12 ||
        maximumVersion == kLC32TLSProtocol13) {
        ctx->maxProtocol = maximumVersion;
    } else if (maximumVersion == kSSLProtocolAll ||
               maximumVersion == kSSLProtocolUnknown) {
        ctx->maxProtocol = kLC32TLSProtocol13;
    } else {
        return errSecParam;
    }
    if (ctx->configured) {
        mbedtls_ssl_protocol_version maxVer = MBEDTLS_SSL_VERSION_TLS1_3;
        if (LC32SSLProtocolToMbedTLS(ctx->maxProtocol, &maxVer)) {
            mbedtls_ssl_conf_max_tls_version(&ctx->conf, maxVer);
        }
    }
    return noErr;
}

OSStatus SSLGetProtocolVersionMax(SSLContextRef context,
                                  SSLProtocol *version) {
    if (version) *version = kSSLProtocolUnknown;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !version) {
        return errSecParam;
    }
    *version = ctx->maxProtocol;
    return noErr;
}

OSStatus SSLSetProtocolVersionEnabled(SSLContextRef context,
                                      SSLProtocol protocol,
                                      Boolean enable) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (protocol == kTLSProtocol12) {
        if (enable) {
            ctx->minProtocol = kTLSProtocol12;
        } else {
            ctx->minProtocol = kLC32TLSProtocol13;
        }
        return noErr;
    }
    if (protocol == kLC32TLSProtocol13) {
        if (enable) {
            ctx->maxProtocol = kLC32TLSProtocol13;
        } else {
            ctx->maxProtocol = kTLSProtocol12;
        }
        return noErr;
    }
    if (protocol == kTLSProtocol1 ||
        protocol == kTLSProtocol1Only ||
        protocol == kTLSProtocol11 ||
        protocol == kSSLProtocol3 ||
        protocol == kSSLProtocol3Only) {
        if (enable) {
            ctx->minProtocol = kTLSProtocol12;
        }
        return noErr;
    }
    if (!enable) {
        return noErr;
    }
    return errSecParam;
}

OSStatus SSLGetProtocolVersionEnabled(SSLContextRef context,
                                      SSLProtocol protocol,
                                      Boolean *enable) {
    if (enable) *enable = false;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !enable) {
        return errSecParam;
    }
    if (protocol == kTLSProtocol12) {
        *enable = (ctx->minProtocol <= kTLSProtocol12 &&
                   ctx->maxProtocol >= kTLSProtocol12);
        return noErr;
    }
    if (protocol == kLC32TLSProtocol13) {
        *enable = (ctx->minProtocol <= kLC32TLSProtocol13 &&
                   ctx->maxProtocol >= kLC32TLSProtocol13);
        return noErr;
    }
    *enable = false;
    return noErr;
}

OSStatus SSLGetNegotiatedProtocolVersion(SSLContextRef context,
                                         SSLProtocol *version) {
    if (version) *version = kSSLProtocolUnknown;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !version) {
        return errSecParam;
    }
    if (!ctx->configured) {
        return noErr;
    }
    *version = LC32MbedTLSToSSLProtocol(
        mbedtls_ssl_get_version_number(&ctx->ssl));
    return noErr;
}

/* ---- Peer domain name (SNI) and peer ID ---- */

OSStatus SSLSetPeerDomainName(SSLContextRef context, const char *peerName,
                              size_t peerNameLength) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (peerNameLength > 0 && !peerName) {
        return errSecParam;
    }
    char *copy = NULL;
    if (peerNameLength > 0) {
        copy = (char *)malloc(peerNameLength + 1);
        if (!copy) {
            return errSecAllocate;
        }
        memcpy(copy, peerName, peerNameLength);
        copy[peerNameLength] = '\0';
    }
    free(ctx->peerDomainName);
    ctx->peerDomainName = copy;
    ctx->peerDomainNameLen = peerNameLength;
    if (ctx->configured) {
        int ret = mbedtls_ssl_set_hostname(&ctx->ssl, ctx->peerDomainName);
        if (ret != 0) {
            return LC32SSLMapMbedTLSError(ctx, ret);
        }
    }
    return noErr;
}

OSStatus SSLGetPeerDomainNameLength(SSLContextRef context, size_t *length) {
    if (length) *length = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !length) {
        return errSecParam;
    }
    *length = ctx->peerDomainNameLen;
    return noErr;
}

OSStatus SSLGetPeerDomainName(SSLContextRef context, char *peerName,
                              size_t *length) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !length) {
        if (length) *length = 0;
        return errSecParam;
    }
    if (!peerName || *length < ctx->peerDomainNameLen) {
        *length = ctx->peerDomainNameLen;
        return errSSLBufferOverflow;
    }
    if (ctx->peerDomainNameLen > 0) {
        memcpy(peerName, ctx->peerDomainName, ctx->peerDomainNameLen);
    }
    *length = ctx->peerDomainNameLen;
    return noErr;
}

OSStatus SSLCopyRequestedPeerNameLength(SSLContextRef context,
                                        size_t *length) {
    return SSLGetPeerDomainNameLength(context, length);
}

OSStatus SSLCopyRequestedPeerName(SSLContextRef context, char *peerName,
                                  size_t *length) {
    return SSLGetPeerDomainName(context, peerName, length);
}

OSStatus SSLSetPeerID(SSLContextRef context, const void *peerID,
                      size_t peerIDLength) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (peerIDLength > 0 && !peerID) {
        return errSecParam;
    }
    unsigned char *copy = NULL;
    if (peerIDLength > 0) {
        copy = (unsigned char *)malloc(peerIDLength);
        if (!copy) {
            return errSecAllocate;
        }
        memcpy(copy, peerID, peerIDLength);
    }
    free(ctx->peerID);
    ctx->peerID = copy;
    ctx->peerIDLen = peerIDLength;
    return noErr;
}

OSStatus SSLGetPeerID(SSLContextRef context, const void **peerID,
                      size_t *peerIDLength) {
    if (peerID) *peerID = NULL;
    if (peerIDLength) *peerIDLength = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !peerID || !peerIDLength) {
        return errSecParam;
    }
    *peerID = ctx->peerID;
    *peerIDLength = ctx->peerIDLen;
    return noErr;
}

/* ---- Ciphers ---- */

OSStatus SSLGetNumberSupportedCiphers(SSLContextRef context, size_t *count) {
    if (count) *count = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !count) {
        return errSecParam;
    }
    *count = LC32CountSupportedCiphers();
    return noErr;
}

OSStatus SSLGetSupportedCiphers(SSLContextRef context,
                                SSLCipherSuite *ciphers, size_t *count) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !ciphers || !count) {
        if (count) *count = 0;
        return errSecParam;
    }
    const int *list = mbedtls_ssl_list_ciphersuites();
    size_t supported = LC32CountSupportedCiphers();
    size_t capacity = *count;
    size_t toCopy = (capacity < supported) ? capacity : supported;
    for (size_t i = 0; i < toCopy; ++i) {
        ciphers[i] = (SSLCipherSuite)list[i];
    }
    *count = toCopy;
    return (capacity < supported) ? errSSLBufferOverflow : noErr;
}

OSStatus SSLSetEnabledCiphers(SSLContextRef context,
                              const SSLCipherSuite *ciphers,
                              size_t cipherCount) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (cipherCount > 0 && !ciphers) {
        return errSecParam;
    }
    if (cipherCount == 0) {
        free(ctx->enabledCiphers);
        ctx->enabledCiphers = NULL;
        ctx->enabledCipherCount = 0;
        return noErr;
    }

    int *filtered = (int *)calloc(cipherCount + 1, sizeof(int));
    if (!filtered) {
        return errSecAllocate;
    }
    size_t matched = 0;
    for (size_t i = 0; i < cipherCount; ++i) {
        int candidate = (int)ciphers[i];
        if (LC32CipherIsSupported(candidate)) {
            filtered[matched++] = candidate;
        }
    }
    if (matched == 0) {
        free(filtered);
        return errSecParam;
    }
    filtered[matched] = 0;

    free(ctx->enabledCiphers);
    ctx->enabledCiphers = filtered;
    ctx->enabledCipherCount = matched;
    if (ctx->configured) {
        mbedtls_ssl_conf_ciphersuites(&ctx->conf, ctx->enabledCiphers);
    }
    return noErr;
}

OSStatus SSLGetNumberEnabledCiphers(SSLContextRef context, size_t *count) {
    if (count) *count = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !count) {
        return errSecParam;
    }
    if (ctx->enabledCiphers && ctx->enabledCipherCount > 0) {
        *count = ctx->enabledCipherCount;
    } else {
        *count = LC32CountSupportedCiphers();
    }
    return noErr;
}

OSStatus SSLGetEnabledCiphers(SSLContextRef context,
                              SSLCipherSuite *ciphers, size_t *count) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !ciphers || !count) {
        if (count) *count = 0;
        return errSecParam;
    }
    if (!ctx->enabledCiphers || ctx->enabledCipherCount == 0) {
        return SSLGetSupportedCiphers(context, ciphers, count);
    }
    size_t capacity = *count;
    size_t toCopy = (capacity < ctx->enabledCipherCount)
        ? capacity : ctx->enabledCipherCount;
    for (size_t i = 0; i < toCopy; ++i) {
        ciphers[i] = (SSLCipherSuite)ctx->enabledCiphers[i];
    }
    *count = toCopy;
    return (capacity < ctx->enabledCipherCount) ? errSSLBufferOverflow : noErr;
}

OSStatus SSLGetNegotiatedCipher(SSLContextRef context,
                                SSLCipherSuite *cipher) {
    if (cipher) *cipher = SSL_NULL_WITH_NULL_NULL;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !cipher) {
        return errSecParam;
    }
    if (!ctx->configured) {
        return noErr;
    }
    int id = mbedtls_ssl_get_ciphersuite_id_from_ssl(&ctx->ssl);
    *cipher = (id > 0) ? (SSLCipherSuite)id : SSL_NULL_WITH_NULL_NULL;
    return noErr;
}

/* ---- Certificates, trust, and client auth ---- */

OSStatus SSLSetCertificate(SSLContextRef context, CFArrayRef certificates) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (!certificates) {
        if (ctx->ownCertificates) {
            CFRelease(ctx->ownCertificates);
            ctx->ownCertificates = NULL;
        }
        return noErr;
    }
    if (CFArrayGetCount(certificates) == 0) {
        return errSecParam;
    }
    /* Local SecIdentity private key export is not bridged in this runtime yet. */
    SecIdentityRef identity = (SecIdentityRef)CFArrayGetValueAtIndex(certificates, 0);
    SecKeyRef privateKey = NULL;
    OSStatus keyStatus = SecIdentityCopyPrivateKey(identity, &privateKey);
    if (privateKey) {
        CFRelease(privateKey);
    }
    if (keyStatus != noErr) {
        return keyStatus;
    }
    if (ctx->ownCertificates) {
        CFRelease(ctx->ownCertificates);
    }
    ctx->ownCertificates = CFArrayCreateCopy(kCFAllocatorDefault, certificates);
    return errSecUnimplemented;
}

OSStatus SSLSetEncryptionCertificate(SSLContextRef context,
                                     CFArrayRef certificates) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (!certificates) {
        if (ctx->encryptionCertificates) {
            CFRelease(ctx->encryptionCertificates);
            ctx->encryptionCertificates = NULL;
        }
        return noErr;
    }
    return errSecUnimplemented;
}

OSStatus SSLCopyPeerTrust(SSLContextRef context, SecTrustRef *trust) {
    if (trust) *trust = NULL;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !trust) {
        return errSecParam;
    }
    if (ctx->peerTrust) {
        CFRetain(ctx->peerTrust);
        *trust = ctx->peerTrust;
        return noErr;
    }
    if (!ctx->configured) {
        return errSecBadReq;
    }
    const mbedtls_x509_crt *peer = mbedtls_ssl_get_peer_cert(&ctx->ssl);
    if (!peer) {
        return errSSLBadCert;
    }
    SecTrustRef built = NULL;
    OSStatus status = LC32SSLBuildTrustFromChain(ctx, peer, &built);
    if (status == noErr && built) {
        ctx->peerTrust = built;
        CFRetain(ctx->peerTrust);
        *trust = ctx->peerTrust;
    }
    return status;
}

OSStatus SSLSetClientSideAuthenticate(SSLContextRef context,
                                      SSLAuthenticate auth) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    ctx->clientAuth = auth;
    if (ctx->configured && ctx->side == kSSLServerSide) {
        int mode = (auth == kAlwaysAuthenticate || auth == kTryAuthenticate)
            ? MBEDTLS_SSL_VERIFY_OPTIONAL
            : MBEDTLS_SSL_VERIFY_NONE;
        mbedtls_ssl_conf_authmode(&ctx->conf, mode);
    }
    return noErr;
}

OSStatus SSLAddDistinguishedName(SSLContextRef context,
                                 const void *name, size_t nameLength) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || (nameLength > 0 && !name)) {
        return errSecParam;
    }
    if (!ctx->distinguishedNames) {
        ctx->distinguishedNames = [[NSMutableArray alloc] init];
    }
    NSData *data = [[NSData alloc] initWithBytes:name length:nameLength];
    if (!data) {
        return errSecAllocate;
    }
    [ctx->distinguishedNames addObject:data];
    [data release];
    return noErr;
}

OSStatus SSLCopyDistinguishedNames(SSLContextRef context,
                                   CFArrayRef *names) {
    if (names) *names = NULL;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !names) {
        return errSecParam;
    }
    if (!ctx->distinguishedNames) {
        *names = CFArrayCreate(kCFAllocatorDefault, NULL, 0,
                               &kCFTypeArrayCallBacks);
        return *names ? noErr : errSecAllocate;
    }
    *names = CFArrayCreateCopy(kCFAllocatorDefault,
                               (CFArrayRef)ctx->distinguishedNames);
    return *names ? noErr : errSecAllocate;
}

OSStatus SSLGetClientCertificateState(SSLContextRef context,
                                      SSLClientCertificateState *state) {
    if (state) *state = kSSLClientCertNone;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !state) {
        return errSecParam;
    }
    *state = ctx->clientCertState;
    return noErr;
}

/* ---- Datagram (DTLS) unsupported stubs ---- */

OSStatus SSLSetDatagramHelloCookie(SSLContextRef context,
                                   const void *cookie,
                                   size_t cookieLength) {
    (void)context;
    (void)cookie;
    (void)cookieLength;
    return errSecUnimplemented;
}

OSStatus SSLSetMaxDatagramRecordSize(SSLContextRef context, size_t size) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    ctx->maxDatagramRecordSize = size;
    return noErr;
}

OSStatus SSLGetMaxDatagramRecordSize(SSLContextRef context, size_t *size) {
    if (size) *size = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !size) {
        return errSecParam;
    }
    *size = ctx->maxDatagramRecordSize;
    return noErr;
}

OSStatus SSLGetDatagramWriteSize(SSLContextRef context, size_t *size) {
    if (size) *size = 0;
    (void)context;
    return errSecUnimplemented;
}

/* ---- Handshake, Read, Write, Close ---- */

OSStatus SSLHandshake(SSLContextRef context) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    OSStatus cfgStatus = LC32SSLConfigureIfNeeded(ctx);
    if (cfgStatus != noErr) {
        return cfgStatus;
    }
    if (ctx->sessionState == kSSLClosed) {
        return errSSLClosedGraceful;
    }
    if (ctx->sessionState == kSSLConnected &&
        mbedtls_ssl_is_handshake_over(&ctx->ssl)) {
        return noErr;
    }

    ctx->sessionState = kSSLHandshake;
    while (!mbedtls_ssl_is_handshake_over(&ctx->ssl)) {
        ctx->lastIOStatus = noErr;
        int ret = mbedtls_ssl_handshake_step(&ctx->ssl);

        if (ctx->peerAuthPending && !ctx->peerAuthReported) {
            ctx->peerAuthPending = NO;
            ctx->peerAuthReported = YES;
            ctx->sessionState = kSSLHandshake;
            return errSSLPeerAuthCompleted;
        }
        if (ctx->verifyStatus != noErr) {
            ctx->sessionState = kSSLAborted;
            return ctx->verifyStatus;
        }
        if (ret == 0 || ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) {
            continue;
        }
        if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
            ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
            ctx->sessionState = kSSLHandshake;
            return errSSLWouldBlock;
        }
        ctx->sessionState = kSSLAborted;
        return LC32SSLMapMbedTLSError(ctx, ret);
    }

    if (ctx->side == kSSLServerSide &&
        ctx->clientAuth == kAlwaysAuthenticate &&
        !mbedtls_ssl_get_peer_cert(&ctx->ssl)) {
        ctx->sessionState = kSSLAborted;
        return errSSLBadCert;
    }
    if (mbedtls_ssl_get_peer_cert(&ctx->ssl)) {
        ctx->clientCertState = kSSLClientCertSent;
    }

    ctx->sessionState = kSSLConnected;
    return noErr;
}

OSStatus SSLReHandshake(SSLContextRef context) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (!ctx->configured || ctx->sessionState != kSSLConnected) {
        return errSecBadReq;
    }
    if (mbedtls_ssl_get_version_number(&ctx->ssl) == MBEDTLS_SSL_VERSION_TLS1_3) {
        return errSecUnimplemented;
    }
    ctx->peerAuthPending = NO;
    ctx->peerAuthReported = NO;
    ctx->verifyStatus = noErr;
    ctx->lastIOStatus = noErr;
    int ret = mbedtls_ssl_renegotiate(&ctx->ssl);
    if (ret == 0) {
        return noErr;
    }
    if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
        ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
        return errSSLWouldBlock;
    }
    return LC32SSLMapMbedTLSError(ctx, ret);
}

OSStatus SSLGetBufferedReadSize(SSLContextRef context, size_t *bufferSize) {
    if (bufferSize) *bufferSize = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx || !bufferSize) {
        return errSecParam;
    }
    if (!ctx->configured) {
        *bufferSize = 0;
        return noErr;
    }
    *bufferSize = mbedtls_ssl_get_bytes_avail(&ctx->ssl);
    return noErr;
}

OSStatus SSLRead(SSLContextRef context, void *data, size_t dataLength,
                 size_t *processed) {
    if (processed) *processed = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (dataLength > 0 && !data) {
        return errSecParam;
    }
    if (!ctx->configured) {
        return errSecBadReq;
    }
    if (ctx->sessionState == kSSLClosed) {
        return errSSLClosedGraceful;
    }
    if (ctx->sessionState != kSSLConnected) {
        return errSSLClosedAbort;
    }
    if (dataLength == 0) {
        return noErr;
    }

    size_t totalRead = 0;
    while (totalRead < dataLength) {
        ctx->lastIOStatus = noErr;
        int ret = mbedtls_ssl_read(&ctx->ssl,
                                   (unsigned char *)data + totalRead,
                                   dataLength - totalRead);
        if (ret > 0) {
            totalRead += (size_t)ret;
            if (processed) *processed = totalRead;
            continue;
        }
        if (ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) {
            continue;
        }
        if (ret == 0 || ret == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
            ctx->sessionState = kSSLClosed;
            if (processed) *processed = totalRead;
            return errSSLClosedGraceful;
        }
        if (ret == MBEDTLS_ERR_SSL_CONN_EOF) {
            ctx->sessionState = kSSLClosed;
            if (processed) *processed = totalRead;
            return errSSLClosedNoNotify;
        }
        if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
            ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (processed) *processed = totalRead;
            return errSSLWouldBlock;
        }
        if (processed) *processed = totalRead;
        return LC32SSLMapMbedTLSError(ctx, ret);
    }

    if (processed) *processed = totalRead;
    return noErr;
}

OSStatus SSLWrite(SSLContextRef context, const void *data,
                  size_t dataLength, size_t *processed) {
    if (processed) *processed = 0;
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (dataLength > 0 && !data) {
        return errSecParam;
    }
    if (!ctx->configured) {
        return errSecBadReq;
    }
    if (ctx->sessionState == kSSLClosed) {
        return errSSLClosedGraceful;
    }
    if (ctx->sessionState != kSSLConnected) {
        return errSSLClosedAbort;
    }
    if (dataLength == 0) {
        return noErr;
    }

    size_t totalWritten = 0;
    while (totalWritten < dataLength) {
        ctx->lastIOStatus = noErr;
        int ret = mbedtls_ssl_write(&ctx->ssl,
                                    (const unsigned char *)data + totalWritten,
                                    dataLength - totalWritten);
        if (ret > 0) {
            totalWritten += (size_t)ret;
            if (processed) *processed = totalWritten;
            continue;
        }
        if (ret == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET) {
            continue;
        }
        if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
            ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (processed) *processed = totalWritten;
            return errSSLWouldBlock;
        }
        if (processed) *processed = totalWritten;
        return LC32SSLMapMbedTLSError(ctx, ret);
    }

    if (processed) *processed = totalWritten;
    return noErr;
}

OSStatus SSLClose(SSLContextRef context) {
    LC32SSLContext *ctx = LC32SSLFromContext(context);
    if (!ctx) {
        return errSecParam;
    }
    if (ctx->sessionState == kSSLClosed) {
        return noErr;
    }
    if (ctx->configured && ctx->sessionState == kSSLConnected) {
        ctx->lastIOStatus = noErr;
        int ret = mbedtls_ssl_close_notify(&ctx->ssl);
        if (ret == MBEDTLS_ERR_SSL_WANT_READ ||
            ret == MBEDTLS_ERR_SSL_WANT_WRITE) {
            return errSSLWouldBlock;
        }
    }
    ctx->sessionState = kSSLClosed;
    return noErr;
}
