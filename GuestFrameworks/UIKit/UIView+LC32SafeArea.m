#import <LC32/LC32.h>
#import <CoreGraphics/CoreGraphics+LC32.h>
#import <UIKit/UIKit.h>

@implementation UIView (LC32SafeArea)

- (UIEdgeInsets)safeAreaInsets {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&hostSelector, _cmd, YES);
    if(!selector) return UIEdgeInsetsZero;
    LC32Floats4_64 hostResult = {};
    LC32InvokeHostSelector(
        self.host_self, selector, &hostResult, sizeof(hostResult), (uint64_t)0);
    UIEdgeInsets guestResult = UIEdgeInsetsZero;
    LC32Guest4Floats(&hostResult, &guestResult);
    return guestResult;
}

- (UILayoutGuide *)safeAreaLayoutGuide {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&hostSelector, _cmd, NO);
    if(!selector) return nil;
    return LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0);
}

@end
