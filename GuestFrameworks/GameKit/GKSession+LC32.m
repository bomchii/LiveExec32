#import <Foundation/Foundation.h>
#import <GameKit/GameKit.h>
#import <dispatch/dispatch.h>
#import <objc/message.h>
#import <objc/runtime.h>
#if __has_include(<CoreGraphics/CGGeometry.h>)
#import <CoreGraphics/CGGeometry.h>
#endif
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSAtomic.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

/*
 * Guest-only compatibility implementation for legacy GameKit peer networking.
 * Never forward GKSession or GKPeerPickerController to the host: doing so
 * touches Bluetooth and triggers TCC SIGABRT on modern iOS.
 *
 * Default (LC32_GKSESSION_LAN unset, 0, false, or no):
 *   Zero-socket offline stub with identical safe behavior.
 * Enabled (LC32_GKSESSION_LAN=1):
 *   Clean-room LAN Wi-Fi backend using UDP discovery beacons, framed TCP
 *   control/reliable data transport, and UDP unreliable datagrams.
 *
 * GameKit is compiled with manual retain/release (no ARC) and:
 *   -Xclang -disable-objc-default-synthesize-properties
 *   -Werror=objc-property-implementation
 * Every @property below therefore has explicit getter and setter methods.
 */

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#if __has_include(<GameKit/GKSession.h>)
typedef GKSessionMode LC32GKSessionMode;
typedef GKSendDataMode LC32GKSendDataMode;
typedef GKPeerConnectionState LC32GKPeerConnectionState;
#else
extern NSString *const GKSessionErrorDomain;
typedef int LC32GKSessionMode;
typedef int LC32GKSendDataMode;
typedef int LC32GKPeerConnectionState;

@interface GKSession : NSObject
@property (nonatomic, assign) id delegate;
@property (nonatomic, readonly) NSString *sessionID;
@property (nonatomic, readonly) NSString *displayName;
@property (nonatomic, readonly) LC32GKSessionMode sessionMode;
@property (nonatomic, readonly) NSString *peerID;
@property (nonatomic, assign, getter=isAvailable) BOOL available;
@property (nonatomic, assign, getter=isBusy) BOOL busy;
@property (nonatomic, assign) BOOL wifiEnabled;
@property (nonatomic, assign) NSTimeInterval disconnectTimeout;
@end
#endif

#if __has_include(<GameKit/GKPeerPickerController.h>)
typedef GKPeerPickerConnectionType LC32GKPeerPickerConnectionType;
#else
typedef NSUInteger LC32GKPeerPickerConnectionType;

@interface GKPeerPickerController : NSObject
@property (nonatomic, assign) LC32GKPeerPickerConnectionType connectionTypesMask;
@property (nonatomic, assign) id delegate;
@property (nonatomic, readonly, getter=isVisible) BOOL visible;
- (void)show;
- (void)dismiss;
@end
#endif

enum {
    LC32GKSessionModeServer = 0,
    LC32GKSessionModeClient = 1,
    LC32GKSessionModePeer = 2,
};

enum {
    LC32GKSendDataReliable = 0,
    LC32GKSendDataUnreliable = 1,
};

enum {
    LC32GKPeerStateAvailable = 0,
    LC32GKPeerStateUnavailable = 1,
    LC32GKPeerStateConnected = 2,
    LC32GKPeerStateDisconnected = 3,
    LC32GKPeerStateConnecting = 4,
};

enum {
    LC32GKSessionErrorConnectivity = 30502,
    LC32GKSessionErrorTimedOut = 30503,
};

enum {
    LC32GKFrameHello = 1,
    LC32GKFrameAccept = 2,
    LC32GKFrameDeny = 3,
    LC32GKFrameData = 4,
    LC32GKFrameBye = 5,
};

static const uint16_t kLC32DefaultBeaconPort = 49215;
static const uint8_t kLC32BeaconVersion = 1;
static const size_t kLC32BeaconHeaderSize = 20;
static const size_t kLC32MaxBeaconFieldLen = 64;
static const size_t kLC32FrameHeaderSize = 9;
static const uint32_t kLC32MaxFramePayload = 4u * 1024u * 1024u;
static const size_t kLC32MaxWriteBufferBytes = 8u * 1024u * 1024u;
static const size_t kLC32UDPDataHeaderSize = 12;
static const size_t kLC32MaxUDPDataPayload = 1400;
static const double kLC32BeaconIntervalSeconds = 1.5;
static const double kLC32MinDisconnectTimeout = 5.0;
static const double kLC32MaxDisconnectTimeout = 60.0;
static const void *kLC32GKIOQueueKey = &kLC32GKIOQueueKey;

typedef void (*LC32ReceiveDataFn)(id, SEL, NSData *, NSString *, GKSession *, void *);
typedef void (*LC32StateChangeFn)(id, SEL, GKSession *, NSString *, LC32GKPeerConnectionState);
typedef void (*LC32ConnRequestFn)(id, SEL, GKSession *, NSString *);
typedef void (*LC32ConnFailedFn)(id, SEL, GKSession *, NSString *, NSError *);
typedef id (*LC32PickerSessionFn)(id, SEL, id, LC32GKPeerPickerConnectionType);
typedef void (*LC32PickerConnectedFn)(id, SEL, id, NSString *, GKSession *);
typedef void (*LC32PickerCancelFn)(id, SEL, id);

static inline void LC32WriteBE16(uint8_t *dst, uint16_t value) {
    dst[0] = (uint8_t)((value >> 8) & 0xffu);
    dst[1] = (uint8_t)(value & 0xffu);
}

static inline uint16_t LC32ReadBE16(const uint8_t *src) {
    return (uint16_t)(((uint16_t)src[0] << 8) | (uint16_t)src[1]);
}

static inline void LC32WriteBE32(uint8_t *dst, uint32_t value) {
    dst[0] = (uint8_t)((value >> 24) & 0xffu);
    dst[1] = (uint8_t)((value >> 16) & 0xffu);
    dst[2] = (uint8_t)((value >> 8) & 0xffu);
    dst[3] = (uint8_t)(value & 0xffu);
}

static inline uint32_t LC32ReadBE32(const uint8_t *src) {
    return ((uint32_t)src[0] << 24) |
           ((uint32_t)src[1] << 16) |
           ((uint32_t)src[2] << 8) |
           (uint32_t)src[3];
}

static BOOL LC32GKSessionLANEnabled(void) {
    const char *env = getenv("LC32_GKSESSION_LAN");
    if(!env || env[0] == '\0') {
        return NO;
    }
    if(strcmp(env, "0") == 0 ||
       strcasecmp(env, "false") == 0 ||
       strcasecmp(env, "no") == 0) {
        return NO;
    }
    return YES;
}

static BOOL LC32GKSessionLoopbackEnabled(void) {
    const char *env = getenv("LC32_GKSESSION_LOOPBACK");
    if(!env || env[0] == '\0') {
        return NO;
    }
    if(strcmp(env, "0") == 0 ||
       strcasecmp(env, "false") == 0 ||
       strcasecmp(env, "no") == 0) {
        return NO;
    }
    return YES;
}

static uint16_t LC32GKSessionBeaconPort(void) {
    const char *env = getenv("LC32_GKSESSION_PORT");
    if(!env || env[0] == '\0') {
        return kLC32DefaultBeaconPort;
    }
    char *endptr = NULL;
    long parsed = strtol(env, &endptr, 10);
    if(endptr == env || (endptr && *endptr != '\0')) {
        return kLC32DefaultBeaconPort;
    }
    if(parsed < 1024) {
        parsed = 1024;
    } else if(parsed > 65535) {
        parsed = 65535;
    }
    return (uint16_t)parsed;
}

static BOOL LC32ModesCompatible(LC32GKSessionMode localMode, uint8_t remoteMode) {
    if(localMode == LC32GKSessionModeServer) {
        return remoteMode == (uint8_t)LC32GKSessionModeClient;
    }
    if(localMode == LC32GKSessionModeClient) {
        return remoteMode == (uint8_t)LC32GKSessionModeServer;
    }
    if(localMode == LC32GKSessionModePeer) {
        return remoteMode == (uint8_t)LC32GKSessionModePeer;
    }
    return NO;
}

static size_t LC32UTF8TruncatedLength(const char *bytes, size_t maxBytes) {
    if(!bytes) {
        return 0;
    }
    size_t len = strlen(bytes);
    if(len <= maxBytes) {
        return len;
    }
    size_t cut = maxBytes;
    while(cut > 0 && ((unsigned char)bytes[cut] & 0xC0u) == 0x80u) {
        cut--;
    }
    return cut;
}

static void LC32SetSocketNonBlocking(int fd) {
    int flags = fcntl(fd, F_GETFL, 0);
    if(flags >= 0) {
        (void)fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }
}

static void LC32ConfigureTCPSocket(int fd) {
    int yes = 1;
    LC32SetSocketNonBlocking(fd);
#ifdef SO_NOSIGPIPE
    (void)setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
#endif
    (void)setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    (void)setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &yes, sizeof(yes));
}

static void LC32CancelAndReleaseSource(dispatch_source_t *srcPtr, BOOL *resumedPtr) {
    dispatch_source_t src = srcPtr ? *srcPtr : NULL;
    if(!src) {
        return;
    }
    *srcPtr = NULL;
    BOOL resumed = resumedPtr ? *resumedPtr : YES;
    if(resumedPtr) {
        *resumedPtr = NO;
    }
    dispatch_source_cancel(src);
    if(!resumed) {
        dispatch_resume(src);
    }
    dispatch_release(src);
}

/*
 * Refcounted owner for a socket descriptor shared by one or two dispatch
 * sources (e.g. TCP read + write). close(fd) runs exactly once after every
 * attached dispatch source's cancel handler executes.
 */
typedef struct {
    int fd;
    volatile int32_t refs;
} LC32GKFDOwner;

static LC32GKFDOwner *LC32GKFDOwnerCreate(int fd) {
    LC32GKFDOwner *owner = (LC32GKFDOwner *)malloc(sizeof(LC32GKFDOwner));
    if(!owner) {
        return NULL;
    }
    owner->fd = fd;
    owner->refs = 0;
    return owner;
}

static void LC32GKFDOwnerAttach(LC32GKFDOwner *owner) {
    if(owner) {
        OSAtomicIncrement32Barrier(&owner->refs);
    }
}

static void LC32GKFDOwnerRelease(LC32GKFDOwner *owner) {
    if(!owner) {
        return;
    }
    if(OSAtomicDecrement32Barrier(&owner->refs) == 0) {
        if(owner->fd >= 0) {
            close(owner->fd);
            owner->fd = -1;
        }
        free(owner);
    }
}

static NSString *LC32GeneratePeerID(void) {
    char buf[9];
    uint32_t rnd = arc4random();
    snprintf(buf, sizeof(buf), "%08x", (unsigned int)rnd);
    return [[NSString alloc] initWithBytes:buf
                                    length:8
                                  encoding:NSASCIIStringEncoding];
}

