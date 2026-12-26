#import <AudioToolbox/AudioToolbox.h>
#import <LC32/LC32.h>

#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function"
#pragma clang diagnostic ignored "-Wsign-compare"
#pragma clang diagnostic ignored "-Wconversion"
#pragma clang diagnostic ignored "-Wshadow"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wpedantic"
#pragma clang diagnostic ignored "-Wdouble-promotion"
#pragma clang diagnostic ignored "-Wcast-align"
#define TSF_STATIC
#define TSF_IMPLEMENTATION
#include "ThirdParty/tsf.h"
#define TML_STATIC
#define TML_IMPLEMENTATION
#include "ThirdParty/tml.h"
#pragma clang diagnostic pop

#import "LC32AudioToolboxBridge.h"

#ifndef LC32_TRACE_AUDIO_OUTPUT
#define LC32_TRACE_AUDIO_OUTPUT 0
#endif

#if LC32_TRACE_AUDIO_OUTPUT
#include <stdio.h>
#endif

static pthread_once_t LC32AudioToolboxDispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32AudioToolboxDispatcherAddress;

static void LC32AudioToolboxResolveDispatcher(void) {
    LC32AudioToolboxDispatcherAddress =
        LC32Dlsym("LC32_AudioToolbox_Dispatch", YES);
}

static uint32_t LC32AudioToolboxDispatch(LC32AudioToolboxOpcode opcode,
                                         const uint64_t *slots,
                                         uint32_t slotCount) {
    if(slotCount > LC32AudioToolboxMaxSlots) return (uint32_t)kAudio_ParamError;
    pthread_once(&LC32AudioToolboxDispatcherOnce,
        LC32AudioToolboxResolveDispatcher);
    if(!LC32AudioToolboxDispatcherAddress) return (uint32_t)kAudio_ParamError;

    LC32AudioToolboxCall call = {
        .version = LC32AudioToolboxABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32AudioToolboxDispatcherAddress,
        (uint32_t)opcode, (uint32_t)(uintptr_t)&call);
}

#define LC32_AUDIO_CALL(opcode, ...) \
    LC32AudioToolboxDispatch((opcode), (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / sizeof(uint64_t)))
#define LC32_AUDIO_U32(value) ((uint64_t)(uint32_t)(value))

typedef struct LC32GuestAudioQueueBuffer {
    uint32_t audioDataBytesCapacity;
    uint32_t audioData;
    uint32_t audioDataByteSize;
    uint32_t userData;
    uint32_t packetDescriptionCapacity;
    uint32_t packetDescriptions;
    uint32_t packetDescriptionCount;
} LC32GuestAudioQueueBuffer;

typedef struct LC32GuestAudioQueueInputCallbackStorage {
    AudioTimeStamp timeStamp;
    uint32_t packetCount;
    uint32_t packetDescriptions;
} LC32GuestAudioQueueInputCallbackStorage;

typedef struct LC32GuestAudioQueueAllocation {
    struct LC32GuestAudioQueueAllocation *next;
    AudioQueueRef queue;
    LC32GuestAudioQueueInputCallbackStorage callbackStorage;
    LC32GuestAudioQueueBuffer buffer;
} LC32GuestAudioQueueAllocation;

typedef struct LC32GuestAudioQueueLifecycle {
    struct LC32GuestAudioQueueLifecycle *next;
    AudioQueueRef queue;
    pthread_mutex_t mutex;
    uint32_t users;
    BOOL disposing;
    BOOL removed;
} LC32GuestAudioQueueLifecycle;

_Static_assert(sizeof(LC32GuestAudioQueueBuffer) == 28,
    "ARM32 AudioQueueBuffer layout changed");
_Static_assert(sizeof(AudioTimeStamp) == 64,
    "ARM32 AudioTimeStamp layout changed");
_Static_assert(offsetof(LC32GuestAudioQueueInputCallbackStorage,
    packetCount) == 64, "AudioQueue callback scratch layout changed");

static pthread_mutex_t LC32AudioQueueAllocationsMutex =
    PTHREAD_MUTEX_INITIALIZER;
static LC32GuestAudioQueueAllocation *LC32AudioQueueAllocations;
static pthread_mutex_t LC32AudioQueueLifecyclesMutex =
    PTHREAD_MUTEX_INITIALIZER;
static LC32GuestAudioQueueLifecycle *LC32AudioQueueLifecycles;
enum {
    LC32AudioQueueMaximumAllocationBytes = 256u * 1024u * 1024u,
};

static size_t LC32AudioQueueAlign8(size_t value) {
    return (value + 7u) & ~(size_t)7u;
}

static LC32GuestAudioQueueLifecycle *LC32AudioQueueCreateLifecycle(
        AudioQueueRef queue) {
    LC32GuestAudioQueueLifecycle *lifecycle =
        calloc(1, sizeof(*lifecycle));
    if(!lifecycle) return NULL;
    lifecycle->queue = queue;
    if(pthread_mutex_init(&lifecycle->mutex, NULL)) {
        free(lifecycle);
        return NULL;
    }

    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    for(LC32GuestAudioQueueLifecycle *candidate =
            LC32AudioQueueLifecycles; candidate;
            candidate = candidate->next) {
        if(candidate->queue == queue && !candidate->removed) {
            pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
            pthread_mutex_destroy(&lifecycle->mutex);
            free(lifecycle);
            return NULL;
        }
    }
    lifecycle->next = LC32AudioQueueLifecycles;
    LC32AudioQueueLifecycles = lifecycle;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    return lifecycle;
}

static void LC32AudioQueueReleaseLifecycleReference(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    BOOL destroy = NO;
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    if(lifecycle->users) --lifecycle->users;
    destroy = lifecycle->removed && lifecycle->users == 0;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    if(destroy) {
        pthread_mutex_destroy(&lifecycle->mutex);
        free(lifecycle);
    }
}

static LC32GuestAudioQueueLifecycle *LC32AudioQueueAcquireLifecycle(
        AudioQueueRef queue) {
    LC32GuestAudioQueueLifecycle *lifecycle = NULL;
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    for(LC32GuestAudioQueueLifecycle *candidate =
            LC32AudioQueueLifecycles; candidate;
            candidate = candidate->next) {
        if(candidate->queue == queue && !candidate->removed) {
            lifecycle = candidate;
            ++lifecycle->users;
            break;
        }
    }
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
    if(!lifecycle) return NULL;

    pthread_mutex_lock(&lifecycle->mutex);
    if(lifecycle->removed || lifecycle->disposing) {
        pthread_mutex_unlock(&lifecycle->mutex);
        LC32AudioQueueReleaseLifecycleReference(lifecycle);
        return NULL;
    }
    return lifecycle;
}

static void LC32AudioQueueReleaseLifecycle(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    pthread_mutex_unlock(&lifecycle->mutex);
    LC32AudioQueueReleaseLifecycleReference(lifecycle);
}

static void LC32AudioQueueRemoveLifecycleLocked(
        LC32GuestAudioQueueLifecycle *lifecycle) {
    pthread_mutex_lock(&LC32AudioQueueLifecyclesMutex);
    LC32GuestAudioQueueLifecycle **cursor = &LC32AudioQueueLifecycles;
    while(*cursor && *cursor != lifecycle) cursor = &(*cursor)->next;
    if(*cursor == lifecycle) *cursor = lifecycle->next;
    lifecycle->removed = YES;
    pthread_mutex_unlock(&LC32AudioQueueLifecyclesMutex);
}

static void LC32AudioQueueTrackAllocation(
        LC32GuestAudioQueueAllocation *allocation) {
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    allocation->next = LC32AudioQueueAllocations;
    LC32AudioQueueAllocations = allocation;
    pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
}

static void LC32AudioQueueReleaseAllocations(AudioQueueRef queue) {
    LC32GuestAudioQueueAllocation *released = NULL;
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    LC32GuestAudioQueueAllocation **cursor = &LC32AudioQueueAllocations;
    while(*cursor) {
        LC32GuestAudioQueueAllocation *allocation = *cursor;
        if(allocation->queue != queue) {
            cursor = &allocation->next;
            continue;
        }
        *cursor = allocation->next;
        allocation->next = released;
        released = allocation;
    }
    pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
    while(released) {
        LC32GuestAudioQueueAllocation *next = released->next;
        free(released);
        released = next;
    }
}

/* Invoked by the host only after a dispose requested from inside a queue
 * callback has drained all callbacks/users and detached the native mirrors.
 * Keeping this in the guest preserves malloc ownership without leaking every
 * buffer allocated by a queue which disposes itself from its callback. */
static void LC32AudioQueueReleaseDeferredAllocations(AudioQueueRef queue) {
    LC32AudioQueueReleaseAllocations(queue);
}

static void LC32AudioQueueCallbackScope(AudioQueueRef queue, BOOL entering) {
    if(!queue) return;
    (void)LC32_AUDIO_CALL(entering
        ? LC32AudioToolboxOpAudioQueueCallbackEnter
        : LC32AudioToolboxOpAudioQueueCallbackLeave,
        LC32_AUDIO_U32((uintptr_t)queue));
}

static void LC32AudioQueueInvokeInputCallback(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueueBufferRef buffer,
        LC32GuestAudioQueueInputCallbackStorage *storage) {
    if(!callbackAddress || !storage) return;
    AudioQueueInputCallback callback =
        (AudioQueueInputCallback)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, buffer, &storage->timeStamp,
            storage->packetCount,
            (const AudioStreamPacketDescription *)(uintptr_t)
                storage->packetDescriptions);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

static void LC32AudioQueueInvokeOutputCallback(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueueBufferRef buffer) {
    if(!callbackAddress) return;
    AudioQueueOutputCallback callback =
        (AudioQueueOutputCallback)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, buffer);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

static void LC32AudioQueueInvokePropertyListener(
        uint32_t callbackAddress, void *userData, AudioQueueRef queue,
        AudioQueuePropertyID property) {
    if(!callbackAddress) return;
    AudioQueuePropertyListenerProc callback =
        (AudioQueuePropertyListenerProc)(uintptr_t)callbackAddress;
    LC32AudioQueueCallbackScope(queue, YES);
    @try {
        callback(userData, queue, property);
    } @finally {
        LC32AudioQueueCallbackScope(queue, NO);
    }
}

/*
 * The old FMOD output bundled by several 32-bit games configures a RemoteIO
 * AudioUnit directly. A host AudioUnit cannot be exposed as a raw pointer to
 * the guest, and its realtime callback cannot consume guest AudioBufferList
 * pointers. Keep a small guest-owned unit which invokes the guest callback.
 * A private host AudioQueue sink consumes the rendered PCM without ever
 * calling emulated code from its realtime thread; if the host route is not
 * available, the same pump falls back to its original silent timing mode.
 * Besides producing audio, the callback is how old FMOD wakes its mixer thread
 * after consuming its ring buffer.
 */
typedef struct {
    AURenderCallback proc;
    void *userData;
} LC32SilentAudioRenderNotify;

typedef struct {
    AudioUnitPropertyID property;
    AudioUnitPropertyListenerProc proc;
    void *userData;
} LC32AudioPropertyListener;

typedef enum {
    LC32SilentAudioUnitKindRemoteIO = 1,
    LC32SilentAudioUnitKindSpatialMixer = 2,
    LC32SilentAudioUnitKindAUConverter = 3,
    LC32SilentAudioUnitKindMultiChannelMixer = 4,
    LC32SilentAudioUnitKindMusicDevice = 5,
} LC32SilentAudioUnitKind;

typedef struct {
    AudioUnitParameterID id;
    AudioUnitScope scope;
    AudioUnitElement element;
    AudioUnitParameterValue value;
} LC32SilentAudioParamEntry;

enum {
    LC32SilentAudioMaximumMixerBuses = 128,
    LC32SilentAudioMixerParameterCount = 12,
    LC32SilentAudioMaxActiveNotes = 64,
    LC32AUSamplerPropertyLoadInstrument = 4102,
    LC32MusicDevicePropertySoundBankURL = 1100,
};

typedef struct {
    NoteInstanceID noteID;
    int channel;
    int key;
    BOOL active;
} LC32ActiveNoteEntry;

typedef struct {
    CFURLRef fileURL;
    UInt8 instrumentType;
    UInt8 bankMSB;
    UInt8 bankLSB;
    UInt8 presetID;
} LC32AUSamplerInstrumentData;

