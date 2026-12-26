#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#include <Block.h>
#include <dlfcn.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * Guest-only TCC-safe compatibility guards for AVCaptureDevice,
 * AVCaptureSession, AVCaptureDeviceInput, AVCaptureVideoPreviewLayer,
 * AVCaptureVideoDataOutput, AVCaptureStillImageOutput, and
 * AVCaptureMetadataOutput.
 *
 * By default reports denied camera/mic authorization and no available
 * capture devices without touching host capture hardware or triggering TCC
 * aborts.  When LC32_FAKE_CAMERA=1 is set in the environment, exposes a
 * synthetic back-camera AVCaptureDevice, allows AVCaptureDeviceInput, and
 * fires a 15fps dispatch_source_t timer delivering a 320x240 BGRA
 * CVPixelBufferRef wrapped in a CMSampleBufferRef to registered
 * AVCaptureVideoDataOutput delegates.
 *
 * Compiled under MRC.
 */

enum {
    LC32AVAuthorizationStatusDenied = 2,
    LC32AVAuthorizationStatusAuthorized = 3,
    LC32AVCaptureDevicePositionUnspecified = 0,
    LC32AVCaptureDevicePositionBack = 1,
    LC32AVErrorApplicationIsNotAuthorizedToUseDevice = -11852,
    LC32CVPixelFormatType32BGRA = 0x42475241u, // 'BGRA'
};

typedef struct {
    int64_t value;
    int32_t timescale;
    uint32_t flags;
    int64_t epoch;
} LC32FakeCMTime;

typedef struct {
    LC32FakeCMTime duration;
    LC32FakeCMTime presentationTimeStamp;
    LC32FakeCMTime decodeTimeStamp;
} LC32FakeCMSampleTimingInfo;

static BOOL LC32FakeCameraEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("LC32_FAKE_CAMERA");
        enabled = (env && strcmp(env, "1") == 0);
    });
    return enabled;
}

static BOOL LC32IsVideoMediaType(NSString *mediaType) {
    return mediaType && [mediaType isEqualToString:@"vide"];
}

static NSError *LC32AVCaptureDeniedError(void) {
    return [NSError errorWithDomain:@"AVFoundationErrorDomain"
                               code:LC32AVErrorApplicationIsNotAuthorizedToUseDevice
                           userInfo:@{
        NSLocalizedDescriptionKey:
            @"This application is not authorized to use the capture device"
    }];
}

