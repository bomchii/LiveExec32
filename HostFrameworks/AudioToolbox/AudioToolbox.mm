@import AudioToolbox;
@import Foundation;

#include "bridge.h"
#include "../LC32/host_selector_hooks.h"
#include "../../GuestFrameworks/AudioToolbox/LC32AudioToolboxBridge.h"

#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>
#include <new>
#include <unordered_map>
#include <vector>

namespace {

constexpr size_t kMaximumPropertyBytes = 16u * 1024u * 1024u;
constexpr size_t kMaximumAudioBytes = 256u * 1024u * 1024u;
constexpr u32 kMaximumAudioBuffers = 64;
constexpr u32 kRemoteIOOutputBufferCount = 3;
constexpr u32 kRemoteIOOutputPrimeBufferCount = 2;
constexpr u32 kRemoteIOOutputMaxBufferCount = 48;
constexpr size_t kRemoteIOOutputMaxRingBytes = 4u * 1024u * 1024u;
constexpr u32 kRemoteIOOutputMaximumFrames = 4096;
constexpr u32 kRemoteIOOutputMaximumChannels = 32;
constexpr size_t kRemoteIOOutputMaximumBufferBytes =
    16u * 1024u * 1024u;

class AudioToolboxGuestHostCallQuiescence {
public:
    AudioToolboxGuestHostCallQuiescence()
        : active_(Dynarmic_guest_host_call_quiescence_begin()) {}

    ~AudioToolboxGuestHostCallQuiescence() {
        if(active_) Dynarmic_guest_host_call_quiescence_end();
    }

    AudioToolboxGuestHostCallQuiescence(
        const AudioToolboxGuestHostCallQuiescence &) = delete;
    AudioToolboxGuestHostCallQuiescence &operator=(
        const AudioToolboxGuestHostCallQuiescence &) = delete;

private:
    bool active_;
};

struct ExtAudioFileEntry {
    ExtAudioFileRef file = nullptr;
    std::mutex mutex;
};

struct AudioFileCallbackContext {
    u32 guestClientData = 0;
    u32 guestReadFunction = 0;
    u32 guestWriteFunction = 0;
    u32 guestGetSizeFunction = 0;
    u32 guestSetSizeFunction = 0;
};

struct AudioFileEntry {
    AudioFileID file = nullptr;
    std::unique_ptr<AudioFileCallbackContext> callbackContext;
    std::mutex mutex;
};

struct AudioConverterEntry {
    AudioConverterRef converter = nullptr;
    u32 token = 0;
    /* AudioConverter may retain input supplied by its callback until it asks
     * for input again. Keep the copied guest storage alive across Fill calls,
     * rather than tying it to one AudioConverterFillComplexBuffer frame. */
    std::vector<std::vector<uint8_t>> callbackAudioStorage;
    std::vector<AudioStreamPacketDescription>
        callbackPacketDescriptions;
    std::mutex mutex;
};

struct GuestAudioBuffer {
    u32 channels;
    u32 byteSize;
    u32 data;
};

struct GuestAudioStreamPacketDescription {
    int64_t startOffset;
    u32 variableFramesInPacket;
    u32 dataByteSize;
};

struct GuestAudioQueueBuffer {
    u32 audioDataBytesCapacity;
    u32 audioData;
    u32 audioDataByteSize;
    u32 userData;
    u32 packetDescriptionCapacity;
    u32 packetDescriptions;
    u32 packetDescriptionCount;
};

struct GuestAudioQueueInputCallbackStorage {
    AudioTimeStamp timeStamp;
    u32 packetCount;
    u32 packetDescriptions;
};

struct AudioQueueBufferEntry {
    AudioQueueBufferRef nativeBuffer = nullptr;
    u32 guestBuffer = 0;
    u32 guestAudioData = 0;
    u32 audioDataCapacity = 0;
    u32 guestPacketDescriptions = 0;
    u32 packetDescriptionCapacity = 0;
    u32 guestCallbackStorage = 0;
    std::mutex stateMutex;
    bool outputEnqueued = false;
};

enum class AudioQueueDirection : uint8_t {
    Input,
    Output,
};

struct AudioQueueEntry;

struct AudioQueuePropertyListenerEntry {
    std::weak_ptr<AudioQueueEntry> queueEntry;
    uintptr_t nativeCookie = 0;
    AudioQueuePropertyID property = 0;
    u32 guestCallback = 0;
    u32 guestCallbackThunk = 0;
    u32 guestUserData = 0;
    std::atomic<bool> enabled{true};
    std::atomic<bool> removing{false};
};

struct AudioQueueEntry {
    AudioQueueRef queue = nullptr;
    u32 token = 0;
    AudioQueueDirection direction = AudioQueueDirection::Input;
    u32 guestCallback = 0;
    u32 guestCallbackThunk = 0;
    u32 guestUserData = 0;
    std::atomic<bool> disposed{false};
    std::mutex stateMutex;
    std::condition_variable stateCondition;
    u32 activeUsers = 0;
    u32 activeCallbacks = 0;
    bool disposing = false;
    std::mutex buffersMutex;
    std::unordered_map<u32, std::shared_ptr<AudioQueueBufferEntry>>
        buffersByGuest;
    std::unordered_map<AudioQueueBufferRef,
        std::shared_ptr<AudioQueueBufferEntry>> buffersByNative;
    std::mutex listenersMutex;
    std::vector<std::shared_ptr<AudioQueuePropertyListenerEntry>> listeners;
    std::mutex timelinesMutex;
    std::unordered_map<u32, AudioQueueTimelineRef> timelines;
    u32 nextTimelineToken = 1;
};

enum class RemoteIOOutputBufferState : uint8_t {
    Free,
    Filling,
    Enqueued,
};

struct RemoteIOOutputBufferEntry {
    AudioQueueBufferRef buffer = nullptr;
    RemoteIOOutputBufferState state = RemoteIOOutputBufferState::Free;
};

struct RemoteIOOutputEntry {
    AudioQueueRef queue = nullptr;
    u32 token = 0;
    AudioStreamBasicDescription guestFormat = {};
    AudioStreamBasicDescription nativeFormat = {};
    u32 framesPerQuantum = 0;
    u32 guestBytesPerFrame = 0;
    u32 nativeBytesPerFrame = 0;
    u32 nativeBufferBytes = 0;
    u32 channelCount = 0;
    u32 sampleBytes = 0;
    u32 submitTimeoutMilliseconds = 100;
    u32 bufferCount = kRemoteIOOutputBufferCount;
    u32 primeBufferCount = kRemoteIOOutputPrimeBufferCount;
    u32 activeBufferCount = kRemoteIOOutputBufferCount;
    u32 maxAutoBufferCount = kRemoteIOOutputBufferCount;
    u32 enqueuedBufferCount = 0;
    bool autoLatency = true;
    bool nonInterleaved = false;
    RemoteIOOutputBufferEntry buffers[kRemoteIOOutputMaxBufferCount];
    std::chrono::steady_clock::time_point started;
    std::chrono::steady_clock::time_point lastCallback;
    std::chrono::steady_clock::time_point lastLongStall;
    std::chrono::steady_clock::time_point lastGrowth;
    std::mutex mutex;
    std::condition_variable condition;
    u32 activeUsers = 0;
    u32 activeCallbacks = 0;
    bool disposing = false;
};

static_assert(sizeof(GuestAudioBuffer) == 12);
static_assert(offsetof(GuestAudioBuffer, channels) == 0);
static_assert(offsetof(GuestAudioBuffer, byteSize) == 4);
static_assert(offsetof(GuestAudioBuffer, data) == 8);
static_assert(sizeof(AudioStreamBasicDescription) == 40);
static_assert(sizeof(GuestAudioStreamPacketDescription) == 16);
static_assert(sizeof(AudioStreamPacketDescription) == 16);
static_assert(offsetof(GuestAudioStreamPacketDescription, startOffset) == 0);
static_assert(offsetof(GuestAudioStreamPacketDescription,
    variableFramesInPacket) == 8);
static_assert(offsetof(GuestAudioStreamPacketDescription, dataByteSize) == 12);
static_assert(offsetof(AudioStreamPacketDescription, mStartOffset) == 0);
static_assert(offsetof(AudioStreamPacketDescription,
    mVariableFramesInPacket) == 8);
static_assert(offsetof(AudioStreamPacketDescription, mDataByteSize) == 12);
static_assert(sizeof(GuestAudioQueueBuffer) == 28);
static_assert(offsetof(GuestAudioQueueBuffer, audioDataBytesCapacity) == 0);
static_assert(offsetof(GuestAudioQueueBuffer, audioData) == 4);
static_assert(offsetof(GuestAudioQueueBuffer, audioDataByteSize) == 8);
static_assert(offsetof(GuestAudioQueueBuffer, userData) == 12);
static_assert(offsetof(GuestAudioQueueBuffer,
    packetDescriptionCapacity) == 16);
static_assert(offsetof(GuestAudioQueueBuffer, packetDescriptions) == 20);
static_assert(offsetof(GuestAudioQueueBuffer, packetDescriptionCount) == 24);
static_assert(sizeof(AudioTimeStamp) == 64);
static_assert(offsetof(GuestAudioQueueInputCallbackStorage,
    packetCount) == 64);
static_assert(offsetof(GuestAudioQueueInputCallbackStorage,
    packetDescriptions) == 68);
static_assert(sizeof(GuestAudioQueueInputCallbackStorage) == 72);

std::mutex extAudioFilesMutex;
std::unordered_map<u32, std::shared_ptr<ExtAudioFileEntry>> extAudioFiles;
std::atomic<u32> nextExtAudioFileToken{1};

std::mutex audioFilesMutex;
std::unordered_map<u32, std::shared_ptr<AudioFileEntry>> audioFiles;
std::atomic<u32> nextAudioFileToken{1};

std::mutex audioConvertersMutex;
std::unordered_map<u32, std::shared_ptr<AudioConverterEntry>>
    audioConverters;
std::atomic<u32> nextAudioConverterToken{1};

std::mutex audioQueuesMutex;
std::unordered_map<u32, std::shared_ptr<AudioQueueEntry>> audioQueues;
std::vector<std::shared_ptr<AudioQueueEntry>> quarantinedAudioQueues;
std::atomic<u32> nextAudioQueueToken{1};
std::mutex audioQueuePropertyListenersMutex;
std::unordered_map<uintptr_t,
    std::shared_ptr<AudioQueuePropertyListenerEntry>>
    audioQueuePropertyListeners;
uintptr_t nextAudioQueuePropertyListenerCookie = 1;
thread_local std::unordered_map<u32, u32>
    audioQueueGuestCallbacksOnCurrentThread;

std::mutex remoteIOOutputsMutex;
std::unordered_map<u32, std::shared_ptr<RemoteIOOutputEntry>>
    remoteIOOutputs;
std::vector<std::shared_ptr<RemoteIOOutputEntry>>
    quarantinedRemoteIOOutputs;
std::atomic<u32> nextRemoteIOOutputToken{1};

bool ReadAudioToolboxCall(u32 guestAddress, LC32AudioToolboxCall &call) {
    struct {
        u32 version;
        u32 slotCount;
    } header = {};
    if(!guestAddress ||
       Dynarmic_mem_1read(guestAddress, sizeof(header),
           reinterpret_cast<char *>(&header)) != 0 ||
       header.version != LC32AudioToolboxABIVersion ||
       header.slotCount > LC32AudioToolboxMaxSlots) {
        return false;
    }
    call = {};
    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    const uint64_t slotsAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32AudioToolboxCall, slots);
    if(slotsAddress > UINT32_MAX ||
       slotsAddress + byteCount > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    return !byteCount || Dynarmic_mem_1read(
        static_cast<u32>(slotsAddress), byteCount,
        reinterpret_cast<char *>(call.slots)) == 0;
}

bool RequireSlots(const LC32AudioToolboxCall &call, u32 count) {
    return call.slotCount == count;
}

u32 SlotU32(const LC32AudioToolboxCall &call, size_t index) {
    return static_cast<u32>(call.slots[index]);
}

template<typename T>
T SlotHostObject(const LC32AudioToolboxCall &call, size_t index) {
    return reinterpret_cast<T>(
        static_cast<uintptr_t>(call.slots[index]));
}

bool ReadGuestU32(u32 address, u32 &value) {
    return address && address <= UINT32_MAX - sizeof(value) + 1 &&
        Dynarmic_mem_1read(address, sizeof(value),
        reinterpret_cast<char *>(&value)) == 0;
}

bool WriteGuestU32(u32 address, u32 value) {
    return address && address <= UINT32_MAX - sizeof(value) + 1 &&
        Dynarmic_mem_1write(address, sizeof(value),
        reinterpret_cast<char *>(&value)) == 0;
}

bool ReadGuestBytes(u32 address, size_t byteCount, void *bytes) {
    if(!byteCount) return true;
    return address && bytes &&
        static_cast<uint64_t>(address) + byteCount <=
            static_cast<uint64_t>(UINT32_MAX) + 1 &&
        Dynarmic_mem_1read(address, byteCount,
            reinterpret_cast<char *>(bytes)) == 0;
}

bool WriteGuestBytes(u32 address, size_t byteCount, const void *bytes) {
    if(!byteCount) return true;
    return address && bytes &&
        static_cast<uint64_t>(address) + byteCount <=
            static_cast<uint64_t>(UINT32_MAX) + 1 &&
        Dynarmic_mem_1write(address, byteCount,
            const_cast<char *>(reinterpret_cast<const char *>(bytes))) == 0;
}

u32 AllocateGuestCallbackBytes(u32 byteCount) {
    if(!byteCount || !Dynarmic_guest_thread_is_registered()) return 0;
    static std::atomic<u32> guestMallocFunction{0};
    u32 function = guestMallocFunction.load(std::memory_order_acquire);
    if(!function) {
        const u32 resolved = guest_dlsym("malloc");
        if(!resolved) return 0;
        if(guestMallocFunction.compare_exchange_strong(function, resolved,
                std::memory_order_release, std::memory_order_acquire)) {
            function = resolved;
        }
    }
    u32 arguments[] = {byteCount};
    return static_cast<u32>(LC32InvokeGuestC(
        function, false, 1, arguments));
}

class GuestAudioFileCallbackStorage {
public:
    explicit GuestAudioFileCallbackStorage(u32 payloadBytes) {
        const uint64_t alignedPayload =
            (static_cast<uint64_t>(payloadBytes) + 7u) & ~uint64_t{7};
        const uint64_t totalBytes = alignedPayload + sizeof(uint64_t);
        if(totalBytes > UINT32_MAX) return;

        allocation_ = AllocateGuestCallbackBytes(
            static_cast<u32>(totalBytes));
        if(!allocation_ ||
           static_cast<uint64_t>(allocation_) + totalBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1) {
            if(allocation_) guest_free(allocation_);
            allocation_ = 0;
            return;
        }
        payload_ = allocation_;
        actualCount_ = static_cast<u32>(
            static_cast<uint64_t>(allocation_) + alignedPayload);
        if(!WriteGuestU32(actualCount_, 0)) {
            guest_free(allocation_);
            allocation_ = 0;
            payload_ = 0;
            actualCount_ = 0;
        }
    }

    ~GuestAudioFileCallbackStorage() {
        if(allocation_ && Dynarmic_guest_thread_is_registered())
            guest_free(allocation_);
    }

    explicit operator bool() const { return allocation_ != 0; }
    u32 payload() const { return payload_; }
    u32 actualCount() const { return actualCount_; }

private:
    u32 allocation_ = 0;
    u32 payload_ = 0;
    u32 actualCount_ = 0;
};

class GuestAudioConverterCallbackStorage {
public:
    static constexpr u32 kPacketCountOffset = 0;
    static constexpr u32 kPacketDescriptionsOffset = sizeof(u32);
    static constexpr u32 kAudioBufferListOffset = 2 * sizeof(u32);
    static constexpr u32 kAudioBufferListBytes = sizeof(u32) +
        kMaximumAudioBuffers * sizeof(GuestAudioBuffer);
    static constexpr u32 kTotalBytes =
        kAudioBufferListOffset + kAudioBufferListBytes;

    GuestAudioConverterCallbackStorage() {
        allocation_ = AllocateGuestCallbackBytes(kTotalBytes);
        if(!allocation_ ||
           static_cast<uint64_t>(allocation_) + kTotalBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1) {
            if(allocation_) guest_free(allocation_);
            allocation_ = 0;
            return;
        }

        std::array<uint8_t, kTotalBytes> zero = {};
        if(!WriteGuestBytes(allocation_, zero.size(), zero.data())) {
            guest_free(allocation_);
            allocation_ = 0;
        }
    }

    ~GuestAudioConverterCallbackStorage() {
        if(allocation_ && Dynarmic_guest_thread_is_registered())
            guest_free(allocation_);
    }

    explicit operator bool() const { return allocation_ != 0; }
    u32 packetCount() const {
        return allocation_ + kPacketCountOffset;
    }
    u32 packetDescriptions() const {
        return allocation_ + kPacketDescriptionsOffset;
    }
    u32 audioBufferList() const {
        return allocation_ + kAudioBufferListOffset;
    }

    bool Prepare(u32 packetCountValue,
                 const AudioBufferList *nativeBufferList) const {
        if(!nativeBufferList ||
           nativeBufferList->mNumberBuffers == 0 ||
           nativeBufferList->mNumberBuffers > kMaximumAudioBuffers) {
            return false;
        }

        std::array<GuestAudioBuffer, kMaximumAudioBuffers> buffers = {};
        for(u32 index = 0;
                index < nativeBufferList->mNumberBuffers; ++index) {
            buffers[index].channels =
                nativeBufferList->mBuffers[index].mNumberChannels;
        }
        return WriteGuestU32(packetCount(), packetCountValue) &&
            WriteGuestU32(packetDescriptions(), 0) &&
            WriteGuestU32(audioBufferList(),
                nativeBufferList->mNumberBuffers) &&
            WriteGuestBytes(audioBufferList() + sizeof(u32),
                nativeBufferList->mNumberBuffers * sizeof(GuestAudioBuffer),
                buffers.data());
    }

private:
    u32 allocation_ = 0;
};

struct AudioConverterInputContext {
    u32 guestConverter = 0;
    u32 guestCallback = 0;
    u32 guestUserData = 0;
    u32 inputBytesPerPacket = 0;
    GuestAudioConverterCallbackStorage *storage = nullptr;
    std::vector<std::vector<uint8_t>> *audioStorage = nullptr;
    std::vector<AudioStreamPacketDescription> *packetDescriptions = nullptr;
};

OSStatus AudioConverterInputCallbackBridge(
        AudioConverterRef, UInt32 *ioNumberDataPackets,
        AudioBufferList *ioData,
        AudioStreamPacketDescription **outDataPacketDescription,
        void *rawContext) noexcept {
    if(outDataPacketDescription) *outDataPacketDescription = nullptr;
    AudioConverterInputContext *context =
        static_cast<AudioConverterInputContext *>(rawContext);
    if(!context || !context->guestCallback || !context->storage ||
       !*context->storage || !ioNumberDataPackets || !ioData ||
       !context->audioStorage || !context->packetDescriptions ||
       !Dynarmic_guest_thread_is_registered()) {
        if(ioNumberDataPackets) *ioNumberDataPackets = 0;
        return kAudio_ParamError;
    }

    try {
        const u32 requestedPackets = *ioNumberDataPackets;
        const u32 nativeBufferCapacity = ioData->mNumberBuffers;
        *ioNumberDataPackets = 0;
        context->audioStorage->clear();
        context->packetDescriptions->clear();
        if(nativeBufferCapacity == 0 ||
           nativeBufferCapacity > kMaximumAudioBuffers ||
           !context->storage->Prepare(requestedPackets, ioData))
            return kAudio_ParamError;

        u32 arguments[] = {
            context->guestConverter,
            context->storage->packetCount(),
            context->storage->audioBufferList(),
            outDataPacketDescription
                ? context->storage->packetDescriptions() : 0,
            context->guestUserData,
        };
        const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
            context->guestCallback, false,
            sizeof(arguments) / sizeof(arguments[0]), arguments));

        u32 returnedPackets = 0;
        if(!ReadGuestU32(context->storage->packetCount(),
                returnedPackets) ||
           returnedPackets > kMaximumAudioBytes) {
            return kAudio_ParamError;
        }
        if(status != noErr) return status;

        u32 bufferCount = 0;
        if(!ReadGuestU32(context->storage->audioBufferList(),
                bufferCount) ||
           bufferCount > nativeBufferCapacity ||
           bufferCount > kMaximumAudioBuffers ||
           (returnedPackets && bufferCount == 0)) {
            return kAudio_ParamError;
        }
        ioData->mNumberBuffers = bufferCount;
        if(bufferCount) {
            std::vector<GuestAudioBuffer> guestBuffers(bufferCount);
            const u32 guestBuffersAddress =
                context->storage->audioBufferList() + sizeof(u32);
            if(!ReadGuestBytes(guestBuffersAddress,
                    guestBuffers.size() * sizeof(GuestAudioBuffer),
                    guestBuffers.data())) {
                return kAudio_ParamError;
            }

            size_t totalBytes = 0;
            context->audioStorage->resize(bufferCount);
            for(u32 index = 0; index < bufferCount; ++index) {
                const GuestAudioBuffer &guest = guestBuffers[index];
                if(guest.byteSize > kMaximumAudioBytes - totalBytes ||
                   (guest.byteSize && (!guest.data ||
                    static_cast<uint64_t>(guest.data) + guest.byteSize >
                        static_cast<uint64_t>(UINT32_MAX) + 1))) {
                    return kAudio_ParamError;
                }
                totalBytes += guest.byteSize;
                (*context->audioStorage)[index].resize(guest.byteSize);
                if(guest.byteSize && !ReadGuestBytes(
                        guest.data, guest.byteSize,
                        (*context->audioStorage)[index].data())) {
                    return kAudio_ParamError;
                }
                ioData->mBuffers[index].mNumberChannels = guest.channels;
                ioData->mBuffers[index].mDataByteSize = guest.byteSize;
                ioData->mBuffers[index].mData = guest.byteSize
                    ? (*context->audioStorage)[index].data() : nullptr;
            }
        }

        u32 guestPacketDescriptions = 0;
        if(!ReadGuestU32(context->storage->packetDescriptions(),
                guestPacketDescriptions)) {
            return kAudio_ParamError;
        }
        if(outDataPacketDescription && returnedPackets &&
           !guestPacketDescriptions && context->inputBytesPerPacket == 0) {
            return kAudio_ParamError;
        }
        if(guestPacketDescriptions && returnedPackets) {
            if(returnedPackets >
                    kMaximumAudioBytes /
                        sizeof(AudioStreamPacketDescription)) {
                return kAudio_ParamError;
            }
            context->packetDescriptions->resize(returnedPackets);
            if(!ReadGuestBytes(guestPacketDescriptions,
                    context->packetDescriptions->size() *
                        sizeof(AudioStreamPacketDescription),
                    context->packetDescriptions->data())) {
                return kAudio_ParamError;
            }
            if(outDataPacketDescription) {
                *outDataPacketDescription =
                    context->packetDescriptions->data();
            }
        }
        *ioNumberDataPackets = returnedPackets;
        return noErr;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    } catch(...) {
        return kAudio_ParamError;
    }
}

OSStatus AudioFileReadCallbackBridge(
        void *rawContext, SInt64 position, UInt32 requestCount,
        void *buffer, UInt32 *actualCount) {
    if(actualCount) *actualCount = 0;
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestReadFunction || !actualCount ||
       (requestCount && !buffer) || requestCount > kMaximumAudioBytes ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }

    GuestAudioFileCallbackStorage storage(requestCount);
    if(!storage) return kAudio_MemFullError;
    const uint64_t positionBits = static_cast<uint64_t>(position);
    /* Darwin's ARM32 ABI packs the SInt64 second argument into r1:r2.
     * requestCount then occupies r3 and the pointer arguments start on the
     * stack. This differs from the 8-byte core-register alignment used by
     * generic AAPCS32 implementations. */
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(positionBits),
        static_cast<u32>(positionBits >> 32),
        requestCount,
        storage.payload(),
        storage.actualCount(),
    };
    const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestReadFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));

    u32 returnedBytes = 0;
    if(!ReadGuestU32(storage.actualCount(), returnedBytes) ||
       returnedBytes > requestCount ||
       (returnedBytes &&
        !ReadGuestBytes(storage.payload(), returnedBytes, buffer))) {
        return kAudio_ParamError;
    }
    *actualCount = returnedBytes;
    return status;
}

OSStatus AudioFileWriteCallbackBridge(
        void *rawContext, SInt64 position, UInt32 requestCount,
        const void *buffer, UInt32 *actualCount) {
    if(actualCount) *actualCount = 0;
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestWriteFunction || !actualCount ||
       (requestCount && !buffer) || requestCount > kMaximumAudioBytes ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }

    GuestAudioFileCallbackStorage storage(requestCount);
    if(!storage || (requestCount &&
            !WriteGuestBytes(storage.payload(), requestCount, buffer))) {
        return kAudio_MemFullError;
    }
    const uint64_t positionBits = static_cast<uint64_t>(position);
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(positionBits),
        static_cast<u32>(positionBits >> 32),
        requestCount,
        storage.payload(),
        storage.actualCount(),
    };
    const OSStatus status = static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestWriteFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));

    u32 returnedBytes = 0;
    if(!ReadGuestU32(storage.actualCount(), returnedBytes) ||
       returnedBytes > requestCount) {
        return kAudio_ParamError;
    }
    *actualCount = returnedBytes;
    return status;
}

SInt64 AudioFileGetSizeCallbackBridge(void *rawContext) {
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestGetSizeFunction ||
       !Dynarmic_guest_thread_is_registered()) {
        return -1;
    }
    u32 arguments[] = {context->guestClientData};
    return static_cast<SInt64>(LC32InvokeGuestC(
        context->guestGetSizeFunction, true, 1, arguments));
}

OSStatus AudioFileSetSizeCallbackBridge(void *rawContext, SInt64 size) {
    AudioFileCallbackContext *context =
        static_cast<AudioFileCallbackContext *>(rawContext);
    if(!context || !context->guestSetSizeFunction ||
       !Dynarmic_guest_thread_is_registered()) {
        return kAudio_ParamError;
    }
    const uint64_t sizeBits = static_cast<uint64_t>(size);
    u32 arguments[] = {
        context->guestClientData,
        static_cast<u32>(sizeBits),
        static_cast<u32>(sizeBits >> 32),
    };
    return static_cast<OSStatus>(LC32InvokeGuestC(
        context->guestSetSizeFunction, false,
        sizeof(arguments) / sizeof(arguments[0]), arguments));
}

bool InvokeGuestAudioQueueFunction(u32 function, const u32 *arguments,
                                   size_t argumentCount) {
    if(!function || !arguments || argumentCount == 0 ||
       argumentCount > LC32_GUEST_BLOCK_CALLBACK_MAX_ARGUMENTS) {
        return false;
    }
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(function, false,
            static_cast<int>(argumentCount),
            const_cast<u32 *>(arguments));
        return true;
    }

    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = function;
    descriptor.argumentCount = static_cast<u32>(argumentCount);
    descriptor.resultKind = LC32GuestBlockValueVoid;
    for(size_t index = 0; index < argumentCount; ++index) {
        descriptor.arguments[index].kind =
            LC32GuestBlockValueUnsigned32;
        descriptor.arguments[index].value = arguments[index];
    }
    return Dynarmic_submit_guest_function_callback(&descriptor);
}

std::shared_ptr<AudioQueueEntry> FindAudioQueue(u32 token) {
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    const auto iterator = audioQueues.find(token);
    return iterator == audioQueues.end() ? nullptr : iterator->second;
}

std::shared_ptr<AudioQueueEntry> TakeAudioQueue(u32 token) {
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    const auto iterator = audioQueues.find(token);
    if(iterator == audioQueues.end()) return nullptr;
    auto entry = iterator->second;
    audioQueues.erase(iterator);
    return entry;
}

u32 AllocateAudioQueueToken() {
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextAudioQueueToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        std::lock_guard<std::mutex> lock(audioQueuesMutex);
        if(audioQueues.find(token) == audioQueues.end()) return token;
    }
    return 0;
}

bool PublishAudioQueue(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry || !entry->token || !entry->queue) return false;
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    return audioQueues.emplace(entry->token, entry).second;
}

void QuarantineAudioQueue(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(audioQueuesMutex);
    /* A failed native disposal can retain the callback context. Preserve only
     * those exceptional entries for process life; successful, quiescent
     * disposals are released normally. */
    quarantinedAudioQueues.push_back(entry);
}

std::shared_ptr<RemoteIOOutputEntry> FindRemoteIOOutput(u32 token) {
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    const auto iterator = remoteIOOutputs.find(token);
    return iterator == remoteIOOutputs.end() ? nullptr : iterator->second;
}

std::shared_ptr<RemoteIOOutputEntry> TakeRemoteIOOutput(u32 token) {
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    const auto iterator = remoteIOOutputs.find(token);
    if(iterator == remoteIOOutputs.end()) return nullptr;
    auto entry = iterator->second;
    remoteIOOutputs.erase(iterator);
    return entry;
}

u32 AllocateRemoteIOOutputToken() {
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextRemoteIOOutputToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
        if(remoteIOOutputs.find(token) == remoteIOOutputs.end())
            return token;
    }
    return 0;
}