typedef struct LC32SilentAudioUnit {
    uint32_t magic;
    uint32_t referenceCount;
    AudioComponent component;
    LC32SilentAudioUnitKind kind;
    BOOL isEffectOrPitch;
    AudioStreamBasicDescription format;
    AudioStreamBasicDescription inputFormat;
    AudioStreamBasicDescription mixerInputFormats[
        LC32SilentAudioMaximumMixerBuses];
    AURenderCallbackStruct mixerRenderCallbacks[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerParameters[
        LC32SilentAudioMaximumMixerBuses]
        [LC32SilentAudioMixerParameterCount];
    AudioUnitParameterValue mixerLinearGains[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerPan[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerEnable[
        LC32SilentAudioMaximumMixerBuses];
    struct LC32SilentAudioUnit *mixerConnectedSources[
        LC32SilentAudioMaximumMixerBuses];
    UInt32 mixerConnectedSourceOutputs[
        LC32SilentAudioMaximumMixerBuses];
    UInt32 mixerInputBusCount;
    struct LC32SilentAudioUnit *connectedMixer;
    AudioUnitParameterValue outputVolume;
    AudioUnitParameterValue outputEnable;
    AURenderCallbackStruct renderCallback;
    AURenderCallbackStruct inputCallback;
    UInt32 ioEnableInput;
    UInt32 ioEnableOutput;
    UInt32 shouldAllocateBufferInput;
    UInt32 shouldAllocateBufferOutput;
    Float64 sampleRate;
    LC32SilentAudioParamEntry *extraParams;
    size_t extraParamCount;
    LC32SilentAudioRenderNotify *renderNotifies;
    size_t renderNotifyCount;
    LC32AudioPropertyListener *propertyListeners;
    size_t propertyListenerCount;
    tsf *soundFont;
    LC32ActiveNoteEntry activeNotes[LC32SilentAudioMaxActiveNotes];
    pthread_mutex_t mutex;
    pthread_t renderThread;
    uint32_t stopRequested;
    uint32_t started;
    uint32_t hostOutputToken;
    uint32_t hostOutputHealthy;
    uint32_t renderFrames;
    UInt32 maxFramesPerSlice;
    BOOL initialized;
    BOOL renderThreadJoinable;
    BOOL joiningRenderThread;
    BOOL disposed;
} LC32SilentAudioUnit;

typedef struct {
    LC32SilentAudioUnit *unit;
    AudioStreamBasicDescription format;
    AURenderCallbackStruct callback;
    AudioBufferList *bufferList;
    uint8_t *audioData;
    size_t audioBufferStride;
    UInt32 numberBuffers;
    UInt32 numberFrames;
    LC32SilentAudioRenderNotify *renderNotifySnapshot;
    size_t renderNotifySnapshotCapacity;
    LC32SilentAudioUnit *sourceMixer;
    AURenderCallbackStruct mixerCallbackSnapshot[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerLinearGainSnapshot[
        LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue mixerEnableSnapshot[
        LC32SilentAudioMaximumMixerBuses];
    UInt32 mixerInputBusCount;
    AudioBufferList mixerInputBufferList;
    uint8_t *mixerInputData;
    size_t mixerInputDataBytes;
    struct timespec interval;
} LC32SilentAudioPump;

enum {
    LC32SilentAudioUnitMagic = 0x4c415531, /* "LAU1" */
    LC32SilentAudioDefaultFrames = 512,
    LC32SilentAudioMaximumFrames = 4096,
    LC32SilentAudioMaximumChannels = 32,
    LC32SilentAudioMaximumBufferBytes = 16u * 1024u * 1024u,
};

static uint8_t LC32SilentRemoteIOComponent;
static uint8_t LC32SilentVoiceProcessingIOComponent;
static uint8_t LC32SilentGenericOutputComponent;
static uint8_t LC32SilentSpatialMixerComponent;
static uint8_t LC32SilentAUConverterComponent;
static uint8_t LC32SilentVarispeedComponent;
static uint8_t LC32SilentNewTimePitchComponent;
static uint8_t LC32SilentReverb2Component;
static uint8_t LC32SilentAUiPodEQComponent;
static uint8_t LC32SilentDynamicsProcessorComponent;
static uint8_t LC32SilentLowPassFilterComponent;
static uint8_t LC32SilentHighPassFilterComponent;
static uint8_t LC32SilentMultiChannelMixerComponent;
static uint8_t LC32SilentSamplerComponent;
static uint8_t LC32SilentMIDISynthComponent;
static uint32_t LC32PreferredIOBufferDurationBits;

#ifndef kAudioUnitType_MusicDevice
#define kAudioUnitType_MusicDevice 'aumu'
#endif
#ifndef kAudioUnitSubType_Sampler
#define kAudioUnitSubType_Sampler 'samp'
#endif
#ifndef kAudioUnitSubType_MIDISynth
#define kAudioUnitSubType_MIDISynth 'msyn'
#endif

typedef struct {
    AudioComponent component;
    OSType type;
    OSType subtype;
    OSType manufacturer;
    const char *name;
    UInt32 version;
} LC32SilentComponentInfo;

static const LC32SilentComponentInfo LC32SilentComponents[] = {
    {(AudioComponent)&LC32SilentRemoteIOComponent,
        kAudioUnitType_Output, kAudioUnitSubType_RemoteIO,
        kAudioUnitManufacturer_Apple, "Apple: AURemoteIO", 0x00010000u},
    {(AudioComponent)&LC32SilentVoiceProcessingIOComponent,
        kAudioUnitType_Output, kAudioUnitSubType_VoiceProcessingIO,
        kAudioUnitManufacturer_Apple, "Apple: AUVoiceProcessingIO", 0x00010000u},
    {(AudioComponent)&LC32SilentGenericOutputComponent,
        kAudioUnitType_Output, kAudioUnitSubType_GenericOutput,
        kAudioUnitManufacturer_Apple, "Apple: AUGenericOutput", 0x00010000u},
    {(AudioComponent)&LC32SilentSpatialMixerComponent,
        kAudioUnitType_Mixer, kAudioUnitSubType_SpatialMixer,
        kAudioUnitManufacturer_Apple, "Apple: AUMixer3D", 0x00010000u},
    {(AudioComponent)&LC32SilentAUConverterComponent,
        kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter,
        kAudioUnitManufacturer_Apple, "Apple: AUConverter", 0x00010000u},
    {(AudioComponent)&LC32SilentVarispeedComponent,
        kAudioUnitType_FormatConverter, kAudioUnitSubType_Varispeed,
        kAudioUnitManufacturer_Apple, "Apple: AUVarispeed", 0x00010000u},
    {(AudioComponent)&LC32SilentNewTimePitchComponent,
        kAudioUnitType_FormatConverter, kAudioUnitSubType_NewTimePitch,
        kAudioUnitManufacturer_Apple, "Apple: AUNewTimePitch", 0x00010000u},
    {(AudioComponent)&LC32SilentReverb2Component,
        kAudioUnitType_Effect, kAudioUnitSubType_Reverb2,
        kAudioUnitManufacturer_Apple, "Apple: AUReverb2", 0x00010000u},
    {(AudioComponent)&LC32SilentAUiPodEQComponent,
        kAudioUnitType_Effect, kAudioUnitSubType_AUiPodEQ,
        kAudioUnitManufacturer_Apple, "Apple: AUiPodEQ", 0x00010000u},
    {(AudioComponent)&LC32SilentDynamicsProcessorComponent,
        kAudioUnitType_Effect, kAudioUnitSubType_DynamicsProcessor,
        kAudioUnitManufacturer_Apple, "Apple: AUDynamicsProcessor", 0x00010000u},
    {(AudioComponent)&LC32SilentLowPassFilterComponent,
        kAudioUnitType_Effect, kAudioUnitSubType_LowPassFilter,
        kAudioUnitManufacturer_Apple, "Apple: AULowPassFilter", 0x00010000u},
    {(AudioComponent)&LC32SilentHighPassFilterComponent,
        kAudioUnitType_Effect, kAudioUnitSubType_HighPassFilter,
        kAudioUnitManufacturer_Apple, "Apple: AUHighPassFilter", 0x00010000u},
    {(AudioComponent)&LC32SilentMultiChannelMixerComponent,
        kAudioUnitType_Mixer, kAudioUnitSubType_MultiChannelMixer,
        kAudioUnitManufacturer_Apple, "Apple: AUMultiChannelMixer", 0x00010000u},
    {(AudioComponent)&LC32SilentSamplerComponent,
        kAudioUnitType_MusicDevice, kAudioUnitSubType_Sampler,
        kAudioUnitManufacturer_Apple, "Apple: AUSampler", 0x00010000u},
    {(AudioComponent)&LC32SilentMIDISynthComponent,
        kAudioUnitType_MusicDevice, kAudioUnitSubType_MIDISynth,
        kAudioUnitManufacturer_Apple, "Apple: AUMIDISynth", 0x00010000u},
};

static const LC32SilentComponentInfo *LC32FindSilentComponentInfo(
        AudioComponent component) {
    const size_t count =
        sizeof(LC32SilentComponents) / sizeof(LC32SilentComponents[0]);
    for(size_t index = 0; index < count; ++index) {
        if(LC32SilentComponents[index].component == component) {
            return &LC32SilentComponents[index];
        }
    }
    return NULL;
}

static BOOL LC32ComponentInfoMatchesDesc(
        const LC32SilentComponentInfo *info,
        const AudioComponentDescription *desc) {
    if(!info || !desc) return NO;
    const BOOL typeMatches = !desc->componentType ||
        desc->componentType == info->type;
    const BOOL subtypeMatches = !desc->componentSubType ||
        desc->componentSubType == info->subtype;
    const BOOL manufacturerMatches = !desc->componentManufacturer ||
        desc->componentManufacturer == info->manufacturer;
    const BOOL flagsMatch = (desc->componentFlags & desc->componentFlagsMask) == 0;
    return typeMatches && subtypeMatches && manufacturerMatches && flagsMatch;
}

_Static_assert(sizeof(AudioStreamBasicDescription) == 40,
    "ARM32 AudioStreamBasicDescription layout changed");
_Static_assert(sizeof(AURenderCallbackStruct) == 8,
    "ARM32 AURenderCallbackStruct layout changed");
_Static_assert(sizeof(LC32SilentAudioRenderNotify) == 8,
    "ARM32 render-notify tuple layout changed");
_Static_assert(sizeof(AudioUnitConnection) == 12,
    "ARM32 AudioUnitConnection layout changed");
_Static_assert(sizeof(AudioBuffer) == 12,
    "ARM32 AudioBuffer layout changed");
_Static_assert(offsetof(AudioBufferList, mBuffers) == 4 &&
               sizeof(AudioBufferList) == 16,
    "ARM32 AudioBufferList layout changed");

static LC32SilentAudioUnit *LC32SilentAudioUnitForHandle(AudioUnit unit) {
    LC32SilentAudioUnit *silent = (LC32SilentAudioUnit *)(uintptr_t)unit;
    return silent && silent->magic == LC32SilentAudioUnitMagic
        ? silent : NULL;
}

static void LC32SilentAudioRetain(LC32SilentAudioUnit *unit) {
    if(unit) {
        __atomic_add_fetch(&unit->referenceCount, 1, __ATOMIC_RELAXED);
    }
}

static void LC32SilentAudioRelease(LC32SilentAudioUnit *unit) {
    if(!unit || __atomic_sub_fetch(
            &unit->referenceCount, 1, __ATOMIC_ACQ_REL) != 0) {
        return;
    }
    unit->magic = 0;
    LC32SilentAudioUnit *connected = unit->connectedMixer;
    unit->connectedMixer = NULL;
    LC32SilentAudioUnit *sources[LC32SilentAudioMaximumMixerBuses];
    memcpy(sources, unit->mixerConnectedSources, sizeof(sources));
    memset(unit->mixerConnectedSources, 0, sizeof(unit->mixerConnectedSources));
    free(unit->extraParams);
    free(unit->renderNotifies);
    free(unit->propertyListeners);
    if(unit->soundFont) {
        tsf_close(unit->soundFont);
        unit->soundFont = NULL;
    }
    pthread_mutex_destroy(&unit->mutex);
    free(unit);
    if(connected) LC32SilentAudioRelease(connected);
    for(UInt32 bus = 0; bus < LC32SilentAudioMaximumMixerBuses; ++bus) {
        if(sources[bus]) LC32SilentAudioRelease(sources[bus]);
    }
}

/* The output unit owns its graph source until it is disconnected or disposed.
 * This intentionally outlives AudioComponentInstanceDispose(mixer): PvZ
 * disposes its mixer before the still-connected RemoteIO instance. */
static LC32SilentAudioUnit *LC32SilentAudioDisconnectMixerLocked(
        LC32SilentAudioUnit *unit) {
    LC32SilentAudioUnit *mixer = unit->connectedMixer;
    unit->connectedMixer = NULL;
    return mixer;
}

static AudioStreamBasicDescription LC32SilentAudioCanonicalFormat(
        UInt32 channels) {
    return (AudioStreamBasicDescription){
        .mSampleRate = 44100.0,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat |
            kAudioFormatFlagIsPacked |
            kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(Float32),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(Float32),
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 8 * sizeof(Float32),
    };
}

static LC32SilentAudioUnit *LC32SilentAudioMixerForConnection(
        const AudioUnitConnection *connection) {
    if(!connection || connection->sourceOutputNumber != 0 ||
       connection->destInputNumber != 0) {
        return NULL;
    }
    LC32SilentAudioUnit *source = LC32SilentAudioUnitForHandle(
        connection->sourceAudioUnit);
    return source &&
            (source->kind == LC32SilentAudioUnitKindSpatialMixer ||
             source->kind == LC32SilentAudioUnitKindMultiChannelMixer ||
             source->kind == LC32SilentAudioUnitKindAUConverter ||
             source->kind == LC32SilentAudioUnitKindMusicDevice)
        ? source : NULL;
}

static BOOL LC32SilentAudioFormatIsValid(
        const AudioStreamBasicDescription *format) {
    if(!format || format->mFormatID != kAudioFormatLinearPCM ||
       !(format->mSampleRate >= 1.0 && format->mSampleRate <= 384000.0) ||
       !format->mBytesPerFrame ||
       format->mBytesPerFrame > LC32SilentAudioMaximumBufferBytes ||
       !format->mChannelsPerFrame ||
       format->mChannelsPerFrame > LC32SilentAudioMaximumChannels) {
        return NO;
    }
    return YES;
}

static UInt32 LC32SilentAudioRenderFrames(
        const AudioStreamBasicDescription *format) {
    UInt32 durationBits = __atomic_load_n(
        &LC32PreferredIOBufferDurationBits, __ATOMIC_ACQUIRE);
    Float32 duration = 0;
    memcpy(&duration, &durationBits, sizeof(duration));
    const double requestedFrames = format->mSampleRate * (double)duration;
    if(requestedFrames >= 1.0 &&
       requestedFrames <= LC32SilentAudioMaximumFrames) {
        UInt32 frames = (UInt32)(requestedFrames + 0.5);
        return frames ? frames : 1;
    }
    return LC32SilentAudioDefaultFrames;
}

static void LC32SilentAudioResetBufferList(LC32SilentAudioPump *pump) {
    const BOOL nonInterleaved =
        (pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 channels = pump->format.mChannelsPerFrame;
    const UInt32 bytes = pump->numberFrames * pump->format.mBytesPerFrame;
    pump->bufferList->mNumberBuffers = pump->numberBuffers;
    for(UInt32 index = 0; index < pump->numberBuffers; ++index) {
        AudioBuffer *buffer = &pump->bufferList->mBuffers[index];
        buffer->mNumberChannels = nonInterleaved ? 1 : channels;
        buffer->mDataByteSize = bytes;
        buffer->mData = pump->audioData + pump->audioBufferStride * index;
        memset(buffer->mData, 0, bytes);
    }
}

static void LC32SilentAudioDestroyPump(LC32SilentAudioPump *pump) {
    if(!pump) return;
    free(pump->renderNotifySnapshot);
    free(pump->mixerInputData);
    free(pump->audioData);
    free(pump->bufferList);
    free(pump);
}

/* Take one callback-list snapshot for the entire render cycle. Callbacks may
 * add or remove notifications reentrantly; retaining this snapshot through
 * both phases gives every pre-render notification its matching post-render
 * notification without invoking guest code while holding the unit mutex. */
static size_t LC32SilentAudioSnapshotRenderNotifies(
        LC32SilentAudioPump *pump) {
    if(!pump || !pump->unit) return 0;

    pthread_mutex_lock(&pump->unit->mutex);
    const size_t count = pump->unit->renderNotifyCount;
    if(count > pump->renderNotifySnapshotCapacity) {
        if(count > SIZE_MAX / sizeof(*pump->renderNotifySnapshot)) {
            pthread_mutex_unlock(&pump->unit->mutex);
            return 0;
        }
        LC32SilentAudioRenderNotify *snapshot = realloc(
            pump->renderNotifySnapshot,
            count * sizeof(*pump->renderNotifySnapshot));
        if(!snapshot) {
            pthread_mutex_unlock(&pump->unit->mutex);
            return 0;
        }
        pump->renderNotifySnapshot = snapshot;
        pump->renderNotifySnapshotCapacity = count;
    }
    if(count) {
        memcpy(pump->renderNotifySnapshot, pump->unit->renderNotifies,
            count * sizeof(*pump->renderNotifySnapshot));
    }
    pthread_mutex_unlock(&pump->unit->mutex);
    return count;
}

static void LC32SilentAudioInvokeRenderNotifies(
        const LC32SilentAudioRenderNotify *notifies, size_t notifyCount,
        AudioUnitRenderActionFlags *actionFlags,
        AudioUnitRenderActionFlags phaseFlags,
        const AudioTimeStamp *timeStamp, UInt32 bus, UInt32 numberFrames,
        AudioBufferList *bufferList) {
    const AudioUnitRenderActionFlags phaseMask =
        kAudioUnitRenderAction_PreRender |
        kAudioUnitRenderAction_PostRender |
        kAudioUnitRenderAction_PostRenderError;
    for(size_t index = 0; index < notifyCount; ++index) {
        const LC32SilentAudioRenderNotify *notify = &notifies[index];
        if(!notify->proc) continue;
        *actionFlags = (*actionFlags & ~phaseMask) | phaseFlags;
        (void)notify->proc(notify->userData, actionFlags, timeStamp, bus,
            numberFrames, bufferList);
    }
}

/* Pull each active input bus of the lightweight spatial mixer. The legacy
 * mixer format is planar Float32: one mono buffer per input bus and two mono
 * buffers at its output. This is deliberately a basic gain-only mix; the
 * important compatibility behavior is that every guest render callback is
 * driven with the native bus number and buffer layout. */
static OSStatus LC32SilentAudioPullFromUnit(
        LC32SilentAudioUnit *source,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp,
        UInt32 outputBus,
        UInt32 numberFrames,
        AudioBufferList *bufferList,
        UInt32 depth);

static void LC32SilentAudioConvertBusToMonoFloat(
        const AudioStreamBasicDescription *inFormat,
        const AudioBufferList *busList,
        UInt32 inFrames,
        Float32 *dstMono) {
    if(!inFormat || !busList || !busList->mNumberBuffers || !dstMono || !inFrames)
        return;
    const BOOL isFloat = (inFormat->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const BOOL isSignedInt =
        (inFormat->mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0;
    const UInt32 fractionBits =
        (inFormat->mFormatFlags & (0x3Fu << 7)) >> 7;
    const Float32 sint32Scale = ldexpf(1.0f,
        -(int)(fractionBits ? fractionBits : 31u));
    const BOOL isNonInterleaved =
        (inFormat->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const UInt32 channels =
        inFormat->mChannelsPerFrame ? inFormat->mChannelsPerFrame : 1u;
    const UInt32 bits = inFormat->mBitsPerChannel
        ? inFormat->mBitsPerChannel : (isFloat ? 32u : 16u);
    const Float32 invChannels = 1.0f / (Float32)channels;
    const AudioBuffer *buf0 = &busList->mBuffers[0];
    if(!buf0->mData) return;

    if(isNonInterleaved) {
        const UInt32 bufs = busList->mNumberBuffers < channels
            ? busList->mNumberBuffers : channels;
        const Float32 invBufs = bufs ? (1.0f / (Float32)bufs) : 1.0f;
        for(UInt32 f = 0; f < inFrames; ++f) {
            Float32 sum = 0.0f;
            for(UInt32 c = 0; c < bufs; ++c) {
                const AudioBuffer *b = &busList->mBuffers[c];
                if(!b->mData) continue;
                if(isFloat && bits == 32u) {
                    if((f + 1u) * sizeof(Float32) <= b->mDataByteSize)
                        sum += ((const Float32 *)b->mData)[f];
                } else if(isSignedInt && bits == 16u) {
                    if((f + 1u) * sizeof(int16_t) <= b->mDataByteSize)
                        sum += (Float32)((const int16_t *)b->mData)[f] *
                               (1.0f / 32768.0f);
                } else if(isSignedInt && bits == 32u) {
                    if((f + 1u) * sizeof(int32_t) <= b->mDataByteSize)
                        sum += (Float32)((const int32_t *)b->mData)[f] *
                               sint32Scale;
                }
            }
            dstMono[f] = sum * invBufs;
        }
        return;
    }

    for(UInt32 f = 0; f < inFrames; ++f) {
        Float32 sum = 0.0f;
        for(UInt32 c = 0; c < channels; ++c) {
            const size_t idx = (size_t)f * channels + c;
            if(isFloat && bits == 32u) {
                if((idx + 1u) * sizeof(Float32) <= buf0->mDataByteSize)
                    sum += ((const Float32 *)buf0->mData)[idx];
            } else if(isSignedInt && bits == 16u) {
                if((idx + 1u) * sizeof(int16_t) <= buf0->mDataByteSize)
                    sum += (Float32)((const int16_t *)buf0->mData)[idx] *
                           (1.0f / 32768.0f);
            } else if(isSignedInt && bits == 32u) {
                if((idx + 1u) * sizeof(int32_t) <= buf0->mDataByteSize)
                    sum += (Float32)((const int32_t *)buf0->mData)[idx] *
                           sint32Scale;
            }
        }
        dstMono[f] = sum * invChannels;
    }
}

static void LC32SilentAudioResampleLinear(
        const Float32 *src, UInt32 srcFrames, double srcRate,
        Float32 *dst, UInt32 dstFrames, double dstRate) {
    if(!src || !dst || !srcFrames || !dstFrames) return;
    if(srcRate <= 0.0 || dstRate <= 0.0 || srcRate == dstRate ||
       srcFrames == dstFrames) {
        const UInt32 copy = srcFrames < dstFrames ? srcFrames : dstFrames;
        memcpy(dst, src, (size_t)copy * sizeof(Float32));
        if(copy < dstFrames)
            memset(dst + copy, 0, (size_t)(dstFrames - copy) * sizeof(Float32));
        return;
    }
    const double ratio = srcRate / dstRate;
    for(UInt32 i = 0; i < dstFrames; ++i) {
        const double pos = (double)i * ratio;
        const UInt32 i0 = (UInt32)pos;
        if(i0 >= srcFrames) {
            dst[i] = src[srcFrames - 1u];
            continue;
        }
        const UInt32 i1 = (i0 + 1u < srcFrames) ? (i0 + 1u) : i0;
        const Float32 frac = (Float32)(pos - (double)i0);
        dst[i] = src[i0] + (src[i1] - src[i0]) * frac;
    }
}

static BOOL LC32SilentAudioIsDirectMonoFloat32(
        const AudioStreamBasicDescription *fmt) {
    if(!fmt) return YES;
    const BOOL isFloat = (fmt->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const UInt32 bits = fmt->mBitsPerChannel;
    const UInt32 ch = fmt->mChannelsPerFrame;
    return isFloat && (bits == 0 || bits == 32u) && (ch == 0 || ch == 1u);
}

static UInt32 LC32SilentAudioComputeBusFrameCount(
        const AudioStreamBasicDescription *inFmt,
        double outRate, UInt32 outFrames) {
    if(!inFmt || inFmt->mSampleRate <= 0.0 || outRate <= 0.0 ||
       inFmt->mSampleRate == outRate) {
        return outFrames;
    }
    const double scaled = (double)outFrames * (inFmt->mSampleRate / outRate);
    UInt32 frames = (UInt32)(scaled + 0.5);
    if(frames < 1u) frames = 1u;
    if(frames > LC32SilentAudioMaximumFrames)
        frames = LC32SilentAudioMaximumFrames;
    return frames;
}

static OSStatus LC32SilentAudioMixIntoBufferList(
        LC32SilentAudioUnit *mixer,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp,
        UInt32 numberFrames,
        AudioBufferList *bufferList,
        UInt32 depth) {
    if(!mixer || !actionFlags || !timeStamp || !bufferList || depth > 8) {
        if(actionFlags) *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }

    LC32SilentAudioUnit *sourceSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    UInt32 sourceOutputSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    AURenderCallbackStruct callbackSnapshot[LC32SilentAudioMaximumMixerBuses] = {{0}};
    AudioStreamBasicDescription inputFormatSnapshot[LC32SilentAudioMaximumMixerBuses];
    AudioUnitParameterValue gainSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    AudioUnitParameterValue enableSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    AudioUnitParameterValue panSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};

    pthread_mutex_lock(&mixer->mutex);
    if(mixer->magic != LC32SilentAudioUnitMagic || mixer->disposed) {
        pthread_mutex_unlock(&mixer->mutex);
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    const BOOL isMultiChannel =
        mixer->kind == LC32SilentAudioUnitKindMultiChannelMixer;
    const Float32 masterGain = isMultiChannel
        ? (mixer->outputEnable != 0.0f ? mixer->outputVolume : 0.0f)
        : 1.0f;
    UInt32 busCount = mixer->mixerInputBusCount;
    if(busCount > LC32SilentAudioMaximumMixerBuses) {
        busCount = LC32SilentAudioMaximumMixerBuses;
    }
    for(UInt32 bus = 0; bus < busCount; ++bus) {
        callbackSnapshot[bus] = mixer->mixerRenderCallbacks[bus];
        inputFormatSnapshot[bus] = mixer->mixerInputFormats[bus];
        gainSnapshot[bus] = mixer->mixerLinearGains[bus];
        enableSnapshot[bus] = isMultiChannel
            ? mixer->mixerEnable[bus]
            : mixer->mixerParameters[bus][k3DMixerParam_Enable];
        panSnapshot[bus] = isMultiChannel ? mixer->mixerPan[bus] : 0.0f;
        sourceSnapshot[bus] = mixer->mixerConnectedSources[bus];
        sourceOutputSnapshot[bus] = mixer->mixerConnectedSourceOutputs[bus];
        if(sourceSnapshot[bus]) LC32SilentAudioRetain(sourceSnapshot[bus]);
    }
    const AudioStreamBasicDescription outFormat = mixer->format;
    pthread_mutex_unlock(&mixer->mutex);

    const double outRate =
        outFormat.mSampleRate > 0.0 ? outFormat.mSampleRate : 44100.0;
    const BOOL nonInterleavedFloat =
        (outFormat.mFormatFlags & kAudioFormatFlagIsFloat) != 0 &&
        (outFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 &&
        outFormat.mBytesPerFrame == sizeof(Float32) &&
        bufferList->mNumberBuffers >= 1 &&
        bufferList->mNumberBuffers <= 2;
    const size_t tempBytes = (size_t)numberFrames * sizeof(Float32);
    Float32 *temp = NULL;
    if(nonInterleavedFloat && numberFrames > 0 &&
       tempBytes <= LC32SilentAudioMaximumBufferBytes) {
        temp = calloc(numberFrames, sizeof(Float32));
    }

    BOOL producedAudio = NO;
    for(UInt32 bus = 0; bus < busCount; ++bus) {
        const AURenderCallbackStruct callback = callbackSnapshot[bus];
        LC32SilentAudioUnit *sourceUnit = sourceSnapshot[bus];
        if((!callback.inputProc && !sourceUnit) ||
           enableSnapshot[bus] == 0.0f || masterGain == 0.0f) {
            continue;
        }

        if(!nonInterleavedFloat || !temp) {
            AudioUnitRenderActionFlags busFlags = 0;
            const OSStatus status = sourceUnit
                ? LC32SilentAudioPullFromUnit(sourceUnit, &busFlags, timeStamp,
                    sourceOutputSnapshot[bus], numberFrames, bufferList, depth + 1)
                : callback.inputProc(callback.inputProcRefCon, &busFlags,
                    timeStamp, bus, numberFrames, bufferList);
            // Isolate per-bus errors so one failing bus never silences the mix.
            if(status == noErr &&
               (busFlags & kAudioUnitRenderAction_OutputIsSilence) == 0) {
                producedAudio = YES;
                break;
            }
            continue;
        }

        const AudioStreamBasicDescription *inFmt = &inputFormatSnapshot[bus];
        const double inRate =
            inFmt->mSampleRate > 0.0 ? inFmt->mSampleRate : outRate;
        const UInt32 inFrames = LC32SilentAudioComputeBusFrameCount(
            inFmt, outRate, numberFrames);
        const BOOL directMonoFloat =
            LC32SilentAudioIsDirectMonoFloat32(inFmt) && inFrames == numberFrames;

        memset(temp, 0, tempBytes);
        AudioUnitRenderActionFlags busFlags = 0;
        UInt32 avail = 0;
        if(directMonoFloat) {
            AudioBufferList busList = {
                .mNumberBuffers = 1,
                .mBuffers = {{
                    .mNumberChannels = 1,
                    .mDataByteSize = (UInt32)tempBytes,
                    .mData = temp,
                }},
            };
            const OSStatus status = sourceUnit
                ? LC32SilentAudioPullFromUnit(sourceUnit, &busFlags, timeStamp,
                    sourceOutputSnapshot[bus], numberFrames, &busList, depth + 1)
                : callback.inputProc(callback.inputProcRefCon, &busFlags,
                    timeStamp, bus, numberFrames, &busList);
            if(status != noErr ||
               (busFlags & kAudioUnitRenderAction_OutputIsSilence) != 0) {
                continue;
            }
            avail = busList.mBuffers[0].mDataByteSize / sizeof(Float32);
            if(avail > numberFrames) avail = numberFrames;
        } else {
            const BOOL isFloat = (inFmt->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            const BOOL isNonInterleaved =
                (inFmt->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            const UInt32 inCh =
                inFmt->mChannelsPerFrame ? inFmt->mChannelsPerFrame : 1u;
            const UInt32 bits = inFmt->mBitsPerChannel
                ? inFmt->mBitsPerChannel : (isFloat ? 32u : 16u);
            const UInt32 sampleBytes = bits / 8u;
            if(!sampleBytes || inCh > LC32SilentAudioMaximumChannels) continue;
            const UInt32 numBufs = isNonInterleaved ? inCh : 1u;
            const UInt32 bufCh = isNonInterleaved ? 1u : inCh;
            const size_t perBufBytes =
                (size_t)inFrames * bufCh * sampleBytes;
            if(!perBufBytes || perBufBytes > LC32SilentAudioMaximumBufferBytes)
                continue;
            const size_t ablSize = offsetof(AudioBufferList, mBuffers) +
                                   (size_t)numBufs * sizeof(AudioBuffer);
            AudioBufferList *convList = calloc(1, ablSize);
            uint8_t *rawBuf = calloc(numBufs, perBufBytes);
            Float32 *monoSrc = calloc(inFrames, sizeof(Float32));
            if(!convList || !rawBuf || !monoSrc) {
                free(convList); free(rawBuf); free(monoSrc);
                continue;
            }
            convList->mNumberBuffers = numBufs;
            for(UInt32 c = 0; c < numBufs; ++c) {
                convList->mBuffers[c].mNumberChannels = bufCh;
                convList->mBuffers[c].mDataByteSize = (UInt32)perBufBytes;
                convList->mBuffers[c].mData = rawBuf + (size_t)c * perBufBytes;
            }
            const OSStatus status = sourceUnit
                ? LC32SilentAudioPullFromUnit(sourceUnit, &busFlags, timeStamp,
                    sourceOutputSnapshot[bus], inFrames, convList, depth + 1)
                : callback.inputProc(callback.inputProcRefCon, &busFlags,
                    timeStamp, bus, inFrames, convList);
            if(status == noErr &&
               (busFlags & kAudioUnitRenderAction_OutputIsSilence) == 0) {
                const UInt32 gotBytes = convList->mBuffers[0].mDataByteSize;
                const UInt32 gotFrames = gotBytes / (bufCh * sampleBytes);
                const UInt32 useFrames =
                    gotFrames < inFrames ? gotFrames : inFrames;
                LC32SilentAudioConvertBusToMonoFloat(
                    inFmt, convList, useFrames, monoSrc);
                LC32SilentAudioResampleLinear(
                    monoSrc, useFrames, inRate, temp, numberFrames, outRate);
                avail = numberFrames;
            }
            free(convList);
            free(rawBuf);
            free(monoSrc);
            if(!avail) continue;
        }
        const Float32 gain = gainSnapshot[bus] * masterGain;
        const Float32 pan = panSnapshot[bus];
        const Float32 leftGain = gain * (pan <= 0.0f ? 1.0f : (1.0f - pan));
        const Float32 rightGain = gain * (pan >= 0.0f ? 1.0f : (1.0f + pan));
        Float32 *left = (Float32 *)bufferList->mBuffers[0].mData;
        UInt32 leftCap = bufferList->mBuffers[0].mDataByteSize / sizeof(Float32);
        if(avail > leftCap) avail = leftCap;
        if(bufferList->mNumberBuffers >= 2 && bufferList->mBuffers[1].mData) {
            Float32 *right = (Float32 *)bufferList->mBuffers[1].mData;
            UInt32 rightCap =
                bufferList->mBuffers[1].mDataByteSize / sizeof(Float32);
            if(avail > rightCap) avail = rightCap;
            for(UInt32 frame = 0; frame < avail; ++frame) {
                const Float32 sample = temp[frame];
                if(left) left[frame] += sample * leftGain;
                right[frame] += sample * rightGain;
            }
        } else if(left) {
            for(UInt32 frame = 0; frame < avail; ++frame) {
                left[frame] += temp[frame] * gain;
            }
        }
        if(avail > 0) producedAudio = YES;
    }

    free(temp);
    for(UInt32 bus = 0; bus < busCount; ++bus) {
        if(sourceSnapshot[bus]) LC32SilentAudioRelease(sourceSnapshot[bus]);
    }
    if(!producedAudio) {
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    } else if(nonInterleavedFloat) {
        for(UInt32 bufIdx = 0; bufIdx < bufferList->mNumberBuffers; ++bufIdx) {
            Float32 *samples = (Float32 *)bufferList->mBuffers[bufIdx].mData;
            if(!samples) continue;
            UInt32 count =
                bufferList->mBuffers[bufIdx].mDataByteSize / sizeof(Float32);
            if(count > numberFrames) count = numberFrames;
            for(UInt32 frame = 0; frame < count; ++frame) {
                if(samples[frame] > 1.0f) samples[frame] = 1.0f;
                else if(samples[frame] < -1.0f) samples[frame] = -1.0f;
            }
        }
    }
    return noErr;
}

static OSStatus LC32SilentAudioPullFromUnit(
        LC32SilentAudioUnit *source,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp,
        UInt32 outputBus,
        UInt32 numberFrames,
        AudioBufferList *bufferList,
        UInt32 depth) {
    if(!source || !actionFlags || !timeStamp || !bufferList || depth > 8) {
        if(actionFlags) *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    pthread_mutex_lock(&source->mutex);
    if(source->magic != LC32SilentAudioUnitMagic || source->disposed) {
        pthread_mutex_unlock(&source->mutex);
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    const LC32SilentAudioUnitKind kind = source->kind;
    const AURenderCallbackStruct callback = source->renderCallback;
    LC32SilentAudioUnit *upstream = source->connectedMixer;
    if(upstream) LC32SilentAudioRetain(upstream);
    pthread_mutex_unlock(&source->mutex);

    if(kind == LC32SilentAudioUnitKindSpatialMixer ||
       kind == LC32SilentAudioUnitKindMultiChannelMixer) {
        if(upstream) LC32SilentAudioRelease(upstream);
        return LC32SilentAudioMixIntoBufferList(
            source, actionFlags, timeStamp, numberFrames, bufferList, depth);
    }

    if(kind == LC32SilentAudioUnitKindAUConverter ||
       kind == LC32SilentAudioUnitKindMusicDevice ||
       (kind == LC32SilentAudioUnitKindRemoteIO && outputBus == 0)) {
        OSStatus status = noErr;
        if(callback.inputProc) {
            status = callback.inputProc(callback.inputProcRefCon, actionFlags,
                timeStamp, outputBus, numberFrames, bufferList);
        } else if(upstream) {
            status = LC32SilentAudioPullFromUnit(upstream, actionFlags,
                timeStamp, 0, numberFrames, bufferList, depth + 1);
        } else if(kind == LC32SilentAudioUnitKindMusicDevice && numberFrames > 0) {
            pthread_mutex_lock(&source->mutex);
            tsf *sf = source->soundFont;
            if(sf && bufferList->mNumberBuffers >= 1 &&
               bufferList->mBuffers[0].mData) {
                const UInt32 frames = numberFrames <= LC32SilentAudioMaximumFrames
                    ? numberFrames : LC32SilentAudioMaximumFrames;
                Float32 *scratch = calloc((size_t)frames * 2u, sizeof(Float32));
                if(scratch) {
                    const int activeVoices = tsf_active_voice_count(sf);
                    tsf_render_float(sf, scratch, (int)frames, 0);
                    Float32 *out0 = (Float32 *)bufferList->mBuffers[0].mData;
                    const UInt32 cap0 =
                        bufferList->mBuffers[0].mDataByteSize / sizeof(Float32);
                    const UInt32 n0 = frames < cap0 ? frames : cap0;
                    if(bufferList->mNumberBuffers >= 2 &&
                       bufferList->mBuffers[1].mData) {
                        Float32 *out1 = (Float32 *)bufferList->mBuffers[1].mData;
                        const UInt32 cap1 =
                            bufferList->mBuffers[1].mDataByteSize / sizeof(Float32);
                        const UInt32 n1 = frames < cap1 ? frames : cap1;
                        memcpy(out0, scratch, (size_t)n0 * sizeof(Float32));
                        memcpy(out1, scratch + frames,
                               (size_t)n1 * sizeof(Float32));
                    } else {
                        for(UInt32 i = 0; i < n0; ++i) {
                            out0[i] = 0.5f * (scratch[i] + scratch[frames + i]);
                        }
                    }
                    free(scratch);
                    if(activeVoices > 0) {
                        *actionFlags &= ~kAudioUnitRenderAction_OutputIsSilence;
                    } else {
                        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
                    }
                } else {
                    *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
                }
            } else {
                *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
            }
            pthread_mutex_unlock(&source->mutex);
        } else {
            *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        }
        if(upstream) LC32SilentAudioRelease(upstream);
        return status;
    }
    if(upstream) LC32SilentAudioRelease(upstream);
    *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

static OSStatus LC32SilentAudioRenderMixer(
        LC32SilentAudioPump *pump,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp) {
    LC32SilentAudioUnit *mixer = pump ? pump->sourceMixer : NULL;
    if(!mixer || !actionFlags || !timeStamp)
        return kAudio_ParamError;

    LC32SilentAudioUnit *sourceSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    UInt32 sourceOutputSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    AudioUnitParameterValue panSnapshot[LC32SilentAudioMaximumMixerBuses] = {0};
    AudioStreamBasicDescription inputFormatSnapshot[LC32SilentAudioMaximumMixerBuses];

    pthread_mutex_lock(&mixer->mutex);
    if(mixer->magic != LC32SilentAudioUnitMagic ||
       (mixer->kind != LC32SilentAudioUnitKindSpatialMixer &&
        mixer->kind != LC32SilentAudioUnitKindMultiChannelMixer) ||
       !mixer->initialized ||
       mixer->mixerInputBusCount > LC32SilentAudioMaximumMixerBuses) {
        pthread_mutex_unlock(&mixer->mutex);
        return kAudioUnitErr_Uninitialized;
    }
    const BOOL isMultiChannel =
        mixer->kind == LC32SilentAudioUnitKindMultiChannelMixer;
    const Float32 masterGain = isMultiChannel
        ? (mixer->outputEnable != 0.0f ? mixer->outputVolume : 0.0f)
        : 1.0f;
    pump->mixerInputBusCount = mixer->mixerInputBusCount;
    for(UInt32 bus = 0; bus < pump->mixerInputBusCount; ++bus) {
        pump->mixerCallbackSnapshot[bus] =
            mixer->mixerRenderCallbacks[bus];
        inputFormatSnapshot[bus] = mixer->mixerInputFormats[bus];
        pump->mixerLinearGainSnapshot[bus] =
            mixer->mixerLinearGains[bus];
        pump->mixerEnableSnapshot[bus] = isMultiChannel
            ? mixer->mixerEnable[bus]
            : mixer->mixerParameters[bus][k3DMixerParam_Enable];
        panSnapshot[bus] = isMultiChannel ? mixer->mixerPan[bus] : 0.0f;
        sourceSnapshot[bus] = mixer->mixerConnectedSources[bus];
        sourceOutputSnapshot[bus] = mixer->mixerConnectedSourceOutputs[bus];
        if(sourceSnapshot[bus]) LC32SilentAudioRetain(sourceSnapshot[bus]);
    }
    pthread_mutex_unlock(&mixer->mutex);

    if(pump->numberBuffers != 2 ||
       !(pump->format.mFormatFlags & kAudioFormatFlagIsFloat) ||
       !(pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ||
       pump->format.mBytesPerFrame != sizeof(Float32) ||
       pump->format.mChannelsPerFrame != 2) {
        for(UInt32 bus = 0; bus < pump->mixerInputBusCount; ++bus)
            if(sourceSnapshot[bus]) LC32SilentAudioRelease(sourceSnapshot[bus]);
        return kAudioUnitErr_FormatNotSupported;
    }

    Float32 *left = pump->bufferList->mBuffers[0].mData;
    Float32 *right = pump->bufferList->mBuffers[1].mData;
    if(!left || !right) {
        for(UInt32 bus = 0; bus < pump->mixerInputBusCount; ++bus)
            if(sourceSnapshot[bus]) LC32SilentAudioRelease(sourceSnapshot[bus]);
        return kAudio_ParamError;
    }

    const double outRate =
        pump->format.mSampleRate > 0.0 ? pump->format.mSampleRate : 44100.0;
    BOOL producedAudio = NO;
    for(UInt32 bus = 0; bus < pump->mixerInputBusCount; ++bus) {
        const AURenderCallbackStruct callback =
            pump->mixerCallbackSnapshot[bus];
        LC32SilentAudioUnit *sourceUnit = sourceSnapshot[bus];
        if((!callback.inputProc && !sourceUnit) ||
           pump->mixerEnableSnapshot[bus] == 0.0f ||
           masterGain == 0.0f) {
            continue;
        }

        const AudioStreamBasicDescription *inFmt = &inputFormatSnapshot[bus];
        const double inRate =
            inFmt->mSampleRate > 0.0 ? inFmt->mSampleRate : outRate;
        const UInt32 inFrames = LC32SilentAudioComputeBusFrameCount(
            inFmt, outRate, pump->numberFrames);
        const BOOL directMonoFloat =
            LC32SilentAudioIsDirectMonoFloat32(inFmt) &&
            inFrames == pump->numberFrames;

        memset(pump->mixerInputData, 0, pump->mixerInputDataBytes);
        AudioUnitRenderActionFlags busFlags = 0;
        UInt32 frames = 0;
        if(directMonoFloat) {
            pump->mixerInputBufferList.mNumberBuffers = 1;
            pump->mixerInputBufferList.mBuffers[0] = (AudioBuffer){
                .mNumberChannels = 1,
                .mDataByteSize = (UInt32)pump->mixerInputDataBytes,
                .mData = pump->mixerInputData,
            };
            const OSStatus status = sourceUnit
                ? LC32SilentAudioPullFromUnit(sourceUnit, &busFlags, timeStamp,
                    sourceOutputSnapshot[bus], pump->numberFrames,
                    &pump->mixerInputBufferList, 1)
                : callback.inputProc(callback.inputProcRefCon, &busFlags,
                    timeStamp, bus, pump->numberFrames,
                    &pump->mixerInputBufferList);
            // Isolate per-bus errors so remaining buses keep rendering.
            if(status != noErr ||
               (busFlags & kAudioUnitRenderAction_OutputIsSilence) != 0)
                continue;
            if(pump->mixerInputBufferList.mNumberBuffers != 1 ||
               !pump->mixerInputBufferList.mBuffers[0].mData)
                continue;
            const UInt32 availableFrames =
                pump->mixerInputBufferList.mBuffers[0].mDataByteSize /
                    sizeof(Float32);
            frames = availableFrames < pump->numberFrames
                ? availableFrames : pump->numberFrames;
        } else {
            const BOOL isFloat = (inFmt->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
            const BOOL isNonInterleaved =
                (inFmt->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
            const UInt32 inCh =
                inFmt->mChannelsPerFrame ? inFmt->mChannelsPerFrame : 1u;
            const UInt32 bits = inFmt->mBitsPerChannel
                ? inFmt->mBitsPerChannel : (isFloat ? 32u : 16u);
            const UInt32 sampleBytes = bits / 8u;
            if(!sampleBytes || inCh > LC32SilentAudioMaximumChannels) continue;
            const UInt32 numBufs = isNonInterleaved ? inCh : 1u;
            const UInt32 bufCh = isNonInterleaved ? 1u : inCh;
            const size_t perBufBytes =
                (size_t)inFrames * bufCh * sampleBytes;
            if(!perBufBytes || perBufBytes > LC32SilentAudioMaximumBufferBytes)
                continue;
            const size_t ablSize = offsetof(AudioBufferList, mBuffers) +
                                   (size_t)numBufs * sizeof(AudioBuffer);
            AudioBufferList *convList = calloc(1, ablSize);
            uint8_t *rawBuf = calloc(numBufs, perBufBytes);
            Float32 *monoSrc = calloc(inFrames, sizeof(Float32));
            if(!convList || !rawBuf || !monoSrc) {
                free(convList); free(rawBuf); free(monoSrc);
                continue;
            }
            convList->mNumberBuffers = numBufs;
            for(UInt32 c = 0; c < numBufs; ++c) {
                convList->mBuffers[c].mNumberChannels = bufCh;
                convList->mBuffers[c].mDataByteSize = (UInt32)perBufBytes;
                convList->mBuffers[c].mData = rawBuf + (size_t)c * perBufBytes;
            }
            const OSStatus status = sourceUnit
                ? LC32SilentAudioPullFromUnit(sourceUnit, &busFlags, timeStamp,
                    sourceOutputSnapshot[bus], inFrames, convList, 1)
                : callback.inputProc(callback.inputProcRefCon, &busFlags,
                    timeStamp, bus, inFrames, convList);
            if(status == noErr &&
               (busFlags & kAudioUnitRenderAction_OutputIsSilence) == 0) {
                const UInt32 gotBytes = convList->mBuffers[0].mDataByteSize;
                const UInt32 gotFrames = gotBytes / (bufCh * sampleBytes);
                const UInt32 useFrames =
                    gotFrames < inFrames ? gotFrames : inFrames;
                LC32SilentAudioConvertBusToMonoFloat(
                    inFmt, convList, useFrames, monoSrc);
                LC32SilentAudioResampleLinear(monoSrc, useFrames, inRate,
                    (Float32 *)pump->mixerInputData, pump->numberFrames, outRate);
                frames = pump->numberFrames;
            }
            free(convList);
            free(rawBuf);
            free(monoSrc);
            if(!frames) continue;
        }
        const Float32 *input =
            (const Float32 *)pump->mixerInputData;
        const Float32 gain = pump->mixerLinearGainSnapshot[bus] * masterGain;
        const Float32 pan = panSnapshot[bus];
        const Float32 leftGain = gain * (pan <= 0.0f ? 1.0f : (1.0f - pan));
        const Float32 rightGain = gain * (pan >= 0.0f ? 1.0f : (1.0f + pan));
        for(UInt32 frame = 0; frame < frames; ++frame) {
            const Float32 sample = input[frame];
            left[frame] += sample * leftGain;
            right[frame] += sample * rightGain;
        }
        producedAudio = producedAudio || frames != 0;
    }

    for(UInt32 bus = 0; bus < pump->mixerInputBusCount; ++bus) {
        if(sourceSnapshot[bus]) LC32SilentAudioRelease(sourceSnapshot[bus]);
    }

    if(!producedAudio) {
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    } else {
        for(UInt32 frame = 0; frame < pump->numberFrames; ++frame) {
            if(left[frame] > 1.0f) left[frame] = 1.0f;
            else if(left[frame] < -1.0f) left[frame] = -1.0f;
            if(right[frame] > 1.0f) right[frame] = 1.0f;
            else if(right[frame] < -1.0f) right[frame] = -1.0f;
        }
    }
    return noErr;
}

static OSStatus LC32SilentAudioRenderConverter(
        LC32SilentAudioPump *pump,
        AudioUnitRenderActionFlags *actionFlags,
        const AudioTimeStamp *timeStamp) {
    LC32SilentAudioUnit *converter = pump ? pump->sourceMixer : NULL;
    if(!converter || !actionFlags || !timeStamp)
        return kAudio_ParamError;

    pthread_mutex_lock(&converter->mutex);
    if(converter->magic != LC32SilentAudioUnitMagic ||
       (converter->kind != LC32SilentAudioUnitKindAUConverter &&
        converter->kind != LC32SilentAudioUnitKindMusicDevice) ||
       !converter->initialized ||
       converter->disposed) {
        pthread_mutex_unlock(&converter->mutex);
        return kAudioUnitErr_Uninitialized;
    }
    const AURenderCallbackStruct callback = converter->renderCallback;
    LC32SilentAudioUnit *upstream = converter->connectedMixer;
    if(upstream) LC32SilentAudioRetain(upstream);
    pthread_mutex_unlock(&converter->mutex);

    if(!callback.inputProc) {
        if(upstream) {
            const OSStatus status = LC32SilentAudioPullFromUnit(upstream,
                actionFlags, timeStamp, 0, pump->numberFrames,
                pump->bufferList, 1);
            LC32SilentAudioRelease(upstream);
            return status;
        }
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
        return noErr;
    }
    if(upstream) LC32SilentAudioRelease(upstream);
    return callback.inputProc(
        callback.inputProcRefCon, actionFlags, timeStamp, 0,
        pump->numberFrames, pump->bufferList);
}

static void LC32SilentAudioApplyOutputVolume(
        LC32SilentAudioPump *pump,
        AudioUnitRenderActionFlags *actionFlags) {
    pthread_mutex_lock(&pump->unit->mutex);
    const Float32 volume = pump->unit->outputVolume;
    pthread_mutex_unlock(&pump->unit->mutex);
    if(volume == 1.0f) return;

    if(volume == 0.0f) {
        *actionFlags |= kAudioUnitRenderAction_OutputIsSilence;
    }
    if(!(pump->format.mFormatFlags & kAudioFormatFlagIsFloat) ||
       pump->format.mBitsPerChannel != 8 * sizeof(Float32)) {
        return;
    }
    for(UInt32 index = 0; index < pump->bufferList->mNumberBuffers;
            ++index) {
        AudioBuffer *buffer = &pump->bufferList->mBuffers[index];
        Float32 *samples = buffer->mData;
        const UInt32 sampleCount = buffer->mDataByteSize / sizeof(Float32);
        for(UInt32 sample = 0; samples && sample < sampleCount; ++sample) {
            Float32 value = samples[sample] * volume;
            if(value > 1.0f) value = 1.0f;
            else if(value < -1.0f) value = -1.0f;
            samples[sample] = value;
        }
    }
}

static LC32SilentAudioPump *LC32SilentAudioCreatePump(
        LC32SilentAudioUnit *unit) {
    if(!unit || unit->kind != LC32SilentAudioUnitKindRemoteIO ||
       !LC32SilentAudioFormatIsValid(&unit->format)) {
        return NULL;
    }

    LC32SilentAudioUnit *sourceMixer = unit->connectedMixer;
    if(!unit->renderCallback.inputProc && !sourceMixer) return NULL;

    LC32SilentAudioPump *pump = calloc(1, sizeof(*pump));
    if(!pump) return NULL;
    pump->unit = unit;
    pump->format = unit->format;
    pump->callback = unit->renderCallback;
    pump->sourceMixer = sourceMixer;
    pump->numberFrames = LC32SilentAudioRenderFrames(&pump->format);
    pump->numberBuffers =
        (pump->format.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
        ? pump->format.mChannelsPerFrame : 1;

    if(pump->format.mBytesPerFrame >
       LC32SilentAudioMaximumBufferBytes / pump->numberFrames) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }
    const size_t bytes = (size_t)pump->numberFrames *
        pump->format.mBytesPerFrame;
    size_t strideBytes = bytes;
    if(pump->numberBuffers > 1) {
        /* Some legacy titles (e.g. Resident Evil 4) write interleaved stereo
         * into buffer 0 despite requesting a non-interleaved format. Give
         * each planar buffer at least 2x slack so that write stays in bounds. */
        if(strideBytes > SIZE_MAX / 2u) {
            LC32SilentAudioDestroyPump(pump);
            return NULL;
        }
        strideBytes *= 2u;
    }
    if(strideBytes > SIZE_MAX - 15u) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }
    pump->audioBufferStride = (strideBytes + 15u) & ~(size_t)15u;
    if(pump->numberBuffers >
       LC32SilentAudioMaximumBufferBytes / pump->audioBufferStride) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }

    const size_t listBytes = offsetof(AudioBufferList, mBuffers) +
        (size_t)pump->numberBuffers * sizeof(AudioBuffer);
    pump->bufferList = calloc(1, listBytes);
    pump->audioData = calloc(pump->numberBuffers,
        pump->audioBufferStride);
    if(!pump->bufferList || !pump->audioData) {
        LC32SilentAudioDestroyPump(pump);
        return NULL;
    }

    if(sourceMixer &&
       sourceMixer->kind != LC32SilentAudioUnitKindAUConverter &&
       sourceMixer->kind != LC32SilentAudioUnitKindMusicDevice) {
        if(pump->numberFrames > SIZE_MAX / sizeof(Float32)) {
            LC32SilentAudioDestroyPump(pump);
            return NULL;
        }
        pump->mixerInputDataBytes =
            (size_t)pump->numberFrames * sizeof(Float32);
        pump->mixerInputData = calloc(1, pump->mixerInputDataBytes);
        if(!pump->mixerInputData) {
            LC32SilentAudioDestroyPump(pump);
            return NULL;
        }
    }

    const double seconds =
        (double)pump->numberFrames / pump->format.mSampleRate;
    pump->interval.tv_sec = (time_t)seconds;
    pump->interval.tv_nsec = (long)((seconds - pump->interval.tv_sec) *
        1000000000.0);
    if(pump->interval.tv_sec == 0 && pump->interval.tv_nsec < 1000000L)
        pump->interval.tv_nsec = 1000000L;
    LC32SilentAudioResetBufferList(pump);
    return pump;
}

static void *LC32SilentAudioPumpMain(void *context) {
    LC32SilentAudioPump *pump = context;
    Float64 sampleTime = 0;
    while(!__atomic_load_n(&pump->unit->stopRequested,
                           __ATOMIC_ACQUIRE)) {
        if(!__atomic_load_n(&pump->unit->started, __ATOMIC_ACQUIRE)) {
            const struct timespec idleInterval = {
                .tv_sec = 0,
                .tv_nsec = 1000000L,
            };
            (void)nanosleep(&idleInterval, NULL);
            continue;
        }
        LC32SilentAudioResetBufferList(pump);
        AudioUnitRenderActionFlags actionFlags = 0;
        AudioTimeStamp timeStamp = {0};
        sampleTime += pump->numberFrames;
        timeStamp.mSampleTime = sampleTime;
        timeStamp.mFlags = kAudioTimeStampSampleTimeValid;
        const size_t notifyCount =
            LC32SilentAudioSnapshotRenderNotifies(pump);
        LC32SilentAudioInvokeRenderNotifies(
            pump->renderNotifySnapshot, notifyCount, &actionFlags,
            kAudioUnitRenderAction_PreRender, &timeStamp, 0,
            pump->numberFrames, pump->bufferList);
        actionFlags &= ~(kAudioUnitRenderAction_PreRender |
            kAudioUnitRenderAction_PostRender |
            kAudioUnitRenderAction_PostRenderError);
        OSStatus renderStatus;
        if(pump->sourceMixer) {
            renderStatus =
                (pump->sourceMixer->kind == LC32SilentAudioUnitKindAUConverter ||
                 pump->sourceMixer->kind == LC32SilentAudioUnitKindMusicDevice)
                    ? LC32SilentAudioRenderConverter(
                        pump, &actionFlags, &timeStamp)
                    : LC32SilentAudioRenderMixer(
                        pump, &actionFlags, &timeStamp);
        } else {
            renderStatus = pump->callback.inputProc(
                pump->callback.inputProcRefCon,
                &actionFlags, &timeStamp, 0, pump->numberFrames,
                pump->bufferList);
        }
        if(renderStatus == noErr) {
            LC32SilentAudioApplyOutputVolume(pump, &actionFlags);
        }
        AudioUnitRenderActionFlags postFlags =
            kAudioUnitRenderAction_PostRender;
        if(renderStatus != noErr)
            postFlags |= kAudioUnitRenderAction_PostRenderError;
        LC32SilentAudioInvokeRenderNotifies(
            pump->renderNotifySnapshot, notifyCount, &actionFlags,
            postFlags, &timeStamp, 0, pump->numberFrames,
            pump->bufferList);

        BOOL hostPaced = NO;
        const uint32_t hostOutputToken = __atomic_load_n(
            &pump->unit->hostOutputToken, __ATOMIC_ACQUIRE);
        if(hostOutputToken && __atomic_load_n(
                &pump->unit->hostOutputHealthy, __ATOMIC_ACQUIRE)) {
            const BOOL silence = renderStatus != noErr ||
                (actionFlags & kAudioUnitRenderAction_OutputIsSilence) != 0;
            const OSStatus submitStatus = (OSStatus)LC32_AUDIO_CALL(
                LC32AudioToolboxOpRemoteIOOutputSubmit,
                LC32_AUDIO_U32(hostOutputToken),
                LC32_AUDIO_U32((uintptr_t)pump->bufferList),
                LC32_AUDIO_U32(pump->numberFrames),
                LC32_AUDIO_U32(silence));
            if(submitStatus == noErr) {
                /* Waiting for a returned native AudioQueue buffer supplies
                 * the pacing for the next render quantum. */
                hostPaced = YES;
            } else {
                __atomic_store_n(&pump->unit->hostOutputHealthy, 0,
                    __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
                fprintf(stderr,
                    "LC32: RemoteIO output submit failed: status=%d\n",
                    (int)submitStatus);
#endif
            }
        }
        if(hostPaced) continue;

        struct timespec remaining = pump->interval;
        while(!__atomic_load_n(&pump->unit->stopRequested,
                               __ATOMIC_ACQUIRE) &&
              nanosleep(&remaining, &remaining) != 0 && errno == EINTR) {}
    }
    LC32SilentAudioDestroyPump(pump);
    return NULL;
}

/* Allocate and create the first pump while initializing the AudioUnit. Tiny's
 * FMOD backend allocates its ring and starts its mixer only after Initialize
 * succeeds, so a resource failure here follows FMOD's safe early-unwind path.
 * The new thread remains idle until AudioOutputUnitStart publishes started. */
static OSStatus LC32SilentAudioPrepareThreadLocked(
        LC32SilentAudioUnit *unit) {
    LC32SilentAudioUnit *mixer = unit->connectedMixer;
    if(mixer) {
        pthread_mutex_lock(&mixer->mutex);
        if(!mixer->disposed) unit->format = mixer->format;
        pthread_mutex_unlock(&mixer->mutex);
    }
    LC32SilentAudioPump *pump = LC32SilentAudioCreatePump(unit);
    if(!pump) return kAudio_MemFullError;
    __atomic_store_n(&unit->stopRequested, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->started, 0, __ATOMIC_RELEASE);
    const int result = pthread_create(&unit->renderThread, NULL,
        LC32SilentAudioPumpMain, pump);
    if(result != 0) {
        __atomic_store_n(&unit->stopRequested, 1, __ATOMIC_RELEASE);
        LC32SilentAudioDestroyPump(pump);
        return kAudio_MemFullError;
    }
    unit->renderThreadJoinable = YES;
    unit->renderFrames = pump->numberFrames;
    return noErr;
}

/* Called and returned with unit->mutex held. Drop the mutex around join so a
 * callback already in flight may safely query/reenter the unit while Stop is
 * waiting for it. A competing lifecycle operation fails while this join owns
 * the thread; successful Stop/Uninitialize/Dispose calls still guarantee that
 * no callback can be executing after they return. */
static OSStatus LC32SilentAudioStopLocked(LC32SilentAudioUnit *unit) {
    if(unit->joiningRenderThread ||
       (unit->renderThreadJoinable &&
        pthread_equal(pthread_self(), unit->renderThread))) {
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    __atomic_store_n(&unit->started, 0, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->stopRequested, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&unit->hostOutputHealthy, 0, __ATOMIC_RELEASE);

    /* Retire the host token first. This marks the sink disposing and wakes a
     * render thread which may be blocked waiting for a returned native
     * AudioQueue buffer. The host keeps the in-flight submission alive until
     * it unwinds, so it is safe to join only after this cancellation. */
    const uint32_t hostOutputToken = __atomic_load_n(
        &unit->hostOutputToken, __ATOMIC_ACQUIRE);
    __atomic_store_n(&unit->hostOutputToken, 0, __ATOMIC_RELEASE);
    if(hostOutputToken) {
        const OSStatus outputStatus = (OSStatus)LC32_AUDIO_CALL(
            LC32AudioToolboxOpRemoteIOOutputStop,
            LC32_AUDIO_U32(hostOutputToken));
#if LC32_TRACE_AUDIO_OUTPUT
        if(outputStatus != noErr) {
            fprintf(stderr,
                "LC32: RemoteIO output stop failed: status=%d\n",
                (int)outputStatus);
        }
#else
        (void)outputStatus;
#endif
    }

    if(unit->renderThreadJoinable) {
        unit->joiningRenderThread = YES;
        const pthread_t renderThread = unit->renderThread;
        pthread_mutex_unlock(&unit->mutex);
        const int result = pthread_join(renderThread, NULL);
        pthread_mutex_lock(&unit->mutex);
        unit->joiningRenderThread = NO;
        if(result != 0) return kAudioUnitErr_CannotDoInCurrentContext;
        unit->renderThreadJoinable = NO;
    }
    return noErr;
}

AudioComponent AudioComponentFindNext(
        AudioComponent inComponent,
        const AudioComponentDescription *inDesc) {
    if(!inDesc) return NULL;
    const size_t candidateCount =
        sizeof(LC32SilentComponents) / sizeof(LC32SilentComponents[0]);
    size_t first = 0;
    if(inComponent) {
        BOOL found = NO;
        for(size_t index = 0; index < candidateCount; ++index) {
            if(inComponent == LC32SilentComponents[index].component) {
                first = index + 1;
                found = YES;
                break;
            }
        }
        if(!found) return NULL;
    }

    for(size_t index = first; index < candidateCount; ++index) {
        if(LC32ComponentInfoMatchesDesc(&LC32SilentComponents[index], inDesc)) {
            return LC32SilentComponents[index].component;
        }
    }
    return NULL;
}

UInt32 AudioComponentCount(const AudioComponentDescription *inDesc) {
    if(!inDesc) return 0;
    UInt32 count = 0;
    const size_t candidateCount =
        sizeof(LC32SilentComponents) / sizeof(LC32SilentComponents[0]);
    for(size_t index = 0; index < candidateCount; ++index) {
        if(LC32ComponentInfoMatchesDesc(&LC32SilentComponents[index], inDesc)) {
            ++count;
        }
    }
    return count;
}

OSStatus AudioComponentCopyName(AudioComponent inComponent,
                                CFStringRef *outName) {
    if(!outName) return kAudio_ParamError;
    *outName = NULL;
    const LC32SilentComponentInfo *info =
        LC32FindSilentComponentInfo(inComponent);
    if(!info) return kAudio_ParamError;
    *outName = CFStringCreateWithCString(
        kCFAllocatorDefault, info->name, kCFStringEncodingUTF8);
    return *outName ? noErr : kAudio_MemFullError;
}

OSStatus AudioComponentGetDescription(AudioComponent inComponent,
                                      AudioComponentDescription *outDesc) {
    if(!outDesc) return kAudio_ParamError;
    const LC32SilentComponentInfo *info =
        LC32FindSilentComponentInfo(inComponent);
    if(!info) return kAudio_ParamError;
    *outDesc = (AudioComponentDescription){
        .componentType = info->type,
        .componentSubType = info->subtype,
        .componentManufacturer = info->manufacturer,
        .componentFlags = 0,
        .componentFlagsMask = 0,
    };
    return noErr;
}

OSStatus AudioComponentGetVersion(AudioComponent inComponent,
                                  UInt32 *outVersion) {
    if(!outVersion) return kAudio_ParamError;
    const LC32SilentComponentInfo *info =
        LC32FindSilentComponentInfo(inComponent);
    if(!info) return kAudio_ParamError;
    *outVersion = info->version;
    return noErr;
}

AudioComponent AudioComponentInstanceGetComponent(
        AudioComponentInstance inInstance) {
    LC32SilentAudioUnit *silent =
        LC32SilentAudioUnitForHandle((AudioUnit)inInstance);
    return silent ? silent->component : NULL;
}

OSStatus AudioComponentInstanceNew(AudioComponent inComponent,
                                   AudioComponentInstance *outInstance) {
    if(outInstance) *outInstance = NULL;
    if(!outInstance) return kAudio_ParamError;

    LC32SilentAudioUnitKind kind;
    BOOL isEffectOrPitch = NO;
    if(inComponent == (AudioComponent)&LC32SilentRemoteIOComponent ||
       inComponent == (AudioComponent)&LC32SilentVoiceProcessingIOComponent ||
       inComponent == (AudioComponent)&LC32SilentGenericOutputComponent) {
        kind = LC32SilentAudioUnitKindRemoteIO;
    } else if(inComponent == (AudioComponent)&LC32SilentSpatialMixerComponent) {
        kind = LC32SilentAudioUnitKindSpatialMixer;
    } else if(inComponent == (AudioComponent)&LC32SilentAUConverterComponent) {
        kind = LC32SilentAudioUnitKindAUConverter;
    } else if(inComponent == (AudioComponent)&LC32SilentVarispeedComponent ||
              inComponent == (AudioComponent)&LC32SilentNewTimePitchComponent ||
              inComponent == (AudioComponent)&LC32SilentReverb2Component ||
              inComponent == (AudioComponent)&LC32SilentAUiPodEQComponent ||
              inComponent == (AudioComponent)&LC32SilentDynamicsProcessorComponent ||
              inComponent == (AudioComponent)&LC32SilentLowPassFilterComponent ||
              inComponent == (AudioComponent)&LC32SilentHighPassFilterComponent) {
        kind = LC32SilentAudioUnitKindAUConverter;
        isEffectOrPitch = YES;
    } else if(inComponent == (AudioComponent)&LC32SilentMultiChannelMixerComponent) {
        kind = LC32SilentAudioUnitKindMultiChannelMixer;
    } else if(inComponent == (AudioComponent)&LC32SilentSamplerComponent ||
              inComponent == (AudioComponent)&LC32SilentMIDISynthComponent) {
        kind = LC32SilentAudioUnitKindMusicDevice;
        isEffectOrPitch = YES;
    } else {
        return kAudio_ParamError;
    }

    LC32SilentAudioUnit *silent = calloc(1, sizeof(*silent));
    if(!silent) return kAudio_MemFullError;
    if(pthread_mutex_init(&silent->mutex, NULL) != 0) {
        free(silent);
        return kAudio_MemFullError;
    }
    silent->magic = LC32SilentAudioUnitMagic;
    silent->referenceCount = 1;
    silent->component = inComponent;
    silent->kind = kind;
    silent->isEffectOrPitch = isEffectOrPitch;
    silent->outputVolume = 1.0f;
    silent->outputEnable = 1.0f;
    silent->ioEnableOutput = 1;
    silent->ioEnableInput = 0;
    silent->shouldAllocateBufferInput = 1;
    silent->shouldAllocateBufferOutput = 1;
    silent->sampleRate = 44100.0;
    silent->inputFormat = LC32SilentAudioCanonicalFormat(1);
    silent->maxFramesPerSlice = LC32SilentAudioMaximumFrames;
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
       silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) {
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->mixerInputBusCount =
            LC32SilentAudioMaximumMixerBuses;
        for(UInt32 bus = 0;
                bus < LC32SilentAudioMaximumMixerBuses; ++bus) {
            silent->mixerInputFormats[bus] =
                LC32SilentAudioCanonicalFormat(1);
            silent->mixerLinearGains[bus] = 1.0f;
            silent->mixerEnable[bus] = 1.0f;
            silent->mixerPan[bus] = 0.0f;
            silent->mixerParameters[bus][k3DMixerParam_PlaybackRate] =
                1.0f;
            silent->mixerParameters[bus][k3DMixerParam_Enable] = 1.0f;
            if(silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) {
                silent->mixerParameters[bus][kMultiChannelMixerParam_Volume] =
                    1.0f;
                silent->mixerParameters[bus][kMultiChannelMixerParam_Enable] =
                    1.0f;
                silent->mixerParameters[bus][kMultiChannelMixerParam_Pan] =
                    0.0f;
            }
        }
    } else if(silent->kind == LC32SilentAudioUnitKindAUConverter ||
              silent->kind == LC32SilentAudioUnitKindMusicDevice) {
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->mixerInputFormats[0] = LC32SilentAudioCanonicalFormat(2);
    } else {
        silent->format = LC32SilentAudioCanonicalFormat(2);
        silent->format.mSampleRate = 0;
    }
    *outInstance = (AudioComponentInstance)silent;
    return noErr;
}

OSStatus AudioComponentInstanceDispose(AudioComponentInstance inInstance) {
    LC32SilentAudioUnit *silent =
        LC32SilentAudioUnitForHandle((AudioUnit)inInstance);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(silent->disposed) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->disposed = YES;
    LC32SilentAudioUnit *connectedMixer = NULL;
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO) {
        connectedMixer = LC32SilentAudioDisconnectMixerLocked(silent);
    } else {
        silent->initialized = NO;
        memset(silent->mixerRenderCallbacks, 0,
            sizeof(silent->mixerRenderCallbacks));
    }
    pthread_mutex_unlock(&silent->mutex);
    LC32SilentAudioRelease(connectedMixer);
    LC32SilentAudioRelease(silent);
    return noErr;
}

static OSStatus LC32AudioUnitSetProperty(AudioUnit inUnit, AudioUnitPropertyID inID,
                              AudioUnitScope inScope,
                              AudioUnitElement inElement,
                              const void *inData, UInt32 inDataSize) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || (inDataSize && !inData)) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);

    if(inID == kAudioUnitProperty_MaximumFramesPerSlice &&
       inScope == kAudioUnitScope_Global && inElement == 0 &&
       inDataSize == sizeof(UInt32)) {
        const UInt32 frames = *(const UInt32 *)inData;
        if(!frames || frames > LC32SilentAudioMaximumFrames) {
            pthread_mutex_unlock(&silent->mutex);
            return kAudioUnitErr_InvalidPropertyValue;
        }
        silent->maxFramesPerSlice = frames;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO) {
        if(inID == kAudioOutputUnitProperty_EnableIO &&
           (inScope == kAudioUnitScope_Input ||
            inScope == kAudioUnitScope_Output) &&
           inElement <= 1 && inDataSize == sizeof(UInt32)) {
            const UInt32 enabled = *(const UInt32 *)inData != 0;
            if(inElement == 1) silent->ioEnableInput = enabled;
            else silent->ioEnableOutput = enabled;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_ShouldAllocateBuffer &&
           inElement <= 1 && inDataSize == sizeof(UInt32)) {
            const UInt32 shouldAlloc = *(const UInt32 *)inData != 0;
            if(inElement == 1) silent->shouldAllocateBufferInput = shouldAlloc;
            else silent->shouldAllocateBufferOutput = shouldAlloc;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_SampleRate &&
           inElement <= 1 && inDataSize == sizeof(Float64)) {
            const Float64 rate = *(const Float64 *)inData;
            if(!isfinite(rate) || rate < 0.0) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            silent->sampleRate = rate;
            if(inElement == 1) silent->inputFormat.mSampleRate = rate;
            else if(rate > 0.0) silent->format.mSampleRate = rate;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioOutputUnitProperty_SetInputCallback &&
           (inScope == kAudioUnitScope_Global ||
            inScope == kAudioUnitScope_Output ||
            inScope == kAudioUnitScope_Input) &&
           inElement <= 1 && inDataSize == sizeof(silent->inputCallback)) {
            memcpy(&silent->inputCallback, inData,
                sizeof(silent->inputCallback));
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_StreamFormat &&
           inScope == kAudioUnitScope_Output && inElement == 1 &&
           inDataSize == sizeof(silent->inputFormat)) {
            memcpy(&silent->inputFormat, inData, sizeof(silent->inputFormat));
            if(silent->inputFormat.mSampleRate > 0.0) {
                silent->sampleRate = silent->inputFormat.mSampleRate;
            }
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_StreamFormat &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(silent->format)) {
            if(silent->initialized || silent->renderThreadJoinable) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            memcpy(&silent->format, inData, sizeof(silent->format));
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           (inScope == kAudioUnitScope_Global ||
            inScope == kAudioUnitScope_Input) && inElement == 0 &&
           inDataSize == sizeof(silent->renderCallback)) {
            if(silent->initialized || silent->renderThreadJoinable) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            memcpy(&silent->renderCallback, inData,
                sizeof(silent->renderCallback));
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
        if(inID == kAudioUnitProperty_MakeConnection &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(AudioUnitConnection)) {
            if(silent->initialized || silent->renderThreadJoinable) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            const AudioUnitConnection *connection = inData;
            if(!connection->sourceAudioUnit) {
                LC32SilentAudioUnit *oldMixer =
                    LC32SilentAudioDisconnectMixerLocked(silent);
                memset(&silent->renderCallback, 0,
                    sizeof(silent->renderCallback));
                silent->format = LC32SilentAudioCanonicalFormat(2);
                silent->format.mSampleRate = 0;
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(oldMixer);
                return noErr;
            }
            LC32SilentAudioUnit *mixer =
                LC32SilentAudioMixerForConnection(connection);
            if(!mixer) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioRetain(mixer);
            pthread_mutex_lock(&mixer->mutex);
            if(mixer->disposed) {
                pthread_mutex_unlock(&mixer->mutex);
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(mixer);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            const AudioStreamBasicDescription mixerFormat = mixer->format;
            pthread_mutex_unlock(&mixer->mutex);
            LC32SilentAudioUnit *oldMixer =
                LC32SilentAudioDisconnectMixerLocked(silent);
            silent->connectedMixer = mixer;
            memset(&silent->renderCallback, 0,
                sizeof(silent->renderCallback));
            silent->format = mixerFormat;
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldMixer);
            return noErr;
        }
    } else if(silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
              silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) {
        if(inID == kAudioUnitProperty_ElementCount &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(UInt32)) {
            if(silent->initialized) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_Initialized;
            }
            const UInt32 count = *(const UInt32 *)inData;
            if(!count || count > LC32SilentAudioMaximumMixerBuses) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if(count < silent->mixerInputBusCount) {
                memset(&silent->mixerRenderCallbacks[count], 0,
                    (silent->mixerInputBusCount - count) *
                        sizeof(silent->mixerRenderCallbacks[0]));
            }
            silent->mixerInputBusCount = count;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           inScope == kAudioUnitScope_Input &&
           inElement < silent->mixerInputBusCount &&
           inDataSize == sizeof(AURenderCallbackStruct)) {
            memcpy(&silent->mixerRenderCallbacks[inElement], inData,
                sizeof(AURenderCallbackStruct));
            LC32SilentAudioUnit *oldSource =
                silent->mixerConnectedSources[inElement];
            silent->mixerConnectedSources[inElement] = NULL;
            silent->mixerConnectedSourceOutputs[inElement] = 0;
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldSource);
            return noErr;
        }
        if(inID == kAudioUnitProperty_MakeConnection &&
           inScope == kAudioUnitScope_Input &&
           inElement < silent->mixerInputBusCount &&
           inDataSize == sizeof(AudioUnitConnection)) {
            const AudioUnitConnection *connection = inData;
            if(!connection->sourceAudioUnit) {
                LC32SilentAudioUnit *oldSource =
                    silent->mixerConnectedSources[inElement];
                silent->mixerConnectedSources[inElement] = NULL;
                silent->mixerConnectedSourceOutputs[inElement] = 0;
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(oldSource);
                return noErr;
            }
            LC32SilentAudioUnit *source = LC32SilentAudioUnitForHandle(
                connection->sourceAudioUnit);
            if(!source || source == silent) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioRetain(source);
            pthread_mutex_lock(&source->mutex);
            const BOOL disposed = source->disposed;
            pthread_mutex_unlock(&source->mutex);
            if(disposed) {
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(source);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioUnit *oldSource =
                silent->mixerConnectedSources[inElement];
            silent->mixerConnectedSources[inElement] = source;
            silent->mixerConnectedSourceOutputs[inElement] =
                connection->sourceOutputNumber;
            memset(&silent->mixerRenderCallbacks[inElement], 0,
                sizeof(AURenderCallbackStruct));
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldSource);
            return noErr;
        }
        if(inID == kAudioUnitProperty_StreamFormat &&
           inDataSize == sizeof(AudioStreamBasicDescription)) {
            const AudioStreamBasicDescription *format = inData;
            if(!LC32SilentAudioFormatIsValid(format)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_FormatNotSupported;
            }
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                memcpy(&silent->mixerInputFormats[inElement], format,
                    sizeof(*format));
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                memcpy(&silent->format, format, sizeof(*format));
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        if(inID == kAudioUnitProperty_SampleRate &&
           inDataSize == sizeof(Float64)) {
            const Float64 rate = *(const Float64 *)inData;
            if(!isfinite(rate) || !(rate >= 1.0 && rate <= 384000.0)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                silent->mixerInputFormats[inElement].mSampleRate = rate;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if((inScope == kAudioUnitScope_Output ||
                inScope == kAudioUnitScope_Global) && inElement == 0) {
                if(silent->initialized &&
                   silent->format.mSampleRate != rate) {
                    pthread_mutex_unlock(&silent->mutex);
                    return kAudioUnitErr_Initialized;
                }
                silent->format.mSampleRate = rate;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
    } else if(silent->kind == LC32SilentAudioUnitKindAUConverter ||
              silent->kind == LC32SilentAudioUnitKindMusicDevice) {
        if(inID == kAudioUnitProperty_StreamFormat &&
           inDataSize == sizeof(AudioStreamBasicDescription)) {
            const AudioStreamBasicDescription *format = inData;
            if(!LC32SilentAudioFormatIsValid(format)) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_FormatNotSupported;
            }
            if(inScope == kAudioUnitScope_Input && inElement == 0) {
                memcpy(&silent->mixerInputFormats[0], format, sizeof(*format));
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                memcpy(&silent->format, format, sizeof(*format));
                if(silent->soundFont && format->mSampleRate > 0.0) {
                    tsf_set_output(silent->soundFont, TSF_STEREO_UNWEAVED,
                        (int)format->mSampleRate, 0.0f);
                }
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        if(silent->kind == LC32SilentAudioUnitKindMusicDevice &&
           (inID == LC32AUSamplerPropertyLoadInstrument ||
            inID == LC32MusicDevicePropertySoundBankURL)) {
            CFURLRef url = NULL;
            UInt8 bankMSB = 0;
            UInt8 presetID = 0;
            BOOL hasPreset = NO;
            if(inID == LC32AUSamplerPropertyLoadInstrument &&
               inDataSize >= sizeof(LC32AUSamplerInstrumentData)) {
                const LC32AUSamplerInstrumentData *inst =
                    (const LC32AUSamplerInstrumentData *)inData;
                url = inst->fileURL;
                bankMSB = inst->bankMSB;
                presetID = inst->presetID;
                hasPreset = YES;
            } else if(inID == LC32MusicDevicePropertySoundBankURL &&
                      inDataSize >= sizeof(CFURLRef)) {
                url = *(const CFURLRef *)inData;
            }
            if(url) {
                CFStringRef cfPath =
                    CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle);
                char pathBuf[1024] = {0};
                const BOOL gotPath = cfPath &&
                    CFStringGetCString(cfPath, pathBuf, sizeof(pathBuf),
                                       kCFStringEncodingUTF8);
                if(cfPath) CFRelease(cfPath);
                if(gotPath && pathBuf[0]) {
                    tsf *loaded = tsf_load_filename(pathBuf);
                    if(loaded) {
                        const int rate = silent->format.mSampleRate > 0.0
                            ? (int)silent->format.mSampleRate : 44100;
                        tsf_set_output(loaded, TSF_STEREO_UNWEAVED, rate, 0.0f);
                        if(hasPreset) {
                            tsf_channel_set_bank_preset(
                                loaded, 0, (int)bankMSB, (int)presetID);
                        }
                        if(silent->soundFont) tsf_close(silent->soundFont);
                        silent->soundFont = loaded;
                    }
                }
            }
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        if(inID == kAudioUnitProperty_SetRenderCallback &&
           (inScope == kAudioUnitScope_Input ||
            inScope == kAudioUnitScope_Global) && inElement == 0 &&
           inDataSize == sizeof(AURenderCallbackStruct)) {
            memcpy(&silent->renderCallback, inData,
                sizeof(silent->renderCallback));
            LC32SilentAudioUnit *oldSource =
                LC32SilentAudioDisconnectMixerLocked(silent);
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldSource);
            return noErr;
        }
        if(inID == kAudioUnitProperty_MakeConnection &&
           inScope == kAudioUnitScope_Input && inElement == 0 &&
           inDataSize == sizeof(AudioUnitConnection)) {
            const AudioUnitConnection *connection = inData;
            if(!connection->sourceAudioUnit) {
                LC32SilentAudioUnit *oldSource =
                    LC32SilentAudioDisconnectMixerLocked(silent);
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(oldSource);
                return noErr;
            }
            LC32SilentAudioUnit *source = LC32SilentAudioUnitForHandle(
                connection->sourceAudioUnit);
            if(!source || source == silent) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioRetain(source);
            pthread_mutex_lock(&source->mutex);
            const BOOL disposed = source->disposed;
            pthread_mutex_unlock(&source->mutex);
            if(disposed) {
                pthread_mutex_unlock(&silent->mutex);
                LC32SilentAudioRelease(source);
                return kAudioUnitErr_InvalidPropertyValue;
            }
            LC32SilentAudioUnit *oldSource =
                LC32SilentAudioDisconnectMixerLocked(silent);
            silent->connectedMixer = source;
            memset(&silent->renderCallback, 0, sizeof(silent->renderCallback));
            pthread_mutex_unlock(&silent->mutex);
            LC32SilentAudioRelease(oldSource);
            return noErr;
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidProperty;
}

OSStatus AudioUnitAddPropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc, void *userData) {
    if(!unit || !proc) return kAudio_ParamError;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(unit);
    if(!silent) return noErr;
    pthread_mutex_lock(&silent->mutex);
    size_t count = silent->propertyListenerCount;
    if(silent->disposed || count == SIZE_MAX / sizeof(LC32AudioPropertyListener)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    LC32AudioPropertyListener *listeners = realloc(silent->propertyListeners,
        (count + 1) * sizeof(*listeners));
    if(!listeners) { pthread_mutex_unlock(&silent->mutex); return kAudio_MemFullError; }
    listeners[count] = (LC32AudioPropertyListener){property, proc, userData};
    silent->propertyListeners = listeners;
    silent->propertyListenerCount = count + 1;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

static OSStatus LC32RemovePropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc, void *userData, BOOL matchUserData) {
    if(!unit || !proc) return kAudio_ParamError;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(unit);
    if(!silent) return noErr;
    pthread_mutex_lock(&silent->mutex);
    size_t remaining = 0;
    for(size_t i = 0; i < silent->propertyListenerCount; ++i) {
        LC32AudioPropertyListener listener = silent->propertyListeners[i];
        if(listener.property != property || listener.proc != proc ||
           (matchUserData && listener.userData != userData))
            silent->propertyListeners[remaining++] = listener;
    }
    silent->propertyListenerCount = remaining;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitRemovePropertyListener(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitPropertyListenerProc proc) {
    return LC32RemovePropertyListener(unit, property, proc, NULL, NO);
}

OSStatus AudioUnitRemovePropertyListenerWithUserData(AudioUnit unit,
        AudioUnitPropertyID property, AudioUnitPropertyListenerProc proc, void *userData) {
    return LC32RemovePropertyListener(unit, property, proc, userData, YES);
}

// Snapshot under the unit lock; guest callbacks may query properties, remove
// themselves, or dispose the unit. No native thread invokes ARM32 pointers.
static void LC32AudioNotifyProperty(LC32SilentAudioUnit *unit,
        AudioUnitPropertyID property, AudioUnitScope scope, AudioUnitElement element) {
    pthread_mutex_lock(&unit->mutex);
    size_t count = unit->propertyListenerCount;
    LC32AudioPropertyListener *snapshot = count ? malloc(count * sizeof(*snapshot)) : NULL;
    if(snapshot) memcpy(snapshot, unit->propertyListeners, count * sizeof(*snapshot));
    LC32SilentAudioRetain(unit);
    pthread_mutex_unlock(&unit->mutex);
    if(snapshot) {
        for(size_t i = 0; i < count; ++i) {
            pthread_mutex_lock(&unit->mutex);
            BOOL disposed = unit->disposed;
            pthread_mutex_unlock(&unit->mutex);
            if(disposed) break;
            if(snapshot[i].property == property)
                snapshot[i].proc(snapshot[i].userData, (AudioUnit)unit, property, scope, element);
        }
        free(snapshot);
    }
    LC32SilentAudioRelease(unit);
}

OSStatus AudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID property,
        AudioUnitScope scope, AudioUnitElement element, const void *data, UInt32 size) {
    OSStatus result = LC32AudioUnitSetProperty(unit, property, scope, element, data, size);
    if(result == noErr) LC32AudioNotifyProperty((LC32SilentAudioUnit *)unit, property, scope, element);
    return result;
}

OSStatus AudioUnitGetProperty(AudioUnit inUnit, AudioUnitPropertyID inID,
                              AudioUnitScope inScope,
                              AudioUnitElement inElement,
                              void *outData, UInt32 *ioDataSize) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !ioDataSize || (*ioDataSize && !outData))
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(inID == kAudioUnitProperty_MaximumFramesPerSlice &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = silent->maxFramesPerSlice
            ? silent->maxFramesPerSlice : LC32SilentAudioMaximumFrames;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioOutputUnitProperty_IsRunning &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = __atomic_load_n(
            &silent->started, __ATOMIC_ACQUIRE) != 0;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioOutputUnitProperty_EnableIO &&
       inElement <= 1 &&
       (inScope == kAudioUnitScope_Input ||
        inScope == kAudioUnitScope_Output)) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = inElement == 1
            ? silent->ioEnableInput : silent->ioEnableOutput;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_ShouldAllocateBuffer && inElement <= 1) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = inElement == 1
            ? silent->shouldAllocateBufferInput
            : silent->shouldAllocateBufferOutput;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_SampleRate && inElement <= 1) {
        const UInt32 required = sizeof(Float64);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(Float64 *)outData = inElement == 1 && silent->inputFormat.mSampleRate > 0.0
            ? silent->inputFormat.mSampleRate
            : (silent->sampleRate > 0.0 ? silent->sampleRate : 44100.0);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioOutputUnitProperty_SetInputCallback && inElement <= 1) {
        const UInt32 required = sizeof(silent->inputCallback);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        memcpy(outData, &silent->inputCallback, required);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_StreamFormat && inElement == 1 &&
       (inScope == kAudioUnitScope_Input ||
        inScope == kAudioUnitScope_Output)) {
        const UInt32 required = sizeof(silent->inputFormat);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        memcpy(outData, &silent->inputFormat, required);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kAudioUnitProperty_StreamFormat && inElement == 0 &&
       (inScope == kAudioUnitScope_Input ||
        inScope == kAudioUnitScope_Output)) {
        const UInt32 required = sizeof(silent->format);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        memcpy(outData, &silent->format, required);
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if((silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
        silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) &&
       inID == kAudioUnitProperty_ElementCount &&
       inScope == kAudioUnitScope_Input && inElement == 0) {
        const UInt32 required = sizeof(UInt32);
        if(*ioDataSize < required) {
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return kAudio_ParamError;
        }
        *(UInt32 *)outData = silent->mixerInputBusCount;
        *ioDataSize = required;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }

    if((silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
        silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) &&
       inID == kAudioUnitProperty_StreamFormat) {
        const AudioStreamBasicDescription *format = NULL;
        if(inScope == kAudioUnitScope_Input &&
                inElement < silent->mixerInputBusCount) {
            format = &silent->mixerInputFormats[inElement];
        } else if(inScope == kAudioUnitScope_Output && inElement == 0) {
            format = &silent->format;
        }
        if(format) {
            const UInt32 required = sizeof(*format);
            if(*ioDataSize < required) {
                *ioDataSize = required;
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, format, required);
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }

    if((silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
        silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) &&
       inID == kAudioUnitProperty_SampleRate) {
        const AudioStreamBasicDescription *format = NULL;
        if(inScope == kAudioUnitScope_Input &&
                inElement < silent->mixerInputBusCount) {
            format = &silent->mixerInputFormats[inElement];
        } else if((inScope == kAudioUnitScope_Output ||
                   inScope == kAudioUnitScope_Global) && inElement == 0) {
            format = &silent->format;
        }
        if(format) {
            const UInt32 required = sizeof(Float64);
            if(*ioDataSize < required) {
                *ioDataSize = required;
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, &format->mSampleRate, required);
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }

    if((silent->kind == LC32SilentAudioUnitKindAUConverter ||
        silent->kind == LC32SilentAudioUnitKindMusicDevice) &&
       inID == kAudioUnitProperty_StreamFormat && inElement == 0) {
        const AudioStreamBasicDescription *format = NULL;
        if(inScope == kAudioUnitScope_Input) {
            format = &silent->mixerInputFormats[0];
        } else if(inScope == kAudioUnitScope_Output) {
            format = &silent->format;
        }
        if(format) {
            const UInt32 required = sizeof(*format);
            if(*ioDataSize < required) {
                *ioDataSize = required;
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, format, required);
            *ioDataSize = required;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidProperty;
}

static BOOL LC32SilentAudioMixerParameterIsValid(
        AudioUnitParameterID parameter, AudioUnitParameterValue value) {
    if(!isfinite(value)) return NO;
    switch(parameter) {
        case k3DMixerParam_Azimuth:
            return value >= -180.0f && value <= 180.0f;
        case k3DMixerParam_Elevation:
            return value >= -90.0f && value <= 90.0f;
        case k3DMixerParam_Distance:
            return value >= 0.0f && value <= 10000.0f;
        case k3DMixerParam_Gain:
            return value >= -120.0f && value <= 20.0f;
        case k3DMixerParam_PlaybackRate:
            return value >= 0.5f && value <= 2.0f;
        case k3DMixerParam_Enable:
            return value >= 0.0f && value <= 1.0f;
    }
    return parameter < LC32SilentAudioMixerParameterCount;
}

OSStatus AudioUnitSetParameter(AudioUnit inUnit,
                               AudioUnitParameterID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement,
                               AudioUnitParameterValue inValue,
                               UInt32 inBufferOffsetInFrames) {
    (void)inBufferOffsetInFrames;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kHALOutputParam_Volume &&
       inScope == kAudioUnitScope_Global && inElement == 0 &&
       isfinite(inValue) && inValue >= 0.0f && inValue <= 1.0f) {
        silent->outputVolume = inValue;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindMultiChannelMixer &&
       isfinite(inValue)) {
        if(inID == kMultiChannelMixerParam_Volume &&
           inValue >= 0.0f && inValue <= 10.0f) {
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                silent->mixerParameters[inElement]
                    [kMultiChannelMixerParam_Volume] = inValue;
                silent->mixerLinearGains[inElement] = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                silent->outputVolume = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inID == kMultiChannelMixerParam_Enable &&
                  inValue >= 0.0f && inValue <= 1.0f) {
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                silent->mixerEnable[inElement] = inValue;
                silent->mixerParameters[inElement]
                    [kMultiChannelMixerParam_Enable] = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                silent->outputEnable = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inID == kMultiChannelMixerParam_Pan &&
                  inValue >= -1.0f && inValue <= 1.0f &&
                  inScope == kAudioUnitScope_Input &&
                  inElement < silent->mixerInputBusCount) {
            silent->mixerPan[inElement] = inValue;
            silent->mixerParameters[inElement]
                [kMultiChannelMixerParam_Pan] = inValue;
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_InvalidParameter;
    }
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer &&
       inScope == kAudioUnitScope_Input &&
       inElement < silent->mixerInputBusCount &&
       inID < LC32SilentAudioMixerParameterCount &&
       LC32SilentAudioMixerParameterIsValid(inID, inValue)) {
        silent->mixerParameters[inElement][inID] = inValue;
        if(inID == k3DMixerParam_Gain) {
            silent->mixerLinearGains[inElement] =
                powf(10.0f, inValue / 20.0f);
        }
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->isEffectOrPitch && isfinite(inValue)) {
        for(size_t i = 0; i < silent->extraParamCount; ++i) {
            LC32SilentAudioParamEntry *entry = &silent->extraParams[i];
            if(entry->id == inID && entry->scope == inScope &&
               entry->element == inElement) {
                entry->value = inValue;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        if(silent->extraParamCount < SIZE_MAX / sizeof(*silent->extraParams)) {
            LC32SilentAudioParamEntry *grown = realloc(silent->extraParams,
                (silent->extraParamCount + 1) * sizeof(*grown));
            if(!grown) {
                pthread_mutex_unlock(&silent->mutex);
                return kAudio_MemFullError;
            }
            silent->extraParams = grown;
            grown[silent->extraParamCount++] = (LC32SilentAudioParamEntry){
                .id = inID,
                .scope = inScope,
                .element = inElement,
                .value = inValue,
            };
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitGetParameter(AudioUnit inUnit,
                               AudioUnitParameterID inID,
                               AudioUnitScope inScope,
                               AudioUnitElement inElement,
                               AudioUnitParameterValue *outValue) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !outValue) return kAudio_ParamError;

    pthread_mutex_lock(&silent->mutex);
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inID == kHALOutputParam_Volume &&
       inScope == kAudioUnitScope_Global && inElement == 0) {
        *outValue = silent->outputVolume;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) {
        if(inID == kMultiChannelMixerParam_Volume) {
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                *outValue = silent->mixerLinearGains[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                *outValue = silent->outputVolume;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inID == kMultiChannelMixerParam_Enable) {
            if(inScope == kAudioUnitScope_Input &&
               inElement < silent->mixerInputBusCount) {
                *outValue = silent->mixerEnable[inElement];
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
            if(inScope == kAudioUnitScope_Output && inElement == 0) {
                *outValue = silent->outputEnable;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        } else if(inID == kMultiChannelMixerParam_Pan &&
                  inScope == kAudioUnitScope_Input &&
                  inElement < silent->mixerInputBusCount) {
            *outValue = silent->mixerPan[inElement];
            pthread_mutex_unlock(&silent->mutex);
            return noErr;
        }
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_InvalidParameter;
    }
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer &&
       inScope == kAudioUnitScope_Input &&
       inElement < silent->mixerInputBusCount &&
       inID < LC32SilentAudioMixerParameterCount) {
        *outValue = silent->mixerParameters[inElement][inID];
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->isEffectOrPitch) {
        for(size_t i = 0; i < silent->extraParamCount; ++i) {
            const LC32SilentAudioParamEntry *entry = &silent->extraParams[i];
            if(entry->id == inID && entry->scope == inScope &&
               entry->element == inElement) {
                *outValue = entry->value;
                pthread_mutex_unlock(&silent->mutex);
                return noErr;
            }
        }
        *outValue = (inID == 0 &&
            (silent->component == (AudioComponent)&LC32SilentVarispeedComponent ||
             silent->component == (AudioComponent)&LC32SilentNewTimePitchComponent))
            ? 1.0f : 0.0f;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    pthread_mutex_unlock(&silent->mutex);
    return kAudioUnitErr_InvalidParameter;
}

OSStatus AudioUnitAddRenderNotify(AudioUnit inUnit,
                                  AURenderCallback inProc,
                                  void *inProcUserData) {
    if(!inUnit || !inProc) return kAudio_ParamError;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return noErr;

    pthread_mutex_lock(&silent->mutex);
    if(silent->renderNotifyCount ==
            SIZE_MAX / sizeof(*silent->renderNotifies)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_MemFullError;
    }
    const size_t newCount = silent->renderNotifyCount + 1;
    LC32SilentAudioRenderNotify *notifies = realloc(
        silent->renderNotifies, newCount * sizeof(*notifies));
    if(!notifies) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_MemFullError;
    }
    silent->renderNotifies = notifies;
    notifies[silent->renderNotifyCount] =
        (LC32SilentAudioRenderNotify){
            .proc = inProc,
            .userData = inProcUserData,
        };
    silent->renderNotifyCount = newCount;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitRemoveRenderNotify(AudioUnit inUnit,
                                     AURenderCallback inProc,
                                     void *inProcUserData) {
    if(!inUnit || !inProc) return kAudio_ParamError;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return noErr;

    pthread_mutex_lock(&silent->mutex);
    size_t index = 0;
    while(index < silent->renderNotifyCount &&
          (silent->renderNotifies[index].proc != inProc ||
           silent->renderNotifies[index].userData != inProcUserData)) {
        ++index;
    }
    if(index == silent->renderNotifyCount) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudio_ParamError;
    }
    --silent->renderNotifyCount;
    if(index < silent->renderNotifyCount) {
        memmove(&silent->renderNotifies[index],
            &silent->renderNotifies[index + 1],
            (silent->renderNotifyCount - index) *
                sizeof(*silent->renderNotifies));
    }
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitInitialize(AudioUnit inUnit) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(silent->initialized) {
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
       silent->kind == LC32SilentAudioUnitKindMultiChannelMixer ||
       silent->kind == LC32SilentAudioUnitKindAUConverter ||
       silent->kind == LC32SilentAudioUnitKindMusicDevice) {
        silent->initialized = YES;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->kind != LC32SilentAudioUnitKindRemoteIO ||
       (!silent->renderCallback.inputProc &&
        !silent->connectedMixer) ||
       !LC32SilentAudioFormatIsValid(&silent->format)) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_InvalidPropertyValue;
    }
    const OSStatus status = LC32SilentAudioPrepareThreadLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->initialized = YES;
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus AudioUnitUninitialize(AudioUnit inUnit) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent) return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
       silent->kind == LC32SilentAudioUnitKindMultiChannelMixer ||
       silent->kind == LC32SilentAudioUnitKindAUConverter ||
       silent->kind == LC32SilentAudioUnitKindMusicDevice) {
        silent->initialized = NO;
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    BOOL wasRunning = __atomic_load_n(&silent->started, __ATOMIC_ACQUIRE) != 0;
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    if(status != noErr) {
        pthread_mutex_unlock(&silent->mutex);
        return status;
    }
    silent->initialized = NO;
    pthread_mutex_unlock(&silent->mutex);
    if(wasRunning)
        LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return noErr;
}

OSStatus AudioOutputUnitStart(AudioUnit ci) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(ci);
    if(!silent || silent->kind != LC32SilentAudioUnitKindRemoteIO)
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    if(!silent->initialized) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_Uninitialized;
    }
    if(__atomic_load_n(&silent->started, __ATOMIC_ACQUIRE)) {
        pthread_mutex_unlock(&silent->mutex);
        return noErr;
    }
    if(silent->joiningRenderThread) {
        pthread_mutex_unlock(&silent->mutex);
        return kAudioUnitErr_CannotDoInCurrentContext;
    }
    if(!silent->renderThreadJoinable) {
        const OSStatus status = LC32SilentAudioPrepareThreadLocked(silent);
        if(status != noErr) {
            pthread_mutex_unlock(&silent->mutex);
            return status;
        }
    }

    uint32_t hostOutputToken = 0;
    const OSStatus outputStatus = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpRemoteIOOutputStart,
        LC32_AUDIO_U32((uintptr_t)&silent->format),
        LC32_AUDIO_U32(silent->renderFrames),
        LC32_AUDIO_U32((uintptr_t)&hostOutputToken));
    if(outputStatus == noErr && hostOutputToken) {
        __atomic_store_n(&silent->hostOutputToken, hostOutputToken,
            __ATOMIC_RELEASE);
        __atomic_store_n(&silent->hostOutputHealthy, 1,
            __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
        fprintf(stderr,
            "LC32: RemoteIO host output started: token=0x%x frames=%u\n",
            hostOutputToken, silent->renderFrames);
#endif
    } else {
        /* Native Simulator audio can be unavailable (for example status
         * -66628 with no route). Preserve the compatibility pump so FMOD's
         * mixer and game-side timing continue even when output is silent. */
        if(hostOutputToken) {
            (void)LC32_AUDIO_CALL(LC32AudioToolboxOpRemoteIOOutputStop,
                LC32_AUDIO_U32(hostOutputToken));
        }
        __atomic_store_n(&silent->hostOutputToken, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&silent->hostOutputHealthy, 0,
            __ATOMIC_RELEASE);
#if LC32_TRACE_AUDIO_OUTPUT
        fprintf(stderr,
            "LC32: RemoteIO host output unavailable; using silent pacing "
            "(status=%d token=0x%x)\n", (int)outputStatus,
            hostOutputToken);
#endif
    }
    __atomic_store_n(&silent->started, 1, __ATOMIC_RELEASE);
    pthread_mutex_unlock(&silent->mutex);
    LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return noErr;
}

OSStatus AudioOutputUnitStop(AudioUnit ci) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(ci);
    if(!silent || silent->kind != LC32SilentAudioUnitKindRemoteIO)
        return kAudio_ParamError;
    pthread_mutex_lock(&silent->mutex);
    BOOL wasRunning = __atomic_load_n(&silent->started, __ATOMIC_ACQUIRE) != 0;
    const OSStatus status = LC32SilentAudioStopLocked(silent);
    pthread_mutex_unlock(&silent->mutex);
    if(status == noErr && wasRunning)
        LC32AudioNotifyProperty(silent, kAudioOutputUnitProperty_IsRunning, kAudioUnitScope_Global, 0);
    return status;
}

OSStatus AudioUnitRender(AudioUnit inUnit,
                         AudioUnitRenderActionFlags *ioActionFlags,
                         const AudioTimeStamp *inTimeStamp,
                         UInt32 inOutputBusNumber,
                         UInt32 inNumberFrames,
                         AudioBufferList *ioData) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(!silent || !ioData || ioData->mNumberBuffers > 64) {
        return kAudio_ParamError;
    }
    for(UInt32 index = 0; index < ioData->mNumberBuffers; ++index) {
        AudioBuffer *buffer = &ioData->mBuffers[index];
        if(buffer->mData && buffer->mDataByteSize)
            memset(buffer->mData, 0, buffer->mDataByteSize);
    }
    AudioUnitRenderActionFlags localFlags = ioActionFlags ? *ioActionFlags : 0;
    AudioTimeStamp localTimeStamp = {0};
    if(inTimeStamp) localTimeStamp = *inTimeStamp;
    if(silent->kind == LC32SilentAudioUnitKindRemoteIO &&
       inOutputBusNumber == 1) {
        localFlags |= kAudioUnitRenderAction_OutputIsSilence;
        if(ioActionFlags) *ioActionFlags = localFlags;
        return noErr;
    }
    const OSStatus status = LC32SilentAudioPullFromUnit(
        silent, &localFlags, &localTimeStamp, inOutputBusNumber,
        inNumberFrames, ioData, 0);
    if(ioActionFlags) *ioActionFlags = localFlags;
    return status;
}

OSStatus AudioConverterNew(
        const AudioStreamBasicDescription *inSourceFormat,
        const AudioStreamBasicDescription *inDestinationFormat,
        AudioConverterRef *outAudioConverter) {
    if(!outAudioConverter) return kAudio_ParamError;
    *outAudioConverter = NULL;
    if(!inSourceFormat || !inDestinationFormat)
        return kAudio_ParamError;
    uint32_t token = 0;
    const OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterNew,
        LC32_AUDIO_U32((uintptr_t)inSourceFormat),
        LC32_AUDIO_U32((uintptr_t)inDestinationFormat),
        LC32_AUDIO_U32((uintptr_t)&token));
    if(status == noErr && token)
        *outAudioConverter = (AudioConverterRef)(uintptr_t)token;
    return status;
}

OSStatus AudioConverterDispose(AudioConverterRef inAudioConverter) {
    if(!inAudioConverter) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterDispose,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter));
}

OSStatus AudioConverterReset(AudioConverterRef inAudioConverter) {
    if(!inAudioConverter) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterReset,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter));
}

OSStatus AudioConverterFillComplexBuffer(
        AudioConverterRef inAudioConverter,
        AudioConverterComplexInputDataProc inInputDataProc,
        void *inInputDataProcUserData,
        UInt32 *ioOutputDataPacketSize,
        AudioBufferList *outOutputData,
        AudioStreamPacketDescription *outPacketDescription) {
    if(!inAudioConverter || !inInputDataProc ||
       !ioOutputDataPacketSize || !outOutputData) {
        return kAudio_ParamError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterFillComplexBuffer,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32((uintptr_t)inInputDataProc),
        LC32_AUDIO_U32((uintptr_t)inInputDataProcUserData),
        LC32_AUDIO_U32((uintptr_t)ioOutputDataPacketSize),
        LC32_AUDIO_U32((uintptr_t)outOutputData),
        LC32_AUDIO_U32((uintptr_t)outPacketDescription));
}

OSStatus AudioQueueFlush(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueFlush,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueReset(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueReset,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueSetOfflineRenderFormat(
        AudioQueueRef inAQ,
        const AudioStreamBasicDescription *inFormat,
        const AudioChannelLayout *inLayout) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetOfflineRenderFormat,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inLayout));
}

OSStatus AudioQueueOfflineRender(AudioQueueRef inAQ,
                                 const AudioTimeStamp *inTimestamp,
                                 AudioQueueBufferRef ioBuffer,
                                 UInt32 inNumberFrames) {
    if(!inAQ || !ioBuffer || !inTimestamp) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueOfflineRender,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimestamp),
        LC32_AUDIO_U32((uintptr_t)ioBuffer), LC32_AUDIO_U32(inNumberFrames));
}

static uint32_t LC32NextSystemSoundID = 0x7F000000u;

static BOOL LC32IsFallbackSystemSoundID(SystemSoundID soundID) {
    return (uint32_t)soundID >= 0x7F000000u;
}

static SystemSoundID LC32AllocateFallbackSystemSoundID(void) {
    return (SystemSoundID)__atomic_fetch_add(
        &LC32NextSystemSoundID, 1u, __ATOMIC_RELAXED);
}

static void LC32AudioServicesInvokeCompletion(
        uint32_t callbackAddress, SystemSoundID soundID, void *clientData) {
    if(!callbackAddress) return;
    AudioServicesSystemSoundCompletionProc callback =
        (AudioServicesSystemSoundCompletionProc)(uintptr_t)callbackAddress;
    callback(soundID, clientData);
}

OSStatus AudioServicesAddSystemSoundCompletion(
        SystemSoundID inSystemSoundID, CFRunLoopRef inRunLoop,
        CFStringRef inRunLoopMode,
        AudioServicesSystemSoundCompletionProc inCompletionRoutine,
        void *inClientData) {
    if(!inCompletionRoutine) return kAudio_ParamError;
    if(LC32IsFallbackSystemSoundID(inSystemSoundID)) return noErr;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesAddSystemSoundCompletion,
        LC32_AUDIO_U32(inSystemSoundID),
        inRunLoop ? [(id)inRunLoop host_self] : 0,
        inRunLoopMode ? [(id)inRunLoopMode host_self] : 0,
        LC32_AUDIO_U32((uintptr_t)inCompletionRoutine),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioServicesInvokeCompletion),
        LC32_AUDIO_U32((uintptr_t)inClientData));
}

void AudioServicesRemoveSystemSoundCompletion(SystemSoundID inSystemSoundID) {
    if(LC32IsFallbackSystemSoundID(inSystemSoundID)) return;
    (void)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesRemoveSystemSoundCompletion,
        LC32_AUDIO_U32(inSystemSoundID));
}

OSStatus AudioServicesCreateSystemSoundID(CFURLRef inFileURL, SystemSoundID *outSystemSoundID) {
    if(!outSystemSoundID) return kAudio_ParamError;
    *outSystemSoundID = 0;
    if(!inFileURL) {
        *outSystemSoundID = LC32AllocateFallbackSystemSoundID();
        return noErr;
    }
    pthread_once(&LC32AudioToolboxDispatcherOnce,
        LC32AudioToolboxResolveDispatcher);
    if(!LC32AudioToolboxDispatcherAddress) {
        *outSystemSoundID = LC32AllocateFallbackSystemSoundID();
        return noErr;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesCreateSystemSoundID,
        [(id)inFileURL host_self],
        LC32_AUDIO_U32((uintptr_t)outSystemSoundID));
}

OSStatus AudioServicesDisposeSystemSoundID(SystemSoundID inSystemSoundID) {
    if(LC32IsFallbackSystemSoundID(inSystemSoundID)) return noErr;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesDisposeSystemSoundID,
        LC32_AUDIO_U32(inSystemSoundID));
}

void AudioServicesPlaySystemSound(SystemSoundID inSystemSoundID) {
    if(LC32IsFallbackSystemSoundID(inSystemSoundID)) return;
    (void)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesPlaySystemSound,
        LC32_AUDIO_U32(inSystemSoundID));
}

void AudioServicesPlayAlertSound(SystemSoundID inSystemSoundID) {
    if(LC32IsFallbackSystemSoundID(inSystemSoundID)) return;
    (void)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesPlayAlertSound,
        LC32_AUDIO_U32(inSystemSoundID));
}

OSStatus AudioQueueAddPropertyListener(AudioQueueRef inAQ, AudioQueuePropertyID inID, AudioQueuePropertyListenerProc inProc, void * inUserData) {
    if(!inAQ || !inProc) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueAddPropertyListener,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokePropertyListener),
        LC32_AUDIO_U32((uintptr_t)inUserData));
}

static BOOL LC32AudioServicesSpecifierIsFallback(
        UInt32 inSpecifierSize, const void *inSpecifier) {
    if(inSpecifierSize != sizeof(SystemSoundID) || !inSpecifier) return NO;
    SystemSoundID soundID = 0;
    memcpy(&soundID, inSpecifier, sizeof(soundID));
    return LC32IsFallbackSystemSoundID(soundID);
}

OSStatus AudioServicesGetPropertyInfo(AudioServicesPropertyID inPropertyID,
                                      UInt32 inSpecifierSize,
                                      const void *inSpecifier,
                                      UInt32 *outPropertyDataSize,
                                      Boolean *outWritable) {
    if(inSpecifierSize && !inSpecifier) return kAudio_ParamError;
    if(LC32AudioServicesSpecifierIsFallback(inSpecifierSize, inSpecifier)) {
        if(inPropertyID == kAudioServicesPropertyIsUISound ||
           inPropertyID == kAudioServicesPropertyCompletePlaybackIfAppDies) {
            if(outPropertyDataSize) *outPropertyDataSize = sizeof(UInt32);
            if(outWritable) *outWritable = true;
            return noErr;
        }
        return kAudioServicesUnsupportedPropertyError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesGetPropertyInfo,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)outPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outWritable));
}

