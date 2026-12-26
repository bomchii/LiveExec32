#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stubs for CoreBluetooth managers.
 * Reports PoweredOff without loading the host framework or triggering
 * Bluetooth permission aborts.  Compiled under MRC.
 */

enum {
    LC32CBManagerStatePoweredOff = 4,
    LC32CBManagerAuthorizationDenied = 2,
    LC32CBPeripheralManagerAuthorizationStatusDenied = 2,
};

@interface CBManager : NSObject

@property(nonatomic, readonly) NSInteger state;
@property(nonatomic, readonly) NSInteger authorization;

+ (NSInteger)authorization;

@end

@implementation CBManager

+ (NSInteger)authorization {
    return LC32CBManagerAuthorizationDenied;
}

- (NSInteger)authorization {
    return LC32CBManagerAuthorizationDenied;
}

- (NSInteger)state {
    return LC32CBManagerStatePoweredOff;
}

@end

@interface CBCentralManager : CBManager {
@private
    id _delegate;
    dispatch_queue_t _queue;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly) NSInteger state;
@property(nonatomic, readonly) BOOL isScanning;

+ (BOOL)supportsFeatures:(NSUInteger)features;
- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue;
- (instancetype)initWithDelegate:(id)delegate
                           queue:(dispatch_queue_t)queue
                         options:(NSDictionary *)options;
- (void)scanForPeripheralsWithServices:(NSArray *)serviceUUIDs
                               options:(NSDictionary *)options;
- (void)stopScan;
- (void)connectPeripheral:(id)peripheral options:(NSDictionary *)options;
- (void)cancelPeripheralConnection:(id)peripheral;
- (void)retrievePeripherals:(NSArray *)peripheralUUIDs;
- (void)retrieveConnectedPeripherals;
- (NSArray *)retrievePeripheralsWithIdentifiers:(NSArray *)identifiers;
- (NSArray *)retrieveConnectedPeripheralsWithServices:(NSArray *)serviceUUIDs;
- (void)registerForConnectionEventsWithOptions:(NSDictionary *)options;

@end

@implementation CBCentralManager

@synthesize delegate = _delegate;

+ (BOOL)supportsFeatures:(NSUInteger)features {
    (void)features;
    return NO;
}

- (void)lc32_notifyState {
    id delegate = _delegate;
    if(!delegate) return;
    SEL selector = @selector(centralManagerDidUpdateState:);
    if(![delegate respondsToSelector:selector]) return;
    dispatch_queue_t targetQueue = _queue ? _queue : dispatch_get_main_queue();
    dispatch_async(targetQueue, ^{
        if(self->_delegate == delegate && [delegate respondsToSelector:selector]) {
            [delegate performSelector:selector withObject:self];
        }
    });
}

- (instancetype)init {
    return [self initWithDelegate:nil queue:NULL options:nil];
}

- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    return [self initWithDelegate:delegate queue:queue options:nil];
}

