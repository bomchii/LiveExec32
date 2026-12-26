#import <AVFAudio/AVFAudio.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <pthread.h>
#include <stdint.h>
#include <string.h>

/*
 * Guest-side AVAudioPCMBuffer adapter providing -floatChannelData,
 * -int16ChannelData, -int32ChannelData, -audioBufferList, and
 * -mutableAudioBufferList backed by associated guest shadow buffers synced
 * with the host AVAudioPCMBuffer via AudioToolbox host helpers.
 * Compiled with Manual Retain-Release (MRC), matching AVFAudio.
 */

enum {
    LC32MaxAVAudioBuffers = 16,
    LC32AVAudioCommonFormatFloat32 = 1,
    LC32AVAudioCommonFormatInt16 = 3,
    LC32AVAudioCommonFormatInt32 = 4,
};

typedef struct {
    uint32_t channelCount;
    uint32_t frameLength;
    uint32_t frameCapacity;
    uint32_t commonFormat;
    uint32_t bufferCount;
    uint32_t isNonInterleaved;
    uint32_t bytesPerBuffer[LC32MaxAVAudioBuffers];
    uint32_t channelsPerBuffer[LC32MaxAVAudioBuffers];
} LC32AVAudioBufferDesc;

static pthread_once_t LC32AVAudioBufferHelpersOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32DescribePCMBufferFn;
static uint64_t LC32CopyPCMBufferDataFn;

static void LC32ResolveAVAudioBufferHelpers(void) {
    LC32DescribePCMBufferFn =
        LC32Dlsym("LC32_AudioToolbox_DescribeAVAudioPCMBuffer", YES);
    LC32CopyPCMBufferDataFn =
        LC32Dlsym("LC32_AudioToolbox_CopyAVAudioPCMBufferData", YES);
}

static const void *kLC32AVAudioPCMBufferShadowKey =
    &kLC32AVAudioPCMBufferShadowKey;

@interface LC32AVAudioPCMBufferShadow : NSObject {
@public
    LC32AVAudioBufferDesc _desc;
    NSMutableArray *_bufferData;
    NSMutableData *_pointerTable;
    NSMutableData *_audioBufferListData;
}
- (instancetype)init;
- (BOOL)refreshFromHost:(uint64_t)hostSelf;
- (BOOL)flushToHost:(uint64_t)hostSelf;
@end

@implementation LC32AVAudioPCMBufferShadow

- (instancetype)init {
    self = [super init];
    if(self) {
        _bufferData = [[NSMutableArray alloc] init];
        _pointerTable = [[NSMutableData alloc] init];
        _audioBufferListData = [[NSMutableData alloc] init];
    }
    return self;
}

- (void)dealloc {
    [_bufferData release];
    [_pointerTable release];
    [_audioBufferListData release];
    [super dealloc];
}

- (BOOL)refreshFromHost:(uint64_t)hostSelf {
    pthread_once(&LC32AVAudioBufferHelpersOnce, LC32ResolveAVAudioBufferHelpers);
    if(!hostSelf || !LC32DescribePCMBufferFn || !LC32CopyPCMBufferDataFn) {
        return NO;
    }
    LC32AVAudioBufferDesc desc;
    memset(&desc, 0, sizeof(desc));
    if(!LC32InvokeHostCRet32(LC32DescribePCMBufferFn,
            hostSelf, (uint64_t)(uint32_t)(uintptr_t)&desc)) {
        return NO;
    }
    if(desc.bufferCount == 0 || desc.bufferCount > LC32MaxAVAudioBuffers) {
        return NO;
    }

    const BOOL layoutChanged =
        (desc.bufferCount != _desc.bufferCount) ||
        (memcmp(desc.bytesPerBuffer, _desc.bytesPerBuffer,
                sizeof(desc.bytesPerBuffer)) != 0);
    _desc = desc;

    if(layoutChanged || _bufferData.count != desc.bufferCount) {
        [_bufferData removeAllObjects];
        [_pointerTable setLength:(NSUInteger)desc.bufferCount * sizeof(void *)];
        const size_t listBytes = offsetof(AudioBufferList, mBuffers) +
            (size_t)desc.bufferCount * sizeof(AudioBuffer);
        [_audioBufferListData setLength:listBytes];
        for(uint32_t i = 0; i < desc.bufferCount; ++i) {
            NSMutableData *data = [[NSMutableData alloc]
                initWithLength:desc.bytesPerBuffer[i]];
            [_bufferData addObject:data];
            [data release];
        }
    }

    void **ptrs = (void **)[_pointerTable mutableBytes];
    AudioBufferList *list = (AudioBufferList *)[_audioBufferListData mutableBytes];
    list->mNumberBuffers = desc.bufferCount;
    for(uint32_t i = 0; i < desc.bufferCount; ++i) {
        NSMutableData *data = [_bufferData objectAtIndex:i];
        void *bytes = desc.bytesPerBuffer[i] ? [data mutableBytes] : NULL;
        ptrs[i] = bytes;
        list->mBuffers[i].mNumberChannels = desc.channelsPerBuffer[i];
        list->mBuffers[i].mDataByteSize = desc.bytesPerBuffer[i];
        list->mBuffers[i].mData = bytes;
        if(bytes && desc.bytesPerBuffer[i]) {
            (void)LC32InvokeHostCRet32(LC32CopyPCMBufferDataFn,
                hostSelf, (uint64_t)i,
                (uint64_t)(uint32_t)(uintptr_t)bytes,
                (uint64_t)desc.bytesPerBuffer[i], (uint64_t)0);
        }
    }
    return YES;
}