static void LC32CopyPeerIDBytes(NSString *peerID, uint8_t outBytes[8]) {
    memset(outBytes, '0', 8);
    if(!peerID) {
        return;
    }
    const char *utf8 = [peerID UTF8String];
    if(!utf8) {
        return;
    }
    size_t len = strlen(utf8);
    if(len > 8) {
        len = 8;
    }
    memcpy(outBytes, utf8, len);
}

static NSData *LC32BuildTCPFrame(uint8_t type, const void *payload, uint32_t length) {
    if(length > kLC32MaxFramePayload) {
        return nil;
    }
    NSMutableData *frame = [NSMutableData dataWithLength:kLC32FrameHeaderSize + length];
    uint8_t *dst = (uint8_t *)[frame mutableBytes];
    dst[0] = 'L';
    dst[1] = 'C';
    dst[2] = 'G';
    dst[3] = 'P';
    dst[4] = type;
    LC32WriteBE32(dst + 5, length);
    if(length > 0 && payload) {
        memcpy(dst + kLC32FrameHeaderSize, payload, length);
    }
    return frame;
}

static void LC32BestEffortSendFrame(int fd, uint8_t type, const void *payload, uint32_t length) {
    if(fd < 0 || length > 128) {
        return;
    }
    uint8_t buf[kLC32FrameHeaderSize + 128];
    buf[0] = 'L';
    buf[1] = 'C';
    buf[2] = 'G';
    buf[3] = 'P';
    buf[4] = type;
    LC32WriteBE32(buf + 5, length);
    if(length > 0 && payload) {
        memcpy(buf + kLC32FrameHeaderSize, payload, length);
    }
    size_t total = kLC32FrameHeaderSize + length;
    (void)send(fd, buf, total, 0);
}

static NSError *LC32SessionError(NSInteger code) {
    return [NSError errorWithDomain:GKSessionErrorDomain
                               code:code
                           userInfo:nil];
}

/*
 * Internal peer state record. No @property declarations are used so this class
 * stays cleanly compatible with -disable-objc-default-synthesize-properties.
 */
@interface LC32GKPeer : NSObject {
@package
    NSString *_peerID;
    NSString *_displayName;
    uint32_t _ipv4Addr;
    uint16_t _tcpPort;
    uint16_t _udpPort;
    uint8_t _mode;
    LC32GKPeerConnectionState _state;
    CFAbsoluteTime _lastSeen;
    BOOL _hasBeacon;
    BOOL _isBusy;
    BOOL _isOutgoing;
    BOOL _waitingLocalAccept;
    BOOL _tcpConnected;
    BOOL _sentHello;

    int _tcpFD;
    dispatch_source_t _readSrc;
    dispatch_source_t _writeSrc;
    BOOL _writeSrcResumed;
    dispatch_source_t _connectTimer;

    NSMutableData *_readBuf;
    NSMutableData *_writeBuf;
    NSUInteger _writeOffset;
}
- (instancetype)initWithPeerID:(NSString *)peerID;
- (void)closeTCPAndTimer;
@end

@implementation LC32GKPeer

- (instancetype)initWithPeerID:(NSString *)peerID {
    self = [super init];
    if(self) {
        _peerID = [peerID copy];
        _displayName = [@"" copy];
        _state = LC32GKPeerStateAvailable;
        _tcpFD = -1;
        _readBuf = [[NSMutableData alloc] init];
        _writeBuf = [[NSMutableData alloc] init];
    }
    return self;
}

- (void)closeTCPAndTimer {
    LC32CancelAndReleaseSource(&_connectTimer, NULL);
    LC32CancelAndReleaseSource(&_readSrc, NULL);
    LC32CancelAndReleaseSource(&_writeSrc, &_writeSrcResumed);
    _tcpFD = -1;
    _tcpConnected = NO;
    _sentHello = NO;
    [_readBuf setLength:0];
    [_writeBuf setLength:0];
    _writeOffset = 0;
}

- (void)dealloc {
    [self closeTCPAndTimer];
    [_peerID release];
    [_displayName release];
    [_readBuf release];
    [_writeBuf release];
    [super dealloc];
}

@end

/*
 * Internal LAN networking engine owned by GKSession. Separating the engine
 * lets dispatch sources keep the engine alive while tearing down without
 * creating retain cycles on GKSession itself.
 */
@interface LC32GKSessEngine : NSObject {
@package
    pthread_mutex_t _callbackLock;
    GKSession *_owner;               /* assign, guarded by _callbackLock */
    id _ownerDelegate;               /* assign, guarded by _callbackLock */
    id _ownerPrivateDelegate;        /* assign, guarded by _callbackLock */
    id _ownerDataHandler;            /* assign, guarded by _callbackLock */
    void *_ownerDataContext;         /* guarded by _callbackLock */
    BOOL _invalidated;               /* guarded by _callbackLock */
    double _disconnectTimeout;       /* guarded by _callbackLock */

    NSString *_sessionID;            /* immutable copy */
    NSString *_displayName;          /* immutable copy */
    NSString *_peerID;               /* immutable copy */
    LC32GKSessionMode _sessionMode;
    uint16_t _beaconPort;
    BOOL _loopbackEnabled;

    dispatch_queue_t _ioQueue;
    BOOL _ioInvalidated;
    BOOL _discoveryRunning;

    int _beaconFD;
    dispatch_source_t _beaconReadSrc;
    dispatch_source_t _beaconTimer;

    int _tcpListenFD;
    dispatch_source_t _tcpListenSrc;
    uint16_t _tcpListenPort;

    int _udpDataFD;
    dispatch_source_t _udpDataReadSrc;
    uint16_t _udpDataPort;

    NSMutableDictionary *_peers;     /* peerID -> LC32GKPeer */
    NSMutableArray *_pendingConns;   /* temporary LC32GKPeer before HELLO */
}
- (instancetype)initWithOwner:(GKSession *)owner
                    sessionID:(NSString *)sessionID
                  displayName:(NSString *)displayName
                       peerID:(NSString *)peerID
                  sessionMode:(LC32GKSessionMode)mode;
- (void)updateDelegate:(id)delegate;
- (void)updatePrivateDelegate:(id)privateDelegate;
- (void)updateDataReceiveHandler:(id)handler context:(void *)context;
- (void)updateDisconnectTimeout:(NSTimeInterval)timeout;
- (void)setDiscoveryEnabled:(BOOL)enabled;
- (void)detachOwnerAndShutdown;
- (NSArray *)peersWithConnectionState:(LC32GKPeerConnectionState)state;
- (NSString *)displayNameForPeer:(NSString *)peerID;
- (BOOL)sendData:(NSData *)data
         toPeers:(NSArray *)peers
    withDataMode:(LC32GKSendDataMode)mode
           error:(NSError **)error;
- (BOOL)sendDataToAllPeers:(NSData *)data
              withDataMode:(LC32GKSendDataMode)mode
                     error:(NSError **)error;
- (void)connectToPeer:(NSString *)peerID withTimeout:(NSTimeInterval)timeout;
- (void)cancelConnectToPeer:(NSString *)peerID;
- (BOOL)acceptConnectionFromPeer:(NSString *)peerID error:(NSError **)error;
- (void)denyConnectionFromPeer:(NSString *)peerID;
- (void)disconnectPeerFromAllPeers:(NSString *)peerID;
- (void)disconnectFromAllPeers;
@end

@implementation LC32GKSessEngine

- (instancetype)initWithOwner:(GKSession *)owner
                    sessionID:(NSString *)sessionID
                  displayName:(NSString *)displayName
                       peerID:(NSString *)peerID
                  sessionMode:(LC32GKSessionMode)mode {
    self = [super init];
    if(self) {
        pthread_mutex_init(&_callbackLock, NULL);
        _owner = owner;
        _sessionID = sessionID ? [sessionID copy] : [@"" copy];
        _displayName = displayName ? [displayName copy] : [@"" copy];
        _peerID = [peerID copy];
        _sessionMode = mode;
        _beaconPort = LC32GKSessionBeaconPort();
        _loopbackEnabled = LC32GKSessionLoopbackEnabled();
        _disconnectTimeout = 20.0;
        _beaconFD = -1;
        _tcpListenFD = -1;
        _udpDataFD = -1;
        _peers = [[NSMutableDictionary alloc] init];
        _pendingConns = [[NSMutableArray alloc] init];
        _ioQueue = dispatch_queue_create("org.liveexec32.gksession.io",
                                         DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(_ioQueue, kLC32GKIOQueueKey, (void *)self, NULL);
    }
    return self;
}

- (void)dealloc {
    [self stopDiscoveryOnIOQueue];
    [self stopUDPDataOnIOQueue];
    [_pendingConns release];
    [_peers release];
    if(_ioQueue) {
        dispatch_release(_ioQueue);
        _ioQueue = NULL;
    }
    [_sessionID release];
    [_displayName release];
    [_peerID release];
    pthread_mutex_destroy(&_callbackLock);
    [super dealloc];
}

- (void)runSyncOnIOQueue:(dispatch_block_t)block {
    if(dispatch_get_specific(kLC32GKIOQueueKey) == (void *)self) {
        block();
    } else {
        dispatch_sync(_ioQueue, block);
    }
}

- (void)updateDelegate:(id)delegate {
    pthread_mutex_lock(&_callbackLock);
    _ownerDelegate = delegate;
    pthread_mutex_unlock(&_callbackLock);
}

- (void)updatePrivateDelegate:(id)privateDelegate {
    pthread_mutex_lock(&_callbackLock);
    _ownerPrivateDelegate = privateDelegate;
    pthread_mutex_unlock(&_callbackLock);
}

- (void)updateDataReceiveHandler:(id)handler context:(void *)context {
    pthread_mutex_lock(&_callbackLock);
    _ownerDataHandler = handler;
    _ownerDataContext = context;
    pthread_mutex_unlock(&_callbackLock);
}

- (void)updateDisconnectTimeout:(NSTimeInterval)timeout {
    pthread_mutex_lock(&_callbackLock);
    _disconnectTimeout = timeout;
    pthread_mutex_unlock(&_callbackLock);
}

- (double)clampedDisconnectTimeout {
    pthread_mutex_lock(&_callbackLock);
    double val = _disconnectTimeout;
    pthread_mutex_unlock(&_callbackLock);
    if(val < kLC32MinDisconnectTimeout) {
        val = kLC32MinDisconnectTimeout;
    } else if(val > kLC32MaxDisconnectTimeout) {
        val = kLC32MaxDisconnectTimeout;
    }
    return val;
}

- (void)notifyPeer:(NSString *)peerID didChangeState:(LC32GKPeerConnectionState)state {
    NSString *peerIDCopy = [peerID copy];
    if(!peerIDCopy) {
        return;
    }
    pthread_mutex_lock(&_callbackLock);
    BOOL invalid = _invalidated;
    GKSession *ownerPtr = _owner;
    id delegatePtr = _ownerDelegate;
    pthread_mutex_unlock(&_callbackLock);
    if(invalid || !ownerPtr || !delegatePtr) {
        [peerIDCopy release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&self->_callbackLock);
        BOOL stillValid = !self->_invalidated &&
                          self->_owner == ownerPtr &&
                          self->_ownerDelegate == delegatePtr;
        pthread_mutex_unlock(&self->_callbackLock);
        SEL sel = @selector(session:peer:didChangeState:);
        if(stillValid && [delegatePtr respondsToSelector:sel]) {
            ((LC32StateChangeFn)objc_msgSend)(delegatePtr, sel, ownerPtr, peerIDCopy, state);
        }
    });
    [peerIDCopy release];
}

