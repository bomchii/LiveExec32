#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import "../LC32/host_selector_hooks.h"
#include <dlfcn.h>
#include <libkern/OSAtomic.h>
#include <stdint.h>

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

#pragma mark - Dynamic WKWebView-backed UIWebView fallback (MRC)

static BOOL LC32ShouldForceWKWebView(void) {
    const char *env = getenv("LC32_FORCE_WKWEBVIEW");
    if (env && env[0] != '\0') {
        return strcmp(env, "0") != 0;
    }
    if (@available(iOS 16.0, *)) {
        return YES;
    }
    return NO;
}

static Class LC32LoadWKWebViewClass(void) {
    static Class sWKWebViewClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_LAZY);
        sWKWebViewClass = NSClassFromString(@"WKWebView");
    });
    return sWKWebViewClass;
}

static Class LC32LoadWKWebViewConfigurationClass(void) {
    static Class sConfigClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        (void)LC32LoadWKWebViewClass();
        sConfigClass = NSClassFromString(@"WKWebViewConfiguration");
    });
    return sConfigClass;
}

static Class LC32LoadWKUserScriptClass(void) {
    static Class sUserScriptClass = Nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        (void)LC32LoadWKWebViewClass();
        sUserScriptClass = NSClassFromString(@"WKUserScript");
    });
    return sUserScriptClass;
}

@interface LC32JSEvalResultBox : NSObject {
@public
    BOOL _done;
    NSString *_value;
    dispatch_semaphore_t _sem;
}
@end

@implementation LC32JSEvalResultBox
- (void)dealloc {
    [_value release];
    if (_sem) {
        dispatch_release(_sem);
        _sem = nil;
    }
    [super dealloc];
}
@end

@interface LC32FallbackUIWebView : UIView
@end

@implementation LC32FallbackUIWebView {
@private
    id _delegate;
    BOOL _scalesPageToFit;
    BOOL _loading;
    BOOL _allowsInlineMediaPlayback;
    BOOL _mediaPlaybackRequiresUserAction;
    BOOL _mediaPlaybackAllowsAirPlay;
    BOOL _suppressesIncrementalRendering;
    BOOL _keyboardDisplayRequiresUserAction;
    BOOL _detectsPhoneNumbers;
    BOOL _hasExplicitOpaque;
    BOOL _explicitOpaque;
    BOOL _hasViewportScript;
    NSUInteger _dataDetectorTypes;
    NSInteger _paginationMode;
    CGFloat _pageLength;
    CGFloat _gapBetweenPages;
    UIColor *_explicitBackgroundColor;
    UIView *_webView;
    NSURLRequest *_lastRequest;
}

