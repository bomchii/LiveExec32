@import Darwin;
@import Foundation;
@import OpenAL;

#include "bridge.h"
#include "../../OpenALBridge/LC32OpenALProtocol.h"

#include <dlfcn.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <algorithm>
#include <atomic>
#include <cfloat>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace {

constexpr size_t kMaxGuestTransfer = 256u * 1024u * 1024u;
constexpr size_t kMaxGuestString = 64u * 1024u;
constexpr size_t kMaxContextAttributeWords = 257u;
constexpr uint32_t kHandleIndexBits = 20u;
constexpr uint32_t kHandleIndexMask = (1u << kHandleIndexBits) - 1u;
constexpr uint32_t kHandleGenerationMask =
    (1u << (32u - kHandleIndexBits)) - 1u;

enum class HandleKind : uint8_t {
    Device,
    Context,
};

struct HandleEntry {
    void *pointer = nullptr;
    HandleKind kind = HandleKind::Device;
    uint32_t generation = 1;
    ALenum captureFormat = AL_NONE;
};

std::mutex gHandleMutex;
std::mutex gContextMutex;
std::vector<uint32_t> gActiveContextTokens;
std::once_flag gInterruptionObserverOnce;
std::vector<HandleEntry> gHandles;
std::unordered_map<void *, uint32_t> gDeviceTokens;
std::unordered_map<void *, uint32_t> gContextTokens;
constexpr ALenum kAlFormatMonoIma4 = 0x1300u;
constexpr ALenum kAlFormatStereoIma4 = 0x1301u;
constexpr size_t kIma4PacketBytes = 34u;
constexpr size_t kIma4SamplesPerPacket = 64u;

static bool DecodeAppleIma4Packet(const uint8_t *packet,
                                  int16_t *outSamples,
                                  size_t outStride) {
    static constexpr int kStepTable[89] = {
            7,     8,     9,    10,    11,    12,    13,    14,    16,    17,
           19,    21,    23,    25,    28,    31,    34,    37,    41,    45,
           50,    55,    60,    66,    73,    80,    88,    97,   107,   118,
          130,   143,   157,   173,   190,   209,   230,   253,   279,   307,
          337,   371,   408,   449,   494,   544,   598,   658,   724,   796,
          876,   963,  1060,  1166,  1282,  1411,  1552,  1707,  1878,  2066,
         2272,  2499,  2749,  3024,  3327,  3660,  4026,  4428,  4871,  5358,
         5894,  6484,  7132,  7845,  8630,  9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    };
    static constexpr int kIndexTable[16] = {
        -1, -1, -1, -1, 2, 4, 6, 8,
        -1, -1, -1, -1, 2, 4, 6, 8
    };
    const uint16_t header = (static_cast<uint16_t>(packet[0]) << 8) |
                             static_cast<uint16_t>(packet[1]);
    int predictor = static_cast<int>(static_cast<int16_t>(header & 0xFF80u));
    int stepIndex = static_cast<int>(header & 0x007Fu);
    if(stepIndex > 88) stepIndex = 88;
    size_t outIdx = 0;
    for(size_t i = 2u; i < kIma4PacketBytes; ++i) {
        const uint8_t byte = packet[i];
        for(int n = 0; n < 2; ++n) {
            const int nibble = (n == 0) ? (byte & 0x0Fu) : (byte >> 4);
            const int step = kStepTable[stepIndex];
            int diff = step >> 3;
            if(nibble & 1) diff += step >> 2;
            if(nibble & 2) diff += step >> 1;
            if(nibble & 4) diff += step;
            if(nibble & 8) predictor -= diff;
            else predictor += diff;
            if(predictor > 32767) predictor = 32767;
            else if(predictor < -32768) predictor = -32768;
            stepIndex += kIndexTable[nibble];
            if(stepIndex < 0) stepIndex = 0;
            else if(stepIndex > 88) stepIndex = 88;
            outSamples[outIdx * outStride] = static_cast<int16_t>(predictor);
            ++outIdx;
        }
    }
    return true;
}

static bool DecodeAppleIma4ToPcm16(const uint8_t *data, size_t size,
                                   bool stereo,
                                   std::vector<int16_t> &outPcm) {
    const size_t channels = stereo ? 2u : 1u;
    const size_t blockBytes = kIma4PacketBytes * channels;
    if(size % blockBytes != 0) return false;
    const size_t packetGroups = size / blockBytes;
    const size_t totalSamples = packetGroups * kIma4SamplesPerPacket * channels;
    outPcm.resize(totalSamples);
    for(size_t g = 0; g < packetGroups; ++g) {
        const uint8_t *src = data + g * blockBytes;
        int16_t *dst = outPcm.data() + g * kIma4SamplesPerPacket * channels;
        if(stereo) {
            DecodeAppleIma4Packet(src, dst, 2u);
            DecodeAppleIma4Packet(src + kIma4PacketBytes, dst + 1u, 2u);
        } else {
            DecodeAppleIma4Packet(src, dst, 1u);
        }
    }
    return true;
}

std::atomic<uint32_t> gSilentCurrentContextToken{0};
std::atomic<double> gFallbackMixerOutputRate{44100.0};
std::atomic<ALint> gFallbackRenderingQuality{1};
std::atomic<ALint> gFallbackMaxiumumBusses{128};

std::mutex gASAMutex;
std::unordered_map<uint64_t, std::vector<uint8_t>> gASASourceProperties;
std::unordered_map<uint32_t, std::vector<uint8_t>> gASAListenerProperties;

struct SourceNotificationSub {
    uint32_t contextToken = 0;
    ALuint sid = 0;
    ALuint notificationID = 0;
    uint32_t guestProc = 0;
    uint32_t guestUserData = 0;
    ALint lastState = AL_INITIAL;
    ALint lastProcessed = 0;
};

struct FiredSourceNotification {
    ALuint sid = 0;
    ALuint notificationID = 0;
    uint32_t guestProc = 0;
    uint32_t guestUserData = 0;
};

std::mutex gNotificationMutex;
std::condition_variable gNotificationCV;
std::vector<SourceNotificationSub> gNotificationSubs;
bool gNotificationThreadStarted = false;

static void DeliverGuestSourceNotification(
        const FiredSourceNotification &note) {
    if(!note.guestProc) return;
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = note.guestProc;
    descriptor.argumentCount = 3;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = note.sid;
    descriptor.arguments[1].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[1].value = note.notificationID;
    descriptor.arguments[2].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[2].value = note.guestUserData;
    (void)Dynarmic_submit_guest_function_callback(&descriptor);
}

static void EnsureNotificationThreadStartedLocked();
static void SourceNotificationPollLoop();

static void RemoveNotificationsForSource(uint32_t contextToken, ALuint sid) {
    std::lock_guard<std::mutex> lock(gNotificationMutex);
    gNotificationSubs.erase(
        std::remove_if(gNotificationSubs.begin(), gNotificationSubs.end(),
            [contextToken, sid](const SourceNotificationSub &s) {
                return s.contextToken == contextToken && s.sid == sid;
            }),
        gNotificationSubs.end());
}

static void RemoveNotificationsForContext(uint32_t contextToken) {
    std::lock_guard<std::mutex> lock(gNotificationMutex);
    gNotificationSubs.erase(
        std::remove_if(gNotificationSubs.begin(), gNotificationSubs.end(),
            [contextToken](const SourceNotificationSub &s) {
                return s.contextToken == contextToken;
            }),
        gNotificationSubs.end());
}

static bool HasMicrophoneUsageDescription() {
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    id description = info[@"NSMicrophoneUsageDescription"];
    if ([description isKindOfClass:NSString.class] &&
        [(NSString *)description length] > 0) {
        return true;
    }
    id localized = [NSBundle.mainBundle
        objectForInfoDictionaryKey:@"NSMicrophoneUsageDescription"];
    return [localized isKindOfClass:NSString.class] &&
           [(NSString *)localized length] > 0;
}

static bool UseSilentSimulatorContext() {
#if TARGET_OS_SIMULATOR
    const bool isSimulator = true;
#else
    // LiveExec32 is built as an iPhoneOS binary and then converted to a dylib
    // for LiveContainer, so TARGET_OS_SIMULATOR remains false in that path.
    // CoreSimulator supplies these variables to every launched application.
    static const bool isSimulator =
        getenv("SIMULATOR_UDID") != nullptr ||
        getenv("SIMULATOR_DEVICE_NAME") != nullptr;
#endif
    if(!isSimulator) return false;
    // Opt out only for diagnostics; never enable the silent renderer on device.
    const char *overrideValue = getenv("LC32_OPENAL_SILENT_CONTEXT");
    return !overrideValue || (overrideValue[0] && strcmp(overrideValue, "0"));
}

