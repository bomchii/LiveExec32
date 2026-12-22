#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface LC32LegacyNibClasses : NSObject
@end

static void LC32RegisterLegacyClass(const char *name, Class superclass) {
    if (!name || !superclass || objc_lookUpClass(name)) return;
    Class cls = objc_allocateClassPair(superclass, name, 0);
    if (cls) objc_registerClassPair(cls);
}

@interface LC32FallbackSearchDisplayController : NSObject
@end

@implementation LC32FallbackSearchDisplayController
- (instancetype)initWithCoder:(NSCoder *)coder {
    (void)coder;
    return [self init];
}
- (instancetype)initWithSearchBar:(UISearchBar *)searchBar
               contentsController:(UIViewController *)viewController {
    (void)searchBar;
    (void)viewController;
    return [self init];
}
- (BOOL)isActive {
    return NO;
}
- (void)setActive:(BOOL)visible {
    (void)visible;
}
- (void)setActive:(BOOL)visible animated:(BOOL)animated {
    (void)visible;
    (void)animated;
}
@end

@interface LC32FallbackUIWebView : UIView
@end

@implementation LC32FallbackUIWebView {
@private
    id _delegate;
    BOOL _scalesPageToFit;
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    return [super initWithCoder:coder];
}
- (id)delegate {
    return _delegate;
}
- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}
- (UIScrollView *)scrollView {
    return nil;
}
- (NSURLRequest *)request {
    return nil;
}
- (BOOL)isLoading {
    return NO;
}
- (BOOL)canGoBack {
    return NO;
}
- (BOOL)canGoForward {
    return NO;
}
- (BOOL)scalesPageToFit {
    return _scalesPageToFit;
}
- (void)setScalesPageToFit:(BOOL)scalesPageToFit {
    _scalesPageToFit = scalesPageToFit;
}
- (void)loadRequest:(NSURLRequest *)request {
    (void)request;
}
- (void)loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL {
    (void)string;
    (void)baseURL;
}
- (void)stopLoading {
}
- (void)reload {
}
- (void)goBack {
}
- (void)goForward {
}
- (NSString *)stringByEvaluatingJavaScriptFromString:(NSString *)script {
    (void)script;
    return @"";
}
@end

@implementation LC32LegacyNibClasses
+ (void)load {
    // Older nibs name these removed UIKit subclasses directly. UINibDecoder
    // resolves classes through the runtime, not NSKeyedUnarchiver's class map.
    // The modern superclasses decode archived properties themselves; only the
    // old runtime names are missing. Preserve UIKit's classes if present.
    LC32RegisterLegacyClass("UIRoundedRectButton", UIButton.class);
    LC32RegisterLegacyClass("UIThreePartButton", UIButton.class);
    LC32RegisterLegacyClass("UIPushButton", UIButton.class);
    LC32RegisterLegacyClass("UIScroller", UIScrollView.class);
    LC32RegisterLegacyClass("UISearchDisplayController",
                            LC32FallbackSearchDisplayController.class);
    if (!NSClassFromString(@"UIWebView")) {
        LC32RegisterLegacyClass("UIWebView", LC32FallbackUIWebView.class);
    }
}
@end
