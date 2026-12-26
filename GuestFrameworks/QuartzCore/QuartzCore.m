#import <QuartzCore/QuartzCore.h>
#import <Foundation/Foundation+LC32.h>

#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t LC32MediaTimeConfigOnce = PTHREAD_ONCE_INIT;
static BOOL LC32MediaTimeTransformEnabled;
static double LC32MediaTimeScale = 1.0;
static _Atomic uint64_t LC32MediaTimeBaseTicks;
static uint64_t LC32HostTransformMonotonicTicks;

static void LC32InitMediaTimeConfig(void) {
    /* Resolve optional host symbol marker cleanly (64-bit tick transform is
     * applied locally here to avoid 32-bit return truncation over SVC 1002). */
    LC32HostTransformMonotonicTicks =
        LC32Dlsym("LC32TransformMonotonicTicks", NO);
    (void)LC32HostTransformMonotonicTicks;

    BOOL rebase = NO;
    const char *rebaseEnv = getenv("LC32_REBASE_MONOTONIC_TIME");
    if(rebaseEnv && strcmp(rebaseEnv, "1") == 0) {
        rebase = YES;
    }
    double scale = 1.0;
    const char *scaleEnv = getenv("LC32_TIME_SCALE");
    if(scaleEnv && scaleEnv[0] != '\0') {
        char *end = NULL;
        const double parsed = strtod(scaleEnv, &end);
        if(end != scaleEnv && isfinite(parsed) && parsed > 0.0) {
            if(parsed < 0.1) scale = 0.1;
            else if(parsed > 10.0) scale = 10.0;
            else scale = parsed;
        }
    }
    LC32MediaTimeScale = scale;
    LC32MediaTimeTransformEnabled = (rebase || scale != 1.0);
}

static uint64_t LC32TransformGuestMonotonicTicks(uint64_t rawTicks) {
    pthread_once(&LC32MediaTimeConfigOnce, LC32InitMediaTimeConfig);
    if(!LC32MediaTimeTransformEnabled) {
        return rawTicks;
    }
    uint64_t base = atomic_load_explicit(
        &LC32MediaTimeBaseTicks, memory_order_acquire);
    if(base == 0) {
        uint64_t expected = 0;
        const uint64_t seed = rawTicks != 0 ? rawTicks : 1u;
        if(atomic_compare_exchange_strong_explicit(
                &LC32MediaTimeBaseTicks, &expected, seed,
                memory_order_acq_rel, memory_order_acquire)) {
            base = seed;
        } else {
            base = expected;
        }
    }
    const uint64_t delta = rawTicks >= base ? (rawTicks - base) : 0u;
    if(LC32MediaTimeScale == 1.0) {
        return delta;
    }
    return (uint64_t)((double)delta * LC32MediaTimeScale);
}

CFTimeInterval CACurrentMediaTime(void) {
    mach_timebase_info_data_t timebase = {0};
    if(mach_timebase_info(&timebase) != KERN_SUCCESS || !timebase.denom) {
        return 0;
    }
    const uint64_t ticks =
        LC32TransformGuestMonotonicTicks(mach_absolute_time());
    return (CFTimeInterval)ticks *
        (CFTimeInterval)timebase.numer /
        (CFTimeInterval)timebase.denom / 1000000000.0;
}

LC32_CONST_STR_DECL(NSString * const kCAFillModeBoth)
LC32_CONST_STR_DECL(NSString * const kCAFillModeBackwards)
LC32_CONST_STR_DECL(NSString * const kCAFillModeForwards)
LC32_CONST_STR_DECL(NSString * const kCAFillModeRemoved)