OSStatus AudioServicesGetProperty(AudioServicesPropertyID inPropertyID,
                                  UInt32 inSpecifierSize,
                                  const void *inSpecifier,
                                  UInt32 *ioPropertyDataSize,
                                  void *outPropertyData) {
    if(!ioPropertyDataSize || (inSpecifierSize && !inSpecifier)) {
        return kAudio_ParamError;
    }
    if(LC32AudioServicesSpecifierIsFallback(inSpecifierSize, inSpecifier)) {
        if(inPropertyID != kAudioServicesPropertyIsUISound &&
           inPropertyID != kAudioServicesPropertyCompletePlaybackIfAppDies) {
            return kAudioServicesUnsupportedPropertyError;
        }
        const UInt32 needed = sizeof(UInt32);
        if(*ioPropertyDataSize < needed) {
            *ioPropertyDataSize = needed;
            return kAudioServicesBadPropertySizeError;
        }
        if(!outPropertyData) return kAudio_ParamError;
        const UInt32 value =
            (inPropertyID == kAudioServicesPropertyIsUISound) ? 1u : 0u;
        memcpy(outPropertyData, &value, sizeof(value));
        *ioPropertyDataSize = needed;
        return noErr;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesGetProperty,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)ioPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioServicesSetProperty(AudioServicesPropertyID inPropertyID,
                                  UInt32 inSpecifierSize,
                                  const void *inSpecifier,
                                  UInt32 inPropertyDataSize,
                                  const void *inPropertyData) {
    if((inSpecifierSize && !inSpecifier) ||
       (inPropertyDataSize && !inPropertyData)) {
        return kAudio_ParamError;
    }
    if(LC32AudioServicesSpecifierIsFallback(inSpecifierSize, inSpecifier)) {
        if(inPropertyID == kAudioServicesPropertyIsUISound ||
           inPropertyID == kAudioServicesPropertyCompletePlaybackIfAppDies) {
            return noErr;
        }
        return kAudioServicesUnsupportedPropertyError;
    }
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioServicesSetProperty,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32(inPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)inPropertyData));
}