bool PublishRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry || !entry->token || !entry->queue) return false;
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    return remoteIOOutputs.emplace(entry->token, entry).second;
}

void QuarantineRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(remoteIOOutputsMutex);
    quarantinedRemoteIOOutputs.push_back(entry);
}

bool PublishAudioQueuePropertyListener(
        const std::shared_ptr<AudioQueuePropertyListenerEntry> &listener) {
    if(!listener) return false;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    /* Never reuse a cookie. A callback delayed past removal can therefore
     * only miss this registry, never resolve to a newer listener (ABA). */
    if(!nextAudioQueuePropertyListenerCookie) return false;
    const uintptr_t cookie = nextAudioQueuePropertyListenerCookie++;
    listener->nativeCookie = cookie;
    if(audioQueuePropertyListeners.emplace(cookie, listener).second)
        return true;
    listener->nativeCookie = 0;
    return false;
}

std::shared_ptr<AudioQueuePropertyListenerEntry>
FindAudioQueuePropertyListener(uintptr_t cookie) {
    if(!cookie) return nullptr;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    const auto iterator = audioQueuePropertyListeners.find(cookie);
    return iterator == audioQueuePropertyListeners.end()
        ? nullptr : iterator->second;
}

void UnpublishAudioQueuePropertyListener(
        const std::shared_ptr<AudioQueuePropertyListenerEntry> &listener) {
    if(!listener || !listener->nativeCookie) return;
    std::lock_guard<std::mutex> lock(audioQueuePropertyListenersMutex);
    const auto iterator = audioQueuePropertyListeners.find(
        listener->nativeCookie);
    if(iterator != audioQueuePropertyListeners.end() &&
       iterator->second == listener) {
        audioQueuePropertyListeners.erase(iterator);
    }
}

void ClearAudioQueuePropertyListeners(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::vector<std::shared_ptr<AudioQueuePropertyListenerEntry>> listeners;
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        listeners.swap(entry->listeners);
    }
    for(const auto &listener : listeners) {
        if(!listener) continue;
        listener->enabled.store(false, std::memory_order_release);
        UnpublishAudioQueuePropertyListener(listener);
    }
}

class AudioQueueUse {
public:
    explicit AudioQueueUse(const std::shared_ptr<AudioQueueEntry> &entry)
        : entry_(entry) {
        Begin();
    }

    ~AudioQueueUse() {
        AudioQueueEntry *entry = entry_.get();
        if(!active_ || !entry) return;
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->activeUsers) --entry->activeUsers;
        if(entry->disposing || entry->activeUsers == 0)
            entry->stateCondition.notify_all();
    }

    explicit operator bool() const { return active_; }
    AudioQueueRef queue() const { return queue_; }

private:
    void Begin() {
        AudioQueueEntry *entry = entry_.get();
        if(!entry) return;
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->disposed.load(std::memory_order_relaxed) ||
           entry->disposing || !entry->queue) return;
        ++entry->activeUsers;
        queue_ = entry->queue;
        active_ = true;
    }

    std::shared_ptr<AudioQueueEntry> entry_;
    AudioQueueRef queue_ = nullptr;
    bool active_ = false;
};

class AudioQueueCallbackUse {
public:
    explicit AudioQueueCallbackUse(AudioQueueEntry *entry) : entry_(entry) {
        if(!entry_) return;
        std::lock_guard<std::mutex> lock(entry_->stateMutex);
        if(entry_->disposed.load(std::memory_order_relaxed) ||
           entry_->disposing || !entry_->queue) return;
        ++entry_->activeCallbacks;
        active_ = true;
    }

    ~AudioQueueCallbackUse() {
        if(!active_ || !entry_) return;
        std::lock_guard<std::mutex> lock(entry_->stateMutex);
        if(entry_->activeCallbacks) --entry_->activeCallbacks;
        entry_->stateCondition.notify_all();
    }

    explicit operator bool() const { return active_; }

private:
    AudioQueueEntry *entry_ = nullptr;
    bool active_ = false;
};

bool AudioQueueGuestCallbackIsOnCurrentThread(u32 token) {
    if(!token) return false;
    const auto iterator =
        audioQueueGuestCallbacksOnCurrentThread.find(token);
    return iterator != audioQueueGuestCallbacksOnCurrentThread.end() &&
        iterator->second != 0;
}

void ClearAudioQueueBuffers(const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    entry->buffersByGuest.clear();
    entry->buffersByNative.clear();
}

void ClearAudioQueueTimelines(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry) return;
    std::lock_guard<std::mutex> lock(entry->timelinesMutex);
    /* AudioQueueDispose owns and disposes every remaining native timeline. */
    entry->timelines.clear();
}

void MarkOutputAudioQueueBuffersAvailable(
        const std::shared_ptr<AudioQueueEntry> &entry) {
    if(!entry || entry->direction != AudioQueueDirection::Output) return;
    std::vector<std::shared_ptr<AudioQueueBufferEntry>> buffers;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        buffers.reserve(entry->buffersByGuest.size());
        for(const auto &item : entry->buffersByGuest)
            buffers.push_back(item.second);
    }
    for(const auto &buffer : buffers) {
        if(!buffer) continue;
        std::lock_guard<std::mutex> lock(buffer->stateMutex);
        buffer->outputEnqueued = false;
    }
}

void ScheduleDeferredAudioQueueControl(
        std::shared_ptr<AudioQueueEntry> entry,
        Boolean immediate, bool reset = false) {
    dispatch_async(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        {
            std::unique_lock<std::mutex> lock(entry->stateMutex);
            entry->stateCondition.wait(lock, [&] {
                return entry->activeCallbacks == 0 ||
                    entry->disposed.load(std::memory_order_relaxed) ||
                    entry->disposing;
            });
            if(entry->disposed.load(std::memory_order_relaxed) ||
               entry->disposing) return;
        }

        AudioQueueUse queueUse(entry);
        if(!queueUse) return;
        const OSStatus status = reset ? AudioQueueReset(queueUse.queue())
            : AudioQueueStop(queueUse.queue(), immediate);
        if(status == noErr && immediate && !reset)
            MarkOutputAudioQueueBuffersAvailable(entry);
        if(status != noErr) {
            fprintf(stderr,
                "LC32: deferred AudioQueue%s failed with status %d\n",
                reset ? "Reset" : "Stop", static_cast<int>(status));
        }
    });
}

void ScheduleDeferredAudioQueueDispose(
        std::shared_ptr<AudioQueueEntry> entry,
        Boolean immediate, u32 guestCleanupThunk) {
    dispatch_async(dispatch_get_global_queue(
            DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        AudioQueueRef queue = nullptr;
        {
            std::unique_lock<std::mutex> lock(entry->stateMutex);
            entry->stateCondition.wait(lock, [&] {
                return entry->activeCallbacks == 0 &&
                    entry->activeUsers == 0;
            });
            queue = entry->queue;
        }

        ClearAudioQueuePropertyListeners(entry);
        const OSStatus status = queue
            ? AudioQueueDispose(queue, immediate)
            : kAudio_ParamError;
        ClearAudioQueueTimelines(entry);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->queue = nullptr;
        }
        ClearAudioQueueBuffers(entry);
        const u32 cleanupArguments[] = { entry->token };
        if(!InvokeGuestAudioQueueFunction(guestCleanupThunk,
                cleanupArguments,
                sizeof(cleanupArguments) / sizeof(cleanupArguments[0]))) {
            fprintf(stderr,
                "LC32: could not release deferred guest AudioQueue "
                "allocations for queue 0x%x\n", entry->token);
        }
        if(status != noErr) {
            fprintf(stderr,
                "LC32: deferred AudioQueueDispose failed with status %d\n",
                static_cast<int>(status));
            QuarantineAudioQueue(entry);
        }
    });
}

std::shared_ptr<AudioQueueBufferEntry> FindAudioQueueBuffer(
        const std::shared_ptr<AudioQueueEntry> &entry, u32 guestBuffer) {
    if(!entry) return nullptr;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    const auto iterator = entry->buffersByGuest.find(guestBuffer);
    return iterator == entry->buffersByGuest.end()
        ? nullptr : iterator->second;
}

void AudioQueueInputCallbackBridge(
        void *rawEntry, AudioQueueRef, AudioQueueBufferRef nativeBuffer,
        const AudioTimeStamp *startTime, UInt32 packetCount,
        const AudioStreamPacketDescription *packetDescriptions) {
    AudioQueueEntry *entry = static_cast<AudioQueueEntry *>(rawEntry);
    if(!entry || !nativeBuffer) return;
    AudioQueueCallbackUse callbackUse(entry);
    if(!callbackUse) return;

    std::shared_ptr<AudioQueueBufferEntry> buffer;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        const auto iterator = entry->buffersByNative.find(nativeBuffer);
        if(iterator == entry->buffersByNative.end()) return;
        buffer = iterator->second;
    }
    if(!buffer || nativeBuffer->mAudioDataByteSize >
            buffer->audioDataCapacity) {
        fprintf(stderr,
            "LC32: AudioQueue input callback exceeded guest buffer "
            "capacity (bytes=%u/%u)\n",
            nativeBuffer->mAudioDataByteSize, buffer->audioDataCapacity);
        return;
    }

    if(nativeBuffer->mAudioDataByteSize &&
       !WriteGuestBytes(buffer->guestAudioData,
            nativeBuffer->mAudioDataByteSize, nativeBuffer->mAudioData)) {
        fprintf(stderr,
            "LC32: could not copy AudioQueue input data to guest buffer "
            "0x%x\n", buffer->guestBuffer);
        return;
    }
    const AudioStreamPacketDescription *descriptions = packetDescriptions
        ? packetDescriptions : nativeBuffer->mPacketDescriptions;
    if(descriptions && packetCount > buffer->packetDescriptionCapacity) {
        fprintf(stderr,
            "LC32: AudioQueue input callback exceeded guest packet "
            "capacity (packets=%u/%u)\n", packetCount,
            buffer->packetDescriptionCapacity);
        return;
    }
    if(descriptions && packetCount &&
       !WriteGuestBytes(buffer->guestPacketDescriptions,
            static_cast<size_t>(packetCount) *
                sizeof(AudioStreamPacketDescription), descriptions)) {
        fprintf(stderr,
            "LC32: could not copy AudioQueue packet descriptions to "
            "guest buffer 0x%x\n", buffer->guestBuffer);
        return;
    }
    if(!WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, audioDataByteSize),
            nativeBuffer->mAudioDataByteSize) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, packetDescriptionCount),
            descriptions ? packetCount : 0)) {
        return;
    }

    GuestAudioQueueInputCallbackStorage storage = {};
    if(startTime) storage.timeStamp = *startTime;
    storage.packetCount = packetCount;
    storage.packetDescriptions = descriptions && packetCount
        ? buffer->guestPacketDescriptions : 0;
    if(!WriteGuestBytes(buffer->guestCallbackStorage,
            sizeof(storage), &storage)) {
        return;
    }

    const u32 arguments[] = {
        entry->guestCallback,
        entry->guestUserData,
        entry->token,
        buffer->guestBuffer,
        buffer->guestCallbackStorage,
    };
    if(!InvokeGuestAudioQueueFunction(
            entry->guestCallbackThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue input callback 0x%x\n",
            entry->guestCallback);
    }
}

void AudioQueueOutputCallbackBridge(
        void *rawEntry, AudioQueueRef, AudioQueueBufferRef nativeBuffer) {
    AudioQueueEntry *entry = static_cast<AudioQueueEntry *>(rawEntry);
    if(!entry || !nativeBuffer) return;
    AudioQueueCallbackUse callbackUse(entry);
    if(!callbackUse) return;

    std::shared_ptr<AudioQueueBufferEntry> buffer;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        const auto iterator = entry->buffersByNative.find(nativeBuffer);
        if(iterator == entry->buffersByNative.end()) return;
        buffer = iterator->second;
    }
    if(!buffer) return;
    {
        std::lock_guard<std::mutex> lock(buffer->stateMutex);
        buffer->outputEnqueued = false;
    }

    const u32 arguments[] = {
        entry->guestCallback,
        entry->guestUserData,
        entry->token,
        buffer->guestBuffer,
    };
    if(!InvokeGuestAudioQueueFunction(
            entry->guestCallbackThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue output callback 0x%x\n",
            entry->guestCallback);
    }
}

void AudioQueuePropertyListenerBridge(
        void *rawListener, AudioQueueRef,
        AudioQueuePropertyID property) {
    auto listener = FindAudioQueuePropertyListener(
        reinterpret_cast<uintptr_t>(rawListener));
    if(!listener || !listener->enabled.load(std::memory_order_acquire) ||
       property != listener->property) {
        return;
    }

    auto entry = listener->queueEntry.lock();
    AudioQueueCallbackUse callbackUse(entry.get());
    if(!callbackUse ||
       !listener->enabled.load(std::memory_order_acquire)) {
        return;
    }

    const u32 arguments[] = {
        listener->guestCallback,
        listener->guestUserData,
        entry->token,
        property,
    };
    if(!InvokeGuestAudioQueueFunction(
            listener->guestCallbackThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioQueue property callback 0x%x\n",
            listener->guestCallback);
    }
}

bool IsRawExtAudioFileProperty(ExtAudioFilePropertyID property) {
    switch(property) {
        case kExtAudioFileProperty_FileDataFormat:
        case kExtAudioFileProperty_FileChannelLayout:
        case kExtAudioFileProperty_ClientDataFormat:
        case kExtAudioFileProperty_ClientChannelLayout:
        case kExtAudioFileProperty_CodecManufacturer:
        case kExtAudioFileProperty_FileMaxPacketSize:
        case kExtAudioFileProperty_ClientMaxPacketSize:
        case kExtAudioFileProperty_FileLengthFrames:
        case kExtAudioFileProperty_IOBufferSizeBytes:
        case kExtAudioFileProperty_PacketTable:
            return true;
        default:
            return false;
    }
}

bool IsAudioSessionObjectProperty(AudioSessionPropertyID property) {
    switch(property) {
        case kAudioSessionProperty_AudioRoute:
        case kAudioSessionProperty_InputSources:
        case kAudioSessionProperty_OutputDestinations:
        case kAudioSessionProperty_InputSource:
        case kAudioSessionProperty_OutputDestination:
        case kAudioSessionProperty_AudioRouteDescription:
            return true;
        default:
            return false;
    }
}

std::once_flag nativeAudioSessionInitializationOnce;
OSStatus nativeAudioSessionInitializationStatus =
    kAudioSessionInitializationError;
std::atomic<u32> otherMixableAudioShouldDuck{0};

struct AudioSessionInterruptionListenerEntry {
    u32 guestCallback = 0;
    u32 guestThunk = 0;
    u32 guestClientData = 0;
};

struct AudioSessionPropertyListenerEntry {
    AudioSessionPropertyID propertyID = 0;
    u32 guestCallback = 0;
    u32 guestThunk = 0;
    u32 guestClientData = 0;
};

std::mutex audioSessionListenersMutex;
AudioSessionInterruptionListenerEntry audioSessionInterruptionListener;
std::vector<AudioSessionPropertyListenerEntry> audioSessionPropertyListeners;
std::once_flag audioSessionObserverOnce;

void DispatchAudioSessionInterruptionNotification(NSNotification *notification) {
    AudioSessionInterruptionListenerEntry entry;
    {
        std::lock_guard<std::mutex> lock(audioSessionListenersMutex);
        entry = audioSessionInterruptionListener;
    }
    if(!entry.guestCallback || !entry.guestThunk) return;
    u32 state = kAudioSessionBeginInterruption;
    NSDictionary *info = notification.userInfo;
    if(info) {
        static NSString *typeKey = nil;
        static dispatch_once_t keyOnce;
        dispatch_once(&keyOnce, ^{
            id *sym = reinterpret_cast<id *>(
                dlsym(RTLD_DEFAULT, "AVAudioSessionInterruptionTypeKey"));
            typeKey = (sym && *sym) ? (NSString *)*sym
                                    : @"AVAudioSessionInterruptionTypeKey";
        });
        id value = info[typeKey];
        if([value respondsToSelector:@selector(unsignedIntegerValue)]) {
            const NSUInteger rawType =
                reinterpret_cast<NSUInteger (*)(id, SEL)>(objc_msgSend)(
                    value, @selector(unsignedIntegerValue));
            state = (rawType == 0)
                ? kAudioSessionEndInterruption
                : kAudioSessionBeginInterruption;
        }
    }
    const u32 arguments[] = {
        entry.guestCallback,
        entry.guestClientData,
        state,
    };
    (void)InvokeGuestAudioQueueFunction(
        entry.guestThunk, arguments,
        sizeof(arguments) / sizeof(arguments[0]));
}

void DispatchAudioSessionRouteChangeNotification(NSNotification *notification) {
    std::vector<AudioSessionPropertyListenerEntry> snapshot;
    {
        std::lock_guard<std::mutex> lock(audioSessionListenersMutex);
        for(const auto &entry : audioSessionPropertyListeners) {
            if(entry.propertyID == kAudioSessionProperty_AudioRouteChange &&
               entry.guestCallback && entry.guestThunk) {
                snapshot.push_back(entry);
            }
        }
    }
    if(snapshot.empty()) return;
    u32 reason = 0;
    NSDictionary *info = notification ? notification.userInfo : nil;
    if(info) {
        static NSString *reasonKey = nil;
        static dispatch_once_t keyOnce;
        dispatch_once(&keyOnce, ^{
            id *sym = reinterpret_cast<id *>(
                dlsym(RTLD_DEFAULT, "AVAudioSessionRouteChangeReasonKey"));
            reasonKey = (sym && *sym) ? (NSString *)*sym
                                      : @"AVAudioSessionRouteChangeReasonKey";
        });
        id value = info[reasonKey];
        if([value respondsToSelector:@selector(unsignedIntegerValue)]) {
            reason = static_cast<u32>(
                reinterpret_cast<NSUInteger (*)(id, SEL)>(objc_msgSend)(
                    value, @selector(unsignedIntegerValue)));
        }
    }
    for(const auto &entry : snapshot) {
        const u32 arguments[] = {
            entry.guestCallback,
            entry.guestClientData,
            kAudioSessionProperty_AudioRouteChange,
            reason,
        };
        (void)InvokeGuestAudioQueueFunction(
            entry.guestThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]));
    }
}

void EnsureAudioSessionObserversInstalled();

OSStatus DispatchAudioSessionSetInterruptionListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    {
        std::lock_guard<std::mutex> lock(audioSessionListenersMutex);
        audioSessionInterruptionListener.guestCallback = SlotU32(call, 0);
        audioSessionInterruptionListener.guestThunk = SlotU32(call, 1);
        audioSessionInterruptionListener.guestClientData = SlotU32(call, 2);
    }
    EnsureAudioSessionObserversInstalled();
    return noErr;
}

OSStatus DispatchAudioSessionAddPropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioSessionPropertyID propertyID = SlotU32(call, 0);
    const u32 guestCallback = SlotU32(call, 1);
    const u32 guestThunk = SlotU32(call, 2);
    const u32 guestClientData = SlotU32(call, 3);
    if(!guestCallback || !guestThunk) return kAudio_ParamError;
    {
        std::lock_guard<std::mutex> lock(audioSessionListenersMutex);
        audioSessionPropertyListeners.push_back(
            {propertyID, guestCallback, guestThunk, guestClientData});
    }
    EnsureAudioSessionObserversInstalled();
    return noErr;
}

OSStatus DispatchAudioSessionRemovePropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioSessionPropertyID propertyID = SlotU32(call, 0);
    const u32 guestCallback = SlotU32(call, 1);
    const u32 guestClientData = SlotU32(call, 2);
    const bool matchUserData = SlotU32(call, 3) != 0;
    std::lock_guard<std::mutex> lock(audioSessionListenersMutex);
    std::vector<AudioSessionPropertyListenerEntry> kept;
    kept.reserve(audioSessionPropertyListeners.size());
    for(const auto &entry : audioSessionPropertyListeners) {
        if(entry.propertyID != propertyID) {
            kept.push_back(entry);
            continue;
        }
        if(guestCallback == 0) continue;
        if(entry.guestCallback != guestCallback) {
            kept.push_back(entry);
            continue;
        }
        if(matchUserData && entry.guestClientData != guestClientData) {
            kept.push_back(entry);
            continue;
        }
    }
    audioSessionPropertyListeners.swap(kept);
    return noErr;
}

OSStatus EnsureNativeAudioSessionInitialized() {
    std::call_once(nativeAudioSessionInitializationOnce, [] {
        OSStatus status = AudioSessionInitialize(
            nullptr, nullptr, nullptr, nullptr);
        /*
         * LiveContainer or an Objective-C AVAudioSession user may have already
         * initialized the process-wide legacy session. It is still usable by
         * the forwarded C API in that case.
         */
        if(status == kAudioSessionAlreadyInitialized) status = noErr;
        nativeAudioSessionInitializationStatus = status;
    });
    return nativeAudioSessionInitializationStatus;
}

id SharedAVAudioSession();

std::mutex gAudioSessionBridgeMutex;
uint32_t gLegacyAudioSessionCategory = 0x736F6C6Fu; /* 'solo' */
NSUInteger gLegacyAudioSessionOptions = 0;

std::mutex gActiveAudioPlayersMutex;
NSHashTable *gActiveAudioPlayers = nil;
BOOL (*gOriginalAVAudioPlayerPlay)(id, SEL) = nullptr;
BOOL (*gOriginalAVAudioPlayerPlayAtTime)(id, SEL, NSTimeInterval) = nullptr;

bool HasHostMicrophoneUsageDescription() {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    id description = info[@"NSMicrophoneUsageDescription"];
    if([description isKindOfClass:NSString.class] &&
       [(NSString *)description length] > 0) {
        return true;
    }
    id localized = [NSBundle.mainBundle
        objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"];
    return [localized isKindOfClass:NSString.class] &&
           [(NSString *)localized length] > 0;
}

void RecordActiveAVAudioPlayer(id player) {
    if(!player) return;
    std::lock_guard<std::mutex> lock(gActiveAudioPlayersMutex);
    if(!gActiveAudioPlayers) {
        gActiveAudioPlayers = [[NSHashTable alloc]
            initWithOptions:(NSPointerFunctionsWeakMemory |
                             NSPointerFunctionsObjectPointerPersonality)
                   capacity:16];
    }
    [gActiveAudioPlayers addObject:player];
}

BOOL TrackedAVAudioPlayerPlay(id self, SEL _cmd) {
    RecordActiveAVAudioPlayer(self);
    return gOriginalAVAudioPlayerPlay
        ? gOriginalAVAudioPlayerPlay(self, _cmd) : NO;
}

BOOL TrackedAVAudioPlayerPlayAtTime(id self, SEL _cmd, NSTimeInterval time) {
    RecordActiveAVAudioPlayer(self);
    return gOriginalAVAudioPlayerPlayAtTime
        ? gOriginalAVAudioPlayerPlayAtTime(self, _cmd, time) : NO;
}

void EnsureAVAudioPlayerTrackingInstalled() {
    static std::atomic<bool> installed{false};
    if(installed.load(std::memory_order_acquire)) return;
    Class cls = NSClassFromString(@"AVAudioPlayer");
    if(!cls) return;
    std::lock_guard<std::mutex> lock(gActiveAudioPlayersMutex);
    if(installed.load(std::memory_order_relaxed)) return;
    Method playMethod = class_getInstanceMethod(cls, sel_registerName("play"));
    if(playMethod) {
        gOriginalAVAudioPlayerPlay = reinterpret_cast<BOOL (*)(id, SEL)>(
            method_getImplementation(playMethod));
        method_setImplementation(playMethod,
            reinterpret_cast<IMP>(TrackedAVAudioPlayerPlay));
    }
    Method playAtTimeMethod =
        class_getInstanceMethod(cls, sel_registerName("playAtTime:"));
    if(playAtTimeMethod) {
        gOriginalAVAudioPlayerPlayAtTime =
            reinterpret_cast<BOOL (*)(id, SEL, NSTimeInterval)>(
                method_getImplementation(playAtTimeMethod));
        method_setImplementation(playAtTimeMethod,
            reinterpret_cast<IMP>(TrackedAVAudioPlayerPlayAtTime));
    }
    installed.store(true, std::memory_order_release);
}

void StopActiveGuestAudioPlayers() {
    NSArray *snapshot = nil;
    {
        std::lock_guard<std::mutex> lock(gActiveAudioPlayersMutex);
        if(gActiveAudioPlayers) {
            snapshot = [gActiveAudioPlayers allObjects];
            [gActiveAudioPlayers removeAllObjects];
        }
    }
    SEL isPlayingSel = sel_registerName("isPlaying");
    SEL stopSel = sel_registerName("stop");
    for(id player in snapshot) {
        if([player respondsToSelector:isPlayingSel] &&
           [player respondsToSelector:stopSel]) {
            const BOOL playing =
                reinterpret_cast<BOOL (*)(id, SEL)>(objc_msgSend)(
                    player, isPlayingSel);
            if(playing) {
                reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(
                    player, stopSel);
            }
        }
    }
}

extern "C" __attribute__((visibility("default")))
void LC32StopPlayingGuestAVAudioPlayersBeforeDeactivation(void) {
    StopActiveGuestAudioPlayers();
}

NSString *AVCategoryForLegacyCategory(uint32_t category, bool *needsMic) {
    if(needsMic) *needsMic = false;
    switch(category) {
        case 0x616D6269u: /* 'ambi' AmbientSound */
            return @"AVAudioSessionCategoryAmbient";
        case 0x736F6C6Fu: /* 'solo' SoloAmbientSound */
            return @"AVAudioSessionCategorySoloAmbient";
        case 0x6D656469u: /* 'medi' MediaPlayback */
            return @"AVAudioSessionCategoryPlayback";
        case 0x72656361u: /* 'reca' RecordAudio */
            if(needsMic) *needsMic = true;
            return @"AVAudioSessionCategoryRecord";
        case 0x706C6172u: /* 'plar' PlayAndRecord */
            if(needsMic) *needsMic = true;
            return @"AVAudioSessionCategoryPlayAndRecord";
        case 0x6D707274u: /* 'mprt' MultiRoute */
            return @"AVAudioSessionCategoryMultiRoute";
        case 0x61707263u: /* 'aprc' AudioProcessing */
            return @"AVAudioSessionCategoryAmbient";
        default:
            return nil;
    }
}

OSStatus ApplyBridgedAVAudioSessionCategory() {
    id session = SharedAVAudioSession();
    if(!session) return kAudioSessionUnsupportedPropertyError;
    uint32_t legacyCategory = 0;
    NSUInteger options = 0;
    {
        std::lock_guard<std::mutex> lock(gAudioSessionBridgeMutex);
        legacyCategory = gLegacyAudioSessionCategory;
        options = gLegacyAudioSessionOptions;
    }
    bool needsMic = false;
    NSString *category = AVCategoryForLegacyCategory(legacyCategory, &needsMic);
    if(!category) return noErr;
    if(needsMic && !HasHostMicrophoneUsageDescription()) {
        // Avoid TCC crash when the host bundle lacks NSMicrophoneUsageDescription.
        if(legacyCategory == 0x706C6172u /* 'plar' */) {
            category = @"AVAudioSessionCategoryPlayback";
        } else {
            return noErr;
        }
    }
    SEL setCatOptsSel = sel_registerName("setCategory:withOptions:error:");
    SEL setCatSel = sel_registerName("setCategory:error:");
    NSError *error = nil;
    BOOL ok = NO;
    if([session respondsToSelector:setCatOptsSel]) {
        ok = reinterpret_cast<BOOL (*)(id, SEL, NSString *, NSUInteger, NSError **)>(
            objc_msgSend)(session, setCatOptsSel, category, options, &error);
    } else if([session respondsToSelector:setCatSel]) {
        ok = reinterpret_cast<BOOL (*)(id, SEL, NSString *, NSError **)>(
            objc_msgSend)(session, setCatSel, category, &error);
    } else {
        return kAudioSessionUnsupportedPropertyError;
    }
    return ok ? noErr : (error ? static_cast<OSStatus>(error.code)
                               : kAudioSessionUnspecifiedError);
}

OSStatus SetNativeAudioSessionActive(BOOL active) {
    EnsureAVAudioPlayerTrackingInstalled();
    if(!active) {
        // Stop active guest AVAudioPlayer instances before deactivating
        // the shared session (avoids Dungeon Defenders 2 deactivation failure).
        StopActiveGuestAudioPlayers();
    }
    id session = SharedAVAudioSession();
    SEL selector = sel_registerName("setActive:error:");
    if(session && [session respondsToSelector:selector]) {
        NSError *error = nil;
        const BOOL succeeded =
            reinterpret_cast<BOOL (*)(id, SEL, BOOL, NSError **)>(
                objc_msgSend)(session, selector, active, &error);
        if(succeeded) return noErr;
        return error ? static_cast<OSStatus>(error.code)
                     : kAudioSessionUnspecifiedError;
    }

    return AudioSessionSetActive(active);
}

OSStatus DispatchAudioSessionSetActive(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    return SetNativeAudioSessionActive(SlotU32(call, 0) != 0);
}

OSStatus DispatchAudioSessionSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    const u32 dataSize = SlotU32(call, 1);
    const u32 guestData = SlotU32(call, 2);
    if(dataSize > kMaximumPropertyBytes || (dataSize && !guestData))
        return kAudio_ParamError;

    /*
     * ARM32 object-valued properties contain a four-byte guest proxy, not a
     * native CFTypeRef. The YouTube properties handled here are scalar; reject
     * object properties explicitly until they receive typed conversion.
     */
    if(IsAudioSessionObjectProperty(property) ||
       property == kAudioSessionProperty_AudioRouteChange) {
        return kAudioSessionUnsupportedPropertyError;
    }

    std::vector<uint8_t> bytes(dataSize ? dataSize : 1);
    if(dataSize && !ReadGuestBytes(guestData, dataSize, bytes.data()))
        return kAudio_ParamError;

    /* Modern hosts may reject this deprecated iOS property with 'what'.
     * The RemoteIO compatibility unit consumes it locally to choose its
     * render quantum, so preserve the iOS 10 success contract for valid
     * durations rather than making host AudioSession support a prerequisite. */
    if(property ==
            kAudioSessionProperty_PreferredHardwareIOBufferDuration) {
        if(dataSize != sizeof(Float32))
            return kAudioSessionBadPropertySizeError;
        Float32 duration = 0;
        memcpy(&duration, bytes.data(), sizeof(duration));
        return duration > 0.0f && duration <= 1.0f
            ? noErr : kAudio_ParamError;
    }

    if(property == kAudioSessionProperty_OtherMixableAudioShouldDuck) {
        if(dataSize != sizeof(UInt32))
            return kAudioSessionBadPropertySizeError;
        UInt32 duck = 0;
        memcpy(&duck, bytes.data(), sizeof(duck));
        otherMixableAudioShouldDuck.store(duck ? 1u : 0u,
            std::memory_order_relaxed);
        return noErr;
    }

    // Bridge legacy AudioSession category/route properties to AVAudioSession.
    if(property == 0x61636174u /* 'acat' AudioCategory */) {
        if(dataSize != sizeof(UInt32))
            return kAudioSessionBadPropertySizeError;
        UInt32 category = 0;
        memcpy(&category, bytes.data(), sizeof(category));
        {
            std::lock_guard<std::mutex> lock(gAudioSessionBridgeMutex);
            gLegacyAudioSessionCategory = category;
        }
        return ApplyBridgedAVAudioSessionCategory();
    }
    if(property == 0x6F767264u /* 'ovrd' OverrideAudioRoute */) {
        if(dataSize != sizeof(UInt32))
            return kAudioSessionBadPropertySizeError;
        UInt32 route = 0;
        memcpy(&route, bytes.data(), sizeof(route));
        id session = SharedAVAudioSession();
        SEL overrideSel = sel_registerName("overrideOutputAudioPort:error:");
        if(session && [session respondsToSelector:overrideSel]) {
            const NSUInteger portOverride = (route == 0x73706B72u /* 'spkr' */)
                ? 0x73706B72u /* AVAudioSessionPortOverrideSpeaker */ : 0u;
            NSError *error = nil;
            const BOOL ok =
                reinterpret_cast<BOOL (*)(id, SEL, NSUInteger, NSError **)>(
                    objc_msgSend)(session, overrideSel, portOverride, &error);
            if(ok) return noErr;
            return noErr;
        }
        return noErr;
    }
    if(property == 0x6373706Bu /* 'cspk' OverrideCategoryDefaultToSpeaker */ ||
       property == 0x636D6978u /* 'cmix' OverrideCategoryMixWithOthers */ ||
       property == 0x63626C75u /* 'cblu' OverrideCategoryEnableBluetoothInput */) {
        if(dataSize != sizeof(UInt32))
            return kAudioSessionBadPropertySizeError;
        UInt32 enabled = 0;
        memcpy(&enabled, bytes.data(), sizeof(enabled));
        NSUInteger flag = 0;
        if(property == 0x636D6978u) flag = 1u;      /* MixWithOthers */
        else if(property == 0x63626C75u) flag = 4u; /* AllowBluetooth */
        else if(property == 0x6373706Bu) flag = 8u; /* DefaultToSpeaker */
        {
            std::lock_guard<std::mutex> lock(gAudioSessionBridgeMutex);
            if(enabled) gLegacyAudioSessionOptions |= flag;
            else gLegacyAudioSessionOptions &= ~flag;
        }
        return ApplyBridgedAVAudioSessionCategory();
    }

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;
    return AudioSessionSetProperty(property, dataSize,
        dataSize ? bytes.data() : nullptr);
}