static std::unordered_map<void *, uint32_t> &ReverseHandles(HandleKind kind) {
    return kind == HandleKind::Device ? gDeviceTokens : gContextTokens;
}

static uint32_t MakeHandleToken(size_t index, uint32_t generation) {
    if (index + 1u > kHandleIndexMask) return 0;
    return ((generation & kHandleGenerationMask) << kHandleIndexBits) |
           static_cast<uint32_t>(index + 1u);
}

static bool DecodeHandleToken(uint32_t token, size_t *index,
                              uint32_t *generation) {
    const uint32_t encodedIndex = token & kHandleIndexMask;
    if (encodedIndex == 0) return false;
    *index = encodedIndex - 1u;
    *generation = token >> kHandleIndexBits;
    return *generation != 0;
}

static uint32_t RegisterHandle(void *pointer, HandleKind kind,
                               ALenum captureFormat = AL_NONE) {
    if (pointer == nullptr) return 0;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    auto &reverse = ReverseHandles(kind);
    auto existing = reverse.find(pointer);
    if (existing != reverse.end()) {
        size_t index = 0;
        uint32_t generation = 0;
        if (DecodeHandleToken(existing->second, &index, &generation) &&
            index < gHandles.size()) {
            if (captureFormat != AL_NONE) {
                gHandles[index].captureFormat = captureFormat;
            }
            return existing->second;
        }
        reverse.erase(existing);
    }

    size_t index = 0;
    for (; index < gHandles.size(); index++) {
        if (gHandles[index].pointer == nullptr) break;
    }
    if (index == gHandles.size()) {
        if (index + 1u > kHandleIndexMask) return 0;
        gHandles.emplace_back();
    }

    HandleEntry &entry = gHandles[index];
    if (entry.generation == 0 ||
        entry.generation > kHandleGenerationMask) {
        entry.generation = 1;
    }
    entry.pointer = pointer;
    entry.kind = kind;
    entry.captureFormat = captureFormat;
    const uint32_t token = MakeHandleToken(index, entry.generation);
    reverse[pointer] = token;
    return token;
}

static bool LookupHandle(uint32_t token, HandleKind kind, void **pointer,
                         ALenum *captureFormat = nullptr) {
    if (token == 0) {
        *pointer = nullptr;
        if (captureFormat != nullptr) *captureFormat = AL_NONE;
        return true;
    }

    size_t index = 0;
    uint32_t generation = 0;
    if (!DecodeHandleToken(token, &index, &generation)) return false;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    if (index >= gHandles.size()) return false;
    const HandleEntry &entry = gHandles[index];
    if (entry.pointer == nullptr || entry.kind != kind ||
        entry.generation != generation) {
        return false;
    }
    *pointer = entry.pointer;
    if (captureFormat != nullptr) *captureFormat = entry.captureFormat;
    return true;
}

static void ForgetHandle(uint32_t token, HandleKind kind) {
    size_t index = 0;
    uint32_t generation = 0;
    if (!DecodeHandleToken(token, &index, &generation)) return;
    std::lock_guard<std::mutex> lock(gHandleMutex);
    if (index >= gHandles.size()) return;
    HandleEntry &entry = gHandles[index];
    if (entry.pointer == nullptr || entry.kind != kind ||
        entry.generation != generation) {
        return;
    }
    ReverseHandles(kind).erase(entry.pointer);
    entry.pointer = nullptr;
    entry.captureFormat = AL_NONE;
    entry.generation = (entry.generation % kHandleGenerationMask) + 1u;
}

static bool ReadGuest(uint32_t address, void *destination, size_t size) {
    if (size == 0) return true;
    if (address == 0 || destination == nullptr || size > kMaxGuestTransfer) {
        return false;
    }
    return Dynarmic_mem_1read(address, size,
                             static_cast<char *>(destination)) == 0;
}

static bool WriteGuest(uint32_t address, const void *source, size_t size) {
    if (size == 0) return true;
    if (address == 0 || source == nullptr || size > kMaxGuestTransfer) {
        return false;
    }
    return Dynarmic_mem_1write(address, size,
                              const_cast<char *>(
                                  static_cast<const char *>(source))) == 0;
}

template <typename T>
static bool TransferSize(int64_t count, size_t *size) {
    if (count < 0 ||
        static_cast<uint64_t>(count) >
            kMaxGuestTransfer / sizeof(T)) {
        return false;
    }
    *size = static_cast<size_t>(count) * sizeof(T);
    return true;
}

template <typename T>
static bool ReadGuestArray(uint32_t address, int64_t count,
                           std::vector<T> *values) {
    size_t size = 0;
    if (!TransferSize<T>(count, &size)) return false;
    values->resize(static_cast<size_t>(count));
    return size == 0 || ReadGuest(address, values->data(), size);
}

template <typename T>
static bool WriteGuestArray(uint32_t address,
                            const std::vector<T> &values) {
    size_t size = 0;
    if (!TransferSize<T>(values.size(), &size)) return false;
    return size == 0 || WriteGuest(address, values.data(), size);
}

static bool ReadGuestCString(uint32_t address, std::string *string,
                             bool nullAllowed = false) {
    string->clear();
    if (address == 0) return nullAllowed;
    for (size_t offset = 0; offset < kMaxGuestString; offset++) {
        if (offset > UINT32_MAX - address) {
            string->clear();
            return false;
        }
        char character = 0;
        if (!ReadGuest(address + static_cast<uint32_t>(offset),
                       &character, sizeof(character))) {
            string->clear();
            return false;
        }
        if (character == '\0') return true;
        string->push_back(character);
    }
    string->clear();
    return false;
}

static ALfloat WordToFloat(uint32_t word) {
    ALfloat value = 0.0f;
    static_assert(sizeof(value) == sizeof(word), "unexpected ALfloat size");
    memcpy(&value, &word, sizeof(value));
    return value;
}

static uint32_t FloatToWord(ALfloat value) {
    uint32_t word = 0;
    memcpy(&word, &value, sizeof(word));
    return word;
}

static void SetDoubleResult(LC32OpenALPacket *packet, ALdouble value) {
    uint64_t bits = 0;
    static_assert(sizeof(bits) == sizeof(value), "unexpected ALdouble size");
    memcpy(&bits, &value, sizeof(bits));
    packet->words[0] = static_cast<uint32_t>(bits);
    packet->words[1] = static_cast<uint32_t>(bits >> 32u);
}

static size_t ListenerVectorCount(ALenum parameter) {
    if (parameter == AL_ORIENTATION) return 6;
    if (parameter == AL_POSITION || parameter == AL_VELOCITY) return 3;
    return 1;
}

static size_t SourceVectorCount(ALenum parameter) {
    if (parameter == AL_POSITION || parameter == AL_VELOCITY ||
        parameter == AL_DIRECTION) {
        return 3;
    }
    return 1;
}

static bool IsALCStringList(ALCenum parameter, bool nullDevice) {
    if (!nullDevice) return false;
    if (parameter == ALC_DEVICE_SPECIFIER) {
        return alcIsExtensionPresent(nullptr, "ALC_ENUMERATION_EXT") ==
               ALC_TRUE;
    }
    if (parameter == ALC_ALL_DEVICES_SPECIFIER) {
        return alcIsExtensionPresent(nullptr, "ALC_ENUMERATE_ALL_EXT") ==
               ALC_TRUE;
    }
    if (parameter == ALC_CAPTURE_DEVICE_SPECIFIER) {
        return alcIsExtensionPresent(nullptr, "ALC_EXT_CAPTURE") == ALC_TRUE;
    }
    return false;
}

static size_t HostStringSize(const char *string, bool stringList) {
    if (string == nullptr) return 0;
    if (!stringList) {
        const size_t length = strnlen(string, kMaxGuestString);
        return length == kMaxGuestString ? 0 : length + 1u;
    }

    bool previousWasNull = false;
    for (size_t index = 0; index < kMaxGuestString; index++) {
        const bool isNull = string[index] == '\0';
        if (isNull && previousWasNull) return index + 1u;
        previousWasNull = isNull;
    }
    return 0;
}