static id LC32CreateFakeSampleBuffer(uint64_t frameIndex) {
    typedef int32_t (*CVPixelBufferCreateFn)(CFAllocatorRef, size_t, size_t,
        uint32_t, CFDictionaryRef, CFTypeRef *);
    typedef int32_t (*CVPixelBufferLockFn)(CFTypeRef, uint64_t);
    typedef void *(*CVPixelBufferGetBaseFn)(CFTypeRef);
    typedef size_t (*CVPixelBufferGetRowBytesFn)(CFTypeRef);
    typedef int32_t (*CVPixelBufferUnlockFn)(CFTypeRef, uint64_t);
    typedef int32_t (*CMVideoFmtCreateFn)(CFAllocatorRef, CFTypeRef,
        CFTypeRef *);
    typedef int32_t (*CMSampleCreateFn)(CFAllocatorRef, CFTypeRef,
        CFTypeRef, const LC32FakeCMSampleTimingInfo *, CFTypeRef *);

    static CVPixelBufferCreateFn fnCreatePB;
    static CVPixelBufferLockFn fnLockPB;
    static CVPixelBufferGetBaseFn fnBasePB;
    static CVPixelBufferGetRowBytesFn fnRowBytesPB;
    static CVPixelBufferUnlockFn fnUnlockPB;
    static CMVideoFmtCreateFn fnCreateFmt;
    static CMSampleCreateFn fnCreateSample;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fnCreatePB = (CVPixelBufferCreateFn)dlsym(
            RTLD_DEFAULT, "CVPixelBufferCreate");
        fnLockPB = (CVPixelBufferLockFn)dlsym(
            RTLD_DEFAULT, "CVPixelBufferLockBaseAddress");
        fnBasePB = (CVPixelBufferGetBaseFn)dlsym(
            RTLD_DEFAULT, "CVPixelBufferGetBaseAddress");
        fnRowBytesPB = (CVPixelBufferGetRowBytesFn)dlsym(
            RTLD_DEFAULT, "CVPixelBufferGetBytesPerRow");
        fnUnlockPB = (CVPixelBufferUnlockFn)dlsym(
            RTLD_DEFAULT, "CVPixelBufferUnlockBaseAddress");
        fnCreateFmt = (CMVideoFmtCreateFn)dlsym(
            RTLD_DEFAULT, "CMVideoFormatDescriptionCreateForImageBuffer");
        fnCreateSample = (CMSampleCreateFn)dlsym(
            RTLD_DEFAULT, "CMSampleBufferCreateReadyWithImageBuffer");
    });
    if(!fnCreatePB || !fnLockPB || !fnBasePB || !fnRowBytesPB ||
       !fnUnlockPB || !fnCreateFmt || !fnCreateSample) {
        return nil;
    }

    const size_t width = 320;
    const size_t height = 240;
    CFTypeRef pixelBuffer = NULL;
    if(fnCreatePB(kCFAllocatorDefault, width, height,
            LC32CVPixelFormatType32BGRA, NULL, &pixelBuffer) != 0 ||
       !pixelBuffer) {
        return nil;
    }

    if(fnLockPB(pixelBuffer, 0) == 0) {
        uint8_t *base = (uint8_t *)fnBasePB(pixelBuffer);
        const size_t rowBytes = fnRowBytesPB(pixelBuffer);
        if(base && rowBytes >= width * 4) {
            const uint8_t phase = (uint8_t)(frameIndex & 0xFFu);
            for(size_t y = 0; y < height; ++y) {
                uint8_t *row = base + y * rowBytes;
                const uint8_t g = (uint8_t)((y * 255u) / height);
                for(size_t x = 0; x < width; ++x) {
                    const uint8_t r = (uint8_t)(((x * 255u) / width) + phase);
                    row[x * 4 + 0] = (uint8_t)(phase ^ 0x80u); // B
                    row[x * 4 + 1] = g;                         // G
                    row[x * 4 + 2] = r;                         // R
                    row[x * 4 + 3] = 0xFFu;                     // A
                }
            }
        }
        (void)fnUnlockPB(pixelBuffer, 0);
    }

    CFTypeRef formatDesc = NULL;
    CFTypeRef sampleBuffer = NULL;
    if(fnCreateFmt(kCFAllocatorDefault, pixelBuffer, &formatDesc) == 0 &&
       formatDesc) {
        LC32FakeCMSampleTimingInfo timing;
        memset(&timing, 0, sizeof(timing));
        timing.duration.value = 1;
        timing.duration.timescale = 15;
        timing.duration.flags = 1; // kCMTimeFlags_Valid
        timing.presentationTimeStamp.value = (int64_t)frameIndex;
        timing.presentationTimeStamp.timescale = 15;
        timing.presentationTimeStamp.flags = 1;
        timing.decodeTimeStamp.flags = 0; // kCMTimeInvalid
        (void)fnCreateSample(kCFAllocatorDefault, pixelBuffer,
            formatDesc, &timing, &sampleBuffer);
    }
    if(formatDesc) CFRelease(formatDesc);
    CFRelease(pixelBuffer);
    return sampleBuffer ? (id)sampleBuffer : nil;
}

@interface AVCaptureDevice : NSObject {
@private
    BOOL _isSynthetic;
}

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

- (BOOL)lc32_isSynthetic;
- (BOOL)hasMediaType:(NSString *)mediaType;
- (BOOL)supportsAVCaptureSessionPreset:(NSString *)preset;
- (BOOL)isFocusModeSupported:(NSInteger)focusMode;
- (BOOL)isExposureModeSupported:(NSInteger)exposureMode;
- (BOOL)isWhiteBalanceModeSupported:(NSInteger)whiteBalanceMode;
- (BOOL)lockForConfiguration:(NSError **)outError;
- (void)unlockForConfiguration;