OSStatus WriteAudioSessionValue(const LC32AudioToolboxCall &call,
                                const void *value, u32 valueSize) {
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 1), requestedSize) ||
       !WriteGuestU32(SlotU32(call, 1), valueSize)) {
        return kAudio_ParamError;
    }
    if(requestedSize < valueSize || (valueSize && !SlotU32(call, 2)))
        return kAudioSessionBadPropertySizeError;
    if(valueSize && Dynarmic_mem_1write(SlotU32(call, 2), valueSize,
            const_cast<char *>(reinterpret_cast<const char *>(value))) != 0) {
        return kAudio_ParamError;
    }
    return noErr;
}

id SharedAVAudioSession() {
    Class cls = NSClassFromString(@"AVAudioSession");
    SEL selector = sel_registerName("sharedInstance");
    if(!cls || ![cls respondsToSelector:selector]) return nil;
    return reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(cls, selector);
}

NSString *LegacyAudioRouteFromAVAudioSession(id session) {
    SEL currentRouteSelector = sel_registerName("currentRoute");
    if(!session || ![session respondsToSelector:currentRouteSelector])
        return nil;
    id route = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        session, currentRouteSelector);
    SEL outputsSelector = sel_registerName("outputs");
    if(!route || ![route respondsToSelector:outputsSelector]) return nil;
    NSArray *outputs = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        route, outputsSelector);
    id output = outputs.firstObject;
    SEL portTypeSelector = sel_registerName("portType");
    if(!output || ![output respondsToSelector:portTypeSelector]) return nil;
    NSString *portType = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
        output, portTypeSelector);
    if([portType isEqualToString:@"Headphones"]) return @"Headphone";
    if([portType isEqualToString:@"HeadsetMic"]) return @"Headset";
    return portType;
}

OSStatus DispatchObservedAudioSessionProperty(
        const LC32AudioToolboxCall &call, bool &handled) {
    handled = true;
    if(SlotU32(call, 0) ==
            kAudioSessionProperty_OtherMixableAudioShouldDuck) {
        const u32 value = otherMixableAudioShouldDuck.load(
            std::memory_order_relaxed);
        return WriteAudioSessionValue(call, &value, sizeof(value));
    }
    id session = SharedAVAudioSession();
    if(!session) {
        if(SlotU32(call, 0) == kAudioSessionProperty_AudioRoute) {
            const u32 guestRoute = [@"Speaker" guest_self];
            return WriteAudioSessionValue(
                call, &guestRoute, sizeof(guestRoute));
        }
        handled = false;
        return kAudioSessionNotInitialized;
    }

    switch(SlotU32(call, 0)) {
        case kAudioSessionProperty_OtherAudioIsPlaying: {
            SEL selector = sel_registerName("isOtherAudioPlaying");
            if(![session respondsToSelector:selector]) break;
            const u32 value = reinterpret_cast<BOOL (*)(id, SEL)>(
                objc_msgSend)(session, selector) ? 1 : 0;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareOutputVolume: {
            SEL selector = sel_registerName("outputVolume");
            if(![session respondsToSelector:selector]) break;
            const float value = reinterpret_cast<float (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_AudioRoute: {
            NSString *route = LegacyAudioRouteFromAVAudioSession(session);
            if(!route.length) route = @"Speaker";
            const u32 guestRoute = route.guest_self;
            return WriteAudioSessionValue(
                call, &guestRoute, sizeof(guestRoute));
        }
        case kAudioSessionProperty_AudioInputAvailable: {
            SEL selector = sel_registerName("isInputAvailable");
            if(![session respondsToSelector:selector]) break;
            const u32 value = reinterpret_cast<BOOL (*)(id, SEL)>(
                objc_msgSend)(session, selector) ? 1 : 0;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareSampleRate: {
            SEL selector = sel_registerName("sampleRate");
            if(![session respondsToSelector:selector]) break;
            const double sampleRate = reinterpret_cast<double (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            const Float64 value = sampleRate > 0.0 ? sampleRate : 44100.0;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareIOBufferDuration: {
            SEL selector = sel_registerName("IOBufferDuration");
            if(![session respondsToSelector:selector]) break;
            const double duration = reinterpret_cast<double (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            const Float32 value = duration > 0.0
                ? static_cast<Float32>(duration) : 0.0232f;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareInputNumberChannels: {
            SEL selector = sel_registerName("inputNumberOfChannels");
            if(![session respondsToSelector:selector]) break;
            const NSInteger channels = reinterpret_cast<NSInteger (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            const u32 value = channels > 0 ? static_cast<u32>(channels) : 0;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        case kAudioSessionProperty_CurrentHardwareOutputNumberChannels: {
            SEL selector = sel_registerName("outputNumberOfChannels");
            if(![session respondsToSelector:selector]) break;
            const NSInteger channels = reinterpret_cast<NSInteger (*)(id, SEL)>(
                objc_msgSend)(session, selector);
            const u32 value = channels > 0 ? static_cast<u32>(channels) : 2;
            return WriteAudioSessionValue(call, &value, sizeof(value));
        }
        default:
            handled = false;
            return kAudioSessionUnsupportedPropertyError;
    }

    handled = false;
    return kAudioSessionUnsupportedPropertyError;
}

OSStatus DispatchAudioSessionGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 1))
        return kAudio_ParamError;

    bool handled = false;
    const OSStatus observedStatus =
        DispatchObservedAudioSessionProperty(call, handled);
    if(handled) return observedStatus;

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 1), requestedSize) ||
       requestedSize > kMaximumPropertyBytes)
        return kAudio_ParamError;

    if(IsAudioSessionObjectProperty(property)) {
        CFTypeRef object = nullptr;
        UInt32 hostSize = sizeof(object);
        const OSStatus status =
            AudioSessionGetProperty(property, &hostSize, &object);
        if(status != noErr) return status;
        const u32 guestObject = object ? [(id)object guest_self] : 0;
        return WriteAudioSessionValue(
            call, &guestObject, sizeof(guestObject));
    }

    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioSessionGetProperty(property,
        &returnedSize, requestedSize ? bytes.data() : nullptr);
    if(!WriteGuestU32(SlotU32(call, 1), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize || !SlotU32(call, 2) ||
           Dynarmic_mem_1write(SlotU32(call, 2), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioSessionGetPropertySize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;

    const AudioSessionPropertyID property = SlotU32(call, 0);
    UInt32 propertySize = 0;
    switch(property) {
        case kAudioSessionProperty_OtherMixableAudioShouldDuck:
        case kAudioSessionProperty_OtherAudioIsPlaying:
        case kAudioSessionProperty_AudioInputAvailable:
        case kAudioSessionProperty_CurrentHardwareInputNumberChannels:
        case kAudioSessionProperty_CurrentHardwareOutputNumberChannels:
            propertySize = sizeof(UInt32);
            return WriteGuestU32(SlotU32(call, 1), propertySize)
                ? noErr : kAudio_ParamError;
        case kAudioSessionProperty_CurrentHardwareOutputVolume:
        case kAudioSessionProperty_CurrentHardwareIOBufferDuration:
            propertySize = sizeof(Float32);
            return WriteGuestU32(SlotU32(call, 1), propertySize)
                ? noErr : kAudio_ParamError;
        case kAudioSessionProperty_CurrentHardwareSampleRate:
            propertySize = sizeof(Float64);
            return WriteGuestU32(SlotU32(call, 1), propertySize)
                ? noErr : kAudio_ParamError;
        default:
            break;
    }

    if(IsAudioSessionObjectProperty(property)) {
        return WriteGuestU32(SlotU32(call, 1), sizeof(u32))
            ? noErr : kAudio_ParamError;
    }

    const OSStatus initializationStatus =
        EnsureNativeAudioSessionInitialized();
    if(initializationStatus != noErr) return initializationStatus;

    const OSStatus status = AudioSessionGetPropertySize(
        property, &propertySize);
    if(status != noErr) return status;
    return WriteGuestU32(SlotU32(call, 1), propertySize)
        ? noErr : kAudio_ParamError;
}

struct SystemSoundCompletionEntry {
    u32 guestCallback = 0;
    u32 guestThunk = 0;
    u32 guestClientData = 0;
    std::atomic<bool> enabled{true};
};

std::mutex systemSoundCompletionsMutex;
std::unordered_map<SystemSoundID, std::shared_ptr<SystemSoundCompletionEntry>>
    systemSoundCompletions;

void AudioServicesCompletionBridge(SystemSoundID soundID, void *) {
    std::shared_ptr<SystemSoundCompletionEntry> entry;
    {
        std::lock_guard<std::mutex> lock(systemSoundCompletionsMutex);
        const auto iterator = systemSoundCompletions.find(soundID);
        if(iterator != systemSoundCompletions.end()) {
            entry = iterator->second;
        }
    }
    if(!entry || !entry->enabled.load(std::memory_order_acquire)) return;
    const u32 arguments[] = {
        entry->guestCallback,
        static_cast<u32>(soundID),
        entry->guestClientData,
    };
    if(!InvokeGuestAudioQueueFunction(
            entry->guestThunk, arguments,
            sizeof(arguments) / sizeof(arguments[0]))) {
        fprintf(stderr,
            "LC32: could not deliver AudioServices completion callback 0x%x\n",
            entry->guestCallback);
    }
}

OSStatus DispatchAudioServicesCreateSystemSoundID(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;
    CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
    if(!url || CFGetTypeID(url) != CFURLGetTypeID())
        return kAudioServicesSystemSoundUnspecifiedError;
    NSURL *nsURL = (NSURL *)url;
    if(nsURL.isFileURL && nsURL.path.length) {
        nsURL = [NSURL fileURLWithPath:nsURL.path];
    }
    SystemSoundID soundID = 0;
    const OSStatus status =
        AudioServicesCreateSystemSoundID((CFURLRef)nsURL, &soundID);
    if(status != noErr) return status;
    if(!WriteGuestU32(SlotU32(call, 1), static_cast<u32>(soundID))) {
        AudioServicesDisposeSystemSoundID(soundID);
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioServicesDisposeSystemSoundID(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    const SystemSoundID soundID = static_cast<SystemSoundID>(SlotU32(call, 0));
    std::shared_ptr<SystemSoundCompletionEntry> removed;
    {
        std::lock_guard<std::mutex> lock(systemSoundCompletionsMutex);
        const auto iterator = systemSoundCompletions.find(soundID);
        if(iterator != systemSoundCompletions.end()) {
            removed = iterator->second;
            removed->enabled.store(false, std::memory_order_release);
            systemSoundCompletions.erase(iterator);
        }
    }
    if(removed) {
        AudioServicesRemoveSystemSoundCompletion(soundID);
    }
    return AudioServicesDisposeSystemSoundID(soundID);
}

OSStatus DispatchAudioServicesAddSystemSoundCompletion(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 6)) return kAudio_ParamError;
    const SystemSoundID soundID = static_cast<SystemSoundID>(SlotU32(call, 0));
    CFRunLoopRef runLoop = SlotHostObject<CFRunLoopRef>(call, 1);
    CFStringRef runLoopMode = SlotHostObject<CFStringRef>(call, 2);
    const u32 guestCallback = SlotU32(call, 3);
    const u32 guestThunk = SlotU32(call, 4);
    const u32 guestClientData = SlotU32(call, 5);
    if(!guestCallback || !guestThunk) return kAudio_ParamError;
    if(runLoop && CFGetTypeID(runLoop) != CFRunLoopGetTypeID())
        return kAudio_ParamError;
    if(runLoopMode && CFGetTypeID(runLoopMode) != CFStringGetTypeID())
        return kAudio_ParamError;

    auto entry = std::make_shared<SystemSoundCompletionEntry>();
    entry->guestCallback = guestCallback;
    entry->guestThunk = guestThunk;
    entry->guestClientData = guestClientData;

    {
        std::lock_guard<std::mutex> lock(systemSoundCompletionsMutex);
        const auto existing = systemSoundCompletions.find(soundID);
        if(existing != systemSoundCompletions.end()) {
            existing->second->enabled.store(false, std::memory_order_release);
        }
        systemSoundCompletions[soundID] = entry;
    }

    const OSStatus status = AudioServicesAddSystemSoundCompletion(
        soundID,
        runLoop ? runLoop : CFRunLoopGetMain(),
        runLoopMode ? runLoopMode : kCFRunLoopCommonModes,
        AudioServicesCompletionBridge,
        nullptr);
    if(status != noErr) {
        std::lock_guard<std::mutex> lock(systemSoundCompletionsMutex);
        const auto current = systemSoundCompletions.find(soundID);
        if(current != systemSoundCompletions.end() &&
           current->second == entry) {
            entry->enabled.store(false, std::memory_order_release);
            systemSoundCompletions.erase(current);
        }
    }
    return status;
}

OSStatus DispatchAudioServicesRemoveSystemSoundCompletion(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    const SystemSoundID soundID = static_cast<SystemSoundID>(SlotU32(call, 0));
    {
        std::lock_guard<std::mutex> lock(systemSoundCompletionsMutex);
        const auto iterator = systemSoundCompletions.find(soundID);
        if(iterator != systemSoundCompletions.end()) {
            iterator->second->enabled.store(false, std::memory_order_release);
            systemSoundCompletions.erase(iterator);
        }
    }
    AudioServicesRemoveSystemSoundCompletion(soundID);
    return noErr;
}

OSStatus DispatchAudioServicesGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    const AudioServicesPropertyID property = SlotU32(call, 0);
    const u32 specifierSize = SlotU32(call, 1);
    const u32 guestSpecifier = SlotU32(call, 2);
    const u32 guestOutSize = SlotU32(call, 3);
    const u32 guestOutWritable = SlotU32(call, 4);
    if(specifierSize > kMaximumPropertyBytes ||
       (specifierSize && !guestSpecifier)) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> specifier(specifierSize ? specifierSize : 1);
    if(specifierSize &&
       !ReadGuestBytes(guestSpecifier, specifierSize, specifier.data())) {
        return kAudio_ParamError;
    }

    UInt32 dataSize = 0;
    Boolean writable = false;
    const OSStatus status = AudioServicesGetPropertyInfo(
        property, specifierSize,
        specifierSize ? specifier.data() : nullptr,
        guestOutSize ? &dataSize : nullptr,
        guestOutWritable ? &writable : nullptr);
    if(status != noErr) return status;
    if(guestOutSize && !WriteGuestU32(guestOutSize, dataSize))
        return kAudio_ParamError;
    if(guestOutWritable) {
        const uint8_t value = writable ? 1 : 0;
        if(!WriteGuestBytes(guestOutWritable, sizeof(value), &value))
            return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioServicesGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3))
        return kAudio_ParamError;
    const AudioServicesPropertyID property = SlotU32(call, 0);
    const u32 specifierSize = SlotU32(call, 1);
    const u32 guestSpecifier = SlotU32(call, 2);
    const u32 guestIOSize = SlotU32(call, 3);
    const u32 guestOutData = SlotU32(call, 4);
    if(specifierSize > kMaximumPropertyBytes ||
       (specifierSize && !guestSpecifier)) {
        return kAudio_ParamError;
    }

    u32 requestedSize = 0;
    if(!ReadGuestU32(guestIOSize, requestedSize) ||
       requestedSize > kMaximumPropertyBytes) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> specifier(specifierSize ? specifierSize : 1);
    if(specifierSize &&
       !ReadGuestBytes(guestSpecifier, specifierSize, specifier.data())) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> data(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioServicesGetProperty(
        property, specifierSize,
        specifierSize ? specifier.data() : nullptr,
        &returnedSize,
        requestedSize ? data.data() : nullptr);
    if(!WriteGuestU32(guestIOSize, returnedSize)) return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize || !guestOutData ||
           !WriteGuestBytes(guestOutData, returnedSize, data.data())) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioServicesSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    const AudioServicesPropertyID property = SlotU32(call, 0);
    const u32 specifierSize = SlotU32(call, 1);
    const u32 guestSpecifier = SlotU32(call, 2);
    const u32 dataSize = SlotU32(call, 3);
    const u32 guestData = SlotU32(call, 4);
    if(specifierSize > kMaximumPropertyBytes ||
       dataSize > kMaximumPropertyBytes ||
       (specifierSize && !guestSpecifier) ||
       (dataSize && !guestData)) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> specifier(specifierSize ? specifierSize : 1);
    if(specifierSize &&
       !ReadGuestBytes(guestSpecifier, specifierSize, specifier.data())) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> data(dataSize ? dataSize : 1);
    if(dataSize && !ReadGuestBytes(guestData, dataSize, data.data()))
        return kAudio_ParamError;

    return AudioServicesSetProperty(
        property, specifierSize,
        specifierSize ? specifier.data() : nullptr,
        dataSize,
        dataSize ? data.data() : nullptr);
}

bool IsAsciiCaseInsensitiveEqual(const char *a, const char *b) {
    if(!a || !b) return false;
    while(*a && *b) {
        unsigned char ca = static_cast<unsigned char>(*a++);
        unsigned char cb = static_cast<unsigned char>(*b++);
        if(ca >= 'A' && ca <= 'Z') ca = static_cast<unsigned char>(ca - 'A' + 'a');
        if(cb >= 'A' && cb <= 'Z') cb = static_cast<unsigned char>(cb - 'A' + 'a');
        if(ca != cb) return false;
    }
    return *a == '\0' && *b == '\0';
}

u32 ParseRemoteIOLatencyMs(bool *outAuto) {
    const char *env = getenv("LC32_REMOTEIO_LATENCY_MS");
    if(!env || env[0] == '\0' ||
       IsAsciiCaseInsensitiveEqual(env, "auto") ||
       IsAsciiCaseInsensitiveEqual(env, "adaptive")) {
        if(outAuto) *outAuto = true;
        return 80;
    }
    char *end = nullptr;
    const long parsed = strtol(env, &end, 10);
    if(end == env || *end != '\0') {
        if(outAuto) *outAuto = true;
        return 80;
    }
    if(outAuto) *outAuto = false;
    return static_cast<u32>(std::clamp<long>(parsed, 10, 1000));
}

void RemoteIOOutputCallback(void *rawEntry, AudioQueueRef queue,
                            AudioQueueBufferRef nativeBuffer) {
    const uintptr_t rawToken = reinterpret_cast<uintptr_t>(rawEntry);
    if(rawToken == 0 || rawToken > UINT32_MAX || !nativeBuffer) return;
    auto entry = FindRemoteIOOutput(static_cast<u32>(rawToken));
    if(!entry) return;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        ++entry->activeCallbacks;
        if(!entry->disposing && queue == entry->queue) {
            const auto now = std::chrono::steady_clock::now();
            constexpr auto kLongStall = std::chrono::milliseconds(250);
            constexpr auto kLongStallQuiet = std::chrono::seconds(3);
            constexpr auto kGrowthSpacing = std::chrono::milliseconds(500);
            if(entry->lastCallback.time_since_epoch().count() &&
               now - entry->lastCallback > kLongStall) {
                entry->lastLongStall = now;
            }
            entry->lastCallback = now;
            for(u32 index = 0; index < entry->bufferCount; ++index) {
                auto &candidate = entry->buffers[index];
                if(candidate.buffer != nativeBuffer) continue;
                if(candidate.state ==
                        RemoteIOOutputBufferState::Enqueued) {
                    candidate.state = RemoteIOOutputBufferState::Free;
                    if(entry->enqueuedBufferCount > 0) {
                        --entry->enqueuedBufferCount;
                    }
                    if(entry->autoLatency &&
                       entry->enqueuedBufferCount == 0 &&
                       entry->activeBufferCount < entry->maxAutoBufferCount &&
                       entry->started.time_since_epoch().count() &&
                       now - entry->started > std::chrono::seconds(1) &&
                       (!entry->lastLongStall.time_since_epoch().count() ||
                        now - entry->lastLongStall >= kLongStallQuiet) &&
                       (!entry->lastGrowth.time_since_epoch().count() ||
                        now - entry->lastGrowth >= kGrowthSpacing)) {
                        entry->lastGrowth = now;
                        entry->activeBufferCount = std::min<u32>(
                            entry->activeBufferCount + 2u,
                            entry->maxAutoBufferCount);
                    }
                }
                break;
            }
        }
        --entry->activeCallbacks;
    }
    entry->condition.notify_all();
}

class RemoteIOOutputUse {
public:
    explicit RemoteIOOutputUse(
            const std::shared_ptr<RemoteIOOutputEntry> &entry)
        : entry_(entry) {
        if(!entry_) return;
        std::lock_guard<std::mutex> lock(entry_->mutex);
        if(entry_->disposing || !entry_->queue) return;
        ++entry_->activeUsers;
        active_ = true;
    }

    ~RemoteIOOutputUse() {
        if(!active_ || !entry_) return;
        {
            std::lock_guard<std::mutex> lock(entry_->mutex);
            if(entry_->activeUsers) --entry_->activeUsers;
        }
        entry_->condition.notify_all();
    }

    explicit operator bool() const { return active_; }

private:
    std::shared_ptr<RemoteIOOutputEntry> entry_;
    bool active_ = false;
};

OSStatus ConfigureRemoteIOOutputEntry(
        RemoteIOOutputEntry &entry,
        const AudioStreamBasicDescription &inputFormat,
        u32 framesPerQuantum) {
    if(inputFormat.mFormatID != kAudioFormatLinearPCM ||
       !(inputFormat.mSampleRate >= 1.0 &&
         inputFormat.mSampleRate <= 384000.0) ||
       inputFormat.mChannelsPerFrame == 0 ||
       inputFormat.mChannelsPerFrame > kRemoteIOOutputMaximumChannels ||
       inputFormat.mBytesPerFrame == 0 ||
       framesPerQuantum == 0 ||
       framesPerQuantum > kRemoteIOOutputMaximumFrames) {
        return kAudioUnitErr_FormatNotSupported;
    }

    AudioStreamBasicDescription guestFormat = inputFormat;
    guestFormat.mReserved = 0;
    if(guestFormat.mFramesPerPacket == 0)
        guestFormat.mFramesPerPacket = 1;
    if(guestFormat.mFramesPerPacket != 1)
        return kAudioUnitErr_FormatNotSupported;
    const uint64_t expectedGuestPacketBytes =
        static_cast<uint64_t>(guestFormat.mBytesPerFrame) *
        guestFormat.mFramesPerPacket;
    if(expectedGuestPacketBytes > UINT32_MAX ||
       (guestFormat.mBytesPerPacket != 0 &&
        guestFormat.mBytesPerPacket != expectedGuestPacketBytes)) {
        return kAudioUnitErr_FormatNotSupported;
    }
    guestFormat.mBytesPerPacket =
        static_cast<u32>(expectedGuestPacketBytes);

    const bool nonInterleaved =
        (guestFormat.mFormatFlags &
            kAudioFormatFlagIsNonInterleaved) != 0;
    if(nonInterleaved && guestFormat.mChannelsPerFrame > 1 &&
       (guestFormat.mBytesPerFrame == 0 ||
        guestFormat.mBytesPerFrame > 8)) {
        return kAudioUnitErr_FormatNotSupported;
    }
    const uint64_t nativeBytesPerFrame =
        static_cast<uint64_t>(guestFormat.mBytesPerFrame) *
        (nonInterleaved ? guestFormat.mChannelsPerFrame : 1u);
    const uint64_t nativeBufferBytes =
        nativeBytesPerFrame * framesPerQuantum;
    if(nativeBytesPerFrame == 0 || nativeBytesPerFrame > UINT32_MAX ||
       nativeBufferBytes == 0 ||
       nativeBufferBytes > kRemoteIOOutputMaximumBufferBytes) {
        return kAudioUnitErr_FormatNotSupported;
    }

    AudioStreamBasicDescription nativeFormat = guestFormat;
    nativeFormat.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved;
    nativeFormat.mFramesPerPacket = 1;
    nativeFormat.mBytesPerFrame = static_cast<u32>(nativeBytesPerFrame);
    nativeFormat.mBytesPerPacket = nativeFormat.mBytesPerFrame;

    entry.guestFormat = guestFormat;
    entry.nativeFormat = nativeFormat;
    entry.framesPerQuantum = framesPerQuantum;
    entry.guestBytesPerFrame = guestFormat.mBytesPerFrame;
    entry.nativeBytesPerFrame = nativeFormat.mBytesPerFrame;
    entry.nativeBufferBytes = static_cast<u32>(nativeBufferBytes);
    entry.channelCount = guestFormat.mChannelsPerFrame;
    entry.sampleBytes = guestFormat.mBytesPerFrame;
    entry.nonInterleaved = nonInterleaved;
    const double timeoutMilliseconds =
        3000.0 * framesPerQuantum / guestFormat.mSampleRate;
    entry.submitTimeoutMilliseconds = static_cast<u32>(
        timeoutMilliseconds < 100.0 ? 100.0 :
        timeoutMilliseconds > 500.0 ? 500.0 :
        timeoutMilliseconds + 0.5);

    bool autoLatency = true;
    const u32 targetLatencyMs = ParseRemoteIOLatencyMs(&autoLatency);
    const double bufferDurationMs =
        1000.0 * framesPerQuantum / guestFormat.mSampleRate;
    const u32 memoryCapBuffers = std::max<u32>(
        kRemoteIOOutputBufferCount,
        static_cast<u32>(std::min<size_t>(
            kRemoteIOOutputMaxBufferCount,
            kRemoteIOOutputMaxRingBytes / nativeBufferBytes)));
    auto buffersForMs = [&](double ms) -> u32 {
        const double raw = bufferDurationMs > 0.0
            ? std::ceil(ms / bufferDurationMs) : kRemoteIOOutputBufferCount;
        return static_cast<u32>(std::clamp<double>(
            raw, kRemoteIOOutputBufferCount, memoryCapBuffers));
    };
    entry.autoLatency = autoLatency;
    if(autoLatency) {
        entry.activeBufferCount = kRemoteIOOutputBufferCount;
        entry.maxAutoBufferCount = std::max(
            entry.activeBufferCount,
            buffersForMs(static_cast<double>(targetLatencyMs)));
        entry.bufferCount = entry.maxAutoBufferCount;
        entry.primeBufferCount = std::min(
            entry.activeBufferCount - 1u,
            kRemoteIOOutputPrimeBufferCount);
    } else {
        const u32 targetBuffers = buffersForMs(static_cast<double>(targetLatencyMs));
        entry.bufferCount = targetBuffers;
        entry.activeBufferCount = targetBuffers;
        entry.maxAutoBufferCount = targetBuffers;
        entry.primeBufferCount = std::min(
            targetBuffers - 1u,
            std::max<u32>(kRemoteIOOutputPrimeBufferCount,
                targetBuffers - 1u));
    }
    return noErr;
}

OSStatus DestroyRemoteIOOutput(
        const std::shared_ptr<RemoteIOOutputEntry> &entry) {
    if(!entry) return kAudioUnitErr_Uninitialized;
    AudioToolboxGuestHostCallQuiescence quiescence;
    AudioQueueRef queue = nullptr;
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->disposing = true;
        entry->condition.notify_all();
        entry->condition.wait(lock, [&] {
            return entry->activeUsers == 0;
        });
        queue = entry->queue;
    }
    if(!queue) return kAudioUnitErr_Uninitialized;

    const OSStatus stopStatus = AudioQueueStop(queue, true);
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->condition.wait(lock, [&] {
            return entry->activeCallbacks == 0;
        });
    }
    const OSStatus disposeStatus = AudioQueueDispose(queue, true);
    {
        std::unique_lock<std::mutex> lock(entry->mutex);
        entry->condition.wait(lock, [&] {
            return entry->activeCallbacks == 0;
        });
        if(disposeStatus == noErr) {
            entry->queue = nullptr;
        }
    }
    if(disposeStatus != noErr) {
        QuarantineRemoteIOOutput(entry);
        return disposeStatus;
    }
    return stopStatus == kAudioQueueErr_InvalidRunState
        ? noErr : stopStatus;
}

OSStatus DispatchRemoteIOOutputStart(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 0) ||
       !SlotU32(call, 2) || !WriteGuestU32(SlotU32(call, 2), 0)) {
        return kAudio_ParamError;
    }

    AudioStreamBasicDescription format = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(format), &format))
        return kAudio_ParamError;
    std::shared_ptr<RemoteIOOutputEntry> entry;
    try {
        entry = std::make_shared<RemoteIOOutputEntry>();
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    }
    OSStatus status = ConfigureRemoteIOOutputEntry(
        *entry, format, SlotU32(call, 1));
    if(status != noErr) return status;

    entry->token = AllocateRemoteIOOutputToken();
    if(!entry->token) return kAudio_MemFullError;

    AudioQueueRef queue = nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueNewOutput(&entry->nativeFormat,
            RemoteIOOutputCallback,
            reinterpret_cast<void *>(
                static_cast<uintptr_t>(entry->token)),
            nullptr, nullptr, 0, &queue);
    }
    if(status != noErr) return status;
    entry->queue = queue;
    for(u32 index = 0; index < entry->bufferCount; ++index) {
        auto &buffer = entry->buffers[index];
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioQueueAllocateBuffer(
                queue, entry->nativeBufferBytes, &buffer.buffer);
        }
        if(status != noErr) {
            OSStatus disposeStatus;
            {
                AudioToolboxGuestHostCallQuiescence quiescence;
                disposeStatus = AudioQueueDispose(queue, true);
            }
            if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
            return status;
        }
    }

    for(u32 index = 0; index < entry->primeBufferCount; ++index) {
        AudioQueueBufferRef buffer = entry->buffers[index].buffer;
        if(!buffer || buffer->mAudioDataBytesCapacity <
                entry->nativeBufferBytes || !buffer->mAudioData) {
            status = kAudio_ParamError;
            break;
        }
        memset(buffer->mAudioData, 0, entry->nativeBufferBytes);
        buffer->mAudioDataByteSize = entry->nativeBufferBytes;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            entry->buffers[index].state =
                RemoteIOOutputBufferState::Enqueued;
            ++entry->enqueuedBufferCount;
        }
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioQueueEnqueueBuffer(queue, buffer, 0, nullptr);
        }
        if(status != noErr) {
            std::lock_guard<std::mutex> lock(entry->mutex);
            entry->buffers[index].state =
                RemoteIOOutputBufferState::Free;
            if(entry->enqueuedBufferCount > 0) --entry->enqueuedBufferCount;
            break;
        }
    }
    if(status != noErr) {
        OSStatus disposeStatus;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            disposeStatus = AudioQueueDispose(queue, true);
        }
        if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
        return status;
    }

    entry->started = std::chrono::steady_clock::now();
    if(!PublishRemoteIOOutput(entry)) {
        OSStatus disposeStatus;
        {
            AudioToolboxGuestHostCallQuiescence quiescence;
            disposeStatus = AudioQueueDispose(queue, true);
        }
        if(disposeStatus != noErr) QuarantineRemoteIOOutput(entry);
        return kAudio_MemFullError;
    }
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueStart(queue, nullptr);
    }
    if(status != noErr ||
       !WriteGuestU32(SlotU32(call, 2), entry->token)) {
        (void)TakeRemoteIOOutput(entry->token);
        const OSStatus destroyStatus = DestroyRemoteIOOutput(entry);
        if(status != noErr) return status;
        (void)destroyStatus;
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchRemoteIOOutputSubmit(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindRemoteIOOutput(SlotU32(call, 0));
    RemoteIOOutputUse outputUse(entry);
    if(!outputUse) return kAudioUnitErr_Uninitialized;
    if(SlotU32(call, 2) != entry->framesPerQuantum)
        return kAudio_ParamError;
    const bool silence = SlotU32(call, 3) != 0;
    const u32 expectedBufferCount = entry->nonInterleaved
        ? entry->guestFormat.mChannelsPerFrame : 1u;

    GuestAudioBuffer guestBuffers[kRemoteIOOutputMaximumChannels] = {};
    u32 guestBufferCount = expectedBufferCount;
    if(!silence) {
        const u32 guestList = SlotU32(call, 1);
        u32 returnedBufferCount = 0;
        if(!ReadGuestU32(guestList, returnedBufferCount) ||
           returnedBufferCount != guestBufferCount) {
            return kAudio_ParamError;
        }
        const uint64_t buffersAddress =
            static_cast<uint64_t>(guestList) + sizeof(u32);
        const size_t buffersBytes =
            guestBufferCount * sizeof(GuestAudioBuffer);
        if(buffersAddress > UINT32_MAX ||
           buffersAddress + buffersBytes >
               static_cast<uint64_t>(UINT32_MAX) + 1 ||
           !ReadGuestBytes(static_cast<u32>(buffersAddress),
               buffersBytes, guestBuffers)) {
            return kAudio_ParamError;
        }
    }

    RemoteIOOutputBufferEntry *selected = nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        std::unique_lock<std::mutex> lock(entry->mutex);
        const auto deadline = std::chrono::steady_clock::now() +
            std::chrono::milliseconds(entry->submitTimeoutMilliseconds);
        const bool available = entry->condition.wait_until(
            lock, deadline, [&] {
                if(entry->disposing) return true;
                for(u32 index = 0; index < entry->activeBufferCount; ++index) {
                    if(entry->buffers[index].state ==
                            RemoteIOOutputBufferState::Free) {
                        return true;
                    }
                }
                return false;
            });
        if(!available) return kAudioUnitErr_RenderTimeout;
        if(entry->disposing || !entry->queue)
            return kAudioUnitErr_Uninitialized;
        for(u32 index = 0; index < entry->activeBufferCount; ++index) {
            auto &buffer = entry->buffers[index];
            if(buffer.state != RemoteIOOutputBufferState::Free) continue;
            buffer.state = RemoteIOOutputBufferState::Filling;
            selected = &buffer;
            break;
        }
    }
    const auto releaseSelected = [&] {
        if(!selected) return;
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(selected->state == RemoteIOOutputBufferState::Enqueued &&
           entry->enqueuedBufferCount > 0) {
            --entry->enqueuedBufferCount;
        }
        if(selected->state == RemoteIOOutputBufferState::Filling ||
           selected->state == RemoteIOOutputBufferState::Enqueued) {
            selected->state = RemoteIOOutputBufferState::Free;
        }
        entry->condition.notify_all();
    };
    if(!selected || !selected->buffer || !selected->buffer->mAudioData ||
       selected->buffer->mAudioDataBytesCapacity <
            entry->nativeBufferBytes) {
        releaseSelected();
        return kAudio_ParamError;
    }

    uint8_t *nativeBytes = static_cast<uint8_t *>(
        selected->buffer->mAudioData);
    bool copied = true;
    if(silence) {
        memset(nativeBytes, 0, entry->nativeBufferBytes);
    } else if(!entry->nonInterleaved) {
        const GuestAudioBuffer &guest = guestBuffers[0];
        copied = guest.channels == entry->guestFormat.mChannelsPerFrame &&
            guest.byteSize >= entry->nativeBufferBytes && guest.data &&
            ReadGuestBytes(guest.data, entry->nativeBufferBytes,
                nativeBytes);
    } else if(guestBufferCount == 1) {
        const GuestAudioBuffer &guest = guestBuffers[0];
        copied = guest.channels == 1 &&
            guest.byteSize >= entry->nativeBufferBytes && guest.data &&
            ReadGuestBytes(guest.data, entry->nativeBufferBytes,
                nativeBytes);
    } else {
        const u32 channelCount = entry->channelCount;
        const u32 sampleBytes = entry->sampleBytes;
        const u32 frames = entry->framesPerQuantum;
        const uint64_t channelBytes64 =
            static_cast<uint64_t>(sampleBytes) * frames;
        const uint64_t totalGuestBytes64 = channelBytes64 * channelCount;
        if(channelCount != guestBufferCount ||
           channelCount == 0 || channelCount > kRemoteIOOutputMaximumChannels ||
           sampleBytes == 0 || sampleBytes > 8 ||
           channelBytes64 == 0 ||
           totalGuestBytes64 != entry->nativeBufferBytes ||
           totalGuestBytes64 > kRemoteIOOutputMaximumBufferBytes ||
           totalGuestBytes64 > selected->buffer->mAudioDataBytesCapacity) {
            releaseSelected();
            return kAudio_ParamError;
        }
        const size_t channelBytes = static_cast<size_t>(channelBytes64);
        const size_t totalGuestBytes = static_cast<size_t>(totalGuestBytes64);
        std::vector<uint8_t> planarBytes;
        try {
            planarBytes.resize(totalGuestBytes);
        } catch(const std::bad_alloc &) {
            releaseSelected();
            return kAudio_MemFullError;
        }
        for(size_t channel = 0;
                copied && channel < channelCount; ++channel) {
            const GuestAudioBuffer &guest = guestBuffers[channel];
            copied = guest.channels == 1 &&
                guest.byteSize >= channelBytes && guest.data &&
                ReadGuestBytes(guest.data, channelBytes,
                    planarBytes.data() + channel * channelBytes);
        }
        // Non-interleaved render overrun guard (Resident Evil 4):
        // if a 2-channel non-interleaved guest wrote 2 * channelBytes of
        // interleaved stereo into mBuffers[0] while leaving mBuffers[1] zeroed,
        // copy the interleaved block directly instead of producing garbled L/0.
        bool handledInterleavedInBuf0 = false;
        if(copied && channelCount == 2 &&
           guestBuffers[0].byteSize >= totalGuestBytes &&
           guestBuffers[0].data &&
           static_cast<uint64_t>(guestBuffers[0].data) + totalGuestBytes <=
               static_cast<uint64_t>(UINT32_MAX) + 1) {
            const uint8_t *ch1 = planarBytes.data() + channelBytes;
            bool ch1AllZero = true;
            for(size_t i = 0; i < channelBytes; ++i) {
                if(ch1[i] != 0) {
                    ch1AllZero = false;
                    break;
                }
            }
            if(ch1AllZero) {
                if(ReadGuestBytes(guestBuffers[0].data, totalGuestBytes,
                        nativeBytes)) {
                    handledInterleavedInBuf0 = true;
                } else {
                    copied = false;
                }
            }
        }
        if(copied && !handledInterleavedInBuf0) {
            const uint8_t *srcBase = planarBytes.data();
            if(sampleBytes == 2) {
                for(u32 frame = 0; frame < frames; ++frame) {
                    uint8_t *dstFrame = nativeBytes +
                        static_cast<size_t>(frame) * channelCount * 2;
                    const size_t srcOffset =
                        static_cast<size_t>(frame) * 2;
                    for(u32 channel = 0;
                            channel < channelCount; ++channel) {
                        memcpy(dstFrame + static_cast<size_t>(channel) * 2,
                            srcBase + channel * channelBytes + srcOffset, 2);
                    }
                }
            } else if(sampleBytes == 4) {
                for(u32 frame = 0; frame < frames; ++frame) {
                    uint8_t *dstFrame = nativeBytes +
                        static_cast<size_t>(frame) * channelCount * 4;
                    const size_t srcOffset =
                        static_cast<size_t>(frame) * 4;
                    for(u32 channel = 0;
                            channel < channelCount; ++channel) {
                        memcpy(dstFrame + static_cast<size_t>(channel) * 4,
                            srcBase + channel * channelBytes + srcOffset, 4);
                    }
                }
            } else {
                for(u32 frame = 0; frame < frames; ++frame) {
                    uint8_t *dstFrame = nativeBytes +
                        static_cast<size_t>(frame) * channelCount *
                            sampleBytes;
                    const size_t srcOffset =
                        static_cast<size_t>(frame) * sampleBytes;
                    for(u32 channel = 0;
                            channel < channelCount; ++channel) {
                        memcpy(dstFrame +
                                static_cast<size_t>(channel) * sampleBytes,
                            srcBase + channel * channelBytes + srcOffset,
                            sampleBytes);
                    }
                }
            }
        }
    }

    if(!copied) {
        releaseSelected();
        return kAudio_ParamError;
    }

    selected->buffer->mAudioDataByteSize = entry->nativeBufferBytes;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->disposing || !entry->queue) {
            selected->state = RemoteIOOutputBufferState::Free;
            entry->condition.notify_all();
            return kAudioUnitErr_Uninitialized;
        }
        selected->state = RemoteIOOutputBufferState::Enqueued;
        ++entry->enqueuedBufferCount;
    }
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueEnqueueBuffer(
            entry->queue, selected->buffer, 0, nullptr);
    }
    if(status != noErr) {
        releaseSelected();
    }
    return status;
}