- (void)notifyConnectionRequestFromPeer:(NSString *)peerID {
    NSString *peerIDCopy = [peerID copy];
    if(!peerIDCopy) {
        return;
    }
    pthread_mutex_lock(&_callbackLock);
    BOOL invalid = _invalidated;
    GKSession *ownerPtr = _owner;
    id delegatePtr = _ownerDelegate;
    pthread_mutex_unlock(&_callbackLock);
    if(invalid || !ownerPtr || !delegatePtr) {
        [peerIDCopy release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&self->_callbackLock);
        BOOL stillValid = !self->_invalidated &&
                          self->_owner == ownerPtr &&
                          self->_ownerDelegate == delegatePtr;
        pthread_mutex_unlock(&self->_callbackLock);
        SEL sel = @selector(session:didReceiveConnectionRequestFromPeer:);
        if(stillValid && [delegatePtr respondsToSelector:sel]) {
            ((LC32ConnRequestFn)objc_msgSend)(delegatePtr, sel, ownerPtr, peerIDCopy);
        }
    });
    [peerIDCopy release];
}

- (void)notifyConnectionFailedForPeer:(NSString *)peerID errorCode:(NSInteger)code {
    NSString *peerIDCopy = [peerID copy];
    if(!peerIDCopy) {
        return;
    }
    NSError *err = [LC32SessionError(code) retain];
    pthread_mutex_lock(&_callbackLock);
    BOOL invalid = _invalidated;
    GKSession *ownerPtr = _owner;
    id delegatePtr = _ownerDelegate;
    pthread_mutex_unlock(&_callbackLock);
    if(invalid || !ownerPtr || !delegatePtr) {
        [peerIDCopy release];
        [err release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&self->_callbackLock);
        BOOL stillValid = !self->_invalidated &&
                          self->_owner == ownerPtr &&
                          self->_ownerDelegate == delegatePtr;
        pthread_mutex_unlock(&self->_callbackLock);
        SEL sel = @selector(session:connectionWithPeerFailed:withError:);
        if(stillValid && [delegatePtr respondsToSelector:sel]) {
            ((LC32ConnFailedFn)objc_msgSend)(delegatePtr, sel, ownerPtr, peerIDCopy, err);
        }
    });
    [peerIDCopy release];
    [err release];
}

- (void)deliverData:(NSData *)data fromPeer:(NSString *)peerID {
    if(!data || !peerID) {
        return;
    }
    NSData *dataCopy = [data copy];
    NSString *peerIDCopy = [peerID copy];
    pthread_mutex_lock(&_callbackLock);
    BOOL invalid = _invalidated;
    GKSession *ownerPtr = _owner;
    id handlerPtr = _ownerDataHandler;
    void *ctx = _ownerDataContext;
    pthread_mutex_unlock(&_callbackLock);
    if(invalid || !ownerPtr || !handlerPtr) {
        [dataCopy release];
        [peerIDCopy release];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        pthread_mutex_lock(&self->_callbackLock);
        BOOL stillValid = !self->_invalidated &&
                          self->_owner == ownerPtr &&
                          self->_ownerDataHandler == handlerPtr &&
                          self->_ownerDataContext == ctx;
        pthread_mutex_unlock(&self->_callbackLock);
        SEL sel = @selector(receiveData:fromPeer:inSession:context:);
        if(stillValid && [handlerPtr respondsToSelector:sel]) {
            ((LC32ReceiveDataFn)objc_msgSend)(handlerPtr, sel, dataCopy, peerIDCopy, ownerPtr, ctx);
        }
    });
    [dataCopy release];
    [peerIDCopy release];
}

- (void)setDiscoveryEnabled:(BOOL)enabled {
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        if(enabled) {
            [self startUDPDataOnIOQueue];
            [self startDiscoveryOnIOQueue];
        } else {
            [self stopDiscoveryOnIOQueue];
        }
    });
}

- (void)detachOwnerAndShutdown {
    pthread_mutex_lock(&_callbackLock);
    _invalidated = YES;
    _owner = nil;
    _ownerDelegate = nil;
    _ownerPrivateDelegate = nil;
    _ownerDataHandler = nil;
    _ownerDataContext = NULL;
    pthread_mutex_unlock(&_callbackLock);

    dispatch_async(_ioQueue, ^{
        [self shutdownOnIOQueue];
    });
}

- (void)shutdownOnIOQueue {
    _ioInvalidated = YES;
    [self stopDiscoveryOnIOQueue];
    [self stopUDPDataOnIOQueue];
    for(LC32GKPeer *pending in _pendingConns) {
        [pending closeTCPAndTimer];
    }
    [_pendingConns removeAllObjects];
    NSArray *allPeers = [_peers allValues];
    for(LC32GKPeer *peer in allPeers) {
        if(peer->_tcpConnected && peer->_tcpFD >= 0) {
            LC32BestEffortSendFrame(peer->_tcpFD, LC32GKFrameBye, NULL, 0);
        }
        [peer closeTCPAndTimer];
    }
    [_peers removeAllObjects];
}

- (void)startUDPDataOnIOQueue {
    if(_udpDataFD >= 0 || _ioInvalidated) {
        return;
    }
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if(fd < 0) {
        NSLog(@"LC32 GKSession: UDP data socket() failed: %d", errno);
        return;
    }
    LC32SetSocketNonBlocking(fd);
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = 0;
    if(bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        NSLog(@"LC32 GKSession: UDP data bind() failed: %d", errno);
        close(fd);
        return;
    }
    socklen_t addrLen = sizeof(addr);
    if(getsockname(fd, (struct sockaddr *)&addr, &addrLen) < 0) {
        NSLog(@"LC32 GKSession: UDP data getsockname() failed: %d", errno);
        close(fd);
        return;
    }
    _udpDataFD = fd;
    _udpDataPort = ntohs(addr.sin_port);

    dispatch_source_t readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                       (uintptr_t)fd,
                                                       0,
                                                       _ioQueue);
    if(!readSrc) {
        close(fd);
        _udpDataFD = -1;
        _udpDataPort = 0;
        return;
    }
    dispatch_source_set_event_handler(readSrc, ^{
        [self handleUDPDataReadable];
    });
    dispatch_source_set_cancel_handler(readSrc, ^{
        close(fd);
    });
    _udpDataReadSrc = readSrc;
    dispatch_resume(readSrc);
}

- (void)stopUDPDataOnIOQueue {
    LC32CancelAndReleaseSource(&_udpDataReadSrc, NULL);
    _udpDataFD = -1;
    _udpDataPort = 0;
}

- (void)startTCPListenerOnIOQueue {
    if(_tcpListenFD >= 0 || _ioInvalidated) {
        return;
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if(fd < 0) {
        NSLog(@"LC32 GKSession: TCP listener socket() failed: %d", errno);
        return;
    }
    int yes = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    LC32ConfigureTCPSocket(fd);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = 0;
    if(bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        NSLog(@"LC32 GKSession: TCP listener bind() failed: %d", errno);
        close(fd);
        return;
    }
    if(listen(fd, 8) < 0) {
        NSLog(@"LC32 GKSession: TCP listener listen() failed: %d", errno);
        close(fd);
        return;
    }
    socklen_t addrLen = sizeof(addr);
    if(getsockname(fd, (struct sockaddr *)&addr, &addrLen) < 0) {
        NSLog(@"LC32 GKSession: TCP listener getsockname() failed: %d", errno);
        close(fd);
        return;
    }
    _tcpListenFD = fd;
    _tcpListenPort = ntohs(addr.sin_port);

    dispatch_source_t listenSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                         (uintptr_t)fd,
                                                         0,
                                                         _ioQueue);
    if(!listenSrc) {
        close(fd);
        _tcpListenFD = -1;
        _tcpListenPort = 0;
        return;
    }
    dispatch_source_set_event_handler(listenSrc, ^{
        [self handleTCPAccept];
    });
    dispatch_source_set_cancel_handler(listenSrc, ^{
        close(fd);
    });
    _tcpListenSrc = listenSrc;
    dispatch_resume(listenSrc);
}

- (void)startDiscoveryOnIOQueue {
    if(_discoveryRunning || _ioInvalidated) {
        return;
    }
    [self startTCPListenerOnIOQueue];
    if(_tcpListenFD < 0) {
        return;
    }
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if(fd < 0) {
        NSLog(@"LC32 GKSession: beacon socket() failed: %d", errno);
        LC32CancelAndReleaseSource(&_tcpListenSrc, NULL);
        _tcpListenFD = -1;
        _tcpListenPort = 0;
        return;
    }
    int yes = 1;
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
#ifdef SO_REUSEPORT
    (void)setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof(yes));
#endif
    (void)setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &yes, sizeof(yes));
    LC32SetSocketNonBlocking(fd);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(_beaconPort);
    if(bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        NSLog(@"LC32 GKSession: beacon bind(%u) failed: %d",
              (unsigned int)_beaconPort, errno);
        close(fd);
        LC32CancelAndReleaseSource(&_tcpListenSrc, NULL);
        _tcpListenFD = -1;
        _tcpListenPort = 0;
        return;
    }
    _beaconFD = fd;

    dispatch_source_t readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                       (uintptr_t)fd,
                                                       0,
                                                       _ioQueue);
    if(!readSrc) {
        close(fd);
        _beaconFD = -1;
        LC32CancelAndReleaseSource(&_tcpListenSrc, NULL);
        _tcpListenFD = -1;
        _tcpListenPort = 0;
        return;
    }
    dispatch_source_set_event_handler(readSrc, ^{
        [self handleBeaconReadable];
    });
    dispatch_source_set_cancel_handler(readSrc, ^{
        close(fd);
    });
    _beaconReadSrc = readSrc;
    dispatch_resume(readSrc);

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,
                                                     0,
                                                     0,
                                                     _ioQueue);
    if(timer) {
        uint64_t intervalNS = (uint64_t)(kLC32BeaconIntervalSeconds * (double)NSEC_PER_SEC);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, 0),
                                  intervalNS,
                                  (uint64_t)(100 * NSEC_PER_MSEC));
        dispatch_source_set_event_handler(timer, ^{
            [self handleBeaconTimerTick];
        });
        _beaconTimer = timer;
        dispatch_resume(timer);
    }

    _discoveryRunning = YES;
}

- (void)stopDiscoveryOnIOQueue {
    _discoveryRunning = NO;
    LC32CancelAndReleaseSource(&_beaconTimer, NULL);
    LC32CancelAndReleaseSource(&_beaconReadSrc, NULL);
    _beaconFD = -1;
    LC32CancelAndReleaseSource(&_tcpListenSrc, NULL);
    _tcpListenFD = -1;
    _tcpListenPort = 0;
}

- (void)handleBeaconTimerTick {
    if(_ioInvalidated || !_discoveryRunning) {
        return;
    }
    [self sendBeaconPacket];
    [self expireTimedOutPeers];
}

