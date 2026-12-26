#import "LegacyNibLoading.h"
#include "../../include/LC32UIKitCompatibilityConfig.h"
#if LC32_UIKIT_COMPATIBILITY
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#include <mach-o/loader.h>
#include <stdint.h>

struct LC32NibBuildVersion {
    uint32_t platform;
    uint32_t version;
};
extern "C" bool dyld_program_sdk_at_least(LC32NibBuildVersion version);

static const void *const kLC32AutoresizesArchivedViewKey = &kLC32AutoresizesArchivedViewKey;

static void LC32ResizeNibRootViewIfNeeded(UIViewController *controller) {
    if(!controller) return;
    NSNumber *flag = objc_getAssociatedObject(controller, kLC32AutoresizesArchivedViewKey);
    if(!flag || !flag.boolValue) return;
    if(!controller.isViewLoaded) return;
    if(controller.parentViewController || controller.presentingViewController) return;
    UIView *view = controller.view;
    if(!view || view.superview) return;

    const UIViewAutoresizing mask = view.autoresizingMask;
    const BOOL flexW = (mask & UIViewAutoresizingFlexibleWidth) != 0;
    const BOOL flexH = (mask & UIViewAutoresizingFlexibleHeight) != 0;
    if(!flexW && !flexH) return;

    UIScreen *screen = UIScreen.mainScreen;
    if(!screen) return;
    const CGRect screenBounds = screen.bounds;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const CGRect appFrame = controller.wantsFullScreenLayout
        ? screenBounds
        : screen.applicationFrame;
#pragma clang diagnostic pop
    if(CGRectIsEmpty(screenBounds) || CGRectIsEmpty(appFrame)) return;

    CGRect frame = view.frame;
    BOOL changed = NO;
    if(flexW) {
        if(frame.size.width > screenBounds.size.width) {
            frame.size.width = screenBounds.size.width;
            changed = YES;
        } else if(frame.size.width < appFrame.size.width) {
            frame.size.width = appFrame.size.width;
            changed = YES;
        }
    }
    if(flexH) {
        if(frame.size.height > screenBounds.size.height) {
            frame.size.height = screenBounds.size.height;
            changed = YES;
        } else if(frame.size.height < appFrame.size.height) {
            frame.size.height = appFrame.size.height;
            changed = YES;
        }
    }
    if(changed) {
        view.frame = frame;
    }
}

@implementation UIViewController (LC32LegacyNibAutoresize)

+ (void)load {
    if(dyld_program_sdk_at_least({PLATFORM_IOS, 0x00080000})) return;
    Method initCoder = class_getInstanceMethod(self, @selector(initWithCoder:));
    Method swizzledInitCoder = class_getInstanceMethod(self, @selector(lc32_nibInitWithCoder:));
    if(initCoder && swizzledInitCoder) {
        method_exchangeImplementations(initCoder, swizzledInitCoder);
    }
    Method loadView = class_getInstanceMethod(self, @selector(loadView));
    Method swizzledLoadView = class_getInstanceMethod(self, @selector(lc32_nibLoadView));
    if(loadView && swizzledLoadView) {
        method_exchangeImplementations(loadView, swizzledLoadView);
    }
}

- (instancetype)lc32_nibInitWithCoder:(NSCoder *)coder {
    self = [self lc32_nibInitWithCoder:coder];
    if(self) {
        BOOL autoresizes = YES;
        if(coder && [coder containsValueForKey:@"UIAutoresizesArchivedViewToFullSize"]) {
            autoresizes = [coder decodeBoolForKey:@"UIAutoresizesArchivedViewToFullSize"];
        }
        objc_setAssociatedObject(self, kLC32AutoresizesArchivedViewKey,
            @(autoresizes), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return self;
}

- (void)lc32_nibLoadView {
    [self lc32_nibLoadView];
    LC32ResizeNibRootViewIfNeeded(self);
}

@end
#endif

// UIKit supplies this category at runtime. Keeping this adapter Foundation-only
// also lets its exception filtering be tested without launching a UI process.
@interface NSBundle (LC32NativeNibLoading)
- (NSArray *)loadNibNamed:(NSString *)name owner:(id)owner
                 options:(NSDictionary *)options;
@end

NSArray *LC32LoadGuestNib(NSBundle *bundle, NSString *name,
                        id owner, NSDictionary *options) {
#if LC32_UIKIT_COMPATIBILITY
    @try {
        return [bundle loadNibNamed:name owner:owner options:options];
    } @catch(NSException *exception) {
        // Old clients (including OpenFeint) probe an optional landscape nib,
        // then fall back when loading returns nil. Modern UIKit throws here.
        // Preserve every other exception, including decode/awakeFromNib errors
        // and failures for a different, nested nib.
        if([name isKindOfClass:NSString.class] &&
           [exception.name isEqualToString:NSInternalInconsistencyException] &&
           [exception.reason hasPrefix:@"Could not load NIB in bundle:"] &&
           [exception.reason hasSuffix:
               [NSString stringWithFormat:@"with name '%@'", name]]) {
            return nil;
        }
        @throw;
    }
#else
    return [bundle loadNibNamed:name owner:owner options:options];
#endif
}
