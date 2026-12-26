// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>
#import <objc/runtime.h>
#include <Block.h>

#if __has_include("../../include/LC32AccelRotation.h")
#include "../../include/LC32AccelRotation.h"
#define LC32_HAS_ACCEL_ROTATION_HEADER 1
#else
#define LC32_HAS_ACCEL_ROTATION_HEADER 0
#endif

/*
 * Compatibility category for GCController (compiled under MRC).
 * - Provides a lightweight GCGamepad-compatible proxy when controller.gamepad
 *   is nil and extendedGamepad is present.
 * - Bridges controllerPausedHandler to extendedGamepad.buttonMenu on press.
 * - Feeds extendedGamepad.leftThumbstick into LC32SetGamepadTilt when
 *   LC32_TILT_FROM_GAMEPAD=1.
 */

static const void *kLC32GamepadProxyKey = &kLC32GamepadProxyKey;
static const void *kLC32PausedHandlerKey = &kLC32PausedHandlerKey;
static const void *kLC32MenuHookedKey = &kLC32MenuHookedKey;
static const void *kLC32TiltHookedKey = &kLC32TiltHookedKey;

@interface LC32GCGamepadProxy : NSObject {
@private
    GCController *_controller;
    id _extendedGamepad;
    void (^_valueChangedHandler)(id gamepad, id element);
    BOOL _isSnapshot;
}
- (instancetype)initWithController:(GCController *)controller
                   extendedGamepad:(id)extendedGamepad
                        isSnapshot:(BOOL)isSnapshot;
- (GCController *)controller;
- (id)dpad;
- (id)buttonA;
- (id)buttonB;
- (id)buttonX;
- (id)buttonY;
- (id)leftShoulder;
- (id)rightShoulder;
- (void (^)(id gamepad, id element))valueChangedHandler;
- (void)setValueChangedHandler:(void (^)(id gamepad, id element))handler;
- (id)saveSnapshot;
@end

@implementation LC32GCGamepadProxy

- (instancetype)initWithController:(GCController *)controller
                   extendedGamepad:(id)extendedGamepad
                        isSnapshot:(BOOL)isSnapshot {
    self = [super init];
    if(self) {
        _controller = controller;
        _extendedGamepad = [extendedGamepad retain];
        _isSnapshot = isSnapshot;
    }
    return self;
}

- (void)dealloc {
    if(_valueChangedHandler) {
        Block_release(_valueChangedHandler);
        _valueChangedHandler = NULL;
    }
    [_extendedGamepad release];
    [super dealloc];
}

- (GCController *)controller {
    return _controller;
}

- (id)lc32_forwardSelector:(SEL)sel {
    if(_extendedGamepad && [_extendedGamepad respondsToSelector:sel]) {
        return [_extendedGamepad performSelector:sel];
    }
    return nil;
}

- (id)dpad {
    return [self lc32_forwardSelector:@selector(dpad)];
}

- (id)buttonA {
    return [self lc32_forwardSelector:@selector(buttonA)];
}

- (id)buttonB {
    return [self lc32_forwardSelector:@selector(buttonB)];
}

- (id)buttonX {
    return [self lc32_forwardSelector:@selector(buttonX)];
}

- (id)buttonY {
    return [self lc32_forwardSelector:@selector(buttonY)];
}

- (id)leftShoulder {
    return [self lc32_forwardSelector:@selector(leftShoulder)];
}

- (id)rightShoulder {
    return [self lc32_forwardSelector:@selector(rightShoulder)];
}

- (void (^)(id gamepad, id element))valueChangedHandler {
    return _valueChangedHandler;
}

- (void)setValueChangedHandler:(void (^)(id gamepad, id element))handler {
    if(_valueChangedHandler) {
        Block_release(_valueChangedHandler);
        _valueChangedHandler = NULL;
    }
    if(handler) {
        _valueChangedHandler = Block_copy(handler);
    }
    if(!_isSnapshot && _extendedGamepad &&
       [_extendedGamepad respondsToSelector:@selector(setValueChangedHandler:)]) {
        if(_valueChangedHandler) {
            LC32GCGamepadProxy *weakSelf = self;
            GCExtendedGamepadValueChangedHandler bridge =
                ^(GCExtendedGamepad *extGamepad, GCControllerElement *element) {
                (void)extGamepad;
#if LC32_HAS_ACCEL_ROTATION_HEADER
                if(LC32TiltFromGamepadEnabled() &&
                   [extGamepad respondsToSelector:@selector(leftThumbstick)]) {
                    id stick = [extGamepad performSelector:@selector(leftThumbstick)];
                    if(stick) {
                        id xAxis = [stick respondsToSelector:@selector(xAxis)]
                            ? [stick performSelector:@selector(xAxis)] : nil;
                        id yAxis = [stick respondsToSelector:@selector(yAxis)]
                            ? [stick performSelector:@selector(yAxis)] : nil;
                        double x = xAxis ? (double)[[xAxis valueForKey:@"value"] floatValue] : 0.0;
                        double y = yAxis ? (double)[[yAxis valueForKey:@"value"] floatValue] : 0.0;
                        LC32SetGamepadTilt(x, y, -1.0, (x != 0.0 || y != 0.0));
                    }
                }
#endif
                void (^cb)(id, id) = weakSelf ? weakSelf->_valueChangedHandler : NULL;
                if(cb) cb(weakSelf, element);
            };
            [(GCExtendedGamepad *)_extendedGamepad setValueChangedHandler:bridge];
        } else {
            [_extendedGamepad setValueChangedHandler:nil];
        }
    }
}