@end

@implementation AVCaptureDevice

+ (instancetype)lc32_syntheticBackCamera {
    static AVCaptureDevice *device;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        device = [[AVCaptureDevice alloc] init];
        if(device) device->_isSynthetic = YES;
    });
    return device;
}

+ (NSArray *)devices {
    if(LC32FakeCameraEnabled()) {
        return @[[self lc32_syntheticBackCamera]];
    }
    return @[];
}

+ (NSArray *)devicesWithMediaType:(NSString *)mediaType {
    if(LC32FakeCameraEnabled() && LC32IsVideoMediaType(mediaType)) {
        return @[[self lc32_syntheticBackCamera]];
    }
    return @[];
}

+ (id)defaultDeviceWithMediaType:(NSString *)mediaType {
    if(LC32FakeCameraEnabled() && LC32IsVideoMediaType(mediaType)) {
        return [self lc32_syntheticBackCamera];
    }
    return nil;
}

+ (id)defaultDeviceWithDeviceType:(NSString *)deviceType
                        mediaType:(NSString *)mediaType
                         position:(NSInteger)position {
    (void)deviceType;
    if(LC32FakeCameraEnabled() && LC32IsVideoMediaType(mediaType) &&
       (position == LC32AVCaptureDevicePositionUnspecified ||
        position == LC32AVCaptureDevicePositionBack)) {
        return [self lc32_syntheticBackCamera];
    }
    return nil;
}

+ (id)deviceWithUniqueID:(NSString *)deviceUniqueID {
    if(LC32FakeCameraEnabled() && deviceUniqueID) {
        AVCaptureDevice *cam = [self lc32_syntheticBackCamera];
        if([deviceUniqueID isEqualToString:cam.uniqueID]) return cam;
    }
    return nil;
}

+ (NSInteger)authorizationStatusForMediaType:(NSString *)mediaType {
    if(LC32FakeCameraEnabled() && LC32IsVideoMediaType(mediaType)) {
        return LC32AVAuthorizationStatusAuthorized;
    }
    return LC32AVAuthorizationStatusDenied;
}

+ (void)requestAccessForMediaType:(NSString *)mediaType
                completionHandler:(void (^)(BOOL granted))handler {
    if(!handler) return;
    const BOOL granted =
        LC32FakeCameraEnabled() && LC32IsVideoMediaType(mediaType);
    void (^copied)(BOOL) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(granted);
        Block_release(copied);
    });
}

- (BOOL)lc32_isSynthetic {
    return _isSynthetic;
}

- (NSString *)uniqueID {
    return _isSynthetic
        ? @"com.apple.avfoundation.avcapturedevice.built-in_video:0"
        : @"";
}

- (NSString *)modelID {
    return _isSynthetic ? @"LC32 Fake Camera" : @"";
}

- (NSString *)localizedName {
    return _isSynthetic ? @"Back Camera" : @"";
}

- (NSInteger)position {
    return _isSynthetic
        ? LC32AVCaptureDevicePositionBack
        : LC32AVCaptureDevicePositionUnspecified;
}

- (BOOL)isConnected {
    return _isSynthetic;
}

- (BOOL)isSuspended {
    return !_isSynthetic;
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
    return _isSynthetic && LC32IsVideoMediaType(mediaType);
}

- (BOOL)supportsAVCaptureSessionPreset:(NSString *)preset {
    (void)preset;
    return _isSynthetic;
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
    if(_isSynthetic) return YES;
    if(outError) *outError = LC32AVCaptureDeniedError();
    return NO;
}

- (void)unlockForConfiguration {
}

@end

@interface AVCaptureOutput : NSObject
@property(nonatomic, readonly) NSArray *connections;
- (id)connectionWithMediaType:(NSString *)mediaType;
@end

@implementation AVCaptureOutput
- (NSArray *)connections {
    return @[];
}
- (id)connectionWithMediaType:(NSString *)mediaType {
    (void)mediaType;
    return nil;
}
@end