- (void)dealloc {
    _delegate = nil;
    if (_webView) {
        SEL setNavDel = @selector(setNavigationDelegate:);
        if ([_webView respondsToSelector:setNavDel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(_webView, setNavDel, nil);
        }
        [_webView removeFromSuperview];
        [_webView release];
        _webView = nil;
    }
    [_explicitBackgroundColor release];
    _explicitBackgroundColor = nil;
    [_lastRequest release];
    _lastRequest = nil;
    [super dealloc];
}

- (void)_lc32ApplyTransparencyToWebView:(UIView *)wk {
    if (!wk) return;
    if (_hasExplicitOpaque) {
        wk.opaque = _explicitOpaque;
    }
    if (_explicitBackgroundColor) {
        wk.backgroundColor = _explicitBackgroundColor;
    } else if (_hasExplicitOpaque && !_explicitOpaque) {
        wk.backgroundColor = UIColor.clearColor;
    }
    SEL scrollSel = @selector(scrollView);
    if ([wk respondsToSelector:scrollSel]) {
        UIScrollView *sv = ((UIScrollView *(*)(id, SEL))objc_msgSend)(wk, scrollSel);
        if (sv) {
            if (_hasExplicitOpaque) {
                sv.opaque = _explicitOpaque;
            }
            if (_explicitBackgroundColor) {
                sv.backgroundColor = _explicitBackgroundColor;
            } else if (_hasExplicitOpaque && !_explicitOpaque) {
                sv.backgroundColor = UIColor.clearColor;
            }
        }
    }
}

- (void)_lc32InstallViewportScriptIfNeededOnConfig:(id)config {
    if (!config || !_scalesPageToFit || _hasViewportScript) return;
    Class userScriptClass = LC32LoadWKUserScriptClass();
    if (!userScriptClass) return;
    @try {
        id ucc = [config valueForKey:@"userContentController"];
        if (!ucc) return;
        NSString *source =
            @"var m = document.querySelector('meta[name=viewport]');"
            @"if (!m) {"
            @"  m = document.createElement('meta');"
            @"  m.name = 'viewport';"
            @"  (document.head || document.documentElement).appendChild(m);"
            @"}"
            @"m.content = 'width=device-width, initial-scale=1.0, user-scalable=yes';";
        SEL initScriptSel = @selector(initWithSource:injectionTime:forMainFrameOnly:);
        if (![userScriptClass instancesRespondToSelector:initScriptSel]) return;
        // WKUserScriptInjectionTimeAtDocumentEnd = 1
        id script = ((id (*)(id, SEL, NSString *, NSInteger, BOOL))objc_msgSend)(
            [userScriptClass alloc], initScriptSel, source, (NSInteger)1, YES);
        if (script) {
            SEL addScriptSel = @selector(addUserScript:);
            if ([ucc respondsToSelector:addScriptSel]) {
                ((void (*)(id, SEL, id))objc_msgSend)(ucc, addScriptSel, script);
                _hasViewportScript = YES;
            }
            [script release];
        }
    } @catch (NSException *) {
    }
}

- (UIView *)_lc32EnsureWebView {
    if (_webView) return _webView;
    Class wkClass = LC32LoadWKWebViewClass();
    if (!wkClass) return nil;

    id config = nil;
    Class configClass = LC32LoadWKWebViewConfigurationClass();
    if (configClass) {
        config = [[configClass alloc] init];
        SEL inlineMediaSel = @selector(setAllowsInlineMediaPlayback:);
        if (config && [config respondsToSelector:inlineMediaSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(
                config, inlineMediaSel, _allowsInlineMediaPlayback);
        }
        SEL airPlaySel = @selector(setAllowsAirPlayForMediaPlayback:);
        if (config && [config respondsToSelector:airPlaySel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(
                config, airPlaySel, _mediaPlaybackAllowsAirPlay);
        }
        SEL suppressSel = @selector(setSuppressesIncrementalRendering:);
        if (config && [config respondsToSelector:suppressSel]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(
                config, suppressSel, _suppressesIncrementalRendering);
        }
        @try {
            if (config) {
                [config setValue:@(_dataDetectorTypes) forKey:@"dataDetectorTypes"];
            }
        } @catch (NSException *) {
        }
        @try {
            if (config) {
                id prefs = [config valueForKey:@"preferences"];
                if (prefs) {
                    [prefs setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
                }
            }
        } @catch (NSException *) {
        }
        @try {
            if (config) {
                // WKAudiovisualMediaTypeNone = 0, All = NSUIntegerMax
                [config setValue:@(_mediaPlaybackRequiresUserAction ? (NSUInteger)NSUIntegerMax : 0u)
                          forKey:@"mediaTypesRequiringUserActionForPlayback"];
            }
        } @catch (NSException *) {
        }
        [self _lc32InstallViewportScriptIfNeededOnConfig:config];
    }

    UIView *wkView = nil;
    SEL initWithConfigSel = @selector(initWithFrame:configuration:);
    if (config && [wkClass instancesRespondToSelector:initWithConfigSel]) {
        id allocated = [wkClass alloc];
        wkView = ((id (*)(id, SEL, CGRect, id))objc_msgSend)(
            allocated, initWithConfigSel, self.bounds, config);
    } else {
        wkView = [[wkClass alloc] initWithFrame:self.bounds];
    }
    [config release];

    if (!wkView) return nil;
    wkView.autoresizingMask =
        UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    SEL setNavDel = @selector(setNavigationDelegate:);
    if ([wkView respondsToSelector:setNavDel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(wkView, setNavDel, self);
    }
    [self _lc32ApplyTransparencyToWebView:wkView];
    [self addSubview:wkView];
    _webView = wkView; // retained by alloc/init
    return _webView;
}

- (void)_lc32InitDefaults {
    _allowsInlineMediaPlayback = YES;
    _mediaPlaybackRequiresUserAction = YES;
    _mediaPlaybackAllowsAirPlay = YES;
    _keyboardDisplayRequiresUserAction = YES;
    _dataDetectorTypes = 0;
    _paginationMode = 0;
    _pageLength = 0.0;
    _gapBetweenPages = 0.0;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self _lc32InitDefaults];
        if (NSThread.isMainThread) {
            [self _lc32EnsureWebView];
        }
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self _lc32InitDefaults];
        if (NSThread.isMainThread) {
            [self _lc32EnsureWebView];
        }
    }
    return self;
}

- (void)setOpaque:(BOOL)opaque {
    _hasExplicitOpaque = YES;
    _explicitOpaque = opaque;
    [super setOpaque:opaque];
    [self _lc32ApplyTransparencyToWebView:_webView];
}

- (void)setBackgroundColor:(UIColor *)backgroundColor {
    if (_explicitBackgroundColor != backgroundColor) {
        [_explicitBackgroundColor release];
        _explicitBackgroundColor = [backgroundColor retain];
    }
    [super setBackgroundColor:backgroundColor];
    [self _lc32ApplyTransparencyToWebView:_webView];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    if (_webView) {
        _webView.frame = self.bounds;
    }
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}

- (UIScrollView *)scrollView {
    UIView *wk = [self _lc32EnsureWebView];
    if (!wk) return nil;
    SEL sel = @selector(scrollView);
    if ([wk respondsToSelector:sel]) {
        return ((UIScrollView *(*)(id, SEL))objc_msgSend)(wk, sel);
    }
    return nil;
}

- (NSURLRequest *)request {
    UIView *wk = _webView;
    if (wk) {
        SEL urlSel = @selector(URL);
        if ([wk respondsToSelector:urlSel]) {
            NSURL *url = ((NSURL *(*)(id, SEL))objc_msgSend)(wk, urlSel);
            if (url) {
                return [NSURLRequest requestWithURL:url];
            }
        }
    }
    return _lastRequest;
}

- (BOOL)isLoading {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(isLoading)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(wk, @selector(isLoading));
    }
    return _loading;
}

- (BOOL)canGoBack {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(canGoBack)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(wk, @selector(canGoBack));
    }
    return NO;
}