- (id)saveSnapshot {
    id snapshotSource = _extendedGamepad;
    if(_extendedGamepad &&
       [_extendedGamepad respondsToSelector:@selector(saveSnapshot)]) {
        id extSnapshot = [_extendedGamepad performSelector:@selector(saveSnapshot)];
        if(extSnapshot) snapshotSource = extSnapshot;
    }
    LC32GCGamepadProxy *snapshot =
        [[LC32GCGamepadProxy alloc] initWithController:_controller
                                       extendedGamepad:snapshotSource
                                            isSnapshot:YES];
    return [snapshot autorelease];
}

@end

static void LC32InstallGamepadTiltHook(GCController *controller, id extGamepad) {
#if LC32_HAS_ACCEL_ROTATION_HEADER
    if(!LC32TiltFromGamepadEnabled() || !extGamepad) return;
    if([objc_getAssociatedObject(controller, kLC32TiltHookedKey) boolValue]) {
        return;
    }
    if(![extGamepad respondsToSelector:@selector(leftThumbstick)]) return;
    id leftStick = [extGamepad performSelector:@selector(leftThumbstick)];
    if(!leftStick ||
       ![leftStick respondsToSelector:@selector(setValueChangedHandler:)]) {
        return;
    }
    objc_setAssociatedObject(controller, kLC32TiltHookedKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    GCControllerDirectionPadValueChangedHandler tiltHandler =
        ^(GCControllerDirectionPad *dpad, float xValue, float yValue) {
        (void)dpad;
        LC32SetGamepadTilt((double)xValue, (double)yValue, -1.0,
                           (xValue != 0.0f || yValue != 0.0f));
    };
    [(GCControllerDirectionPad *)leftStick setValueChangedHandler:tiltHandler];
#else
    (void)controller;
    (void)extGamepad;
#endif
}

@implementation GCController (LC32Compat)

+ (void)load {
    Method origGamepad = class_getInstanceMethod(self, @selector(gamepad));
    Method hookGamepad = class_getInstanceMethod(self, @selector(lc32_gamepad));
    if(origGamepad && hookGamepad) {
        method_exchangeImplementations(origGamepad, hookGamepad);
    }

    Method origPaused = class_getInstanceMethod(
        self, @selector(setControllerPausedHandler:));
    Method hookPaused = class_getInstanceMethod(
        self, @selector(lc32_setControllerPausedHandler:));
    if(origPaused && hookPaused) {
        method_exchangeImplementations(origPaused, hookPaused);
    }
}

- (id)lc32_gamepad {
    id nativeGamepad = [self lc32_gamepad];
    id extGamepad = [self respondsToSelector:@selector(extendedGamepad)]
        ? [self performSelector:@selector(extendedGamepad)] : nil;
    if(extGamepad) {
        LC32InstallGamepadTiltHook(self, extGamepad);
    }
    if(nativeGamepad || !extGamepad) {
        return nativeGamepad;
    }
    LC32GCGamepadProxy *proxy =
        objc_getAssociatedObject(self, kLC32GamepadProxyKey);
    if(!proxy) {
        proxy = [[LC32GCGamepadProxy alloc] initWithController:self
                                               extendedGamepad:extGamepad
                                                    isSnapshot:NO];
        objc_setAssociatedObject(self, kLC32GamepadProxyKey,
            proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [proxy release];
    }
    return proxy;
}

- (void)lc32_setControllerPausedHandler:(void (^)(GCController *controller))handler {
    void (^copied)(GCController *) = handler ? Block_copy(handler) : NULL;
    objc_setAssociatedObject(self, kLC32PausedHandlerKey,
        copied, OBJC_ASSOCIATION_COPY_NONATOMIC);
    if(copied) Block_release(copied);

    [self lc32_setControllerPausedHandler:handler];

    id extGamepad = [self respondsToSelector:@selector(extendedGamepad)]
        ? [self performSelector:@selector(extendedGamepad)] : nil;
    if(!extGamepad) return;
    LC32InstallGamepadTiltHook(self, extGamepad);

    if(![extGamepad respondsToSelector:@selector(buttonMenu)]) return;
    id buttonMenu = [extGamepad performSelector:@selector(buttonMenu)];
    if(!buttonMenu ||
       ![buttonMenu respondsToSelector:@selector(setPressedChangedHandler:)]) {
        return;
    }
    if([objc_getAssociatedObject(self, kLC32MenuHookedKey) boolValue]) {
        return;
    }
    objc_setAssociatedObject(self, kLC32MenuHookedKey,
        @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    GCController *controllerRef = self;
    GCControllerButtonValueChangedHandler menuHandler =
        ^(GCControllerButtonInput *button, float value, BOOL pressed) {
        (void)button;
        (void)value;
        if(!pressed) return;
        void (^saved)(GCController *) =
            objc_getAssociatedObject(controllerRef, kLC32PausedHandlerKey);
        if(saved) {
            saved(controllerRef);
        }
    };
    [(GCControllerButtonInput *)buttonMenu setPressedChangedHandler:menuHandler];
}

@end
