#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <Block.h>

/*
 * These legacy service identifiers are weak imports in old applications.
 * Modern simulator runtimes no longer export them, but the identifiers are
 * plain API constants and remain meaningful to legacy Social callers.
 */
NSString * const SLServiceTypeFacebook = @"com.apple.social.facebook";
NSString * const SLServiceTypeTwitter = @"com.apple.social.twitter";
NSString * const SLServiceTypeSinaWeibo = @"com.apple.social.sinaweibo";
NSString * const SLServiceTypeTencentWeibo = @"com.apple.social.tencentweibo";
NSString * const SLServiceTypeLinkedIn = @"com.apple.social.linkedin";

/*
 * Guest-only compatibility stubs for removed Social.framework classes.
 * Compiled under MRC to match default GuestMakefile flags.
 */

typedef void (^LC32SLComposeViewControllerCompletionHandler)(NSInteger result);
typedef void (^LC32SLRequestHandler)(NSData *responseData,
                                      NSHTTPURLResponse *urlResponse,
                                      NSError *error);

@interface SLComposeViewController : UIViewController {
@private
    NSString *_serviceType;
    LC32SLComposeViewControllerCompletionHandler _completionHandler;
}

@property(nonatomic, readonly) NSString *serviceType;
@property(nonatomic, copy)
    LC32SLComposeViewControllerCompletionHandler completionHandler;

+ (BOOL)isAvailableForServiceType:(NSString *)serviceType;
+ (instancetype)composeViewControllerForServiceType:(NSString *)serviceType;
- (BOOL)setInitialText:(NSString *)text;
- (BOOL)addImage:(UIImage *)image;
- (BOOL)removeAllImages;
- (BOOL)addURL:(NSURL *)url;
- (BOOL)removeAllURLs;

@end

@implementation SLComposeViewController

+ (BOOL)isAvailableForServiceType:(NSString *)serviceType {
    (void)serviceType;
    return NO;
}

+ (instancetype)composeViewControllerForServiceType:(NSString *)serviceType {
    (void)serviceType;
    return nil;
}

- (void)dealloc {
    [_serviceType release];
    if(_completionHandler) {
        Block_release(_completionHandler);
        _completionHandler = NULL;
    }
    [super dealloc];
}

- (NSString *)serviceType {
    return _serviceType;
}

- (LC32SLComposeViewControllerCompletionHandler)completionHandler {
    return _completionHandler;
}

- (void)setCompletionHandler:
        (LC32SLComposeViewControllerCompletionHandler)completionHandler {
    if(_completionHandler == completionHandler) return;
    if(_completionHandler) {
        Block_release(_completionHandler);
        _completionHandler = NULL;
    }
    if(completionHandler) {
        _completionHandler = Block_copy(completionHandler);
    }
}

- (BOOL)setInitialText:(NSString *)text {
    (void)text;
    return NO;
}

- (BOOL)addImage:(UIImage *)image {
    (void)image;
    return NO;
}

- (BOOL)removeAllImages {
    return YES;
}

- (BOOL)addURL:(NSURL *)url {
    (void)url;
    return NO;
}

- (BOOL)removeAllURLs {
    return YES;
}

@end

@interface SLRequest : NSObject {
@private
    NSString *_serviceType;
    NSInteger _requestMethod;
    NSURL *_URL;
    NSDictionary *_parameters;
    id _account;
}

@property(nonatomic, retain) id account;
@property(nonatomic, readonly) NSInteger requestMethod;
@property(nonatomic, readonly) NSURL *URL;
@property(nonatomic, readonly) NSDictionary *parameters;

+ (instancetype)requestForServiceType:(NSString *)serviceType
                        requestMethod:(NSInteger)requestMethod
                                  URL:(NSURL *)url
                           parameters:(NSDictionary *)parameters;
- (void)addMultipartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type
                filename:(NSString *)filename;
- (void)addMultipartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type;
- (NSURLRequest *)preparedURLRequest;
- (void)performRequestWithHandler:(LC32SLRequestHandler)handler;

@end

@implementation SLRequest

+ (instancetype)requestForServiceType:(NSString *)serviceType
                        requestMethod:(NSInteger)requestMethod
                                  URL:(NSURL *)url
                           parameters:(NSDictionary *)parameters {
    return [[[self alloc] initWithServiceType:serviceType
                                requestMethod:requestMethod
                                          URL:url
                                   parameters:parameters] autorelease];
}

- (instancetype)initWithServiceType:(NSString *)serviceType
                        requestMethod:(NSInteger)requestMethod
                                  URL:(NSURL *)url
                           parameters:(NSDictionary *)parameters {
    self = [super init];
    if(self) {
        _serviceType = [serviceType copy];
        _requestMethod = requestMethod;
        _URL = [url retain];
        _parameters = [parameters copy];
    }
    return self;
}

- (void)dealloc {
    [_serviceType release];
    [_URL release];
    [_parameters release];
    [_account release];
    [super dealloc];
}

- (id)account {
    return _account;
}

- (void)setAccount:(id)account {
    if(_account == account) return;
    [_account release];
    _account = [account retain];
}

- (NSInteger)requestMethod {
    return _requestMethod;
}

- (NSURL *)URL {
    return _URL;
}

- (NSDictionary *)parameters {
    return _parameters;
}

- (void)addMultipartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type
                filename:(NSString *)filename {
    (void)data;
    (void)name;
    (void)type;
    (void)filename;
}

- (void)addMultipartData:(NSData *)data
                withName:(NSString *)name
                    type:(NSString *)type {
    (void)data;
    (void)name;
    (void)type;
}

- (NSURLRequest *)preparedURLRequest {
    return nil;
}

- (void)performRequestWithHandler:(LC32SLRequestHandler)handler {
    if(!handler) return;
    LC32SLRequestHandler copied = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:@"SLRequestErrorDomain"
                                             code:-1
                                         userInfo:@{
            NSLocalizedDescriptionKey: @"Social integration is unavailable"
        }];
        copied(nil, nil, error);
        Block_release(copied);
    });
}

@end