- (BOOL)canGoForward {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(canGoForward)]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(wk, @selector(canGoForward));
    }
    return NO;
}

- (BOOL)scalesPageToFit {
    return _scalesPageToFit;
}

- (void)setScalesPageToFit:(BOOL)scalesPageToFit {
    _scalesPageToFit = scalesPageToFit;
    if (scalesPageToFit && _webView && !_hasViewportScript) {
        @try {
            id config = [_webView valueForKey:@"configuration"];
            [self _lc32InstallViewportScriptIfNeededOnConfig:config];
        } @catch (NSException *) {
        }
    }
}

- (NSUInteger)dataDetectorTypes {
    return _dataDetectorTypes;
}

- (void)setDataDetectorTypes:(NSUInteger)dataDetectorTypes {
    _dataDetectorTypes = dataDetectorTypes;
}

- (BOOL)allowsInlineMediaPlayback {
    return _allowsInlineMediaPlayback;
}

- (void)setAllowsInlineMediaPlayback:(BOOL)allowsInlineMediaPlayback {
    _allowsInlineMediaPlayback = allowsInlineMediaPlayback;
}

- (BOOL)mediaPlaybackRequiresUserAction {
    return _mediaPlaybackRequiresUserAction;
}

- (void)setMediaPlaybackRequiresUserAction:(BOOL)requiresUserAction {
    _mediaPlaybackRequiresUserAction = requiresUserAction;
}

- (BOOL)mediaPlaybackAllowsAirPlay {
    return _mediaPlaybackAllowsAirPlay;
}

- (void)setMediaPlaybackAllowsAirPlay:(BOOL)allowsAirPlay {
    _mediaPlaybackAllowsAirPlay = allowsAirPlay;
}

- (BOOL)suppressesIncrementalRendering {
    return _suppressesIncrementalRendering;
}

- (void)setSuppressesIncrementalRendering:(BOOL)suppresses {
    _suppressesIncrementalRendering = suppresses;
}

- (BOOL)keyboardDisplayRequiresUserAction {
    return _keyboardDisplayRequiresUserAction;
}

- (void)setKeyboardDisplayRequiresUserAction:(BOOL)requiresUserAction {
    _keyboardDisplayRequiresUserAction = requiresUserAction;
}

- (BOOL)detectsPhoneNumbers {
    return _detectsPhoneNumbers;
}

- (void)setDetectsPhoneNumbers:(BOOL)detectsPhoneNumbers {
    _detectsPhoneNumbers = detectsPhoneNumbers;
    if (detectsPhoneNumbers) {
        _dataDetectorTypes |= (1u << 0); // UIDataDetectorTypePhoneNumber
    } else {
        _dataDetectorTypes &= ~(1u << 0);
    }
}