static void CopyStringResult(LC32OpenALPacket *packet, const char *string,
                             bool stringList, uint32_t destinationWord,
                             uint32_t capacityWord) {
    const uint32_t destination = packet->words[destinationWord];
    const size_t capacity = packet->words[capacityWord];
    const size_t required = HostStringSize(string, stringList);
    if (required != 0 && destination != 0 && capacity >= required) {
        if (!WriteGuest(destination, string, required)) {
            packet->words[0] = 0;
            return;
        }
    }
    packet->words[0] = required <= UINT32_MAX
        ? static_cast<uint32_t>(required) : 0;
}

static bool ReadContextAttributes(uint32_t address,
                                  std::vector<ALCint> *attributes) {
    attributes->clear();
    if (address == 0) return true;
    for (size_t index = 0; index < kMaxContextAttributeWords; index++) {
        const size_t offset = index * sizeof(ALCint);
        if (offset > UINT32_MAX - address) {
            attributes->clear();
            return false;
        }
        ALCint value = 0;
        if (!ReadGuest(address + static_cast<uint32_t>(offset),
                       &value, sizeof(value))) {
            attributes->clear();
            return false;
        }
        attributes->push_back(value);
        if (value == 0) return (index % 2u) == 0u;
    }
    attributes->clear();
    return false;
}

static size_t BytesPerCaptureSample(ALenum format) {
    switch (format) {
        case AL_FORMAT_MONO8: return 1;
        case AL_FORMAT_MONO16: return 2;
        case AL_FORMAT_STEREO8: return 2;
        case AL_FORMAT_STEREO16: return 4;
        default: return 0;
    }
}

static ALCdevice *DeviceForToken(uint32_t token, bool *valid,
                                 ALenum *captureFormat = nullptr) {
    void *pointer = nullptr;
    *valid = LookupHandle(token, HandleKind::Device,
                          &pointer, captureFormat);
    return static_cast<ALCdevice *>(pointer);
}

static ALCcontext *ContextForToken(uint32_t token, bool *valid) {
    void *pointer = nullptr;
    *valid = LookupHandle(token, HandleKind::Context, &pointer);
    return static_cast<ALCcontext *>(pointer);
}

#include "SilentContext.h"

static void SourceNotificationPollLoop() {
    while(true) {
        std::vector<SourceNotificationSub> snapshot;
        {
            std::unique_lock<std::mutex> lock(gNotificationMutex);
            gNotificationCV.wait_for(lock, std::chrono::milliseconds(20), [] {
                return !gNotificationSubs.empty();
            });
            if(gNotificationSubs.empty()) continue;
            snapshot = gNotificationSubs;
        }

        std::vector<FiredSourceNotification> fired;
        const bool silent = UseSilentSimulatorContext();
        const double now = silent ? SilentNow() : 0.0;
        for(auto &sub : snapshot) {
            ALint curState = sub.lastState;
            ALint curProcessed = sub.lastProcessed;
            bool ok = false;
            if(silent) {
                std::lock_guard<std::mutex> lock(gSilentMutex);
                auto cit = gSilentContexts.find(sub.contextToken);
                if(cit != gSilentContexts.end()) {
                    auto &ctx = cit->second;
                    auto sit = ctx.sources.find(sub.sid);
                    auto dit = gSilentDevices.find(ctx.device);
                    if(sit != ctx.sources.end() && dit != gSilentDevices.end()) {
                        AdvanceSilentSource(sit->second, dit->second, now,
                                            ctx.suspended);
                        curState = sit->second.state;
                        curProcessed = sit->second.looping()
                            ? 0 : static_cast<ALint>(sit->second.cursor);
                        ok = true;
                    }
                }
            } else {
                std::lock_guard<std::mutex> ctxLock(gContextMutex);
                if(alcGetCurrentContext() != nullptr) {
                    alGetSourcei(sub.sid, AL_SOURCE_STATE, &curState);
                    alGetSourcei(sub.sid, AL_BUFFERS_PROCESSED, &curProcessed);
                    ok = true;
                }
            }
            if(!ok) continue;
            bool shouldFire = false;
            if(sub.notificationID == AL_SOURCE_STATE &&
               curState != sub.lastState) {
                shouldFire = true;
            } else if(sub.notificationID == AL_BUFFERS_PROCESSED &&
                      curProcessed > sub.lastProcessed) {
                shouldFire = true;
            } else if(sub.notificationID == 0x9000u /* AL_QUEUE_HAS_LOOPED */ &&
                      curState == AL_PLAYING &&
                      curProcessed < sub.lastProcessed) {
                shouldFire = true;
            }
            if(shouldFire) {
                fired.push_back({sub.sid, sub.notificationID,
                                 sub.guestProc, sub.guestUserData});
            }
            sub.lastState = curState;
            sub.lastProcessed = curProcessed;
        }

        if(!snapshot.empty()) {
            std::lock_guard<std::mutex> lock(gNotificationMutex);
            for(auto &live : gNotificationSubs) {
                for(const auto &updated : snapshot) {
                    if(live.contextToken == updated.contextToken &&
                       live.sid == updated.sid &&
                       live.notificationID == updated.notificationID &&
                       live.guestProc == updated.guestProc &&
                       live.guestUserData == updated.guestUserData) {
                        live.lastState = updated.lastState;
                        live.lastProcessed = updated.lastProcessed;
                        break;
                    }
                }
            }
        }

        for(const auto &note : fired) {
            DeliverGuestSourceNotification(note);
        }
    }
}

static void EnsureNotificationThreadStartedLocked() {
    if(gNotificationThreadStarted) return;
    gNotificationThreadStarted = true;
    std::thread(SourceNotificationPollLoop).detach();
}

static void HandleOpenALAudioInterruption(BOOL began) {
    std::lock_guard<std::mutex> ctxLock(gContextMutex);
    const bool silent = UseSilentSimulatorContext();
    for(uint32_t token : gActiveContextTokens) {
        bool valid = false;
        ALCcontext *context = ContextForToken(token, &valid);
        if(!valid || !context) continue;
        if(silent) {
            SuspendSilentContext(token, began ? true : false);
        } else if(began) {
            alcSuspendContext(context);
        } else {
            alcProcessContext(context);
        }
    }
}

} // namespace

@interface LC32OpenALInterruptionObserver : NSObject
- (void)handleInterruption:(NSNotification *)notification;
- (void)handleRouteChange:(NSNotification *)notification;
- (void)handleMediaServicesReset:(NSNotification *)notification;
- (void)scheduleContextRecovery;
@end

@implementation LC32OpenALInterruptionObserver
- (void)scheduleContextRecovery {
    // Allow iOS Bluetooth HFP/A2DP route transitions and media resets to settle
    // before suspending, reactivating AVAudioSession, and resuming OpenAL.
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW,
            static_cast<int64_t>(100 * NSEC_PER_MSEC)),
        dispatch_get_main_queue(), ^{
            HandleOpenALAudioInterruption(YES);
            if(!UseSilentSimulatorContext()) {
                Class avClass = NSClassFromString(@"AVAudioSession");
                SEL sharedSel = sel_registerName("sharedInstance");
                if(avClass && [avClass respondsToSelector:sharedSel]) {
                    id session = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
                        avClass, sharedSel);
                    SEL activeSel = sel_registerName("setActive:error:");
                    if(session && [session respondsToSelector:activeSel]) {
                        NSError *err = nil;
                        reinterpret_cast<BOOL (*)(id, SEL, BOOL, NSError **)>(
                            objc_msgSend)(session, activeSel, YES, &err);
                    }
                }
            }
            HandleOpenALAudioInterruption(NO);
        });
}

- (void)handleRouteChange:(NSNotification *)notification {
    (void)notification;
    [self scheduleContextRecovery];
}

- (void)handleMediaServicesReset:(NSNotification *)notification {
    (void)notification;
    [self scheduleContextRecovery];
}

