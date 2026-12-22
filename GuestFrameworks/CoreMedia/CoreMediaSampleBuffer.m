#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#import "LC32CoreMediaBridge.h"

#include <pthread.h>
#include <string.h>

static pthread_once_t dispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t dispatcherAddress;

static void ResolveDispatcher(void) {
    dispatcherAddress = LC32Dlsym("LC32_CoreMedia_Dispatch", YES);
}

static uint32_t Dispatch(LC32CoreMediaOpcode opcode,
                         const uint64_t *slots, uint32_t count) {
    pthread_once(&dispatcherOnce, ResolveDispatcher);
    if(!dispatcherAddress || count > LC32CoreMediaMaxSlots)
        return opcode >= LC32CMAudioFormatDescriptionCreate ? (uint32_t)-4 : 0;
    LC32CoreMediaCall call = { .version = LC32CoreMediaABIVersion,
                              .slotCount = count };
    if(count) memcpy(call.slots, slots, count * sizeof(*slots));
    return LC32InvokeHostCRet32(dispatcherAddress, (uint32_t)opcode,
                              (uint32_t)(uintptr_t)&call);
}

static uint64_t Host(CFTypeRef object) {
    return object ? [(id)object host_self] : 0;
}

// Guest allocator constants are identities, not Objective-C proxies.
static uint64_t Allocator(CFAllocatorRef allocator) {
    if(!allocator) return 0;
    if(allocator == kCFAllocatorSystemDefault) return 1;
    if(allocator == kCFAllocatorMalloc) return 2;
    if(allocator == kCFAllocatorMallocZone) return 3;
    if(allocator == kCFAllocatorNull) return 4;
    return UINT64_MAX; // custom guest callbacks are not native allocators
}

OSStatus CMAudioFormatDescriptionCreate(CFAllocatorRef allocator,
        const AudioStreamBasicDescription *asbd, size_t layoutSize,
        const AudioChannelLayout *layout, size_t cookieSize, const void *cookie,
        CFDictionaryRef extensions, CMAudioFormatDescriptionRef *output) {
    const uint64_t slots[] = {Allocator(allocator), (uintptr_t)asbd,
        layoutSize, (uintptr_t)layout, cookieSize, (uintptr_t)cookie,
        Host(extensions), (uintptr_t)output};
    return (OSStatus)Dispatch(LC32CMAudioFormatDescriptionCreate, slots, 8);
}

OSStatus CMSampleBufferCreate(CFAllocatorRef allocator, CMBlockBufferRef data,
        Boolean ready, CMSampleBufferMakeDataReadyCallback callback, void *refcon,
        CMFormatDescriptionRef format, CMItemCount samples, CMItemCount timingCount,
        const CMSampleTimingInfo *timing, CMItemCount sizeCount, const size_t *sizes,
        CMSampleBufferRef *output) {
    const uint64_t slots[] = {Allocator(allocator), Host(data), ready,
        (uintptr_t)callback, (uintptr_t)refcon, Host(format), (uint32_t)samples,
        (uint32_t)timingCount, (uintptr_t)timing, (uint32_t)sizeCount,
        (uintptr_t)sizes, (uintptr_t)output};
    return (OSStatus)Dispatch(LC32CMSampleBufferCreate, slots, 12);
}

OSStatus CMSampleBufferSetDataBufferFromAudioBufferList(CMSampleBufferRef sample,
        CFAllocatorRef structureAllocator, CFAllocatorRef memoryAllocator,
        uint32_t flags, const AudioBufferList *buffers) {
    const uint64_t slots[] = {Host(sample), Allocator(structureAllocator),
        Allocator(memoryAllocator), flags, (uintptr_t)buffers};
    return (OSStatus)Dispatch(LC32CMSampleBufferSetDataBufferFromAudioBufferList, slots, 5);
}

OSStatus CMSampleBufferSetDataReady(CMSampleBufferRef sample) {
    const uint64_t slots[] = {Host(sample)};
    return (OSStatus)Dispatch(LC32CMSampleBufferSetDataReady, slots, 1);
}

CFTypeID CMSampleBufferGetTypeID(void) {
    return (CFTypeID)Dispatch(LC32CMSampleBufferGetTypeID, NULL, 0);
}

Boolean CMSampleBufferIsValid(CMSampleBufferRef sampleBuffer) {
    const uint64_t slots[] = {Host(sampleBuffer)};
    return Dispatch(LC32CMSampleBufferIsValid, slots, 1) != 0;
}

