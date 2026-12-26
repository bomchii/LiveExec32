// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>

/*
 * Guest-only TCC-safe compatibility stub for SFSpeechRecognizer.
 * Reports Denied/unavailable without touching host Speech recognition.
 * Compiled under MRC.
 */

enum {
    LC32SFSpeechRecognizerAuthorizationStatusDenied = 1,
};

@interface SFSpeechRecognizer : NSObject {
@private
    id _delegate;
    NSLocale *_locale;
    NSOperationQueue *_queue;
    NSInteger _defaultTaskHint;
}

@property(nonatomic, readonly, getter=isAvailable) BOOL available;
@property(nonatomic, readonly, copy) NSLocale *locale;
@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) NSInteger defaultTaskHint;
@property(nonatomic, retain) NSOperationQueue *queue;

+ (NSSet *)supportedLocales;
+ (NSInteger)authorizationStatus;
+ (void)requestAuthorization:(void (^)(NSInteger status))handler;

- (instancetype)initWithLocale:(NSLocale *)locale;
- (id)recognitionTaskWithRequest:(id)request
                        delegate:(id)delegate;
- (id)recognitionTaskWithRequest:(id)request
                   resultHandler:(void (^)(id result, NSError *error))resultHandler;

@end

@implementation SFSpeechRecognizer

+ (NSSet *)supportedLocales {
    return [NSSet set];
}

+ (NSInteger)authorizationStatus {
    return LC32SFSpeechRecognizerAuthorizationStatusDenied;
}

+ (void)requestAuthorization:(void (^)(NSInteger status))handler {
    if(!handler) return;
    void (^copied)(NSInteger) = [handler copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(LC32SFSpeechRecognizerAuthorizationStatusDenied);
        [copied release];
    });
}

- (instancetype)init {
    return [self initWithLocale:[NSLocale currentLocale]];
}

- (instancetype)initWithLocale:(NSLocale *)locale {
    self = [super init];
    if(self) {
        _locale = [locale copy];
    }
    return self;
}

- (void)dealloc {
    [_locale release];
    [_queue release];
    [super dealloc];
}

- (BOOL)isAvailable {
    return NO;
}

- (NSLocale *)locale {
    return _locale;
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}

- (NSInteger)defaultTaskHint {
    return _defaultTaskHint;
}

- (void)setDefaultTaskHint:(NSInteger)defaultTaskHint {
    _defaultTaskHint = defaultTaskHint;
}

- (NSOperationQueue *)queue {
    return _queue;
}

- (void)setQueue:(NSOperationQueue *)queue {
    if(_queue != queue) {
        [_queue release];
        _queue = [queue retain];
    }
}

- (id)recognitionTaskWithRequest:(id)request delegate:(id)delegate {
    (void)request;
    (void)delegate;
    return nil;
}

- (id)recognitionTaskWithRequest:(id)request
                   resultHandler:(void (^)(id result, NSError *error))resultHandler {
    (void)request;
    if(resultHandler) {
        void (^copied)(id, NSError *) = [resultHandler copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSError *error = [NSError errorWithDomain:@"kLSRErrorDomain"
                                                 code:201
                                             userInfo:@{
                NSLocalizedDescriptionKey: @"Speech recognition access is denied"
            }];
            copied(nil, error);
            [copied release];
        });
    }
    return nil;
}

@end