OSStatus DispatchRemoteIOOutputStop(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1) || !SlotU32(call, 0))
        return kAudio_ParamError;
    auto entry = TakeRemoteIOOutput(SlotU32(call, 0));
    return entry ? DestroyRemoteIOOutput(entry)
                 : kAudioUnitErr_Uninitialized;
}

std::shared_ptr<ExtAudioFileEntry> FindExtAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    const auto iterator = extAudioFiles.find(token);
    return iterator == extAudioFiles.end() ? nullptr : iterator->second;
}

u32 InsertExtAudioFile(ExtAudioFileRef file) {
    if(!file) return 0;
    auto entry = std::make_shared<ExtAudioFileEntry>();
    entry->file = file;
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        u32 token = nextExtAudioFileToken.fetch_add(1,
            std::memory_order_relaxed);
        if(token == 0) continue;
        if(extAudioFiles.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<ExtAudioFileEntry> TakeExtAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(extAudioFilesMutex);
    const auto iterator = extAudioFiles.find(token);
    if(iterator == extAudioFiles.end()) return nullptr;
    auto entry = iterator->second;
    extAudioFiles.erase(iterator);
    return entry;
}

std::shared_ptr<AudioFileEntry> FindAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    const auto iterator = audioFiles.find(token);
    return iterator == audioFiles.end() ? nullptr : iterator->second;
}

u32 InsertAudioFile(
        AudioFileID file,
        std::unique_ptr<AudioFileCallbackContext> callbackContext = {}) {
    if(!file) return 0;
    auto entry = std::make_shared<AudioFileEntry>();
    entry->file = file;
    entry->callbackContext = std::move(callbackContext);
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        u32 token = nextAudioFileToken.fetch_add(1,
            std::memory_order_relaxed);
        if(token == 0) continue;
        if(audioFiles.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<AudioFileEntry> TakeAudioFile(u32 token) {
    std::lock_guard<std::mutex> lock(audioFilesMutex);
    const auto iterator = audioFiles.find(token);
    if(iterator == audioFiles.end()) return nullptr;
    auto entry = iterator->second;
    audioFiles.erase(iterator);
    return entry;
}

std::shared_ptr<AudioConverterEntry> FindAudioConverter(u32 token) {
    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    const auto iterator = audioConverters.find(token);
    return iterator == audioConverters.end() ? nullptr : iterator->second;
}

u32 InsertAudioConverter(AudioConverterRef converter) {
    if(!converter) return 0;
    auto entry = std::make_shared<AudioConverterEntry>();
    entry->converter = converter;

    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
        const u32 token = nextAudioConverterToken.fetch_add(
            1, std::memory_order_relaxed);
        if(!token) continue;
        entry->token = token;
        if(audioConverters.emplace(token, entry).second) return token;
    }
    return 0;
}

std::shared_ptr<AudioConverterEntry> TakeAudioConverter(u32 token) {
    std::lock_guard<std::mutex> lock(audioConvertersMutex);
    const auto iterator = audioConverters.find(token);
    if(iterator == audioConverters.end()) return nullptr;
    auto entry = iterator->second;
    audioConverters.erase(iterator);
    return entry;
}

OSStatus DispatchAudioConverterNew(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2) ||
       !WriteGuestU32(SlotU32(call, 2), 0)) {
        return kAudio_ParamError;
    }
    if(!SlotU32(call, 0) || !SlotU32(call, 1))
        return kAudio_ParamError;

    AudioStreamBasicDescription sourceFormat = {};
    AudioStreamBasicDescription destinationFormat = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(sourceFormat),
            &sourceFormat) ||
       !ReadGuestBytes(SlotU32(call, 1), sizeof(destinationFormat),
            &destinationFormat)) {
        return kAudio_ParamError;
    }
    sourceFormat.mReserved = 0;
    destinationFormat.mReserved = 0;

    AudioConverterRef converter = nullptr;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterNew(
            &sourceFormat, &destinationFormat, &converter);
    }
    if(status != noErr) return status;
    if(!converter) return kAudio_ParamError;

    u32 token = 0;
    try {
        token = InsertAudioConverter(converter);
    } catch(const std::bad_alloc &) {
        token = 0;
    }
    if(token && WriteGuestU32(SlotU32(call, 2), token)) return noErr;

    auto entry = token ? TakeAudioConverter(token) : nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        (void)AudioConverterDispose(converter);
    }
    if(entry) entry->converter = nullptr;
    return token ? kAudio_ParamError : kAudio_MemFullError;
}

OSStatus DispatchAudioConverterDispose(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = TakeAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->converter) return kAudio_ParamError;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterDispose(entry->converter);
    }
    entry->converter = nullptr;
    return status;
}

OSStatus DispatchAudioConverterReset(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->converter) return kAudio_ParamError;
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioConverterReset(entry->converter);
}

OSStatus DispatchAudioConverterNewSpecific(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 0) ||
       !SlotU32(call, 1) || !SlotU32(call, 4) ||
       !WriteGuestU32(SlotU32(call, 4), 0)) {
        return kAudio_ParamError;
    }
    AudioStreamBasicDescription sourceFormat = {};
    AudioStreamBasicDescription destinationFormat = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(sourceFormat), &sourceFormat) ||
       !ReadGuestBytes(SlotU32(call, 1), sizeof(destinationFormat),
            &destinationFormat)) {
        return kAudio_ParamError;
    }
    sourceFormat.mReserved = 0;
    destinationFormat.mReserved = 0;
    const u32 count = SlotU32(call, 2);
    if(count > 256 || (count && !SlotU32(call, 3)))
        return kAudio_ParamError;
    std::vector<AudioClassDescription> classDescriptions(count);
    static_assert(sizeof(AudioClassDescription) == 12);
    if(count && !ReadGuestBytes(SlotU32(call, 3),
            count * sizeof(AudioClassDescription), classDescriptions.data())) {
        return kAudio_ParamError;
    }
    AudioConverterRef converter = nullptr;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioConverterNewSpecific(&sourceFormat, &destinationFormat,
            count, count ? classDescriptions.data() : nullptr, &converter);
    }
    if(status != noErr) return status;
    if(!converter) return kAudio_ParamError;
    u32 token = 0;
    try {
        token = InsertAudioConverter(converter);
    } catch(const std::bad_alloc &) {
        token = 0;
    }
    if(token && WriteGuestU32(SlotU32(call, 4), token)) return noErr;
    auto entry = token ? TakeAudioConverter(token) : nullptr;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        (void)AudioConverterDispose(converter);
    }
    if(entry) entry->converter = nullptr;
    return token ? kAudio_ParamError : kAudio_MemFullError;
}

OSStatus DispatchAudioConverterGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    UInt32 dataSize = 0;
    Boolean isWritable = false;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->converter) return kAudio_ParamError;
        status = AudioConverterGetPropertyInfo(entry->converter,
            SlotU32(call, 1), &dataSize, &isWritable);
    }
    if(status != noErr) return status;
    if((SlotU32(call, 2) && !WriteGuestU32(SlotU32(call, 2), dataSize)) ||
       (SlotU32(call, 3) &&
            !WriteGuestBytes(SlotU32(call, 3), 1, &isWritable))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioConverterGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 3))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->converter) return kAudio_ParamError;
        status = AudioConverterGetProperty(entry->converter,
            SlotU32(call, 1), &returnedSize,
            requestedSize ? bytes.data() : nullptr);
    }
    if(!WriteGuestU32(SlotU32(call, 2), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           !WriteGuestBytes(SlotU32(call, 3), returnedSize, bytes.data())) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioConverterSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const AudioConverterPropertyID property = SlotU32(call, 1);
    const u32 byteCount = SlotU32(call, 2);
    if(byteCount > kMaximumPropertyBytes || (byteCount && !SlotU32(call, 3)))
        return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && !ReadGuestBytes(SlotU32(call, 3), byteCount, bytes.data()))
        return kAudio_ParamError;
    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->converter) return kAudio_ParamError;
    // Supports kAudioConverterDecompressionMagicCookie and raw properties.
    return AudioConverterSetProperty(entry->converter, property,
        byteCount, byteCount ? bytes.data() : nullptr);
}

OSStatus DispatchAudioConverterConvertBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 inputSize = SlotU32(call, 1);
    u32 outputSize = 0;
    if(!ReadGuestU32(SlotU32(call, 3), outputSize) ||
       inputSize > kMaximumAudioBytes || outputSize > kMaximumAudioBytes ||
       (inputSize && !SlotU32(call, 2)) ||
       (outputSize && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> input(inputSize);
    std::vector<uint8_t> output(outputSize);
    if(inputSize && !ReadGuestBytes(SlotU32(call, 2), inputSize, input.data()))
        return kAudio_ParamError;
    UInt32 ioOutputSize = outputSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->converter) return kAudio_ParamError;
        status = AudioConverterConvertBuffer(entry->converter, inputSize,
            inputSize ? input.data() : nullptr, &ioOutputSize,
            outputSize ? output.data() : nullptr);
    }
    if(!WriteGuestU32(SlotU32(call, 3), ioOutputSize))
        return kAudio_ParamError;
    if(ioOutputSize > outputSize) return kAudio_ParamError;
    if(status == noErr && ioOutputSize &&
       !WriteGuestBytes(SlotU32(call, 4), ioOutputSize, output.data())) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioConverterConvertComplexBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 2) || !SlotU32(call, 3))
        return kAudio_ParamError;
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const UInt32 frames = SlotU32(call, 1);

    auto readGuestList = [&](u32 listAddr,
                             std::vector<GuestAudioBuffer> &guestBuffers,
                             std::vector<std::vector<uint8_t>> &storage,
                             std::unique_ptr<uint8_t[]> &hostListStorage,
                             bool copyInput) -> AudioBufferList * {
        u32 count = 0;
        if(!ReadGuestU32(listAddr, count) || !count ||
           count > kMaximumAudioBuffers) {
            return nullptr;
        }
        const uint64_t buffersAddr =
            static_cast<uint64_t>(listAddr) + sizeof(u32);
        const size_t buffersBytes =
            static_cast<size_t>(count) * sizeof(GuestAudioBuffer);
        if(buffersAddr > UINT32_MAX ||
           buffersAddr + buffersBytes > static_cast<uint64_t>(UINT32_MAX) + 1)
            return nullptr;
        guestBuffers.resize(count);
        if(!ReadGuestBytes(static_cast<u32>(buffersAddr), buffersBytes,
                guestBuffers.data())) {
            return nullptr;
        }
        const size_t hostSize = offsetof(AudioBufferList, mBuffers) +
            static_cast<size_t>(count) * sizeof(AudioBuffer);
        hostListStorage = std::make_unique<uint8_t[]>(hostSize);
        memset(hostListStorage.get(), 0, hostSize);
        auto *list = reinterpret_cast<AudioBufferList *>(hostListStorage.get());
        list->mNumberBuffers = count;
        storage.resize(count);
        size_t total = 0;
        for(u32 i = 0; i < count; ++i) {
            const GuestAudioBuffer &g = guestBuffers[i];
            if(g.byteSize > kMaximumAudioBytes - total ||
               (g.byteSize && !g.data)) {
                return nullptr;
            }
            total += g.byteSize;
            storage[i].resize(g.byteSize);
            if(copyInput && g.byteSize &&
               !ReadGuestBytes(g.data, g.byteSize, storage[i].data())) {
                return nullptr;
            }
            list->mBuffers[i] = {
                .mNumberChannels = g.channels,
                .mDataByteSize = g.byteSize,
                .mData = g.byteSize ? storage[i].data() : nullptr,
            };
        }
        return list;
    };

    std::vector<GuestAudioBuffer> inGuest, outGuest;
    std::vector<std::vector<uint8_t>> inStorage, outStorage;
    std::unique_ptr<uint8_t[]> inListStorage, outListStorage;
    AudioBufferList *inList = readGuestList(SlotU32(call, 2), inGuest,
        inStorage, inListStorage, true);
    AudioBufferList *outList = readGuestList(SlotU32(call, 3), outGuest,
        outStorage, outListStorage, false);
    if(!inList || !outList) return kAudio_ParamError;

    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->converter) return kAudio_ParamError;
        status = AudioConverterConvertComplexBuffer(entry->converter,
            frames, inList, outList);
    }
    if(outList->mNumberBuffers > outGuest.size()) return kAudio_ParamError;
    if(!WriteGuestU32(SlotU32(call, 3), outList->mNumberBuffers))
        return kAudio_ParamError;
    for(u32 i = 0; i < outList->mNumberBuffers; ++i) {
        const AudioBuffer &host = outList->mBuffers[i];
        GuestAudioBuffer updated = outGuest[i];
        if(host.mDataByteSize > outGuest[i].byteSize) return kAudio_ParamError;
        if(status == noErr && host.mDataByteSize &&
           !WriteGuestBytes(outGuest[i].data, host.mDataByteSize, host.mData)) {
            return kAudio_ParamError;
        }
        updated.channels = host.mNumberChannels;
        updated.byteSize = host.mDataByteSize;
        const u32 entryAddr = SlotU32(call, 3) +
            static_cast<u32>(sizeof(u32) + i * sizeof(GuestAudioBuffer));
        if(!WriteGuestBytes(entryAddr, sizeof(updated), &updated))
            return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioFormatGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 3)) return kAudio_ParamError;
    const u32 specSize = SlotU32(call, 1);
    if(specSize > kMaximumPropertyBytes || (specSize && !SlotU32(call, 2)))
        return kAudio_ParamError;
    std::vector<uint8_t> spec(specSize);
    if(specSize && !ReadGuestBytes(SlotU32(call, 2), specSize, spec.data()))
        return kAudio_ParamError;
    UInt32 outSize = 0;
    const OSStatus status = AudioFormatGetPropertyInfo(SlotU32(call, 0),
        specSize, specSize ? spec.data() : nullptr, &outSize);
    if(status == noErr && !WriteGuestU32(SlotU32(call, 3), outSize))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioFormatGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3)) return kAudio_ParamError;
    const u32 specSize = SlotU32(call, 1);
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedSize) ||
       specSize > kMaximumPropertyBytes ||
       requestedSize > kMaximumPropertyBytes ||
       (specSize && !SlotU32(call, 2)) ||
       (requestedSize && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> spec(specSize);
    if(specSize && !ReadGuestBytes(SlotU32(call, 2), specSize, spec.data()))
        return kAudio_ParamError;
    std::vector<uint8_t> out(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioFormatGetProperty(SlotU32(call, 0),
        specSize, specSize ? spec.data() : nullptr, &returnedSize,
        requestedSize ? out.data() : nullptr);
    if(!WriteGuestU32(SlotU32(call, 3), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           !WriteGuestBytes(SlotU32(call, 4), returnedSize, out.data())) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchExtAudioFileGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    if(!IsRawExtAudioFileProperty(SlotU32(call, 1)))
        return kExtAudioFileError_InvalidProperty;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    UInt32 dataSize = 0;
    Boolean isWritable = false;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = ExtAudioFileGetPropertyInfo(entry->file, SlotU32(call, 1),
            &dataSize, &isWritable);
    }
    if(status != noErr) return status;
    if((SlotU32(call, 2) && !WriteGuestU32(SlotU32(call, 2), dataSize)) ||
       (SlotU32(call, 3) &&
            !WriteGuestBytes(SlotU32(call, 3), 1, &isWritable))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchExtAudioFileTell(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1)) return kAudio_ParamError;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    SInt64 frameOffset = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = ExtAudioFileTell(entry->file, &frameOffset);
    }
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 1), sizeof(frameOffset), &frameOffset)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioFileSetProperty(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 byteCount = SlotU32(call, 2);
    if(byteCount > kMaximumPropertyBytes || (byteCount && !SlotU32(call, 3)))
        return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && !ReadGuestBytes(SlotU32(call, 3), byteCount, bytes.data()))
        return kAudio_ParamError;
    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->file) return kAudio_ParamError;
    return AudioFileSetProperty(entry->file, SlotU32(call, 1), byteCount,
        byteCount ? bytes.data() : nullptr);
}

OSStatus DispatchAudioConverterFillComplexBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 6) || !SlotU32(call, 1) ||
       !SlotU32(call, 3) || !SlotU32(call, 4)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioConverter(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    try {
        u32 requestedPackets = 0;
        u32 outputBufferCount = 0;
        if(!ReadGuestU32(SlotU32(call, 3), requestedPackets) ||
           !ReadGuestU32(SlotU32(call, 4), outputBufferCount) ||
           requestedPackets > kMaximumAudioBytes ||
           outputBufferCount == 0 ||
           outputBufferCount > kMaximumAudioBuffers ||
           (SlotU32(call, 5) && requestedPackets >
                kMaximumAudioBytes /
                    sizeof(AudioStreamPacketDescription))) {
            return kAudio_ParamError;
        }

        const uint64_t guestBuffersAddress =
            static_cast<uint64_t>(SlotU32(call, 4)) + sizeof(u32);
        const size_t guestBuffersBytes =
            static_cast<size_t>(outputBufferCount) *
                sizeof(GuestAudioBuffer);
        if(guestBuffersAddress > UINT32_MAX ||
           guestBuffersAddress + guestBuffersBytes >
                static_cast<uint64_t>(UINT32_MAX) + 1) {
            return kAudio_ParamError;
        }
        std::vector<GuestAudioBuffer> guestBuffers(outputBufferCount);
        if(!ReadGuestBytes(static_cast<u32>(guestBuffersAddress),
                guestBuffersBytes, guestBuffers.data())) {
            return kAudio_ParamError;
        }

        size_t totalAudioBytes = 0;
        std::vector<std::vector<uint8_t>> outputStorage(
            outputBufferCount);
        const size_t hostListSize = offsetof(AudioBufferList, mBuffers) +
            static_cast<size_t>(outputBufferCount) * sizeof(AudioBuffer);
        auto hostListStorage = std::make_unique<uint8_t[]>(hostListSize);
        memset(hostListStorage.get(), 0, hostListSize);
        AudioBufferList *hostList =
            reinterpret_cast<AudioBufferList *>(hostListStorage.get());
        hostList->mNumberBuffers = outputBufferCount;
        for(u32 index = 0; index < outputBufferCount; ++index) {
            const GuestAudioBuffer &guest = guestBuffers[index];
            if(guest.byteSize > kMaximumAudioBytes - totalAudioBytes ||
               (guest.byteSize && (!guest.data ||
                static_cast<uint64_t>(guest.data) + guest.byteSize >
                    static_cast<uint64_t>(UINT32_MAX) + 1))) {
                return kAudio_ParamError;
            }
            totalAudioBytes += guest.byteSize;
            outputStorage[index].resize(guest.byteSize);
            hostList->mBuffers[index].mNumberChannels = guest.channels;
            hostList->mBuffers[index].mDataByteSize = guest.byteSize;
            hostList->mBuffers[index].mData = guest.byteSize
                ? outputStorage[index].data() : nullptr;
        }

        std::vector<AudioStreamPacketDescription> packetDescriptions;
        if(SlotU32(call, 5)) packetDescriptions.resize(requestedPackets);

        UInt32 inputBytesPerPacket = 0;
        {
            AudioStreamBasicDescription inputDesc = {};
            UInt32 inputDescSize = sizeof(inputDesc);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(entry->converter &&
               AudioConverterGetProperty(
                   entry->converter,
                   kAudioConverterCurrentInputStreamDescription,
                   &inputDescSize, &inputDesc) == noErr) {
                inputBytesPerPacket = inputDesc.mBytesPerPacket;
            }
        }

        GuestAudioConverterCallbackStorage callbackStorage;
        if(!callbackStorage) return kAudio_MemFullError;
        AudioConverterInputContext inputContext = {
            .guestConverter = SlotU32(call, 0),
            .guestCallback = SlotU32(call, 1),
            .guestUserData = SlotU32(call, 2),
            .inputBytesPerPacket = inputBytesPerPacket,
            .storage = &callbackStorage,
            .audioStorage = &entry->callbackAudioStorage,
            .packetDescriptions =
                &entry->callbackPacketDescriptions,
        };

        UInt32 returnedPackets = requestedPackets;
        OSStatus status;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->converter) return kAudio_ParamError;
            AudioToolboxGuestHostCallQuiescence quiescence;
            status = AudioConverterFillComplexBuffer(
                entry->converter, AudioConverterInputCallbackBridge,
                &inputContext, &returnedPackets, hostList,
                packetDescriptions.empty()
                    ? nullptr : packetDescriptions.data());
        }

        const u32 returnedBufferCount = hostList->mNumberBuffers;
        if(returnedPackets > requestedPackets ||
           returnedBufferCount > outputBufferCount ||
           !WriteGuestU32(SlotU32(call, 3), returnedPackets) ||
           !WriteGuestU32(SlotU32(call, 4), returnedBufferCount)) {
            return kAudio_ParamError;
        }
        for(u32 index = 0; index < returnedBufferCount; ++index) {
            const AudioBuffer &host = hostList->mBuffers[index];
            if(host.mDataByteSize > guestBuffers[index].byteSize ||
               (host.mDataByteSize && !host.mData)) {
                return kAudio_ParamError;
            }
            const u32 guestBufferAddress = static_cast<u32>(
                guestBuffersAddress +
                    static_cast<uint64_t>(index) *
                        sizeof(GuestAudioBuffer));
            if(!WriteGuestU32(guestBufferAddress +
                    offsetof(GuestAudioBuffer, channels),
                    host.mNumberChannels) ||
               !WriteGuestU32(guestBufferAddress +
                    offsetof(GuestAudioBuffer, byteSize),
                    host.mDataByteSize) ||
               (host.mDataByteSize && !WriteGuestBytes(
                    guestBuffers[index].data, host.mDataByteSize,
                    host.mData))) {
                return kAudio_ParamError;
            }
        }
        if(!packetDescriptions.empty() && returnedPackets &&
           !WriteGuestBytes(SlotU32(call, 5),
                static_cast<size_t>(returnedPackets) *
                    sizeof(AudioStreamPacketDescription),
                packetDescriptions.data())) {
            return kAudio_ParamError;
        }
        return status;
    } catch(const std::bad_alloc &) {
        return kAudio_MemFullError;
    } catch(...) {
        return kAudio_ParamError;
    }
}

OSStatus PublishExtAudioFile(ExtAudioFileRef file, u32 guestOutFile) {
    const u32 token = InsertExtAudioFile(file);
    if(token && WriteGuestU32(guestOutFile, token)) return noErr;

    auto entry = token ? TakeExtAudioFile(token) : nullptr;
    if(entry) {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->file) {
            AudioToolboxGuestHostCallQuiescence quiescence;
            ExtAudioFileDispose(entry->file);
            entry->file = nullptr;
        }
    } else if(file) {
        AudioToolboxGuestHostCallQuiescence quiescence;
        ExtAudioFileDispose(file);
    }
    return kAudio_ParamError;
}

OSStatus PublishAudioFile(
        AudioFileID file, u32 guestOutAudioFile,
        std::unique_ptr<AudioFileCallbackContext> callbackContext = {}) {
    const u32 token = InsertAudioFile(file, std::move(callbackContext));
    if(token && WriteGuestU32(guestOutAudioFile, token)) return noErr;

    auto entry = token ? TakeAudioFile(token) : nullptr;
    if(entry) {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(entry->file) {
            AudioFileClose(entry->file);
            entry->file = nullptr;
        }
    } else if(file) {
        AudioFileClose(file);
    }
    return kAudio_ParamError;
}

OSStatus DispatchAudioFileGetPropertyInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const AudioFilePropertyID property = SlotU32(call, 1);
    UInt32 dataSize = 0;
    UInt32 isWritable = 0;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetPropertyInfo(entry->file, property,
            &dataSize, &isWritable);
        if(property == kAudioFilePropertyChannelLayout &&
           (status == kAudioFileBadPropertySizeError ||
            status == kAudioFileUnsupportedPropertyError)) {
            AudioStreamBasicDescription asbd = {};
            UInt32 asbdSize = sizeof(asbd);
            if(AudioFileGetProperty(entry->file, kAudioFilePropertyDataFormat,
                    &asbdSize, &asbd) == noErr &&
               (asbd.mChannelsPerFrame == 1 || asbd.mChannelsPerFrame == 2)) {
                constexpr UInt32 layoutHeaderSize =
                    offsetof(AudioChannelLayout, mChannelDescriptions);
                static_assert(layoutHeaderSize == 12);
                dataSize = layoutHeaderSize;
                isWritable = 0;
                status = noErr;
            }
        } else if(property == kAudioFilePropertyFormatList) {
            constexpr UInt32 kGuestFormatListItemSize = 44;
            if(status == noErr && dataSize > 0 &&
               (dataSize % sizeof(AudioFormatListItem)) == 0) {
                dataSize = (dataSize / sizeof(AudioFormatListItem)) *
                    kGuestFormatListItemSize;
            } else if(status == kAudioFileUnsupportedPropertyError ||
                      status == kAudioFileBadPropertySizeError ||
                      dataSize == 0) {
                AudioStreamBasicDescription asbd = {};
                UInt32 asbdSize = sizeof(asbd);
                if(AudioFileGetProperty(entry->file,
                        kAudioFilePropertyDataFormat, &asbdSize, &asbd) == noErr) {
                    dataSize = kGuestFormatListItemSize;
                    isWritable = 0;
                    status = noErr;
                }
            }
        }
    }
    if(status != noErr) return status;
    if((SlotU32(call, 2) &&
            !WriteGuestU32(SlotU32(call, 2), dataSize)) ||
       (SlotU32(call, 3) &&
            !WriteGuestU32(SlotU32(call, 3), isWritable))) {
        return kAudio_ParamError;
    }
    return noErr;
}

bool AudioFileGlobalInfoUsesCFObjectSpecifier(AudioFilePropertyID prop) {
    switch(prop) {
        case kAudioFileGlobalInfo_TypesForExtension:
        case kAudioFileGlobalInfo_TypesForUTI:
        case kAudioFileGlobalInfo_TypesForMIMEType:
            return true;
        default:
            return false;
    }
}

bool AudioFileGlobalInfoReturnsCFObject(AudioFilePropertyID prop) {
    switch(prop) {
        case kAudioFileGlobalInfo_FileTypeName:
        case kAudioFileGlobalInfo_AllExtensions:
        case kAudioFileGlobalInfo_AllUTIs:
        case kAudioFileGlobalInfo_AllMIMETypes:
        case kAudioFileGlobalInfo_ExtensionsForType:
        case kAudioFileGlobalInfo_UTIsForType:
        case kAudioFileGlobalInfo_MIMETypesForType:
            return true;
        default:
            return false;
    }
}

OSStatus DispatchAudioFileGetGlobalInfoSize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioFilePropertyID prop = SlotU32(call, 0);
    const u32 specSize = SlotU32(call, 1);
    const u32 specAddr = SlotU32(call, 2);
    const u32 outSizeAddr = SlotU32(call, 3);
    if(!outSizeAddr || specSize > kMaximumAudioBytes) return kAudio_ParamError;

    UInt32 dataSize = 0;
    OSStatus status = noErr;
    if(AudioFileGlobalInfoUsesCFObjectSpecifier(prop)) {
        if(specSize != sizeof(u32) || !specAddr) return kAudio_ParamError;
        u32 guestObj = 0;
        if(!ReadGuestU32(specAddr, guestObj) || !guestObj)
            return kAudio_ParamError;
        CFTypeRef hostObj = reinterpret_cast<CFTypeRef>(
            static_cast<uintptr_t>(LC32LookupHostMapping(guestObj)));
        if(!hostObj) return kAudio_ParamError;
        status = AudioFileGetGlobalInfoSize(
            prop, sizeof(CFTypeRef), &hostObj, &dataSize);
    } else {
        std::vector<uint8_t> specBuf(specSize);
        if(specSize && (!specAddr ||
                !ReadGuestBytes(specAddr, specSize, specBuf.data()))) {
            return kAudio_ParamError;
        }
        status = AudioFileGetGlobalInfoSize(
            prop, specSize, specSize ? specBuf.data() : nullptr, &dataSize);
    }
    if(status != noErr) return status;
    if(AudioFileGlobalInfoReturnsCFObject(prop)) dataSize = sizeof(u32);
    return WriteGuestU32(outSizeAddr, dataSize) ? noErr : kAudio_ParamError;
}

OSStatus DispatchAudioFileGetGlobalInfo(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    const AudioFilePropertyID prop = SlotU32(call, 0);
    const u32 specSize = SlotU32(call, 1);
    const u32 specAddr = SlotU32(call, 2);
    const u32 ioSizeAddr = SlotU32(call, 3);
    const u32 outDataAddr = SlotU32(call, 4);
    if(!ioSizeAddr || !outDataAddr || specSize > kMaximumAudioBytes)
        return kAudio_ParamError;

    u32 guestSize = 0;
    if(!ReadGuestU32(ioSizeAddr, guestSize) || guestSize > kMaximumAudioBytes)
        return kAudio_ParamError;

    CFTypeRef cfSpec = nullptr;
    std::vector<uint8_t> rawSpec;
    void *hostSpec = nullptr;
    UInt32 hostSpecSize = 0;
    if(AudioFileGlobalInfoUsesCFObjectSpecifier(prop)) {
        if(specSize != sizeof(u32) || !specAddr) return kAudio_ParamError;
        u32 guestObj = 0;
        if(!ReadGuestU32(specAddr, guestObj) || !guestObj)
            return kAudio_ParamError;
        cfSpec = reinterpret_cast<CFTypeRef>(
            static_cast<uintptr_t>(LC32LookupHostMapping(guestObj)));
        if(!cfSpec) return kAudio_ParamError;
        hostSpec = &cfSpec;
        hostSpecSize = sizeof(CFTypeRef);
    } else if(specSize) {
        if(!specAddr) return kAudio_ParamError;
        rawSpec.resize(specSize);
        if(!ReadGuestBytes(specAddr, specSize, rawSpec.data()))
            return kAudio_ParamError;
        hostSpec = rawSpec.data();
        hostSpecSize = specSize;
    }

    if(AudioFileGlobalInfoReturnsCFObject(prop)) {
        if(guestSize < sizeof(u32)) return kAudio_ParamError;
        CFTypeRef nativeObj = nullptr;
        UInt32 nativeSize = sizeof(CFTypeRef);
        const OSStatus status = AudioFileGetGlobalInfo(
            prop, hostSpecSize, hostSpec, &nativeSize, &nativeObj);
        if(status != noErr) return status;
        const u32 guestObj = nativeObj
            ? LC32GuestObjectForOwnedHostObject(nativeObj) : 0;
        if(!WriteGuestU32(outDataAddr, guestObj) ||
           !WriteGuestU32(ioSizeAddr, sizeof(u32))) {
            return kAudio_ParamError;
        }
        return noErr;
    }

    std::vector<uint8_t> outBuf(guestSize);
    UInt32 nativeSize = guestSize;
    const OSStatus status = AudioFileGetGlobalInfo(
        prop, hostSpecSize, hostSpec, &nativeSize,
        guestSize ? outBuf.data() : nullptr);
    if(status != noErr) return status;
    if(nativeSize > guestSize) return kAudio_ParamError;
    if((nativeSize && !WriteGuestBytes(outDataAddr, nativeSize, outBuf.data())) ||
       !WriteGuestU32(ioSizeAddr, nativeSize)) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioFileGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const AudioFilePropertyID property = SlotU32(call, 1);
    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 3))) {
        return kAudio_ParamError;
    }

    if(property == kAudioFilePropertyFormatList) {
        constexpr UInt32 kGuestFormatListItemSize = 44;
        std::vector<AudioFormatListItem> hostItems;
        OSStatus flstStatus;
        {
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file) return kAudio_ParamError;
            UInt32 hostSize = 0;
            UInt32 writable = 0;
            flstStatus = AudioFileGetPropertyInfo(
                entry->file, kAudioFilePropertyFormatList, &hostSize, &writable);
            if(flstStatus == noErr && hostSize > 0 &&
               (hostSize % sizeof(AudioFormatListItem)) == 0 &&
               hostSize <= kMaximumPropertyBytes) {
                hostItems.resize(hostSize / sizeof(AudioFormatListItem));
                UInt32 actualSize = hostSize;
                flstStatus = AudioFileGetProperty(
                    entry->file, kAudioFilePropertyFormatList,
                    &actualSize, hostItems.data());
                if(flstStatus == noErr &&
                   (actualSize % sizeof(AudioFormatListItem)) == 0) {
                    hostItems.resize(actualSize / sizeof(AudioFormatListItem));
                } else {
                    hostItems.clear();
                }
            }
            if(hostItems.empty()) {
                AudioStreamBasicDescription asbd = {};
                UInt32 asbdSize = sizeof(asbd);
                if(AudioFileGetProperty(entry->file,
                        kAudioFilePropertyDataFormat,
                        &asbdSize, &asbd) == noErr) {
                    AudioFormatListItem synth = {};
                    synth.mASBD = asbd;
                    if(asbd.mChannelsPerFrame == 1) {
                        synth.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
                    } else if(asbd.mChannelsPerFrame == 2) {
                        synth.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo;
                    } else {
                        synth.mChannelLayoutTag =
                            kAudioChannelLayoutTag_Unknown | asbd.mChannelsPerFrame;
                    }
                    hostItems.push_back(synth);
                    flstStatus = noErr;
                }
            }
        }
        if(flstStatus != noErr || hostItems.empty()) {
            (void)WriteGuestU32(SlotU32(call, 2), 0);
            return flstStatus != noErr ? flstStatus : kAudioFileUnsupportedPropertyError;
        }
        const size_t totalGuestBytes = hostItems.size() * kGuestFormatListItemSize;
        if(requestedSize < kGuestFormatListItemSize) {
            if(!WriteGuestU32(SlotU32(call, 2),
                    static_cast<u32>(totalGuestBytes))) {
                return kAudio_ParamError;
            }
            return kAudioFileBadPropertySizeError;
        }
        const size_t copyCount = std::min<size_t>(
            hostItems.size(), requestedSize / kGuestFormatListItemSize);
        const u32 returnedBytes =
            static_cast<u32>(copyCount * kGuestFormatListItemSize);
        std::vector<uint8_t> packed(returnedBytes);
        for(size_t i = 0; i < copyCount; ++i) {
            memcpy(packed.data() + i * kGuestFormatListItemSize,
                &hostItems[i], kGuestFormatListItemSize);
        }
        if(!WriteGuestU32(SlotU32(call, 2), returnedBytes) ||
           Dynarmic_mem_1write(SlotU32(call, 3), returnedBytes,
               reinterpret_cast<char *>(packed.data())) != 0) {
            return kAudio_ParamError;
        }
        return noErr;
    }

    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileGetProperty(entry->file, property,
            &returnedSize, requestedSize ? bytes.data() : nullptr);
        if(property == kAudioFilePropertyChannelLayout &&
           (status == kAudioFileBadPropertySizeError ||
            status == kAudioFileUnsupportedPropertyError)) {
            AudioStreamBasicDescription asbd = {};
            UInt32 asbdSize = sizeof(asbd);
            if(AudioFileGetProperty(entry->file, kAudioFilePropertyDataFormat,
                    &asbdSize, &asbd) == noErr &&
               (asbd.mChannelsPerFrame == 1 || asbd.mChannelsPerFrame == 2)) {
                constexpr UInt32 layoutHeaderSize =
                    offsetof(AudioChannelLayout, mChannelDescriptions);
                static_assert(layoutHeaderSize == 12);
                returnedSize = layoutHeaderSize;
                if(requestedSize >= layoutHeaderSize && SlotU32(call, 3)) {
                    AudioChannelLayout layout = {};
                    layout.mChannelLayoutTag = (asbd.mChannelsPerFrame == 1)
                        ? kAudioChannelLayoutTag_Mono
                        : kAudioChannelLayoutTag_Stereo;
                    memcpy(bytes.data(), &layout, layoutHeaderSize);
                    status = noErr;
                } else {
                    status = kAudioFileBadPropertySizeError;
                }
            }
        }
    }

    if(!WriteGuestU32(SlotU32(call, 2), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           Dynarmic_mem_1write(SlotU32(call, 3), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioFileReadBytes(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedBytes) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> bytes(requestedBytes ? requestedBytes : 1);
    UInt32 returnedBytes = requestedBytes;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadBytes(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)),
            static_cast<SInt64>(call.slots[2]), &returnedBytes,
            requestedBytes ? bytes.data() : nullptr);
    }

    if(!WriteGuestU32(SlotU32(call, 3), returnedBytes))
        return kAudio_ParamError;
    if(status == noErr && returnedBytes) {
        if(returnedBytes > requestedBytes ||
           Dynarmic_mem_1write(SlotU32(call, 4), returnedBytes,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus AudioFilePacketSizeUpperBound(
        const std::shared_ptr<AudioFileEntry> &entry,
        UInt32 &packetSize) {
    UInt32 propertySize = sizeof(packetSize);
    OSStatus status = AudioFileGetProperty(entry->file,
        kAudioFilePropertyPacketSizeUpperBound, &propertySize, &packetSize);
    if(status == noErr && propertySize == sizeof(packetSize)) return noErr;

    packetSize = 0;
    propertySize = sizeof(packetSize);
    status = AudioFileGetProperty(entry->file,
        kAudioFilePropertyMaximumPacketSize, &propertySize, &packetSize);
    if(status == noErr && propertySize != sizeof(packetSize))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioFileReadPackets(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7) || !SlotU32(call, 2) ||
       !SlotU32(call, 5)) return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedPackets = 0;
    if(!ReadGuestU32(SlotU32(call, 5), requestedPackets))
        return kAudio_ParamError;

    UInt32 packetSize = 0;
    bool returnsPacketDescriptions = false;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFilePacketSizeUpperBound(entry, packetSize);
        if(status == noErr && SlotU32(call, 3)) {
            AudioStreamBasicDescription format = {};
            UInt32 formatSize = sizeof(format);
            status = AudioFileGetProperty(entry->file,
                kAudioFilePropertyDataFormat, &formatSize, &format);
            if(status == noErr && formatSize != sizeof(format))
                status = kAudio_ParamError;
            returnsPacketDescriptions = status == noErr &&
                format.mBytesPerPacket == 0;
        }
    }
    if(status != noErr) return status;
    if(requestedPackets && packetSize == 0) return kAudio_ParamError;
    if(packetSize && requestedPackets > kMaximumAudioBytes / packetSize)
        return kAudio_ParamError;
    const size_t bufferCapacity =
        static_cast<size_t>(packetSize) * requestedPackets;
    if(bufferCapacity && !SlotU32(call, 6)) return kAudio_ParamError;

    std::vector<uint8_t> bytes(bufferCapacity ? bufferCapacity : 1);
    std::vector<AudioStreamPacketDescription> packetDescriptions;
    if(returnsPacketDescriptions) {
        if(requestedPackets >
            kMaximumAudioBytes / sizeof(AudioStreamPacketDescription)) {
            return kAudio_ParamError;
        }
        packetDescriptions.resize(requestedPackets);
    }

    UInt32 returnedBytes = 0;
    UInt32 returnedPackets = requestedPackets;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadPackets(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)), &returnedBytes,
            packetDescriptions.empty() ? nullptr : packetDescriptions.data(),
            static_cast<SInt64>(call.slots[4]), &returnedPackets,
            bufferCapacity ? bytes.data() : nullptr);
    }

    if(returnedBytes > bufferCapacity || returnedPackets > requestedPackets ||
       !WriteGuestU32(SlotU32(call, 2), returnedBytes) ||
       !WriteGuestU32(SlotU32(call, 5), returnedPackets)) {
        return kAudio_ParamError;
    }
    if(returnedBytes && Dynarmic_mem_1write(SlotU32(call, 6), returnedBytes,
            reinterpret_cast<char *>(bytes.data())) != 0) {
        return kAudio_ParamError;
    }
    if(!packetDescriptions.empty() && returnedPackets) {
        const size_t descriptorBytes = static_cast<size_t>(returnedPackets) *
            sizeof(GuestAudioStreamPacketDescription);
        if(Dynarmic_mem_1write(SlotU32(call, 3), descriptorBytes,
                reinterpret_cast<char *>(packetDescriptions.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioFileReadPacketData(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7) || !SlotU32(call, 2) ||
       !SlotU32(call, 5)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    u32 requestedPackets = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedBytes) ||
       !ReadGuestU32(SlotU32(call, 5), requestedPackets) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 6)) ||
       (SlotU32(call, 3) && requestedPackets >
            kMaximumAudioBytes /
                sizeof(AudioStreamPacketDescription))) {
        return kAudio_ParamError;
    }

    std::vector<uint8_t> bytes(requestedBytes ? requestedBytes : 1);
    std::vector<AudioStreamPacketDescription> packetDescriptions;
    if(SlotU32(call, 3)) packetDescriptions.resize(requestedPackets);

    UInt32 returnedBytes = requestedBytes;
    UInt32 returnedPackets = requestedPackets;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileReadPacketData(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)), &returnedBytes,
            packetDescriptions.empty() ? nullptr : packetDescriptions.data(),
            static_cast<SInt64>(call.slots[4]), &returnedPackets,
            requestedBytes ? bytes.data() : nullptr);
    }

    if(returnedBytes > requestedBytes ||
       returnedPackets > requestedPackets ||
       !WriteGuestU32(SlotU32(call, 2), returnedBytes) ||
       !WriteGuestU32(SlotU32(call, 5), returnedPackets) ||
       (returnedBytes && !WriteGuestBytes(
            SlotU32(call, 6), returnedBytes, bytes.data()))) {
        return kAudio_ParamError;
    }
    if(!packetDescriptions.empty() && returnedPackets) {
        const size_t descriptorBytes =
            static_cast<size_t>(returnedPackets) *
                sizeof(GuestAudioStreamPacketDescription);
        if(!WriteGuestBytes(SlotU32(call, 3), descriptorBytes,
                packetDescriptions.data())) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchAudioFileWriteBytes(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 3))
        return kAudio_ParamError;
    auto entry = FindAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedBytes = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedBytes) ||
       requestedBytes > kMaximumAudioBytes ||
       (requestedBytes && !SlotU32(call, 4))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedBytes);
    if(requestedBytes && Dynarmic_mem_1read(SlotU32(call, 4),
            requestedBytes, reinterpret_cast<char *>(bytes.data())) != 0) {
        return kAudio_ParamError;
    }

    UInt32 writtenBytes = requestedBytes;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = AudioFileWriteBytes(entry->file,
            static_cast<Boolean>(SlotU32(call, 1)),
            static_cast<SInt64>(call.slots[2]), &writtenBytes,
            requestedBytes ? bytes.data() : nullptr);
    }
    if(writtenBytes > requestedBytes ||
       !WriteGuestU32(SlotU32(call, 3), writtenBytes)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchExtAudioFileGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    if(!IsRawExtAudioFileProperty(SlotU32(call, 1)))
        return kExtAudioFileError_InvalidProperty;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 2), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 3))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    OSStatus status;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        status = ExtAudioFileGetProperty(entry->file, SlotU32(call, 1),
            &returnedSize, requestedSize ? bytes.data() : nullptr);
    }
    if(!WriteGuestU32(SlotU32(call, 2), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize) {
        if(returnedSize > requestedSize ||
           Dynarmic_mem_1write(SlotU32(call, 3), returnedSize,
               reinterpret_cast<char *>(bytes.data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

OSStatus DispatchExtAudioFileSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    if(!IsRawExtAudioFileProperty(SlotU32(call, 1)))
        return kExtAudioFileError_InvalidProperty;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 byteCount = SlotU32(call, 2);
    if(byteCount > kMaximumPropertyBytes ||
       (byteCount && !SlotU32(call, 3))) return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && Dynarmic_mem_1read(SlotU32(call, 3), byteCount,
            reinterpret_cast<char *>(bytes.data())) != 0)
        return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->file) return kAudio_ParamError;
    return ExtAudioFileSetProperty(entry->file, SlotU32(call, 1),
        byteCount, byteCount ? bytes.data() : nullptr);
}

OSStatus DispatchExtAudioFileCreateWithURL(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 6) || !SlotU32(call, 2) || !SlotU32(call, 5))
        return kAudio_ParamError;
    CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
    if(!url) return kAudio_ParamError;
    AudioStreamBasicDescription streamDesc = {};
    if(Dynarmic_mem_1read(SlotU32(call, 2), sizeof(streamDesc),
            reinterpret_cast<char *>(&streamDesc)) != 0) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> layoutBytes;
    const AudioChannelLayout *layoutPtr = nullptr;
    const u32 guestLayout = SlotU32(call, 3);
    if(guestLayout) {
        struct GuestAudioChannelLayoutHeader {
            u32 mChannelLayoutTag;
            u32 mChannelBitmap;
            u32 mNumberChannelDescriptions;
        } header = {};
        if(Dynarmic_mem_1read(guestLayout, sizeof(header),
                reinterpret_cast<char *>(&header)) != 0) {
            return kAudio_ParamError;
        }
        if(header.mNumberChannelDescriptions >
           (kMaximumPropertyBytes - offsetof(AudioChannelLayout, mChannelDescriptions)) /
               sizeof(AudioChannelDescription)) {
            return kAudio_ParamError;
        }
        const size_t layoutSize =
            offsetof(AudioChannelLayout, mChannelDescriptions) +
            static_cast<size_t>(header.mNumberChannelDescriptions) *
                sizeof(AudioChannelDescription);
        layoutBytes.resize(layoutSize);
        if(Dynarmic_mem_1read(guestLayout, layoutSize,
                reinterpret_cast<char *>(layoutBytes.data())) != 0) {
            return kAudio_ParamError;
        }
        layoutPtr = reinterpret_cast<const AudioChannelLayout *>(
            layoutBytes.data());
    }
    ExtAudioFileRef file = nullptr;
    const OSStatus status = ExtAudioFileCreateWithURL(
        url, SlotU32(call, 1), &streamDesc, layoutPtr, SlotU32(call, 4), &file);
    if(status != noErr) return status;
    return PublishExtAudioFile(file, SlotU32(call, 5));
}