CVImageBufferRef CMSampleBufferGetImageBuffer(CMSampleBufferRef sampleBuffer) {
    const uint64_t slots[] = {Host(sampleBuffer)};
    // A Get result remains borrowed from its sample buffer. Do not retain it
    // or apply the owned Create/Copy conversion on either side of the bridge.
    return (CVImageBufferRef)(uintptr_t)Dispatch(
        LC32CMSampleBufferGetImageBuffer, slots, 1);
}

CMTime CMSampleBufferGetPresentationTimeStamp(CMSampleBufferRef sampleBuffer) {
    LC32CoreMediaTime time = {0};
    const uint64_t slots[] = {
        Host(sampleBuffer), (uint32_t)(uintptr_t)&time,
    };
    if(!Dispatch(LC32CMSampleBufferGetPresentationTimeStamp, slots, 2))
        return kCMTimeInvalid;
    return (CMTime){time.value, time.timescale, time.flags, time.epoch};
}

static char LC32BlockBufferDataKey;
static char LC32AudioFormatASBDKey;

CMBlockBufferRef CMSampleBufferGetDataBuffer(CMSampleBufferRef sbuf) {
    if(!sbuf) return NULL;
    const uint64_t slots[] = {Host(sbuf)};
    // Borrowed reference: do not retain or apply Create/Copy ownership.
    return (CMBlockBufferRef)(uintptr_t)Dispatch(
        LC32CMSampleBufferGetDataBuffer, slots, 1);
}

size_t CMBlockBufferGetDataLength(CMBlockBufferRef theBuffer) {
    if(!theBuffer) return 0;
    const uint64_t slots[] = {Host(theBuffer)};
    return (size_t)Dispatch(LC32CMBlockBufferGetDataLength, slots, 1);
}

OSStatus CMBlockBufferCopyDataBytes(CMBlockBufferRef theSourceBuffer,
                                    size_t offsetToData,
                                    size_t dataLength,
                                    void *destination) {
    if(!theSourceBuffer) return kCMBlockBufferStructureAllocationFailedErr;
    const uint64_t slots[] = {
        Host(theSourceBuffer),
        (uint64_t)offsetToData,
        (uint64_t)dataLength,
        (uint32_t)(uintptr_t)destination,
    };
    return (OSStatus)Dispatch(LC32CMBlockBufferCopyDataBytes, slots, 4);
}