- (NSInteger)paginationMode {
    return _paginationMode;
}

- (void)setPaginationMode:(NSInteger)paginationMode {
    _paginationMode = paginationMode;
}

- (CGFloat)pageLength {
    return _pageLength;
}

- (void)setPageLength:(CGFloat)pageLength {
    _pageLength = pageLength;
}

- (CGFloat)gapBetweenPages {
    return _gapBetweenPages;
}

- (void)setGapBetweenPages:(CGFloat)gapBetweenPages {
    _gapBetweenPages = gapBetweenPages;
}

- (NSUInteger)pageCount {
    return 1;
}

- (void)loadRequest:(NSURLRequest *)request {
    if (!request) return;
    [_lastRequest release];
    _lastRequest = [request copy];
    NSURLRequest *copiedRequest = [request copy];
    void (^doLoad)(void) = ^{
        UIView *wk = [self _lc32EnsureWebView];
        if (!wk) {
            [copiedRequest release];
            return;
        }
        NSURL *url = copiedRequest.URL;
        if (url && url.isFileURL) {
            SEL loadFileSel = @selector(loadFileURL:allowingReadAccessToURL:);
            if ([wk respondsToSelector:loadFileSel]) {
                @try {
                    id config = [wk valueForKey:@"configuration"];
                    id prefs = config ? [config valueForKey:@"preferences"] : nil;
                    if (prefs) {
                        [prefs setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
                    }
                } @catch (NSException *) {
                }
                NSURL *readAccessURL = [url URLByDeletingLastPathComponent];
                NSURL *bundleURL = NSBundle.mainBundle.bundleURL;
                if (bundleURL && url.path && bundleURL.path &&
                    [url.path hasPrefix:bundleURL.path]) {
                    readAccessURL = bundleURL;
                }
                if (!readAccessURL) {
                    readAccessURL = bundleURL ?: url;
                }
                ((id (*)(id, SEL, NSURL *, NSURL *))objc_msgSend)(
                    wk, loadFileSel, url, readAccessURL);
                [copiedRequest release];
                return;
            }
        }
        SEL sel = @selector(loadRequest:);
        if ([wk respondsToSelector:sel]) {
            ((id (*)(id, SEL, NSURLRequest *))objc_msgSend)(wk, sel, copiedRequest);
        }
        [copiedRequest release];
    };
    if (NSThread.isMainThread) doLoad();
    else dispatch_async(dispatch_get_main_queue(), doLoad);
}

- (void)loadHTMLString:(NSString *)string baseURL:(NSURL *)baseURL {
    NSString *copiedString = [string copy];
    NSURL *copiedURL = [baseURL copy];
    void (^doLoad)(void) = ^{
        UIView *wk = [self _lc32EnsureWebView];
        if (wk) {
            SEL sel = @selector(loadHTMLString:baseURL:);
            if ([wk respondsToSelector:sel]) {
                ((id (*)(id, SEL, NSString *, NSURL *))objc_msgSend)(
                    wk, sel, copiedString ?: @"", copiedURL);
            }
        }
        [copiedString release];
        [copiedURL release];
    };
    if (NSThread.isMainThread) doLoad();
    else dispatch_async(dispatch_get_main_queue(), doLoad);
}

- (void)loadData:(NSData *)data
        MIMEType:(NSString *)MIMEType
textEncodingName:(NSString *)textEncodingName
         baseURL:(NSURL *)baseURL {
    NSData *copiedData = [data copy];
    NSString *copiedMIME = [MIMEType copy];
    NSString *copiedEncoding = [textEncodingName copy];
    NSURL *copiedURL = [baseURL copy];
    void (^doLoad)(void) = ^{
        UIView *wk = [self _lc32EnsureWebView];
        if (wk && copiedData) {
            SEL sel = @selector(loadData:MIMEType:characterEncodingName:baseURL:);
            if ([wk respondsToSelector:sel]) {
                ((id (*)(id, SEL, NSData *, NSString *, NSString *, NSURL *))objc_msgSend)(
                    wk, sel,
                    copiedData,
                    copiedMIME ?: @"text/html",
                    copiedEncoding ?: @"utf-8",
                    copiedURL);
            }
        }
        [copiedData release];
        [copiedMIME release];
        [copiedEncoding release];
        [copiedURL release];
    };
    if (NSThread.isMainThread) doLoad();
    else dispatch_async(dispatch_get_main_queue(), doLoad);
}

- (void)stopLoading {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(stopLoading)]) {
        ((void (*)(id, SEL))objc_msgSend)(wk, @selector(stopLoading));
    }
    _loading = NO;
}

