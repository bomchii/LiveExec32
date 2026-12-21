#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <Block.h>

/*
 * Guest-only compatibility stubs for the removed Twitter.framework API.
 * Compiled under MRC to match default GuestMakefile flags.
 */

typedef void (^LC32TWTweetComposeViewControllerCompletionHandler)(NSInteger result);
typedef void (^LC32TWRequestHandler)(NSData *responseData,
                                      NSHTTPURLResponse *urlResponse,
                                      NSError *error);

@interface TWTweetComposeViewController : UIViewController {
@private
    LC32TWTweetComposeViewControllerCompletionHandler _completionHandler;
}

+ (BOOL)canSendTweet;
- (BOOL)setInitialText:(NSString *)text;
- (BOOL)addImage:(UIImage *)image;
- (BOOL)addURL:(NSURL *)url;
- (BOOL)removeAllImages;
- (BOOL)removeAllURLs;
- (LC32TWTweetComposeViewControllerCompletionHandler)completionHandler;
- (void)setCompletionHandler:
    (LC32TWTweetComposeViewControllerCompletionHandler)completionHandler;

@end

@implementation TWTweetComposeViewController

+ (BOOL)canSendTweet {
    return NO;
}

- (instancetype)init {
    return [super init];
}

- (void)dealloc {
    if(_completionHandler) {
        Block_release(_completionHandler);
        _completionHandler = NULL;
    }
    [super dealloc];
}

- (BOOL)setInitialText:(NSString *)text {
    (void)text;
    return NO;
}

- (BOOL)addImage:(UIImage *)image {
    (void)image;
    return NO;
}

- (BOOL)addURL:(NSURL *)url {
    (void)url;
    return NO;
}

- (BOOL)removeAllImages {
    return YES;
}

- (BOOL)removeAllURLs {
    return YES;
}

- (LC32TWTweetComposeViewControllerCompletionHandler)completionHandler {
    return _completionHandler;
}

- (void)setCompletionHandler:
        (LC32TWTweetComposeViewControllerCompletionHandler)completionHandler {
    if(_completionHandler == completionHandler) return;
    if(_completionHandler) {
        Block_release(_completionHandler);
        _completionHandler = NULL;
    }
    if(completionHandler) {
        _completionHandler = Block_copy(completionHandler);
    }
}

@end

@interface TWRequest : NSObject {
@private
    NSURL *_URL;
    NSDictionary *_parameters;
    NSInteger _requestMethod;
    id _account;
}

- (instancetype)initWithURL:(NSURL *)url
                 parameters:(NSDictionary *)parameters
              requestMethod:(NSInteger)requestMethod;
- (NSURL *)URL;
- (NSDictionary *)parameters;
- (NSInteger)requestMethod;
- (id)account;
- (void)setAccount:(id)account;
- (void)addMultiPartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type;
- (NSURLRequest *)signedURLRequest;
- (void)performRequestWithHandler:(LC32TWRequestHandler)handler;

@end

@implementation TWRequest

- (instancetype)initWithURL:(NSURL *)url
                 parameters:(NSDictionary *)parameters
              requestMethod:(NSInteger)requestMethod {
    self = [super init];
    if(self) {
        _URL = [url retain];
        _parameters = [parameters copy];
        _requestMethod = requestMethod;
    }
    return self;
}

- (void)dealloc {
    [_URL release];
    [_parameters release];
    [_account release];
    [super dealloc];
}

- (NSURL *)URL {
    return _URL;
}

- (NSDictionary *)parameters {
    return _parameters;
}

- (NSInteger)requestMethod {
    return _requestMethod;
}

- (id)account {
    return _account;
}

- (void)setAccount:(id)account {
    if(_account == account) return;
    [_account release];
    _account = [account retain];
}

- (void)addMultiPartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type {
    (void)data;
    (void)name;
    (void)type;
}

- (NSURLRequest *)signedURLRequest {
    return nil;
}

- (void)performRequestWithHandler:(LC32TWRequestHandler)handler {
    if(!handler) return;
    LC32TWRequestHandler copied = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:@"TWRequestErrorDomain"
                                             code:-1
                                         userInfo:@{
            NSLocalizedDescriptionKey: @"Twitter integration is unavailable"
        }];
        copied(nil, nil, error);
        Block_release(copied);
    });
}

@end