- (void)handleInterruption:(NSNotification *)notification {
    NSDictionary *info = notification.userInfo;
    if(!info) return;
    id *typeKeySym = reinterpret_cast<id *>(
        dlsym(RTLD_DEFAULT, "AVAudioSessionInterruptionTypeKey"));
    NSString *typeKey = (typeKeySym && *typeKeySym)
        ? (NSString *)*typeKeySym
        : @"AVAudioSessionInterruptionTypeKey";
    id value = info[typeKey];
    if(![value respondsToSelector:@selector(unsignedIntegerValue)]) return;
    const NSUInteger type = [value unsignedIntegerValue];
    // AVAudioSessionInterruptionTypeBegan = 1, Ended = 0
    if(type == 1) {
        HandleOpenALAudioInterruption(YES);
    } else if(type == 0) {
        if(!UseSilentSimulatorContext()) {
            Class avClass = NSClassFromString(@"AVAudioSession");
            SEL sharedSel = sel_registerName("sharedInstance");
            if(avClass && [avClass respondsToSelector:sharedSel]) {
                id session = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
                    avClass, sharedSel);
                SEL activeSel = sel_registerName("setActive:error:");
                if(session && [session respondsToSelector:activeSel]) {
                    NSError *err = nil;
                    reinterpret_cast<BOOL (*)(id, SEL, BOOL, NSError **)>(
                        objc_msgSend)(session, activeSel, YES, &err);
                }
            }
        }
        HandleOpenALAudioInterruption(NO);
    }
}
@end

namespace {
static void EnsureOpenALInterruptionObserverInstalled() {
    std::call_once(gInterruptionObserverOnce, [] {
        if(!dlopen("/System/Library/Frameworks/AVFAudio.framework/AVFAudio", RTLD_LAZY)) {
            (void)dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        }
        Class avClass = NSClassFromString(@"AVAudioSession");
        SEL sharedSel = sel_registerName("sharedInstance");
        if(!avClass || ![avClass respondsToSelector:sharedSel]) return;
        id session = reinterpret_cast<id (*)(id, SEL)>(objc_msgSend)(
            avClass, sharedSel);
        if(!session) return;
        static LC32OpenALInterruptionObserver *observer =
            [[LC32OpenALInterruptionObserver alloc] init];
        id *nameSym = reinterpret_cast<id *>(
            dlsym(RTLD_DEFAULT, "AVAudioSessionInterruptionNotification"));
        NSString *name = (nameSym && *nameSym)
            ? (NSString *)*nameSym
            : @"AVAudioSessionInterruptionNotification";
        [NSNotificationCenter.defaultCenter addObserver:observer
                                                 selector:@selector(handleInterruption:)
                                                     name:name
                                                   object:session];
        id *routeSym = reinterpret_cast<id *>(
            dlsym(RTLD_DEFAULT, "AVAudioSessionRouteChangeNotification"));
        NSString *routeName = (routeSym && *routeSym)
            ? (NSString *)*routeSym
            : @"AVAudioSessionRouteChangeNotification";
        [NSNotificationCenter.defaultCenter addObserver:observer
                                                 selector:@selector(handleRouteChange:)
                                                     name:routeName
                                                   object:session];
        id *resetSym = reinterpret_cast<id *>(
            dlsym(RTLD_DEFAULT, "AVAudioSessionMediaServicesWereResetNotification"));
        NSString *resetName = (resetSym && *resetSym)
            ? (NSString *)*resetSym
            : @"AVAudioSessionMediaServicesWereResetNotification";
        [NSNotificationCenter.defaultCenter addObserver:observer
                                                 selector:@selector(handleMediaServicesReset:)
                                                     name:resetName
                                                   object:session];
    });
}
} // namespace

