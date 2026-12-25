#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <Security/SecureTransport.h>
#import <Security/Security.h>

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

/* TLS 1.3 protocol value not declared in the iOS 10.3 SDK. */
static const SSLProtocol kTestTLSProtocol13 = (SSLProtocol)10;

/* Legacy API declarations removed from modern headers. */
extern OSStatus SSLNewContext(Boolean isServer, SSLContextRef *contextPtr);
extern OSStatus SSLDisposeContext(SSLContextRef context);
extern OSStatus SSLSetProtocolVersionEnabled(SSLContextRef context,
                                             SSLProtocol protocol,
                                             Boolean enable);
extern OSStatus SSLGetProtocolVersionEnabled(SSLContextRef context,
                                             SSLProtocol protocol,
                                             Boolean *enable);

static int report(const char *name, BOOL passed, OSStatus status) {
    printf("%s: %s (%d)\n", name, passed ? "PASS" : "FAIL", (int)status);
    return passed;
}

static OSStatus socketReadFunc(SSLConnectionRef connection,
                               void *data,
                               size_t *dataLength) {
    int fd = (int)(intptr_t)connection;
    size_t requested = *dataLength;
    if (requested == 0) {
        return noErr;
    }
    ssize_t n = recv(fd, data, requested, 0);
    if (n > 0) {
        *dataLength = (size_t)n;
        return noErr;
    }
    *dataLength = 0;
    if (n == 0) {
        return errSSLClosedGraceful;
    }
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
        return errSSLWouldBlock;
    }
    return errSSLClosedAbort;
}

static OSStatus socketWriteFunc(SSLConnectionRef connection,
                                const void *data,
                                size_t *dataLength) {
    int fd = (int)(intptr_t)connection;
    size_t requested = *dataLength;
    if (requested == 0) {
        return noErr;
    }
    ssize_t n = send(fd, data, requested, 0);
    if (n >= 0) {
        *dataLength = (size_t)n;
        return noErr;
    }
    *dataLength = 0;
    if (errno == EAGAIN || errno == EWOULDBLOCK) {
        return errSSLWouldBlock;
    }
    return errSSLClosedAbort;
}

