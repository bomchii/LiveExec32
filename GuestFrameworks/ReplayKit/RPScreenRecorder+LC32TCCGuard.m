#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility guard for RPScreenRecorder.
 * Reports screen recording unavailable and completes recording/capture
 * requests cleanly with RPRecordingErrorUserDeclined (-5801) without
 * touching host ReplayKit or triggering TCC aborts.
 * Compiled under MRC.
 */

extern NSString *const RPRecordingErrorDomain;

enum {
    LC32RPRecordingErrorUserDeclined = -5801,
};

static NSError *LC32RPRecordingDeclinedError(void) {
    NSString *domain = RPRecordingErrorDomain
        ? RPRecordingErrorDomain
        : @"com.apple.ReplayKit.RPRecordingErrorDomain";
    return [NSError errorWithDomain:domain
                               code:LC32RPRecordingErrorUserDeclined
                           userInfo:@{
        NSLocalizedDescriptionKey:
            @"Screen recording is unavailable"
    }];
}

@interface RPScreenRecorder : NSObject {
@private
    id _delegate;
    BOOL _microphoneEnabled;
    BOOL _cameraEnabled;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, readonly, getter=isRecording) BOOL recording;
@property(nonatomic, readonly, getter=isAvailable) BOOL available;
@property(nonatomic, getter=isMicrophoneEnabled) BOOL microphoneEnabled;
@property(nonatomic, getter=isCameraEnabled) BOOL cameraEnabled;
@property(nonatomic, readonly) id cameraPreviewView;

+ (instancetype)sharedRecorder;
- (void)startRecordingWithMicrophoneEnabled:(BOOL)microphoneEnabled
                                    handler:(void (^)(NSError *error))handler;
- (void)startRecordingWithHandler:(void (^)(NSError *error))handler;
- (void)stopRecordingWithHandler:(void (^)(id previewViewController, NSError *error))handler;
- (void)discardRecordingWithHandler:(void (^)(void))handler;
- (void)startCaptureWithHandler:(void (^)(id sampleBuffer, NSInteger bufferType, NSError *error))captureHandler
              completionHandler:(void (^)(NSError *error))completionHandler;
- (void)stopCaptureWithHandler:(void (^)(NSError *error))handler;

@end

@implementation RPScreenRecorder

@synthesize delegate = _delegate;
@synthesize microphoneEnabled = _microphoneEnabled;
@synthesize cameraEnabled = _cameraEnabled;

+ (instancetype)sharedRecorder {
    static RPScreenRecorder *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[RPScreenRecorder alloc] init];
    });
    return shared;
}

- (BOOL)isRecording {
    return NO;
}

- (BOOL)isAvailable {
    return NO;
}

- (id)cameraPreviewView {
    return nil;
}

- (void)startRecordingWithMicrophoneEnabled:(BOOL)microphoneEnabled
                                    handler:(void (^)(NSError *error))handler {
    (void)microphoneEnabled;
    [self startRecordingWithHandler:handler];
}

- (void)startRecordingWithHandler:(void (^)(NSError *error))handler {
    if(!handler) return;
    void (^copied)(NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32RPRecordingDeclinedError());
        Block_release(copied);
    });
}

- (void)stopRecordingWithHandler:(void (^)(id previewViewController, NSError *error))handler {
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32RPRecordingDeclinedError());
        Block_release(copied);
    });
}

- (void)discardRecordingWithHandler:(void (^)(void))handler {
    if(!handler) return;
    void (^copied)(void) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied();
        Block_release(copied);
    });
}

- (void)startCaptureWithHandler:(void (^)(id sampleBuffer, NSInteger bufferType, NSError *error))captureHandler
              completionHandler:(void (^)(NSError *error))completionHandler {
    (void)captureHandler;
    [self startRecordingWithHandler:completionHandler];
}

- (void)stopCaptureWithHandler:(void (^)(NSError *error))handler {
    [self startRecordingWithHandler:handler];
}

@end