@interface AVCaptureVideoDataOutput : AVCaptureOutput {
@private
    id _sampleBufferDelegate;
    dispatch_queue_t _sampleBufferCallbackQueue;
    NSDictionary *_videoSettings;
    BOOL _alwaysDiscardsLateVideoFrames;
    LC32FakeCMTime _minFrameDuration;
}

@property(nonatomic, readonly) id sampleBufferDelegate;
@property(nonatomic, readonly) dispatch_queue_t sampleBufferCallbackQueue;
@property(nonatomic, copy) NSDictionary *videoSettings;
@property(nonatomic) BOOL alwaysDiscardsLateVideoFrames;
@property(nonatomic) LC32FakeCMTime minFrameDuration;
@property(nonatomic, readonly) NSArray *availableVideoCVPixelFormatTypes;

- (void)setSampleBufferDelegate:(id)sampleBufferDelegate
                          queue:(dispatch_queue_t)sampleBufferCallbackQueue;
- (NSDictionary *)recommendedVideoSettingsForAssetWriterWithOutputFileType:(NSString *)outputFileType;

@end

@implementation AVCaptureVideoDataOutput

@synthesize sampleBufferDelegate = _sampleBufferDelegate;
@synthesize sampleBufferCallbackQueue = _sampleBufferCallbackQueue;
@synthesize videoSettings = _videoSettings;
@synthesize alwaysDiscardsLateVideoFrames = _alwaysDiscardsLateVideoFrames;
@synthesize minFrameDuration = _minFrameDuration;

- (instancetype)init {
    self = [super init];
    if(self) {
        _alwaysDiscardsLateVideoFrames = YES;
    }
    return self;
}

- (void)dealloc {
    _sampleBufferDelegate = nil;
    if(_sampleBufferCallbackQueue) {
        dispatch_release(_sampleBufferCallbackQueue);
        _sampleBufferCallbackQueue = NULL;
    }
    [_videoSettings release];
    _videoSettings = nil;
    [super dealloc];
}

- (void)setSampleBufferDelegate:(id)sampleBufferDelegate
                          queue:(dispatch_queue_t)sampleBufferCallbackQueue {
    _sampleBufferDelegate = sampleBufferDelegate;
    if(sampleBufferCallbackQueue != _sampleBufferCallbackQueue) {
        if(sampleBufferCallbackQueue) dispatch_retain(sampleBufferCallbackQueue);
        if(_sampleBufferCallbackQueue) dispatch_release(_sampleBufferCallbackQueue);
        _sampleBufferCallbackQueue = sampleBufferCallbackQueue;
    }
}

- (NSArray *)availableVideoCVPixelFormatTypes {
    return @[@(LC32CVPixelFormatType32BGRA)];
}

- (NSDictionary *)recommendedVideoSettingsForAssetWriterWithOutputFileType:(NSString *)outputFileType {
    (void)outputFileType;
    return nil;
}

@end

@interface AVCaptureStillImageOutput : AVCaptureOutput {
@private
    NSDictionary *_outputSettings;
    BOOL _capturingStillImage;
}

@property(nonatomic, copy) NSDictionary *outputSettings;
@property(nonatomic, readonly) NSArray *availableImageDataCVPixelFormatTypes;
@property(nonatomic, readonly) NSArray *availableImageDataCodecTypes;
@property(nonatomic, readonly, getter=isCapturingStillImage) BOOL capturingStillImage;

+ (NSData *)jpegStillImageNSDataRepresentation:(id)jpegSampleBuffer;
- (void)captureStillImageAsynchronouslyFromConnection:(id)connection
                                    completionHandler:(void (^)(id imageDataSampleBuffer, NSError *error))handler;

@end

@implementation AVCaptureStillImageOutput

@synthesize outputSettings = _outputSettings;
@synthesize capturingStillImage = _capturingStillImage;

- (void)dealloc {
    [_outputSettings release];
    _outputSettings = nil;
    [super dealloc];
}

- (NSArray *)availableImageDataCVPixelFormatTypes {
    return @[];
}

- (NSArray *)availableImageDataCodecTypes {
    return @[];
}