static BOOL containsBytes(const unsigned char *haystack, size_t hlen,
                          const char *needle) {
    size_t nlen = strlen(needle);
    if (nlen == 0 || hlen < nlen) {
        return NO;
    }
    for (size_t i = 0; i + nlen <= hlen; ++i) {
        if (memcmp(haystack + i, needle, nlen) == 0) {
            return YES;
        }
    }
    return NO;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    int passed = 1;

    @autoreleasepool {
        CFTypeID sslTypeID = SSLContextGetTypeID();
        SSLContextRef ctx = SSLCreateContext(
            kCFAllocatorDefault, kSSLClientSide, kSSLStreamType);
        BOOL createdOK = (sslTypeID != 0 && ctx != NULL &&
                          CFGetTypeID(ctx) == sslTypeID);
        passed &= report("ssl-create-and-typeid", createdOK,
                         createdOK ? noErr : errSSLInternal);
        if (!ctx) {
            return 1;
        }

        SSLSessionState state = kSSLAborted;
        OSStatus st = SSLGetSessionState(ctx, &state);
        passed &= report("ssl-initial-state-idle",
                         st == noErr && state == kSSLIdle, st);

        SSLProtocol minVer = kSSLProtocolUnknown;
        SSLProtocol maxVer = kSSLProtocolUnknown;
        st = SSLGetProtocolVersionMin(ctx, &minVer);
        passed &= report("ssl-default-min-tls12",
                         st == noErr && minVer == kTLSProtocol12, st);
        st = SSLGetProtocolVersionMax(ctx, &maxVer);
        passed &= report("ssl-default-max-tls13",
                         st == noErr && maxVer == kTestTLSProtocol13, st);

        Boolean tls13Enabled = false;
        st = SSLSetProtocolVersionEnabled(ctx, kTestTLSProtocol13, false);
        OSStatus st2 = SSLGetProtocolVersionEnabled(ctx, kTestTLSProtocol13,
                                                    &tls13Enabled);
        passed &= report("ssl-protocol-enabled-toggle",
                         st == noErr && st2 == noErr && !tls13Enabled, st);
        (void)SSLSetProtocolVersionEnabled(ctx, kTestTLSProtocol13, true);

        const char *host = "loopback.lc32.test";
        st = SSLSetPeerDomainName(ctx, host, strlen(host));
        size_t hostLen = 0;
        st2 = SSLGetPeerDomainNameLength(ctx, &hostLen);
        char hostBuf[64] = {0};
        size_t bufLen = sizeof(hostBuf);
        OSStatus st3 = SSLGetPeerDomainName(ctx, hostBuf, &bufLen);
        passed &= report("ssl-peer-domain-name",
                         st == noErr && st2 == noErr && st3 == noErr &&
                         hostLen == strlen(host) && bufLen == strlen(host) &&
                         memcmp(hostBuf, host, hostLen) == 0, st);

        Boolean optVal = false;
        st = SSLSetSessionOption(ctx, kSSLSessionOptionBreakOnServerAuth, true);
        st2 = SSLGetSessionOption(ctx, kSSLSessionOptionBreakOnServerAuth,
                                  &optVal);
        passed &= report("ssl-session-option",
                         st == noErr && st2 == noErr && optVal, st);

        size_t numSupported = 0;
        st = SSLGetNumberSupportedCiphers(ctx, &numSupported);
        passed &= report("ssl-supported-ciphers-nonzero",
                         st == noErr && numSupported > 0, st);

        SSLCipherSuite *ciphers =
            (SSLCipherSuite *)calloc(numSupported ? numSupported : 1,
                                     sizeof(SSLCipherSuite));
        size_t fetched = numSupported;
        st = SSLGetSupportedCiphers(ctx, ciphers, &fetched);
        st2 = (fetched > 0) ? SSLSetEnabledCiphers(ctx, ciphers, 1)
                            : errSSLInternal;
        size_t numEnabled = 0;
        st3 = SSLGetNumberEnabledCiphers(ctx, &numEnabled);
        passed &= report("ssl-set-enabled-ciphers",
                         st == noErr && st2 == noErr && st3 == noErr &&
                         numEnabled == 1, st2);
        free(ciphers);

        /* Reset cipher filter to default before generating ClientHello. */
        (void)SSLSetEnabledCiphers(ctx, NULL, 0);

        size_t buffered = 99;
        st = SSLGetBufferedReadSize(ctx, &buffered);
        passed &= report("ssl-buffered-read-zero",
                         st == noErr && buffered == 0, st);

        /* Non-blocking socketpair loopback: verify real TLS ClientHello + SNI. */
        int fds[2] = {-1, -1};
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, fds) == 0) {
            int flags = fcntl(fds[0], F_GETFL, 0);
            fcntl(fds[0], F_SETFL, flags | O_NONBLOCK);
            flags = fcntl(fds[1], F_GETFL, 0);
            fcntl(fds[1], F_SETFL, flags | O_NONBLOCK);

            st = SSLSetIOFuncs(ctx, socketReadFunc, socketWriteFunc);
            st2 = SSLSetConnection(ctx, (SSLConnectionRef)(intptr_t)fds[0]);
            SSLConnectionRef gotConn = NULL;
            st3 = SSLGetConnection(ctx, &gotConn);
            passed &= report("ssl-io-and-connection",
                             st == noErr && st2 == noErr && st3 == noErr &&
                             gotConn == (SSLConnectionRef)(intptr_t)fds[0], st);

            st = SSLHandshake(ctx);
            passed &= report("ssl-handshake-would-block",
                             st == errSSLWouldBlock, st);

            unsigned char wire[4096];
            ssize_t wireLen = recv(fds[1], wire, sizeof(wire), 0);
            BOOL looksLikeClientHello =
                (wireLen > 40 && wire[0] == 0x16 && wire[1] == 0x03 &&
                 wire[5] == 0x01 &&
                 containsBytes(wire, (size_t)wireLen, host));
            passed &= report("ssl-client-hello-with-sni",
                             looksLikeClientHello,
                             looksLikeClientHello ? noErr : errSSLProtocol);

            size_t processed = 123;
            char dummy[8] = {0};
            st = SSLRead(ctx, dummy, sizeof(dummy), &processed);
            passed &= report("ssl-read-before-connect-fails",
                             st != noErr && processed == 0, st);

            st = SSLClose(ctx);
            st2 = SSLGetSessionState(ctx, &state);
            passed &= report("ssl-close-transitions-closed",
                             st == noErr && st2 == noErr &&
                             state == kSSLClosed, st);

            close(fds[0]);
            close(fds[1]);
        } else {
            passed &= report("ssl-socketpair", NO, errno);
        }

        CFRelease(ctx);

        /* Verify legacy SSLNewContext / SSLDisposeContext wrappers. */
        SSLContextRef legacyCtx = NULL;
        st = SSLNewContext(false, &legacyCtx);
        BOOL legacyOK = (st == noErr && legacyCtx != NULL &&
                         CFGetTypeID(legacyCtx) == sslTypeID);
        OSStatus disp = legacyCtx ? SSLDisposeContext(legacyCtx) : errSecParam;
        passed &= report("ssl-legacy-new-dispose",
                         legacyOK && disp == noErr, st);
    }

    printf("security_securetransport: %s\n", passed ? "PASS" : "FAIL");
    return passed ? 0 : 1;
}