OSStatus DispatchExtAudioFileWrite(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const u32 frameCount = SlotU32(call, 1);
    u32 bufferCount = 0;
    if(!ReadGuestU32(SlotU32(call, 2), bufferCount) ||
       bufferCount == 0 || bufferCount > kMaximumAudioBuffers) {
        return kAudio_ParamError;
    }

    std::vector<GuestAudioBuffer> guestBuffers(bufferCount);
    const size_t guestBytes = guestBuffers.size() * sizeof(GuestAudioBuffer);
    const uint64_t guestBuffersAddress =
        static_cast<uint64_t>(SlotU32(call, 2)) + sizeof(u32);
    if(guestBuffersAddress > UINT32_MAX ||
       guestBuffersAddress + guestBytes >
           static_cast<uint64_t>(UINT32_MAX) + 1 ||
       Dynarmic_mem_1read(static_cast<u32>(guestBuffersAddress), guestBytes,
            reinterpret_cast<char *>(guestBuffers.data())) != 0) {
        return kAudio_ParamError;
    }

    size_t totalAudioBytes = 0;
    std::vector<std::vector<uint8_t>> storage(bufferCount);
    const size_t hostListSize = offsetof(AudioBufferList, mBuffers) +
        static_cast<size_t>(bufferCount) * sizeof(AudioBuffer);
    auto hostListStorage = std::make_unique<uint8_t[]>(hostListSize);
    memset(hostListStorage.get(), 0, hostListSize);
    AudioBufferList *hostList =
        reinterpret_cast<AudioBufferList *>(hostListStorage.get());
    hostList->mNumberBuffers = bufferCount;
    for(u32 index = 0; index < bufferCount; ++index) {
        const GuestAudioBuffer &guest = guestBuffers[index];
        if(guest.byteSize > kMaximumAudioBytes - totalAudioBytes ||
           (guest.byteSize && (!guest.data ||
            static_cast<uint64_t>(guest.data) + guest.byteSize >
                static_cast<uint64_t>(UINT32_MAX) + 1))) {
            return kAudio_ParamError;
        }
        totalAudioBytes += guest.byteSize;
        storage[index].resize(guest.byteSize);
        if(guest.byteSize && Dynarmic_mem_1read(guest.data, guest.byteSize,
                reinterpret_cast<char *>(storage[index].data())) != 0) {
            return kAudio_ParamError;
        }
        hostList->mBuffers[index].mNumberChannels = guest.channels;
        hostList->mBuffers[index].mDataByteSize = guest.byteSize;
        hostList->mBuffers[index].mData = guest.byteSize
            ? storage[index].data() : nullptr;
    }

    std::lock_guard<std::mutex> lock(entry->mutex);
    if(!entry->file) return kAudio_ParamError;
    return ExtAudioFileWrite(entry->file, frameCount, hostList);
}

OSStatus DispatchExtAudioFileRead(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindExtAudioFile(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    u32 frameCount = 0;
    u32 bufferCount = 0;
    if(!ReadGuestU32(SlotU32(call, 1), frameCount) ||
       !ReadGuestU32(SlotU32(call, 2), bufferCount) ||
       bufferCount == 0 || bufferCount > kMaximumAudioBuffers) {
        return kAudio_ParamError;
    }

    std::vector<GuestAudioBuffer> guestBuffers(bufferCount);
    const size_t guestBytes = guestBuffers.size() * sizeof(GuestAudioBuffer);
    const uint64_t guestBuffersAddress =
        static_cast<uint64_t>(SlotU32(call, 2)) + sizeof(u32);
    if(guestBuffersAddress > UINT32_MAX ||
       guestBuffersAddress + guestBytes >
           static_cast<uint64_t>(UINT32_MAX) + 1 ||
       Dynarmic_mem_1read(static_cast<u32>(guestBuffersAddress), guestBytes,
            reinterpret_cast<char *>(guestBuffers.data())) != 0) {
        return kAudio_ParamError;
    }

    size_t totalAudioBytes = 0;
    std::vector<std::vector<uint8_t>> storage(bufferCount);
    const size_t hostListSize = offsetof(AudioBufferList, mBuffers) +
        static_cast<size_t>(bufferCount) * sizeof(AudioBuffer);
    auto hostListStorage = std::make_unique<uint8_t[]>(hostListSize);
    memset(hostListStorage.get(), 0, hostListSize);
    AudioBufferList *hostList =
        reinterpret_cast<AudioBufferList *>(hostListStorage.get());
    hostList->mNumberBuffers = bufferCount;
    for(u32 index = 0; index < bufferCount; ++index) {
        const GuestAudioBuffer &guest = guestBuffers[index];
        if(guest.byteSize > kMaximumAudioBytes - totalAudioBytes ||
           (guest.byteSize && (!guest.data ||
            static_cast<uint64_t>(guest.data) + guest.byteSize >
                static_cast<uint64_t>(UINT32_MAX) + 1)))
            return kAudio_ParamError;
        totalAudioBytes += guest.byteSize;
        storage[index].resize(guest.byteSize);
        hostList->mBuffers[index].mNumberChannels = guest.channels;
        hostList->mBuffers[index].mDataByteSize = guest.byteSize;
        hostList->mBuffers[index].mData = guest.byteSize
            ? storage[index].data() : nullptr;
    }

    std::vector<u32> writtenBytes(bufferCount, 0);
    UInt32 totalFramesRead = 0;
    OSStatus status = noErr;
    {
        std::lock_guard<std::mutex> lock(entry->mutex);
        if(!entry->file) return kAudio_ParamError;
        // Compressed codecs can return short reads before EOF; loop until the
        // requested frame count is filled, EOF (0), buffer full, or error.
        while(totalFramesRead < frameCount) {
            bool bufferFull = false;
            for(u32 index = 0; index < bufferCount; ++index) {
                const u32 cap = guestBuffers[index].byteSize;
                const u32 used = writtenBytes[index];
                if(cap && used >= cap) {
                    bufferFull = true;
                    break;
                }
                const u32 remaining = cap - used;
                hostList->mBuffers[index].mNumberChannels =
                    guestBuffers[index].channels;
                hostList->mBuffers[index].mDataByteSize = remaining;
                hostList->mBuffers[index].mData = remaining
                    ? (storage[index].data() + used) : nullptr;
            }
            if(bufferFull) break;
            UInt32 ioFrames = frameCount - totalFramesRead;
            status = ExtAudioFileRead(entry->file, &ioFrames, hostList);
            if(status != noErr || ioFrames == 0) break;
            bool overflow = false;
            for(u32 index = 0; index < bufferCount; ++index) {
                const u32 remaining =
                    guestBuffers[index].byteSize - writtenBytes[index];
                const u32 chunkBytes = hostList->mBuffers[index].mDataByteSize;
                if(chunkBytes > remaining) {
                    overflow = true;
                    break;
                }
                writtenBytes[index] += chunkBytes;
            }
            if(overflow) {
                status = kAudio_ParamError;
                break;
            }
            totalFramesRead += ioFrames;
        }
    }
    if(!WriteGuestU32(SlotU32(call, 1), totalFramesRead))
        return kAudio_ParamError;
    for(u32 index = 0; index < bufferCount; ++index) {
        const u32 returnedBytes = writtenBytes[index];
        const u32 guestBufferAddress = static_cast<u32>(
            guestBuffersAddress + index * sizeof(GuestAudioBuffer));
        if(!WriteGuestU32(guestBufferAddress + offsetof(GuestAudioBuffer, byteSize),
                          returnedBytes)) return kAudio_ParamError;
        if(status == noErr && returnedBytes &&
           Dynarmic_mem_1write(guestBuffers[index].data, returnedBytes,
               reinterpret_cast<char *>(storage[index].data())) != 0) {
            return kAudio_ParamError;
        }
    }
    return status;
}

bool IsRawAudioQueueProperty(AudioQueuePropertyID property) {
    switch(property) {
        case kAudioQueueProperty_IsRunning:
        case kAudioQueueProperty_MagicCookie:
        case kAudioQueueProperty_MaximumOutputPacketSize:
        case kAudioQueueProperty_StreamDescription:
        case kAudioQueueProperty_ChannelLayout:
        case kAudioQueueProperty_EnableLevelMetering:
        case kAudioQueueProperty_CurrentLevelMeter:
        case kAudioQueueProperty_CurrentLevelMeterDB:
        case kAudioQueueProperty_EnableTimePitch:
        case kAudioQueueProperty_TimePitchAlgorithm:
        case kAudioQueueProperty_TimePitchBypass:
        case kAudioQueueProperty_HardwareCodecPolicy:
        case kAudioQueueProperty_DecodeBufferSizeFrames:
        case kAudioQueueProperty_ConverterError:
            return true;
        default:
            return false;
    }
}

OSStatus DispatchAudioQueueNew(
        const LC32AudioToolboxCall &call,
        AudioQueueDirection direction) {
    if(!RequireSlots(call, 8) || !SlotU32(call, 0) ||
       !SlotU32(call, 1) || !SlotU32(call, 2) ||
       !SlotU32(call, 7) || !WriteGuestU32(SlotU32(call, 7), 0)) {
        return kAudio_ParamError;
    }

    AudioStreamBasicDescription format = {};
    if(!ReadGuestBytes(SlotU32(call, 0), sizeof(format), &format))
        return kAudio_ParamError;

    /*
     * Older iOS AudioQueue implementations ignored mReserved, and some old
     * clients (including this YouTube build) did not initialize it.  Modern
     * simulator AudioToolbox preserves the garbage value until RemoteIO is
     * started, where it fails with the private status -66628.  Reserved ASBD
     * fields are required to be zero at an API boundary.
     */
    format.mReserved = 0;

    auto entry = std::make_shared<AudioQueueEntry>();
    entry->token = AllocateAudioQueueToken();
    entry->direction = direction;
    entry->guestCallback = SlotU32(call, 1);
    entry->guestCallbackThunk = SlotU32(call, 2);
    entry->guestUserData = SlotU32(call, 3);
    if(!entry->token) return kAudio_MemFullError;

    AudioQueueRef queue = nullptr;
    OSStatus status = noErr;
    if(direction == AudioQueueDirection::Input) {
        status = AudioQueueNewInput(&format,
            AudioQueueInputCallbackBridge, entry.get(),
            SlotHostObject<CFRunLoopRef>(call, 4),
            SlotHostObject<CFStringRef>(call, 5), SlotU32(call, 6),
            &queue);
    } else {
        status = AudioQueueNewOutput(&format,
            AudioQueueOutputCallbackBridge, entry.get(),
            SlotHostObject<CFRunLoopRef>(call, 4),
            SlotHostObject<CFStringRef>(call, 5), SlotU32(call, 6),
            &queue);
    }
    if(status != noErr) return status;
    entry->queue = queue;

    const bool published = PublishAudioQueue(entry);
    if(!published || !WriteGuestU32(SlotU32(call, 7), entry->token)) {
        if(published) (void)TakeAudioQueue(entry->token);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->disposing = true;
            entry->disposed.store(true, std::memory_order_release);
        }
        const OSStatus disposeStatus = AudioQueueDispose(queue, true);
        {
            std::lock_guard<std::mutex> lock(entry->stateMutex);
            entry->queue = nullptr;
        }
        if(disposeStatus != noErr) QuarantineAudioQueue(entry);
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueNewInput(
        const LC32AudioToolboxCall &call) {
    return DispatchAudioQueueNew(call, AudioQueueDirection::Input);
}

OSStatus DispatchAudioQueueNewOutput(
        const LC32AudioToolboxCall &call) {
    return DispatchAudioQueueNew(call, AudioQueueDirection::Output);
}

OSStatus DispatchAudioQueueAllocateBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 7)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    const u32 byteCapacity = SlotU32(call, 1);
    const u32 packetCapacity = SlotU32(call, 2);
    const u32 guestBuffer = SlotU32(call, 3);
    const u32 guestAudioData = SlotU32(call, 4);
    const u32 guestPacketDescriptions = SlotU32(call, 5);
    const u32 guestCallbackStorage = SlotU32(call, 6);
    if(byteCapacity > kMaximumAudioBytes ||
       packetCapacity > kMaximumAudioBytes /
            sizeof(AudioStreamPacketDescription) ||
       !guestBuffer || (byteCapacity && !guestAudioData) ||
       (packetCapacity && !guestPacketDescriptions) ||
       !guestCallbackStorage) {
        return kAudio_ParamError;
    }

    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioDataBytesCapacity != byteCapacity ||
       mirror.audioData != guestAudioData ||
       mirror.audioDataByteSize != 0 ||
       mirror.packetDescriptionCapacity != packetCapacity ||
       mirror.packetDescriptions != guestPacketDescriptions ||
       mirror.packetDescriptionCount != 0) {
        return kAudioQueueErr_InvalidBuffer;
    }

    AudioQueueBufferRef nativeBuffer = nullptr;
    const OSStatus status = packetCapacity
        ? AudioQueueAllocateBufferWithPacketDescriptions(queue,
            byteCapacity, packetCapacity, &nativeBuffer)
        : AudioQueueAllocateBuffer(queue, byteCapacity, &nativeBuffer);
    if(status != noErr) return status;

    auto buffer = std::make_shared<AudioQueueBufferEntry>();
    buffer->nativeBuffer = nativeBuffer;
    buffer->guestBuffer = guestBuffer;
    buffer->guestAudioData = guestAudioData;
    buffer->audioDataCapacity = byteCapacity;
    buffer->guestPacketDescriptions = guestPacketDescriptions;
    buffer->packetDescriptionCapacity = packetCapacity;
    buffer->guestCallbackStorage = guestCallbackStorage;
    bool inserted = false;
    {
        std::lock_guard<std::mutex> lock(entry->buffersMutex);
        if(!entry->disposed.load(std::memory_order_acquire)) {
            const auto guestResult =
                entry->buffersByGuest.emplace(guestBuffer, buffer);
            if(guestResult.second) {
                const auto nativeResult =
                    entry->buffersByNative.emplace(nativeBuffer, buffer);
                if(nativeResult.second) {
                    inserted = true;
                } else {
                    entry->buffersByGuest.erase(guestResult.first);
                }
            }
        }
    }
    if(!inserted) {
        (void)AudioQueueFreeBuffer(queue, nativeBuffer);
        return kAudioQueueErr_InvalidBuffer;
    }
    return noErr;
}

OSStatus DispatchAudioQueueEnqueueBuffer(
        const LC32AudioToolboxCall &call, bool withParameters = false) {
    if(!RequireSlots(call, withParameters ? 5 : 4)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 1));
    if(!queueUse || !buffer) {
        fprintf(stderr,
            "LC32: AudioQueueEnqueueBuffer rejected unknown queue/buffer "
            "(queue=0x%x buffer=0x%x queue-found=%d buffer-found=%d)\n",
            SlotU32(call, 0), SlotU32(call, 1), entry != nullptr,
            buffer != nullptr);
        return kAudioQueueErr_InvalidBuffer;
    }
    AudioQueueRef queue = queueUse.queue();

    LC32AudioQueueEnqueueParameters options = {};
    AudioTimeStamp start = {}, actualStart = {};
    std::vector<AudioQueueParameterEvent> parameters;
    if(withParameters) {
        static_assert(sizeof(LC32AudioQueueEnqueueParameters) == 24);
        static_assert(sizeof(AudioQueueParameterEvent) == 8);
        if(entry->direction != AudioQueueDirection::Output ||
           !ReadGuestBytes(SlotU32(call, 4), sizeof(options), &options) ||
           options.parameterCount > kMaximumPropertyBytes /
                sizeof(AudioQueueParameterEvent)) return kAudio_ParamError;
        parameters.resize(options.parameterCount);
        if(!ReadGuestBytes(options.parameters,
                parameters.size() * sizeof(AudioQueueParameterEvent),
                parameters.data()) ||
           (options.startTime && !ReadGuestBytes(options.startTime,
                sizeof(start), &start))) return kAudio_ParamError;
    }

    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(buffer->guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioDataBytesCapacity != buffer->audioDataCapacity ||
       mirror.audioData != buffer->guestAudioData ||
       mirror.audioDataByteSize > buffer->audioDataCapacity ||
       mirror.packetDescriptionCapacity !=
            buffer->packetDescriptionCapacity ||
       mirror.packetDescriptions != buffer->guestPacketDescriptions) {
        fprintf(stderr,
            "LC32: AudioQueueEnqueueBuffer rejected guest mirror "
            "0x%x (bytes-capacity=%u/%u data=0x%x/0x%x bytes=%u "
            "packet-capacity=%u/%u descriptions=0x%x/0x%x "
            "packet-count=%u)\n",
            buffer->guestBuffer,
            mirror.audioDataBytesCapacity, buffer->audioDataCapacity,
            mirror.audioData, buffer->guestAudioData,
            mirror.audioDataByteSize,
            mirror.packetDescriptionCapacity,
            buffer->packetDescriptionCapacity,
            mirror.packetDescriptions,
            buffer->guestPacketDescriptions,
            mirror.packetDescriptionCount);
        return kAudioQueueErr_InvalidBuffer;
    }

    if(entry->direction == AudioQueueDirection::Input) {
        if(SlotU32(call, 2) || SlotU32(call, 3))
            return kAudio_ParamError;
        /* Input queues treat enqueued buffers as empty writable capacity. The
         * guest mirror retains the previous capture until the next callback.
         */
        buffer->nativeBuffer->mAudioDataByteSize = 0;
        buffer->nativeBuffer->mPacketDescriptionCount = 0;
        return AudioQueueEnqueueBuffer(
            queue, buffer->nativeBuffer, 0, nullptr);
    }

    std::unique_lock<std::mutex> bufferLock(buffer->stateMutex);
    if(buffer->outputEnqueued) {
        return kAudioQueueErr_BufferInQueue;
    }
    buffer->outputEnqueued = true;

    const u32 packetCount = SlotU32(call, 2);
    const u32 guestPacketDescriptions = SlotU32(call, 3);
    const bool hasEmbeddedStorage =
        buffer->packetDescriptionCapacity != 0 &&
        buffer->guestPacketDescriptions != 0 &&
        buffer->nativeBuffer->mPacketDescriptions != nullptr;
    const bool externalReferencesEmbedded = hasEmbeddedStorage &&
        packetCount != 0 &&
        guestPacketDescriptions == buffer->guestPacketDescriptions;
    const bool useEmbeddedDescriptions = hasEmbeddedStorage &&
        (packetCount == 0 || externalReferencesEmbedded);
    const u32 embeddedPacketCount = useEmbeddedDescriptions
        ? (externalReferencesEmbedded
            ? packetCount : mirror.packetDescriptionCount)
        : 0;
    const u32 externalPacketCount = useEmbeddedDescriptions
        ? 0 : packetCount;
    if((packetCount && !guestPacketDescriptions) ||
       packetCount > kMaximumPropertyBytes /
            sizeof(AudioStreamPacketDescription) ||
       embeddedPacketCount > buffer->packetDescriptionCapacity) {
        buffer->outputEnqueued = false;
        return kAudio_ParamError;
    }

    std::unique_ptr<AudioStreamPacketDescription[]> packetDescriptions;
    if(externalPacketCount) {
        packetDescriptions.reset(new(std::nothrow)
            AudioStreamPacketDescription[externalPacketCount]);
        if(!packetDescriptions) {
            buffer->outputEnqueued = false;
            return kAudio_MemFullError;
        }
    }
    if((mirror.audioDataByteSize &&
        !ReadGuestBytes(buffer->guestAudioData,
            mirror.audioDataByteSize, buffer->nativeBuffer->mAudioData)) ||
       (externalPacketCount &&
        !ReadGuestBytes(guestPacketDescriptions,
            static_cast<size_t>(externalPacketCount) *
                sizeof(AudioStreamPacketDescription),
            packetDescriptions.get())) ||
       (embeddedPacketCount &&
        (!buffer->nativeBuffer->mPacketDescriptions ||
         !ReadGuestBytes(buffer->guestPacketDescriptions,
            static_cast<size_t>(embeddedPacketCount) *
                sizeof(AudioStreamPacketDescription),
            buffer->nativeBuffer->mPacketDescriptions)))) {
        buffer->outputEnqueued = false;
        return kAudio_ParamError;
    }

    buffer->nativeBuffer->mAudioDataByteSize = mirror.audioDataByteSize;
    buffer->nativeBuffer->mPacketDescriptionCount = embeddedPacketCount;
    const OSStatus status = withParameters
        ? AudioQueueEnqueueBufferWithParameters(queue, buffer->nativeBuffer,
            externalPacketCount, packetDescriptions.get(),
            options.trimStart, options.trimEnd, options.parameterCount,
            parameters.empty() ? nullptr : parameters.data(),
            options.startTime ? &start : nullptr,
            options.actualStartTime ? &actualStart : nullptr)
        : AudioQueueEnqueueBuffer(queue, buffer->nativeBuffer,
            externalPacketCount, packetDescriptions.get());
    if(status != noErr) buffer->outputEnqueued = false;
    if(status == noErr && options.actualStartTime &&
       !WriteGuestBytes(options.actualStartTime, sizeof(actualStart), &actualStart))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueSetOfflineRenderFormat(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioStreamBasicDescription format = {};
    if(SlotU32(call, 1)) {
        if(!ReadGuestBytes(SlotU32(call, 1), sizeof(format), &format))
            return kAudio_ParamError;
        format.mReserved = 0;
    }
    // AudioChannelLayout has fixed-width fields on both ABIs, followed by
    // a variable number of 20-byte AudioChannelDescriptions.
    std::vector<uint8_t> layout;
    if(SlotU32(call, 2)) {
        constexpr size_t headerSize = offsetof(AudioChannelLayout, mChannelDescriptions);
        static_assert(headerSize == 12 && sizeof(AudioChannelDescription) == 20);
        u32 header[3] = {};
        if(!ReadGuestBytes(SlotU32(call, 2), headerSize, header) ||
           header[2] > (kMaximumPropertyBytes - headerSize) /
                sizeof(AudioChannelDescription)) return kAudio_ParamError;
        layout.resize(headerSize + header[2] * sizeof(AudioChannelDescription));
        if(!ReadGuestBytes(SlotU32(call, 2), layout.size(), layout.data()))
            return kAudio_ParamError;
    }
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioQueueSetOfflineRenderFormat(queueUse.queue(),
        SlotU32(call, 1) ? &format : nullptr, layout.empty() ? nullptr :
            reinterpret_cast<const AudioChannelLayout *>(layout.data()));
}

OSStatus DispatchAudioQueueOfflineRender(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 2));
    if(!queueUse || !buffer) return kAudioQueueErr_InvalidBuffer;
    AudioTimeStamp time = {};
    GuestAudioQueueBuffer mirror = {};
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(time), &time) ||
       !ReadGuestBytes(buffer->guestBuffer, sizeof(mirror), &mirror) ||
       mirror.audioData != buffer->guestAudioData ||
       mirror.audioDataBytesCapacity != buffer->audioDataCapacity ||
       mirror.packetDescriptions != buffer->guestPacketDescriptions ||
       mirror.packetDescriptionCapacity != buffer->packetDescriptionCapacity)
        return kAudioQueueErr_InvalidBuffer;
    std::unique_lock<std::mutex> lock(buffer->stateMutex);
    if(buffer->outputEnqueued) return kAudioQueueErr_BufferInQueue;
    OSStatus status;
    {
        AudioToolboxGuestHostCallQuiescence quiescence;
        status = AudioQueueOfflineRender(queueUse.queue(), &time,
            buffer->nativeBuffer, SlotU32(call, 3));
    }
    if(status != noErr) return status;
    const auto native = buffer->nativeBuffer;
    if(native->mAudioDataByteSize > buffer->audioDataCapacity ||
       native->mPacketDescriptionCount > buffer->packetDescriptionCapacity ||
       !WriteGuestBytes(buffer->guestAudioData, native->mAudioDataByteSize,
            native->mAudioData) ||
       !WriteGuestBytes(buffer->guestPacketDescriptions,
            native->mPacketDescriptionCount * sizeof(AudioStreamPacketDescription),
            native->mPacketDescriptions) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, audioDataByteSize), native->mAudioDataByteSize) ||
       !WriteGuestU32(buffer->guestBuffer +
            offsetof(GuestAudioQueueBuffer, packetDescriptionCount), native->mPacketDescriptionCount))
        return kAudio_ParamError;
    return noErr;
}

OSStatus DispatchAudioQueueFreeBuffer(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    auto buffer = FindAudioQueueBuffer(entry, SlotU32(call, 1));
    if(!queueUse || !buffer) return kAudioQueueErr_InvalidBuffer;
    AudioQueueRef queue = queueUse.queue();
    std::unique_lock<std::mutex> bufferLock(buffer->stateMutex);
    if(entry->direction == AudioQueueDirection::Output &&
       buffer->outputEnqueued) {
        return kAudioQueueErr_BufferInQueue;
    }

    const OSStatus status = AudioQueueFreeBuffer(
        queue, buffer->nativeBuffer);
    if(status != noErr) return status;
    std::lock_guard<std::mutex> lock(entry->buffersMutex);
    const auto guestIterator =
        entry->buffersByGuest.find(buffer->guestBuffer);
    if(guestIterator != entry->buffersByGuest.end() &&
       guestIterator->second == buffer) {
        entry->buffersByGuest.erase(guestIterator);
    }
    const auto nativeIterator =
        entry->buffersByNative.find(buffer->nativeBuffer);
    if(nativeIterator != entry->buffersByNative.end() &&
       nativeIterator->second == buffer) {
        entry->buffersByNative.erase(nativeIterator);
    }
    return noErr;
}

