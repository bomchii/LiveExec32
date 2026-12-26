#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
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

static Class sHostUIWebViewClass = Nil;

static NSTimeInterval LC32JSEvalTimeoutSeconds(void) {
    const char *env = getenv("LC32_JS_EVAL_TIMEOUT_MS");
    if (env && env[0] != '\0') {
        char *end = NULL;
        long ms = strtol(env, &end, 10);
        if (end != env && ms > 0) {
            if (ms < 10) ms = 10;
            if (ms > 30000) ms = 30000;
            return (NSTimeInterval)ms / 1000.0;
        }
    }
    return 1.0;
}

static NSString *LC32StringFromJSResult(id result) {
    if (!result || [result isKindOfClass:[NSNull class]]) {
        return @"";
    }
    if ([result isKindOfClass:[NSString class]]) {
        return (NSString *)result;
    }
    if (CFGetTypeID((CFTypeRef)result) == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)result) ? @"true" : @"false";
    }
    return [NSString stringWithFormat:@"%@", result];
}

static NSString *LC32EscapeHTMLAttribute(NSString *value) {
    if (!value) return @"";
    NSMutableString *escaped = [value mutableCopy];
    [escaped replaceOccurrencesOfString:@"&" withString:@"&amp;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"\"" withString:@"&quot;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@"<" withString:@"&lt;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    [escaped replaceOccurrencesOfString:@">" withString:@"&gt;"
                                options:0 range:NSMakeRange(0, escaped.length)];
    return [escaped autorelease];
}

@interface LC32FallbackUIWebView : UIView <WKUIDelegate>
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
    BOOL _hasStartedNavigation;
    BOOL _configDirty;
    NSUInteger _dataDetectorTypes;
    NSInteger _paginationMode;
    CGFloat _pageLength;
    CGFloat _gapBetweenPages;
    UIColor *_explicitBackgroundColor;
    UIView *_webView;
    NSURLRequest *_lastRequest;
    NSString *_tempHTMLPath;
}

- (void)_lc32RemoveTempHTMLFile {
    if (_tempHTMLPath) {
        [[NSFileManager defaultManager] removeItemAtPath:_tempHTMLPath error:nil];
        [_tempHTMLPath release];
        _tempHTMLPath = nil;
    }
}