LC32_CONST_STR_DECL(NSString * const kCAGravityCenter)
LC32_CONST_STR_DECL(NSString * const kCAGravityTop)
LC32_CONST_STR_DECL(NSString * const kCAGravityLeft)
LC32_CONST_STR_DECL(NSString * const kCAGravityRight)
LC32_CONST_STR_DECL(NSString * const kCAGravityBottom)
LC32_CONST_STR_DECL(NSString * const kCAGravityTopLeft)
LC32_CONST_STR_DECL(NSString * const kCAGravityTopRight)
LC32_CONST_STR_DECL(NSString * const kCAGravityBottomLeft)
LC32_CONST_STR_DECL(NSString * const kCAGravityBottomRight)
LC32_CONST_STR_DECL(NSString * const kCAGravityResize)
LC32_CONST_STR_DECL(NSString * const kCAGravityResizeAspect)
LC32_CONST_STR_DECL(NSString * const kCAGravityResizeAspectFill)

LC32_CONST_STR_DECL(NSString * const kCAMediaTimingFunctionLinear)
LC32_CONST_STR_DECL(NSString * const kCAMediaTimingFunctionEaseIn)
LC32_CONST_STR_DECL(NSString * const kCAMediaTimingFunctionEaseOut)
LC32_CONST_STR_DECL(NSString * const kCAMediaTimingFunctionEaseInEaseOut)
LC32_CONST_STR_DECL(NSString * const kCAMediaTimingFunctionDefault)

LC32_CONST_STR_DECL(NSString * const kCATransactionDisableActions)

LC32_CONST_STR_DECL(NSString * const kCATransitionFade);
LC32_CONST_STR_DECL(NSString * const kCATransitionMoveIn);
LC32_CONST_STR_DECL(NSString * const kCATransitionPush);
LC32_CONST_STR_DECL(NSString * const kCATransitionReveal);
LC32_CONST_STR_DECL(NSString * const kCATransitionFromRight);
LC32_CONST_STR_DECL(NSString * const kCATransitionFromLeft);
LC32_CONST_STR_DECL(NSString * const kCATransitionFromTop);
LC32_CONST_STR_DECL(NSString * const kCATransitionFromBottom);

__attribute__((constructor)) void QuartzCoreInit() {
    LC32_CONST_STR_INIT(kCAFillModeBoth);
    LC32_CONST_STR_INIT(kCAFillModeBackwards);
    LC32_CONST_STR_INIT(kCAFillModeForwards);
    LC32_CONST_STR_INIT(kCAFillModeRemoved);

    LC32_CONST_STR_INIT(kCAGravityCenter);
    LC32_CONST_STR_INIT(kCAGravityTop);
    LC32_CONST_STR_INIT(kCAGravityLeft);
    LC32_CONST_STR_INIT(kCAGravityRight);
    LC32_CONST_STR_INIT(kCAGravityBottom);
    LC32_CONST_STR_INIT(kCAGravityTopLeft);
    LC32_CONST_STR_INIT(kCAGravityTopRight);
    LC32_CONST_STR_INIT(kCAGravityBottomLeft);
    LC32_CONST_STR_INIT(kCAGravityBottomRight);
    LC32_CONST_STR_INIT(kCAGravityResize);
    LC32_CONST_STR_INIT(kCAGravityResizeAspect);
    LC32_CONST_STR_INIT(kCAGravityResizeAspectFill);

    LC32_CONST_STR_INIT(kCAMediaTimingFunctionLinear);
    LC32_CONST_STR_INIT(kCAMediaTimingFunctionEaseIn);
    LC32_CONST_STR_INIT(kCAMediaTimingFunctionEaseOut);
    LC32_CONST_STR_INIT(kCAMediaTimingFunctionEaseInEaseOut);
    LC32_CONST_STR_INIT(kCAMediaTimingFunctionDefault);

    LC32_CONST_STR_INIT(kCATransactionDisableActions);

    LC32_CONST_STR_INIT(kCATransitionFade);
    LC32_CONST_STR_INIT(kCATransitionMoveIn);
    LC32_CONST_STR_INIT(kCATransitionPush);
    LC32_CONST_STR_INIT(kCATransitionReveal);
    LC32_CONST_STR_INIT(kCATransitionFromRight);
    LC32_CONST_STR_INIT(kCATransitionFromLeft);
    LC32_CONST_STR_INIT(kCATransitionFromTop);
    LC32_CONST_STR_INIT(kCATransitionFromBottom);
}