OSStatus DispatchAudioQueueGetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 3))
        return kAudio_ParamError;
    const AudioQueuePropertyID property = SlotU32(call, 1);
    if(!IsRawAudioQueueProperty(property))
        return kAudioQueueErr_InvalidProperty;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    u32 requestedSize = 0;
    if(!ReadGuestU32(SlotU32(call, 3), requestedSize) ||
       requestedSize > kMaximumPropertyBytes ||
       (requestedSize && !SlotU32(call, 2))) {
        return kAudio_ParamError;
    }
    std::vector<uint8_t> bytes(requestedSize ? requestedSize : 1);
    UInt32 returnedSize = requestedSize;
    const OSStatus status = AudioQueueGetProperty(queue, property,
        requestedSize ? bytes.data() : nullptr, &returnedSize);
    if(!WriteGuestU32(SlotU32(call, 3), returnedSize))
        return kAudio_ParamError;
    if(status == noErr && returnedSize &&
       (returnedSize > requestedSize ||
        !WriteGuestBytes(SlotU32(call, 2), returnedSize, bytes.data()))) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueSetProperty(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    const AudioQueuePropertyID property = SlotU32(call, 1);
    if(!IsRawAudioQueueProperty(property))
        return kAudioQueueErr_InvalidProperty;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();

    const u32 byteCount = SlotU32(call, 3);
    if(byteCount > kMaximumPropertyBytes ||
       (byteCount && !SlotU32(call, 2))) return kAudio_ParamError;
    std::vector<uint8_t> bytes(byteCount);
    if(byteCount && !ReadGuestBytes(
            SlotU32(call, 2), byteCount, bytes.data())) {
        return kAudio_ParamError;
    }
    return AudioQueueSetProperty(queue, property, byteCount
        ? bytes.data() : nullptr, byteCount);
}

OSStatus DispatchAudioQueueGetPropertySize(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    if(!IsRawAudioQueueProperty(SlotU32(call, 1)))
        return kAudioQueueErr_InvalidProperty;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    UInt32 size = 0;
    const OSStatus status = AudioQueueGetPropertySize(
        queueUse.queue(), SlotU32(call, 1), &size);
    if(status == noErr && !WriteGuestU32(SlotU32(call, 2), size))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueGetParameter(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioQueueParameterValue value = 0;
    const OSStatus status = AudioQueueGetParameter(
        queueUse.queue(), SlotU32(call, 1), &value);
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 2), sizeof(value), &value))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueSetParameter(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    static_assert(sizeof(AudioQueueParameterValue) == sizeof(u32));
    const u32 valueBits = SlotU32(call, 2);
    AudioQueueParameterValue value = 0;
    memcpy(&value, &valueBits, sizeof(value));
    return AudioQueueSetParameter(
        queueUse.queue(), SlotU32(call, 1), value);
}

OSStatus DispatchAudioQueueCallbackScope(
        const LC32AudioToolboxCall &call, bool entering) {
    if(!RequireSlots(call, 1) || !SlotU32(call, 0))
        return kAudio_ParamError;
    const u32 token = SlotU32(call, 0);
    if(entering) {
        ++audioQueueGuestCallbacksOnCurrentThread[token];
        return noErr;
    }

    const auto iterator =
        audioQueueGuestCallbacksOnCurrentThread.find(token);
    if(iterator == audioQueueGuestCallbacksOnCurrentThread.end() ||
       iterator->second == 0) {
        return kAudio_ParamError;
    }
    if(iterator->second > 1) {
        --iterator->second;
    } else {
        audioQueueGuestCallbacksOnCurrentThread.erase(iterator);
    }
    return noErr;
}

OSStatus DispatchAudioQueueAddPropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 2) ||
       !SlotU32(call, 3)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    auto listener = std::make_shared<AudioQueuePropertyListenerEntry>();
    listener->queueEntry = entry;
    listener->property = SlotU32(call, 1);
    listener->guestCallback = SlotU32(call, 2);
    listener->guestCallbackThunk = SlotU32(call, 3);
    listener->guestUserData = SlotU32(call, 4);
    if(!PublishAudioQueuePropertyListener(listener))
        return kAudio_MemFullError;

    const OSStatus status = AudioQueueAddPropertyListener(
        queueUse.queue(), listener->property,
        AudioQueuePropertyListenerBridge,
        reinterpret_cast<void *>(listener->nativeCookie));
    if(status == noErr) {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        entry->listeners.push_back(listener);
    } else {
        listener->enabled.store(false, std::memory_order_release);
        UnpublishAudioQueuePropertyListener(listener);
    }
    return status;
}

OSStatus DispatchAudioQueueRemovePropertyListener(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 2))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    std::shared_ptr<AudioQueuePropertyListenerEntry> listener;
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        for(const auto &candidate : entry->listeners) {
            if(!candidate ||
               !candidate->enabled.load(std::memory_order_acquire) ||
               candidate->property != SlotU32(call, 1) ||
               candidate->guestCallback != SlotU32(call, 2) ||
               candidate->guestUserData != SlotU32(call, 3)) {
                continue;
            }
            bool expected = false;
            if(!candidate->removing.compare_exchange_strong(expected, true,
                    std::memory_order_acq_rel,
                    std::memory_order_acquire)) {
                return kAudio_ParamError;
            }
            listener = candidate;
            break;
        }
    }
    if(!listener) return kAudio_ParamError;

    const OSStatus status = AudioQueueRemovePropertyListener(
        queueUse.queue(), listener->property,
        AudioQueuePropertyListenerBridge,
        reinterpret_cast<void *>(listener->nativeCookie));
    if(status != noErr) {
        listener->removing.store(false, std::memory_order_release);
        return status;
    }

    listener->enabled.store(false, std::memory_order_release);
    UnpublishAudioQueuePropertyListener(listener);
    {
        std::lock_guard<std::mutex> lock(entry->listenersMutex);
        for(auto iterator = entry->listeners.begin();
                iterator != entry->listeners.end(); ++iterator) {
            if(*iterator == listener) {
                entry->listeners.erase(iterator);
                break;
            }
        }
    }
    return noErr;
}

OSStatus DispatchAudioQueuePrime(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    UInt32 preparedFrames = 0;
    const u32 guestPreparedFrames = SlotU32(call, 2);
    if(guestPreparedFrames &&
       !WriteGuestU32(guestPreparedFrames, preparedFrames)) {
        return kAudio_ParamError;
    }
    const OSStatus status = AudioQueuePrime(queueUse.queue(),
        SlotU32(call, 1), guestPreparedFrames ? &preparedFrames : nullptr);
    if(guestPreparedFrames &&
       !WriteGuestU32(guestPreparedFrames, preparedFrames)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueDeviceGetCurrentTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();
    AudioTimeStamp timeStamp = {};
    const OSStatus status =
        AudioQueueDeviceGetCurrentTime(queue, &timeStamp);
    if(status == noErr && !WriteGuestBytes(
            SlotU32(call, 1), sizeof(timeStamp), &timeStamp)) {
        return kAudio_ParamError;
    }
    return status;
}

OSStatus DispatchAudioQueueCreateTimeline(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1) ||
       !WriteGuestU32(SlotU32(call, 1), 0)) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    AudioQueueTimelineRef timeline = nullptr;
    const OSStatus status =
        AudioQueueCreateTimeline(queueUse.queue(), &timeline);
    if(status != noErr) return status;
    if(!timeline) return kAudio_ParamError;

    u32 token = 0;
    {
        std::lock_guard<std::mutex> lock(entry->timelinesMutex);
        for(size_t attempt = 0; attempt < UINT32_MAX; ++attempt) {
            const u32 candidate = entry->nextTimelineToken++;
            if(!candidate) continue;
            if(entry->timelines.emplace(candidate, timeline).second) {
                token = candidate;
                break;
            }
        }
    }
    if(!token || !WriteGuestU32(SlotU32(call, 1), token)) {
        if(token) {
            std::lock_guard<std::mutex> lock(entry->timelinesMutex);
            entry->timelines.erase(token);
        }
        (void)AudioQueueDisposeTimeline(queueUse.queue(), timeline);
        return token ? kAudio_ParamError : kAudio_MemFullError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueDisposeTimeline(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2) || !SlotU32(call, 1))
        return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    std::lock_guard<std::mutex> lock(entry->timelinesMutex);
    const auto iterator = entry->timelines.find(SlotU32(call, 1));
    if(iterator == entry->timelines.end()) return kAudio_ParamError;
    const OSStatus status = AudioQueueDisposeTimeline(
        queueUse.queue(), iterator->second);
    if(status == noErr) entry->timelines.erase(iterator);
    return status;
}

OSStatus DispatchAudioQueueGetCurrentTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) ||
       (!SlotU32(call, 2) && !SlotU32(call, 3)) ||
       (!SlotU32(call, 1) && SlotU32(call, 3))) {
        return kAudio_ParamError;
    }
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;

    AudioTimeStamp timeStamp = {};
    Boolean discontinuity = false;
    OSStatus status = noErr;
    if(SlotU32(call, 1)) {
        std::lock_guard<std::mutex> lock(entry->timelinesMutex);
        const auto iterator = entry->timelines.find(SlotU32(call, 1));
        if(iterator == entry->timelines.end()) return kAudio_ParamError;
        status = AudioQueueGetCurrentTime(queueUse.queue(),
            iterator->second,
            SlotU32(call, 2) ? &timeStamp : nullptr,
            SlotU32(call, 3) ? &discontinuity : nullptr);
    } else {
        status = AudioQueueGetCurrentTime(queueUse.queue(), nullptr,
            SlotU32(call, 2) ? &timeStamp : nullptr, nullptr);
    }
    if(status != noErr) return status;
    if((SlotU32(call, 2) && !WriteGuestBytes(
            SlotU32(call, 2), sizeof(timeStamp), &timeStamp)) ||
       (SlotU32(call, 3) && !WriteGuestBytes(
            SlotU32(call, 3), sizeof(discontinuity), &discontinuity))) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus DispatchAudioQueueDeviceTranslateTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3) || !SlotU32(call, 2))
        return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioTimeStamp input = {}, output = {};
    // Native translation uses the output flags to select the representation.
    // Copy both timestamps before writing so in-place translation also works.
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(input), &input) ||
       !ReadGuestBytes(SlotU32(call, 2), sizeof(output), &output))
        return kAudio_ParamError;
    const OSStatus status = AudioQueueDeviceTranslateTime(
        queueUse.queue(), &input, &output);
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 2), sizeof(output), &output))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueDeviceGetNearestStartTime(
        const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 3)) return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioTimeStamp time = {};
    if(!ReadGuestBytes(SlotU32(call, 1), sizeof(time), &time))
        return kAudio_ParamError;
    const OSStatus status = AudioQueueDeviceGetNearestStartTime(
        queueUse.queue(), &time, SlotU32(call, 2));
    if(status == noErr &&
       !WriteGuestBytes(SlotU32(call, 1), sizeof(time), &time))
        return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioQueueStart(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    AudioQueueRef queue = queueUse.queue();
    AudioTimeStamp timeStamp = {};
    const AudioTimeStamp *startTime = nullptr;
    if(SlotU32(call, 1)) {
        if(!ReadGuestBytes(SlotU32(call, 1), sizeof(timeStamp), &timeStamp))
            return kAudio_ParamError;
        startTime = &timeStamp;
    }
    /*
     * Some pre-AVAudioSession clients relied on the old input AudioQueue path
     * to reactivate a session after configuring its legacy category.  Current
     * simulator AudioToolbox instead returns the private status -66628 while
     * the session remains inactive.  Starting an input queue is itself an
     * explicit request to record, so restore the legacy behavior immediately
     * before asking the native queue to start.
     */
    if(entry->direction == AudioQueueDirection::Input) {
        const OSStatus initializationStatus =
            EnsureNativeAudioSessionInitialized();
        if(initializationStatus != noErr) return initializationStatus;
        const OSStatus activationStatus = SetNativeAudioSessionActive(YES);
        if(activationStatus != noErr) {
            fprintf(stderr,
                "LC32: could not activate audio session before input "
                "AudioQueueStart: status=%d\n",
                static_cast<int>(activationStatus));
            return activationStatus;
        }
    }

    const OSStatus status = AudioQueueStart(queue, startTime);
    if(status != noErr) {
        OSStatus converterError = noErr;
        UInt32 converterErrorSize = sizeof(converterError);
        const OSStatus converterPropertyStatus = AudioQueueGetProperty(
            queue, kAudioQueueProperty_ConverterError,
            &converterError, &converterErrorSize);
        fprintf(stderr,
            "LC32: AudioQueueStart failed: status=%d "
            "converter-property=%d converter-error=%d\n",
            static_cast<int>(status),
            static_cast<int>(converterPropertyStatus),
            static_cast<int>(converterError));
    }
    return status;
}

OSStatus DispatchAudioQueueStop(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 2)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const Boolean immediate = static_cast<Boolean>(SlotU32(call, 1));
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        if(entry->disposed.load(std::memory_order_relaxed) ||
           entry->disposing || !entry->queue) return kAudio_ParamError;
        if(entry->activeCallbacks &&
           AudioQueueGuestCallbackIsOnCurrentThread(SlotU32(call, 0))) {
            ScheduleDeferredAudioQueueControl(entry, immediate);
            return noErr;
        }
    }
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    const OSStatus status = AudioQueueStop(queueUse.queue(), immediate);
    if(status == noErr && immediate)
        MarkOutputAudioQueueBuffersAvailable(entry);
    return status;
}

OSStatus DispatchAudioQueuePause(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    return queueUse ? AudioQueuePause(queueUse.queue()) : kAudio_ParamError;
}

OSStatus DispatchAudioQueueReset(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioQueue(SlotU32(call, 0));
    AudioQueueUse queueUse(entry);
    if(!queueUse) return kAudio_ParamError;
    if(AudioQueueGuestCallbackIsOnCurrentThread(entry->token)) {
        // The logical guest callback may be on the callback executor rather
        // than CoreAudio's thread. Waiting for that native callback here
        // would wait for ourselves, just as with Stop/Dispose.
        ScheduleDeferredAudioQueueControl(entry, true, true);
        return noErr;
    }
    // Reset returns queued buffers through the normal callback bridge, which
    // releases their ownership before invoking the guest. Native Reset also
    // supplies EnqueueDuringReset if a callback tries to enqueue prematurely.
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioQueueReset(queueUse.queue());
}

OSStatus DispatchAudioQueueFlush(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    AudioQueueUse queueUse(FindAudioQueue(SlotU32(call, 0)));
    if(!queueUse) return kAudio_ParamError;
    AudioToolboxGuestHostCallQuiescence quiescence;
    return AudioQueueFlush(queueUse.queue());
}

OSStatus DispatchAudioQueueDispose(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !SlotU32(call, 2) ||
       !SlotU32(call, 3) ||
       !WriteGuestU32(SlotU32(call, 2),
            LC32AudioQueueDisposeTerminalNone)) {
        return kAudio_ParamError;
    }
    auto entry = TakeAudioQueue(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;

    const Boolean immediate = static_cast<Boolean>(SlotU32(call, 1));
    AudioQueueRef queue = nullptr;
    bool deferred = false;
    {
        std::unique_lock<std::mutex> lock(entry->stateMutex);
        if(entry->disposing ||
           entry->disposed.load(std::memory_order_relaxed) ||
           !entry->queue) {
            (void)WriteGuestU32(SlotU32(call, 2),
                LC32AudioQueueDisposeTerminalQuarantineMirrors);
            lock.unlock();
            QuarantineAudioQueue(entry);
            return kAudio_ParamError;
        }
        deferred = entry->activeCallbacks != 0 &&
            AudioQueueGuestCallbackIsOnCurrentThread(SlotU32(call, 0));
        const u32 terminal = deferred
            ? LC32AudioQueueDisposeTerminalDeferredCleanup
            : LC32AudioQueueDisposeTerminalReleaseMirrors;
        if(!WriteGuestU32(SlotU32(call, 2), terminal)) {
            lock.unlock();
            if(!PublishAudioQueue(entry)) QuarantineAudioQueue(entry);
            return kAudio_ParamError;
        }
        entry->disposing = true;
        entry->disposed.store(true, std::memory_order_release);
        if(!deferred) {
            entry->stateCondition.wait(lock, [&] {
                return entry->activeUsers == 0 &&
                    entry->activeCallbacks == 0;
            });
        }
        queue = entry->queue;
    }

    if(deferred) {
        ClearAudioQueueBuffers(entry);
        ScheduleDeferredAudioQueueDispose(
            entry, immediate, SlotU32(call, 3));
        return noErr;
    }

    ClearAudioQueuePropertyListeners(entry);
    const OSStatus status = queue
        ? AudioQueueDispose(queue, immediate)
        : kAudio_ParamError;
    ClearAudioQueueTimelines(entry);
    {
        std::lock_guard<std::mutex> lock(entry->stateMutex);
        entry->queue = nullptr;
    }
    ClearAudioQueueBuffers(entry);
    if(status != noErr) QuarantineAudioQueue(entry);
    return status;
}

// File-stream callbacks are synchronous with ParseBytes. They may query the
// same parser, so keep them on the calling guest thread and allow property
// re-entry. Never expose native stream handles or callback buffers to ARM32.
struct AudioFileStreamEntry {
    AudioFileStreamID stream = nullptr;
    u32 token = 0;
    u32 clientData = 0;
    u32 propertyListener = 0;
    u32 packetsProc = 0;
    bool parsing = false;
    bool closed = false;
    OSStatus callbackError = noErr;
    std::recursive_mutex mutex;

    ~AudioFileStreamEntry() {
        if(stream) AudioFileStreamClose(stream);
    }
};

std::mutex audioFileStreamsMutex;
std::unordered_map<u32, std::shared_ptr<AudioFileStreamEntry>> audioFileStreams;
u32 nextAudioFileStreamToken = 1;

std::shared_ptr<AudioFileStreamEntry> FindAudioFileStream(u32 token) {
    std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
    auto it = audioFileStreams.find(token);
    return it == audioFileStreams.end() ? nullptr : it->second;
}

void AudioFileStreamPropertyBridge(void *context, AudioFileStreamID,
        AudioFileStreamPropertyID property, AudioFileStreamPropertyFlags *flags) {
    auto *entry = static_cast<AudioFileStreamEntry *>(context);
    if(entry->closed || entry->callbackError) return;
    GuestAudioFileCallbackStorage storage(0);
    if(!storage || !WriteGuestU32(storage.actualCount(), *flags)) {
        entry->callbackError = kAudio_MemFullError;
        return;
    }
    u32 args[] = {entry->clientData, entry->token, property,
                  storage.actualCount()};
    LC32InvokeGuestC(entry->propertyListener, false, 4, args);
    u32 updatedFlags = 0;
    if(!ReadGuestU32(storage.actualCount(), updatedFlags)) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    *flags = static_cast<AudioFileStreamPropertyFlags>(updatedFlags);
}

void AudioFileStreamPacketsBridge(void *context, UInt32 byteCount,
        UInt32 packetCount, const void *data,
        AudioStreamPacketDescription *descriptions) {
    auto *entry = static_cast<AudioFileStreamEntry *>(context);
    if(entry->closed || entry->callbackError) return;
    const uint64_t alignedBytes = (uint64_t{byteCount} + 7) & ~uint64_t{7};
    const uint64_t descriptionBytes = descriptions
        ? uint64_t{packetCount} * sizeof(GuestAudioStreamPacketDescription) : 0;
    if(alignedBytes + descriptionBytes > kMaximumAudioBytes) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    GuestAudioFileCallbackStorage storage(
        static_cast<u32>(alignedBytes + descriptionBytes));
    if(!storage) {
        entry->callbackError = kAudio_MemFullError;
        return;
    }
    const u32 guestDescriptions = descriptions
        ? storage.payload() + static_cast<u32>(alignedBytes) : 0;
    // Packet-description fields and stride are identical on the two ABIs
    // (asserted above); the pointers and their ownership are not.
    if(!WriteGuestBytes(storage.payload(), byteCount, data) ||
       !WriteGuestBytes(guestDescriptions, descriptionBytes, descriptions)) {
        entry->callbackError = kAudio_ParamError;
        return;
    }
    u32 args[] = {entry->clientData, byteCount, packetCount,
                  storage.payload(), guestDescriptions};
    LC32InvokeGuestC(entry->packetsProc, false, 5, args);
}

OSStatus DispatchAudioFileStreamOpen(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 5) || !SlotU32(call, 1) || !SlotU32(call, 2) ||
       !WriteGuestU32(SlotU32(call, 4), 0)) return kAudio_ParamError;
    auto entry = std::make_shared<AudioFileStreamEntry>();
    entry->clientData = SlotU32(call, 0);
    entry->propertyListener = SlotU32(call, 1);
    entry->packetsProc = SlotU32(call, 2);
    const OSStatus status = AudioFileStreamOpen(entry.get(),
        AudioFileStreamPropertyBridge, AudioFileStreamPacketsBridge,
        SlotU32(call, 3), &entry->stream);
    if(status != noErr) return status;
    {
        std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
        do {
            entry->token = nextAudioFileStreamToken++;
        } while(!entry->token || audioFileStreams.count(entry->token));
        audioFileStreams.emplace(entry->token, entry);
    }
    if(WriteGuestU32(SlotU32(call, 4), entry->token)) return noErr;
    std::lock_guard<std::mutex> lock(audioFileStreamsMutex);
    audioFileStreams.erase(entry->token);
    return kAudio_ParamError;
}

struct AudioFileStreamParseScope {
    AudioFileStreamEntry &entry;
    explicit AudioFileStreamParseScope(AudioFileStreamEntry &value) : entry(value) {
        entry.parsing = true;
        entry.callbackError = noErr;
    }
    ~AudioFileStreamParseScope() {
        entry.parsing = false;
        // Closing from a callback invalidates the guest token immediately,
        // but the native parser must survive until ParseBytes has unwound.
        if(entry.closed && entry.stream) {
            AudioFileStreamClose(entry.stream);
            entry.stream = nullptr;
        }
    }
};

OSStatus DispatchAudioFileStreamParseBytes(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4) || !Dynarmic_guest_thread_is_registered())
        return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    const u32 size = SlotU32(call, 1);
    if(!entry || size > kMaximumAudioBytes) return kAudio_ParamError;
    std::vector<uint8_t> bytes(size ? size : 1);
    if(!ReadGuestBytes(SlotU32(call, 2), size, bytes.data()))
        return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    if(entry->parsing) return kAudioFileStreamError_IllegalOperation;
    AudioFileStreamParseScope scope(*entry);
    const OSStatus status = AudioFileStreamParseBytes(entry->stream, size,
        bytes.data(), static_cast<AudioFileStreamParseFlags>(SlotU32(call, 3)));
    return status == noErr ? entry->callbackError : status;
}

// Only these two POD properties have different element strides. All other
// supported properties contain fixed-width scalars/bytes, never host pointers.
bool AudioFileStreamPropertyLayout(u32 property, u32 &guestStride,
                                  u32 &hostStride) {
    guestStride = hostStride = 1;
    switch(property) {
        case kAudioFileStreamProperty_FormatList:
            guestStride = 44;
            hostStride = sizeof(AudioFormatListItem);
            return true;
        case kAudioFileStreamProperty_PacketToFrame:
        case kAudioFileStreamProperty_FrameToPacket:
            guestStride = 20;
            hostStride = sizeof(AudioFramePacketTranslation);
            return true;
        case kAudioFileStreamProperty_ReadyToProducePackets:
        case kAudioFileStreamProperty_FileFormat:
        case kAudioFileStreamProperty_DataFormat:
        case kAudioFileStreamProperty_MagicCookieData:
        case kAudioFileStreamProperty_AudioDataByteCount:
        case kAudioFileStreamProperty_AudioDataPacketCount:
        case kAudioFileStreamProperty_MaximumPacketSize:
        case kAudioFileStreamProperty_DataOffset:
        case kAudioFileStreamProperty_ChannelLayout:
        case kAudioFileStreamProperty_PacketToByte:
        case kAudioFileStreamProperty_ByteToPacket:
        case kAudioFileStreamProperty_PacketTableInfo:
        case kAudioFileStreamProperty_PacketSizeUpperBound:
        case kAudioFileStreamProperty_AverageBytesPerPacket:
        case kAudioFileStreamProperty_BitRate:
            return true;
        default:
            // InfoDictionary requires CF object ownership, not a byte copy.
            return false;
    }
}

static_assert(offsetof(AudioFormatListItem, mChannelLayoutTag) == 40);
static_assert(offsetof(AudioFramePacketTranslation, mFrameOffsetInPacket) == 16);
static_assert(sizeof(AudioBytePacketTranslation) == 24);
static_assert(sizeof(AudioFilePacketTableInfo) == 16);

OSStatus DispatchAudioFileStreamProperty(const LC32AudioToolboxCall &call,
                                        LC32AudioToolboxOpcode opcode) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    const u32 property = SlotU32(call, 1);
    u32 guestStride = 0, hostStride = 0;
    if(!AudioFileStreamPropertyLayout(property, guestStride, hostStride))
        return kAudioFileStreamError_UnsupportedProperty;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    if(opcode == LC32AudioToolboxOpAudioFileStreamGetPropertyInfo) {
        UInt32 size = 0;
        Boolean writable = false;
        OSStatus status = AudioFileStreamGetPropertyInfo(entry->stream,
            property, &size, &writable);
        if(status != noErr) return status;
        if(size % hostStride) return kAudioFileStreamError_BadPropertySize;
        size = size / hostStride * guestStride;
        if((SlotU32(call, 2) && !WriteGuestU32(SlotU32(call, 2), size)) ||
           (SlotU32(call, 3) &&
            !WriteGuestBytes(SlotU32(call, 3), sizeof(writable), &writable)))
            return kAudio_ParamError;
        return noErr;
    }
    const bool setting = opcode == LC32AudioToolboxOpAudioFileStreamSetProperty;
    u32 size = SlotU32(call, 2);
    if(!setting && !ReadGuestU32(SlotU32(call, 2), size)) return kAudio_ParamError;
    if(size > kMaximumPropertyBytes || (size && !SlotU32(call, 3)) ||
       uint64_t{SlotU32(call, 3)} + size > uint64_t{UINT32_MAX} + 1)
        return kAudio_ParamError;
    if(size % guestStride) return kAudioFileStreamError_BadPropertySize;
    const u32 nativeSize = size / guestStride * hostStride;
    std::vector<uint8_t> bytes(nativeSize ? nativeSize : 1);
    const bool translation = property == kAudioFileStreamProperty_PacketToFrame ||
        property == kAudioFileStreamProperty_FrameToPacket ||
        property == kAudioFileStreamProperty_PacketToByte ||
        property == kAudioFileStreamProperty_ByteToPacket;
    if(setting || translation) {
        if(guestStride == hostStride) {
            if(!ReadGuestBytes(SlotU32(call, 3), size, bytes.data()))
                return kAudio_ParamError;
        } else {
            for(u32 source = 0, dest = 0; source < size;
                source += guestStride, dest += hostStride) {
                if(!ReadGuestBytes(SlotU32(call, 3) + source, guestStride,
                        bytes.data() + dest)) return kAudio_ParamError;
            }
        }
    }
    if(setting) return AudioFileStreamSetProperty(entry->stream, property,
        nativeSize, bytes.data());
    UInt32 returnedSize = nativeSize;
    OSStatus status = AudioFileStreamGetProperty(entry->stream, property,
        &returnedSize, bytes.data());
    if(returnedSize % hostStride) return kAudioFileStreamError_BadPropertySize;
    const u32 guestSize = returnedSize / hostStride * guestStride;
    if(!WriteGuestU32(SlotU32(call, 2), guestSize)) return kAudio_ParamError;
    if(status == noErr) {
        if(returnedSize > nativeSize) return kAudio_ParamError;
        if(guestStride == hostStride) {
            if(!WriteGuestBytes(SlotU32(call, 3), guestSize, bytes.data()))
                return kAudio_ParamError;
        } else {
            for(u32 source = 0, dest = 0; source < returnedSize;
                source += hostStride, dest += guestStride) {
                if(!WriteGuestBytes(SlotU32(call, 3) + dest, guestStride,
                        bytes.data() + source)) return kAudio_ParamError;
            }
        }
    }
    return status;
}

OSStatus DispatchAudioFileStreamSeek(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 4)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    u32 flags = 0;
    if(!entry || !ReadGuestU32(SlotU32(call, 3), flags) || !SlotU32(call, 2))
        return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    SInt64 offset = 0;
    auto nativeFlags = static_cast<AudioFileStreamSeekFlags>(flags);
    const OSStatus status = AudioFileStreamSeek(entry->stream,
        static_cast<SInt64>(call.slots[1]), &offset, &nativeFlags);
    if(status == noErr &&
       (!WriteGuestBytes(SlotU32(call, 2), sizeof(offset), &offset) ||
        !WriteGuestU32(SlotU32(call, 3), nativeFlags))) return kAudio_ParamError;
    return status;
}

OSStatus DispatchAudioFileStreamClose(const LC32AudioToolboxCall &call) {
    if(!RequireSlots(call, 1)) return kAudio_ParamError;
    auto entry = FindAudioFileStream(SlotU32(call, 0));
    if(!entry) return kAudio_ParamError;
    std::lock_guard<std::recursive_mutex> lock(entry->mutex);
    if(entry->closed) return kAudio_ParamError;
    entry->closed = true;
    {
        std::lock_guard<std::mutex> mapLock(audioFileStreamsMutex);
        audioFileStreams.erase(entry->token);
    }
    if(entry->parsing) return noErr;
    const OSStatus status = AudioFileStreamClose(entry->stream);
    entry->stream = nullptr;
    return status;
}

} // namespace

@interface LC32AudioSessionObserver : NSObject
- (void)handleInterruption:(NSNotification *)notification;
- (void)handleRouteChange:(NSNotification *)notification;
@end