- (void)_lc32DestroyWebView {
    if (!_webView) return;
    SEL setNavDel = @selector(setNavigationDelegate:);
    if ([_webView respondsToSelector:setNavDel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(_webView, setNavDel, nil);
    }
    SEL setUIDel = @selector(setUIDelegate:);
    if ([_webView respondsToSelector:setUIDel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(_webView, setUIDel, nil);
    }
    [_webView removeFromSuperview];
    [_webView release];
    _webView = nil;
    _hasViewportScript = NO;
}

- (void)dealloc {
    _delegate = nil;
    [self _lc32DestroyWebView];
    [self _lc32RemoveTempHTMLFile];
    [_explicitBackgroundColor release];
    _explicitBackgroundColor = nil;
    [_lastRequest release];
    _lastRequest = nil;
    [super dealloc];
}

- (BOOL)isKindOfClass:(Class)aClass {
    if (sHostUIWebViewClass && aClass == sHostUIWebViewClass) {
        return YES;
    }
    return [super isKindOfClass:aClass];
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
    if (_webView && _configDirty && !_hasStartedNavigation) {
        [self _lc32DestroyWebView];
    }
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
        SEL mediaActionSel = @selector(setMediaTypesRequiringUserActionForPlayback:);
        NSUInteger mediaTypes = _mediaPlaybackRequiresUserAction
            ? (NSUInteger)WKAudiovisualMediaTypeAll
            : (NSUInteger)WKAudiovisualMediaTypeNone;
        if (config && [config respondsToSelector:mediaActionSel]) {
            ((void (*)(id, SEL, NSUInteger))objc_msgSend)(
                config, mediaActionSel, mediaTypes);
        } else {
            @try {
                if (config) {
                    [config setValue:@(mediaTypes)
                              forKey:@"mediaTypesRequiringUserActionForPlayback"];
                }
            } @catch (NSException *) {
            }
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
    SEL setUIDel = @selector(setUIDelegate:);
    if ([wkView respondsToSelector:setUIDel]) {
        ((void (*)(id, SEL, id))objc_msgSend)(wkView, setUIDel, self);
    }
    [self _lc32ApplyTransparencyToWebView:wkView];
    [self addSubview:wkView];
    _webView = wkView; // retained by alloc/init
    _configDirty = NO;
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
    _hasStartedNavigation = NO;
    _configDirty = NO;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self _lc32InitDefaults];
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if (self) {
        [self _lc32InitDefaults];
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
    if (_dataDetectorTypes != dataDetectorTypes) {
        _dataDetectorTypes = dataDetectorTypes;
        if (!_hasStartedNavigation) {
            _configDirty = YES;
        }
    }
}

- (BOOL)allowsInlineMediaPlayback {
    return _allowsInlineMediaPlayback;
}

- (void)setAllowsInlineMediaPlayback:(BOOL)allowsInlineMediaPlayback {
    if (_allowsInlineMediaPlayback != allowsInlineMediaPlayback) {
        _allowsInlineMediaPlayback = allowsInlineMediaPlayback;
        if (!_hasStartedNavigation) {
            _configDirty = YES;
        }
    }
}

- (BOOL)mediaPlaybackRequiresUserAction {
    return _mediaPlaybackRequiresUserAction;
}

- (void)setMediaPlaybackRequiresUserAction:(BOOL)requiresUserAction {
    if (_mediaPlaybackRequiresUserAction != requiresUserAction) {
        _mediaPlaybackRequiresUserAction = requiresUserAction;
        if (!_hasStartedNavigation) {
            _configDirty = YES;
        }
    }
}

- (BOOL)mediaPlaybackAllowsAirPlay {
    return _mediaPlaybackAllowsAirPlay;
}

- (void)setMediaPlaybackAllowsAirPlay:(BOOL)allowsAirPlay {
    if (_mediaPlaybackAllowsAirPlay != allowsAirPlay) {
        _mediaPlaybackAllowsAirPlay = allowsAirPlay;
        if (!_hasStartedNavigation) {
            _configDirty = YES;
        }
    }
}

- (BOOL)suppressesIncrementalRendering {
    return _suppressesIncrementalRendering;
}

- (void)setSuppressesIncrementalRendering:(BOOL)suppresses {
    if (_suppressesIncrementalRendering != suppresses) {
        _suppressesIncrementalRendering = suppresses;
        if (!_hasStartedNavigation) {
            _configDirty = YES;
        }
    }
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
    NSUInteger updated = detectsPhoneNumbers
        ? (_dataDetectorTypes | (1u << 0)) // UIDataDetectorTypePhoneNumber
        : (_dataDetectorTypes & ~(1u << 0));
    [self setDataDetectorTypes:updated];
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
        _hasStartedNavigation = YES;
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
            _hasStartedNavigation = YES;
            NSString *html = copiedString ?: @"";
            if (copiedURL && copiedURL.isFileURL) {
                @try {
                    id config = [wk valueForKey:@"configuration"];
                    id prefs = config ? [config valueForKey:@"preferences"] : nil;
                    if (prefs) {
                        [prefs setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
                        [prefs setValue:@YES forKey:@"allowUniversalAccessFromFileURLs"];
                    }
                } @catch (NSException *) {
                }
                SEL loadFileSel = @selector(loadFileURL:allowingReadAccessToURL:);
                if ([wk respondsToSelector:loadFileSel] && copiedURL.path.length > 0) {
                    NSFileManager *fm = [NSFileManager defaultManager];
                    BOOL isDir = NO;
                    BOOL exists = [fm fileExistsAtPath:copiedURL.path isDirectory:&isDir];
                    NSURL *dirURL = (exists && isDir)
                        ? copiedURL
                        : [copiedURL URLByDeletingLastPathComponent];
                    BOOL dirIsDir = NO;
                    if (dirURL && dirURL.path.length > 0 &&
                        [fm fileExistsAtPath:dirURL.path isDirectory:&dirIsDir] &&
                        dirIsDir &&
                        [fm isReadableFileAtPath:dirURL.path]) {
                        BOOL dirWritable = [fm isWritableFileAtPath:dirURL.path];
                        NSURL *targetDir = dirWritable
                            ? dirURL
                            : [NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES];
                        NSString *fileName = [NSString stringWithFormat:@"lc32-webview-%@.html",
                                              [[NSUUID UUID] UUIDString]];
                        NSURL *tempFileURL = [targetDir URLByAppendingPathComponent:fileName];
                        NSString *htmlToWrite = html;
                        if (!dirWritable) {
                            NSRange baseRange = [html rangeOfString:@"<base "
                                                            options:NSCaseInsensitiveSearch];
                            if (baseRange.location == NSNotFound) {
                                NSString *baseTag = [NSString stringWithFormat:@"<base href=\"%@\">",
                                                     LC32EscapeHTMLAttribute(dirURL.absoluteString)];
                                NSRange headRange = [html rangeOfString:@"<head>"
                                                                options:NSCaseInsensitiveSearch];
                                if (headRange.location != NSNotFound) {
                                    NSMutableString *patched = [html mutableCopy];
                                    [patched insertString:baseTag
                                                  atIndex:NSMaxRange(headRange)];
                                    htmlToWrite = [patched autorelease];
                                } else {
                                    htmlToWrite = [baseTag stringByAppendingString:html];
                                }
                            }
                        }
                        NSData *htmlData = [htmlToWrite dataUsingEncoding:NSUTF8StringEncoding];
                        if (htmlData && [htmlData writeToURL:tempFileURL atomically:YES]) {
                            [self _lc32RemoveTempHTMLFile];
                            _tempHTMLPath = [tempFileURL.path copy];
                            NSURL *accessURL = dirWritable ? dirURL : tempFileURL;
                            ((id (*)(id, SEL, NSURL *, NSURL *))objc_msgSend)(
                                wk, loadFileSel, tempFileURL, accessURL);
                            [copiedString release];
                            [copiedURL release];
                            return;
                        }
                    }
                }
            }
            SEL sel = @selector(loadHTMLString:baseURL:);
            if ([wk respondsToSelector:sel]) {
                ((id (*)(id, SEL, NSString *, NSURL *))objc_msgSend)(
                    wk, sel, html, copiedURL);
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
            _hasStartedNavigation = YES;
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
    const NSTimeInterval timeoutSec = LC32JSEvalTimeoutSeconds();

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
                NSString *str = [LC32StringFromJSResult(result) copy];
                [box->_value release];
                box->_value = str;
                box->_done = YES;
            });
        // Best-effort bounded pump on main thread without deadlocking.
        CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + timeoutSec;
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
                NSString *str = [LC32StringFromJSResult(result) copy];
                @synchronized(box) {
                    [box->_value release];
                    box->_value = str;
                    box->_done = YES;
                }
                if (box->_sem) {
                    dispatch_semaphore_signal(box->_sem);
                }
            });
    });
    const int64_t waitMs = (int64_t)(timeoutSec * 1000.0) + 100;
    long timedOut = dispatch_semaphore_wait(
        sem, dispatch_time(DISPATCH_TIME_NOW, waitMs * (int64_t)NSEC_PER_MSEC));
    NSString *output = nil;
    @synchronized(box) {
        output = (timedOut == 0 && box->_done && box->_value)
            ? [box->_value retain] : [@"" retain];
    }
    [box release];
    return [output autorelease];
}