OSStatus AudioQueueAllocateBuffer(AudioQueueRef inAQ, UInt32 inBufferByteSize, AudioQueueBufferRef * outBuffer) {
    return AudioQueueAllocateBufferWithPacketDescriptions(
        inAQ, inBufferByteSize, 0, outBuffer);
}

OSStatus AudioQueueAllocateBufferWithPacketDescriptions(
        AudioQueueRef inAQ, UInt32 inBufferByteSize,
        UInt32 inNumberPacketDescriptions,
        AudioQueueBufferRef *outBuffer) {
    if(outBuffer) *outBuffer = NULL;
    if(!inAQ || !outBuffer) return kAudio_ParamError;
    if(inBufferByteSize > LC32AudioQueueMaximumAllocationBytes)
        return kAudio_ParamError;
    if(inNumberPacketDescriptions >
            SIZE_MAX / sizeof(AudioStreamPacketDescription)) {
        return kAudio_ParamError;
    }

    const size_t packetBytes = (size_t)inNumberPacketDescriptions *
        sizeof(AudioStreamPacketDescription);
    if(packetBytes > LC32AudioQueueMaximumAllocationBytes)
        return kAudio_ParamError;
    if(sizeof(LC32GuestAudioQueueAllocation) > SIZE_MAX - 7u)
        return kAudio_ParamError;
    const size_t dataOffset = LC32AudioQueueAlign8(
        sizeof(LC32GuestAudioQueueAllocation));
    if((size_t)inBufferByteSize > SIZE_MAX - dataOffset)
        return kAudio_ParamError;
    const size_t unalignedPacketOffset =
        dataOffset + (size_t)inBufferByteSize;
    if(unalignedPacketOffset > SIZE_MAX - 7u) return kAudio_ParamError;
    const size_t packetOffset =
        LC32AudioQueueAlign8(unalignedPacketOffset);
    if(packetOffset > LC32AudioQueueMaximumAllocationBytes ||
       packetBytes > LC32AudioQueueMaximumAllocationBytes - packetOffset) {
        return kAudio_ParamError;
    }

    LC32GuestAudioQueueAllocation *allocation =
        calloc(1, packetOffset + packetBytes);
    if(!allocation) return kAudio_MemFullError;
    allocation->queue = inAQ;
    allocation->buffer.audioDataBytesCapacity = inBufferByteSize;
    allocation->buffer.audioData =
        (uint32_t)(uintptr_t)((uint8_t *)allocation + dataOffset);
    allocation->buffer.packetDescriptionCapacity =
        inNumberPacketDescriptions;
    allocation->buffer.packetDescriptions = inNumberPacketDescriptions
        ? (uint32_t)(uintptr_t)((uint8_t *)allocation + packetOffset) : 0;
    allocation->callbackStorage.packetDescriptions =
        allocation->buffer.packetDescriptions;

    LC32GuestAudioQueueLifecycle *lifecycle =
        LC32AudioQueueAcquireLifecycle(inAQ);
    if(!lifecycle) {
        free(allocation);
        return kAudio_ParamError;
    }

    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueAllocateBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inBufferByteSize),
        LC32_AUDIO_U32(inNumberPacketDescriptions),
        LC32_AUDIO_U32((uintptr_t)&allocation->buffer),
        LC32_AUDIO_U32(allocation->buffer.audioData),
        LC32_AUDIO_U32(allocation->buffer.packetDescriptions),
        LC32_AUDIO_U32((uintptr_t)&allocation->callbackStorage));
    if(status != noErr) {
        LC32AudioQueueReleaseLifecycle(lifecycle);
        free(allocation);
        return status;
    }
    LC32AudioQueueTrackAllocation(allocation);
    *outBuffer = (AudioQueueBufferRef)&allocation->buffer;
    LC32AudioQueueReleaseLifecycle(lifecycle);
    return noErr;
}