- (BOOL)flushToHost:(uint64_t)hostSelf {
    pthread_once(&LC32AVAudioBufferHelpersOnce, LC32ResolveAVAudioBufferHelpers);
    if(!hostSelf || !LC32CopyPCMBufferDataFn) return NO;
    BOOL ok = YES;
    for(uint32_t i = 0; i < _desc.bufferCount && i < _bufferData.count; ++i) {
        NSMutableData *data = [_bufferData objectAtIndex:i];
        const uint32_t bytes = _desc.bytesPerBuffer[i];
        if(bytes && data.length >= bytes) {
            if(!LC32InvokeHostCRet32(LC32CopyPCMBufferDataFn,
                    hostSelf, (uint64_t)i,
                    (uint64_t)(uint32_t)(uintptr_t)[data bytes],
                    (uint64_t)bytes, (uint64_t)1)) {
                ok = NO;
            }
        }
    }
    return ok;
}

@end

static LC32AVAudioPCMBufferShadow *LC32ShadowForPCMBuffer(id self,
                                                          BOOL refresh) {
    if(!self) return nil;
    LC32AVAudioPCMBufferShadow *shadow =
        objc_getAssociatedObject(self, kLC32AVAudioPCMBufferShadowKey);
    if(!shadow) {
        shadow = [[[LC32AVAudioPCMBufferShadow alloc] init] autorelease];
        objc_setAssociatedObject(self, kLC32AVAudioPCMBufferShadowKey,
            shadow, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        refresh = YES;
    }
    if(refresh) {
        if(![shadow refreshFromHost:[self host_self]]) return nil;
    }
    return shadow;
}

@implementation AVAudioPCMBuffer (LC32PCMShadow)

- (BOOL)lc32_syncShadowToHost {
    LC32AVAudioPCMBufferShadow *shadow =
        objc_getAssociatedObject(self, kLC32AVAudioPCMBufferShadowKey);
    if(!shadow) return NO;
    return [shadow flushToHost:self.host_self];
}

- (float *const *)floatChannelData {
    LC32AVAudioPCMBufferShadow *shadow = LC32ShadowForPCMBuffer(self, YES);
    if(!shadow || shadow->_desc.commonFormat != LC32AVAudioCommonFormatFloat32) {
        return NULL;
    }
    return (float *const *)[shadow->_pointerTable bytes];
}

- (int16_t *const *)int16ChannelData {
    LC32AVAudioPCMBufferShadow *shadow = LC32ShadowForPCMBuffer(self, YES);
    if(!shadow || shadow->_desc.commonFormat != LC32AVAudioCommonFormatInt16) {
        return NULL;
    }
    return (int16_t *const *)[shadow->_pointerTable bytes];
}

- (int32_t *const *)int32ChannelData {
    LC32AVAudioPCMBufferShadow *shadow = LC32ShadowForPCMBuffer(self, YES);
    if(!shadow || shadow->_desc.commonFormat != LC32AVAudioCommonFormatInt32) {
        return NULL;
    }
    return (int32_t *const *)[shadow->_pointerTable bytes];
}

- (const AudioBufferList *)audioBufferList {
    LC32AVAudioPCMBufferShadow *shadow = LC32ShadowForPCMBuffer(self, YES);
    if(!shadow) return NULL;
    return (const AudioBufferList *)[shadow->_audioBufferListData bytes];
}

- (AudioBufferList *)mutableAudioBufferList {
    LC32AVAudioPCMBufferShadow *shadow = LC32ShadowForPCMBuffer(self, YES);
    if(!shadow) return NULL;
    return (AudioBufferList *)[shadow->_audioBufferListData mutableBytes];
}

@end