#pragma mark - Dynamic WKUIDelegate callbacks

- (UIViewController *)_lc32PresentingViewController {
    UIResponder *responder = self;
    while (responder) {
        if ([responder isKindOfClass:[UIViewController class]]) {
            UIViewController *vc = (UIViewController *)responder;
            while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
                vc = vc.presentedViewController;
            }
            return vc;
        }
        responder = responder.nextResponder;
    }
    UIWindow *window = self.window;
    if (!window) {
        UIApplication *app = UIApplication.sharedApplication;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        window = app.keyWindow;
        if (!window) window = app.windows.firstObject;
#pragma clang diagnostic pop
        if (!window) {
            for (UIScene *scene in app.connectedScenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                UIWindowScene *ws = (UIWindowScene *)scene;
                for (UIWindow *candidate in ws.windows) {
                    if (candidate.isKeyWindow) {
                        window = candidate;
                        break;
                    }
                    if (!window) window = candidate;
                }
                if (window) break;
            }
        }
    }
    UIViewController *vc = window.rootViewController;
    while (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
        vc = vc.presentedViewController;
    }
    return vc;
}

- (void)webView:(WKWebView *)webView
    runJavaScriptAlertPanelWithMessage:(NSString *)message
                      initiatedByFrame:(WKFrameInfo *)frame
                     completionHandler:(void (^)(void))completionHandler {
    void (^done)(void) = [completionHandler copy];
    if (!NSThread.isMainThread) {
        NSString *msg = [message copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self webView:webView
                runJavaScriptAlertPanelWithMessage:msg
                                  initiatedByFrame:frame
                                 completionHandler:done];
            [msg release];
            [done release];
        });
        return;
    }
    UIViewController *vc = [self _lc32PresentingViewController];
    if (!vc) {
        if (done) done();
        [done release];
        return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:nil
                                            message:message ?: @""
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        (void)action;
        if (done) done();
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
    [done release];
}

