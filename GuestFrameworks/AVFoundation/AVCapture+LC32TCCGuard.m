#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility guards for AVCaptureDevice,
 * AVCaptureSession, and AVCaptureDeviceInput.  Reports denied camera/mic
 * authorization and no available capture devices without touching host
 * capture hardware or triggering TCC aborts.  AVAudioPlayer, AVAssetReader,
 * AVPlayer, and AVAudioSession remain forwarded untouched.
 * Compiled under MRC.
 */

enum {
    LC32AVAuthorizationStatusDenied = 2,
    LC32AVErrorApplicationIsNotAuthorizedToUseDevice = -11852,
};

static NSError *LC32AVCaptureDeniedError(void) {
    return [NSError errorWithDomain:@"AVFoundationErrorDomain"
                               code:LC32AVErrorApplicationIsNotAuthorizedToUseDevice
                           userInfo:@{
        NSLocalizedDescriptionKey:
            @"This application is not authorized to use the capture device"
    }];
}

@interface AVCaptureDevice : NSObject

+ (NSArray *)devices;
+ (NSArray *)devicesWithMediaType:(NSString *)mediaType;
+ (id)defaultDeviceWithMediaType:(NSString *)mediaType;
+ (id)defaultDeviceWithDeviceType:(NSString *)deviceType
                        mediaType:(NSString *)mediaType
                         position:(NSInteger)position;
+ (id)deviceWithUniqueID:(NSString *)deviceUniqueID;
+ (NSInteger)authorizationStatusForMediaType:(NSString *)mediaType;
+ (void)requestAccessForMediaType:(NSString *)mediaType
                completionHandler:(void (^)(BOOL granted))handler;

@property(nonatomic, readonly) NSString *uniqueID;
@property(nonatomic, readonly) NSString *modelID;
@property(nonatomic, readonly) NSString *localizedName;
@property(nonatomic, readonly) NSInteger position;
@property(nonatomic, readonly, getter=isConnected) BOOL connected;
@property(nonatomic, readonly, getter=isSuspended) BOOL suspended;
@property(nonatomic, readonly) BOOL hasFlash;
@property(nonatomic, readonly, getter=isFlashAvailable) BOOL flashAvailable;
@property(nonatomic, readonly) BOOL hasTorch;
@property(nonatomic, readonly, getter=isTorchAvailable) BOOL torchAvailable;
@property(nonatomic, readonly) NSArray *formats;
@property(nonatomic, readonly) id activeFormat;

- (BOOL)hasMediaType:(NSString *)mediaType;
- (BOOL)supportsAVCaptureSessionPreset:(NSString *)preset;
- (BOOL)isFocusModeSupported:(NSInteger)focusMode;
- (BOOL)isExposureModeSupported:(NSInteger)exposureMode;
- (BOOL)isWhiteBalanceModeSupported:(NSInteger)whiteBalanceMode;
- (BOOL)lockForConfiguration:(NSError **)outError;
- (void)unlockForConfiguration;

@end

@implementation AVCaptureDevice

+ (NSArray *)devices {
    return @[];
}

+ (NSArray *)devicesWithMediaType:(NSString *)mediaType {
    (void)mediaType;
    return @[];
}

+ (id)defaultDeviceWithMediaType:(NSString *)mediaType {
    (void)mediaType;
    return nil;
}

+ (id)defaultDeviceWithDeviceType:(NSString *)deviceType
                        mediaType:(NSString *)mediaType
                         position:(NSInteger)position {
    (void)deviceType;
    (void)mediaType;
    (void)position;
    return nil;
}

+ (id)deviceWithUniqueID:(NSString *)deviceUniqueID {
    (void)deviceUniqueID;
    return nil;
}

+ (NSInteger)authorizationStatusForMediaType:(NSString *)mediaType {
    (void)mediaType;
    return LC32AVAuthorizationStatusDenied;
}

+ (void)requestAccessForMediaType:(NSString *)mediaType
                completionHandler:(void (^)(BOOL granted))handler {
    (void)mediaType;
    if(!handler) return;
    void (^copied)(BOOL) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO);
        Block_release(copied);
    });
}

- (NSString *)uniqueID {
    return @"";
}

- (NSString *)modelID {
    return @"";
}

- (NSString *)localizedName {
    return @"";
}

- (NSInteger)position {
    return 0; // AVCaptureDevicePositionUnspecified
}

- (BOOL)isConnected {
    return NO;
}

- (BOOL)isSuspended {
    return YES;
}

- (BOOL)hasFlash {
    return NO;
}

- (BOOL)isFlashAvailable {
    return NO;
}

- (BOOL)hasTorch {
    return NO;
}

