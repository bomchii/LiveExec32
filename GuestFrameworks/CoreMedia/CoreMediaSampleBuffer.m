#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>
#import "LC32CoreMediaBridge.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// Extended opcodes kept local here and in HostFrameworks/CoreMedia/CoreMedia.mm
// so LC32CoreMediaBridge.h does not need to be modified.
enum {
    LC32CMBlockBufferCreateEmpty = LC32CMFormatDescriptionGetMediaSubType + 1,
    LC32CMBlockBufferCreateWithMemoryBlock,
    LC32CMBlockBufferAppendMemoryBlock,
    LC32CMBlockBufferReplaceDataBytes,
    LC32CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer,
    LC32CMVideoFormatDescriptionCreateFromH264ParameterSets,
    LC32CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
};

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

static char LC32H264ParameterSetsKey;

static void LC32InvalidateBlockBufferCache(CMBlockBufferRef theBuffer) {
    if(!theBuffer) return;
    @synchronized((id)theBuffer) {
        objc_setAssociatedObject((id)theBuffer, &LC32BlockBufferDataKey,
            nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

OSStatus CMBlockBufferCreateEmpty(CFAllocatorRef structureAllocator,
                                  uint32_t capacity,
                                  CMBlockBufferFlags flags,
                                  CMBlockBufferRef *blockBufferOut) {
    if(!blockBufferOut) return kCMBlockBufferBadPointerParameterErr;
    *blockBufferOut = NULL;
    const uint64_t slots[] = {
        Allocator(structureAllocator),
        (uint64_t)capacity,
        (uint64_t)flags,
        (uint32_t)(uintptr_t)blockBufferOut,
    };
    return (OSStatus)Dispatch((LC32CoreMediaOpcode)LC32CMBlockBufferCreateEmpty,
        slots, 4);
}

OSStatus CMBlockBufferCreateWithMemoryBlock(
        CFAllocatorRef structureAllocator,
        void *memoryBlock,
        size_t blockLength,
        CFAllocatorRef blockAllocator,
        const CMBlockBufferCustomBlockSource *customBlockSource,
        size_t offsetToData,
        size_t dataLength,
        CMBlockBufferFlags flags,
        CMBlockBufferRef *blockBufferOut) {
    if(!blockBufferOut) return kCMBlockBufferBadPointerParameterErr;
    *blockBufferOut = NULL;
    if(customBlockSource) return kCMBlockBufferBadCustomBlockSourceErr;
    (void)blockAllocator;
    const uint64_t slots[] = {
        Allocator(structureAllocator),
        (uint32_t)(uintptr_t)memoryBlock,
        (uint64_t)blockLength,
        (uint64_t)offsetToData,
        (uint64_t)dataLength,
        (uint64_t)flags,
        (uint32_t)(uintptr_t)blockBufferOut,
    };
    return (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)LC32CMBlockBufferCreateWithMemoryBlock, slots, 7);
}

OSStatus CMBlockBufferAppendMemoryBlock(
        CMBlockBufferRef theBuffer,
        void *memoryBlock,
        size_t blockLength,
        CFAllocatorRef blockAllocator,
        const CMBlockBufferCustomBlockSource *customBlockSource,
        size_t offsetToData,
        size_t dataLength,
        CMBlockBufferFlags flags) {
    if(!theBuffer) return kCMBlockBufferStructureAllocationFailedErr;
    if(customBlockSource) return kCMBlockBufferBadCustomBlockSourceErr;
    (void)blockAllocator;
    const uint64_t slots[] = {
        Host(theBuffer),
        (uint32_t)(uintptr_t)memoryBlock,
        (uint64_t)blockLength,
        (uint64_t)offsetToData,
        (uint64_t)dataLength,
        (uint64_t)flags,
    };
    const OSStatus status = (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)LC32CMBlockBufferAppendMemoryBlock, slots, 6);
    if(status == kCMBlockBufferNoErr) LC32InvalidateBlockBufferCache(theBuffer);
    return status;
}

OSStatus CMBlockBufferReplaceDataBytes(const void *sourceBytes,
                                       CMBlockBufferRef destinationBuffer,
                                       size_t offsetIntoDestination,
                                       size_t dataLength) {
    if(!destinationBuffer) return kCMBlockBufferStructureAllocationFailedErr;
    if(dataLength && !sourceBytes) return kCMBlockBufferBadPointerParameterErr;
    const uint64_t slots[] = {
        (uint32_t)(uintptr_t)sourceBytes,
        Host(destinationBuffer),
        (uint64_t)offsetIntoDestination,
        (uint64_t)dataLength,
    };
    const OSStatus status = (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)LC32CMBlockBufferReplaceDataBytes, slots, 4);
    if(status == kCMBlockBufferNoErr)
        LC32InvalidateBlockBufferCache(destinationBuffer);
    return status;
}