- (void)webView:(WKWebView *)webView
    runJavaScriptConfirmPanelWithMessage:(NSString *)message
                        initiatedByFrame:(WKFrameInfo *)frame
                       completionHandler:(void (^)(BOOL result))completionHandler {
    void (^done)(BOOL) = [completionHandler copy];
    if (!NSThread.isMainThread) {
        NSString *msg = [message copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self webView:webView
                runJavaScriptConfirmPanelWithMessage:msg
                                    initiatedByFrame:frame
                                   completionHandler:done];
            [msg release];
            [done release];
        });
        return;
    }
    UIViewController *vc = [self _lc32PresentingViewController];
    if (!vc) {
        if (done) done(NO);
        [done release];
        return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:nil
                                            message:message ?: @""
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        (void)action;
        if (done) done(NO);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        (void)action;
        if (done) done(YES);
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
    [done release];
}

- (void)webView:(WKWebView *)webView
    runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
                              defaultText:(NSString *)defaultText
                         initiatedByFrame:(WKFrameInfo *)frame
                        completionHandler:(void (^)(NSString *result))completionHandler {
    void (^done)(NSString *) = [completionHandler copy];
    if (!NSThread.isMainThread) {
        NSString *p = [prompt copy];
        NSString *def = [defaultText copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self webView:webView
                runJavaScriptTextInputPanelWithPrompt:p
                                          defaultText:def
                                     initiatedByFrame:frame
                                    completionHandler:done];
            [p release];
            [def release];
            [done release];
        });
        return;
    }
    UIViewController *vc = [self _lc32PresentingViewController];
    if (!vc) {
        if (done) done(nil);
        [done release];
        return;
    }
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:nil
                                            message:prompt ?: @""
                                     preferredStyle:UIAlertControllerStyleAlert];
    __block UITextField *inputField = nil;
    NSString *initialText = defaultText ?: @"";
    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.text = initialText;
        inputField = textField;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction *action) {
        (void)action;
        if (done) done(nil);
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
        (void)action;
        if (done) done(inputField.text ?: @"");
    }]];
    [vc presentViewController:alert animated:YES completion:nil];
    [done release];
}

- (WKWebView *)webView:(WKWebView *)webView
    createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
               forNavigationAction:(WKNavigationAction *)navigationAction
                    windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)webView;
    (void)configuration;
    (void)windowFeatures;
    if (navigationAction && !navigationAction.targetFrame) {
        NSURLRequest *request = navigationAction.request;
        if (request) {
            BOOL allow = YES;
            id delegate = _delegate;
            SEL shouldStartSel =
                @selector(webView:shouldStartLoadWithRequest:navigationType:);
            if (delegate && [delegate respondsToSelector:shouldStartSel]) {
                NSInteger navType = [self _lc32MapNavigationType:
                    (NSInteger)navigationAction.navigationType];
                allow = ((BOOL (*)(id, SEL, id, NSURLRequest *, NSInteger))objc_msgSend)(
                    delegate, shouldStartSel, self, request, navType);
            }
            if (allow) {
                [self loadRequest:request];
            }
        }
    }
    return nil;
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
    _hasStartedNavigation = YES;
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