- (instancetype)initWithDelegate:(id)delegate
                           queue:(dispatch_queue_t)queue
                         options:(NSDictionary *)options {
    (void)options;
    self = [super init];
    if(self) {
        _delegate = delegate;
        if(queue) {
            dispatch_retain(queue);
            _queue = queue;
        }
        [self lc32_notifyState];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    if(_queue) {
        dispatch_release(_queue);
        _queue = NULL;
    }
    [super dealloc];
}

- (NSInteger)state {
    return LC32CBManagerStatePoweredOff;
}

- (BOOL)isScanning {
    return NO;
}

- (void)scanForPeripheralsWithServices:(NSArray *)serviceUUIDs
                               options:(NSDictionary *)options {
    (void)serviceUUIDs;
    (void)options;
}

- (void)stopScan {
}

- (void)connectPeripheral:(id)peripheral options:(NSDictionary *)options {
    (void)peripheral;
    (void)options;
}

- (void)cancelPeripheralConnection:(id)peripheral {
    (void)peripheral;
}

- (void)retrievePeripherals:(NSArray *)peripheralUUIDs {
    (void)peripheralUUIDs;
}

- (void)retrieveConnectedPeripherals {
}

- (NSArray *)retrievePeripheralsWithIdentifiers:(NSArray *)identifiers {
    (void)identifiers;
    return @[];
}

- (NSArray *)retrieveConnectedPeripheralsWithServices:(NSArray *)serviceUUIDs {
    (void)serviceUUIDs;
    return @[];
}

- (void)registerForConnectionEventsWithOptions:(NSDictionary *)options {
    (void)options;
}

@end

@interface CBPeripheralManager : CBManager {
@private
    id _delegate;
    dispatch_queue_t _queue;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly) NSInteger state;
@property(nonatomic, readonly) BOOL isAdvertising;

+ (NSInteger)authorizationStatus;
- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue;
- (instancetype)initWithDelegate:(id)delegate
                           queue:(dispatch_queue_t)queue
                         options:(NSDictionary *)options;
- (void)startAdvertising:(NSDictionary *)advertisementData;
- (void)stopAdvertising;
- (void)setDesiredConnectionLatency:(NSInteger)latency forCentral:(id)central;
- (void)addService:(id)service;
- (void)removeService:(id)service;
- (void)removeAllServices;
- (void)respondToRequest:(id)request withResult:(NSInteger)result;
- (BOOL)updateValue:(NSData *)value
    forCharacteristic:(id)characteristic
 onSubscribedCentrals:(NSArray *)centrals;

@end

@implementation CBPeripheralManager

@synthesize delegate = _delegate;

+ (NSInteger)authorizationStatus {
    return LC32CBPeripheralManagerAuthorizationStatusDenied;
}

- (void)lc32_notifyState {
    id delegate = _delegate;
    if(!delegate) return;
    SEL selector = @selector(peripheralManagerDidUpdateState:);
    if(![delegate respondsToSelector:selector]) return;
    dispatch_queue_t targetQueue = _queue ? _queue : dispatch_get_main_queue();
    dispatch_async(targetQueue, ^{
        if(self->_delegate == delegate && [delegate respondsToSelector:selector]) {
            [delegate performSelector:selector withObject:self];
        }
    });
}

- (instancetype)init {
    return [self initWithDelegate:nil queue:NULL options:nil];
}

- (instancetype)initWithDelegate:(id)delegate queue:(dispatch_queue_t)queue {
    return [self initWithDelegate:delegate queue:queue options:nil];
}

- (instancetype)initWithDelegate:(id)delegate
                           queue:(dispatch_queue_t)queue
                         options:(NSDictionary *)options {
    (void)options;
    self = [super init];
    if(self) {
        _delegate = delegate;
        if(queue) {
            dispatch_retain(queue);
            _queue = queue;
        }
        [self lc32_notifyState];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    if(_queue) {
        dispatch_release(_queue);
        _queue = NULL;
    }
    [super dealloc];
}

- (NSInteger)state {
    return LC32CBManagerStatePoweredOff;
}

- (BOOL)isAdvertising {
    return NO;
}

- (void)startAdvertising:(NSDictionary *)advertisementData {
    (void)advertisementData;
}

- (void)stopAdvertising {
}

- (void)setDesiredConnectionLatency:(NSInteger)latency forCentral:(id)central {
    (void)latency;
    (void)central;
}

- (void)addService:(id)service {
    (void)service;
}

- (void)removeService:(id)service {
    (void)service;
}

- (void)removeAllServices {
}

- (void)respondToRequest:(id)request withResult:(NSInteger)result {
    (void)request;
    (void)result;
}

- (BOOL)updateValue:(NSData *)value
    forCharacteristic:(id)characteristic
 onSubscribedCentrals:(NSArray *)centrals {
    (void)value;
    (void)characteristic;
    (void)centrals;
    return NO;
}

@end
