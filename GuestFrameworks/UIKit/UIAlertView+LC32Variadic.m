#import <LC32/LC32.h>
#import <UIKit/UIKit.h>

#include <stdarg.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wobjc-designated-initializers"
#pragma clang diagnostic ignored "-Wobjc-protocol-method-implementation"

@implementation UIAlertView (LC32Variadic)

- (instancetype)initWithTitle:(NSString *)title
                      message:(NSString *)message
                     delegate:(id)delegate
            cancelButtonTitle:(NSString *)cancelButtonTitle
            otherButtonTitles:(NSString *)otherButtonTitles, ... {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&hostSelector, _cmd, NO);
    const uint64_t hostResult = LC32InvokeHostSelector(
        self.host_self,
        selector,
        title.host_self,
        message.host_self,
        [delegate host_self],
        cancelButtonTitle.host_self,
        (uint64_t)0,
        (uint64_t)0);
    self = LC32AdoptHostInitializerResult(self, hostResult);
    if(self && otherButtonTitles) {
        va_list args;
        va_start(args, otherButtonTitles);
        for(NSString *buttonTitle = otherButtonTitles;
                buttonTitle != nil;
                buttonTitle = va_arg(args, NSString *)) {
            [self addButtonWithTitle:buttonTitle];
        }
        va_end(args);
    }
    return self;
}

@end

@implementation UIActionSheet (LC32Variadic)

- (instancetype)initWithTitle:(NSString *)title
                     delegate:(id<UIActionSheetDelegate>)delegate
            cancelButtonTitle:(NSString *)cancelButtonTitle
       destructiveButtonTitle:(NSString *)destructiveButtonTitle
            otherButtonTitles:(NSString *)otherButtonTitles, ... {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(&hostSelector, _cmd, NO);
    const uint64_t hostResult = LC32InvokeHostSelector(
        self.host_self,
        selector,
        title.host_self,
        [(id)delegate host_self],
        cancelButtonTitle.host_self,
        destructiveButtonTitle.host_self,
        (uint64_t)0,
        (uint64_t)0);
    self = LC32AdoptHostInitializerResult(self, hostResult);
    if(self && otherButtonTitles) {
        va_list args;
        va_start(args, otherButtonTitles);
        for(NSString *buttonTitle = otherButtonTitles;
                buttonTitle != nil;
                buttonTitle = va_arg(args, NSString *)) {
            [self addButtonWithTitle:buttonTitle];
        }
        va_end(args);
    }
    return self;
}

@end

#pragma clang diagnostic pop