OSStatus AudioQueueDispose(AudioQueueRef inAQ, Boolean inImmediate) {
    if(!inAQ) return kAudio_ParamError;
    LC32GuestAudioQueueLifecycle *lifecycle =
        LC32AudioQueueAcquireLifecycle(inAQ);
    if(!lifecycle) return kAudio_ParamError;

    /* Do not hold this mutex while a control thread waits for a callback to
     * leave the native queue. A callback is allowed to reenter AudioQueue APIs;
     * mark the lifecycle first so those calls fail instead of deadlocking on
     * the disposing thread. Keep the users reference until the result has been
     * applied so the lifecycle itself cannot disappear while unlocked. */
    lifecycle->disposing = YES;
    pthread_mutex_unlock(&lifecycle->mutex);

    uint32_t terminal = 0;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDispose,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inImmediate),
        LC32_AUDIO_U32((uintptr_t)&terminal),
        LC32_AUDIO_U32((uintptr_t)
            &LC32AudioQueueReleaseDeferredAllocations));

    pthread_mutex_lock(&lifecycle->mutex);
    if(terminal != LC32AudioQueueDisposeTerminalNone) {
        if(terminal == LC32AudioQueueDisposeTerminalReleaseMirrors)
            LC32AudioQueueReleaseAllocations(inAQ);
        LC32AudioQueueRemoveLifecycleLocked(lifecycle);
    } else {
        lifecycle->disposing = NO;
    }
    LC32AudioQueueReleaseLifecycle(lifecycle);
    return status;
}

