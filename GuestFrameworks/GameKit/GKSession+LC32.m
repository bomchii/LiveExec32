#import <Foundation/Foundation.h>
#import <GameKit/GameKit.h>
#import <dispatch/dispatch.h>

/*
 * Guest-only compatibility stubs for legacy GameKit Bluetooth/peer networking.
 * Never forward GKSession or GKPeerPickerController to the host: doing so
 * touches Bluetooth and triggers TCC SIGABRT on modern iOS.
 *
 * GameKit is compiled with:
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
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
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
}

- (NSTimeInterval)disconnectTimeout {
    return _disconnectTimeout;
}

- (void)setDisconnectTimeout:(NSTimeInterval)disconnectTimeout {
    _disconnectTimeout = disconnectTimeout;
}

- (instancetype)initWithSessionID:(NSString *)sessionID
                      displayName:(NSString *)name
                      sessionMode:(LC32GKSessionMode)mode {
    self = [super init];
    if(self) {
        _sessionID = [sessionID copy];
        _displayName = [name copy];
        _sessionMode = mode;
        _peerID = [@"0" copy];
        _available = NO;
        _busy = NO;
        _wifiEnabled = YES;
        _disconnectTimeout = 20.0;
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    _privateDelegate = nil;
    _dataReceiveHandler = nil;
    _dataReceiveContext = NULL;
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
}

- (NSArray *)peersWithConnectionState:(LC32GKPeerConnectionState)state {
    (void)state;
    return [NSArray array];
}

- (NSString *)displayNameForPeer:(NSString *)peerID {
    (void)peerID;
    return nil;
}

- (BOOL)sendData:(NSData *)data
         toPeers:(NSArray *)peers
    withDataMode:(LC32GKSendDataMode)mode
           error:(NSError **)error {
    (void)data;
    (void)peers;
    (void)mode;
    if(error) {
        *error = [NSError errorWithDomain:GKSessionErrorDomain
                                     code:30502
                                 userInfo:nil];
    }
    return NO;
}

- (BOOL)sendDataToAllPeers:(NSData *)data
              withDataMode:(LC32GKSendDataMode)mode
                     error:(NSError **)error {
    (void)data;
    (void)mode;
    if(error) {
        *error = [NSError errorWithDomain:GKSessionErrorDomain
                                     code:30502
                                 userInfo:nil];
    }
    return NO;
}

- (void)setDataReceiveHandler:(id)handler withContext:(void *)context {
    _dataReceiveHandler = handler;
    _dataReceiveContext = context;
}

- (void)connectToPeer:(NSString *)peerID withTimeout:(NSTimeInterval)timeout {
    (void)peerID;
    (void)timeout;
}

- (void)cancelConnectToPeer:(NSString *)peerID {
    (void)peerID;
}

- (BOOL)acceptConnectionFromPeer:(NSString *)peerID error:(NSError **)error {
    (void)peerID;
    if(error) {
        *error = [NSError errorWithDomain:GKSessionErrorDomain
                                     code:30502
                                 userInfo:nil];
    }
    return NO;
}

- (void)denyConnectionFromPeer:(NSString *)peerID {
    (void)peerID;
}

- (void)disconnectPeerFromAllPeers:(NSString *)peerID {
    (void)peerID;
}

- (void)disconnectFromAllPeers {
}

- (BOOL)isPeerBusy:(NSString *)peerID {
    (void)peerID;
    return NO;
}

@end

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

@implementation GKPeerPickerController {
@private
    LC32GKPeerPickerConnectionType _connectionTypesMask;
    id _delegate;
    BOOL _visible;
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

- (void)dealloc {
    _delegate = nil;
    [super dealloc];
}

- (void)show {
    _visible = NO;
    id delegate = _delegate;
    SEL cancelSelector = @selector(peerPickerControllerDidCancel:);
    if(delegate && [delegate respondsToSelector:cancelSelector]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(self->_delegate == delegate &&
               [delegate respondsToSelector:cancelSelector]) {
                [delegate performSelector:cancelSelector withObject:self];
            }
        });
    }
}

- (void)dismiss {
    _visible = NO;
}

@end

#pragma clang diagnostic pop