@implementation LC32AudioSessionObserver
- (void)handleInterruption:(NSNotification *)notification {
    DispatchAudioSessionInterruptionNotification(notification);
}
- (void)handleRouteChange:(NSNotification *)notification {
    DispatchAudioSessionRouteChangeNotification(notification);
}
@end

namespace {
void EnsureAudioSessionObserversInstalled() {
    std::call_once(audioSessionObserverOnce, [] {
        id session = SharedAVAudioSession();
        if(!session) return;
        static LC32AudioSessionObserver *observer =
            [LC32AudioSessionObserver new];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        id *interruptionSym = reinterpret_cast<id *>(
            dlsym(RTLD_DEFAULT, "AVAudioSessionInterruptionNotification"));
        NSString *interruptionName = (interruptionSym && *interruptionSym)
            ? (NSString *)*interruptionSym
            : @"AVAudioSessionInterruptionNotification";
        [center addObserver:observer
                   selector:@selector(handleInterruption:)
                       name:interruptionName
                     object:session];
        id *routeChangeSym = reinterpret_cast<id *>(
            dlsym(RTLD_DEFAULT, "AVAudioSessionRouteChangeNotification"));
        NSString *routeChangeName = (routeChangeSym && *routeChangeSym)
            ? (NSString *)*routeChangeSym
            : @"AVAudioSessionRouteChangeNotification";
        [center addObserver:observer
                   selector:@selector(handleRouteChange:)
                       name:routeChangeName
                     object:session];
    });
}

NSString *DowngradedAudioCategoryIfNeeded(NSString *category) {
    if(!category || HasHostMicrophoneUsageDescription()) return category;
    if([category isEqualToString:@"AVAudioSessionCategoryRecord"]) {
        return @"AVAudioSessionCategoryAmbient";
    }
    if([category isEqualToString:@"AVAudioSessionCategoryPlayAndRecord"]) {
        return @"AVAudioSessionCategoryPlayback";
    }
    return category;
}

void LC32AVAudioSessionRequestRecordPermissionHook(
        id self, SEL _cmd, void (^response)(BOOL granted)) {
    if(!HasHostMicrophoneUsageDescription()) {
        if(response) {
            void (^copiedResponse)(BOOL) = Block_copy(response);
            dispatch_async(dispatch_get_main_queue(), ^{
                copiedResponse(NO);
                Block_release(copiedResponse);
            });
        }
        return;
    }
    using ReqIMP = void (*)(id, SEL, void (^)(BOOL));
    ((ReqIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd, response);
}

NSUInteger LC32AVAudioSessionRecordPermissionHook(id self, SEL _cmd) {
    if(!HasHostMicrophoneUsageDescription()) {
        return 1684369017u; // AVAudioSessionRecordPermissionDenied ('deny')
    }
    using PermIMP = NSUInteger (*)(id, SEL);
    return ((PermIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd);
}

BOOL LC32AVAudioSessionSetCategoryErrorHook(
        id self, SEL _cmd, NSString *category, NSError **outError) {
    category = DowngradedAudioCategoryIfNeeded(category);
    using SetIMP = BOOL (*)(id, SEL, NSString *, NSError **);
    return ((SetIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd, category, outError);
}

BOOL LC32AVAudioSessionSetCategoryOptionsErrorHook(
        id self, SEL _cmd, NSString *category, NSUInteger options, NSError **outError) {
    category = DowngradedAudioCategoryIfNeeded(category);
    using SetIMP = BOOL (*)(id, SEL, NSString *, NSUInteger, NSError **);
    return ((SetIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd, category, options, outError);
}

BOOL LC32AVAudioSessionSetCategoryModeOptionsErrorHook(
        id self, SEL _cmd, NSString *category, NSString *mode,
        NSUInteger options, NSError **outError) {
    category = DowngradedAudioCategoryIfNeeded(category);
    using SetIMP = BOOL (*)(id, SEL, NSString *, NSString *, NSUInteger, NSError **);
    return ((SetIMP)LC32NativeHostMethod(self, _cmd))(self, _cmd, category, mode, options, outError);
}

} // namespace

@interface LC32AVAudioSessionTCCGuard : NSObject
@end

@implementation LC32AVAudioSessionTCCGuard
+ (void)load {
    if(!dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY)) {
        (void)dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
    }
    Class avClass = NSClassFromString(@"AVAudioSession");
    if(!avClass) return;

    struct HookEntry {
        const char *origName;
        const char *replName;
        IMP imp;
        const char *types;
    };
    const HookEntry entries[] = {
        {"requestRecordPermission:", "lc32_tccRequestRecordPermission:",
         reinterpret_cast<IMP>(LC32AVAudioSessionRequestRecordPermissionHook), "v@:@?"},
        {"recordPermission", "lc32_tccRecordPermission",
         reinterpret_cast<IMP>(LC32AVAudioSessionRecordPermissionHook), "Q@:"},
        {"setCategory:error:", "lc32_tccSetCategory:error:",
         reinterpret_cast<IMP>(LC32AVAudioSessionSetCategoryErrorHook), "B@:@^@"},
        {"setCategory:withOptions:error:", "lc32_tccSetCategory:withOptions:error:",
         reinterpret_cast<IMP>(LC32AVAudioSessionSetCategoryOptionsErrorHook), "B@:@Q^@"},
        {"setCategory:mode:options:error:", "lc32_tccSetCategory:mode:options:error:",
         reinterpret_cast<IMP>(LC32AVAudioSessionSetCategoryModeOptionsErrorHook), "B@:@@Q^@"},
    };
    for(const HookEntry &e : entries) {
        SEL orig = sel_registerName(e.origName);
        SEL repl = sel_registerName(e.replName);
        if(class_getInstanceMethod(avClass, orig)) {
            class_addMethod(avClass, repl, e.imp, e.types);
            LC32RegisterHostSelectorHook(avClass, orig, {repl, nullptr});
        }
    }
}
@end

extern "C" u32 LC32_AudioToolbox_Dispatch(u32 opcode, u32 guestCall, u32) {
    LC32AudioToolboxCall call;
    if(!ReadAudioToolboxCall(guestCall, call))
        return static_cast<u32>(kAudio_ParamError);

    switch(static_cast<LC32AudioToolboxOpcode>(opcode)) {
        case LC32AudioToolboxOpExtAudioFileOpenURL: {
            if(!RequireSlots(call, 2) || !SlotU32(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            ExtAudioFileRef file = nullptr;
            const OSStatus status = ExtAudioFileOpenURL(
                SlotHostObject<CFURLRef>(call, 0), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(PublishExtAudioFile(file, SlotU32(call, 1)));
        }
        case LC32AudioToolboxOpExtAudioFileWrapAudioFileID: {
            if(!RequireSlots(call, 3) || !SlotU32(call, 2) ||
               !WriteGuestU32(SlotU32(call, 2), 0)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            auto input = FindAudioFile(SlotU32(call, 0));
            if(!input) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(input->mutex);
            if(!input->file) return static_cast<u32>(kAudio_ParamError);
            ExtAudioFileRef file = nullptr;
            OSStatus status;
            {
                AudioToolboxGuestHostCallQuiescence quiescence;
                status = ExtAudioFileWrapAudioFileID(
                    input->file, SlotU32(call, 1) != 0, &file);
            }
            if(status != noErr) return static_cast<u32>(status);
            // Native Wrap borrows the AudioFileID. Disposing this wrapper
            // (including on publication failure) must not close the input.
            return static_cast<u32>(PublishExtAudioFile(file, SlotU32(call, 2)));
        }
        case LC32AudioToolboxOpExtAudioFileDispose: {
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = TakeExtAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file) return static_cast<u32>(kAudio_ParamError);
            const OSStatus status = ExtAudioFileDispose(entry->file);
            entry->file = nullptr;
            return static_cast<u32>(status);
        }
        case LC32AudioToolboxOpExtAudioFileGetProperty:
            return static_cast<u32>(DispatchExtAudioFileGetProperty(call));
        case LC32AudioToolboxOpExtAudioFileSetProperty:
            return static_cast<u32>(DispatchExtAudioFileSetProperty(call));
        case LC32AudioToolboxOpExtAudioFileRead:
            return static_cast<u32>(DispatchExtAudioFileRead(call));
        case LC32AudioToolboxOpExtAudioFileSeek: {
            if(!RequireSlots(call, 2))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = FindExtAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file)
                return static_cast<u32>(kAudio_ParamError);
            return static_cast<u32>(ExtAudioFileSeek(entry->file,
                static_cast<SInt64>(call.slots[1])));
        }
        case LC32AudioToolboxOpAudioSessionGetProperty:
            return static_cast<u32>(
                DispatchAudioSessionGetProperty(call));
        case LC32AudioToolboxOpAudioSessionSetActive:
            return static_cast<u32>(
                DispatchAudioSessionSetActive(call));
        case LC32AudioToolboxOpAudioSessionSetProperty:
            return static_cast<u32>(
                DispatchAudioSessionSetProperty(call));
        case LC32AudioToolboxOpAudioFileOpenURL: {
            if(!RequireSlots(call, 4) || !SlotU32(call, 3))
                return static_cast<u32>(kAudio_ParamError);
            AudioFileID file = nullptr;
            const OSStatus status = AudioFileOpenURL(
                SlotHostObject<CFURLRef>(call, 0),
                static_cast<AudioFilePermissions>(SlotU32(call, 1)),
                SlotU32(call, 2), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(
                PublishAudioFile(file, SlotU32(call, 3)));
        }
        case LC32AudioToolboxOpAudioFileOpenWithCallbacks: {
            if(!RequireSlots(call, 7) || !SlotU32(call, 1) ||
               !SlotU32(call, 3) || !SlotU32(call, 6) ||
               !WriteGuestU32(SlotU32(call, 6), 0)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            auto context = std::make_unique<AudioFileCallbackContext>();
            context->guestClientData = SlotU32(call, 0);
            context->guestReadFunction = SlotU32(call, 1);
            context->guestWriteFunction = SlotU32(call, 2);
            context->guestGetSizeFunction = SlotU32(call, 3);
            context->guestSetSizeFunction = SlotU32(call, 4);

            AudioFileID file = nullptr;
            const OSStatus status = AudioFileOpenWithCallbacks(
                context.get(), AudioFileReadCallbackBridge,
                context->guestWriteFunction
                    ? AudioFileWriteCallbackBridge : nullptr,
                AudioFileGetSizeCallbackBridge,
                context->guestSetSizeFunction
                    ? AudioFileSetSizeCallbackBridge : nullptr,
                SlotU32(call, 5), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(PublishAudioFile(
                file, SlotU32(call, 6), std::move(context)));
        }
        case LC32AudioToolboxOpAudioFileStreamOpen:
            return static_cast<u32>(DispatchAudioFileStreamOpen(call));
        case LC32AudioToolboxOpAudioFileStreamParseBytes:
            return static_cast<u32>(DispatchAudioFileStreamParseBytes(call));
        case LC32AudioToolboxOpAudioFileStreamGetPropertyInfo:
        case LC32AudioToolboxOpAudioFileStreamGetProperty:
        case LC32AudioToolboxOpAudioFileStreamSetProperty:
            return static_cast<u32>(DispatchAudioFileStreamProperty(call,
                static_cast<LC32AudioToolboxOpcode>(opcode)));
        case LC32AudioToolboxOpAudioFileStreamSeek:
            return static_cast<u32>(DispatchAudioFileStreamSeek(call));
        case LC32AudioToolboxOpAudioFileStreamClose:
            return static_cast<u32>(DispatchAudioFileStreamClose(call));
        case LC32AudioToolboxOpAudioFileGetProperty:
            return static_cast<u32>(DispatchAudioFileGetProperty(call));
        case LC32AudioToolboxOpAudioFileReadBytes:
            return static_cast<u32>(DispatchAudioFileReadBytes(call));
        case LC32AudioToolboxOpAudioFileClose: {
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            auto entry = TakeAudioFile(SlotU32(call, 0));
            if(!entry) return static_cast<u32>(kAudio_ParamError);
            std::lock_guard<std::mutex> lock(entry->mutex);
            if(!entry->file) return static_cast<u32>(kAudio_ParamError);
            const OSStatus status = AudioFileClose(entry->file);
            entry->file = nullptr;
            return static_cast<u32>(status);
        }
        case LC32AudioToolboxOpAudioFileCreateWithURL: {
            if(!RequireSlots(call, 5) || !SlotHostObject<CFURLRef>(call, 0) ||
               !SlotU32(call, 2) ||
               !SlotU32(call, 4)) {
                return static_cast<u32>(kAudio_ParamError);
            }
            AudioStreamBasicDescription format = {};
            if(Dynarmic_mem_1read(SlotU32(call, 2), sizeof(format),
                    reinterpret_cast<char *>(&format)) != 0) {
                return static_cast<u32>(kAudio_ParamError);
            }
            AudioFileID file = nullptr;
            const OSStatus status = AudioFileCreateWithURL(
                SlotHostObject<CFURLRef>(call, 0), SlotU32(call, 1),
                &format, SlotU32(call, 3), &file);
            if(status != noErr) return static_cast<u32>(status);
            return static_cast<u32>(
                PublishAudioFile(file, SlotU32(call, 4)));
        }
        case LC32AudioToolboxOpAudioFileGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioFileGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioFileGetGlobalInfoSize:
            return static_cast<u32>(
                DispatchAudioFileGetGlobalInfoSize(call));
        case LC32AudioToolboxOpAudioFileGetGlobalInfo:
            return static_cast<u32>(
                DispatchAudioFileGetGlobalInfo(call));
        case LC32AudioToolboxOpAudioFileReadPackets:
            return static_cast<u32>(
                DispatchAudioFileReadPackets(call));
        case LC32AudioToolboxOpAudioFileReadPacketData:
            return static_cast<u32>(
                DispatchAudioFileReadPacketData(call));
        case LC32AudioToolboxOpAudioFileWriteBytes:
            return static_cast<u32>(
                DispatchAudioFileWriteBytes(call));
        case LC32AudioToolboxOpAudioConverterNew:
            return static_cast<u32>(
                DispatchAudioConverterNew(call));
        case LC32AudioToolboxOpAudioConverterDispose:
            return static_cast<u32>(
                DispatchAudioConverterDispose(call));
        case LC32AudioToolboxOpAudioConverterReset:
            return static_cast<u32>(
                DispatchAudioConverterReset(call));
        case LC32AudioToolboxOpAudioConverterFillComplexBuffer:
            return static_cast<u32>(
                DispatchAudioConverterFillComplexBuffer(call));
        case LC32AudioToolboxOpAudioQueueNewInput:
            return static_cast<u32>(DispatchAudioQueueNewInput(call));
        case LC32AudioToolboxOpAudioQueueNewOutput:
            return static_cast<u32>(DispatchAudioQueueNewOutput(call));
        case LC32AudioToolboxOpAudioQueueAllocateBuffer:
            return static_cast<u32>(
                DispatchAudioQueueAllocateBuffer(call));
        case LC32AudioToolboxOpAudioQueueEnqueueBuffer:
            return static_cast<u32>(
                DispatchAudioQueueEnqueueBuffer(call));
        case LC32AudioToolboxOpAudioQueueEnqueueBufferWithParameters:
            return static_cast<u32>(DispatchAudioQueueEnqueueBuffer(call, true));
        case LC32AudioToolboxOpAudioQueueSetOfflineRenderFormat:
            return static_cast<u32>(DispatchAudioQueueSetOfflineRenderFormat(call));
        case LC32AudioToolboxOpAudioQueueOfflineRender:
            return static_cast<u32>(DispatchAudioQueueOfflineRender(call));
        case LC32AudioToolboxOpAudioQueueFreeBuffer:
            return static_cast<u32>(DispatchAudioQueueFreeBuffer(call));
        case LC32AudioToolboxOpAudioQueueGetProperty:
            return static_cast<u32>(DispatchAudioQueueGetProperty(call));
        case LC32AudioToolboxOpAudioQueueSetProperty:
            return static_cast<u32>(DispatchAudioQueueSetProperty(call));
        case LC32AudioToolboxOpAudioQueueSetParameter:
            return static_cast<u32>(
                DispatchAudioQueueSetParameter(call));
        case LC32AudioToolboxOpAudioQueueGetParameter:
            return static_cast<u32>(DispatchAudioQueueGetParameter(call));
        case LC32AudioToolboxOpAudioQueueGetPropertySize:
            return static_cast<u32>(DispatchAudioQueueGetPropertySize(call));
        case LC32AudioToolboxOpAudioQueueDeviceTranslateTime:
            return static_cast<u32>(DispatchAudioQueueDeviceTranslateTime(call));
        case LC32AudioToolboxOpAudioQueueDeviceGetNearestStartTime:
            return static_cast<u32>(
                DispatchAudioQueueDeviceGetNearestStartTime(call));
        case LC32AudioToolboxOpAudioQueueAddPropertyListener:
            return static_cast<u32>(
                DispatchAudioQueueAddPropertyListener(call));
        case LC32AudioToolboxOpAudioQueueRemovePropertyListener:
            return static_cast<u32>(
                DispatchAudioQueueRemovePropertyListener(call));
        case LC32AudioToolboxOpAudioQueuePrime:
            return static_cast<u32>(DispatchAudioQueuePrime(call));
        case LC32AudioToolboxOpAudioQueueCallbackEnter:
            return static_cast<u32>(
                DispatchAudioQueueCallbackScope(call, true));
        case LC32AudioToolboxOpAudioQueueCallbackLeave:
            return static_cast<u32>(
                DispatchAudioQueueCallbackScope(call, false));
        case LC32AudioToolboxOpAudioQueueDeviceGetCurrentTime:
            return static_cast<u32>(
                DispatchAudioQueueDeviceGetCurrentTime(call));
        case LC32AudioToolboxOpAudioQueueCreateTimeline:
            return static_cast<u32>(
                DispatchAudioQueueCreateTimeline(call));
        case LC32AudioToolboxOpAudioQueueDisposeTimeline:
            return static_cast<u32>(
                DispatchAudioQueueDisposeTimeline(call));
        case LC32AudioToolboxOpAudioQueueGetCurrentTime:
            return static_cast<u32>(
                DispatchAudioQueueGetCurrentTime(call));
        case LC32AudioToolboxOpAudioQueueStart:
            return static_cast<u32>(DispatchAudioQueueStart(call));
        case LC32AudioToolboxOpAudioQueueStop:
            return static_cast<u32>(DispatchAudioQueueStop(call));
        case LC32AudioToolboxOpAudioQueuePause:
            return static_cast<u32>(DispatchAudioQueuePause(call));
        case LC32AudioToolboxOpAudioQueueReset:
            return static_cast<u32>(DispatchAudioQueueReset(call));
        case LC32AudioToolboxOpAudioQueueFlush:
            return static_cast<u32>(DispatchAudioQueueFlush(call));
        case LC32AudioToolboxOpAudioQueueDispose:
            return static_cast<u32>(DispatchAudioQueueDispose(call));
        case LC32AudioToolboxOpRemoteIOOutputStart:
            return static_cast<u32>(DispatchRemoteIOOutputStart(call));
        case LC32AudioToolboxOpRemoteIOOutputSubmit:
            return static_cast<u32>(DispatchRemoteIOOutputSubmit(call));
        case LC32AudioToolboxOpRemoteIOOutputStop:
            return static_cast<u32>(DispatchRemoteIOOutputStop(call));
        case LC32AudioToolboxOpAudioServicesCreateSystemSoundID:
            return static_cast<u32>(
                DispatchAudioServicesCreateSystemSoundID(call));
        case LC32AudioToolboxOpAudioServicesPlaySystemSound:
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            AudioServicesPlaySystemSound(
                static_cast<SystemSoundID>(SlotU32(call, 0)));
            return static_cast<u32>(noErr);
        case LC32AudioToolboxOpAudioServicesPlayAlertSound:
            if(!RequireSlots(call, 1))
                return static_cast<u32>(kAudio_ParamError);
            AudioServicesPlayAlertSound(
                static_cast<SystemSoundID>(SlotU32(call, 0)));
            return static_cast<u32>(noErr);
        case LC32AudioToolboxOpAudioServicesDisposeSystemSoundID:
            return static_cast<u32>(
                DispatchAudioServicesDisposeSystemSoundID(call));
        case LC32AudioToolboxOpAudioServicesAddSystemSoundCompletion:
            return static_cast<u32>(
                DispatchAudioServicesAddSystemSoundCompletion(call));
        case LC32AudioToolboxOpAudioServicesRemoveSystemSoundCompletion:
            return static_cast<u32>(
                DispatchAudioServicesRemoveSystemSoundCompletion(call));
        case LC32AudioToolboxOpAudioServicesGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioServicesGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioServicesGetProperty:
            return static_cast<u32>(
                DispatchAudioServicesGetProperty(call));
        case LC32AudioToolboxOpAudioServicesSetProperty:
            return static_cast<u32>(
                DispatchAudioServicesSetProperty(call));
        case LC32AudioToolboxOpAudioSessionGetPropertySize:
            return static_cast<u32>(
                DispatchAudioSessionGetPropertySize(call));
        case LC32AudioToolboxOpAudioConverterGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioConverterGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioConverterGetProperty:
            return static_cast<u32>(
                DispatchAudioConverterGetProperty(call));
        case LC32AudioToolboxOpAudioConverterSetProperty:
            return static_cast<u32>(
                DispatchAudioConverterSetProperty(call));
        case LC32AudioToolboxOpAudioConverterConvertBuffer:
            return static_cast<u32>(
                DispatchAudioConverterConvertBuffer(call));
        case LC32AudioToolboxOpAudioConverterConvertComplexBuffer:
            return static_cast<u32>(
                DispatchAudioConverterConvertComplexBuffer(call));
        case LC32AudioToolboxOpAudioConverterNewSpecific:
            return static_cast<u32>(
                DispatchAudioConverterNewSpecific(call));
        case LC32AudioToolboxOpAudioFormatGetPropertyInfo:
            return static_cast<u32>(
                DispatchAudioFormatGetPropertyInfo(call));
        case LC32AudioToolboxOpAudioFormatGetProperty:
            return static_cast<u32>(
                DispatchAudioFormatGetProperty(call));
        case LC32AudioToolboxOpAudioUnitGetPropertyInfo:
        case LC32AudioToolboxOpAudioUnitReset:
            /* All guest AudioUnits are emulated inside guest AudioToolbox.m. */
            return static_cast<u32>(kAudio_ParamError);
        case LC32AudioToolboxOpExtAudioFileGetPropertyInfo:
            return static_cast<u32>(
                DispatchExtAudioFileGetPropertyInfo(call));
        case LC32AudioToolboxOpExtAudioFileTell:
            return static_cast<u32>(
                DispatchExtAudioFileTell(call));
        case LC32AudioToolboxOpAudioFileSetProperty:
            return static_cast<u32>(
                DispatchAudioFileSetProperty(call));
        case LC32AudioToolboxOpAudioSessionSetInterruptionListener:
            return static_cast<u32>(
                DispatchAudioSessionSetInterruptionListener(call));
        case LC32AudioToolboxOpAudioSessionAddPropertyListener:
            return static_cast<u32>(
                DispatchAudioSessionAddPropertyListener(call));
        case LC32AudioToolboxOpAudioSessionRemovePropertyListener:
            return static_cast<u32>(
                DispatchAudioSessionRemovePropertyListener(call));
        case LC32AudioToolboxOpExtAudioFileCreateWithURL:
            return static_cast<u32>(
                DispatchExtAudioFileCreateWithURL(call));
        case LC32AudioToolboxOpExtAudioFileWrite:
        case LC32AudioToolboxOpExtAudioFileWriteAsync:
            return static_cast<u32>(
                DispatchExtAudioFileWrite(call));
    }
    return static_cast<u32>(kAudio_ParamError);
}

namespace {

constexpr u32 kLC32MaxAVAudioBuffers = 16;

struct LC32AVAudioBufferDesc {
    u32 channelCount;
    u32 frameLength;
    u32 frameCapacity;
    u32 commonFormat; // 0=Other, 1=Float32, 2=Float64, 3=Int16, 4=Int32
    u32 bufferCount;
    u32 isNonInterleaved;
    u32 bytesPerBuffer[kLC32MaxAVAudioBuffers];
    u32 channelsPerBuffer[kLC32MaxAVAudioBuffers];
};

const AudioBufferList *GetHostAVAudioBufferList(id buffer, bool mutableList) {
    if(!buffer) return nullptr;
    SEL sel = sel_registerName(
        mutableList ? "mutableAudioBufferList" : "audioBufferList");
    if(![buffer respondsToSelector:sel]) return nullptr;
    using ListIMP = const AudioBufferList *(*)(id, SEL);
    IMP imp = class_getMethodImplementation(object_getClass(buffer), sel);
    return imp ? reinterpret_cast<ListIMP>(imp)(buffer, sel) : nullptr;
}

} // namespace

extern "C" u32 LC32_AudioToolbox_DescribeAVAudioPCMBuffer(
        u64 hostBuffer, u32 guestDescPtr) {
    if(!hostBuffer || !guestDescPtr) return 0;
    id buffer = reinterpret_cast<id>(static_cast<uintptr_t>(hostBuffer));
    const AudioBufferList *list = GetHostAVAudioBufferList(buffer, false);
    if(!list || list->mNumberBuffers == 0 ||
       list->mNumberBuffers > kLC32MaxAVAudioBuffers) {
        return 0;
    }

    LC32AVAudioBufferDesc desc = {};
    desc.bufferCount = list->mNumberBuffers;

    SEL frameLenSel = sel_registerName("frameLength");
    SEL frameCapSel = sel_registerName("frameCapacity");
    SEL formatSel = sel_registerName("format");
    using U32IMP = uint32_t (*)(id, SEL);
    using ObjIMP = id (*)(id, SEL);
    using NSUIntIMP = NSUInteger (*)(id, SEL);
    using BoolIMP = BOOL (*)(id, SEL);

    if([buffer respondsToSelector:frameLenSel]) {
        IMP imp = class_getMethodImplementation(
            object_getClass(buffer), frameLenSel);
        if(imp) desc.frameLength = reinterpret_cast<U32IMP>(imp)(buffer, frameLenSel);
    }
    if([buffer respondsToSelector:frameCapSel]) {
        IMP imp = class_getMethodImplementation(
            object_getClass(buffer), frameCapSel);
        if(imp) desc.frameCapacity = reinterpret_cast<U32IMP>(imp)(buffer, frameCapSel);
    }
    if([buffer respondsToSelector:formatSel]) {
        IMP imp = class_getMethodImplementation(
            object_getClass(buffer), formatSel);
        id format = imp ? reinterpret_cast<ObjIMP>(imp)(buffer, formatSel) : nil;
        if(format) {
            SEL chSel = sel_registerName("channelCount");
            SEL fmtSel = sel_registerName("commonFormat");
            SEL intSel = sel_registerName("isInterleaved");
            if([format respondsToSelector:chSel]) {
                IMP cImp = class_getMethodImplementation(
                    object_getClass(format), chSel);
                if(cImp) desc.channelCount =
                    reinterpret_cast<U32IMP>(cImp)(format, chSel);
            }
            if([format respondsToSelector:fmtSel]) {
                IMP fImp = class_getMethodImplementation(
                    object_getClass(format), fmtSel);
                if(fImp) desc.commonFormat = static_cast<u32>(
                    reinterpret_cast<NSUIntIMP>(fImp)(format, fmtSel));
            }
            if([format respondsToSelector:intSel]) {
                IMP iImp = class_getMethodImplementation(
                    object_getClass(format), intSel);
                if(iImp) desc.isNonInterleaved =
                    reinterpret_cast<BoolIMP>(iImp)(format, intSel) ? 0u : 1u;
            }
        }
    }

    for(u32 i = 0; i < desc.bufferCount; ++i) {
        const u32 byteSize = list->mBuffers[i].mDataByteSize;
        if(byteSize > kMaximumAudioBytes) return 0;
        desc.bytesPerBuffer[i] = byteSize;
        desc.channelsPerBuffer[i] = list->mBuffers[i].mNumberChannels;
    }

    return WriteGuestBytes(guestDescPtr, sizeof(desc), &desc) ? 1u : 0u;
}

extern "C" u32 LC32_AudioToolbox_CopyAVAudioPCMBufferData(
        u64 hostBuffer, u32 bufferIndex, u32 guestDataPtr,
        u32 byteCapacity, u32 toHost) {
    if(!hostBuffer || !guestDataPtr) return 0;
    id buffer = reinterpret_cast<id>(static_cast<uintptr_t>(hostBuffer));
    const AudioBufferList *list =
        GetHostAVAudioBufferList(buffer, toHost != 0);
    if(!list || bufferIndex >= list->mNumberBuffers) return 0;
    const AudioBuffer &audioBuffer = list->mBuffers[bufferIndex];
    if(!audioBuffer.mData || audioBuffer.mDataByteSize == 0) return 1;
    const u32 copyBytes = std::min(byteCapacity, audioBuffer.mDataByteSize);
    if(copyBytes == 0) return 1;
    if(copyBytes > kMaximumAudioBytes) return 0;
    return toHost
        ? (ReadGuestBytes(guestDataPtr, copyBytes, audioBuffer.mData) ? 1u : 0u)
        : (WriteGuestBytes(guestDataPtr, copyBytes, audioBuffer.mData) ? 1u : 0u);
}