OSStatus AudioQueueEnqueueBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer, UInt32 inNumPacketDescs, const AudioStreamPacketDescription * inPacketDescs) {
    if(!inAQ || !inBuffer || (inNumPacketDescs && !inPacketDescs))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueEnqueueBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer),
        LC32_AUDIO_U32(inNumPacketDescs),
        LC32_AUDIO_U32((uintptr_t)inPacketDescs));
}

OSStatus AudioQueueFreeBuffer(AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    if(!inAQ || !inBuffer) return kAudio_ParamError;
    pthread_mutex_lock(&LC32AudioQueueAllocationsMutex);
    LC32GuestAudioQueueAllocation **cursor = &LC32AudioQueueAllocations;
    while(*cursor && ((AudioQueueBufferRef)&(*cursor)->buffer != inBuffer ||
            (*cursor)->queue != inAQ)) {
        cursor = &(*cursor)->next;
    }
    LC32GuestAudioQueueAllocation *allocation = *cursor;
    if(!allocation) {
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
        return kAudioQueueErr_InvalidBuffer;
    }
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueFreeBuffer,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer));
    if(status == noErr) {
        *cursor = allocation->next;
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
        free(allocation);
    } else {
        pthread_mutex_unlock(&LC32AudioQueueAllocationsMutex);
    }
    return status;
}

OSStatus AudioQueueGetProperty(AudioQueueRef inAQ, AudioQueuePropertyID inID, void * outData, UInt32 * ioDataSize) {
    if(!inAQ || !ioDataSize || (*ioDataSize && !outData))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetProperty,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)outData),
        LC32_AUDIO_U32((uintptr_t)ioDataSize));
}

OSStatus AudioQueueGetPropertySize(AudioQueueRef inAQ,
        AudioQueuePropertyID inID, UInt32 *outDataSize) {
    if(!inAQ || !outDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetPropertySize,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)outDataSize));
}

OSStatus AudioQueueNewInput(const AudioStreamBasicDescription * inFormat, AudioQueueInputCallback inCallbackProc, void * inUserData, CFRunLoopRef inCallbackRunLoop, CFStringRef inCallbackRunLoopMode, UInt32 inFlags, AudioQueueRef * outAQ) {
    if(outAQ) *outAQ = NULL;
    if(!inFormat || !inCallbackProc || !outAQ) return kAudio_ParamError;
    AudioQueueRef queue = NULL;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueNewInput,
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inCallbackProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokeInputCallback),
        LC32_AUDIO_U32((uintptr_t)inUserData),
        inCallbackRunLoop ? [(id)inCallbackRunLoop host_self] : 0,
        inCallbackRunLoopMode ? [(id)inCallbackRunLoopMode host_self] : 0,
        LC32_AUDIO_U32(inFlags),
        LC32_AUDIO_U32((uintptr_t)&queue));
    if(status != noErr) return status;
    if(!queue || !LC32AudioQueueCreateLifecycle(queue)) {
        uint32_t terminal = 0;
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueDispose,
            LC32_AUDIO_U32((uintptr_t)queue), LC32_AUDIO_U32(YES),
            LC32_AUDIO_U32((uintptr_t)&terminal),
            LC32_AUDIO_U32((uintptr_t)
                &LC32AudioQueueReleaseDeferredAllocations));
        return kAudio_MemFullError;
    }
    *outAQ = queue;
    return noErr;
}

OSStatus AudioQueueNewOutput(
        const AudioStreamBasicDescription *inFormat,
        AudioQueueOutputCallback inCallbackProc, void *inUserData,
        CFRunLoopRef inCallbackRunLoop,
        CFStringRef inCallbackRunLoopMode, UInt32 inFlags,
        AudioQueueRef *outAQ) {
    if(outAQ) *outAQ = NULL;
    if(!inFormat || !inCallbackProc || !outAQ) return kAudio_ParamError;
    AudioQueueRef queue = NULL;
    OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueNewOutput,
        LC32_AUDIO_U32((uintptr_t)inFormat),
        LC32_AUDIO_U32((uintptr_t)inCallbackProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioQueueInvokeOutputCallback),
        LC32_AUDIO_U32((uintptr_t)inUserData),
        inCallbackRunLoop ? [(id)inCallbackRunLoop host_self] : 0,
        inCallbackRunLoopMode ? [(id)inCallbackRunLoopMode host_self] : 0,
        LC32_AUDIO_U32(inFlags),
        LC32_AUDIO_U32((uintptr_t)&queue));
    if(status != noErr) return status;
    if(!queue || !LC32AudioQueueCreateLifecycle(queue)) {
        uint32_t terminal = 0;
        (void)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioQueueDispose,
            LC32_AUDIO_U32((uintptr_t)queue), LC32_AUDIO_U32(YES),
            LC32_AUDIO_U32((uintptr_t)&terminal),
            LC32_AUDIO_U32((uintptr_t)
                &LC32AudioQueueReleaseDeferredAllocations));
        return kAudio_MemFullError;
    }
    *outAQ = queue;
    return noErr;
}

OSStatus AudioQueuePause(AudioQueueRef inAQ) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueuePause,
        LC32_AUDIO_U32((uintptr_t)inAQ));
}

OSStatus AudioQueueSetProperty(AudioQueueRef inAQ, AudioQueuePropertyID inID, const void * inData, UInt32 inDataSize) {
    if(!inAQ || (inDataSize && !inData)) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetProperty,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inData), LC32_AUDIO_U32(inDataSize));
}

OSStatus AudioQueueStart(AudioQueueRef inAQ, const AudioTimeStamp * inStartTime) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueStart,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inStartTime));
}

OSStatus AudioQueueStop(AudioQueueRef inAQ, Boolean inImmediate) {
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueStop,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inImmediate));
}

OSStatus AudioQueueDeviceGetCurrentTime(
        AudioQueueRef inAQ, AudioTimeStamp *outTimeStamp) {
    if(outTimeStamp) memset(outTimeStamp, 0, sizeof(*outTimeStamp));
    if(!inAQ || !outTimeStamp) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceGetCurrentTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)outTimeStamp));
}

OSStatus AudioQueueCreateTimeline(AudioQueueRef inAQ,
                                  AudioQueueTimelineRef *outTimeline) {
    if(outTimeline) *outTimeline = NULL;
    if(!inAQ || !outTimeline) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueCreateTimeline,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)outTimeline));
}

OSStatus AudioQueueDeviceTranslateTime(AudioQueueRef inAQ,
        const AudioTimeStamp *inTime, AudioTimeStamp *outTime) {
    if(!inAQ || !inTime || !outTime) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceTranslateTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTime),
        LC32_AUDIO_U32((uintptr_t)outTime));
}

OSStatus AudioQueueDeviceGetNearestStartTime(AudioQueueRef inAQ,
        AudioTimeStamp *ioRequestedStartTime, UInt32 inFlags) {
    if(!inAQ || !ioRequestedStartTime) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDeviceGetNearestStartTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)ioRequestedStartTime),
        LC32_AUDIO_U32(inFlags));
}

OSStatus AudioQueueDisposeTimeline(AudioQueueRef inAQ,
                                   AudioQueueTimelineRef inTimeline) {
    if(!inAQ || !inTimeline) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueDisposeTimeline,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimeline));
}

OSStatus AudioQueueGetCurrentTime(
        AudioQueueRef inAQ, AudioQueueTimelineRef inTimeline,
        AudioTimeStamp *outTimeStamp,
        Boolean *outTimelineDiscontinuity) {
    if(outTimeStamp) memset(outTimeStamp, 0, sizeof(*outTimeStamp));
    if(outTimelineDiscontinuity) *outTimelineDiscontinuity = false;
    if(!inAQ || (!outTimeStamp && !outTimelineDiscontinuity))
        return kAudio_ParamError;
    if(!inTimeline && outTimelineDiscontinuity)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetCurrentTime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inTimeline),
        LC32_AUDIO_U32((uintptr_t)outTimeStamp),
        LC32_AUDIO_U32((uintptr_t)outTimelineDiscontinuity));
}

OSStatus AudioQueueEnqueueBufferWithParameters(
        AudioQueueRef inAQ, AudioQueueBufferRef inBuffer,
        UInt32 inNumPacketDescs,
        const AudioStreamPacketDescription *inPacketDescs,
        UInt32 inTrimFramesAtStart, UInt32 inTrimFramesAtEnd,
        UInt32 inNumParamValues,
        const AudioQueueParameterEvent *inParamValues,
        const AudioTimeStamp *inStartTime,
        AudioTimeStamp *outActualStartTime) {
    if(!inAQ || !inBuffer || (inNumParamValues && !inParamValues))
        return kAudio_ParamError;
    const LC32AudioQueueEnqueueParameters parameters = {
        inTrimFramesAtStart, inTrimFramesAtEnd, inNumParamValues,
        (uint32_t)(uintptr_t)inParamValues, (uint32_t)(uintptr_t)inStartTime,
        (uint32_t)(uintptr_t)outActualStartTime,
    };
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueEnqueueBufferWithParameters,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32((uintptr_t)inBuffer), LC32_AUDIO_U32(inNumPacketDescs),
        LC32_AUDIO_U32((uintptr_t)inPacketDescs),
        LC32_AUDIO_U32((uintptr_t)&parameters));
}

OSStatus AudioQueuePrime(AudioQueueRef inAQ,
                         UInt32 inNumberOfFramesToPrepare,
                         UInt32 *outNumberOfFramesPrepared) {
    if(outNumberOfFramesPrepared) *outNumberOfFramesPrepared = 0;
    if(!inAQ) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueuePrime,
        LC32_AUDIO_U32((uintptr_t)inAQ),
        LC32_AUDIO_U32(inNumberOfFramesToPrepare),
        LC32_AUDIO_U32((uintptr_t)outNumberOfFramesPrepared));
}

OSStatus AudioQueueRemovePropertyListener(
        AudioQueueRef inAQ, AudioQueuePropertyID inID,
        AudioQueuePropertyListenerProc inProc, void *inUserData) {
    if(!inAQ || !inProc) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueRemovePropertyListener,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)inUserData));
}

OSStatus AudioQueueSetParameter(AudioQueueRef inAQ,
                                AudioQueueParameterID inParamID,
                                AudioQueueParameterValue inValue) {
    if(!inAQ) return kAudio_ParamError;
    union {
        AudioQueueParameterValue value;
        uint32_t bits;
    } representation = { .value = inValue };
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueSetParameter,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inParamID),
        LC32_AUDIO_U32(representation.bits));
}

OSStatus AudioQueueGetParameter(AudioQueueRef inAQ,
        AudioQueueParameterID inParamID, AudioQueueParameterValue *outValue) {
    if(!inAQ || !outValue) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioQueueGetParameter,
        LC32_AUDIO_U32((uintptr_t)inAQ), LC32_AUDIO_U32(inParamID),
        LC32_AUDIO_U32((uintptr_t)outValue));
}

static void LC32AudioSessionInvokeInterruption(uint32_t callbackAddress,
                                               void *clientData,
                                               uint32_t interruptionState) {
    if(!callbackAddress) return;
    AudioSessionInterruptionListener callback =
        (AudioSessionInterruptionListener)(uintptr_t)callbackAddress;
    callback(clientData, interruptionState);
}

static void LC32AudioSessionInvokePropertyListener(uint32_t callbackAddress,
                                                   void *clientData,
                                                   uint32_t propertyID,
                                                   uint32_t reason) {
    if(!callbackAddress) return;
    AudioSessionPropertyListener callback =
        (AudioSessionPropertyListener)(uintptr_t)callbackAddress;
    if((AudioSessionPropertyID)propertyID ==
            kAudioSessionProperty_AudioRouteChange) {
        SInt32 reasonValue = (SInt32)reason;
        CFNumberRef reasonNumber = CFNumberCreate(
            kCFAllocatorDefault, kCFNumberSInt32Type, &reasonValue);
        const void *keys[1] = { kAudioSession_RouteChangeKey_Reason };
        const void *values[1] = { reasonNumber };
        CFDictionaryRef dict = reasonNumber
            ? CFDictionaryCreate(kCFAllocatorDefault, keys, values, 1,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks)
            : CFDictionaryCreate(kCFAllocatorDefault, NULL, NULL, 0,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks);
        callback(clientData, (AudioSessionPropertyID)propertyID,
            (UInt32)sizeof(CFDictionaryRef), dict ? (const void *)&dict : NULL);
        if(dict) CFRelease(dict);
        if(reasonNumber) CFRelease(reasonNumber);
        return;
    }
    callback(clientData, (AudioSessionPropertyID)propertyID, 0, NULL);
}

OSStatus AudioSessionInitialize(CFRunLoopRef inRunLoop, CFStringRef inRunLoopMode, AudioSessionInterruptionListener inInterruptionListener, void * inClientData) {
    (void)inRunLoop;
    (void)inRunLoopMode;
    if(inInterruptionListener) {
        (void)LC32_AUDIO_CALL(
            LC32AudioToolboxOpAudioSessionSetInterruptionListener,
            LC32_AUDIO_U32((uintptr_t)inInterruptionListener),
            LC32_AUDIO_U32((uintptr_t)&LC32AudioSessionInvokeInterruption),
            LC32_AUDIO_U32((uintptr_t)inClientData));
    }
    return noErr;
}
OSStatus AudioSessionSetActive(Boolean active) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionSetActive,
        LC32_AUDIO_U32(active != false));
}

OSStatus AudioSessionSetActiveWithFlags(Boolean active, UInt32 inFlags) {
    (void)inFlags;
    return AudioSessionSetActive(active);
}

OSStatus AudioSessionSetProperty(AudioSessionPropertyID inID, UInt32 inDataSize, const void * inData) {
    if(inDataSize && !inData) return kAudio_ParamError;
    const OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionSetProperty,
        LC32_AUDIO_U32(inID), LC32_AUDIO_U32(inDataSize),
        LC32_AUDIO_U32((uintptr_t)inData));
    if(status == noErr &&
       inID == kAudioSessionProperty_PreferredHardwareIOBufferDuration &&
       inDataSize == sizeof(Float32)) {
        uint32_t durationBits;
        memcpy(&durationBits, inData, sizeof(durationBits));
        __atomic_store_n(&LC32PreferredIOBufferDurationBits, durationBits,
            __ATOMIC_RELEASE);
    }
    return status;
}

OSStatus AudioSessionAddPropertyListener(
        AudioSessionPropertyID inID,
        AudioSessionPropertyListener inProc,
        void *inClientData) {
    if(!inProc) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionAddPropertyListener,
        LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)&LC32AudioSessionInvokePropertyListener),
        LC32_AUDIO_U32((uintptr_t)inClientData));
}

OSStatus AudioSessionRemovePropertyListener(AudioSessionPropertyID inID) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionRemovePropertyListener,
        LC32_AUDIO_U32(inID), 0, 0, 0);
}

OSStatus AudioSessionRemovePropertyListenerWithUserData(
        AudioSessionPropertyID inID,
        AudioSessionPropertyListener inProc,
        void *inClientData) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionRemovePropertyListener,
        LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)inProc),
        LC32_AUDIO_U32((uintptr_t)inClientData),
        1);
}

OSStatus AudioSessionGetProperty(AudioSessionPropertyID property,
                                 UInt32 *ioDataSize,
                                 void *outData) {
    if(!ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionGetProperty,
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus AudioSessionGetPropertySize(AudioSessionPropertyID inID,
                                     UInt32 *outDataSize) {
    if(!outDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioSessionGetPropertySize,
        LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32((uintptr_t)outDataSize));
}

#pragma mark Audio File Services

OSStatus AudioFileCreateWithURL(
        CFURLRef fileURL,
        AudioFileTypeID fileType,
        const AudioStreamBasicDescription *format,
        AudioFileFlags flags,
        AudioFileID *outAudioFile) {
    if(!fileURL || !format || !outAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileCreateWithURL,
        [(id)fileURL host_self], LC32_AUDIO_U32(fileType),
        LC32_AUDIO_U32((uintptr_t)format), LC32_AUDIO_U32(flags),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileOpenURL(CFURLRef fileURL,
                          AudioFilePermissions permissions,
                          AudioFileTypeID fileTypeHint,
                          AudioFileID *outAudioFile) {
    if(!fileURL || !outAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileOpenURL,
        [(id)fileURL host_self], LC32_AUDIO_U32(permissions),
        LC32_AUDIO_U32(fileTypeHint),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileOpenWithCallbacks(
        void *clientData, AudioFile_ReadProc readFunction,
        AudioFile_WriteProc writeFunction,
        AudioFile_GetSizeProc getSizeFunction,
        AudioFile_SetSizeProc setSizeFunction,
        AudioFileTypeID fileTypeHint, AudioFileID *outAudioFile) {
    if(outAudioFile) *outAudioFile = NULL;
    if(!readFunction || !getSizeFunction || !outAudioFile)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileOpenWithCallbacks,
        LC32_AUDIO_U32((uintptr_t)clientData),
        LC32_AUDIO_U32((uintptr_t)readFunction),
        LC32_AUDIO_U32((uintptr_t)writeFunction),
        LC32_AUDIO_U32((uintptr_t)getSizeFunction),
        LC32_AUDIO_U32((uintptr_t)setSizeFunction),
        LC32_AUDIO_U32(fileTypeHint),
        LC32_AUDIO_U32((uintptr_t)outAudioFile));
}

OSStatus AudioFileGetProperty(AudioFileID audioFile,
                              AudioFilePropertyID property,
                              UInt32 *ioDataSize,
                              void *outData) {
    if(!audioFile || !ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetProperty,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus AudioFileGetPropertyInfo(AudioFileID audioFile,
                                  AudioFilePropertyID property,
                                  UInt32 *outDataSize,
                                  UInt32 *isWritable) {
    if(!audioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)audioFile),
        LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)outDataSize),
        LC32_AUDIO_U32((uintptr_t)isWritable));
}

OSStatus AudioFileGetGlobalInfoSize(AudioFilePropertyID inPropertyID,
                                    UInt32 inSpecifierSize,
                                    void *inSpecifier,
                                    UInt32 *outDataSize) {
    if(!outDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetGlobalInfoSize,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)outDataSize));
}

OSStatus AudioFileGetGlobalInfo(AudioFilePropertyID inPropertyID,
                                UInt32 inSpecifierSize,
                                void *inSpecifier,
                                UInt32 *ioDataSize,
                                void *outPropertyData) {
    if(!ioDataSize || !outPropertyData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileGetGlobalInfo,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioFileReadBytes(AudioFileID audioFile,
                            Boolean useCache,
                            SInt64 startingByte,
                            UInt32 *ioNumBytes,
                            void *outBuffer) {
    if(!audioFile || !ioNumBytes) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadBytes,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        (uint64_t)startingByte,
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileReadPackets(
        AudioFileID audioFile,
        Boolean useCache,
        UInt32 *outNumBytes,
        AudioStreamPacketDescription *outPacketDescriptions,
        SInt64 startingPacket,
        UInt32 *ioNumPackets,
        void *outBuffer) {
    if(!audioFile || !outNumBytes || !ioNumPackets)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadPackets,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        LC32_AUDIO_U32((uintptr_t)outNumBytes),
        LC32_AUDIO_U32((uintptr_t)outPacketDescriptions),
        (uint64_t)startingPacket,
        LC32_AUDIO_U32((uintptr_t)ioNumPackets),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileReadPacketData(
        AudioFileID audioFile, Boolean useCache,
        UInt32 *ioNumBytes,
        AudioStreamPacketDescription *outPacketDescriptions,
        SInt64 startingPacket, UInt32 *ioNumPackets,
        void *outBuffer) {
    if(!audioFile || !ioNumBytes || !ioNumPackets)
        return kAudio_ParamError;
    if(*ioNumBytes && !outBuffer) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileReadPacketData,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)outPacketDescriptions),
        (uint64_t)startingPacket,
        LC32_AUDIO_U32((uintptr_t)ioNumPackets),
        LC32_AUDIO_U32((uintptr_t)outBuffer));
}

OSStatus AudioFileWriteBytes(AudioFileID audioFile,
                             Boolean useCache,
                             SInt64 startingByte,
                             UInt32 *ioNumBytes,
                             const void *inBuffer) {
    if(!audioFile || !ioNumBytes) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileWriteBytes,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(useCache),
        (uint64_t)startingByte,
        LC32_AUDIO_U32((uintptr_t)ioNumBytes),
        LC32_AUDIO_U32((uintptr_t)inBuffer));
}

OSStatus AudioFileClose(AudioFileID audioFile) {
    if(!audioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileClose,
        LC32_AUDIO_U32((uintptr_t)audioFile));
}

#pragma mark Audio File Stream Services

OSStatus AudioFileStreamOpen(void *clientData,
        AudioFileStream_PropertyListenerProc propertyListener,
        AudioFileStream_PacketsProc packetsProc, AudioFileTypeID hint,
        AudioFileStreamID *outStream) {
    if(outStream) *outStream = NULL;
    if(!propertyListener || !packetsProc || !outStream)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamOpen,
        LC32_AUDIO_U32((uintptr_t)clientData),
        LC32_AUDIO_U32((uintptr_t)propertyListener),
        LC32_AUDIO_U32((uintptr_t)packetsProc), LC32_AUDIO_U32(hint),
        LC32_AUDIO_U32((uintptr_t)outStream));
}