+ (NSData *)jpegStillImageNSDataRepresentation:(id)jpegSampleBuffer {
    (void)jpegSampleBuffer;
    return nil;
}

- (void)captureStillImageAsynchronouslyFromConnection:(id)connection
                                    completionHandler:(void (^)(id imageDataSampleBuffer, NSError *error))handler {
    (void)connection;
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32AVCaptureDeniedError());
        Block_release(copied);
    });
}

@end

@interface AVCaptureMetadataOutput : AVCaptureOutput {
@private
    id _metadataObjectsDelegate;
    dispatch_queue_t _metadataObjectsCallbackQueue;
    NSArray *_metadataObjectTypes;
    CGRect _rectOfInterest;
}

@property(nonatomic, readonly) id metadataObjectsDelegate;
@property(nonatomic, readonly) dispatch_queue_t metadataObjectsCallbackQueue;
@property(nonatomic, copy) NSArray *metadataObjectTypes;
@property(nonatomic, readonly) NSArray *availableMetadataObjectTypes;
@property(nonatomic) CGRect rectOfInterest;

- (void)setMetadataObjectsDelegate:(id)objectsDelegate
                               queue:(dispatch_queue_t)objectsCallbackQueue;

@end

@implementation AVCaptureMetadataOutput

@synthesize metadataObjectsDelegate = _metadataObjectsDelegate;
@synthesize metadataObjectsCallbackQueue = _metadataObjectsCallbackQueue;
@synthesize metadataObjectTypes = _metadataObjectTypes;
@synthesize rectOfInterest = _rectOfInterest;

- (instancetype)init {
    self = [super init];
    if(self) {
        _rectOfInterest = CGRectMake(0.0, 0.0, 1.0, 1.0);
    }
    return self;
}

- (void)dealloc {
    _metadataObjectsDelegate = nil;
    if(_metadataObjectsCallbackQueue) {
        dispatch_release(_metadataObjectsCallbackQueue);
        _metadataObjectsCallbackQueue = NULL;
    }
    [_metadataObjectTypes release];
    _metadataObjectTypes = nil;
    [super dealloc];
}

- (void)setMetadataObjectsDelegate:(id)objectsDelegate
                               queue:(dispatch_queue_t)objectsCallbackQueue {
    _metadataObjectsDelegate = objectsDelegate;
    if(objectsCallbackQueue != _metadataObjectsCallbackQueue) {
        if(objectsCallbackQueue) dispatch_retain(objectsCallbackQueue);
        if(_metadataObjectsCallbackQueue) dispatch_release(_metadataObjectsCallbackQueue);
        _metadataObjectsCallbackQueue = objectsCallbackQueue;
    }
}

- (NSArray *)availableMetadataObjectTypes {
    return @[];
}

@end

@interface AVCaptureSession : NSObject {
@private
    NSString *_sessionPreset;
    NSMutableArray *_inputs;
    NSMutableArray *_outputs;
    BOOL _running;
    dispatch_source_t _fakeTimer;
    dispatch_queue_t _fakeQueue;
    uint64_t _frameIndex;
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
        _inputs = [[NSMutableArray alloc] init];
        _outputs = [[NSMutableArray alloc] init];
    }
    return self;
}

- (void)dealloc {
    [self stopRunning];
    [_sessionPreset release];
    _sessionPreset = nil;
    [_inputs release];
    _inputs = nil;
    [_outputs release];
    _outputs = nil;
    if(_fakeQueue) {
        dispatch_release(_fakeQueue);
        _fakeQueue = NULL;
    }
    [super dealloc];
}

- (NSArray *)inputs {
    return [[_inputs copy] autorelease];
}

- (NSArray *)outputs {
    return [[_outputs copy] autorelease];
}

- (NSArray *)connections {
    return @[];
}

- (BOOL)isRunning {
    return _running;
}

- (BOOL)isInterrupted {
    return NO;
}

- (BOOL)canSetSessionPreset:(NSString *)preset {
    (void)preset;
    return LC32FakeCameraEnabled();
}

- (BOOL)canAddInput:(id)input {
    return LC32FakeCameraEnabled() && input != nil;
}