extern "C" __attribute__((visibility("default")))
uint32_t LC32_OpenAL_Dispatch(uint32_t opcode, uint32_t guestPacket,
                             uint32_t) {
    LC32OpenALPacket packet = {};
    if (!ReadGuest(guestPacket, &packet, sizeof(packet))) return 0;

    uint32_t *const w = packet.words;
    bool valid = false;

    if(UseSilentSimulatorContext() && opcode > LC32_OPENAL_OP_INVALID &&
       opcode < LC32_OPENAL_OP_alcCreateContext &&
       opcode != LC32_OPENAL_OP_alSourceAddNotification &&
       opcode != LC32_OPENAL_OP_alSourceRemoveNotification) {
        if(opcode == LC32_OPENAL_OP_alDeleteSources) {
            const uint32_t ctxToken = gSilentCurrentContextToken.load();
            const ALsizei count = static_cast<ALsizei>(w[0]);
            std::vector<ALuint> deleted;
            if(count > 0 && ReadGuestArray(w[1], count, &deleted)) {
                for(ALuint sid : deleted) {
                    RemoveNotificationsForSource(ctxToken, sid);
                }
            }
        }
        return DispatchSilentAL(opcode, packet) &&
            WriteGuest(guestPacket, &packet, sizeof(packet)) ? 1u : 0u;
    }

    switch (opcode) {
        case LC32_OPENAL_OP_alEnable:
            alEnable(static_cast<ALenum>(w[0]));
            break;
        case LC32_OPENAL_OP_alDisable:
            alDisable(static_cast<ALenum>(w[0]));
            break;
        case LC32_OPENAL_OP_alIsEnabled:
            w[0] = alIsEnabled(static_cast<ALenum>(w[0]));
            break;
        case LC32_OPENAL_OP_alGetString: {
            const char *string = alGetString(static_cast<ALenum>(w[0]));
            CopyStringResult(&packet, string, false,
                LC32_OPENAL_AL_GET_STRING_DESTINATION_WORD,
                LC32_OPENAL_AL_GET_STRING_CAPACITY_WORD);
            break;
        }
        case LC32_OPENAL_OP_alGetBooleanv: {
            ALboolean value = AL_FALSE;
            alGetBooleanv(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetIntegerv: {
            ALint value = 0;
            alGetIntegerv(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetFloatv: {
            ALfloat value = 0;
            alGetFloatv(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetDoublev: {
            ALdouble value = 0;
            alGetDoublev(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBoolean:
            w[0] = alGetBoolean(static_cast<ALenum>(w[0]));
            break;
        case LC32_OPENAL_OP_alGetInteger:
            w[0] = static_cast<uint32_t>(
                alGetInteger(static_cast<ALenum>(w[0])));
            break;
        case LC32_OPENAL_OP_alGetFloat:
            w[0] = FloatToWord(alGetFloat(static_cast<ALenum>(w[0])));
            break;
        case LC32_OPENAL_OP_alGetDouble:
            SetDoubleResult(&packet,
                            alGetDouble(static_cast<ALenum>(w[0])));
            break;
        case LC32_OPENAL_OP_alGetError:
            w[0] = alGetError();
            break;
        case LC32_OPENAL_OP_alIsExtensionPresent: {
            std::string name;
            w[0] = ReadGuestCString(w[0], &name)
                ? alIsExtensionPresent(name.c_str()) : AL_FALSE;
            break;
        }
        case LC32_OPENAL_OP_alGetProcAddress: {
            std::string name;
            w[0] = ReadGuestCString(w[0], &name) &&
                   alGetProcAddress(name.c_str()) != nullptr;
            break;
        }
        case LC32_OPENAL_OP_alGetEnumValue: {
            std::string name;
            w[0] = ReadGuestCString(w[0], &name)
                ? static_cast<uint32_t>(alGetEnumValue(name.c_str())) : 0;
            break;
        }
        case LC32_OPENAL_OP_alListenerf:
            alListenerf(static_cast<ALenum>(w[0]), WordToFloat(w[1]));
            break;
        case LC32_OPENAL_OP_alListener3f:
            alListener3f(static_cast<ALenum>(w[0]), WordToFloat(w[1]),
                         WordToFloat(w[2]), WordToFloat(w[3]));
            break;
        case LC32_OPENAL_OP_alListenerfv: {
            std::vector<ALfloat> values;
            if (!ReadGuestArray(w[1], ListenerVectorCount(w[0]), &values))
                return 0;
            alListenerfv(static_cast<ALenum>(w[0]), values.data());
            break;
        }
        case LC32_OPENAL_OP_alListeneri:
            alListeneri(static_cast<ALenum>(w[0]),
                        static_cast<ALint>(w[1]));
            break;
        case LC32_OPENAL_OP_alListener3i:
            alListener3i(static_cast<ALenum>(w[0]),
                static_cast<ALint>(w[1]), static_cast<ALint>(w[2]),
                static_cast<ALint>(w[3]));
            break;
        case LC32_OPENAL_OP_alListeneriv: {
            std::vector<ALint> values;
            if (!ReadGuestArray(w[1], ListenerVectorCount(w[0]), &values))
                return 0;
            alListeneriv(static_cast<ALenum>(w[0]), values.data());
            break;
        }
        case LC32_OPENAL_OP_alGetListenerf: {
            ALfloat value = 0;
            alGetListenerf(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetListener3f: {
            ALfloat values[3] = {};
            alGetListener3f(static_cast<ALenum>(w[0]),
                            &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 1], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetListenerfv: {
            std::vector<ALfloat> values(ListenerVectorCount(w[0]));
            alGetListenerfv(static_cast<ALenum>(w[0]), values.data());
            if (!WriteGuestArray(w[1], values)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetListeneri: {
            ALint value = 0;
            alGetListeneri(static_cast<ALenum>(w[0]), &value);
            if (!WriteGuest(w[1], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetListener3i: {
            ALint values[3] = {};
            alGetListener3i(static_cast<ALenum>(w[0]),
                            &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 1], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetListeneriv: {
            std::vector<ALint> values(ListenerVectorCount(w[0]));
            alGetListeneriv(static_cast<ALenum>(w[0]), values.data());
            if (!WriteGuestArray(w[1], values)) return 0;
            break;
        }

        case LC32_OPENAL_OP_alGenSources: {
            const ALsizei count = static_cast<ALsizei>(w[0]);
            size_t ignored = 0;
            if (!TransferSize<ALuint>(count, &ignored)) return 0;
            std::vector<ALuint> sources(static_cast<size_t>(count));
            alGenSources(count, sources.data());
            if (!WriteGuestArray(w[1], sources)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alDeleteSources: {
            const ALsizei count = static_cast<ALsizei>(w[0]);
            std::vector<ALuint> sources;
            if (!ReadGuestArray(w[1], count, &sources)) return 0;
            for (ALuint sid : sources) {
                RemoveNotificationsForSource(
                    gSilentCurrentContextToken.load(), sid);
            }
            alDeleteSources(count, sources.data());
            break;
        }
        case LC32_OPENAL_OP_alIsSource:
            w[0] = alIsSource(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alSourcef:
            alSourcef(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                      WordToFloat(w[2]));
            break;
        case LC32_OPENAL_OP_alSource3f:
            alSource3f(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                       WordToFloat(w[2]), WordToFloat(w[3]),
                       WordToFloat(w[4]));
            break;
        case LC32_OPENAL_OP_alSourcefv: {
            std::vector<ALfloat> values;
            if (!ReadGuestArray(w[2], SourceVectorCount(w[1]), &values))
                return 0;
            alSourcefv(static_cast<ALuint>(w[0]),
                       static_cast<ALenum>(w[1]), values.data());
            break;
        }
        case LC32_OPENAL_OP_alSourcei:
            alSourcei(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                      static_cast<ALint>(w[2]));
            break;
        case LC32_OPENAL_OP_alSource3i:
            alSource3i(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                static_cast<ALint>(w[2]), static_cast<ALint>(w[3]),
                static_cast<ALint>(w[4]));
            break;
        case LC32_OPENAL_OP_alSourceiv: {
            std::vector<ALint> values;
            if (!ReadGuestArray(w[2], SourceVectorCount(w[1]), &values))
                return 0;
            alSourceiv(static_cast<ALuint>(w[0]),
                       static_cast<ALenum>(w[1]), values.data());
            break;
        }
        case LC32_OPENAL_OP_alGetSourcef: {
            ALfloat value = 0;
            alGetSourcef(static_cast<ALuint>(w[0]),
                         static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetSource3f: {
            ALfloat values[3] = {};
            alGetSource3f(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]),
                          &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 2], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetSourcefv: {
            std::vector<ALfloat> values(SourceVectorCount(w[1]));
            alGetSourcefv(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]), values.data());
            if (!WriteGuestArray(w[2], values)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetSourcei: {
            ALint value = 0;
            alGetSourcei(static_cast<ALuint>(w[0]),
                         static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetSource3i: {
            ALint values[3] = {};
            alGetSource3i(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]),
                          &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 2], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetSourceiv: {
            std::vector<ALint> values(SourceVectorCount(w[1]));
            alGetSourceiv(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]), values.data());
            if (!WriteGuestArray(w[2], values)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alSourcePlayv:
        case LC32_OPENAL_OP_alSourceStopv:
        case LC32_OPENAL_OP_alSourceRewindv:
        case LC32_OPENAL_OP_alSourcePausev: {
            const ALsizei count = static_cast<ALsizei>(w[0]);
            std::vector<ALuint> sources;
            if (!ReadGuestArray(w[1], count, &sources)) return 0;
            if (opcode == LC32_OPENAL_OP_alSourcePlayv)
                alSourcePlayv(count, sources.data());
            else if (opcode == LC32_OPENAL_OP_alSourceStopv)
                alSourceStopv(count, sources.data());
            else if (opcode == LC32_OPENAL_OP_alSourceRewindv)
                alSourceRewindv(count, sources.data());
            else
                alSourcePausev(count, sources.data());
            break;
        }
        case LC32_OPENAL_OP_alSourcePlay:
            alSourcePlay(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alSourceStop:
            alSourceStop(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alSourceRewind:
            alSourceRewind(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alSourcePause:
            alSourcePause(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alSourceQueueBuffers:
        case LC32_OPENAL_OP_alSourceUnqueueBuffers: {
            const ALuint source = static_cast<ALuint>(w[0]);
            const ALsizei count = static_cast<ALsizei>(w[1]);
            if (opcode == LC32_OPENAL_OP_alSourceQueueBuffers) {
                std::vector<ALuint> buffers;
                if (!ReadGuestArray(w[2], count, &buffers)) return 0;
                alSourceQueueBuffers(source, count, buffers.data());
            } else {
                size_t ignored = 0;
                if (!TransferSize<ALuint>(count, &ignored)) return 0;
                std::vector<ALuint> buffers(static_cast<size_t>(count));
                alSourceUnqueueBuffers(source, count, buffers.data());
                if (!WriteGuestArray(w[2], buffers)) return 0;
            }
            break;
        }
        case LC32_OPENAL_OP_alGenBuffers: {
            const ALsizei count = static_cast<ALsizei>(w[0]);
            size_t ignored = 0;
            if (!TransferSize<ALuint>(count, &ignored)) return 0;
            std::vector<ALuint> buffers(static_cast<size_t>(count));
            alGenBuffers(count, buffers.data());
            if (!WriteGuestArray(w[1], buffers)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alDeleteBuffers: {
            const ALsizei count = static_cast<ALsizei>(w[0]);
            std::vector<ALuint> buffers;
            if (!ReadGuestArray(w[1], count, &buffers)) return 0;
            alDeleteBuffers(count, buffers.data());
            break;
        }
        case LC32_OPENAL_OP_alIsBuffer:
            w[0] = alIsBuffer(static_cast<ALuint>(w[0]));
            break;
        case LC32_OPENAL_OP_alBufferData: {
            const ALenum format = static_cast<ALenum>(w[1]);
            const ALsizei size = static_cast<ALsizei>(w[3]);
            const ALsizei freq = static_cast<ALsizei>(w[4]);
            if (size == 0) break; // 0-byte buffer upload / alBufferDataStatic is a no-op.
            size_t byteCount = 0;
            if (!TransferSize<uint8_t>(size, &byteCount)) return 0;
            std::vector<uint8_t> bytes;
            if (!ReadGuestArray(w[2], size, &bytes)) return 0;
            if (format == kAlFormatMonoIma4 || format == kAlFormatStereoIma4) {
                const bool stereo = (format == kAlFormatStereoIma4);
                std::vector<int16_t> pcm;
                if (!DecodeAppleIma4ToPcm16(bytes.data(), bytes.size(),
                                            stereo, pcm)) {
                    break;
                }
                const ALsizei pcmBytes =
                    static_cast<ALsizei>(pcm.size() * sizeof(int16_t));
                alBufferData(static_cast<ALuint>(w[0]),
                             stereo ? AL_FORMAT_STEREO16 : AL_FORMAT_MONO16,
                             pcm.data(), pcmBytes, freq);
            } else {
                alBufferData(static_cast<ALuint>(w[0]), format,
                             bytes.data(), size, freq);
            }
            break;
        }
        case LC32_OPENAL_OP_alBufferf:
            alBufferf(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                      WordToFloat(w[2]));
            break;
        case LC32_OPENAL_OP_alBuffer3f:
            alBuffer3f(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                       WordToFloat(w[2]), WordToFloat(w[3]),
                       WordToFloat(w[4]));
            break;
        case LC32_OPENAL_OP_alBufferfv: {
            ALfloat value = 0;
            if (!ReadGuest(w[2], &value, sizeof(value))) return 0;
            alBufferfv(static_cast<ALuint>(w[0]),
                       static_cast<ALenum>(w[1]), &value);
            break;
        }
        case LC32_OPENAL_OP_alBufferi:
            alBufferi(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                      static_cast<ALint>(w[2]));
            break;
        case LC32_OPENAL_OP_alBuffer3i:
            alBuffer3i(static_cast<ALuint>(w[0]), static_cast<ALenum>(w[1]),
                static_cast<ALint>(w[2]), static_cast<ALint>(w[3]),
                static_cast<ALint>(w[4]));
            break;
        case LC32_OPENAL_OP_alBufferiv: {
            ALint value = 0;
            if (!ReadGuest(w[2], &value, sizeof(value))) return 0;
            alBufferiv(static_cast<ALuint>(w[0]),
                       static_cast<ALenum>(w[1]), &value);
            break;
        }
        case LC32_OPENAL_OP_alGetBufferf: {
            ALfloat value = 0;
            alGetBufferf(static_cast<ALuint>(w[0]),
                         static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBuffer3f: {
            ALfloat values[3] = {};
            alGetBuffer3f(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]),
                          &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 2], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBufferfv: {
            ALfloat value = 0;
            alGetBufferfv(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBufferi: {
            ALint value = 0;
            alGetBufferi(static_cast<ALuint>(w[0]),
                         static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBuffer3i: {
            ALint values[3] = {};
            alGetBuffer3i(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]),
                          &values[0], &values[1], &values[2]);
            for (size_t i = 0; i < 3; i++)
                if (!WriteGuest(w[i + 2], &values[i], sizeof(values[i])))
                    return 0;
            break;
        }
        case LC32_OPENAL_OP_alGetBufferiv: {
            ALint value = 0;
            alGetBufferiv(static_cast<ALuint>(w[0]),
                          static_cast<ALenum>(w[1]), &value);
            if (!WriteGuest(w[2], &value, sizeof(value))) return 0;
            break;
        }
        case LC32_OPENAL_OP_alDopplerFactor:
            alDopplerFactor(WordToFloat(w[0]));
            break;
        case LC32_OPENAL_OP_alDopplerVelocity:
            alDopplerVelocity(WordToFloat(w[0]));
            break;
        case LC32_OPENAL_OP_alSpeedOfSound:
            alSpeedOfSound(WordToFloat(w[0]));
            break;
        case LC32_OPENAL_OP_alDistanceModel:
            alDistanceModel(static_cast<ALenum>(w[0]));
            break;

        case LC32_OPENAL_OP_alcCreateContext: {
            EnsureOpenALInterruptionObserverInstalled();
            ALCdevice *device = DeviceForToken(w[0], &valid);
            if (!valid || device == nullptr) {
                w[0] = 0;
                break;
            }
            std::vector<ALCint> attributes;
            if (!ReadContextAttributes(w[1], &attributes)) {
                w[0] = 0;
                break;
            }
            std::lock_guard<std::mutex> ctxLock(gContextMutex);
            ALCcontext *context = alcCreateContext(
                device, attributes.empty() ? nullptr : attributes.data());
            w[0] = RegisterHandle(context, HandleKind::Context);
            if (context != nullptr && w[0] == 0) alcDestroyContext(context);
            if (w[0]) {
                gActiveContextTokens.push_back(w[0]);
            }
            if(w[0] && UseSilentSimulatorContext()) {
                std::lock_guard<std::mutex> lock(gSilentMutex);
                gSilentContexts[w[0]].device = device;
                gSilentDevices.try_emplace(device);
            }
            break;
        }
        case LC32_OPENAL_OP_alcMakeContextCurrent: {
            const uint32_t token = w[0];
            std::lock_guard<std::mutex> ctxLock(gContextMutex);
            ALCcontext *context = ContextForToken(token, &valid);
            if (UseSilentSimulatorContext()) {
                // Simulator RemoteIO can synchronously time out and abort while
                // making Apple's OpenAL context current from LiveContainer.
                // AL operations use our clocked silent renderer instead.
                // Native ALC still owns the device/context handle lifecycle.
                if (valid) gSilentCurrentContextToken.store(token);
                w[0] = valid ? ALC_TRUE : ALC_FALSE;
            } else {
                w[0] = valid ? alcMakeContextCurrent(context) : ALC_FALSE;
            }
            break;
        }
        case LC32_OPENAL_OP_alcProcessContext: {
            std::lock_guard<std::mutex> ctxLock(gContextMutex);
            ALCcontext *context = ContextForToken(w[0], &valid);
            if(UseSilentSimulatorContext() && valid && context)
                SuspendSilentContext(w[0], false);
            if (!UseSilentSimulatorContext() && valid && context != nullptr)
                alcProcessContext(context);
            break;
        }
        case LC32_OPENAL_OP_alcSuspendContext: {
            std::lock_guard<std::mutex> ctxLock(gContextMutex);
            ALCcontext *context = ContextForToken(w[0], &valid);
            if(UseSilentSimulatorContext() && valid && context)
                SuspendSilentContext(w[0], true);
            if (!UseSilentSimulatorContext() && valid && context != nullptr)
                alcSuspendContext(context);
            break;
        }
        case LC32_OPENAL_OP_alcDestroyContext: {
            const uint32_t token = w[0];
            std::lock_guard<std::mutex> ctxLock(gContextMutex);
            ALCcontext *context = ContextForToken(token, &valid);
            if (valid && context != nullptr) {
                RemoveNotificationsForContext(token);
                gActiveContextTokens.erase(
                    std::remove(gActiveContextTokens.begin(),
                                gActiveContextTokens.end(), token),
                    gActiveContextTokens.end());
                if(UseSilentSimulatorContext()) {
                    std::lock_guard<std::mutex> lock(gSilentMutex);
                    gSilentContexts.erase(token);
                } else if (alcGetCurrentContext() == context) {
                    alcMakeContextCurrent(nullptr);
                }
                alcDestroyContext(context);
                ForgetHandle(token, HandleKind::Context);
                if (UseSilentSimulatorContext()) {
                    uint32_t expected = token;
                    gSilentCurrentContextToken.compare_exchange_strong(
                        expected, 0);
                }
            }
            break;
        }
        case LC32_OPENAL_OP_alcGetCurrentContext:
            if (UseSilentSimulatorContext()) {
                const uint32_t token = gSilentCurrentContextToken.load();
                ALCcontext *context = ContextForToken(token, &valid);
                if (token != 0 && (!valid || context == nullptr)) {
                    uint32_t expected = token;
                    gSilentCurrentContextToken.compare_exchange_strong(
                        expected, 0);
                    w[0] = 0;
                } else {
                    w[0] = token;
                }
            } else {
                w[0] = RegisterHandle(alcGetCurrentContext(),
                                      HandleKind::Context);
            }
            break;
        case LC32_OPENAL_OP_alcGetContextsDevice: {
            ALCcontext *context = ContextForToken(w[0], &valid);
            w[0] = valid && context != nullptr
                ? RegisterHandle(alcGetContextsDevice(context),
                                 HandleKind::Device)
                : 0;
            break;
        }
        case LC32_OPENAL_OP_alcOpenDevice: {
            std::string name;
            const bool hasName = w[0] != 0;
            if (!ReadGuestCString(w[0], &name, true)) {
                w[0] = 0;
                break;
            }
            ALCdevice *device = alcOpenDevice(hasName ? name.c_str() : nullptr);
            w[0] = RegisterHandle(device, HandleKind::Device);
            if (device != nullptr && w[0] == 0) alcCloseDevice(device);
            break;
        }
        case LC32_OPENAL_OP_alcCloseDevice: {
            const uint32_t token = w[0];
            ALCdevice *device = DeviceForToken(token, &valid);
            if(UseSilentSimulatorContext()) {
                std::lock_guard<std::mutex> lock(gSilentMutex);
                for(const auto &entry : gSilentContexts) {
                    if(entry.second.device == device) {
                        w[0] = ALC_FALSE;
                        return WriteGuest(guestPacket, &packet, sizeof(packet)) ? 1u : 0u;
                    }
                }
            }
            const ALCboolean result = valid && device != nullptr
                ? alcCloseDevice(device) : ALC_FALSE;
            if (result == ALC_TRUE) {
                if(UseSilentSimulatorContext()) {
                    std::lock_guard<std::mutex> lock(gSilentMutex);
                    gSilentDevices.erase(device);
                }
                ForgetHandle(token, HandleKind::Device);
            }
            w[0] = result;
            break;
        }
        case LC32_OPENAL_OP_alcGetError: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            w[0] = valid ? static_cast<uint32_t>(alcGetError(device))
                         : ALC_INVALID_DEVICE;
            break;
        }
        case LC32_OPENAL_OP_alcIsExtensionPresent: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            std::string name;
            w[0] = valid && ReadGuestCString(w[1], &name)
                ? alcIsExtensionPresent(device, name.c_str()) : ALC_FALSE;
            break;
        }
        case LC32_OPENAL_OP_alcGetProcAddress: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            std::string name;
            w[0] = valid && ReadGuestCString(w[1], &name) &&
                   alcGetProcAddress(device, name.c_str()) != nullptr;
            break;
        }
        case LC32_OPENAL_OP_alcGetEnumValue: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            std::string name;
            w[0] = valid && ReadGuestCString(w[1], &name)
                ? static_cast<uint32_t>(alcGetEnumValue(device, name.c_str()))
                : 0;
            break;
        }
        case LC32_OPENAL_OP_alcGetString: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            if (!valid) {
                w[0] = 0;
                break;
            }
            const ALCenum parameter = static_cast<ALCenum>(w[1]);
            const char *string = alcGetString(device, parameter);
            CopyStringResult(&packet, string,
                IsALCStringList(parameter, device == nullptr),
                LC32_OPENAL_ALC_GET_STRING_DESTINATION_WORD,
                LC32_OPENAL_ALC_GET_STRING_CAPACITY_WORD);
            break;
        }
        case LC32_OPENAL_OP_alcGetIntegerv: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            const ALCsizei count = static_cast<ALCsizei>(w[2]);
            size_t ignored = 0;
            if (!valid || !TransferSize<ALCint>(count, &ignored)) return 0;
            std::vector<ALCint> values(static_cast<size_t>(count));
            alcGetIntegerv(device, static_cast<ALCenum>(w[1]),
                           count, values.data());
            if (!WriteGuestArray(w[3], values)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alcCaptureOpenDevice: {
            if (!HasMicrophoneUsageDescription()) {
                w[0] = 0;
                break;
            }
            std::string name;
            const bool hasName = w[0] != 0;
            if (!ReadGuestCString(w[0], &name, true)) {
                w[0] = 0;
                break;
            }
            const ALenum format = static_cast<ALenum>(w[2]);
            ALCdevice *device = alcCaptureOpenDevice(
                hasName ? name.c_str() : nullptr,
                static_cast<ALCuint>(w[1]), format,
                static_cast<ALCsizei>(w[3]));
            w[0] = RegisterHandle(device, HandleKind::Device, format);
            if (device != nullptr && w[0] == 0)
                alcCaptureCloseDevice(device);
            break;
        }
        case LC32_OPENAL_OP_alcCaptureCloseDevice: {
            const uint32_t token = w[0];
            ALCdevice *device = DeviceForToken(token, &valid);
            const ALCboolean result = valid && device != nullptr
                ? alcCaptureCloseDevice(device) : ALC_FALSE;
            if (result == ALC_TRUE) ForgetHandle(token, HandleKind::Device);
            w[0] = result;
            break;
        }
        case LC32_OPENAL_OP_alcCaptureStart: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            if (valid && device != nullptr) alcCaptureStart(device);
            break;
        }
        case LC32_OPENAL_OP_alcCaptureStop: {
            ALCdevice *device = DeviceForToken(w[0], &valid);
            if (valid && device != nullptr) alcCaptureStop(device);
            break;
        }
        case LC32_OPENAL_OP_alcCaptureSamples: {
            ALenum format = AL_NONE;
            ALCdevice *device = DeviceForToken(w[0], &valid, &format);
            const ALCsizei samples = static_cast<ALCsizei>(w[2]);
            const size_t bytesPerSample = BytesPerCaptureSample(format);
            if (!valid || device == nullptr || samples < 0 ||
                bytesPerSample == 0 ||
                static_cast<uint64_t>(samples) >
                    kMaxGuestTransfer / bytesPerSample) {
                return 0;
            }
            std::vector<uint8_t> bytes(
                static_cast<size_t>(samples) * bytesPerSample);
            alcCaptureSamples(device, bytes.data(), samples);
            if (!WriteGuestArray(w[1], bytes)) return 0;
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXMixerOutputRate: {
            const uint64_t bits = static_cast<uint64_t>(w[0]) |
                (static_cast<uint64_t>(w[1]) << 32);
            double rate = 0.0;
            std::memcpy(&rate, &bits, sizeof(rate));
            if (std::isfinite(rate) && rate > 0.0) {
                gFallbackMixerOutputRate.store(rate, std::memory_order_release);
            }
            if (!UseSilentSimulatorContext()) {
                using SetRateProc = ALvoid (*)(const ALdouble);
                auto proc = reinterpret_cast<SetRateProc>(
                    alcGetProcAddress(nullptr, "alcMacOSXMixerOutputRate"));
                if (!proc) {
                    proc = reinterpret_cast<SetRateProc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXMixerOutputRate"));
                }
                if (proc) proc(rate);
            }
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXGetMixerOutputRate: {
            double rate = gFallbackMixerOutputRate.load(std::memory_order_acquire);
            if (!UseSilentSimulatorContext()) {
                using GetRateProc = ALdouble (*)();
                auto proc = reinterpret_cast<GetRateProc>(
                    alcGetProcAddress(nullptr, "alcMacOSXGetMixerOutputRate"));
                if (!proc) {
                    proc = reinterpret_cast<GetRateProc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXGetMixerOutputRate"));
                }
                if (proc) {
                    const double hostRate = proc();
                    if (std::isfinite(hostRate) && hostRate > 0.0) {
                        rate = hostRate;
                    }
                }
            }
            uint64_t bits = 0;
            std::memcpy(&bits, &rate, sizeof(bits));
            w[0] = static_cast<uint32_t>(bits & 0xffffffffu);
            w[1] = static_cast<uint32_t>(bits >> 32);
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXRenderingQuality: {
            const ALint value = static_cast<ALint>(w[0]);
            gFallbackRenderingQuality.store(value, std::memory_order_release);
            if (!UseSilentSimulatorContext()) {
                using Proc = ALvoid (*)(ALint);
                auto proc = reinterpret_cast<Proc>(
                    alcGetProcAddress(nullptr, "alcMacOSXRenderingQuality"));
                if (!proc) {
                    proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXRenderingQuality"));
                }
                if (proc) proc(value);
            }
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXGetRenderingQuality: {
            ALint value = gFallbackRenderingQuality.load(std::memory_order_acquire);
            if (!UseSilentSimulatorContext()) {
                using Proc = ALint (*)();
                auto proc = reinterpret_cast<Proc>(
                    alcGetProcAddress(nullptr, "alcMacOSXGetRenderingQuality"));
                if (!proc) {
                    proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXGetRenderingQuality"));
                }
                if (proc) value = proc();
            }
            w[0] = static_cast<uint32_t>(value);
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXMixerMaxiumumBusses: {
            const ALint value = static_cast<ALint>(w[0]);
            gFallbackMaxiumumBusses.store(value, std::memory_order_release);
            if (!UseSilentSimulatorContext()) {
                using Proc = ALvoid (*)(const ALint);
                auto proc = reinterpret_cast<Proc>(
                    alcGetProcAddress(nullptr, "alcMacOSXMixerMaxiumumBusses"));
                if (!proc) {
                    proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXMixerMaxiumumBusses"));
                }
                if (proc) proc(value);
            }
            break;
        }
        case LC32_OPENAL_OP_alcMacOSXGetMixerMaxiumumBusses: {
            ALint value = gFallbackMaxiumumBusses.load(std::memory_order_acquire);
            if (!UseSilentSimulatorContext()) {
                using Proc = ALint (*)();
                auto proc = reinterpret_cast<Proc>(
                    alcGetProcAddress(nullptr, "alcMacOSXGetMixerMaxiumumBusses"));
                if (!proc) {
                    proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcMacOSXGetMixerMaxiumumBusses"));
                }
                if (proc) value = proc();
            }
            w[0] = static_cast<uint32_t>(value);
            break;
        }
        case LC32_OPENAL_OP_alcASASetSource:
        case LC32_OPENAL_OP_alcASASetListener: {
            const bool isSource = (opcode == LC32_OPENAL_OP_alcASASetSource);
            const ALuint prop = w[0];
            const ALuint source = isSource ? w[1] : 0u;
            const uint32_t dataAddr = isSource ? w[2] : w[1];
            const ALuint dataSize = isSource ? w[3] : w[2];
            if (dataSize > kMaxGuestTransfer || (dataSize && !dataAddr)) {
                w[0] = AL_INVALID_VALUE;
                break;
            }
            std::vector<uint8_t> bytes(dataSize);
            if (dataSize && !ReadGuest(dataAddr, bytes.data(), dataSize)) {
                w[0] = AL_INVALID_VALUE;
                break;
            }
            {
                std::lock_guard<std::mutex> lock(gASAMutex);
                if (isSource) {
                    const uint64_t key =
                        (static_cast<uint64_t>(source) << 32) | prop;
                    gASASourceProperties[key] = bytes;
                } else {
                    gASAListenerProperties[prop] = bytes;
                }
            }
            ALenum err = AL_NO_ERROR;
            if (!UseSilentSimulatorContext()) {
                if (isSource) {
                    using Proc = ALenum (*)(ALuint, ALuint, ALvoid *, ALuint);
                    auto proc = reinterpret_cast<Proc>(
                        alcGetProcAddress(nullptr, "alcASASetSource"));
                    if (!proc) proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcASASetSource"));
                    if (proc) err = proc(prop, source,
                        dataSize ? bytes.data() : nullptr, dataSize);
                } else {
                    using Proc = ALenum (*)(ALuint, ALvoid *, ALuint);
                    auto proc = reinterpret_cast<Proc>(
                        alcGetProcAddress(nullptr, "alcASASetListener"));
                    if (!proc) proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcASASetListener"));
                    if (proc) err = proc(prop,
                        dataSize ? bytes.data() : nullptr, dataSize);
                }
            }
            w[0] = static_cast<uint32_t>(err);
            break;
        }
        case LC32_OPENAL_OP_alcASAGetSource:
        case LC32_OPENAL_OP_alcASAGetListener: {
            const bool isSource = (opcode == LC32_OPENAL_OP_alcASAGetSource);
            const ALuint prop = w[0];
            const ALuint source = isSource ? w[1] : 0u;
            const uint32_t dataAddr = isSource ? w[2] : w[1];
            const uint32_t sizeAddr = isSource ? w[3] : w[2];
            if (!sizeAddr) {
                w[0] = AL_INVALID_VALUE;
                break;
            }
            ALuint dataSize = 0;
            if (!ReadGuest(sizeAddr, &dataSize, sizeof(dataSize)) ||
                dataSize > kMaxGuestTransfer) {
                w[0] = AL_INVALID_VALUE;
                break;
            }
            std::vector<uint8_t> bytes(dataSize);
            bool handledByHost = false;
            ALenum err = AL_NO_ERROR;
            if (!UseSilentSimulatorContext()) {
                if (isSource) {
                    using Proc = ALenum (*)(ALuint, ALuint, ALvoid *, ALuint *);
                    auto proc = reinterpret_cast<Proc>(
                        alcGetProcAddress(nullptr, "alcASAGetSource"));
                    if (!proc) proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcASAGetSource"));
                    if (proc) {
                        err = proc(prop, source,
                            (dataSize && dataAddr) ? bytes.data() : nullptr,
                            &dataSize);
                        handledByHost = true;
                    }
                } else {
                    using Proc = ALenum (*)(ALuint, ALvoid *, ALuint *);
                    auto proc = reinterpret_cast<Proc>(
                        alcGetProcAddress(nullptr, "alcASAGetListener"));
                    if (!proc) proc = reinterpret_cast<Proc>(
                        dlsym(RTLD_DEFAULT, "alcASAGetListener"));
                    if (proc) {
                        err = proc(prop,
                            (dataSize && dataAddr) ? bytes.data() : nullptr,
                            &dataSize);
                        handledByHost = true;
                    }
                }
            }
            if (!handledByHost) {
                std::lock_guard<std::mutex> lock(gASAMutex);
                std::vector<uint8_t> *stored = nullptr;
                if (isSource) {
                    const uint64_t key =
                        (static_cast<uint64_t>(source) << 32) | prop;
                    auto it = gASASourceProperties.find(key);
                    if (it != gASASourceProperties.end()) stored = &it->second;
                } else {
                    auto it = gASAListenerProperties.find(prop);
                    if (it != gASAListenerProperties.end()) stored = &it->second;
                }
                if (stored) {
                    const ALuint copyLen = std::min<ALuint>(
                        dataSize, static_cast<ALuint>(stored->size()));
                    if (copyLen) {
                        std::memcpy(bytes.data(), stored->data(), copyLen);
                    }
                    dataSize = static_cast<ALuint>(stored->size());
                } else {
                    if (dataSize) std::memset(bytes.data(), 0, dataSize);
                }
            }
            (void)WriteGuest(sizeAddr, &dataSize, sizeof(dataSize));
            if (err == AL_NO_ERROR && dataAddr && dataSize &&
                dataSize <= bytes.size()) {
                (void)WriteGuest(dataAddr, bytes.data(), dataSize);
            }
            w[0] = static_cast<uint32_t>(err);
            break;
        }
        case LC32_OPENAL_OP_alSourceAddNotification: {
            const ALuint sid = w[0];
            const ALuint notificationID = w[1];
            const uint32_t guestProc = w[2];
            const uint32_t guestUserData = w[3];
            if (!guestProc) {
                w[0] = AL_INVALID_VALUE;
                break;
            }
            const uint32_t ctxToken = gSilentCurrentContextToken.load();
            ALint initState = AL_INITIAL;
            ALint initProcessed = 0;
            if (UseSilentSimulatorContext()) {
                std::lock_guard<std::mutex> lock(gSilentMutex);
                auto cit = gSilentContexts.find(ctxToken);
                if (cit != gSilentContexts.end()) {
                    auto sit = cit->second.sources.find(sid);
                    if (sit != cit->second.sources.end()) {
                        initState = sit->second.state;
                        initProcessed = sit->second.looping()
                            ? 0 : static_cast<ALint>(sit->second.cursor);
                    }
                }
            } else if (alcGetCurrentContext() != nullptr) {
                alGetSourcei(sid, AL_SOURCE_STATE, &initState);
                alGetSourcei(sid, AL_BUFFERS_PROCESSED, &initProcessed);
            }
            {
                std::lock_guard<std::mutex> lock(gNotificationMutex);
                gNotificationSubs.push_back({ctxToken, sid, notificationID,
                    guestProc, guestUserData, initState, initProcessed});
                EnsureNotificationThreadStartedLocked();
            }
            gNotificationCV.notify_one();
            w[0] = AL_NO_ERROR;
            break;
        }
        case LC32_OPENAL_OP_alSourceRemoveNotification: {
            const ALuint sid = w[0];
            const ALuint notificationID = w[1];
            const uint32_t guestProc = w[2];
            const uint32_t guestUserData = w[3];
            const uint32_t ctxToken = gSilentCurrentContextToken.load();
            std::lock_guard<std::mutex> lock(gNotificationMutex);
            gNotificationSubs.erase(
                std::remove_if(gNotificationSubs.begin(),
                    gNotificationSubs.end(),
                    [ctxToken, sid, notificationID, guestProc, guestUserData](
                        const SourceNotificationSub &s) {
                        return s.contextToken == ctxToken && s.sid == sid &&
                               s.notificationID == notificationID &&
                               s.guestProc == guestProc &&
                               s.guestUserData == guestUserData;
                    }),
                gNotificationSubs.end());
            break;
        }
        default:
            return 0;
    }

    return WriteGuest(guestPacket, &packet, sizeof(packet)) ? 1u : 0u;
}

#pragma clang diagnostic pop