- (BOOL)isTorchAvailable {
    return NO;
}

- (NSArray *)formats {
    return @[];
}

- (id)activeFormat {
    return nil;
}

- (BOOL)hasMediaType:(NSString *)mediaType {
    (void)mediaType;
    return NO;
}

- (BOOL)supportsAVCaptureSessionPreset:(NSString *)preset {
    (void)preset;
    return NO;
}

- (BOOL)isFocusModeSupported:(NSInteger)focusMode {
    (void)focusMode;
    return NO;
}

- (BOOL)isExposureModeSupported:(NSInteger)exposureMode {
    (void)exposureMode;
    return NO;
}

- (BOOL)isWhiteBalanceModeSupported:(NSInteger)whiteBalanceMode {
    (void)whiteBalanceMode;
    return NO;
}

- (BOOL)lockForConfiguration:(NSError **)outError {
    if(outError) *outError = LC32AVCaptureDeniedError();
    return NO;
}

- (void)unlockForConfiguration {
}

@end

@interface AVCaptureSession : NSObject {
@private
    NSString *_sessionPreset;
}

@property(nonatomic, copy) NSString *sessionPreset;
@property(nonatomic, readonly) NSArray *inputs;
@property(nonatomic, readonly) NSArray *outputs;
@property(nonatomic, readonly) NSArray *connections;
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@property(nonatomic, readonly, getter=isInterrupted) BOOL interrupted;

- (BOOL)canSetSessionPreset:(NSString *)preset;
- (BOOL)canAddInput:(id)input;
- (void)addInput:(id)input;
- (void)removeInput:(id)input;
- (void)addInputWithNoConnections:(id)input;
- (BOOL)canAddOutput:(id)output;
- (void)addOutput:(id)output;
- (void)removeOutput:(id)output;
- (void)addOutputWithNoConnections:(id)output;
- (BOOL)canAddConnection:(id)connection;
- (void)addConnection:(id)connection;
- (void)removeConnection:(id)connection;
- (void)beginConfiguration;
- (void)commitConfiguration;
- (void)startRunning;
- (void)stopRunning;

@end

@implementation AVCaptureSession

@synthesize sessionPreset = _sessionPreset;

- (instancetype)init {
    self = [super init];
    if(self) {
        _sessionPreset = [@"AVCaptureSessionPresetHigh" copy];
    }
    return self;
}

- (void)dealloc {
    [_sessionPreset release];
    _sessionPreset = nil;
    [super dealloc];
}

- (NSArray *)inputs {
    return @[];
}

- (NSArray *)outputs {
    return @[];
}

- (NSArray *)connections {
    return @[];
}

- (BOOL)isRunning {
    return NO;
}

- (BOOL)isInterrupted {
    return NO;
}

- (BOOL)canSetSessionPreset:(NSString *)preset {
    (void)preset;
    return NO;
}

- (BOOL)canAddInput:(id)input {
    (void)input;
    return NO;
}

- (void)addInput:(id)input {
    (void)input;
}

- (void)removeInput:(id)input {
    (void)input;
}

- (void)addInputWithNoConnections:(id)input {
    (void)input;
}

- (BOOL)canAddOutput:(id)output {
    (void)output;
    return NO;
}

- (void)addOutput:(id)output {
    (void)output;
}

- (void)removeOutput:(id)output {
    (void)output;
}

- (void)addOutputWithNoConnections:(id)output {
    (void)output;
}

- (BOOL)canAddConnection:(id)connection {
    (void)connection;
    return NO;
}

- (void)addConnection:(id)connection {
    (void)connection;
}

- (void)removeConnection:(id)connection {
    (void)connection;
}

- (void)beginConfiguration {
}

- (void)commitConfiguration {
}

- (void)startRunning {
}

- (void)stopRunning {
}

@end

@interface AVCaptureDeviceInput : NSObject

@property(nonatomic, readonly) id device;
@property(nonatomic, readonly) NSArray *ports;

+ (instancetype)deviceInputWithDevice:(id)device error:(NSError **)outError;
- (instancetype)initWithDevice:(id)device error:(NSError **)outError;

@end

@implementation AVCaptureDeviceInput

+ (instancetype)deviceInputWithDevice:(id)device error:(NSError **)outError {
    return [[[self alloc] initWithDevice:device error:outError] autorelease];
}

- (instancetype)initWithDevice:(id)device error:(NSError **)outError {
    (void)device;
    if(outError) *outError = LC32AVCaptureDeniedError();
    [self release];
    return nil;
}

- (id)device {
    return nil;
}

- (NSArray *)ports {
    return @[];
}

@end