- (void)addInput:(id)input {
    if([self canAddInput:input] && ![_inputs containsObject:input]) {
        [_inputs addObject:input];
    }
}

- (void)removeInput:(id)input {
    if(input) [_inputs removeObject:input];
}

- (void)addInputWithNoConnections:(id)input {
    [self addInput:input];
}

- (BOOL)canAddOutput:(id)output {
    return LC32FakeCameraEnabled() && output != nil;
}

- (void)addOutput:(id)output {
    if([self canAddOutput:output] && ![_outputs containsObject:output]) {
        [_outputs addObject:output];
    }
}

- (void)removeOutput:(id)output {
    if(output) [_outputs removeObject:output];
}

- (void)addOutputWithNoConnections:(id)output {
    [self addOutput:output];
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

- (void)lc32_deliverFakeFrame {
    NSArray *outputs = nil;
    @synchronized(self) {
        if(!_running) return;
        outputs = [[_outputs copy] autorelease];
    }
    if(!outputs.count) return;
    id sampleBuffer = LC32CreateFakeSampleBuffer(_frameIndex++);
    if(!sampleBuffer) return;
    SEL callbackSel = @selector(captureOutput:didOutputSampleBuffer:fromConnection:);
    for(id output in outputs) {
        if(![output isKindOfClass:[AVCaptureVideoDataOutput class]]) continue;
        AVCaptureVideoDataOutput *videoOutput =
            (AVCaptureVideoDataOutput *)output;
        id delegate = videoOutput.sampleBufferDelegate;
        dispatch_queue_t queue = videoOutput.sampleBufferCallbackQueue;
        if(!delegate || !queue ||
           ![delegate respondsToSelector:callbackSel]) {
            continue;
        }
        CFRetain((CFTypeRef)sampleBuffer);
        [delegate retain];
        [videoOutput retain];
        dispatch_async(queue, ^{
            typedef void (*SampleCBIMP)(id, SEL, id, CFTypeRef, id);
            ((SampleCBIMP)objc_msgSend)(delegate, callbackSel,
                videoOutput, (CFTypeRef)sampleBuffer, nil);
            [videoOutput release];
            [delegate release];
            CFRelease((CFTypeRef)sampleBuffer);
        });
    }
    CFRelease((CFTypeRef)sampleBuffer);
}

- (void)startRunning {
    if(!LC32FakeCameraEnabled()) return;
    @synchronized(self) {
        if(_running) return;
        _running = YES;
        if(!_fakeQueue) {
            _fakeQueue = dispatch_queue_create("lc32.fake.camera", NULL);
        }
        if(!_fakeTimer) {
            _fakeTimer = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _fakeQueue);
            const uint64_t intervalNs = NSEC_PER_SEC / 15u;
            dispatch_source_set_timer(_fakeTimer,
                dispatch_time(DISPATCH_TIME_NOW, 0),
                intervalNs, intervalNs / 4u);
            __block AVCaptureSession *weakSelf = self;
            dispatch_source_set_event_handler(_fakeTimer, ^{
                NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
                [weakSelf lc32_deliverFakeFrame];
                [pool release];
            });
            dispatch_resume(_fakeTimer);
        }
    }
}

- (void)stopRunning {
    @synchronized(self) {
        _running = NO;
        if(_fakeTimer) {
            dispatch_source_cancel(_fakeTimer);
            dispatch_release(_fakeTimer);
            _fakeTimer = NULL;
        }
    }
}

@end

@interface AVCaptureDeviceInput : NSObject {
@private
    id _device;
}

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
    if(LC32FakeCameraEnabled() &&
       [device isKindOfClass:[AVCaptureDevice class]] &&
       [(AVCaptureDevice *)device lc32_isSynthetic]) {
        self = [super init];
        if(self) {
            _device = [device retain];
        }
        return self;
    }
    if(outError) *outError = LC32AVCaptureDeniedError();
    [self release];
    return nil;
}

- (void)dealloc {
    [_device release];
    _device = nil;
    [super dealloc];
}

