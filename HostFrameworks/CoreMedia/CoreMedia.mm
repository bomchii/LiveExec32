#import <CoreMedia/CoreMedia.h>

#include "bridge.h"
#include "../../GuestFrameworks/CoreMedia/LC32CoreMediaBridge.h"
#include <cstdlib>
#include <cstring>
#include <vector>

namespace {

enum {
    LC32CMBlockBufferCreateEmpty = LC32CMFormatDescriptionGetMediaSubType + 1,
    LC32CMBlockBufferCreateWithMemoryBlock,
    LC32CMBlockBufferAppendMemoryBlock,
    LC32CMBlockBufferReplaceDataBytes,
    LC32CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer,
    LC32CMVideoFormatDescriptionCreateFromH264ParameterSets,
    LC32CMVideoFormatDescriptionGetH264ParameterSetAtIndex,
};

bool Range(u32 address, size_t size) {
    return address && uint64_t(address) + size <= uint64_t(UINT32_MAX) + 1;
}

bool ReadCall(u32 address, LC32CoreMediaCall &call) {
    // Read only populated slots, retaining compatibility with the original
    // 24-byte requests (which may end at a guest page boundary).
    call = {};
    if(!Range(address, 8) || Dynarmic_mem_1read(address, 8, (char *)&call) ||
       call.version != LC32CoreMediaABIVersion ||
       call.slotCount > LC32CoreMediaMaxSlots) return false;
    const size_t size = 8 + call.slotCount * sizeof(uint64_t);
    return Range(address, size) &&
        Dynarmic_mem_1read(address, size, (char *)&call) == 0;
}

constexpr size_t MaxBytes = 16 * 1024 * 1024;
bool Read(u32 address, size_t size, void *output) {
    return !size || (size <= MaxBytes && Range(address, size) &&
        !Dynarmic_mem_1read(address, size, (char *)output));
}
bool Write(u32 address, u32 value) {
    return Range(address, sizeof(value)) &&
        !Dynarmic_mem_1write(address, sizeof(value), (char *)&value);
}
template<typename T> T Object(uint64_t value) {
    return reinterpret_cast<T>(uintptr_t(value));
}
CFAllocatorRef Allocator(uint64_t value) {
    const CFAllocatorRef allocators[] = {nullptr, kCFAllocatorSystemDefault,
        kCFAllocatorMalloc, kCFAllocatorMallocZone, kCFAllocatorNull};
    return allocators[value]; // caller validates the allocator identity
}
OSStatus Created(OSStatus status, CFTypeRef result, u32 output) {
    if(status) { if(result) CFRelease(result); return status; }
    u32 guest = LC32GuestObjectForOwnedHostObject(result);
    if(!guest) return kCMSampleBufferError_AllocationFailed;
    if(Write(output, guest)) return 0;
    (void)LC32InvokeGuestC(guest_dlsym("CFRelease"), false, 1, &guest);
    return kCMSampleBufferError_RequiredParameterMissing;
}

OSStatus CreateAudioFormat(const LC32CoreMediaCall &call) {
    const auto &s = call.slots;
    constexpr OSStatus bad = kCMFormatDescriptionError_InvalidParameter;
    if(call.slotCount != 8 || !Write(u32(s[7]), 0) || s[0] > 4) return bad;
    AudioStreamBasicDescription asbd;
    static_assert(sizeof(asbd) == 40 && sizeof(AudioChannelDescription) == 20);
    static_assert(offsetof(AudioChannelLayout, mChannelDescriptions) == 12);
    if(!Read(u32(s[1]), sizeof(asbd), &asbd) || s[2] > MaxBytes || s[4] > MaxBytes)
        return bad;
    std::vector<uint8_t> layout(s[2]), cookie(s[4]);
    if(!Read(u32(s[3]), layout.size(), layout.data()) ||
       !Read(u32(s[5]), cookie.size(), cookie.data())) return bad;
    if(!layout.empty()) {
        if(layout.size() < 12) return bad;
        u32 descriptions;
        memcpy(&descriptions, layout.data() + 8, sizeof(descriptions));
        if(descriptions > (layout.size() - 12) / sizeof(AudioChannelDescription)) return bad;
    }
    CMAudioFormatDescriptionRef format = nullptr;
    OSStatus status = CMAudioFormatDescriptionCreate(Allocator(s[0]), &asbd,
        layout.size(), layout.empty() ? nullptr : (AudioChannelLayout *)layout.data(),
        cookie.size(), cookie.empty() ? nullptr : cookie.data(),
        Object<CFDictionaryRef>(s[6]), &format);
    return Created(status, format, u32(s[7]));
}

OSStatus CreateSample(const LC32CoreMediaCall &call) {
    const auto &s = call.slots;
    if(call.slotCount != 12 || !Write(u32(s[11]), 0) || s[0] > 4)
        return kCMSampleBufferError_RequiredParameterMissing;
    // Never give native CoreMedia a guest code pointer or refcon. Async
    // make-data-ready callbacks need a separate lifetime/thread adapter.
    if(s[3]) return -4; // unimpErr
    const int32_t count = int32_t(s[6]), times = int32_t(s[7]), sizes = int32_t(s[9]);
    if(count < 0 || times < 0 || sizes < 0 ||
       (times != 0 && times != 1 && times != count) ||
       (sizes != 0 && sizes != 1 && sizes != count) ||
       uint32_t(times) > MaxBytes / sizeof(CMSampleTimingInfo) ||
       uint32_t(sizes) > MaxBytes / sizeof(size_t))
        return kCMSampleBufferError_InvalidEntryCount;
    static_assert(sizeof(CMSampleTimingInfo) == 72 && sizeof(CMTime) == 24);
    std::vector<CMSampleTimingInfo> timing(times);
    std::vector<u32> guestSizes(sizes);
    if(!Read(u32(s[8]), timing.size() * sizeof(timing[0]), timing.data()) ||
       !Read(u32(s[10]), guestSizes.size() * sizeof(u32), guestSizes.data()))
        return kCMSampleBufferError_RequiredParameterMissing;
    // ARM32 size_t entries are four bytes; native entries are eight.
    std::vector<size_t> nativeSizes(guestSizes.begin(), guestSizes.end());
    CMSampleBufferRef sample = nullptr;
    OSStatus status = CMSampleBufferCreate(Allocator(s[0]), Object<CMBlockBufferRef>(s[1]),
        s[2] != 0, nullptr, nullptr, Object<CMFormatDescriptionRef>(s[5]), count,
        times, timing.empty() ? nullptr : timing.data(), sizes,
        nativeSizes.empty() ? nullptr : nativeSizes.data(), &sample);
    return Created(status, sample, u32(s[11]));
}

OSStatus SetAudioData(const LC32CoreMediaCall &call) {
    const auto &s = call.slots;
    constexpr OSStatus bad = kCMSampleBufferError_RequiredParameterMissing;
    if(call.slotCount != 5 || !s[0] || s[1] > 4 || s[2] > 4) return bad;
    struct GuestBuffer { u32 channels, bytes, data; };
    static_assert(sizeof(GuestBuffer) == 12);
    u32 count;
    if(!Read(u32(s[4]), sizeof(count), &count) || !count || count > 256 ||
       !Range(u32(s[4]), sizeof(count) + size_t(count) * sizeof(GuestBuffer))) return bad;
    std::vector<GuestBuffer> guest(count);
    if(!Read(u32(s[4]) + 4, guest.size() * sizeof(guest[0]), guest.data())) return bad;
    std::vector<uint8_t> storage(offsetof(AudioBufferList, mBuffers) + count * sizeof(AudioBuffer));
    auto *buffers = (AudioBufferList *)storage.data();
    buffers->mNumberBuffers = count;
    std::vector<std::vector<uint8_t>> audio(count);
    size_t total = 0;
    for(u32 i = 0; i < count; ++i) {
        if(guest[i].bytes > MaxBytes - total) return bad;
        total += guest[i].bytes;
        audio[i].resize(guest[i].bytes);
        if(!Read(guest[i].data, audio[i].size(), audio[i].data())) return bad;
        buffers->mBuffers[i] = {guest[i].channels, guest[i].bytes,
            audio[i].empty() ? nullptr : audio[i].data()};
    }
    // This API copies the PCM data; no temporary host pointer survives it.
    return CMSampleBufferSetDataBufferFromAudioBufferList(Object<CMSampleBufferRef>(s[0]),
        Allocator(s[1]), Allocator(s[2]), u32(s[3]), buffers);
}

CMSampleBufferRef SampleBuffer(const LC32CoreMediaCall &call) {
    return reinterpret_cast<CMSampleBufferRef>(
        static_cast<uintptr_t>(call.slots[0]));
}

} // namespace