- (void)sendBeaconPacket {
    if(_beaconFD < 0 || _tcpListenPort == 0) {
        return;
    }
    const char *sidUTF8 = [_sessionID UTF8String];
    const char *nameUTF8 = [_displayName UTF8String];
    size_t sidLen = LC32UTF8TruncatedLength(sidUTF8, kLC32MaxBeaconFieldLen);
    size_t nameLen = LC32UTF8TruncatedLength(nameUTF8, kLC32MaxBeaconFieldLen);

    uint8_t pkt[kLC32BeaconHeaderSize + kLC32MaxBeaconFieldLen * 2];
    pkt[0] = 'L';
    pkt[1] = 'C';
    pkt[2] = 'G';
    pkt[3] = 'K';
    pkt[4] = kLC32BeaconVersion;
    pkt[5] = (uint8_t)_sessionMode;
    LC32WriteBE16(pkt + 6, _tcpListenPort);
    LC32WriteBE16(pkt + 8, _udpDataPort);
    LC32CopyPeerIDBytes(_peerID, pkt + 10);
    pkt[18] = (uint8_t)sidLen;
    pkt[19] = (uint8_t)nameLen;
    size_t offset = kLC32BeaconHeaderSize;
    if(sidLen > 0) {
        memcpy(pkt + offset, sidUTF8, sidLen);
        offset += sidLen;
    }
    if(nameLen > 0) {
        memcpy(pkt + offset, nameUTF8, nameLen);
        offset += nameLen;
    }

    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(_beaconPort);
    dst.sin_addr.s_addr = htonl(INADDR_BROADCAST);
    (void)sendto(_beaconFD, pkt, offset, 0, (struct sockaddr *)&dst, sizeof(dst));

    if(_loopbackEnabled) {
        dst.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        (void)sendto(_beaconFD, pkt, offset, 0, (struct sockaddr *)&dst, sizeof(dst));
    }
}

- (void)expireTimedOutPeers {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double timeout = [self clampedDisconnectTimeout];
    NSMutableArray *expiredIDs = nil;
    for(NSString *peerID in _peers) {
        LC32GKPeer *peer = [_peers objectForKey:peerID];
        if(!peer->_hasBeacon) {
            continue;
        }
        if(peer->_state == LC32GKPeerStateConnected ||
           peer->_state == LC32GKPeerStateConnecting ||
           peer->_waitingLocalAccept) {
            continue;
        }
        if((now - peer->_lastSeen) > timeout) {
            if(!expiredIDs) {
                expiredIDs = [NSMutableArray array];
            }
            [expiredIDs addObject:peerID];
        }
    }
    if(!expiredIDs) {
        return;
    }
    for(NSString *peerID in expiredIDs) {
        LC32GKPeer *peer = [_peers objectForKey:peerID];
        LC32GKPeerConnectionState prevState = peer ? peer->_state : LC32GKPeerStateAvailable;
        [peer closeTCPAndTimer];
        [_peers removeObjectForKey:peerID];
        if(prevState == LC32GKPeerStateConnected) {
            [self notifyPeer:peerID didChangeState:LC32GKPeerStateDisconnected];
        } else {
            [self notifyPeer:peerID didChangeState:LC32GKPeerStateUnavailable];
        }
    }
}

- (void)handleBeaconReadable {
    if(_ioInvalidated || _beaconFD < 0) {
        return;
    }
    uint8_t buf[512];
    for(;;) {
        struct sockaddr_in src;
        socklen_t srcLen = sizeof(src);
        ssize_t n = recvfrom(_beaconFD, buf, sizeof(buf), 0,
                             (struct sockaddr *)&src, &srcLen);
        if(n < 0) {
            if(errno == EINTR) {
                continue;
            }
            break;
        }
        if((size_t)n < kLC32BeaconHeaderSize) {
            continue;
        }
        if(buf[0] != 'L' || buf[1] != 'C' || buf[2] != 'G' || buf[3] != 'K') {
            continue;
        }
        if(buf[4] != kLC32BeaconVersion) {
            continue;
        }
        uint8_t remoteMode = buf[5];
        if(!LC32ModesCompatible(_sessionMode, remoteMode)) {
            continue;
        }
        uint16_t tcpPort = LC32ReadBE16(buf + 6);
        uint16_t udpPort = LC32ReadBE16(buf + 8);
        if(tcpPort == 0) {
            continue;
        }
        uint8_t sidLen = buf[18];
        uint8_t nameLen = buf[19];
        if(sidLen > kLC32MaxBeaconFieldLen || nameLen > kLC32MaxBeaconFieldLen) {
            continue;
        }
        if((size_t)n < kLC32BeaconHeaderSize + sidLen + nameLen) {
            continue;
        }

        NSString *remotePeerID = [[NSString alloc] initWithBytes:(buf + 10)
                                                          length:8
                                                        encoding:NSASCIIStringEncoding];
        if(!remotePeerID || remotePeerID.length != 8 || [remotePeerID isEqualToString:_peerID]) {
            [remotePeerID release];
            continue;
        }
        NSString *remoteSID = sidLen > 0
            ? [[NSString alloc] initWithBytes:(buf + kLC32BeaconHeaderSize)
                                       length:sidLen
                                     encoding:NSUTF8StringEncoding]
            : [@"" copy];
        if(!remoteSID || ![remoteSID isEqualToString:_sessionID]) {
            [remotePeerID release];
            [remoteSID release];
            continue;
        }
        [remoteSID release];

        NSString *remoteName = nameLen > 0
            ? [[NSString alloc] initWithBytes:(buf + kLC32BeaconHeaderSize + sidLen)
                                       length:nameLen
                                     encoding:NSUTF8StringEncoding]
            : [@"" copy];
        if(!remoteName) {
            remoteName = [@"" copy];
        }

        LC32GKPeer *peer = [_peers objectForKey:remotePeerID];
        BOOL newlyAvailable = NO;
        if(!peer) {
            peer = [[LC32GKPeer alloc] initWithPeerID:remotePeerID];
            [_peers setObject:peer forKey:remotePeerID];
            [peer release];
            newlyAvailable = YES;
        }
        peer->_lastSeen = CFAbsoluteTimeGetCurrent();
        peer->_hasBeacon = YES;
        peer->_mode = remoteMode;
        if(peer->_state != LC32GKPeerStateConnected &&
           peer->_state != LC32GKPeerStateConnecting &&
           !peer->_waitingLocalAccept) {
            peer->_ipv4Addr = src.sin_addr.s_addr;
            peer->_tcpPort = tcpPort;
            peer->_udpPort = udpPort;
        }
        if(remoteName.length > 0) {
            [peer->_displayName release];
            peer->_displayName = [remoteName copy];
        }
        [remoteName release];
        if(newlyAvailable) {
            peer->_state = LC32GKPeerStateAvailable;
            [self notifyPeer:remotePeerID didChangeState:LC32GKPeerStateAvailable];
        }
        [remotePeerID release];
    }
}

- (void)handleUDPDataReadable {
    if(_ioInvalidated || _udpDataFD < 0) {
        return;
    }
    uint8_t buf[2048];
    for(;;) {
        struct sockaddr_in src;
        socklen_t srcLen = sizeof(src);
        ssize_t n = recvfrom(_udpDataFD, buf, sizeof(buf), 0,
                             (struct sockaddr *)&src, &srcLen);
        if(n < 0) {
            if(errno == EINTR) {
                continue;
            }
            break;
        }
        if((size_t)n < kLC32UDPDataHeaderSize) {
            continue;
        }
        if(buf[0] != 'L' || buf[1] != 'C' || buf[2] != 'G' || buf[3] != 'U') {
            continue;
        }
        NSString *senderID = [[NSString alloc] initWithBytes:(buf + 4)
                                                      length:8
                                                    encoding:NSASCIIStringEncoding];
        if(!senderID) {
            continue;
        }
        LC32GKPeer *peer = [_peers objectForKey:senderID];
        if(peer &&
           peer->_state == LC32GKPeerStateConnected &&
           peer->_ipv4Addr == src.sin_addr.s_addr) {
            size_t payloadLen = (size_t)n - kLC32UDPDataHeaderSize;
            NSData *payload = [[NSData alloc] initWithBytes:(buf + kLC32UDPDataHeaderSize)
                                                     length:payloadLen];
            [self deliverData:payload fromPeer:senderID];
            [payload release];
        }
        [senderID release];
    }
}

- (void)attachTCPSourcesToPeer:(LC32GKPeer *)peer
                            fd:(int)fd
                    isOutgoing:(BOOL)isOutgoing {
    LC32GKFDOwner *owner = LC32GKFDOwnerCreate(fd);
    if(!owner) {
        close(fd);
        return;
    }
    peer->_tcpFD = fd;
    peer->_isOutgoing = isOutgoing;

    dispatch_source_t readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,
                                                       (uintptr_t)fd,
                                                       0,
                                                       _ioQueue);
    dispatch_source_t writeSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE,
                                                        (uintptr_t)fd,
                                                        0,
                                                        _ioQueue);
    if(!readSrc || !writeSrc) {
        if(readSrc) {
            LC32GKFDOwnerAttach(owner);
            dispatch_source_set_cancel_handler(readSrc, ^{
                LC32GKFDOwnerRelease(owner);
            });
            dispatch_source_cancel(readSrc);
            dispatch_resume(readSrc);
            dispatch_release(readSrc);
        }
        if(writeSrc) {
            LC32GKFDOwnerAttach(owner);
            dispatch_source_set_cancel_handler(writeSrc, ^{
                LC32GKFDOwnerRelease(owner);
            });
            dispatch_source_cancel(writeSrc);
            dispatch_resume(writeSrc);
            dispatch_release(writeSrc);
        }
        if(owner->refs == 0) {
            close(fd);
            free(owner);
        }
        peer->_tcpFD = -1;
        return;
    }

    LC32GKFDOwnerAttach(owner);
    dispatch_source_set_event_handler(readSrc, ^{
        [self handleTCPReadableForPeer:peer];
    });
    dispatch_source_set_cancel_handler(readSrc, ^{
        LC32GKFDOwnerRelease(owner);
    });

    LC32GKFDOwnerAttach(owner);
    dispatch_source_set_event_handler(writeSrc, ^{
        [self handleTCPWritableForPeer:peer];
    });
    dispatch_source_set_cancel_handler(writeSrc, ^{
        LC32GKFDOwnerRelease(owner);
    });

    peer->_readSrc = readSrc;
    peer->_writeSrc = writeSrc;
    peer->_writeSrcResumed = NO;
    dispatch_resume(readSrc);

    if(!peer->_tcpConnected) {
        peer->_writeSrcResumed = YES;
        dispatch_resume(writeSrc);
    }
}

- (void)handleTCPAccept {
    if(_ioInvalidated || _tcpListenFD < 0) {
        return;
    }
    for(;;) {
        struct sockaddr_in remoteAddr;
        socklen_t remoteLen = sizeof(remoteAddr);
        int clientFD = accept(_tcpListenFD, (struct sockaddr *)&remoteAddr, &remoteLen);
        if(clientFD < 0) {
            if(errno == EINTR) {
                continue;
            }
            break;
        }
        LC32ConfigureTCPSocket(clientFD);
        LC32GKPeer *pending = [[LC32GKPeer alloc] initWithPeerID:@""];
        pending->_ipv4Addr = remoteAddr.sin_addr.s_addr;
        pending->_tcpConnected = YES;
        [_pendingConns addObject:pending];
        [self attachTCPSourcesToPeer:pending fd:clientFD isOutgoing:NO];
        [pending release];
    }
}