- (void)reload {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(reload)]) {
        ((id (*)(id, SEL))objc_msgSend)(wk, @selector(reload));
    }
}

- (void)goBack {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(goBack)]) {
        ((id (*)(id, SEL))objc_msgSend)(wk, @selector(goBack));
    }
}

- (void)goForward {
    UIView *wk = _webView;
    if (wk && [wk respondsToSelector:@selector(goForward)]) {
        ((id (*)(id, SEL))objc_msgSend)(wk, @selector(goForward));
    }
}

- (NSString *)stringByEvaluatingJavaScriptFromString:(NSString *)script {
    if (!script.length) return @"";
    SEL evalSel = @selector(evaluateJavaScript:completionHandler:);

    LC32JSEvalResultBox *box = [[LC32JSEvalResultBox alloc] init];
    if (NSThread.isMainThread) {
        UIView *wk = [self _lc32EnsureWebView];
        if (!wk || ![wk respondsToSelector:evalSel]) {
            [box release];
            return @"";
        }
        ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(
            wk, evalSel, script, ^(id result, NSError *error) {
                (void)error;
                if (result) {
                    NSString *str = [result isKindOfClass:NSString.class]
                        ? [(NSString *)result copy]
                        : [[NSString stringWithFormat:@"%@", result] copy];
                    [box->_value release];
                    box->_value = str;
                }
                box->_done = YES;
            });
        // Best-effort short bounded pump on main thread without deadlocking.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 0.15;
        while (!box->_done && CFAbsoluteTimeGetCurrent() < deadline) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, true);
        }
        NSString *output = box->_done && box->_value
            ? [box->_value retain] : [@"" retain];
        [box release];
        return [output autorelease];
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    box->_sem = sem;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *wk = [self _lc32EnsureWebView];
        if (!wk || ![wk respondsToSelector:evalSel]) {
            @synchronized(box) {
                box->_done = YES;
            }
            if (box->_sem) {
                dispatch_semaphore_signal(box->_sem);
            }
            return;
        }
        ((void (*)(id, SEL, NSString *, void (^)(id, NSError *)))objc_msgSend)(
            wk, evalSel, script, ^(id result, NSError *error) {
                (void)error;
                if (result) {
                    NSString *str = [result isKindOfClass:NSString.class]
                        ? [(NSString *)result copy]
                        : [[NSString stringWithFormat:@"%@", result] copy];
                    @synchronized(box) {
                        [box->_value release];
                        box->_value = str;
                    }
                }
                @synchronized(box) {
                    box->_done = YES;
                }
                if (box->_sem) {
                    dispatch_semaphore_signal(box->_sem);
                }
            });
    });
    long timedOut = dispatch_semaphore_wait(
        sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)));
    NSString *output = nil;
    @synchronized(box) {
        output = (timedOut == 0 && box->_done && box->_value)
            ? [box->_value retain] : [@"" retain];
    }
    [box release];
    return [output autorelease];
}

#pragma mark - Dynamic WKNavigationDelegate callbacks

- (NSInteger)_lc32MapNavigationType:(NSInteger)wkType {
    // WKNavigationType: 0=LinkActivated, 1=FormSubmitted, 2=BackForward,
    // 3=Reload, 4=FormResubmitted, -1=Other
    // UIWebViewNavigationType: 0=LinkClicked, 1=FormSubmitted, 2=BackForward,
    // 3=Reload, 4=FormResubmitted, 5=Other
    switch (wkType) {
        case 0:
        case 1:
        case 2:
        case 3:
        case 4:
            return wkType;
        default:
            return 5;
    }
}

