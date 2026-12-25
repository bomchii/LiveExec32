#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>

#define LC32_VT_EXPORT __attribute__((visibility("default")))

typedef int32_t LC32OSStatus;
typedef void *LC32VTSessionRef;
typedef void *LC32VTDecompressionSessionRef;
typedef void *LC32VTCompressionSessionRef;

enum {
    kLC32NoErr = 0,
    kLC32VTPropertyNotSupportedErr = -12900,
    kLC32VTCouldNotFindVideoDecoderErr = -12906,
    kLC32VTCouldNotFindVideoEncoderErr = -12908,
    kLC32VTParameterErr = -12902,
};

/* Decompression session stubs */

LC32_VT_EXPORT
CFTypeID VTDecompressionSessionGetTypeID(void) {
    return 0;
}

LC32_VT_EXPORT
LC32OSStatus VTDecompressionSessionCreate(
        CFAllocatorRef allocator,
        const void *videoFormatDescription,
        CFDictionaryRef videoDecoderSpecification,
        CFDictionaryRef destinationImageBufferAttributes,
        const void *outputCallback,
        LC32VTDecompressionSessionRef *decompressionSessionOut) {
    (void)allocator;
    (void)videoFormatDescription;
    (void)videoDecoderSpecification;
    (void)destinationImageBufferAttributes;
    (void)outputCallback;
    if(decompressionSessionOut) *decompressionSessionOut = NULL;
    return kLC32VTCouldNotFindVideoDecoderErr;
}

LC32_VT_EXPORT
void VTDecompressionSessionInvalidate(LC32VTDecompressionSessionRef session) {
    (void)session;
}

LC32_VT_EXPORT
LC32OSStatus VTDecompressionSessionDecodeFrame(
        LC32VTDecompressionSessionRef session,
        const void *sampleBuffer,
        uint32_t decodeFlags,
        void *sourceFrameRefCon,
        uint32_t *infoFlagsOut) {
    (void)session;
    (void)sampleBuffer;
    (void)decodeFlags;
    (void)sourceFrameRefCon;
    if(infoFlagsOut) *infoFlagsOut = 0;
    return kLC32VTCouldNotFindVideoDecoderErr;
}

LC32_VT_EXPORT
LC32OSStatus VTDecompressionSessionWaitForAsynchronousFrames(
        LC32VTDecompressionSessionRef session) {
    (void)session;
    return kLC32NoErr;
}

LC32_VT_EXPORT
LC32OSStatus VTDecompressionSessionFinishDelayedFrames(
        LC32VTDecompressionSessionRef session) {
    (void)session;
    return kLC32NoErr;
}

LC32_VT_EXPORT
Boolean VTDecompressionSessionCanAcceptFormatDescription(
        LC32VTDecompressionSessionRef session,
        const void *newFormatDesc) {
    (void)session;
    (void)newFormatDesc;
    return false;
}

/* Compression session stubs */

LC32_VT_EXPORT
CFTypeID VTCompressionSessionGetTypeID(void) {
    return 0;
}

LC32_VT_EXPORT
LC32OSStatus VTCompressionSessionCreate(
        CFAllocatorRef allocator,
        int32_t width,
        int32_t height,
        uint32_t codecType,
        CFDictionaryRef encoderSpecification,
        CFDictionaryRef sourceImageBufferAttributes,
        CFAllocatorRef compressedDataAllocator,
        const void *outputCallback,
        void *outputCallbackRefCon,
        LC32VTCompressionSessionRef *compressionSessionOut) {
    (void)allocator;
    (void)width;
    (void)height;
    (void)codecType;
    (void)encoderSpecification;
    (void)sourceImageBufferAttributes;
    (void)compressedDataAllocator;
    (void)outputCallback;
    (void)outputCallbackRefCon;
    if(compressionSessionOut) *compressionSessionOut = NULL;
    return kLC32VTCouldNotFindVideoEncoderErr;
}

LC32_VT_EXPORT
void VTCompressionSessionInvalidate(LC32VTCompressionSessionRef session) {
    (void)session;
}

LC32_VT_EXPORT
LC32OSStatus VTCompressionSessionPrepareToEncodeFrames(
        LC32VTCompressionSessionRef session) {
    (void)session;
    return kLC32VTCouldNotFindVideoEncoderErr;
}

LC32_VT_EXPORT
LC32OSStatus VTCompressionSessionEncodeFrame(
        LC32VTCompressionSessionRef session,
        const void *imageBuffer,
        int64_t ptsValue,
        int32_t ptsTimescale,
        uint32_t ptsFlags,
        uint32_t ptsEpoch,
        int64_t durValue,
        int32_t durTimescale,
        uint32_t durFlags,
        uint32_t durEpoch,
        CFDictionaryRef frameProperties,
        void *sourceFrameRefCon,
        uint32_t *infoFlagsOut) {
    (void)session;
    (void)imageBuffer;
    (void)ptsValue;
    (void)ptsTimescale;
    (void)ptsFlags;
    (void)ptsEpoch;
    (void)durValue;
    (void)durTimescale;
    (void)durFlags;
    (void)durEpoch;
    (void)frameProperties;
    (void)sourceFrameRefCon;
    if(infoFlagsOut) *infoFlagsOut = 0;
    return kLC32VTCouldNotFindVideoEncoderErr;
}

LC32_VT_EXPORT
LC32OSStatus VTCompressionSessionCompleteFrames(
        LC32VTCompressionSessionRef session,
        int64_t completeUntilValue,
        int32_t completeUntilTimescale,
        uint32_t completeUntilFlags,
        uint32_t completeUntilEpoch) {
    (void)session;
    (void)completeUntilValue;
    (void)completeUntilTimescale;
    (void)completeUntilFlags;
    (void)completeUntilEpoch;
    return kLC32NoErr;
}

LC32_VT_EXPORT
void *VTCompressionSessionGetPixelBufferPool(
        LC32VTCompressionSessionRef session) {
    (void)session;
    return NULL;
}

/* Generic VTSession property stubs */

LC32_VT_EXPORT
LC32OSStatus VTSessionSetProperty(
        LC32VTSessionRef session,
        CFStringRef propertyKey,
        CFTypeRef propertyValue) {
    (void)session;
    (void)propertyKey;
    (void)propertyValue;
    return kLC32VTPropertyNotSupportedErr;
}

LC32_VT_EXPORT
LC32OSStatus VTSessionSetProperties(
        LC32VTSessionRef session,
        CFDictionaryRef propertyDictionary) {
    (void)session;
    (void)propertyDictionary;
    return kLC32VTPropertyNotSupportedErr;
}

LC32_VT_EXPORT
LC32OSStatus VTSessionCopyProperty(
        LC32VTSessionRef session,
        CFStringRef propertyKey,
        CFAllocatorRef allocator,
        void *propertyValueOut) {
    (void)session;
    (void)propertyKey;
    (void)allocator;
    if(propertyValueOut) *(CFTypeRef *)propertyValueOut = NULL;
    return kLC32VTPropertyNotSupportedErr;
}

LC32_VT_EXPORT
LC32OSStatus VTSessionCopySupportedPropertyDictionary(
        LC32VTSessionRef session,
        CFDictionaryRef *supportedPropertyDictionaryOut) {
    (void)session;
    if(supportedPropertyDictionaryOut) {
        *supportedPropertyDictionaryOut = CFDictionaryCreate(
            kCFAllocatorDefault, NULL, NULL, 0,
            &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
    }
    return kLC32NoErr;
}
