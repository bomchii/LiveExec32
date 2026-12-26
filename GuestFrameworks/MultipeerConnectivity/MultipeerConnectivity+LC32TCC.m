#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe no-op stubs for MultipeerConnectivity advertising and
 * browsing classes so local-network TCC prompts/aborts are never triggered.
 * Compiled under MRC.
 */

@interface MCNearbyServiceAdvertiser : NSObject {
@private
    id _delegate;
    id _myPeerID;
    NSDictionary *_discoveryInfo;
    NSString *_serviceType;
    BOOL _isAdvertising;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly) id myPeerID;
@property(nonatomic, copy) NSDictionary *discoveryInfo;
@property(nonatomic, copy) NSString *serviceType;
@property(nonatomic, assign) BOOL isAdvertising;

- (instancetype)initWithPeer:(id)myPeerID
               discoveryInfo:(NSDictionary *)info
                 serviceType:(NSString *)serviceType;
- (void)startAdvertisingPeer;
- (void)stopAdvertisingPeer;

@end

@implementation MCNearbyServiceAdvertiser

@synthesize delegate = _delegate;
@synthesize myPeerID = _myPeerID;
@synthesize discoveryInfo = _discoveryInfo;
@synthesize serviceType = _serviceType;
@synthesize isAdvertising = _isAdvertising;

- (instancetype)initWithPeer:(id)myPeerID
               discoveryInfo:(NSDictionary *)info
                 serviceType:(NSString *)serviceType {
    self = [super init];
    if(self) {
        _myPeerID = [myPeerID retain];
        _discoveryInfo = [info copy];
        _serviceType = [serviceType copy];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [_myPeerID release];
    [_discoveryInfo release];
    [_serviceType release];
    [super dealloc];
}

- (void)startAdvertisingPeer {
    _isAdvertising = NO;
}

- (void)stopAdvertisingPeer {
    _isAdvertising = NO;
}

@end

@interface MCNearbyServiceBrowser : NSObject {
@private
    id _delegate;
    id _myPeerID;
    NSString *_serviceType;
    BOOL _isBrowsing;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly) id myPeerID;
@property(nonatomic, copy) NSString *serviceType;
@property(nonatomic, assign) BOOL isBrowsing;

- (instancetype)initWithPeer:(id)myPeerID
                 serviceType:(NSString *)serviceType;
- (void)startBrowsingForPeers;
- (void)stopBrowsingForPeers;
- (void)invitePeer:(id)peerID
         toSession:(id)session
       withContext:(NSData *)context
           timeout:(NSTimeInterval)timeout;

@end

@implementation MCNearbyServiceBrowser

@synthesize delegate = _delegate;
@synthesize myPeerID = _myPeerID;
@synthesize serviceType = _serviceType;
@synthesize isBrowsing = _isBrowsing;

- (instancetype)initWithPeer:(id)myPeerID
                 serviceType:(NSString *)serviceType {
    self = [super init];
    if(self) {
        _myPeerID = [myPeerID retain];
        _serviceType = [serviceType copy];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [_myPeerID release];
    [_serviceType release];
    [super dealloc];
}

- (void)startBrowsingForPeers {
    _isBrowsing = NO;
}

- (void)stopBrowsingForPeers {
    _isBrowsing = NO;
}

- (void)invitePeer:(id)peerID
         toSession:(id)session
       withContext:(NSData *)context
           timeout:(NSTimeInterval)timeout {
    (void)peerID;
    (void)session;
    (void)context;
    (void)timeout;
}

@end

@interface MCAdvertiserAssistant : NSObject {
@private
    id _delegate;
    id _session;
    NSDictionary *_discoveryInfo;
    NSString *_serviceType;
    BOOL _isAdvertising;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, retain) id session;
@property(nonatomic, copy) NSDictionary *discoveryInfo;
@property(nonatomic, copy) NSString *serviceType;
@property(nonatomic, assign) BOOL isAdvertising;

- (instancetype)initWithServiceType:(NSString *)serviceType
                      discoveryInfo:(NSDictionary *)info
                            session:(id)session;
- (void)start;
- (void)stop;

@end

@implementation MCAdvertiserAssistant

@synthesize delegate = _delegate;
@synthesize session = _session;
@synthesize discoveryInfo = _discoveryInfo;
@synthesize serviceType = _serviceType;
@synthesize isAdvertising = _isAdvertising;

- (instancetype)initWithServiceType:(NSString *)serviceType
                      discoveryInfo:(NSDictionary *)info
                            session:(id)session {
    self = [super init];
    if(self) {
        _serviceType = [serviceType copy];
        _discoveryInfo = [info copy];
        _session = [session retain];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [_session release];
    [_discoveryInfo release];
    [_serviceType release];
    [super dealloc];
}

- (void)start {
    _isAdvertising = NO;
}

- (void)stop {
    _isAdvertising = NO;
}

@end