- (void)webView:(id)webView
    decidePolicyForNavigationAction:(id)navigationAction
                    decisionHandler:(void (^)(NSInteger))decisionHandler {
    (void)webView;
    BOOL allow = YES;
    NSURLRequest *request = nil;
    NSInteger navType = 5;
    if (navigationAction) {
        SEL reqSel = @selector(request);
        if ([navigationAction respondsToSelector:reqSel]) {
            request = ((NSURLRequest *(*)(id, SEL))objc_msgSend)(
                navigationAction, reqSel);
        }
        SEL typeSel = @selector(navigationType);
        if ([navigationAction respondsToSelector:typeSel]) {
            NSInteger wkType = ((NSInteger (*)(id, SEL))objc_msgSend)(
                navigationAction, typeSel);
            navType = [self _lc32MapNavigationType:wkType];
        }
    }
    if (request) {
        [_lastRequest release];
        _lastRequest = [request copy];
    }
    id delegate = _delegate;
    SEL shouldStartSel =
        @selector(webView:shouldStartLoadWithRequest:navigationType:);
    if (delegate && request && [delegate respondsToSelector:shouldStartSel]) {
        allow = ((BOOL (*)(id, SEL, id, NSURLRequest *, NSInteger))objc_msgSend)(
            delegate, shouldStartSel, self, request, navType);
    }
    if (decisionHandler) {
        // WKNavigationActionPolicyAllow = 1, Cancel = 0
        decisionHandler(allow ? 1 : 0);
    }
}

- (void)webView:(id)webView didStartProvisionalNavigation:(id)navigation {
    (void)webView;
    (void)navigation;
    _loading = YES;
    id delegate = _delegate;
    SEL sel = @selector(webViewDidStartLoad:);
    if (delegate && [delegate respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel, self);
    }
}

- (void)webView:(id)webView didFinishNavigation:(id)navigation {
    (void)webView;
    (void)navigation;
    _loading = NO;
    id delegate = _delegate;
    SEL sel = @selector(webViewDidFinishLoad:);
    if (delegate && [delegate respondsToSelector:sel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(delegate, sel, self);
    }
}

- (void)webView:(id)webView
    didFailNavigation:(id)navigation
            withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    _loading = NO;
    id delegate = _delegate;
    SEL sel = @selector(webView:didFailLoadWithError:);
    if (delegate && [delegate respondsToSelector:sel]) {
        ((void (*)(id, SEL, id, NSError *))objc_msgSend)(
            delegate, sel, self, error);
    }
}

- (void)webView:(id)webView
    didFailProvisionalNavigation:(id)navigation
                       withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    _loading = NO;
    id delegate = _delegate;
    SEL sel = @selector(webView:didFailLoadWithError:);
    if (delegate && [delegate respondsToSelector:sel]) {
        ((void (*)(id, SEL, id, NSError *))objc_msgSend)(
            delegate, sel, self, error);
    }
}

@end

#pragma mark - In-memory isolated named UIPasteboard (MRC)

@interface LC32LocalPasteboard : NSObject {
@private
    NSString *_name;
    NSMutableArray<NSMutableDictionary<NSString *, id> *> *_items;
    NSInteger _changeCount;
    BOOL _persistent;
}
- (instancetype)initWithName:(NSString *)name;
@end

@implementation LC32LocalPasteboard

- (instancetype)initWithName:(NSString *)name {
    self = [super init];
    if (self) {
        _name = [name copy];
        _items = [[NSMutableArray alloc] init];
        _changeCount = 0;
        _persistent = NO;
    }
    return self;
}

- (void)dealloc {
    [_name release];
    [_items release];
    [super dealloc];
}

- (NSString *)name {
    return _name;
}

- (NSInteger)changeCount {
    @synchronized(self) {
        return _changeCount;
    }
}

- (NSInteger)numberOfItems {
    @synchronized(self) {
        return (NSInteger)_items.count;
    }
}

- (BOOL)isPersistent {
    return _persistent;
}

- (void)setPersistent:(BOOL)persistent {
    _persistent = persistent;
}

- (NSArray<NSDictionary<NSString *, id> *> *)items {
    @synchronized(self) {
        return [[_items copy] autorelease];
    }
}