OSStatus CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
        CMSampleBufferRef sbuf,
        size_t *bufferListSizeNeededOut,
        AudioBufferList *bufferListOut,
        size_t bufferListSize,
        CFAllocatorRef blockBufferStructureAllocator,
        CFAllocatorRef blockBufferMemoryAllocator,
        uint32_t flags,
        CMBlockBufferRef *blockBufferOut) {
    if(bufferListSizeNeededOut) *bufferListSizeNeededOut = 0;
    if(blockBufferOut) *blockBufferOut = NULL;
    if(!sbuf) return kCMSampleBufferError_RequiredParameterMissing;

    uint32_t neededBytes = 0;
    uint32_t guestBlock = 0;
    uint32_t metaOut[4] = {0, 0, 0, 0};
    // metaOut: [0] = neededBytes (AudioBufferList size),
    //          [1] = bufferCount,
    //          [2] = payloadBytes,
    //          [3] = reserved
    const uint64_t querySlots[] = {
        Host(sbuf),
        (uint32_t)(uintptr_t)metaOut,
        0u, // descOut (query mode)
        0u, // maxDescCount
        Allocator(blockBufferStructureAllocator),
        Allocator(blockBufferMemoryAllocator),
        (uint64_t)flags,
        (uint32_t)(uintptr_t)&guestBlock,
    };
    OSStatus status = (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)
            LC32CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer,
        querySlots, 8);
    if(status != noErr) return status;

    neededBytes = metaOut[0];
    const uint32_t bufferCount = metaOut[1];
    if(bufferListSizeNeededOut) *bufferListSizeNeededOut = neededBytes;
    if(!bufferListOut) {
        if(guestBlock) CFRelease((CFTypeRef)(uintptr_t)guestBlock);
        return noErr;
    }
    if(bufferListSize < neededBytes || !bufferCount || bufferCount > 256) {
        if(guestBlock) CFRelease((CFTypeRef)(uintptr_t)guestBlock);
        return kCMSampleBufferError_ArrayTooSmall;
    }

    // Read (mNumberChannels, mDataByteSize, mDataOffset) descriptors.
    struct GuestAudioBufDesc {
        uint32_t channels;
        uint32_t byteSize;
        uint32_t offset;
    };
    struct GuestAudioBufDesc *descs = (struct GuestAudioBufDesc *)calloc(
        bufferCount, sizeof(*descs));
    if(!descs) {
        if(guestBlock) CFRelease((CFTypeRef)(uintptr_t)guestBlock);
        return kCMSampleBufferError_AllocationFailed;
    }
    uint32_t descBlock = 0;
    const uint64_t fetchSlots[] = {
        Host(sbuf),
        (uint32_t)(uintptr_t)metaOut,
        (uint32_t)(uintptr_t)descs,
        (uint64_t)bufferCount,
        Allocator(blockBufferStructureAllocator),
        Allocator(blockBufferMemoryAllocator),
        (uint64_t)flags,
        (uint32_t)(uintptr_t)&descBlock,
    };
    if(guestBlock) CFRelease((CFTypeRef)(uintptr_t)guestBlock);
    status = (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)
            LC32CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer,
        fetchSlots, 8);
    if(status != noErr) {
        free(descs);
        if(descBlock) CFRelease((CFTypeRef)(uintptr_t)descBlock);
        return status;
    }

    CMBlockBufferRef blockBuf = (CMBlockBufferRef)(uintptr_t)descBlock;
    char *basePtr = NULL;
    size_t totalLen = 0;
    if(blockBuf) {
        status = CMBlockBufferGetDataPointer(blockBuf, 0, NULL, &totalLen,
            &basePtr);
        if(status != kCMBlockBufferNoErr) {
            free(descs);
            CFRelease(blockBuf);
            return status;
        }
    }

    bufferListOut->mNumberBuffers = bufferCount;
    for(uint32_t i = 0; i < bufferCount; ++i) {
        bufferListOut->mBuffers[i].mNumberChannels = descs[i].channels;
        bufferListOut->mBuffers[i].mDataByteSize = descs[i].byteSize;
        if(descs[i].byteSize && basePtr &&
           (size_t)descs[i].offset + descs[i].byteSize <= totalLen) {
            bufferListOut->mBuffers[i].mData = basePtr + descs[i].offset;
        } else {
            bufferListOut->mBuffers[i].mData = NULL;
        }
    }
    free(descs);

    if(blockBufferOut) {
        *blockBufferOut = blockBuf;
    } else if(blockBuf) {
        CFRelease(blockBuf);
    }
    return noErr;
}