OSStatus AudioFileStreamParseBytes(AudioFileStreamID stream, UInt32 size,
        const void *bytes, AudioFileStreamParseFlags flags) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamParseBytes,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(size),
        LC32_AUDIO_U32((uintptr_t)bytes), LC32_AUDIO_U32(flags));
}

OSStatus AudioFileStreamGetPropertyInfo(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 *size, Boolean *writable) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)size),
        LC32_AUDIO_U32((uintptr_t)writable));
}

OSStatus AudioFileStreamGetProperty(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 *size, void *data) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamGetProperty,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)size), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus AudioFileStreamSeek(AudioFileStreamID stream, SInt64 packetOffset,
        SInt64 *byteOffset, AudioFileStreamSeekFlags *flags) {
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamSeek,
        LC32_AUDIO_U32((uintptr_t)stream), (uint64_t)packetOffset,
        LC32_AUDIO_U32((uintptr_t)byteOffset),
        LC32_AUDIO_U32((uintptr_t)flags));
}

OSStatus AudioFileStreamSetProperty(AudioFileStreamID stream,
        AudioFileStreamPropertyID property, UInt32 size, const void *data) {
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileStreamSetProperty,
        LC32_AUDIO_U32((uintptr_t)stream), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32(size), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus AudioFileStreamClose(AudioFileStreamID stream) {
    return (OSStatus)LC32_AUDIO_CALL(LC32AudioToolboxOpAudioFileStreamClose,
        LC32_AUDIO_U32((uintptr_t)stream));
}

#pragma mark Extended Audio File Services

OSStatus ExtAudioFileOpenURL(CFURLRef url, ExtAudioFileRef *outFile) {
    if(!url || !outFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileOpenURL,
        [(id)url host_self], LC32_AUDIO_U32((uintptr_t)outFile));
}

OSStatus ExtAudioFileCreateWithURL(
        CFURLRef inURL,
        AudioFileTypeID inFileType,
        const AudioStreamBasicDescription *inStreamDesc,
        const AudioChannelLayout *inChannelLayout,
        UInt32 inFlags,
        ExtAudioFileRef *outExtAudioFile) {
    if(!inURL || !inStreamDesc || !outExtAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileCreateWithURL,
        [(id)inURL host_self],
        LC32_AUDIO_U32(inFileType),
        LC32_AUDIO_U32((uintptr_t)inStreamDesc),
        LC32_AUDIO_U32((uintptr_t)inChannelLayout),
        LC32_AUDIO_U32(inFlags),
        LC32_AUDIO_U32((uintptr_t)outExtAudioFile));
}

OSStatus ExtAudioFileWrite(ExtAudioFileRef inExtAudioFile,
                           UInt32 inNumberFrames,
                           const AudioBufferList *ioData) {
    if(!inExtAudioFile || !ioData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileWrite,
        LC32_AUDIO_U32((uintptr_t)inExtAudioFile),
        LC32_AUDIO_U32(inNumberFrames),
        LC32_AUDIO_U32((uintptr_t)ioData));
}

OSStatus ExtAudioFileWriteAsync(ExtAudioFileRef inExtAudioFile,
                                UInt32 inNumberFrames,
                                const AudioBufferList *ioData) {
    if(!inExtAudioFile || !ioData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileWriteAsync,
        LC32_AUDIO_U32((uintptr_t)inExtAudioFile),
        LC32_AUDIO_U32(inNumberFrames),
        LC32_AUDIO_U32((uintptr_t)ioData));
}

OSStatus ExtAudioFileWrapAudioFileID(AudioFileID audioFile,
                                    Boolean forWriting,
                                    ExtAudioFileRef *outFile) {
    if(!audioFile || !outFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileWrapAudioFileID,
        LC32_AUDIO_U32((uintptr_t)audioFile), LC32_AUDIO_U32(forWriting),
        LC32_AUDIO_U32((uintptr_t)outFile));
}

OSStatus ExtAudioFileDispose(ExtAudioFileRef file) {
    if(!file) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileDispose,
        LC32_AUDIO_U32((uintptr_t)file));
}

OSStatus ExtAudioFileGetProperty(ExtAudioFileRef file,
                                 ExtAudioFilePropertyID property,
                                 UInt32 *ioDataSize,
                                 void *outData) {
    if(!file || !ioDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileGetProperty,
        LC32_AUDIO_U32((uintptr_t)file), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32((uintptr_t)ioDataSize),
        LC32_AUDIO_U32((uintptr_t)outData));
}

OSStatus ExtAudioFileSetProperty(ExtAudioFileRef file,
                                 ExtAudioFilePropertyID property,
                                 UInt32 dataSize,
                                 const void *data) {
    if(!file || (dataSize && !data)) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileSetProperty,
        LC32_AUDIO_U32((uintptr_t)file), LC32_AUDIO_U32(property),
        LC32_AUDIO_U32(dataSize), LC32_AUDIO_U32((uintptr_t)data));
}

OSStatus ExtAudioFileRead(ExtAudioFileRef file,
                          UInt32 *ioNumberFrames,
                          AudioBufferList *ioData) {
    if(!file || !ioNumberFrames || !ioData) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileRead,
        LC32_AUDIO_U32((uintptr_t)file),
        LC32_AUDIO_U32((uintptr_t)ioNumberFrames),
        LC32_AUDIO_U32((uintptr_t)ioData));
}

OSStatus ExtAudioFileSeek(ExtAudioFileRef file, SInt64 frameOffset) {
    if(!file) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileSeek,
        LC32_AUDIO_U32((uintptr_t)file),
        (uint64_t)frameOffset);
}

#pragma mark Wave 6 AudioToolbox additions

OSStatus AudioConverterNewSpecific(
        const AudioStreamBasicDescription *inSourceFormat,
        const AudioStreamBasicDescription *inDestinationFormat,
        UInt32 inNumberClassDescriptions,
        const AudioClassDescription *inClassDescriptions,
        AudioConverterRef *outAudioConverter) {
    if(!outAudioConverter) return kAudio_ParamError;
    *outAudioConverter = NULL;
    if(!inSourceFormat || !inDestinationFormat ||
       (inNumberClassDescriptions && !inClassDescriptions))
        return kAudio_ParamError;
    uint32_t token = 0;
    const OSStatus status = (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterNewSpecific,
        LC32_AUDIO_U32((uintptr_t)inSourceFormat),
        LC32_AUDIO_U32((uintptr_t)inDestinationFormat),
        LC32_AUDIO_U32(inNumberClassDescriptions),
        LC32_AUDIO_U32((uintptr_t)inClassDescriptions),
        LC32_AUDIO_U32((uintptr_t)&token));
    if(status == noErr && token)
        *outAudioConverter = (AudioConverterRef)(uintptr_t)token;
    return status;
}

OSStatus AudioConverterGetPropertyInfo(AudioConverterRef inAudioConverter,
                                       AudioConverterPropertyID inPropertyID,
                                       UInt32 *outSize,
                                       Boolean *outWritable) {
    if(!inAudioConverter) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32((uintptr_t)outSize),
        LC32_AUDIO_U32((uintptr_t)outWritable));
}

OSStatus AudioConverterGetProperty(AudioConverterRef inAudioConverter,
                                   AudioConverterPropertyID inPropertyID,
                                   UInt32 *ioPropertyDataSize,
                                   void *outPropertyData) {
    if(!inAudioConverter || !ioPropertyDataSize) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterGetProperty,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32((uintptr_t)ioPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioConverterSetProperty(AudioConverterRef inAudioConverter,
                                   AudioConverterPropertyID inPropertyID,
                                   UInt32 inPropertyDataSize,
                                   const void *inPropertyData) {
    if(!inAudioConverter || (inPropertyDataSize && !inPropertyData))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterSetProperty,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)inPropertyData));
}

OSStatus AudioConverterConvertBuffer(AudioConverterRef inAudioConverter,
                                     UInt32 inInputDataSize,
                                     const void *inInputData,
                                     UInt32 *ioOutputDataSize,
                                     void *outOutputData) {
    if(!inAudioConverter || !ioOutputDataSize ||
       (inInputDataSize && !inInputData) ||
       (*ioOutputDataSize && !outOutputData))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterConvertBuffer,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inInputDataSize),
        LC32_AUDIO_U32((uintptr_t)inInputData),
        LC32_AUDIO_U32((uintptr_t)ioOutputDataSize),
        LC32_AUDIO_U32((uintptr_t)outOutputData));
}

OSStatus AudioConverterConvertComplexBuffer(AudioConverterRef inAudioConverter,
                                            UInt32 inNumberPCMFrames,
                                            const AudioBufferList *inInputData,
                                            AudioBufferList *outOutputData) {
    if(!inAudioConverter || !inInputData || !outOutputData)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioConverterConvertComplexBuffer,
        LC32_AUDIO_U32((uintptr_t)inAudioConverter),
        LC32_AUDIO_U32(inNumberPCMFrames),
        LC32_AUDIO_U32((uintptr_t)inInputData),
        LC32_AUDIO_U32((uintptr_t)outOutputData));
}

OSStatus AudioFormatGetPropertyInfo(AudioFormatPropertyID inPropertyID,
                                    UInt32 inSpecifierSize,
                                    const void *inSpecifier,
                                    UInt32 *outPropertyDataSize) {
    if((inSpecifierSize && !inSpecifier) || !outPropertyDataSize)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFormatGetPropertyInfo,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)outPropertyDataSize));
}

OSStatus AudioFormatGetProperty(AudioFormatPropertyID inPropertyID,
                                UInt32 inSpecifierSize,
                                const void *inSpecifier,
                                UInt32 *ioPropertyDataSize,
                                void *outPropertyData) {
    if((inSpecifierSize && !inSpecifier) || !ioPropertyDataSize)
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFormatGetProperty,
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inSpecifierSize),
        LC32_AUDIO_U32((uintptr_t)inSpecifier),
        LC32_AUDIO_U32((uintptr_t)ioPropertyDataSize),
        LC32_AUDIO_U32((uintptr_t)outPropertyData));
}

OSStatus AudioUnitGetPropertyInfo(AudioUnit inUnit,
                                  AudioUnitPropertyID inID,
                                  AudioUnitScope inScope,
                                  AudioUnitElement inElement,
                                  UInt32 *outDataSize,
                                  Boolean *outWritable) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(silent) {
        UInt32 size = 0;
        Boolean writable = false;
        OSStatus status = kAudioUnitErr_InvalidProperty;
        if(inID == kAudioUnitProperty_MaximumFramesPerSlice &&
           inScope == kAudioUnitScope_Global && inElement == 0) {
            size = sizeof(UInt32);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_StreamFormat) {
            size = sizeof(AudioStreamBasicDescription);
            writable = true;
            status = noErr;
        } else if(inID == kAudioOutputUnitProperty_IsRunning &&
                  silent->kind == LC32SilentAudioUnitKindRemoteIO &&
                  inScope == kAudioUnitScope_Global && inElement == 0) {
            size = sizeof(UInt32);
            writable = false;
            status = noErr;
        } else if(inID == kAudioOutputUnitProperty_EnableIO &&
                  silent->kind == LC32SilentAudioUnitKindRemoteIO &&
                  inElement <= 1) {
            size = sizeof(UInt32);
            writable = true;
            status = noErr;
        } else if(inID == kAudioOutputUnitProperty_SetInputCallback &&
                  silent->kind == LC32SilentAudioUnitKindRemoteIO &&
                  inElement <= 1) {
            size = sizeof(AURenderCallbackStruct);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_SampleRate &&
                  silent->kind == LC32SilentAudioUnitKindRemoteIO &&
                  inElement <= 1) {
            size = sizeof(Float64);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_ShouldAllocateBuffer &&
                  silent->kind == LC32SilentAudioUnitKindRemoteIO &&
                  inElement <= 1) {
            size = sizeof(UInt32);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_ElementCount &&
                  (silent->kind == LC32SilentAudioUnitKindSpatialMixer ||
                   silent->kind == LC32SilentAudioUnitKindMultiChannelMixer) &&
                  inScope == kAudioUnitScope_Input && inElement == 0) {
            size = sizeof(UInt32);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_SetRenderCallback) {
            size = sizeof(AURenderCallbackStruct);
            writable = true;
            status = noErr;
        } else if(inID == kAudioUnitProperty_MakeConnection) {
            size = sizeof(AudioUnitConnection);
            writable = true;
            status = noErr;
        }
        if(status == noErr) {
            if(outDataSize) *outDataSize = size;
            if(outWritable) *outWritable = writable;
        }
        return status;
    }
    if(!inUnit) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioUnitGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)inUnit),
        LC32_AUDIO_U32(inID),
        LC32_AUDIO_U32(inScope),
        LC32_AUDIO_U32(inElement),
        LC32_AUDIO_U32((uintptr_t)outDataSize),
        LC32_AUDIO_U32((uintptr_t)outWritable));
}

OSStatus AudioUnitReset(AudioUnit inUnit, AudioUnitScope inScope,
                        AudioUnitElement inElement) {
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle(inUnit);
    if(silent) return noErr;
    if(!inUnit) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioUnitReset,
        LC32_AUDIO_U32((uintptr_t)inUnit),
        LC32_AUDIO_U32(inScope),
        LC32_AUDIO_U32(inElement));
}

OSStatus ExtAudioFileGetPropertyInfo(ExtAudioFileRef inExtAudioFile,
                                     ExtAudioFilePropertyID inPropertyID,
                                     UInt32 *outSize,
                                     Boolean *outWritable) {
    if(!inExtAudioFile) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileGetPropertyInfo,
        LC32_AUDIO_U32((uintptr_t)inExtAudioFile),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32((uintptr_t)outSize),
        LC32_AUDIO_U32((uintptr_t)outWritable));
}

OSStatus ExtAudioFileTell(ExtAudioFileRef inExtAudioFile,
                          SInt64 *outFrameOffset) {
    if(!inExtAudioFile || !outFrameOffset) return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpExtAudioFileTell,
        LC32_AUDIO_U32((uintptr_t)inExtAudioFile),
        LC32_AUDIO_U32((uintptr_t)outFrameOffset));
}

OSStatus AudioFileSetProperty(AudioFileID inAudioFile,
                              AudioFilePropertyID inPropertyID,
                              UInt32 inDataSize,
                              const void *inPropertyData) {
    if(!inAudioFile || (inDataSize && !inPropertyData))
        return kAudio_ParamError;
    return (OSStatus)LC32_AUDIO_CALL(
        LC32AudioToolboxOpAudioFileSetProperty,
        LC32_AUDIO_U32((uintptr_t)inAudioFile),
        LC32_AUDIO_U32(inPropertyID),
        LC32_AUDIO_U32(inDataSize),
        LC32_AUDIO_U32((uintptr_t)inPropertyData));
}

#pragma mark Wave 7 MIDI MusicPlayer / MusicSequence / MusicDevice API

enum {
    LC32MusicPlayerMagic = 0x4d504c59u,       /* "MPLY" */
    LC32MusicSequenceMagic = 0x4d534551u,     /* "MSEQ" */
    LC32MusicTrackMagic = 0x4d54524bu,        /* "MTRK" */
    LC32MusicEventIteratorMagic = 0x4d455654u /* "MEVT" */
};

typedef struct {
    MusicTimeStamp timeStamp;
    MusicEventType eventType;
    void *data;
    UInt32 dataSize;
} LC32MusicEvent;

typedef struct {
    UInt32 propertyID;
    void *data;
    UInt32 dataSize;
} LC32MusicTrackProperty;

typedef struct LC32MusicTrackState {
    uint32_t magic;
    struct LC32MusicSequenceState *sequence;
    LC32MusicEvent *events;
    size_t eventCount;
    size_t eventCapacity;
    LC32MusicTrackProperty *properties;
    size_t propertyCount;
    pthread_mutex_t mutex;
} LC32MusicTrackState;

typedef struct LC32MusicSequenceState {
    uint32_t magic;
    AUGraph graph;
    LC32MusicTrackState *tempoTrack;
    LC32MusicTrackState **tracks;
    size_t trackCount;
    size_t trackCapacity;
    tml_message *tmlMessages;
    unsigned int tmlDurationMs;
    pthread_mutex_t mutex;
} LC32MusicSequenceState;

typedef struct {
    uint32_t magic;
    LC32MusicSequenceState *sequence;
    Boolean isPlaying;
    MusicTimeStamp baseTime;
    double startWallSeconds;
    pthread_mutex_t mutex;
} LC32MusicPlayerState;

typedef struct {
    uint32_t magic;
    LC32MusicTrackState *track;
    size_t index;
    pthread_mutex_t mutex;
} LC32MusicEventIteratorState;

static double LC32MonotonicSeconds(void) {
    struct timespec ts = {0, 0};
    if(clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0.0;
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static LC32MusicTrackState *LC32MusicTrackCreate(
        LC32MusicSequenceState *sequence) {
    LC32MusicTrackState *track = calloc(1, sizeof(*track));
    if(!track) return NULL;
    if(pthread_mutex_init(&track->mutex, NULL) != 0) {
        free(track);
        return NULL;
    }
    track->magic = LC32MusicTrackMagic;
    track->sequence = sequence;
    return track;
}

static void LC32MusicTrackDestroy(LC32MusicTrackState *track) {
    if(!track || track->magic != LC32MusicTrackMagic) return;
    track->magic = 0;
    for(size_t i = 0; i < track->eventCount; ++i) {
        free(track->events[i].data);
    }
    free(track->events);
    for(size_t i = 0; i < track->propertyCount; ++i) {
        free(track->properties[i].data);
    }
    free(track->properties);
    pthread_mutex_destroy(&track->mutex);
    free(track);
}

static OSStatus LC32MusicTrackInsertEvent(LC32MusicTrackState *track,
                                          MusicTimeStamp inTimeStamp,
                                          MusicEventType inEventType,
                                          const void *inData,
                                          UInt32 inDataSize) {
    if(!track || track->magic != LC32MusicTrackMagic ||
       (inDataSize && !inData)) {
        return kAudio_ParamError;
    }
    void *copy = NULL;
    if(inDataSize) {
        copy = malloc(inDataSize);
        if(!copy) return kAudio_MemFullError;
        memcpy(copy, inData, inDataSize);
    }
    pthread_mutex_lock(&track->mutex);
    if(track->magic != LC32MusicTrackMagic) {
        pthread_mutex_unlock(&track->mutex);
        free(copy);
        return kAudio_ParamError;
    }
    if(track->eventCount == track->eventCapacity) {
        const size_t newCap = track->eventCapacity ? track->eventCapacity * 2 : 16;
        LC32MusicEvent *grown = realloc(
            track->events, newCap * sizeof(*grown));
        if(!grown) {
            pthread_mutex_unlock(&track->mutex);
            free(copy);
            return kAudio_MemFullError;
        }
        track->events = grown;
        track->eventCapacity = newCap;
    }
    size_t insertPos = track->eventCount;
    while(insertPos > 0 &&
          track->events[insertPos - 1].timeStamp > inTimeStamp) {
        --insertPos;
    }
    if(insertPos < track->eventCount) {
        memmove(&track->events[insertPos + 1], &track->events[insertPos],
            (track->eventCount - insertPos) * sizeof(*track->events));
    }
    track->events[insertPos] = (LC32MusicEvent){
        .timeStamp = inTimeStamp,
        .eventType = inEventType,
        .data = copy,
        .dataSize = inDataSize,
    };
    track->eventCount++;
    pthread_mutex_unlock(&track->mutex);
    return noErr;
}

static LC32MusicPlayerState *LC32MusicPlayerForHandle(MusicPlayer inPlayer) {
    LC32MusicPlayerState *player = (LC32MusicPlayerState *)(uintptr_t)inPlayer;
    return player && player->magic == LC32MusicPlayerMagic ? player : NULL;
}

static LC32MusicSequenceState *LC32MusicSequenceForHandle(
        MusicSequence inSequence) {
    LC32MusicSequenceState *seq =
        (LC32MusicSequenceState *)(uintptr_t)inSequence;
    return seq && seq->magic == LC32MusicSequenceMagic ? seq : NULL;
}

static LC32MusicTrackState *LC32MusicTrackForHandle(MusicTrack inTrack) {
    LC32MusicTrackState *track = (LC32MusicTrackState *)(uintptr_t)inTrack;
    return track && track->magic == LC32MusicTrackMagic ? track : NULL;
}

static LC32MusicEventIteratorState *LC32MusicEventIteratorForHandle(
        MusicEventIterator inIterator) {
    LC32MusicEventIteratorState *it =
        (LC32MusicEventIteratorState *)(uintptr_t)inIterator;
    return it && it->magic == LC32MusicEventIteratorMagic ? it : NULL;
}

static uint32_t LC32NextNoteInstanceID = 1;

OSStatus NewMusicPlayer(MusicPlayer *outPlayer) {
    if(!outPlayer) return kAudio_ParamError;
    *outPlayer = NULL;
    LC32MusicPlayerState *player = calloc(1, sizeof(*player));
    if(!player) return kAudio_MemFullError;
    if(pthread_mutex_init(&player->mutex, NULL) != 0) {
        free(player);
        return kAudio_MemFullError;
    }
    player->magic = LC32MusicPlayerMagic;
    *outPlayer = (MusicPlayer)(uintptr_t)player;
    return noErr;
}

OSStatus DisposeMusicPlayer(MusicPlayer inPlayer) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player) return kAudio_ParamError;
    player->magic = 0;
    pthread_mutex_destroy(&player->mutex);
    free(player);
    return noErr;
}

OSStatus MusicPlayerStart(MusicPlayer inPlayer) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    if(!player->isPlaying) {
        player->isPlaying = true;
        player->startWallSeconds = LC32MonotonicSeconds();
    }
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

static double LC32MusicPlayerAdvanceBeats(LC32MusicSequenceState *seq,
                                          MusicTimeStamp startBeat,
                                          double elapsedSeconds) {
    if(elapsedSeconds <= 0.0) return startBeat;
    if(!seq || seq->magic != LC32MusicSequenceMagic || !seq->tempoTrack) {
        return startBeat + elapsedSeconds * 2.0; /* 120 BPM default */
    }
    double currentBeat = startBeat;
    double remaining = elapsedSeconds;
    double bpm = 120.0;
    pthread_mutex_lock(&seq->tempoTrack->mutex);
    const LC32MusicEvent *events = seq->tempoTrack->events;
    const size_t count = seq->tempoTrack->eventCount;
    for(size_t i = 0; i < count && remaining > 0.0; ++i) {
        if(events[i].eventType != kMusicEventType_ExtendedTempo ||
           events[i].dataSize < sizeof(ExtendedTempoEvent) || !events[i].data) {
            continue;
        }
        const ExtendedTempoEvent *te =
            (const ExtendedTempoEvent *)events[i].data;
        if(events[i].timeStamp <= currentBeat) {
            if(te->bpm > 0.0) bpm = te->bpm;
            continue;
        }
        const double beatsToNext = events[i].timeStamp - currentBeat;
        const double secsToNext = beatsToNext * (60.0 / bpm);
        if(remaining < secsToNext) {
            currentBeat += remaining * (bpm / 60.0);
            remaining = 0.0;
            break;
        }
        currentBeat = events[i].timeStamp;
        remaining -= secsToNext;
        if(te->bpm > 0.0) bpm = te->bpm;
    }
    pthread_mutex_unlock(&seq->tempoTrack->mutex);
    if(remaining > 0.0) {
        currentBeat += remaining * (bpm / 60.0);
    }
    return currentBeat;
}