extern "C" u32 LC32_CoreMedia_Dispatch(u32 operation, u32 guestCall) {
    LC32CoreMediaCall call;
    if(!ReadCall(guestCall, call))
        return operation >= LC32CMAudioFormatDescriptionCreate
            ? u32(kCMSampleBufferError_RequiredParameterMissing) : 0;
    switch(operation) {
        case LC32CMAudioFormatDescriptionCreate: return u32(CreateAudioFormat(call));
        case LC32CMSampleBufferCreate: return u32(CreateSample(call));
        case LC32CMSampleBufferSetDataBufferFromAudioBufferList: return u32(SetAudioData(call));
        case LC32CMSampleBufferSetDataReady:
            return call.slotCount == 1 && call.slots[0]
                ? u32(CMSampleBufferSetDataReady(SampleBuffer(call)))
                : u32(kCMSampleBufferError_RequiredParameterMissing);
        case LC32CMSampleBufferGetTypeID:
            if(call.slotCount != 0) return 0;
            return u32(CMSampleBufferGetTypeID());
        case LC32CMSampleBufferIsValid: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            return sampleBuffer && CMSampleBufferIsValid(sampleBuffer);
        }
        case LC32CMSampleBufferGetImageBuffer: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            CVImageBufferRef image = sampleBuffer
                ? CMSampleBufferGetImageBuffer(sampleBuffer) : nullptr;
            return image ? [(id)image guest_self] : 0;
        }
        case LC32CMSampleBufferGetPresentationTimeStamp: {
            if(call.slotCount != 2 || call.slots[1] > UINT32_MAX) return 0;
            const u32 output = u32(call.slots[1]);
            if(!Range(output, sizeof(LC32CoreMediaTime))) return 0;
            auto sampleBuffer = SampleBuffer(call);
            const CMTime time = sampleBuffer
                ? CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                : kCMTimeInvalid;
            LC32CoreMediaTime wire = {
                time.value, time.timescale, time.flags, time.epoch,
            };
            return Dynarmic_mem_1write(output, sizeof(wire), (char *)&wire) == 0;
        }
        case LC32CMSampleBufferGetDataBuffer: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            CMBlockBufferRef blockBuffer = sampleBuffer
                ? CMSampleBufferGetDataBuffer(sampleBuffer) : nullptr;
            return blockBuffer ? [(id)blockBuffer guest_self] : 0;
        }
        case LC32CMBlockBufferGetDataLength: {
            if(call.slotCount != 1) return 0;
            auto blockBuffer = Object<CMBlockBufferRef>(call.slots[0]);
            if(!blockBuffer) return 0;
            const size_t length = CMBlockBufferGetDataLength(blockBuffer);
            return length > UINT32_MAX ? 0 : u32(length);
        }
        case LC32CMBlockBufferCopyDataBytes: {
            if(call.slotCount != 4)
                return u32(kCMBlockBufferBadLengthParameterErr);
            auto blockBuffer = Object<CMBlockBufferRef>(call.slots[0]);
            const size_t offset = size_t(call.slots[1]);
            const size_t length = size_t(call.slots[2]);
            const u32 destination = u32(call.slots[3]);
            if(!blockBuffer)
                return u32(kCMBlockBufferStructureAllocationFailedErr);
            if(length > MaxBytes || (length && !Range(destination, length)))
                return u32(kCMBlockBufferBadLengthParameterErr);
            if(!length)
                return u32(CMBlockBufferCopyDataBytes(blockBuffer, offset, 0,
                    nullptr));
            std::vector<uint8_t> bytes(length);
            const OSStatus status = CMBlockBufferCopyDataBytes(blockBuffer,
                offset, length, bytes.data());
            if(status != kCMBlockBufferNoErr) return u32(status);
            if(Dynarmic_mem_1write(destination, length, (char *)bytes.data()))
                return u32(kCMBlockBufferBadPointerParameterErr);
            return u32(kCMBlockBufferNoErr);
        }
        case LC32CMBlockBufferIsRangeContiguous: {
            if(call.slotCount != 3) return 0;
            auto blockBuffer = Object<CMBlockBufferRef>(call.slots[0]);
            if(!blockBuffer) return 0;
            return CMBlockBufferIsRangeContiguous(blockBuffer,
                size_t(call.slots[1]), size_t(call.slots[2])) ? 1 : 0;
        }
        case LC32CMSampleBufferGetNumSamples: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            if(!sampleBuffer) return 0;
            return u32(int32_t(CMSampleBufferGetNumSamples(sampleBuffer)));
        }
        case LC32CMSampleBufferGetTotalSampleSize: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            if(!sampleBuffer) return 0;
            const size_t total = CMSampleBufferGetTotalSampleSize(sampleBuffer);
            return total > UINT32_MAX ? 0 : u32(total);
        }
        case LC32CMSampleBufferGetSampleSize: {
            if(call.slotCount != 2) return 0;
            auto sampleBuffer = SampleBuffer(call);
            if(!sampleBuffer) return 0;
            const size_t size = CMSampleBufferGetSampleSize(sampleBuffer,
                static_cast<CMItemIndex>(int64_t(call.slots[1])));
            return size > UINT32_MAX ? 0 : u32(size);
        }
        case LC32CMSampleBufferGetDuration: {
            if(call.slotCount != 2 || call.slots[1] > UINT32_MAX) return 0;
            const u32 output = u32(call.slots[1]);
            if(!Range(output, sizeof(LC32CoreMediaTime))) return 0;
            auto sampleBuffer = SampleBuffer(call);
            const CMTime time = sampleBuffer
                ? CMSampleBufferGetDuration(sampleBuffer) : kCMTimeInvalid;
            LC32CoreMediaTime wire = {
                time.value, time.timescale, time.flags, time.epoch,
            };
            return Dynarmic_mem_1write(output, sizeof(wire), (char *)&wire) == 0;
        }
        case LC32CMSampleBufferGetDecodeTimeStamp: {
            if(call.slotCount != 2 || call.slots[1] > UINT32_MAX) return 0;
            const u32 output = u32(call.slots[1]);
            if(!Range(output, sizeof(LC32CoreMediaTime))) return 0;
            auto sampleBuffer = SampleBuffer(call);
            const CMTime time = sampleBuffer
                ? CMSampleBufferGetDecodeTimeStamp(sampleBuffer)
                : kCMTimeInvalid;
            LC32CoreMediaTime wire = {
                time.value, time.timescale, time.flags, time.epoch,
            };
            return Dynarmic_mem_1write(output, sizeof(wire), (char *)&wire) == 0;
        }
        case LC32CMSampleBufferGetFormatDescription: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            CMFormatDescriptionRef format = sampleBuffer
                ? CMSampleBufferGetFormatDescription(sampleBuffer) : nullptr;
            return format ? [(id)format guest_self] : 0;
        }
        case LC32CMSampleBufferDataIsReady: {
            if(call.slotCount != 1) return 0;
            auto sampleBuffer = SampleBuffer(call);
            return sampleBuffer && CMSampleBufferDataIsReady(sampleBuffer) ? 1 : 0;
        }
        case LC32CMSampleBufferInvalidate: {
            if(call.slotCount != 1 || !call.slots[0])
                return u32(kCMSampleBufferError_RequiredParameterMissing);
            return u32(CMSampleBufferInvalidate(SampleBuffer(call)));
        }
        case LC32CMAudioFormatDescriptionGetStreamBasicDescription: {
            if(call.slotCount != 2 || call.slots[1] > UINT32_MAX) return 0;
            const u32 output = u32(call.slots[1]);
            if(!Range(output, sizeof(AudioStreamBasicDescription))) return 0;
            auto desc = Object<CMAudioFormatDescriptionRef>(call.slots[0]);
            const AudioStreamBasicDescription *asbd = desc
                ? CMAudioFormatDescriptionGetStreamBasicDescription(desc)
                : nullptr;
            if(!asbd) return 0;
            static_assert(sizeof(AudioStreamBasicDescription) == 40);
            return Dynarmic_mem_1write(output, sizeof(*asbd),
                (char *)const_cast<AudioStreamBasicDescription *>(asbd)) == 0;
        }
        case LC32CMVideoFormatDescriptionGetDimensions: {
            if(call.slotCount != 2 || call.slots[1] > UINT32_MAX) return 0;
            const u32 output = u32(call.slots[1]);
            if(!Range(output, sizeof(CMVideoDimensions))) return 0;
            auto desc = Object<CMVideoFormatDescriptionRef>(call.slots[0]);
            const CMVideoDimensions dims = desc
                ? CMVideoFormatDescriptionGetDimensions(desc)
                : CMVideoDimensions{0, 0};
            static_assert(sizeof(CMVideoDimensions) == 8);
            return Dynarmic_mem_1write(output, sizeof(dims),
                (char *)const_cast<CMVideoDimensions *>(&dims)) == 0;
        }
        case LC32CMFormatDescriptionGetMediaType: {
            if(call.slotCount != 1) return 0;
            auto desc = Object<CMFormatDescriptionRef>(call.slots[0]);
            return desc ? u32(CMFormatDescriptionGetMediaType(desc)) : 0;
        }
        case LC32CMFormatDescriptionGetMediaSubType: {
            if(call.slotCount != 1) return 0;
            auto desc = Object<CMFormatDescriptionRef>(call.slots[0]);
            return desc ? u32(CMFormatDescriptionGetMediaSubType(desc)) : 0;
        }
        case LC32CMBlockBufferCreateEmpty: {
            const auto &s = call.slots;
            if(call.slotCount != 4 || s[0] > 4 || !Write(u32(s[3]), 0))
                return u32(kCMBlockBufferBadPointerParameterErr);
            CMBlockBufferRef buffer = nullptr;
            const OSStatus status = CMBlockBufferCreateEmpty(
                Allocator(s[0]), u32(s[1]), CMBlockBufferFlags(s[2]), &buffer);
            return u32(Created(status, buffer, u32(s[3])));
        }
        case LC32CMBlockBufferCreateWithMemoryBlock: {
            const auto &s = call.slots;
            if(call.slotCount != 7 || s[0] > 4 || !Write(u32(s[6]), 0))
                return u32(kCMBlockBufferBadPointerParameterErr);
            const u32 guestMemory = u32(s[1]);
            const size_t blockLength = size_t(s[2]);
            const size_t offsetToData = size_t(s[3]);
            const size_t dataLength = size_t(s[4]);
            const CMBlockBufferFlags flags = CMBlockBufferFlags(s[5]);
            if(blockLength > MaxBytes)
                return u32(kCMBlockBufferBadLengthParameterErr);
            void *hostMemory = nullptr;
            if(guestMemory && blockLength) {
                hostMemory = malloc(blockLength);
                if(!hostMemory)
                    return u32(kCMBlockBufferBlockAllocationFailedErr);
                if(!Read(guestMemory, blockLength, hostMemory)) {
                    free(hostMemory);
                    return u32(kCMBlockBufferBadPointerParameterErr);
                }
            }
            CMBlockBufferRef buffer = nullptr;
            const OSStatus status = CMBlockBufferCreateWithMemoryBlock(
                Allocator(s[0]), hostMemory, blockLength,
                kCFAllocatorMalloc, nullptr, offsetToData, dataLength,
                flags, &buffer);
            if(status != kCMBlockBufferNoErr && hostMemory && !buffer) {
                free(hostMemory);
            }
            return u32(Created(status, buffer, u32(s[6])));
        }
        case LC32CMBlockBufferAppendMemoryBlock: {
            const auto &s = call.slots;
            if(call.slotCount != 6 || !s[0])
                return u32(kCMBlockBufferStructureAllocationFailedErr);
            auto buffer = Object<CMBlockBufferRef>(s[0]);
            const u32 guestMemory = u32(s[1]);
            const size_t blockLength = size_t(s[2]);
            if(blockLength > MaxBytes)
                return u32(kCMBlockBufferBadLengthParameterErr);
            void *hostMemory = nullptr;
            if(guestMemory && blockLength) {
                hostMemory = malloc(blockLength);
                if(!hostMemory)
                    return u32(kCMBlockBufferBlockAllocationFailedErr);
                if(!Read(guestMemory, blockLength, hostMemory)) {
                    free(hostMemory);
                    return u32(kCMBlockBufferBadPointerParameterErr);
                }
            }
            const OSStatus status = CMBlockBufferAppendMemoryBlock(
                buffer, hostMemory, blockLength, kCFAllocatorMalloc, nullptr,
                size_t(s[3]), size_t(s[4]), CMBlockBufferFlags(s[5]));
            if(status != kCMBlockBufferNoErr && hostMemory) {
                free(hostMemory);
            }
            return u32(status);
        }
        case LC32CMBlockBufferReplaceDataBytes: {
            const auto &s = call.slots;
            if(call.slotCount != 4 || !s[1])
                return u32(kCMBlockBufferStructureAllocationFailedErr);
            const u32 guestSource = u32(s[0]);
            auto dest = Object<CMBlockBufferRef>(s[1]);
            const size_t offset = size_t(s[2]);
            const size_t length = size_t(s[3]);
            if(length > MaxBytes)
                return u32(kCMBlockBufferBadLengthParameterErr);
            if(!length) return u32(kCMBlockBufferNoErr);
            std::vector<uint8_t> bytes(length);
            if(!Read(guestSource, length, bytes.data()))
                return u32(kCMBlockBufferBadPointerParameterErr);
            return u32(CMBlockBufferReplaceDataBytes(
                bytes.data(), dest, offset, length));
        }
        case LC32CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer: {
            const auto &s = call.slots;
            if(call.slotCount != 8 || !s[0] || s[4] > 4 || s[5] > 4 ||
               !Write(u32(s[7]), 0)) {
                return u32(kCMSampleBufferError_RequiredParameterMissing);
            }
            auto sbuf = Object<CMSampleBufferRef>(s[0]);
            const u32 metaAddr = u32(s[1]);
            const u32 descAddr = u32(s[2]);
            const u32 maxDescCount = u32(s[3]);
            const CFAllocatorRef structAlloc = Allocator(s[4]);
            const CFAllocatorRef memAlloc = Allocator(s[5]);
            const uint32_t flags = u32(s[6]);
            const u32 blockOutAddr = u32(s[7]);

            size_t nativeNeeded = 0;
            OSStatus status =
                CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                    sbuf, &nativeNeeded, nullptr, 0,
                    structAlloc, memAlloc, flags, nullptr);
            if(status != noErr) return u32(status);
            if(nativeNeeded < offsetof(AudioBufferList, mBuffers) ||
               nativeNeeded > MaxBytes) {
                return u32(kCMSampleBufferError_AllocationFailed);
            }
            std::vector<uint8_t> ablStorage(nativeNeeded, 0);
            auto *abl = reinterpret_cast<AudioBufferList *>(ablStorage.data());
            CMBlockBufferRef nativeBlock = nullptr;
            status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sbuf, &nativeNeeded, abl, ablStorage.size(),
                structAlloc, memAlloc, flags, &nativeBlock);
            if(status != noErr) {
                if(nativeBlock) CFRelease(nativeBlock);
                return u32(status);
            }

            const u32 bufferCount = abl->mNumberBuffers;
            if(!bufferCount || bufferCount > 256) {
                if(nativeBlock) CFRelease(nativeBlock);
                return u32(kCMSampleBufferError_AllocationFailed);
            }

            // Compute ARM32 AudioBufferList size: 4 + count * 12.
            const u32 guestNeeded = 4u + bufferCount * 12u;
            struct GuestAudioBufDesc { u32 channels, byteSize, offset; };
            std::vector<GuestAudioBufDesc> descs(bufferCount);
            size_t totalPayload = 0;
            for(u32 i = 0; i < bufferCount; ++i) {
                const size_t aligned = (totalPayload + 15u) & ~size_t(15u);
                if(abl->mBuffers[i].mDataByteSize > MaxBytes - aligned) {
                    if(nativeBlock) CFRelease(nativeBlock);
                    return u32(kCMSampleBufferError_AllocationFailed);
                }
                descs[i] = {
                    abl->mBuffers[i].mNumberChannels,
                    abl->mBuffers[i].mDataByteSize,
                    u32(aligned),
                };
                totalPayload = aligned + abl->mBuffers[i].mDataByteSize;
            }

            u32 meta[4] = {guestNeeded, bufferCount, u32(totalPayload), 0};
            if(!Range(metaAddr, sizeof(meta)) ||
               Dynarmic_mem_1write(metaAddr, sizeof(meta), (char *)meta)) {
                if(nativeBlock) CFRelease(nativeBlock);
                return u32(kCMSampleBufferError_RequiredParameterMissing);
            }

            if(!descAddr) {
                if(nativeBlock) CFRelease(nativeBlock);
                return u32(noErr);
            }
            if(maxDescCount < bufferCount ||
               !Range(descAddr, bufferCount * sizeof(GuestAudioBufDesc))) {
                if(nativeBlock) CFRelease(nativeBlock);
                return u32(kCMSampleBufferError_ArrayTooSmall);
            }

            // Pack the audio buffers into a contiguous host-owned CMBlockBuffer
            // so guest mData pointers are simple offsets into its retained copy.
            std::vector<uint8_t> packed(totalPayload ? totalPayload : 1, 0);
            for(u32 i = 0; i < bufferCount; ++i) {
                if(descs[i].byteSize && abl->mBuffers[i].mData) {
                    memcpy(packed.data() + descs[i].offset,
                        abl->mBuffers[i].mData, descs[i].byteSize);
                }
            }
            if(nativeBlock) CFRelease(nativeBlock);

            CMBlockBufferRef outBlock = nullptr;
            void *hostBuf = totalPayload ? malloc(totalPayload) : nullptr;
            if(totalPayload && !hostBuf)
                return u32(kCMSampleBufferError_AllocationFailed);
            if(totalPayload) memcpy(hostBuf, packed.data(), totalPayload);
            status = CMBlockBufferCreateWithMemoryBlock(
                structAlloc, hostBuf, totalPayload, kCFAllocatorMalloc,
                nullptr, 0, totalPayload,
                totalPayload ? 0 : kCMBlockBufferAssureMemoryNowFlag,
                &outBlock);
            if(status != kCMBlockBufferNoErr) {
                if(hostBuf) free(hostBuf);
                return u32(status);
            }

            if(Dynarmic_mem_1write(descAddr,
                    bufferCount * sizeof(GuestAudioBufDesc),
                    (char *)descs.data())) {
                CFRelease(outBlock);
                return u32(kCMSampleBufferError_RequiredParameterMissing);
            }
            return u32(Created(noErr, outBlock, blockOutAddr));
        }
        case LC32CMVideoFormatDescriptionCreateFromH264ParameterSets: {
            const auto &s = call.slots;
            if(call.slotCount != 6 || s[0] > 4 || !Write(u32(s[5]), 0))
                return u32(kCMFormatDescriptionError_InvalidParameter);
            const size_t count = size_t(s[1]);
            const u32 ptrsAddr = u32(s[2]);
            const u32 sizesAddr = u32(s[3]);
            const int nalLen = int(int64_t(s[4]));
            if(!count || count > 64)
                return u32(kCMFormatDescriptionError_InvalidParameter);
            std::vector<u32> guestPtrs(count);
            std::vector<u32> guestSizes(count);
            if(!Read(ptrsAddr, count * sizeof(u32), guestPtrs.data()) ||
               !Read(sizesAddr, count * sizeof(u32), guestSizes.data())) {
                return u32(kCMFormatDescriptionError_InvalidParameter);
            }
            std::vector<std::vector<uint8_t>> paramSets(count);
            std::vector<const uint8_t *> hostPtrs(count);
            std::vector<size_t> hostSizes(count);
            for(size_t i = 0; i < count; ++i) {
                if(!guestSizes[i] || guestSizes[i] > MaxBytes)
                    return u32(kCMFormatDescriptionError_InvalidParameter);
                paramSets[i].resize(guestSizes[i]);
                if(!Read(guestPtrs[i], guestSizes[i], paramSets[i].data()))
                    return u32(kCMFormatDescriptionError_InvalidParameter);
                hostPtrs[i] = paramSets[i].data();
                hostSizes[i] = guestSizes[i];
            }
            CMFormatDescriptionRef format = nullptr;
            const OSStatus status =
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    Allocator(s[0]), count, hostPtrs.data(), hostSizes.data(),
                    nalLen, &format);
            return u32(Created(status, format, u32(s[5])));
        }
        case LC32CMVideoFormatDescriptionGetH264ParameterSetAtIndex: {
            const auto &s = call.slots;
            if(call.slotCount != 5 || !s[0])
                return u32(kCMFormatDescriptionError_InvalidParameter);
            auto desc = Object<CMFormatDescriptionRef>(s[0]);
            const size_t index = size_t(s[1]);
            const u32 dstBytesAddr = u32(s[2]);
            const size_t dstCap = size_t(s[3]);
            const u32 metaAddr = u32(s[4]);

            const uint8_t *paramPtr = nullptr;
            size_t paramSize = 0;
            size_t paramCount = 0;
            int nalLen = 0;
            const OSStatus status =
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    desc, index, &paramPtr, &paramSize, &paramCount, &nalLen);
            if(status != noErr) return u32(status);
            u32 meta[3] = {
                paramSize > UINT32_MAX ? 0u : u32(paramSize),
                paramCount > UINT32_MAX ? 0u : u32(paramCount),
                u32(int32_t(nalLen)),
            };
            if(!Range(metaAddr, sizeof(meta)) ||
               Dynarmic_mem_1write(metaAddr, sizeof(meta), (char *)meta)) {
                return u32(kCMFormatDescriptionError_InvalidParameter);
            }
            if(dstBytesAddr && paramSize) {
                if(dstCap < paramSize || !paramPtr ||
                   paramSize > MaxBytes ||
                   !Range(dstBytesAddr, paramSize) ||
                   Dynarmic_mem_1write(dstBytesAddr, paramSize,
                       (char *)const_cast<uint8_t *>(paramPtr))) {
                    return u32(kCMFormatDescriptionError_InvalidParameter);
                }
            }
            return u32(noErr);
        }
        default:
            return 0;
    }
}