- (BOOL)queueFrame:(uint8_t)type
           payload:(const void *)payload
            length:(uint32_t)length
           forPeer:(LC32GKPeer *)peer {
    if(!peer || peer->_tcpFD < 0 || !peer->_writeSrc) {
        return NO;
    }
    if(length > kLC32MaxFramePayload) {
        return NO;
    }
    NSData *frame = LC32BuildTCPFrame(type, payload, length);
    if(!frame) {
        return NO;
    }
    if(([peer->_writeBuf length] - peer->_writeOffset) + [frame length] > kLC32MaxWriteBufferBytes) {
        return NO;
    }
    [peer->_writeBuf appendData:frame];
    if(!peer->_writeSrcResumed) {
        peer->_writeSrcResumed = YES;
        dispatch_resume(peer->_writeSrc);
    }
    if(peer->_tcpConnected) {
        [self flushWriteBufferForPeer:peer];
    }
    return YES;
}

- (void)sendHelloForPeer:(LC32GKPeer *)peer {
    if(peer->_sentHello) {
        return;
    }
    const char *nameUTF8 = [_displayName UTF8String];
    size_t nameLen = LC32UTF8TruncatedLength(nameUTF8, kLC32MaxBeaconFieldLen);
    uint8_t payload[8 + kLC32MaxBeaconFieldLen];
    LC32CopyPeerIDBytes(_peerID, payload);
    if(nameLen > 0) {
        memcpy(payload + 8, nameUTF8, nameLen);
    }
    if([self queueFrame:LC32GKFrameHello
                payload:payload
                 length:(uint32_t)(8 + nameLen)
                forPeer:peer]) {
        peer->_sentHello = YES;
    }
}

