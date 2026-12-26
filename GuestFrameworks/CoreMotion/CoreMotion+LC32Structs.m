// SPDX-License-Identifier: Apache-2.0
#import <CoreMotion/CoreMotion.h>
#import <LC32/LC32.h>

#if __has_include("../../include/LC32AccelRotation.h")
#include "../../include/LC32AccelRotation.h"
#define LC32_HAS_ACCEL_ROTATION_HEADER 1
#else
#define LC32_HAS_ACCEL_ROTATION_HEADER 0
#endif

static inline CMAcceleration LC32TransformAcceleration(CMAcceleration value) {
#if LC32_HAS_ACCEL_ROTATION_HEADER
    double gx = 0.0, gy = 0.0, gz = 0.0;
    if(LC32GetGamepadTilt(&gx, &gy, &gz)) {
        value.x = gx;
        value.y = gy;
        value.z = gz;
    }
    LC32ApplyAccelRotation(&value.x, &value.y, &value.z);
#endif
    return value;
}

// CoreMotion aggregates use double on both ARM32 and ARM64.
_Static_assert(sizeof(CMAcceleration) == 24, "unexpected CMAcceleration size");
_Static_assert(sizeof(CMRotationRate) == 24, "unexpected CMRotationRate size");
_Static_assert(sizeof(CMQuaternion) == 32, "unexpected CMQuaternion size");
_Static_assert(sizeof(CMRotationMatrix) == 72, "unexpected CMRotationMatrix size");

@implementation CMAccelerometerData (LC32Structs)

- (CMAcceleration)acceleration {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(acceleration), YES);
    CMAcceleration result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return LC32TransformAcceleration(result);
}

@end

@implementation CMGyroData (LC32Structs)

- (CMRotationRate)rotationRate {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(rotationRate), YES);
    CMRotationRate result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return result;
}

@end

@implementation CMDeviceMotion (LC32Structs)

- (CMAcceleration)gravity {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(gravity), YES);
    CMAcceleration result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return LC32TransformAcceleration(result);
}

- (CMAcceleration)userAcceleration {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(userAcceleration), YES);
    CMAcceleration result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return result;
}

- (CMRotationRate)rotationRate {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(rotationRate), YES);
    CMRotationRate result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return result;
}

@end

@implementation CMAttitude (LC32Structs)

- (CMQuaternion)quaternion {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(quaternion), YES);
    CMQuaternion result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return result;
}

- (CMRotationMatrix)rotationMatrix {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(rotationMatrix), YES);
    CMRotationMatrix result = {0};
    LC32InvokeHostSelector(
        self.host_self, selector, &result, sizeof(result), (uint64_t)0);
    return result;
}

@end