OSStatus CMVideoFormatDescriptionCreateFromH264ParameterSets(
        CFAllocatorRef allocator,
        size_t parameterSetCount,
        const uint8_t * const *parameterSetPointers,
        const size_t *parameterSetSizes,
        int NALUnitHeaderLength,
        CMFormatDescriptionRef *formatDescriptionOut) {
    if(!formatDescriptionOut) return kCMFormatDescriptionError_InvalidParameter;
    *formatDescriptionOut = NULL;
    if(!parameterSetCount || parameterSetCount > 64 ||
       !parameterSetPointers || !parameterSetSizes) {
        return kCMFormatDescriptionError_InvalidParameter;
    }
    const uint64_t slots[] = {
        Allocator(allocator),
        (uint64_t)parameterSetCount,
        (uint32_t)(uintptr_t)parameterSetPointers,
        (uint32_t)(uintptr_t)parameterSetSizes,
        (uint64_t)(int64_t)NALUnitHeaderLength,
        (uint32_t)(uintptr_t)formatDescriptionOut,
    };
    return (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)
            LC32CMVideoFormatDescriptionCreateFromH264ParameterSets,
        slots, 6);
}

OSStatus CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
        CMFormatDescriptionRef videoDesc,
        size_t parameterSetIndex,
        const uint8_t **parameterSetPointerOut,
        size_t *parameterSetSizeOut,
        size_t *parameterSetCountOut,
        int *NALUnitHeaderLengthOut) {
    if(parameterSetPointerOut) *parameterSetPointerOut = NULL;
    if(parameterSetSizeOut) *parameterSetSizeOut = 0;
    if(parameterSetCountOut) *parameterSetCountOut = 0;
    if(NALUnitHeaderLengthOut) *NALUnitHeaderLengthOut = 0;
    if(!videoDesc) return kCMFormatDescriptionError_InvalidParameter;

    uint32_t meta[3] = {0, 0, 0}; // [0]=size, [1]=count, [2]=nalLen
    const uint64_t querySlots[] = {
        Host(videoDesc),
        (uint64_t)parameterSetIndex,
        0u, // dstBytes
        0u, // dstCapacity
        (uint32_t)(uintptr_t)meta,
    };
    OSStatus status = (OSStatus)Dispatch(
        (LC32CoreMediaOpcode)
            LC32CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
        querySlots, 5);
    if(status != noErr) return status;

    const uint32_t paramSize = meta[0];
    if(parameterSetSizeOut) *parameterSetSizeOut = paramSize;
    if(parameterSetCountOut) *parameterSetCountOut = meta[1];
    if(NALUnitHeaderLengthOut) *NALUnitHeaderLengthOut = (int)(int32_t)meta[2];
    if(!parameterSetPointerOut || !paramSize) return noErr;

    NSData *cached = nil;
    @synchronized((id)videoDesc) {
        NSMutableDictionary *dict = objc_getAssociatedObject((id)videoDesc,
            &LC32H264ParameterSetsKey);
        if(!dict) {
            dict = [NSMutableDictionary dictionary];
            objc_setAssociatedObject((id)videoDesc, &LC32H264ParameterSetsKey,
                dict, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        NSNumber *key = @(parameterSetIndex);
        cached = dict[key];
        if(!cached || cached.length != paramSize) {
            NSMutableData *data = [NSMutableData dataWithLength:paramSize];
            if(!data) return kCMFormatDescriptionError_AllocationFailed;
            const uint64_t copySlots[] = {
                Host(videoDesc),
                (uint64_t)parameterSetIndex,
                (uint32_t)(uintptr_t)data.mutableBytes,
                (uint64_t)paramSize,
                (uint32_t)(uintptr_t)meta,
            };
            status = (OSStatus)Dispatch(
                (LC32CoreMediaOpcode)
                    LC32CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
                copySlots, 5);
            if(status != noErr) return status;
            dict[key] = data;
            cached = data;
        }
    }
    *parameterSetPointerOut = (const uint8_t *)cached.bytes;
    return noErr;
}