- (void)flushWriteBufferForPeer:(LC32GKPeer *)peer {
    if(peer->_tcpFD < 0 || !peer->_writeSrc) {
        return;
    }
    const uint8_t *base = (const uint8_t *)[peer->_writeBuf bytes];
    NSUInteger total = [peer->_writeBuf length];
    while(peer->_writeOffset < total) {
        size_t remaining = (size_t)(total - peer->_writeOffset);
        ssize_t n = send(peer->_tcpFD, base + peer->_writeOffset, remaining, 0);
        if(n > 0) {
            peer->_writeOffset += (NSUInteger)n;
        } else if(n < 0 && errno == EINTR) {
            continue;
        } else if(n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            [self handlePeerTCPClosed:peer notifyFailure:peer->_isOutgoing && peer->_state == LC32GKPeerStateConnecting errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
    }
    if(peer->_writeOffset >= total) {
        [peer->_writeBuf setLength:0];
        peer->_writeOffset = 0;
        if(peer->_writeSrc && peer->_writeSrcResumed && peer->_tcpConnected) {
            peer->_writeSrcResumed = NO;
            dispatch_suspend(peer->_writeSrc);
        }
    }
}

- (void)handleTCPWritableForPeer:(LC32GKPeer *)peer {
    if(_ioInvalidated || peer->_tcpFD < 0) {
        return;
    }
    if(!peer->_tcpConnected) {
        int soErr = 0;
        socklen_t errLen = sizeof(soErr);
        if(getsockopt(peer->_tcpFD, SOL_SOCKET, SO_ERROR, &soErr, &errLen) < 0) {
            soErr = errno;
        }
        if(soErr != 0) {
            [self handlePeerTCPClosed:peer notifyFailure:YES errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
        peer->_tcpConnected = YES;
        if(peer->_isOutgoing) {
            [self sendHelloForPeer:peer];
        }
    }
    [self flushWriteBufferForPeer:peer];
}

- (void)handleTCPReadableForPeer:(LC32GKPeer *)peer {
    if(_ioInvalidated || peer->_tcpFD < 0) {
        return;
    }
    uint8_t chunk[16384];
    for(;;) {
        ssize_t n = recv(peer->_tcpFD, chunk, sizeof(chunk), 0);
        if(n > 0) {
            [peer->_readBuf appendBytes:chunk length:(NSUInteger)n];
        } else if(n == 0) {
            BOOL wasConnecting = peer->_isOutgoing && peer->_state == LC32GKPeerStateConnecting;
            [self handlePeerTCPClosed:peer
                        notifyFailure:wasConnecting
                            errorCode:LC32GKSessionErrorConnectivity];
            return;
        } else {
            if(errno == EINTR) {
                continue;
            }
            if(errno == EAGAIN || errno == EWOULDBLOCK) {
                break;
            }
            BOOL wasConnecting = peer->_isOutgoing && peer->_state == LC32GKPeerStateConnecting;
            [self handlePeerTCPClosed:peer
                        notifyFailure:wasConnecting
                            errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
    }

    LC32GKPeer *origPeer = [peer retain];
    NSUInteger bufLen = [origPeer->_readBuf length];
    NSUInteger cursor = 0;
    const uint8_t *base = (const uint8_t *)[origPeer->_readBuf bytes];
    LC32GKPeer *activePeer = origPeer;

    while(bufLen - cursor >= kLC32FrameHeaderSize) {
        const uint8_t *hdr = base + cursor;
        if(hdr[0] != 'L' || hdr[1] != 'C' || hdr[2] != 'G' || hdr[3] != 'P') {
            [self handlePeerTCPClosed:activePeer
                        notifyFailure:activePeer->_isOutgoing && activePeer->_state == LC32GKPeerStateConnecting
                            errorCode:LC32GKSessionErrorConnectivity];
            [origPeer release];
            return;
        }
        uint8_t type = hdr[4];
        uint32_t payloadLen = LC32ReadBE32(hdr + 5);
        if(payloadLen > kLC32MaxFramePayload) {
            [self handlePeerTCPClosed:activePeer
                        notifyFailure:activePeer->_isOutgoing && activePeer->_state == LC32GKPeerStateConnecting
                            errorCode:LC32GKSessionErrorConnectivity];
            [origPeer release];
            return;
        }
        if(bufLen - cursor < kLC32FrameHeaderSize + (NSUInteger)payloadLen) {
            break;
        }
        const uint8_t *payload = hdr + kLC32FrameHeaderSize;
        cursor += kLC32FrameHeaderSize + (NSUInteger)payloadLen;

        LC32GKPeer *nextPeer = [self handleFrameType:type
                                             payload:payload
                                              length:payloadLen
                                             forPeer:activePeer];
        if(!nextPeer || nextPeer->_tcpFD < 0) {
            [origPeer release];
            return;
        }
        if(nextPeer != activePeer) {
            /* HELLO promoted a pending socket onto an existing LC32GKPeer. */
            if(cursor < bufLen) {
                [nextPeer->_readBuf appendBytes:(base + cursor) length:(bufLen - cursor)];
            }
            [activePeer->_readBuf setLength:0];
            activePeer = nextPeer;
            base = (const uint8_t *)[activePeer->_readBuf bytes];
            bufLen = [activePeer->_readBuf length];
            cursor = 0;
        }
    }
    if(cursor > 0) {
        [activePeer->_readBuf replaceBytesInRange:NSMakeRange(0, cursor)
                                         withBytes:NULL
                                            length:0];
    }
    [origPeer release];
}

- (LC32GKPeer *)handleFrameType:(uint8_t)type
                        payload:(const uint8_t *)payload
                         length:(uint32_t)length
                        forPeer:(LC32GKPeer *)peer {
    switch(type) {
        case LC32GKFrameHello: {
            if(length < 8) {
                [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
                return nil;
            }
            NSString *remotePeerID = [[NSString alloc] initWithBytes:payload
                                                              length:8
                                                            encoding:NSASCIIStringEncoding];
            if(!remotePeerID || remotePeerID.length != 8 || [remotePeerID isEqualToString:_peerID]) {
                [remotePeerID release];
                [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
                return nil;
            }
            NSString *remoteName = length > 8
                ? [[NSString alloc] initWithBytes:(payload + 8)
                                           length:(length - 8)
                                         encoding:NSUTF8StringEncoding]
                : nil;

            BOOL isPending = [_pendingConns containsObject:peer];
            if(!isPending) {
                /* Unexpected HELLO on an already bound peer socket. */
                [remotePeerID release];
                [remoteName release];
                return peer;
            }

            LC32GKPeer *existing = [_peers objectForKey:remotePeerID];
            if(existing && existing->_state == LC32GKPeerStateConnected) {
                /* Duplicate connection while already connected. */
                [remotePeerID release];
                [remoteName release];
                [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
                return nil;
            }
            if(existing && existing->_tcpFD >= 0 && existing->_isOutgoing) {
                /* Tie-break simultaneous connects deterministically. */
                NSComparisonResult cmp = [_peerID compare:remotePeerID];
                if(cmp == NSOrderedAscending) {
                    [remotePeerID release];
                    [remoteName release];
                    [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
                    return nil;
                }
                [existing closeTCPAndTimer];
                existing->_isOutgoing = NO;
            }

            BOOL newlyAdded = NO;
            LC32GKPeer *target = existing;
            if(!target) {
                target = [[LC32GKPeer alloc] initWithPeerID:remotePeerID];
                target->_ipv4Addr = peer->_ipv4Addr;
                target->_state = LC32GKPeerStateAvailable;
                [_peers setObject:target forKey:remotePeerID];
                [target release];
                newlyAdded = YES;
            } else {
                if(target->_tcpFD >= 0) {
                    [target closeTCPAndTimer];
                }
                if(!target->_hasBeacon) {
                    target->_ipv4Addr = peer->_ipv4Addr;
                }
            }
            if(remoteName.length > 0) {
                [target->_displayName release];
                target->_displayName = [remoteName copy];
            }
            [remoteName release];

            /* Transfer TCP socket ownership from temporary pending peer to target. */
            target->_tcpFD = peer->_tcpFD;
            target->_readSrc = peer->_readSrc;
            target->_writeSrc = peer->_writeSrc;
            target->_writeSrcResumed = peer->_writeSrcResumed;
            target->_tcpConnected = YES;
            target->_isOutgoing = NO;
            target->_waitingLocalAccept = YES;
            peer->_tcpFD = -1;
            peer->_readSrc = NULL;
            peer->_writeSrc = NULL;
            peer->_writeSrcResumed = NO;

            dispatch_source_set_event_handler(target->_readSrc, ^{
                [self handleTCPReadableForPeer:target];
            });
            dispatch_source_set_event_handler(target->_writeSrc, ^{
                [self handleTCPWritableForPeer:target];
            });
            [_pendingConns removeObjectIdenticalTo:peer];

            if(newlyAdded) {
                [self notifyPeer:remotePeerID didChangeState:LC32GKPeerStateAvailable];
            }
            [self notifyConnectionRequestFromPeer:remotePeerID];
            [remotePeerID release];
            return target;
        }
        case LC32GKFrameAccept: {
            if(peer->_isOutgoing && peer->_state == LC32GKPeerStateConnecting) {
                LC32CancelAndReleaseSource(&peer->_connectTimer, NULL);
                peer->_state = LC32GKPeerStateConnected;
                [self notifyPeer:peer->_peerID didChangeState:LC32GKPeerStateConnected];
            }
            return peer;
        }
        case LC32GKFrameDeny: {
            if(peer->_isOutgoing && peer->_state == LC32GKPeerStateConnecting) {
                [self handlePeerTCPClosed:peer
                            notifyFailure:YES
                                errorCode:LC32GKSessionErrorConnectivity];
                return nil;
            }
            return peer;
        }
        case LC32GKFrameData: {
            if(peer->_state == LC32GKPeerStateConnected) {
                NSData *data = [[NSData alloc] initWithBytes:payload length:length];
                [self deliverData:data fromPeer:peer->_peerID];
                [data release];
            }
            return peer;
        }
        case LC32GKFrameBye: {
            [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
            return nil;
        }
        default: {
            [self handlePeerTCPClosed:peer notifyFailure:NO errorCode:LC32GKSessionErrorConnectivity];
            return nil;
        }
    }
}

- (void)handlePeerTCPClosed:(LC32GKPeer *)peer
              notifyFailure:(BOOL)notifyFailure
                  errorCode:(NSInteger)errorCode {
    if([_pendingConns containsObject:peer]) {
        [peer closeTCPAndTimer];
        [_pendingConns removeObjectIdenticalTo:peer];
        return;
    }
    NSString *peerID = [peer->_peerID copy];
    LC32GKPeerConnectionState prevState = peer->_state;
    BOOL hasBeacon = peer->_hasBeacon;
    [peer closeTCPAndTimer];
    peer->_isOutgoing = NO;
    peer->_waitingLocalAccept = NO;

    if(hasBeacon) {
        peer->_state = LC32GKPeerStateAvailable;
    } else {
        [_peers removeObjectForKey:peerID];
    }

    if(notifyFailure && prevState == LC32GKPeerStateConnecting) {
        [self notifyConnectionFailedForPeer:peerID errorCode:errorCode];
    }
    if(prevState == LC32GKPeerStateConnected) {
        [self notifyPeer:peerID didChangeState:LC32GKPeerStateDisconnected];
    } else if(!hasBeacon) {
        [self notifyPeer:peerID didChangeState:LC32GKPeerStateUnavailable];
    }
    [peerID release];
}

- (NSArray *)peersWithConnectionState:(LC32GKPeerConnectionState)state {
    __block NSArray *result = nil;
    [self runSyncOnIOQueue:^{
        NSMutableArray *list = [[NSMutableArray alloc] init];
        for(NSString *peerID in self->_peers) {
            LC32GKPeer *peer = [self->_peers objectForKey:peerID];
            if(peer->_state == state) {
                [list addObject:peerID];
            }
        }
        result = [[list copy] autorelease];
        [list release];
    }];
    return result ? result : [NSArray array];
}

- (NSString *)displayNameForPeer:(NSString *)peerID {
    if(!peerID.length) {
        return nil;
    }
    __block NSString *result = nil;
    [self runSyncOnIOQueue:^{
        LC32GKPeer *peer = [self->_peers objectForKey:peerID];
        if(peer && peer->_displayName.length > 0) {
            result = [[peer->_displayName copy] autorelease];
        }
    }];
    return result;
}

- (BOOL)sendData:(NSData *)data
         toPeers:(NSArray *)peers
    withDataMode:(LC32GKSendDataMode)mode
           error:(NSError **)error {
    if(!data) {
        if(error) {
            *error = LC32SessionError(LC32GKSessionErrorConnectivity);
        }
        return NO;
    }
    __block NSUInteger sentCount = 0;
    [self runSyncOnIOQueue:^{
        if(self->_ioInvalidated) {
            return;
        }
        NSArray *targets = peers;
        if(!targets) {
            return;
        }
        for(id item in targets) {
            if(![item isKindOfClass:[NSString class]]) {
                continue;
            }
            LC32GKPeer *peer = [self->_peers objectForKey:(NSString *)item];
            if(!peer || peer->_state != LC32GKPeerStateConnected) {
                continue;
            }
            if([self sendData:data toConnectedPeerOnIOQueue:peer mode:mode]) {
                sentCount++;
            }
        }
    }];
    if(sentCount > 0) {
        return YES;
    }
    if(error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return NO;
}

- (BOOL)sendDataToAllPeers:(NSData *)data
              withDataMode:(LC32GKSendDataMode)mode
                     error:(NSError **)error {
    if(!data) {
        if(error) {
            *error = LC32SessionError(LC32GKSessionErrorConnectivity);
        }
        return NO;
    }
    __block NSUInteger sentCount = 0;
    [self runSyncOnIOQueue:^{
        if(self->_ioInvalidated) {
            return;
        }
        NSArray *allPeers = [self->_peers allValues];
        for(LC32GKPeer *peer in allPeers) {
            if(peer->_state != LC32GKPeerStateConnected) {
                continue;
            }
            if([self sendData:data toConnectedPeerOnIOQueue:peer mode:mode]) {
                sentCount++;
            }
        }
    }];
    if(sentCount > 0) {
        return YES;
    }
    if(error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return NO;
}

- (BOOL)sendData:(NSData *)data
toConnectedPeerOnIOQueue:(LC32GKPeer *)peer
            mode:(LC32GKSendDataMode)mode {
    NSUInteger len = [data length];
    if(mode == LC32GKSendDataUnreliable &&
       len <= kLC32MaxUDPDataPayload &&
       _udpDataFD >= 0 &&
       peer->_udpPort != 0) {
        uint8_t pkt[kLC32UDPDataHeaderSize + kLC32MaxUDPDataPayload];
        pkt[0] = 'L';
        pkt[1] = 'C';
        pkt[2] = 'G';
        pkt[3] = 'U';
        LC32CopyPeerIDBytes(_peerID, pkt + 4);
        if(len > 0) {
            memcpy(pkt + kLC32UDPDataHeaderSize, [data bytes], len);
        }
        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        dst.sin_addr.s_addr = peer->_ipv4Addr;
        dst.sin_port = htons(peer->_udpPort);
        ssize_t n = sendto(_udpDataFD, pkt, kLC32UDPDataHeaderSize + len, 0,
                           (struct sockaddr *)&dst, sizeof(dst));
        return n >= 0;
    }
    if(len > kLC32MaxFramePayload) {
        return NO;
    }
    return [self queueFrame:LC32GKFrameData
                    payload:[data bytes]
                     length:(uint32_t)len
                    forPeer:peer];
}

- (void)connectToPeer:(NSString *)peerID withTimeout:(NSTimeInterval)timeout {
    if(!peerID.length) {
        return;
    }
    NSTimeInterval effectiveTimeout = timeout > 0.0 ? timeout : 20.0;
    if(effectiveTimeout < 1.0) {
        effectiveTimeout = 1.0;
    } else if(effectiveTimeout > 120.0) {
        effectiveTimeout = 120.0;
    }
    NSString *peerIDCopy = [peerID copy];
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        LC32GKPeer *peer = [self->_peers objectForKey:peerIDCopy];
        if(!peer || peer->_tcpPort == 0) {
            [self notifyConnectionFailedForPeer:peerIDCopy
                                      errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
        if(peer->_state == LC32GKPeerStateConnected ||
           peer->_state == LC32GKPeerStateConnecting) {
            return;
        }
        if(peer->_tcpFD >= 0) {
            [peer closeTCPAndTimer];
        }
        int fd = socket(AF_INET, SOCK_STREAM, 0);
        if(fd < 0) {
            [self notifyConnectionFailedForPeer:peerIDCopy
                                      errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
        LC32ConfigureTCPSocket(fd);

        struct sockaddr_in dst;
        memset(&dst, 0, sizeof(dst));
        dst.sin_family = AF_INET;
        dst.sin_addr.s_addr = peer->_ipv4Addr;
        dst.sin_port = htons(peer->_tcpPort);
        int rc = connect(fd, (struct sockaddr *)&dst, sizeof(dst));
        if(rc < 0 && errno != EINPROGRESS) {
            close(fd);
            [self notifyConnectionFailedForPeer:peerIDCopy
                                      errorCode:LC32GKSessionErrorConnectivity];
            return;
        }

        peer->_tcpConnected = (rc == 0);
        peer->_waitingLocalAccept = NO;
        peer->_state = LC32GKPeerStateConnecting;
        [self attachTCPSourcesToPeer:peer fd:fd isOutgoing:YES];
        if(peer->_tcpFD < 0) {
            peer->_state = peer->_hasBeacon ? LC32GKPeerStateAvailable : LC32GKPeerStateUnavailable;
            [self notifyConnectionFailedForPeer:peerIDCopy
                                      errorCode:LC32GKSessionErrorConnectivity];
            return;
        }
        if(peer->_tcpConnected) {
            [self sendHelloForPeer:peer];
        }

        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,
                                                         0,
                                                         0,
                                                         self->_ioQueue);
        if(timer) {
            uint64_t delayNS = (uint64_t)(effectiveTimeout * (double)NSEC_PER_SEC);
            dispatch_source_set_timer(timer,
                                      dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayNS),
                                      DISPATCH_TIME_FOREVER,
                                      (uint64_t)(50 * NSEC_PER_MSEC));
            dispatch_source_set_event_handler(timer, ^{
                if(!self->_ioInvalidated && peer->_state == LC32GKPeerStateConnecting) {
                    [self handlePeerTCPClosed:peer
                                notifyFailure:YES
                                    errorCode:LC32GKSessionErrorTimedOut];
                }
            });
            peer->_connectTimer = timer;
            dispatch_resume(timer);
        }

        [self notifyPeer:peerIDCopy didChangeState:LC32GKPeerStateConnecting];
    });
    [peerIDCopy release];
}

- (void)cancelConnectToPeer:(NSString *)peerID {
    if(!peerID.length) {
        return;
    }
    NSString *peerIDCopy = [peerID copy];
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        LC32GKPeer *peer = [self->_peers objectForKey:peerIDCopy];
        if(peer && (peer->_state == LC32GKPeerStateConnecting || peer->_waitingLocalAccept)) {
            if(peer->_tcpConnected && peer->_tcpFD >= 0) {
                LC32BestEffortSendFrame(peer->_tcpFD, LC32GKFrameBye, NULL, 0);
            }
            [peer closeTCPAndTimer];
            peer->_isOutgoing = NO;
            peer->_waitingLocalAccept = NO;
            if(peer->_hasBeacon) {
                peer->_state = LC32GKPeerStateAvailable;
                [self notifyPeer:peerIDCopy didChangeState:LC32GKPeerStateAvailable];
            } else {
                [self->_peers removeObjectForKey:peerIDCopy];
                [self notifyPeer:peerIDCopy didChangeState:LC32GKPeerStateUnavailable];
            }
        }
    });
    [peerIDCopy release];
}

- (BOOL)acceptConnectionFromPeer:(NSString *)peerID error:(NSError **)error {
    if(!peerID.length) {
        if(error) {
            *error = LC32SessionError(LC32GKSessionErrorConnectivity);
        }
        return NO;
    }
    __block BOOL accepted = NO;
    [self runSyncOnIOQueue:^{
        if(self->_ioInvalidated) {
            return;
        }
        LC32GKPeer *peer = [self->_peers objectForKey:peerID];
        if(!peer || !peer->_waitingLocalAccept || peer->_tcpFD < 0 || !peer->_readSrc) {
            return;
        }
        LC32CancelAndReleaseSource(&peer->_connectTimer, NULL);
        peer->_waitingLocalAccept = NO;
        peer->_state = LC32GKPeerStateConnected;
        uint8_t idBytes[8];
        LC32CopyPeerIDBytes(self->_peerID, idBytes);
        [self queueFrame:LC32GKFrameAccept payload:idBytes length:8 forPeer:peer];
        [self notifyPeer:peerID didChangeState:LC32GKPeerStateConnected];
        accepted = YES;
    }];
    if(!accepted && error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return accepted;
}

- (void)denyConnectionFromPeer:(NSString *)peerID {
    if(!peerID.length) {
        return;
    }
    NSString *peerIDCopy = [peerID copy];
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        LC32GKPeer *peer = [self->_peers objectForKey:peerIDCopy];
        if(peer && peer->_waitingLocalAccept) {
            if(peer->_tcpFD >= 0) {
                uint8_t idBytes[8];
                LC32CopyPeerIDBytes(self->_peerID, idBytes);
                LC32BestEffortSendFrame(peer->_tcpFD, LC32GKFrameDeny, idBytes, 8);
            }
            [peer closeTCPAndTimer];
            peer->_waitingLocalAccept = NO;
            if(peer->_hasBeacon) {
                peer->_state = LC32GKPeerStateAvailable;
            } else {
                [self->_peers removeObjectForKey:peerIDCopy];
                [self notifyPeer:peerIDCopy didChangeState:LC32GKPeerStateUnavailable];
            }
        }
    });
    [peerIDCopy release];
}

- (void)disconnectPeerOnIOQueue:(LC32GKPeer *)peer {
    NSString *peerID = [peer->_peerID copy];
    LC32GKPeerConnectionState prevState = peer->_state;
    BOOL hasBeacon = peer->_hasBeacon;
    if(peer->_tcpConnected && peer->_tcpFD >= 0) {
        LC32BestEffortSendFrame(peer->_tcpFD, LC32GKFrameBye, NULL, 0);
    }
    [peer closeTCPAndTimer];
    peer->_isOutgoing = NO;
    peer->_waitingLocalAccept = NO;
    if(hasBeacon) {
        peer->_state = LC32GKPeerStateAvailable;
    } else {
        [_peers removeObjectForKey:peerID];
    }
    if(prevState == LC32GKPeerStateConnected) {
        [self notifyPeer:peerID didChangeState:LC32GKPeerStateDisconnected];
    } else if(!hasBeacon && prevState == LC32GKPeerStateConnecting) {
        [self notifyPeer:peerID didChangeState:LC32GKPeerStateUnavailable];
    }
    [peerID release];
}

- (void)disconnectPeerFromAllPeers:(NSString *)peerID {
    if(!peerID.length) {
        return;
    }
    NSString *peerIDCopy = [peerID copy];
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        LC32GKPeer *peer = [self->_peers objectForKey:peerIDCopy];
        if(peer) {
            [self disconnectPeerOnIOQueue:peer];
        }
    });
    [peerIDCopy release];
}

- (void)disconnectFromAllPeers {
    dispatch_async(_ioQueue, ^{
        if(self->_ioInvalidated) {
            return;
        }
        NSArray *allPeers = [self->_peers allValues];
        for(LC32GKPeer *peer in allPeers) {
            if(peer->_tcpFD >= 0 ||
               peer->_state == LC32GKPeerStateConnected ||
               peer->_state == LC32GKPeerStateConnecting ||
               peer->_waitingLocalAccept) {
                [self disconnectPeerOnIOQueue:peer];
            }
        }
    });
}

@end

@implementation GKSession {
@private
    id _delegate;
    id _privateDelegate;
    NSString *_sessionID;
    NSString *_displayName;
    NSString *_peerID;
    LC32GKSessionMode _sessionMode;
    BOOL _available;
    BOOL _busy;
    BOOL _wifiEnabled;
    NSTimeInterval _disconnectTimeout;
    id _dataReceiveHandler;
    void *_dataReceiveContext;
    BOOL _lanEnabled;
    LC32GKSessEngine *_engine;
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
    [_engine updateDelegate:delegate];
}

- (NSString *)sessionID {
    return _sessionID;
}

- (NSString *)displayName {
    return _displayName;
}

- (LC32GKSessionMode)sessionMode {
    return _sessionMode;
}

- (NSString *)peerID {
    return _peerID;
}

- (BOOL)isAvailable {
    return _available;
}

- (void)setAvailable:(BOOL)available {
    _available = available;
    if(_engine) {
        [_engine setDiscoveryEnabled:(available && _wifiEnabled)];
    }
}

- (BOOL)isBusy {
    return _busy;
}

- (void)setBusy:(BOOL)busy {
    _busy = busy;
}

- (BOOL)wifiEnabled {
    return _wifiEnabled;
}

- (void)setWifiEnabled:(BOOL)wifiEnabled {
    _wifiEnabled = wifiEnabled;
    if(_engine) {
        [_engine setDiscoveryEnabled:(_available && wifiEnabled)];
    }
}

- (NSTimeInterval)disconnectTimeout {
    return _disconnectTimeout;
}

- (void)setDisconnectTimeout:(NSTimeInterval)disconnectTimeout {
    _disconnectTimeout = disconnectTimeout;
    [_engine updateDisconnectTimeout:disconnectTimeout];
}

- (instancetype)initWithSessionID:(NSString *)sessionID
                      displayName:(NSString *)name
                      sessionMode:(LC32GKSessionMode)mode {
    self = [super init];
    if(self) {
        _sessionID = [sessionID copy];
        _displayName = [name copy];
        _sessionMode = mode;
        _available = NO;
        _busy = NO;
        _wifiEnabled = YES;
        _disconnectTimeout = 20.0;
        _lanEnabled = LC32GKSessionLANEnabled();
        if(_lanEnabled) {
            _peerID = LC32GeneratePeerID();
            _engine = [[LC32GKSessEngine alloc] initWithOwner:self
                                                    sessionID:_sessionID
                                                  displayName:_displayName
                                                       peerID:_peerID
                                                  sessionMode:_sessionMode];
            [_engine updateDisconnectTimeout:_disconnectTimeout];
        } else {
            _peerID = [@"0" copy];
            _engine = nil;
        }
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    _privateDelegate = nil;
    _dataReceiveHandler = nil;
    _dataReceiveContext = NULL;
    if(_engine) {
        [_engine detachOwnerAndShutdown];
        [_engine release];
        _engine = nil;
    }
    [_sessionID release];
    [_displayName release];
    [_peerID release];
    [super dealloc];
}

- (id)privateDelegate {
    return _privateDelegate;
}

- (void)setPrivateDelegate:(id)privateDelegate {
    _privateDelegate = privateDelegate;
    [_engine updatePrivateDelegate:privateDelegate];
}

- (NSArray *)peersWithConnectionState:(LC32GKPeerConnectionState)state {
    if(_engine) {
        return [_engine peersWithConnectionState:state];
    }
    return [NSArray array];
}

- (NSString *)displayNameForPeer:(NSString *)peerID {
    if(_engine) {
        return [_engine displayNameForPeer:peerID];
    }
    return nil;
}

- (BOOL)sendData:(NSData *)data
         toPeers:(NSArray *)peers
    withDataMode:(LC32GKSendDataMode)mode
           error:(NSError **)error {
    if(_engine) {
        return [_engine sendData:data toPeers:peers withDataMode:mode error:error];
    }
    if(error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return NO;
}

- (BOOL)sendDataToAllPeers:(NSData *)data
              withDataMode:(LC32GKSendDataMode)mode
                     error:(NSError **)error {
    if(_engine) {
        return [_engine sendDataToAllPeers:data withDataMode:mode error:error];
    }
    if(error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return NO;
}

- (void)setDataReceiveHandler:(id)handler withContext:(void *)context {
    _dataReceiveHandler = handler;
    _dataReceiveContext = context;
    [_engine updateDataReceiveHandler:handler context:context];
}

- (void)connectToPeer:(NSString *)peerID withTimeout:(NSTimeInterval)timeout {
    if(_engine) {
        [_engine connectToPeer:peerID withTimeout:timeout];
    }
}

- (void)cancelConnectToPeer:(NSString *)peerID {
    if(_engine) {
        [_engine cancelConnectToPeer:peerID];
    }
}

- (BOOL)acceptConnectionFromPeer:(NSString *)peerID error:(NSError **)error {
    if(_engine) {
        return [_engine acceptConnectionFromPeer:peerID error:error];
    }
    if(error) {
        *error = LC32SessionError(LC32GKSessionErrorConnectivity);
    }
    return NO;
}

- (void)denyConnectionFromPeer:(NSString *)peerID {
    if(_engine) {
        [_engine denyConnectionFromPeer:peerID];
    }
}

- (void)disconnectPeerFromAllPeers:(NSString *)peerID {
    if(_engine) {
        [_engine disconnectPeerFromAllPeers:peerID];
    }
}

- (void)disconnectFromAllPeers {
    if(_engine) {
        [_engine disconnectFromAllPeers];
    }
}

- (BOOL)isPeerBusy:(NSString *)peerID {
    (void)peerID;
    return NO;
}

@end

static id LC32FindTopViewController(void) {
    Class appClass = NSClassFromString(@"UIApplication");
    if(!appClass || ![appClass respondsToSelector:@selector(sharedApplication)]) {
        return nil;
    }
    id app = [appClass performSelector:@selector(sharedApplication)];
    if(!app) {
        return nil;
    }
    id window = nil;
    if([app respondsToSelector:@selector(keyWindow)]) {
        window = [app performSelector:@selector(keyWindow)];
    }
    if(!window && [app respondsToSelector:@selector(windows)]) {
        id windows = [app performSelector:@selector(windows)];
        if([windows isKindOfClass:[NSArray class]]) {
            typedef BOOL (*LC32BoolFn)(id, SEL);
            for(id w in (NSArray *)windows) {
                BOOL hidden = NO;
                if([w respondsToSelector:@selector(isHidden)]) {
                    hidden = ((LC32BoolFn)objc_msgSend)(w, @selector(isHidden));
                }
                if(!hidden) {
                    window = w;
                    break;
                }
            }
        }
    }
    if(!window || ![window respondsToSelector:@selector(rootViewController)]) {
        return nil;
    }
    id vc = [window performSelector:@selector(rootViewController)];
    while(vc && [vc respondsToSelector:@selector(presentedViewController)]) {
        id presented = [vc performSelector:@selector(presentedViewController)];
        if(!presented || presented == vc) {
            break;
        }
        vc = presented;
    }
    return vc;
}

@implementation GKPeerPickerController {
@private
    LC32GKPeerPickerConnectionType _connectionTypesMask;
    id _delegate;
    BOOL _visible;
    GKSession *_session;
    id _presentedAlert;
    dispatch_source_t _pollTimer;
    NSUInteger _generation;
    NSUInteger _pollTicks;
}

- (LC32GKPeerPickerConnectionType)connectionTypesMask {
    return _connectionTypesMask;
}

- (void)setConnectionTypesMask:(LC32GKPeerPickerConnectionType)connectionTypesMask {
    _connectionTypesMask = connectionTypesMask;
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}

- (BOOL)isVisible {
    return _visible;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        _connectionTypesMask = 0;
        _visible = NO;
    }
    return self;
}

- (void)stopPolling {
    LC32CancelAndReleaseSource(&_pollTimer, NULL);
    _pollTicks = 0;
}

- (void)dealloc {
    _generation++;
    [self stopPolling];
    _delegate = nil;
    [_presentedAlert release];
    _presentedAlert = nil;
    [_session release];
    _session = nil;
    [super dealloc];
}

- (void)notifyDidCancel {
    id delegate = _delegate;
    SEL cancelSelector = @selector(peerPickerControllerDidCancel:);
    if(delegate && [delegate respondsToSelector:cancelSelector]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(self->_delegate == delegate &&
               [delegate respondsToSelector:cancelSelector]) {
                ((LC32PickerCancelFn)objc_msgSend)(delegate, cancelSelector, self);
            }
        });
    }
}

- (void)dismissPresentedAlertOnly {
    if(!_presentedAlert) {
        return;
    }
    id alert = _presentedAlert;
    _presentedAlert = nil;
    SEL dismissSel = @selector(dismissViewControllerAnimated:completion:);
    if([alert respondsToSelector:dismissSel]) {
        typedef void (*LC32DismissFn)(id, SEL, BOOL, void (^)(void));
        ((LC32DismissFn)objc_msgSend)(alert, dismissSel, YES, nil);
    }
    [alert release];
}

- (void)beginPollingConnectionToPeer:(NSString *)peerID generation:(NSUInteger)gen {
    [self stopPolling];
    if(!_session || !peerID.length) {
        [self dismiss];
        [self notifyDidCancel];
        return;
    }
    [_session connectToPeer:peerID withTimeout:20.0];
    NSString *peerIDCopy = [peerID copy];
    _pollTicks = 0;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,
                                                     0,
                                                     0,
                                                     dispatch_get_main_queue());
    if(!timer) {
        [peerIDCopy release];
        [self dismiss];
        [self notifyDidCancel];
        return;
    }
    __block GKPeerPickerController *weakSelf = self;
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
                              (uint64_t)(200 * NSEC_PER_MSEC),
                              (uint64_t)(50 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(timer, ^{
        GKPeerPickerController *picker = weakSelf;
        if(!picker || picker->_generation != gen || !picker->_session) {
            return;
        }
        picker->_pollTicks++;
        NSArray *connected = [picker->_session peersWithConnectionState:LC32GKPeerStateConnected];
        if([connected containsObject:peerIDCopy]) {
            GKSession *session = [picker->_session retain];
            id delegate = picker->_delegate;
            [picker stopPolling];
            picker->_visible = NO;
            [picker dismissPresentedAlertOnly];
            [picker->_session release];
            picker->_session = nil;
            SEL connectedSel = @selector(peerPickerController:didConnectPeer:toSession:);
            if(delegate && [delegate respondsToSelector:connectedSel]) {
                ((LC32PickerConnectedFn)objc_msgSend)(delegate, connectedSel, picker, peerIDCopy, session);
            }
            [session release];
            return;
        }
        if(picker->_pollTicks >= 105) {
            [picker stopPolling];
            picker->_visible = NO;
            [picker dismissPresentedAlertOnly];
            [picker->_session release];
            picker->_session = nil;
            [picker notifyDidCancel];
        }
    });
    _pollTimer = timer;
    dispatch_resume(timer);
    [peerIDCopy release];
}

- (void)presentPeerSheetForGeneration:(NSUInteger)gen {
    if(gen != _generation || !_visible || !_session) {
        return;
    }
    Class alertClass = NSClassFromString(@"UIAlertController");
    Class actionClass = NSClassFromString(@"UIAlertAction");
    id topVC = LC32FindTopViewController();
    SEL alertFactorySel = @selector(alertControllerWithTitle:message:preferredStyle:);
    SEL actionFactorySel = @selector(actionWithTitle:style:handler:);
    SEL addActionSel = @selector(addAction:);
    SEL presentSel = @selector(presentViewController:animated:completion:);
    if(!alertClass || !actionClass || !topVC ||
       ![alertClass respondsToSelector:alertFactorySel] ||
       ![actionClass respondsToSelector:actionFactorySel] ||
       ![topVC respondsToSelector:presentSel]) {
        [self dismiss];
        [self notifyDidCancel];
        return;
    }

    typedef id (*LC32AlertCtrlFn)(id, SEL, NSString *, NSString *, NSInteger);
    typedef id (*LC32AlertActionFn)(id, SEL, NSString *, NSInteger, void (^)(id));
    typedef void (*LC32AddActionFn)(id, SEL, id);
    typedef void (*LC32PresentFn)(id, SEL, id, BOOL, void (^)(void));

    NSArray *peers = [_session peersWithConnectionState:LC32GKPeerStateAvailable];
    NSString *message = peers.count > 0
        ? @"Select a nearby LAN peer:"
        : @"No LAN peers discovered yet.";
    id alert = ((LC32AlertCtrlFn)objc_msgSend)(alertClass,
                                               alertFactorySel,
                                               @"Connect to Peer",
                                               message,
                                               0 /* UIAlertControllerStyleActionSheet */);
    if(!alert || ![alert respondsToSelector:addActionSel]) {
        [self dismiss];
        [self notifyDidCancel];
        return;
    }

    /* Configure popover anchor if running on iPad so ActionSheet never throws. */
    if([alert respondsToSelector:@selector(popoverPresentationController)]) {
        id popover = [alert performSelector:@selector(popoverPresentationController)];
        if(popover && [topVC respondsToSelector:@selector(view)]) {
            id view = [topVC performSelector:@selector(view)];
            if(view && [popover respondsToSelector:@selector(setSourceView:)]) {
                [popover performSelector:@selector(setSourceView:) withObject:view];
            }
#if __has_include(<CoreGraphics/CGGeometry.h>)
            if([popover respondsToSelector:@selector(setSourceRect:)]) {
                typedef void (*LC32SetRectFn)(id, SEL, CGRect);
                ((LC32SetRectFn)objc_msgSend)(popover, @selector(setSourceRect:), CGRectMake(0, 0, 1, 1));
            }
#endif
            if([popover respondsToSelector:@selector(setPermittedArrowDirections:)]) {
                typedef void (*LC32SetUIntFn)(id, SEL, NSUInteger);
                ((LC32SetUIntFn)objc_msgSend)(popover, @selector(setPermittedArrowDirections:), 0);
            }
        }
    }

    __block GKPeerPickerController *weakSelf = self;
    for(NSString *peerID in peers) {
        NSString *name = [_session displayNameForPeer:peerID];
        NSString *title = name.length > 0
            ? [NSString stringWithFormat:@"%@ (%@)", name, peerID]
            : peerID;
        NSString *selectedPeerID = [peerID copy];
        id peerAction = ((LC32AlertActionFn)objc_msgSend)(actionClass,
                                                          actionFactorySel,
                                                          title,
                                                          0 /* UIAlertActionStyleDefault */,
                                                          ^(id action) {
            (void)action;
            GKPeerPickerController *picker = weakSelf;
            if(!picker || picker->_generation != gen) {
                return;
            }
            [picker->_presentedAlert release];
            picker->_presentedAlert = nil;
            [picker beginPollingConnectionToPeer:selectedPeerID generation:gen];
        });
        [selectedPeerID release];
        if(peerAction) {
            ((LC32AddActionFn)objc_msgSend)(alert, addActionSel, peerAction);
        }
    }

    id refreshAction = ((LC32AlertActionFn)objc_msgSend)(actionClass,
                                                         actionFactorySel,
                                                         @"Refresh",
                                                         0 /* UIAlertActionStyleDefault */,
                                                         ^(id action) {
        (void)action;
        GKPeerPickerController *picker = weakSelf;
        if(!picker || picker->_generation != gen) {
            return;
        }
        [picker->_presentedAlert release];
        picker->_presentedAlert = nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            [picker presentPeerSheetForGeneration:gen];
        });
    });
    if(refreshAction) {
        ((LC32AddActionFn)objc_msgSend)(alert, addActionSel, refreshAction);
    }

    id cancelAction = ((LC32AlertActionFn)objc_msgSend)(actionClass,
                                                        actionFactorySel,
                                                        @"Cancel",
                                                        1 /* UIAlertActionStyleCancel */,
                                                        ^(id action) {
        (void)action;
        GKPeerPickerController *picker = weakSelf;
        if(!picker || picker->_generation != gen) {
            return;
        }
        [picker->_presentedAlert release];
        picker->_presentedAlert = nil;
        [picker dismiss];
        [picker notifyDidCancel];
    });
    if(cancelAction) {
        ((LC32AddActionFn)objc_msgSend)(alert, addActionSel, cancelAction);
    }

    [_presentedAlert release];
    _presentedAlert = [alert retain];
    ((LC32PresentFn)objc_msgSend)(topVC, presentSel, alert, YES, nil);
}

- (void)show {
    if(!LC32GKSessionLANEnabled()) {
        _visible = NO;
        [self notifyDidCancel];
        return;
    }

    _generation++;
    NSUInteger gen = _generation;
    [self stopPolling];
    [self dismissPresentedAlertOnly];

    GKSession *session = nil;
    id delegate = _delegate;
    SEL sessionForTypeSel = @selector(peerPickerController:sessionForConnectionType:);
    if(delegate && [delegate respondsToSelector:sessionForTypeSel]) {
        LC32GKPeerPickerConnectionType connType = _connectionTypesMask ? _connectionTypesMask : 2;
        id returned = ((LC32PickerSessionFn)objc_msgSend)(delegate,
                                                          sessionForTypeSel,
                                                          self,
                                                          connType);
        if([returned isKindOfClass:[GKSession class]]) {
            session = (GKSession *)returned;
        }
    }
    if(!session) {
        NSString *hostName = [[NSProcessInfo processInfo] hostName];
        session = [[[GKSession alloc] initWithSessionID:nil
                                            displayName:hostName
                                            sessionMode:LC32GKSessionModePeer] autorelease];
    }

    [_session release];
    _session = [session retain];
    [_session setAvailable:YES];
    _visible = YES;

    NSArray *existingPeers = [_session peersWithConnectionState:LC32GKPeerStateAvailable];
    if(existingPeers.count > 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self presentPeerSheetForGeneration:gen];
        });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(400 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            [self presentPeerSheetForGeneration:gen];
        });
    }
}

- (void)dismiss {
    _generation++;
    [self stopPolling];
    _visible = NO;
    [self dismissPresentedAlertOnly];
    [_session release];
    _session = nil;
}

@end

#pragma clang diagnostic pop