- (void)setItems:(NSArray<NSDictionary<NSString *, id> *> *)items {
    @synchronized(self) {
        [_items removeAllObjects];
        for (NSDictionary *item in items) {
            if ([item isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *copy = [item mutableCopy];
                [_items addObject:copy];
                [copy release];
            }
        }
        _changeCount += 1;
    }
}

- (void)setItems:(NSArray<NSDictionary<NSString *, id> *> *)items
         options:(NSDictionary *)options {
    (void)options;
    [self setItems:items];
}

- (void)addItems:(NSArray<NSDictionary<NSString *, id> *> *)items {
    @synchronized(self) {
        for (NSDictionary *item in items) {
            if ([item isKindOfClass:NSDictionary.class]) {
                NSMutableDictionary *copy = [item mutableCopy];
                [_items addObject:copy];
                [copy release];
            }
        }
        _changeCount += 1;
    }
}

- (NSArray<NSString *> *)pasteboardTypes {
    @synchronized(self) {
        if (!_items.count) return @[];
        return _items.firstObject.allKeys;
    }
}

- (BOOL)containsPasteboardTypes:(NSArray<NSString *> *)pasteboardTypes {
    @synchronized(self) {
        if (!_items.count) return NO;
        NSDictionary *first = _items.firstObject;
        for (NSString *type in pasteboardTypes) {
            if (first[type]) return YES;
        }
        return NO;
    }
}

- (NSData *)dataForPasteboardType:(NSString *)pasteboardType {
    if (!pasteboardType) return nil;
    @synchronized(self) {
        if (!_items.count) return nil;
        id value = _items.firstObject[pasteboardType];
        if ([value isKindOfClass:NSData.class]) return value;
        if ([value isKindOfClass:NSString.class]) {
            return [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
        }
        return nil;
    }
}

- (id)valueForPasteboardType:(NSString *)pasteboardType {
    if (!pasteboardType) return nil;
    @synchronized(self) {
        if (!_items.count) return nil;
        return _items.firstObject[pasteboardType];
    }
}

- (void)setData:(NSData *)data forPasteboardType:(NSString *)pasteboardType {
    if (!pasteboardType) return;
    @synchronized(self) {
        if (!_items.count) {
            NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
            [_items addObject:dict];
            [dict release];
        }
        if (data) {
            _items.firstObject[pasteboardType] = data;
        } else {
            [_items.firstObject removeObjectForKey:pasteboardType];
        }
        _changeCount += 1;
    }
}

- (void)setValue:(id)value forPasteboardType:(NSString *)pasteboardType {
    if (!pasteboardType) return;
    @synchronized(self) {
        if (!_items.count) {
            NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
            [_items addObject:dict];
            [dict release];
        }
        if (value) {
            _items.firstObject[pasteboardType] = value;
        } else {
            [_items.firstObject removeObjectForKey:pasteboardType];
        }
        _changeCount += 1;
    }
}

- (NSString *)string {
    id val = [self valueForPasteboardType:@"public.utf8-plain-text"];
    if ([val isKindOfClass:NSString.class]) return val;
    if ([val isKindOfClass:NSData.class]) {
        return [[[NSString alloc] initWithData:val
                                      encoding:NSUTF8StringEncoding] autorelease];
    }
    return nil;
}

- (void)setString:(NSString *)string {
    [self setValue:string forPasteboardType:@"public.utf8-plain-text"];
}

- (NSArray<NSString *> *)strings {
    NSString *s = self.string;
    return s ? @[s] : nil;
}

- (void)setStrings:(NSArray<NSString *> *)strings {
    self.string = strings.firstObject;
}

- (NSURL *)URL {
    id val = [self valueForPasteboardType:@"public.url"];
    if ([val isKindOfClass:NSURL.class]) return val;
    if ([val isKindOfClass:NSString.class]) return [NSURL URLWithString:val];
    return nil;
}

- (void)setURL:(NSURL *)URL {
    [self setValue:URL forPasteboardType:@"public.url"];
}

- (NSArray<NSURL *> *)URLs {
    NSURL *u = self.URL;
    return u ? @[u] : nil;
}

- (void)setURLs:(NSArray<NSURL *> *)URLs {
    self.URL = URLs.firstObject;
}

- (UIImage *)image {
    id val = [self valueForPasteboardType:@"public.image"];
    return [val isKindOfClass:UIImage.class] ? val : nil;
}

- (void)setImage:(UIImage *)image {
    [self setValue:image forPasteboardType:@"public.image"];
}

- (NSArray<UIImage *> *)images {
    UIImage *img = self.image;
    return img ? @[img] : nil;
}

- (void)setImages:(NSArray<UIImage *> *)images {
    self.image = images.firstObject;
}

- (UIColor *)color {
    id val = [self valueForPasteboardType:@"com.apple.uikit.color"];
    return [val isKindOfClass:UIColor.class] ? val : nil;
}

- (void)setColor:(UIColor *)color {
    [self setValue:color forPasteboardType:@"com.apple.uikit.color"];
}

- (NSArray<UIColor *> *)colors {
    UIColor *c = self.color;
    return c ? @[c] : nil;
}

- (void)setColors:(NSArray<UIColor *> *)colors {
    self.color = colors.firstObject;
}

@end

static NSMutableDictionary<NSString *, LC32LocalPasteboard *> *LC32LocalPasteboards(void) {
    static NSMutableDictionary *sPasteboards = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sPasteboards = [[NSMutableDictionary alloc] init];
    });
    return sPasteboards;
}