static void LC32MusicSequencePopulateFromTML(LC32MusicSequenceState *seq,
                                             tml_message *messages) {
    if(!seq || !messages) return;
    unsigned int timeLength = 0;
    int usedChannels = 0, usedPrograms = 0, totalNotesInt = 0;
    unsigned int firstNote = 0;
    tml_get_info(messages, &usedChannels, &usedPrograms, &totalNotesInt,
                 &firstNote, &timeLength);
    pthread_mutex_lock(&seq->mutex);
    if(seq->tmlMessages) tml_free(seq->tmlMessages);
    seq->tmlMessages = messages;
    seq->tmlDurationMs = timeLength;
    pthread_mutex_unlock(&seq->mutex);

    MusicTrack track = NULL;
    if(MusicSequenceNewTrack((MusicSequence)(uintptr_t)seq, &track) != noErr ||
       !track) {
        return;
    }
    double currentBeat = 0.0;
    unsigned int lastMs = 0;
    double bpm = 120.0;
    for(tml_message *msg = messages; msg; msg = msg->next) {
        if(msg->time >= lastMs) {
            const double deltaSec = (double)(msg->time - lastMs) * 1e-3;
            currentBeat += deltaSec * (bpm / 60.0);
            lastMs = msg->time;
        }
        switch(msg->type) {
            case TML_SET_TEMPO: {
                const int usPerBeat = tml_get_tempo_value(msg);
                if(usPerBeat > 0) {
                    bpm = 60000000.0 / (double)usPerBeat;
                    MusicTrackNewExtendedTempoEvent(
                        (MusicTrack)(uintptr_t)seq->tempoTrack,
                        currentBeat, bpm);
                }
                break;
            }
            case TML_NOTE_ON: {
                MIDINoteMessage note = {
                    .channel = msg->channel,
                    .note = (UInt8)msg->key,
                    .velocity = (UInt8)msg->velocity,
                    .releaseVelocity = 0,
                    .duration = 0.25f,
                };
                MusicTrackNewMIDINoteEvent(track, currentBeat, &note);
                break;
            }
            case TML_CONTROL_CHANGE: {
                MIDIChannelMessage cm = {
                    .status = (UInt8)(0xB0u | (msg->channel & 0x0Fu)),
                    .data1 = (UInt8)msg->control,
                    .data2 = (UInt8)msg->control_value,
                    .reserved = 0,
                };
                MusicTrackNewMIDIChannelEvent(track, currentBeat, &cm);
                break;
            }
            case TML_PROGRAM_CHANGE: {
                MIDIChannelMessage cm = {
                    .status = (UInt8)(0xC0u | (msg->channel & 0x0Fu)),
                    .data1 = (UInt8)msg->program,
                    .data2 = 0,
                    .reserved = 0,
                };
                MusicTrackNewMIDIChannelEvent(track, currentBeat, &cm);
                break;
            }
            default:
                break;
        }
    }
}

OSStatus MusicPlayerStop(MusicPlayer inPlayer) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    if(player->isPlaying) {
        const double elapsed = LC32MonotonicSeconds() - player->startWallSeconds;
        if(elapsed > 0.0) {
            player->baseTime = LC32MusicPlayerAdvanceBeats(
                player->sequence, player->baseTime, elapsed);
        }
        player->isPlaying = false;
    }
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

OSStatus MusicPlayerIsPlaying(MusicPlayer inPlayer, Boolean *outIsPlaying) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player || !outIsPlaying) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    *outIsPlaying = player->isPlaying;
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

OSStatus MusicPlayerSetSequence(MusicPlayer inPlayer,
                                MusicSequence inSequence) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player) return kAudio_ParamError;
    if(inSequence && !LC32MusicSequenceForHandle(inSequence)) {
        return kAudio_ParamError;
    }
    pthread_mutex_lock(&player->mutex);
    player->sequence = (LC32MusicSequenceState *)(uintptr_t)inSequence;
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

OSStatus MusicPlayerGetSequence(MusicPlayer inPlayer,
                                MusicSequence *outSequence) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player || !outSequence) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    *outSequence = (MusicSequence)(uintptr_t)player->sequence;
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

OSStatus MusicPlayerGetTime(MusicPlayer inPlayer, MusicTimeStamp *outTime) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player || !outTime) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    MusicTimeStamp time = player->baseTime;
    if(player->isPlaying) {
        const double elapsed = LC32MonotonicSeconds() - player->startWallSeconds;
        if(elapsed > 0.0) {
            time = LC32MusicPlayerAdvanceBeats(
                player->sequence, time, elapsed);
        }
    }
    pthread_mutex_unlock(&player->mutex);
    *outTime = time;
    return noErr;
}

OSStatus MusicPlayerSetTime(MusicPlayer inPlayer, MusicTimeStamp inTime) {
    LC32MusicPlayerState *player = LC32MusicPlayerForHandle(inPlayer);
    if(!player) return kAudio_ParamError;
    pthread_mutex_lock(&player->mutex);
    player->baseTime = inTime;
    if(player->isPlaying) {
        player->startWallSeconds = LC32MonotonicSeconds();
    }
    pthread_mutex_unlock(&player->mutex);
    return noErr;
}

OSStatus MusicPlayerPreroll(MusicPlayer inPlayer) {
    if(!LC32MusicPlayerForHandle(inPlayer)) return kAudio_ParamError;
    return noErr;
}

OSStatus NewMusicSequence(MusicSequence *outSequence) {
    if(!outSequence) return kAudio_ParamError;
    *outSequence = NULL;
    LC32MusicSequenceState *seq = calloc(1, sizeof(*seq));
    if(!seq) return kAudio_MemFullError;
    if(pthread_mutex_init(&seq->mutex, NULL) != 0) {
        free(seq);
        return kAudio_MemFullError;
    }
    seq->magic = LC32MusicSequenceMagic;
    seq->tempoTrack = LC32MusicTrackCreate(seq);
    if(!seq->tempoTrack) {
        pthread_mutex_destroy(&seq->mutex);
        free(seq);
        return kAudio_MemFullError;
    }
    *outSequence = (MusicSequence)(uintptr_t)seq;
    return noErr;
}

OSStatus DisposeMusicSequence(MusicSequence inSequence) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq) return kAudio_ParamError;
    seq->magic = 0;
    if(seq->tmlMessages) {
        tml_free(seq->tmlMessages);
        seq->tmlMessages = NULL;
    }
    for(size_t i = 0; i < seq->trackCount; ++i) {
        LC32MusicTrackDestroy(seq->tracks[i]);
    }
    free(seq->tracks);
    LC32MusicTrackDestroy(seq->tempoTrack);
    pthread_mutex_destroy(&seq->mutex);
    free(seq);
    return noErr;
}

OSStatus MusicSequenceFileLoad(MusicSequence inSequence,
                               CFURLRef inFileRef,
                               MusicSequenceFileTypeID inFileTypeHint,
                               MusicSequenceLoadFlags inFlags) {
    (void)inFileTypeHint;
    (void)inFlags;
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !inFileRef) {
        return kAudio_ParamError;
    }
    CFStringRef cfPath =
        CFURLCopyFileSystemPath(inFileRef, kCFURLPOSIXPathStyle);
    char pathBuf[1024] = {0};
    const BOOL gotPath = cfPath &&
        CFStringGetCString(cfPath, pathBuf, sizeof(pathBuf),
                           kCFStringEncodingUTF8);
    if(cfPath) CFRelease(cfPath);
    if(!gotPath || !pathBuf[0]) return kAudio_ParamError;
    tml_message *messages = tml_load_filename(pathBuf);
    if(messages) {
        LC32MusicSequencePopulateFromTML(seq, messages);
    }
    return noErr;
}

OSStatus MusicSequenceFileLoadData(MusicSequence inSequence,
                                   CFDataRef inData,
                                   MusicSequenceFileTypeID inFileTypeHint,
                                   MusicSequenceLoadFlags inFlags) {
    (void)inFileTypeHint;
    (void)inFlags;
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !inData) {
        return kAudio_ParamError;
    }
    const UInt8 *bytes = CFDataGetBytePtr(inData);
    const CFIndex length = CFDataGetLength(inData);
    if(bytes && length > 0 && length <= 0x7fffffff) {
        tml_message *messages = tml_load_memory(bytes, (int)length);
        if(messages) {
            LC32MusicSequencePopulateFromTML(seq, messages);
        }
    }
    return noErr;
}

OSStatus MusicSequenceSetAUGraph(MusicSequence inSequence, AUGraph inGraph) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq) return kAudio_ParamError;
    pthread_mutex_lock(&seq->mutex);
    seq->graph = inGraph;
    pthread_mutex_unlock(&seq->mutex);
    return noErr;
}

OSStatus MusicSequenceGetAUGraph(MusicSequence inSequence, AUGraph *outGraph) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !outGraph) return kAudio_ParamError;
    pthread_mutex_lock(&seq->mutex);
    *outGraph = seq->graph;
    pthread_mutex_unlock(&seq->mutex);
    return noErr;
}

OSStatus MusicSequenceNewTrack(MusicSequence inSequence,
                               MusicTrack *outTrack) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !outTrack) return kAudio_ParamError;
    *outTrack = NULL;
    LC32MusicTrackState *track = LC32MusicTrackCreate(seq);
    if(!track) return kAudio_MemFullError;
    pthread_mutex_lock(&seq->mutex);
    if(seq->trackCount == seq->trackCapacity) {
        const size_t newCap = seq->trackCapacity ? seq->trackCapacity * 2 : 8;
        LC32MusicTrackState **grown = realloc(
            seq->tracks, newCap * sizeof(*grown));
        if(!grown) {
            pthread_mutex_unlock(&seq->mutex);
            LC32MusicTrackDestroy(track);
            return kAudio_MemFullError;
        }
        seq->tracks = grown;
        seq->trackCapacity = newCap;
    }
    seq->tracks[seq->trackCount++] = track;
    pthread_mutex_unlock(&seq->mutex);
    *outTrack = (MusicTrack)(uintptr_t)track;
    return noErr;
}

OSStatus MusicSequenceDisposeTrack(MusicSequence inSequence,
                                   MusicTrack inTrack) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    LC32MusicTrackState *track = LC32MusicTrackForHandle(inTrack);
    if(!seq || !track) return kAudio_ParamError;
    pthread_mutex_lock(&seq->mutex);
    size_t found = seq->trackCount;
    for(size_t i = 0; i < seq->trackCount; ++i) {
        if(seq->tracks[i] == track) {
            found = i;
            break;
        }
    }
    if(found == seq->trackCount) {
        pthread_mutex_unlock(&seq->mutex);
        return kAudio_ParamError;
    }
    if(found + 1 < seq->trackCount) {
        memmove(&seq->tracks[found], &seq->tracks[found + 1],
            (seq->trackCount - found - 1) * sizeof(*seq->tracks));
    }
    seq->trackCount--;
    pthread_mutex_unlock(&seq->mutex);
    LC32MusicTrackDestroy(track);
    return noErr;
}

OSStatus MusicSequenceGetTrackCount(MusicSequence inSequence,
                                    UInt32 *outNumberOfTracks) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !outNumberOfTracks) return kAudio_ParamError;
    pthread_mutex_lock(&seq->mutex);
    *outNumberOfTracks = (UInt32)seq->trackCount;
    pthread_mutex_unlock(&seq->mutex);
    return noErr;
}

OSStatus MusicSequenceGetIndTrack(MusicSequence inSequence,
                                  UInt32 inTrackIndex,
                                  MusicTrack *outTrack) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !outTrack) return kAudio_ParamError;
    *outTrack = NULL;
    pthread_mutex_lock(&seq->mutex);
    if(inTrackIndex >= seq->trackCount) {
        pthread_mutex_unlock(&seq->mutex);
        return kAudio_ParamError;
    }
    *outTrack = (MusicTrack)(uintptr_t)seq->tracks[inTrackIndex];
    pthread_mutex_unlock(&seq->mutex);
    return noErr;
}

OSStatus MusicSequenceGetTempoTrack(MusicSequence inSequence,
                                    MusicTrack *outTrack) {
    LC32MusicSequenceState *seq = LC32MusicSequenceForHandle(inSequence);
    if(!seq || !outTrack) return kAudio_ParamError;
    *outTrack = (MusicTrack)(uintptr_t)seq->tempoTrack;
    return noErr;
}

OSStatus MusicTrackNewMIDINoteEvent(MusicTrack inTrack,
                                    MusicTimeStamp inTimeStamp,
                                    const MIDINoteMessage *inMessage) {
    if(!inMessage) return kAudio_ParamError;
    return LC32MusicTrackInsertEvent(
        LC32MusicTrackForHandle(inTrack),
        inTimeStamp,
        kMusicEventType_MIDINoteMessage,
        inMessage,
        (UInt32)sizeof(*inMessage));
}

OSStatus MusicTrackNewMIDIChannelEvent(MusicTrack inTrack,
                                       MusicTimeStamp inTimeStamp,
                                       const MIDIChannelMessage *inMessage) {
    if(!inMessage) return kAudio_ParamError;
    return LC32MusicTrackInsertEvent(
        LC32MusicTrackForHandle(inTrack),
        inTimeStamp,
        kMusicEventType_MIDIChannelMessage,
        inMessage,
        (UInt32)sizeof(*inMessage));
}

OSStatus MusicTrackNewExtendedTempoEvent(MusicTrack inTrack,
                                         MusicTimeStamp inTimeStamp,
                                         Float64 inBPM) {
    ExtendedTempoEvent event = { .bpm = inBPM };
    return LC32MusicTrackInsertEvent(
        LC32MusicTrackForHandle(inTrack),
        inTimeStamp,
        kMusicEventType_ExtendedTempo,
        &event,
        (UInt32)sizeof(event));
}

OSStatus MusicTrackSetProperty(MusicTrack inTrack,
                               UInt32 inPropertyID,
                               void *inData,
                               UInt32 inLength) {
    LC32MusicTrackState *track = LC32MusicTrackForHandle(inTrack);
    if(!track || (inLength && !inData)) return kAudio_ParamError;
    void *copy = NULL;
    if(inLength) {
        copy = malloc(inLength);
        if(!copy) return kAudio_MemFullError;
        memcpy(copy, inData, inLength);
    }
    pthread_mutex_lock(&track->mutex);
    for(size_t i = 0; i < track->propertyCount; ++i) {
        if(track->properties[i].propertyID == inPropertyID) {
            free(track->properties[i].data);
            track->properties[i].data = copy;
            track->properties[i].dataSize = inLength;
            pthread_mutex_unlock(&track->mutex);
            return noErr;
        }
    }
    LC32MusicTrackProperty *grown = realloc(
        track->properties, (track->propertyCount + 1) * sizeof(*grown));
    if(!grown) {
        pthread_mutex_unlock(&track->mutex);
        free(copy);
        return kAudio_MemFullError;
    }
    track->properties = grown;
    grown[track->propertyCount++] = (LC32MusicTrackProperty){
        .propertyID = inPropertyID,
        .data = copy,
        .dataSize = inLength,
    };
    pthread_mutex_unlock(&track->mutex);
    return noErr;
}

OSStatus MusicTrackGetProperty(MusicTrack inTrack,
                               UInt32 inPropertyID,
                               void *outData,
                               UInt32 *ioLength) {
    LC32MusicTrackState *track = LC32MusicTrackForHandle(inTrack);
    if(!track || !ioLength) return kAudio_ParamError;
    pthread_mutex_lock(&track->mutex);
    for(size_t i = 0; i < track->propertyCount; ++i) {
        const LC32MusicTrackProperty *prop = &track->properties[i];
        if(prop->propertyID == inPropertyID) {
            if(outData) {
                if(*ioLength < prop->dataSize) {
                    *ioLength = prop->dataSize;
                    pthread_mutex_unlock(&track->mutex);
                    return kAudio_ParamError;
                }
                if(prop->dataSize && prop->data) {
                    memcpy(outData, prop->data, prop->dataSize);
                }
            }
            *ioLength = prop->dataSize;
            pthread_mutex_unlock(&track->mutex);
            return noErr;
        }
    }
    if(inPropertyID == kSequenceTrackProperty_TrackLength) {
        MusicTimeStamp length = 0.0;
        if(track->eventCount > 0) {
            length = track->events[track->eventCount - 1].timeStamp;
        }
        if(outData) {
            if(*ioLength < sizeof(length)) {
                *ioLength = sizeof(length);
                pthread_mutex_unlock(&track->mutex);
                return kAudio_ParamError;
            }
            memcpy(outData, &length, sizeof(length));
        }
        *ioLength = sizeof(length);
        pthread_mutex_unlock(&track->mutex);
        return noErr;
    }
    pthread_mutex_unlock(&track->mutex);
    *ioLength = 0;
    return kAudio_ParamError;
}

OSStatus NewMusicEventIterator(MusicTrack inTrack,
                               MusicEventIterator *outIterator) {
    LC32MusicTrackState *track = LC32MusicTrackForHandle(inTrack);
    if(!track || !outIterator) return kAudio_ParamError;
    *outIterator = NULL;
    LC32MusicEventIteratorState *it = calloc(1, sizeof(*it));
    if(!it) return kAudio_MemFullError;
    if(pthread_mutex_init(&it->mutex, NULL) != 0) {
        free(it);
        return kAudio_MemFullError;
    }
    it->magic = LC32MusicEventIteratorMagic;
    it->track = track;
    it->index = 0;
    *outIterator = (MusicEventIterator)(uintptr_t)it;
    return noErr;
}

OSStatus DisposeMusicEventIterator(MusicEventIterator inIterator) {
    LC32MusicEventIteratorState *it = LC32MusicEventIteratorForHandle(inIterator);
    if(!it) return kAudio_ParamError;
    it->magic = 0;
    pthread_mutex_destroy(&it->mutex);
    free(it);
    return noErr;
}

OSStatus MusicEventIteratorHasCurrentEvent(MusicEventIterator inIterator,
                                           Boolean *outHasCurrentEvent) {
    LC32MusicEventIteratorState *it = LC32MusicEventIteratorForHandle(inIterator);
    if(!it || !outHasCurrentEvent) return kAudio_ParamError;
    pthread_mutex_lock(&it->mutex);
    LC32MusicTrackState *track = it->track;
    const size_t idx = it->index;
    pthread_mutex_unlock(&it->mutex);
    if(!track || track->magic != LC32MusicTrackMagic) {
        *outHasCurrentEvent = false;
        return kAudio_ParamError;
    }
    pthread_mutex_lock(&track->mutex);
    *outHasCurrentEvent = (idx < track->eventCount);
    pthread_mutex_unlock(&track->mutex);
    return noErr;
}

OSStatus MusicEventIteratorNextEvent(MusicEventIterator inIterator) {
    LC32MusicEventIteratorState *it = LC32MusicEventIteratorForHandle(inIterator);
    if(!it) return kAudio_ParamError;
    pthread_mutex_lock(&it->mutex);
    LC32MusicTrackState *track = it->track;
    if(track && track->magic == LC32MusicTrackMagic) {
        pthread_mutex_lock(&track->mutex);
        if(it->index < track->eventCount) {
            it->index++;
        }
        pthread_mutex_unlock(&track->mutex);
    }
    pthread_mutex_unlock(&it->mutex);
    return noErr;
}

OSStatus MusicEventIteratorGetEventInfo(MusicEventIterator inIterator,
                                        MusicTimeStamp *outTimeStamp,
                                        MusicEventType *outEventType,
                                        const void **outEventData,
                                        UInt32 *outEventDataSize) {
    LC32MusicEventIteratorState *it = LC32MusicEventIteratorForHandle(inIterator);
    if(!it) return kAudio_ParamError;
    pthread_mutex_lock(&it->mutex);
    LC32MusicTrackState *track = it->track;
    const size_t idx = it->index;
    pthread_mutex_unlock(&it->mutex);
    if(!track || track->magic != LC32MusicTrackMagic) return kAudio_ParamError;
    pthread_mutex_lock(&track->mutex);
    if(idx >= track->eventCount) {
        pthread_mutex_unlock(&track->mutex);
        return kAudio_ParamError;
    }
    const LC32MusicEvent *ev = &track->events[idx];
    if(outTimeStamp) *outTimeStamp = ev->timeStamp;
    if(outEventType) *outEventType = ev->eventType;
    if(outEventData) *outEventData = ev->data;
    if(outEventDataSize) *outEventDataSize = ev->dataSize;
    pthread_mutex_unlock(&track->mutex);
    return noErr;
}

OSStatus MusicDeviceMIDIEvent(MusicDeviceComponent inUnit,
                              UInt32 inStatus,
                              UInt32 inData1,
                              UInt32 inData2,
                              UInt32 inOffsetSampleFrame) {
    (void)inOffsetSampleFrame;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle((AudioUnit)inUnit);
    if(!silent) {
        return kAudio_ParamError;
    }
    pthread_mutex_lock(&silent->mutex);
    tsf *sf = silent->soundFont;
    if(sf) {
        const int cmd = (int)(inStatus & 0xF0u);
        const int ch = (int)(inStatus & 0x0Fu);
        const int d1 = (int)(inData1 & 0x7Fu);
        const int d2 = (int)(inData2 & 0x7Fu);
        switch(cmd) {
            case 0x80:
                tsf_channel_note_off(sf, ch, d1);
                break;
            case 0x90:
                if(d2 == 0) tsf_channel_note_off(sf, ch, d1);
                else tsf_channel_note_on(sf, ch, d1, (float)d2 / 127.0f);
                break;
            case 0xB0:
                tsf_channel_midi_control(sf, ch, d1, d2);
                break;
            case 0xC0:
                tsf_channel_set_presetnumber(sf, ch, d1, ch == 9);
                break;
            case 0xE0:
                tsf_channel_set_pitchwheel(sf, ch, (d2 << 7) | d1);
                break;
            default:
                break;
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

OSStatus MusicDeviceSysEx(MusicDeviceComponent inUnit,
                          const UInt8 *inData,
                          UInt32 inLength) {
    if(!LC32SilentAudioUnitForHandle((AudioUnit)inUnit) ||
       (inLength && !inData)) {
        return kAudio_ParamError;
    }
    return noErr;
}

OSStatus MusicDeviceStartNote(MusicDeviceComponent inUnit,
                              MusicDeviceInstrumentID inInstrument,
                              MusicDeviceGroupID inGroupID,
                              NoteInstanceID *outNoteInstanceID,
                              UInt32 inOffsetSampleFrame,
                              const MusicDeviceNoteParams *inParams) {
    (void)inInstrument;
    (void)inOffsetSampleFrame;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle((AudioUnit)inUnit);
    if(!silent) {
        return kAudio_ParamError;
    }
    const NoteInstanceID noteID =
        __atomic_fetch_add(&LC32NextNoteInstanceID, 1, __ATOMIC_RELAXED);
    if(outNoteInstanceID) {
        *outNoteInstanceID = noteID;
    }
    if(inParams) {
        const int ch = (int)(inGroupID & 0x0Fu);
        const int key = (int)(inParams->mPitch + 0.5f);
        const float vel = inParams->mVelocity / 127.0f;
        pthread_mutex_lock(&silent->mutex);
        if(silent->soundFont && key >= 0 && key <= 127) {
            tsf_channel_note_on(silent->soundFont, ch, key,
                vel > 1.0f ? 1.0f : (vel < 0.0f ? 0.0f : vel));
            for(size_t i = 0; i < LC32SilentAudioMaxActiveNotes; ++i) {
                if(!silent->activeNotes[i].active) {
                    silent->activeNotes[i] = (LC32ActiveNoteEntry){
                        .noteID = noteID,
                        .channel = ch,
                        .key = key,
                        .active = YES,
                    };
                    break;
                }
            }
        }
        pthread_mutex_unlock(&silent->mutex);
    }
    return noErr;
}

OSStatus MusicDeviceStopNote(MusicDeviceComponent inUnit,
                             MusicDeviceGroupID inGroupID,
                             NoteInstanceID inNoteInstanceID,
                             UInt32 inOffsetSampleFrame) {
    (void)inGroupID;
    (void)inOffsetSampleFrame;
    LC32SilentAudioUnit *silent = LC32SilentAudioUnitForHandle((AudioUnit)inUnit);
    if(!silent) {
        return kAudio_ParamError;
    }
    pthread_mutex_lock(&silent->mutex);
    if(silent->soundFont) {
        for(size_t i = 0; i < LC32SilentAudioMaxActiveNotes; ++i) {
            LC32ActiveNoteEntry *entry = &silent->activeNotes[i];
            if(entry->active && entry->noteID == inNoteInstanceID) {
                tsf_channel_note_off(silent->soundFont,
                    entry->channel, entry->key);
                entry->active = NO;
                break;
            }
        }
    }
    pthread_mutex_unlock(&silent->mutex);
    return noErr;
}

__attribute__((visibility("default")))
void CAShow(void *inObject) {
    (void)inObject;
}

__attribute__((visibility("default")))
void CAShowFile(void *inObject, FILE *inFile) {
    (void)inObject;
    (void)inFile;
}