OSStatus CMBlockBufferGetDataPointer(CMBlockBufferRef theBuffer,
                                     size_t offset,
                                     size_t *lengthAtOffsetOut,
                                     size_t *totalLengthOut,
                                     char **dataPointerOut) {
    if(lengthAtOffsetOut) *lengthAtOffsetOut = 0;
    if(totalLengthOut) *totalLengthOut = 0;
    if(dataPointerOut) *dataPointerOut = NULL;
    if(!theBuffer) return kCMBlockBufferStructureAllocationFailedErr;

    const size_t totalLength = CMBlockBufferGetDataLength(theBuffer);
    if(offset > totalLength) return kCMBlockBufferBadOffsetParameterErr;
    if(totalLengthOut) *totalLengthOut = totalLength;
    if(lengthAtOffsetOut) *lengthAtOffsetOut = totalLength - offset;
    if(!totalLength) return kCMBlockBufferNoErr;

    NSData *cached = nil;
    @synchronized((id)theBuffer) {
        cached = objc_getAssociatedObject((id)theBuffer,
            &LC32BlockBufferDataKey);
        if(!cached || cached.length != totalLength) {
            NSMutableData *copy = [NSMutableData dataWithLength:totalLength];
            if(!copy) return kCMBlockBufferStructureAllocationFailedErr;
            const OSStatus status = CMBlockBufferCopyDataBytes(
                theBuffer, 0, totalLength, copy.mutableBytes);
            if(status != kCMBlockBufferNoErr) return status;
            objc_setAssociatedObject((id)theBuffer, &LC32BlockBufferDataKey,
                copy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            cached = copy;
        }
    }
    if(dataPointerOut) *dataPointerOut = (char *)cached.bytes + offset;
    return kCMBlockBufferNoErr;
}

Boolean CMBlockBufferIsRangeContiguous(CMBlockBufferRef theBuffer,
                                       size_t offset,
                                       size_t length) {
    if(!theBuffer) return false;
    const uint64_t slots[] = {
        Host(theBuffer),
        (uint64_t)offset,
        (uint64_t)length,
    };
    return Dispatch(LC32CMBlockBufferIsRangeContiguous, slots, 3) != 0;
}

CMItemCount CMSampleBufferGetNumSamples(CMSampleBufferRef sbuf) {
    if(!sbuf) return 0;
    const uint64_t slots[] = {Host(sbuf)};
    return (CMItemCount)(int32_t)Dispatch(
        LC32CMSampleBufferGetNumSamples, slots, 1);
}

size_t CMSampleBufferGetTotalSampleSize(CMSampleBufferRef sbuf) {
    if(!sbuf) return 0;
    const uint64_t slots[] = {Host(sbuf)};
    return (size_t)Dispatch(LC32CMSampleBufferGetTotalSampleSize, slots, 1);
}

size_t CMSampleBufferGetSampleSize(CMSampleBufferRef sbuf,
                                   CMItemIndex sampleIndex) {
    if(!sbuf) return 0;
    const uint64_t slots[] = {Host(sbuf), (uint64_t)(int64_t)sampleIndex};
    return (size_t)Dispatch(LC32CMSampleBufferGetSampleSize, slots, 2);
}

CMTime CMSampleBufferGetDuration(CMSampleBufferRef sbuf) {
    LC32CoreMediaTime time = {0};
    const uint64_t slots[] = {
        Host(sbuf), (uint32_t)(uintptr_t)&time,
    };
    if(!Dispatch(LC32CMSampleBufferGetDuration, slots, 2))
        return kCMTimeInvalid;
    return (CMTime){time.value, time.timescale, time.flags, time.epoch};
}

CMTime CMSampleBufferGetDecodeTimeStamp(CMSampleBufferRef sbuf) {
    LC32CoreMediaTime time = {0};
    const uint64_t slots[] = {
        Host(sbuf), (uint32_t)(uintptr_t)&time,
    };
    if(!Dispatch(LC32CMSampleBufferGetDecodeTimeStamp, slots, 2))
        return kCMTimeInvalid;
    return (CMTime){time.value, time.timescale, time.flags, time.epoch};
}

CMFormatDescriptionRef CMSampleBufferGetFormatDescription(
        CMSampleBufferRef sbuf) {
    if(!sbuf) return NULL;
    const uint64_t slots[] = {Host(sbuf)};
    // Borrowed reference: do not retain or apply Create/Copy ownership.
    return (CMFormatDescriptionRef)(uintptr_t)Dispatch(
        LC32CMSampleBufferGetFormatDescription, slots, 1);
}

Boolean CMSampleBufferDataIsReady(CMSampleBufferRef sbuf) {
    if(!sbuf) return false;
    const uint64_t slots[] = {Host(sbuf)};
    return Dispatch(LC32CMSampleBufferDataIsReady, slots, 1) != 0;
}

OSStatus CMSampleBufferInvalidate(CMSampleBufferRef sbuf) {
    if(!sbuf) return kCMSampleBufferError_RequiredParameterMissing;
    const uint64_t slots[] = {Host(sbuf)};
    return (OSStatus)Dispatch(LC32CMSampleBufferInvalidate, slots, 1);
}

const AudioStreamBasicDescription *
CMAudioFormatDescriptionGetStreamBasicDescription(
        CMAudioFormatDescriptionRef desc) {
    if(!desc) return NULL;
    NSData *cached = nil;
    @synchronized((id)desc) {
        cached = objc_getAssociatedObject((id)desc, &LC32AudioFormatASBDKey);
        if(!cached) {
            AudioStreamBasicDescription asbd = {0};
            const uint64_t slots[] = {
                Host(desc), (uint32_t)(uintptr_t)&asbd,
            };
            if(!Dispatch(LC32CMAudioFormatDescriptionGetStreamBasicDescription,
                    slots, 2)) {
                return NULL;
            }
            cached = [NSData dataWithBytes:&asbd length:sizeof(asbd)];
            if(!cached) return NULL;
            objc_setAssociatedObject((id)desc, &LC32AudioFormatASBDKey,
                cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return (const AudioStreamBasicDescription *)cached.bytes;
}

CMVideoDimensions CMVideoFormatDescriptionGetDimensions(
        CMVideoFormatDescriptionRef videoDesc) {
    CMVideoDimensions dims = {0, 0};
    if(!videoDesc) return dims;
    const uint64_t slots[] = {
        Host(videoDesc), (uint32_t)(uintptr_t)&dims,
    };
    (void)Dispatch(LC32CMVideoFormatDescriptionGetDimensions, slots, 2);
    return dims;
}

CMMediaType CMFormatDescriptionGetMediaType(CMFormatDescriptionRef desc) {
    if(!desc) return 0;
    const uint64_t slots[] = {Host(desc)};
    return (CMMediaType)Dispatch(LC32CMFormatDescriptionGetMediaType, slots, 1);
}

FourCharCode CMFormatDescriptionGetMediaSubType(CMFormatDescriptionRef desc) {
    if(!desc) return 0;
    const uint64_t slots[] = {Host(desc)};
    return (FourCharCode)Dispatch(
        LC32CMFormatDescriptionGetMediaSubType, slots, 1);
}
