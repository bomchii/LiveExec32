#import <iAd/iAd.h>
#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NSString *const ADErrorDomain = @"ADErrorDomain";
NSString *const ADClientErrorDomain = @"ADClientErrorDomain";

/*
 * These legacy constants' values intentionally differ from their exported
 * symbol names.  Older iAd clients compare the strings, so preserve the
 * values used by iOS rather than manufacturing names from the symbols.
 */
NSString *const ADBannerContentSizeIdentifierPortrait =
    @"ADBannerContentSizePortrait";
NSString *const ADBannerContentSizeIdentifierLandscape =
    @"ADBannerContentSizeLandscape";
NSString *const ADBannerContentSizeIdentifier320x50 =
    @"ADBannerContentSize320x50";
NSString *const ADBannerContentSizeIdentifier480x32 =
    @"ADBannerContentSize480x32";

#if __has_include(<iAd/ADBannerView.h>)
typedef ADAdType LC32ADAdType;
#else
typedef NSInteger LC32ADAdType;
@interface ADBannerView : UIView
@end
#endif

#if !__has_include(<iAd/ADInterstitialAd.h>)
@interface ADInterstitialAd : NSObject
@end
#endif

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

@implementation ADBannerView {
    id _delegate;
    BOOL _bannerLoaded;
    BOOL _bannerViewActionInProgress;
    LC32ADAdType _adType;
    NSString *_advertisingSection;
    NSSet *_requiredContentSizeIdentifiers;
    NSString *_currentContentSizeIdentifier;
}

+ (BOOL)requiresConstraintBasedLayout {
    return NO;
}

+ (CGSize)sizeFromBannerContentSizeIdentifier:(NSString *)contentSizeIdentifier {
    if([contentSizeIdentifier isEqualToString:ADBannerContentSizeIdentifierLandscape] ||
       [contentSizeIdentifier isEqualToString:ADBannerContentSizeIdentifier480x32]) {
        return CGSizeMake(480.0f, 32.0f);
    }
    return CGSizeMake(320.0f, 50.0f);
}

- (instancetype)initWithFrame:(CGRect)frame {
    (void)frame;
    self = [super initWithFrame:CGRectZero];
    if(self) {
        self.hidden = YES;
        self.alpha = 0.0f;
        self.userInteractionEnabled = NO;
        _currentContentSizeIdentifier = [ADBannerContentSizeIdentifierPortrait copy];
    }
    return self;
}

- (instancetype)initWithAdType:(LC32ADAdType)type {
    self = [self initWithFrame:CGRectZero];
    if(self) {
        _adType = type;
    }
    return self;
}

- (instancetype)initWithCoder:(NSCoder *)coder {
    self = [super initWithCoder:coder];
    if(self) {
        self.bounds = CGRectZero;
        self.hidden = YES;
        self.alpha = 0.0f;
        self.userInteractionEnabled = NO;
        _currentContentSizeIdentifier = [ADBannerContentSizeIdentifierPortrait copy];
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [_advertisingSection release];
    [_requiredContentSizeIdentifiers release];
    [_currentContentSizeIdentifier release];
    [super dealloc];
}

- (CGSize)sizeThatFits:(CGSize)size {
    (void)size;
    return CGSizeZero;
}

- (CGSize)intrinsicContentSize {
    return CGSizeZero;
}

- (void)setFrame:(CGRect)frame {
    (void)frame;
    [super setFrame:CGRectZero];
}

- (void)setBounds:(CGRect)bounds {
    (void)bounds;
    [super setBounds:CGRectZero];
}

- (void)setHidden:(BOOL)hidden {
    (void)hidden;
    [super setHidden:YES];
}

- (void)setAlpha:(CGFloat)alpha {
    (void)alpha;
    [super setAlpha:0.0f];
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
    if(!delegate) return;
    SEL failSelector = @selector(bannerView:didFailToReceiveAdWithError:);
    if([delegate respondsToSelector:failSelector]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(self->_delegate == delegate &&
               [delegate respondsToSelector:failSelector]) {
                NSError *error = [NSError errorWithDomain:ADErrorDomain
                                                     code:5
                                                 userInfo:nil];
                [delegate performSelector:failSelector
                               withObject:self
                               withObject:error];
            }
        });
    }
}

- (LC32ADAdType)adType {
    return _adType;
}

- (BOOL)isBannerLoaded {
    return _bannerLoaded;
}

- (BOOL)isBannerViewActionInProgress {
    return _bannerViewActionInProgress;
}

- (void)cancelBannerViewAction {
}

- (NSString *)advertisingSection {
    return _advertisingSection;
}

- (void)setAdvertisingSection:(NSString *)advertisingSection {
    if(_advertisingSection == advertisingSection) return;
    [_advertisingSection release];
    _advertisingSection = [advertisingSection copy];
}

- (NSSet *)requiredContentSizeIdentifiers {
    return _requiredContentSizeIdentifiers;
}

- (void)setRequiredContentSizeIdentifiers:(NSSet *)identifiers {
    if(_requiredContentSizeIdentifiers == identifiers) return;
    [_requiredContentSizeIdentifiers release];
    _requiredContentSizeIdentifiers = [identifiers copy];
}

- (NSString *)currentContentSizeIdentifier {
    return _currentContentSizeIdentifier;
}

- (void)setCurrentContentSizeIdentifier:(NSString *)identifier {
    if(_currentContentSizeIdentifier == identifier) return;
    [_currentContentSizeIdentifier release];
    _currentContentSizeIdentifier = [identifier copy];
}

@end

@implementation ADInterstitialAd {
    id _delegate;
    BOOL _loaded;
    BOOL _actionInProgress;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        _loaded = NO;
        _actionInProgress = NO;
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [super dealloc];
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
    if(!delegate) return;
    SEL failSelector = @selector(interstitialAd:didFailWithError:);
    if([delegate respondsToSelector:failSelector]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if(self->_delegate == delegate &&
               [delegate respondsToSelector:failSelector]) {
                NSError *error = [NSError errorWithDomain:ADErrorDomain
                                                     code:5
                                                 userInfo:nil];
                [delegate performSelector:failSelector
                               withObject:self
                               withObject:error];
            }
        });
    }
}

- (BOOL)isLoaded {
    return _loaded;
}

- (void)setLoaded:(BOOL)loaded {
    (void)loaded;
    _loaded = NO;
}

- (BOOL)isActionInProgress {
    return _actionInProgress;
}

- (void)setActionInProgress:(BOOL)actionInProgress {
    (void)actionInProgress;
    _actionInProgress = NO;
}

- (void)cancelAction {
}

- (void)presentFromViewController:(UIViewController *)viewController {
    (void)viewController;
}

- (BOOL)presentInView:(UIView *)containerView {
    (void)containerView;
    return NO;
}

@end

#pragma clang diagnostic pop
