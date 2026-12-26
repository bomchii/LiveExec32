#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <LC32/LC32.h>

#include <pthread.h>

/*
 * Guest-side AVPlayerItemVideoOutput adapter for
 * -copyPixelBufferForItemTime:itemTimeForDisplay:.
 * Compiled with Manual Retain-Release (MRC), matching AVFoundation.
 */

static pthread_once_t LC32VideoOutputHelperOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32VideoOutputCopyPixelBufferHelper;

static void LC32ResolveVideoOutputHelper(void) {
    LC32VideoOutputCopyPixelBufferHelper =
        LC32Dlsym("LC32_CoreVideo_CopyPixelBufferForItemTime", YES);
}

@implementation AVPlayerItemVideoOutput (LC32VideoOutput)

- (CVPixelBufferRef)copyPixelBufferForItemTime:(CMTime)itemTime
                            itemTimeForDisplay:(CMTime *)outItemTimeForDisplay {
    _Static_assert(sizeof(CMTime) == 24, "CMTime must match the native layout");
    pthread_once(&LC32VideoOutputHelperOnce, LC32ResolveVideoOutputHelper);
    if(!LC32VideoOutputCopyPixelBufferHelper || !self.host_self) return NULL;
    CMTime displayTime = kCMTimeInvalid;
    const uint32_t guestPixelBuffer = LC32InvokeHostCRet32(
        LC32VideoOutputCopyPixelBufferHelper,
        self.host_self,
        (uint64_t)(uint32_t)(uintptr_t)&itemTime,
        (uint64_t)(uint32_t)(uintptr_t)(outItemTimeForDisplay
            ? &displayTime : NULL));
    if(outItemTimeForDisplay) {
        *outItemTimeForDisplay = displayTime;
    }
    return (CVPixelBufferRef)(uintptr_t)guestPixelBuffer;
}

@end
