#import <UIKit/UIKit.h>
#import <objc/runtime.h>

@interface LC32LegacyNibClasses : NSObject
@end

static void LC32RegisterLegacyClass(const char *name, Class superclass) {
    if (!name || !superclass || objc_lookUpClass(name)) return;
    Class cls = objc_allocateClassPair(superclass, name, 0);
    if (cls) objc_registerClassPair(cls);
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
}
@end
