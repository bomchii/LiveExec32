// SPDX-License-Identifier: Apache-2.0
#ifndef LC32_ACCEL_ROTATION_H
#define LC32_ACCEL_ROTATION_H

#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct LC32GamepadTiltState {
    pthread_mutex_t lock;
    double x;
    double y;
    double z;
    bool active;
} LC32GamepadTiltState;

extern LC32GamepadTiltState gLC32GamepadTiltState;

/*
 * Parses LC32_ACCEL_ROTATION ("auto"|"0"|"90"|"180"|"270").
 * Returns -1 for "auto"/unset/unknown, or the explicit rotation in degrees.
 */
static inline int LC32ParseAccelRotationDegrees(void) {
    const char *env = getenv("LC32_ACCEL_ROTATION");
    if (!env || env[0] == '\0' || strcmp(env, "auto") == 0) {
        return -1;
    }
    if (strcmp(env, "0") == 0) return 0;
    if (strcmp(env, "90") == 0) return 90;
    if (strcmp(env, "180") == 0) return 180;
    if (strcmp(env, "270") == 0) return 270;
    return -1;
}

static inline void LC32ApplyAccelRotationDegrees(int degrees,
                                                 double *x,
                                                 double *y,
                                                 double *z) {
    (void)z;
    if (!x || !y) return;
    const double inX = *x;
    const double inY = *y;
    switch (degrees) {
        case 90:
            *x = -inY;
            *y = inX;
            break;
        case 180:
            *x = -inX;
            *y = -inY;
            break;
        case 270:
            *x = inY;
            *y = -inX;
            break;
        case 0:
        default:
            break;
    }
}

/*
 * Applies LC32_ACCEL_ROTATION ("auto"|"0"|"90"|"180"|"270") to (x, y, z).
 * When "auto", leaves (x, y, z) unchanged unless a caller applies an explicit
 * rotated-canvas transform.
 */
static inline void LC32ApplyAccelRotation(double *x, double *y, double *z) {
    const int degrees = LC32ParseAccelRotationDegrees();
    if (degrees > 0) {
        LC32ApplyAccelRotationDegrees(degrees, x, y, z);
    }
}

static inline bool LC32TiltFromGamepadEnabled(void) {
    const char *env = getenv("LC32_TILT_FROM_GAMEPAD");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

/*
 * Thread-safe gamepad-stick-to-accelerometer override slot.
 */
static inline void LC32SetGamepadTilt(double x, double y, double z,
                                      bool active) {
    pthread_mutex_lock(&gLC32GamepadTiltState.lock);
    gLC32GamepadTiltState.x = x;
    gLC32GamepadTiltState.y = y;
    gLC32GamepadTiltState.z = z;
    gLC32GamepadTiltState.active = active;
    pthread_mutex_unlock(&gLC32GamepadTiltState.lock);
}

static inline bool LC32GetGamepadTilt(double *x, double *y, double *z) {
    if (!LC32TiltFromGamepadEnabled()) {
        return false;
    }
    pthread_mutex_lock(&gLC32GamepadTiltState.lock);
    const bool active = gLC32GamepadTiltState.active;
    if (active) {
        if (x) *x = gLC32GamepadTiltState.x;
        if (y) *y = gLC32GamepadTiltState.y;
        if (z) *z = gLC32GamepadTiltState.z;
    }
    pthread_mutex_unlock(&gLC32GamepadTiltState.lock);
    return active;
}

#ifdef __cplusplus
}
#endif

#endif /* LC32_ACCEL_ROTATION_H */