- (id)device {
    return _device;
}

- (NSArray *)ports {
    return @[];
}

@end

@interface AVCaptureVideoPreviewLayer : CALayer {
@private
    AVCaptureSession *_session;
    NSString *_videoGravity;
}

@property(nonatomic, retain) AVCaptureSession *session;
@property(nonatomic, copy) NSString *videoGravity;
@property(nonatomic, readonly) id connection;
@property(nonatomic, readonly, getter=isPreviewing) BOOL previewing;

+ (instancetype)layerWithSession:(AVCaptureSession *)session;
+ (instancetype)layerWithSessionWithNoConnection:(AVCaptureSession *)session;
- (instancetype)initWithSession:(AVCaptureSession *)session;
- (instancetype)initWithSessionWithNoConnection:(AVCaptureSession *)session;
- (void)setSessionWithNoConnection:(AVCaptureSession *)session;
- (CGPoint)captureDevicePointOfInterestForPoint:(CGPoint)pointInLayer;
- (CGPoint)pointForCaptureDevicePointOfInterest:(CGPoint)captureDevicePointOfInterest;
- (id)transformedMetadataObjectForMetadataObject:(id)metadataObject;
- (CGRect)rectForMetadataOutputRectOfInterest:(CGRect)rectInMetadataOutputCoordinates;
- (CGRect)metadataOutputRectOfInterestForRect:(CGRect)rectInLayerCoordinates;

@end

@implementation AVCaptureVideoPreviewLayer

@synthesize session = _session;
@synthesize videoGravity = _videoGravity;

+ (instancetype)layerWithSession:(AVCaptureSession *)session {
    return [[[self alloc] initWithSession:session] autorelease];
}

+ (instancetype)layerWithSessionWithNoConnection:(AVCaptureSession *)session {
    return [[[self alloc] initWithSessionWithNoConnection:session] autorelease];
}

- (instancetype)init {
    self = [super init];
    if(self) {
        _videoGravity = [@"AVLayerVideoGravityResizeAspect" copy];
    }
    return self;
}

- (instancetype)initWithSession:(AVCaptureSession *)session {
    self = [self init];
    if(self) {
        _session = [session retain];
    }
    return self;
}

- (instancetype)initWithSessionWithNoConnection:(AVCaptureSession *)session {
    return [self initWithSession:session];
}

- (void)dealloc {
    [_session release];
    _session = nil;
    [_videoGravity release];
    _videoGravity = nil;
    [super dealloc];
}

- (void)setSessionWithNoConnection:(AVCaptureSession *)session {
    self.session = session;
}

- (id)connection {
    return nil;
}

- (BOOL)isPreviewing {
    return _session ? _session.isRunning : NO;
}

- (CGPoint)captureDevicePointOfInterestForPoint:(CGPoint)pointInLayer {
    const CGRect b = self.bounds;
    if(b.size.width <= 0.0f || b.size.height <= 0.0f) return CGPointZero;
    return CGPointMake(pointInLayer.x / b.size.width,
                       pointInLayer.y / b.size.height);
}

- (CGPoint)pointForCaptureDevicePointOfInterest:(CGPoint)p {
    const CGRect b = self.bounds;
    return CGPointMake(p.x * b.size.width, p.y * b.size.height);
}

- (id)transformedMetadataObjectForMetadataObject:(id)metadataObject {
    (void)metadataObject;
    return nil;
}

- (CGRect)rectForMetadataOutputRectOfInterest:(CGRect)r {
    const CGRect b = self.bounds;
    return CGRectMake(r.origin.x * b.size.width,
                      r.origin.y * b.size.height,
                      r.size.width * b.size.width,
                      r.size.height * b.size.height);
}

- (CGRect)metadataOutputRectOfInterestForRect:(CGRect)r {
    const CGRect b = self.bounds;
    if(b.size.width <= 0.0f || b.size.height <= 0.0f) return CGRectZero;
    return CGRectMake(r.origin.x / b.size.width,
                      r.origin.y / b.size.height,
                      r.size.width / b.size.width,
                      r.size.height / b.size.height);
}

@end