static BOOL LC32IsIsolatedPasteboardName(NSString *name) {
    if (!name || !name.length) return NO;
    if ([name isEqualToString:UIPasteboardNameGeneral]) return NO;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    if ([name isEqualToString:UIPasteboardNameFind]) return NO;
#pragma clang diagnostic pop
    return YES;
}

@interface UIPasteboard (LC32LocalIsolation)
+ (UIPasteboard *)lc32_guestPasteboardWithName:(NSString *)name create:(BOOL)create;
+ (void)lc32_guestRemovePasteboardWithName:(NSString *)name;
@end

@implementation UIPasteboard (LC32LocalIsolation)

+ (void)load {
    Class meta = object_getClass(self);
    LC32RegisterHostSelectorHook(meta, @selector(pasteboardWithName:create:),
        {@selector(lc32_guestPasteboardWithName:create:), nullptr});
    LC32RegisterHostSelectorHook(meta, @selector(removePasteboardWithName:),
        {@selector(lc32_guestRemovePasteboardWithName:), nullptr});
}

+ (UIPasteboard *)lc32_guestPasteboardWithName:(NSString *)name create:(BOOL)create {
    if (LC32IsIsolatedPasteboardName(name)) {
        NSMutableDictionary *table = LC32LocalPasteboards();
        @synchronized(table) {
            LC32LocalPasteboard *pb = table[name];
            if (!pb && create) {
                pb = [[LC32LocalPasteboard alloc] initWithName:name];
                table[name] = pb;
                [pb release];
            }
            return (UIPasteboard *)pb;
        }
    }
    const SEL original = @selector(pasteboardWithName:create:);
    using Factory = UIPasteboard *(*)(id, SEL, NSString *, BOOL);
    return ((Factory)LC32NativeHostMethod(self, original))(
        self, original, name, create);
}

+ (void)lc32_guestRemovePasteboardWithName:(NSString *)name {
    if (LC32IsIsolatedPasteboardName(name)) {
        NSMutableDictionary *table = LC32LocalPasteboards();
        @synchronized(table) {
            [table removeObjectForKey:name];
        }
        return;
    }
    const SEL original = @selector(removePasteboardWithName:);
    using Remover = void (*)(id, SEL, NSString *);
    ((Remover)LC32NativeHostMethod(self, original))(self, original, name);
}

@end

static Class sHostUIWebViewClass = Nil;

static id LC32UIWebViewAllocHook(id self, SEL _cmd) {
    if (self == sHostUIWebViewClass && LC32ShouldForceWKWebView()) {
        return [LC32FallbackUIWebView alloc];
    }
    using AllocIMP = id (*)(id, SEL);
    return ((AllocIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd);
}

static id LC32UIWebViewAllocWithZoneHook(id self, SEL _cmd, NSZone *zone) {
    if (self == sHostUIWebViewClass && LC32ShouldForceWKWebView()) {
        return [LC32FallbackUIWebView allocWithZone:zone];
    }
    using AllocZoneIMP = id (*)(id, SEL, NSZone *);
    return ((AllocZoneIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd, zone);
}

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
    Class uiWebViewClass = NSClassFromString(@"UIWebView");
    if (!uiWebViewClass) {
        LC32RegisterLegacyClass("UIWebView", LC32FallbackUIWebView.class);
    } else if (uiWebViewClass != LC32FallbackUIWebView.class &&
               LC32ShouldForceWKWebView()) {
        sHostUIWebViewClass = uiWebViewClass;
        Class meta = object_getClass(uiWebViewClass);
        SEL allocRepl = @selector(lc32_uiWebViewAlloc);
        SEL allocZoneRepl = @selector(lc32_uiWebViewAllocWithZone:);
        class_addMethod(meta, allocRepl, (IMP)LC32UIWebViewAllocHook, "@@:");
        class_addMethod(meta, allocZoneRepl, (IMP)LC32UIWebViewAllocWithZoneHook, "@@:^{_NSZone=}");
        LC32RegisterHostSelectorHook(meta, @selector(alloc),
            {allocRepl, nullptr});
        LC32RegisterHostSelectorHook(meta, @selector(allocWithZone:),
            {allocZoneRepl, nullptr});
    }
}
@end
