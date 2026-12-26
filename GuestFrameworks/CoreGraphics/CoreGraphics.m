@import Darwin;
#import <LC32/LC32.h>
#import <CoreFoundation/CoreFoundation+LC32.h>
#import <objc/runtime.h>
#import "CoreGraphics+LC32.h"
#import "LC32CoreGraphicsBridge.h"

#include <dlfcn.h>
#include <pthread.h>
#include <float.h>
#include <math.h>
#include <string.h>

static const void *kLC32CGDataConsumerData = &kLC32CGDataConsumerData;
static const void *kLC32CGPDFContextData = &kLC32CGPDFContextData;

static void LC32CGInvalidateDataGuestBuffer(id data) {
    if(!data) return;
    typedef void (*InvalidateFn)(id);
    static InvalidateFn fn;
    static dispatch_once_t dOnce;
    dispatch_once(&dOnce, ^{
        fn = (InvalidateFn)dlsym(RTLD_DEFAULT, "LC32InvalidateDataGuestBuffer");
    });
    if(fn) fn(data);
}

@interface NSObject (LC32CoreGraphicsOwnership)
- (void)LC32_releaseGuestOwnershipOnly;
@end

static pthread_once_t LC32CoreGraphicsDispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32CoreGraphicsDispatcherAddress;

static void LC32CoreGraphicsResolveDispatcher(void) {
    LC32CoreGraphicsDispatcherAddress =
        LC32Dlsym("LC32_CoreGraphics_Dispatch", YES);
}

static uint32_t LC32CoreGraphicsDispatch(LC32CoreGraphicsOpcode opcode,
                                         const uint64_t *slots,
                                         uint32_t slotCount) {
    if(slotCount > LC32CoreGraphicsMaxSlots) return 0;
    pthread_once(&LC32CoreGraphicsDispatcherOnce,
        LC32CoreGraphicsResolveDispatcher);
    if(!LC32CoreGraphicsDispatcherAddress) return 0;

    LC32CoreGraphicsCall call = {
        .version = LC32CoreGraphicsABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32CoreGraphicsDispatcherAddress,
        (uint32_t)opcode, (uint32_t)(uintptr_t)&call);
}

static uint64_t LC32CoreGraphicsFloat(CGFloat value) {
    union {
        float value;
        uint32_t bits;
    } converted = {.value = (float)value};
    return converted.bits;
}

static uint64_t LC32CoreGraphicsHostObject(const void *object) {
    return object ? [(id)object host_self] : 0;
}

static void LC32CoreGraphicsAnchorBorrowed(const void *owner,
                                           const void *key,
                                           const void *child) {
    if(!owner || !child) return;
    const uintptr_t bits = (uintptr_t)owner;
    if((bits & 1u) != 0) return;
    objc_setAssociatedObject((id)owner, key, (id)child,
        OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#define LC32_CG_CALL0(opcode) \
    LC32CoreGraphicsDispatch((opcode), NULL, 0)
#define LC32_CG_CALL(opcode, ...) \
    LC32CoreGraphicsDispatch((opcode), (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / sizeof(uint64_t)))
#define LC32_CG_U32(value) ((uint64_t)(uint32_t)(value))
#define LC32_CG_F32(value) LC32CoreGraphicsFloat((CGFloat)(value))
#define LC32_CG_HOST(value) LC32CoreGraphicsHostObject((const void *)(value))

#pragma mark CoreGraphics geometry queries

CGAffineTransform CGContextGetCTM(CGContextRef object) {
    CGAffineTransform result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetCTM, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGAffineTransform CGContextGetTextMatrix(CGContextRef object) {
    CGAffineTransform result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetTextMatrix, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGAffineTransform CGContextGetUserSpaceToDeviceSpaceTransform(CGContextRef object) {
    CGAffineTransform result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetUserSpaceToDeviceSpaceTransform, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGRect CGContextGetClipBoundingBox(CGContextRef object) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetClipBoundingBox, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGRect CGContextGetPathBoundingBox(CGContextRef object) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetPathBoundingBox, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGRect CGPathGetPathBoundingBox(CGPathRef object) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpPathGetPathBoundingBox, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGRect CGFontGetFontBBox(CGFontRef object) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpFontGetFontBBox, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGPoint CGContextGetPathCurrentPoint(CGContextRef object) {
    CGPoint result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextGetPathCurrentPoint, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGPoint CGPathGetCurrentPoint(CGPathRef object) {
    CGPoint result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpPathGetCurrentPoint, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGSize CGLayerGetSize(CGLayerRef object) {
    CGSize result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpLayerGetSize, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

CGPoint CGContextConvertPointToUserSpace(CGContextRef object, CGPoint value) {
    CGPoint result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertPointToUserSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.x), LC32_CG_F32(value.y));
    return result;
}

CGPoint CGContextConvertPointToDeviceSpace(CGContextRef object, CGPoint value) {
    CGPoint result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertPointToDeviceSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.x), LC32_CG_F32(value.y));
    return result;
}

CGSize CGContextConvertSizeToUserSpace(CGContextRef object, CGSize value) {
    CGSize result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertSizeToUserSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.width), LC32_CG_F32(value.height));
    return result;
}

CGSize CGContextConvertSizeToDeviceSpace(CGContextRef object, CGSize value) {
    CGSize result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertSizeToDeviceSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.width), LC32_CG_F32(value.height));
    return result;
}

CGRect CGContextConvertRectToUserSpace(CGContextRef object, CGRect value) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertRectToUserSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.origin.x), LC32_CG_F32(value.origin.y), LC32_CG_F32(value.size.width), LC32_CG_F32(value.size.height));
    return result;
}

CGRect CGContextConvertRectToDeviceSpace(CGContextRef object, CGRect value) {
    CGRect result = {0};
    if(object) LC32_CG_CALL(LC32CoreGraphicsOpContextConvertRectToDeviceSpace, LC32_CG_HOST(object),
        LC32_CG_U32((uintptr_t)&result), LC32_CG_F32(value.origin.x), LC32_CG_F32(value.origin.y), LC32_CG_F32(value.size.width), LC32_CG_F32(value.size.height));
    return result;
}

#pragma mark Additional CoreGraphics object and drawing APIs

CFTypeID CGColorGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpColorGetTypeID);
}

CFTypeID CGColorSpaceGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpColorSpaceGetTypeID);
}

CFTypeID CGContextGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpContextGetTypeID);
}

CFTypeID CGPathGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpPathGetTypeID);
}

CFTypeID CGImageGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpImageGetTypeID);
}

CFTypeID CGLayerGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpLayerGetTypeID);
}

CFTypeID CGFontGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpFontGetTypeID);
}

CFTypeID CGGradientGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpGradientGetTypeID);
}

CFTypeID CGDataProviderGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpDataProviderGetTypeID);
}

CGImageAlphaInfo CGBitmapContextGetAlphaInfo(CGContextRef object) {
    if(!object) return 0;
    return (CGImageAlphaInfo)LC32_CG_CALL(LC32CoreGraphicsOpBitmapContextGetAlphaInfo,
        LC32_CG_HOST(object));
}

CGBitmapInfo CGBitmapContextGetBitmapInfo(CGContextRef object) {
    if(!object) return 0;
    return (CGBitmapInfo)LC32_CG_CALL(LC32CoreGraphicsOpBitmapContextGetBitmapInfo,
        LC32_CG_HOST(object));
}

size_t CGBitmapContextGetBitsPerComponent(CGContextRef object) {
    if(!object) return 0;
    return (size_t)LC32_CG_CALL(LC32CoreGraphicsOpBitmapContextGetBitsPerComponent,
        LC32_CG_HOST(object));
}

size_t CGBitmapContextGetBitsPerPixel(CGContextRef object) {
    if(!object) return 0;
    return (size_t)LC32_CG_CALL(LC32CoreGraphicsOpBitmapContextGetBitsPerPixel,
        LC32_CG_HOST(object));
}

CGInterpolationQuality CGContextGetInterpolationQuality(CGContextRef object) {
    if(!object) return 0;
    return (CGInterpolationQuality)LC32_CG_CALL(LC32CoreGraphicsOpContextGetInterpolationQuality,
        LC32_CG_HOST(object));
}

bool CGContextIsPathEmpty(CGContextRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpContextIsPathEmpty,
        LC32_CG_HOST(object));
}

bool CGPathIsEmpty(CGPathRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpPathIsEmpty,
        LC32_CG_HOST(object));
}

bool CGImageIsMask(CGImageRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpImageIsMask,
        LC32_CG_HOST(object));
}

bool CGImageGetShouldInterpolate(CGImageRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpImageGetShouldInterpolate,
        LC32_CG_HOST(object));
}

CGColorRenderingIntent CGImageGetRenderingIntent(CGImageRef object) {
    if(!object) return 0;
    return (CGColorRenderingIntent)LC32_CG_CALL(LC32CoreGraphicsOpImageGetRenderingIntent,
        LC32_CG_HOST(object));
}

size_t CGColorSpaceGetColorTableCount(CGColorSpaceRef object) {
    if(!object) return 0;
    return (size_t)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceGetColorTableCount,
        LC32_CG_HOST(object));
}

bool CGColorSpaceSupportsOutput(CGColorSpaceRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceSupportsOutput,
        LC32_CG_HOST(object));
}

bool CGColorSpaceIsWideGamutRGB(CGColorSpaceRef object) {
    if(!object) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceIsWideGamutRGB,
        LC32_CG_HOST(object));
}

CGColorSpaceRef CGBitmapContextGetColorSpace(CGContextRef object) {
    if(!object) return NULL;
    static char key;
    CGColorSpaceRef result = (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextGetColorSpace, LC32_CG_HOST(object));
    LC32CoreGraphicsAnchorBorrowed(object, &key, result);
    return result;
}

CGColorSpaceRef CGColorSpaceGetBaseColorSpace(CGColorSpaceRef object) {
    if(!object) return NULL;
    static char key;
    CGColorSpaceRef result = (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpColorSpaceGetBaseColorSpace, LC32_CG_HOST(object));
    LC32CoreGraphicsAnchorBorrowed(object, &key, result);
    return result;
}

CFStringRef CGFontCopyFullName(CGFontRef object) {
    if(!object) return NULL;
    return (CFStringRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyFullName,
        LC32_CG_HOST(object));
}

CFStringRef CGFontCopyPostScriptName(CGFontRef object) {
    if(!object) return NULL;
    return (CFStringRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyPostScriptName,
        LC32_CG_HOST(object));
}

CFArrayRef CGFontCopyTableTags(CGFontRef object) {
    if(!object) return NULL;
    return (CFArrayRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyTableTags,
        LC32_CG_HOST(object));
}

CFArrayRef CGFontCopyVariationAxes(CGFontRef object) {
    if(!object) return NULL;
    return (CFArrayRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyVariationAxes,
        LC32_CG_HOST(object));
}

CFDictionaryRef CGFontCopyVariations(CGFontRef object) {
    if(!object) return NULL;
    return (CFDictionaryRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyVariations,
        LC32_CG_HOST(object));
}

CFStringRef CGColorSpaceCopyName(CGColorSpaceRef object) {
    if(!object) return NULL;
    return (CFStringRef)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceCopyName,
        LC32_CG_HOST(object));
}

CFDataRef CGColorSpaceCopyICCData(CGColorSpaceRef object) {
    if(!object) return NULL;
    return (CFDataRef)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceCopyICCData,
        LC32_CG_HOST(object));
}

CFDataRef CGColorSpaceCopyICCProfile(CGColorSpaceRef object) {
    if(!object) return NULL;
    return (CFDataRef)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceCopyICCProfile,
        LC32_CG_HOST(object));
}

CGMutablePathRef CGPathCreateMutableCopy(CGPathRef object) {
    if(!object) return NULL;
    return (CGMutablePathRef)LC32_CG_CALL(LC32CoreGraphicsOpPathCreateMutableCopy,
        LC32_CG_HOST(object));
}

CGPathRef CGContextCopyPath(CGContextRef object) {
    if(!object) return NULL;
    return (CGPathRef)LC32_CG_CALL(LC32CoreGraphicsOpContextCopyPath,
        LC32_CG_HOST(object));
}

CGColorSpaceRef CGColorSpaceCreateWithICCProfile(CFDataRef object) {
    if(!object) return NULL;
    return (CGColorSpaceRef)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceCreateWithICCProfile,
        LC32_CG_HOST(object));
}

CGColorSpaceRef CGColorSpaceCreateDeviceCMYK(void) {
    return (CGColorSpaceRef)LC32_CG_CALL0(LC32CoreGraphicsOpColorSpaceCreateDeviceCMYK);
}

CGColorSpaceRef CGColorSpaceCreatePattern(CGColorSpaceRef base) {
    return (CGColorSpaceRef)LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceCreatePattern,
        LC32_CG_HOST(base));
}

CGColorRef CGColorCreateCopyWithAlpha(CGColorRef color, CGFloat alpha) {
    if(!color) return NULL;
    return (CGColorRef)LC32_CG_CALL(LC32CoreGraphicsOpColorCreateCopyWithAlpha,
        LC32_CG_HOST(color),
        LC32_CG_F32(alpha));
}

CGImageRef CGImageCreateCopyWithColorSpace(CGImageRef image, CGColorSpaceRef space) {
    if(!image || !space) return NULL;
    return (CGImageRef)LC32_CG_CALL(LC32CoreGraphicsOpImageCreateCopyWithColorSpace,
        LC32_CG_HOST(image),
        LC32_CG_HOST(space));
}

CGFontRef CGFontCreateCopyWithVariations(CGFontRef font, CFDictionaryRef variations) {
    if(!font) return NULL;
    return (CGFontRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCreateCopyWithVariations,
        LC32_CG_HOST(font),
        LC32_CG_HOST(variations));
}

bool CGPathEqualToPath(CGPathRef first, CGPathRef second) {
    if(!first || !second) return 0;
    return (bool)LC32_CG_CALL(LC32CoreGraphicsOpPathEqualToPath,
        LC32_CG_HOST(first),
        LC32_CG_HOST(second));
}

CFStringRef CGFontCopyGlyphNameForGlyph(CGFontRef font, CGGlyph glyph) {
    if(!font) return NULL;
    return (CFStringRef)LC32_CG_CALL(LC32CoreGraphicsOpFontCopyGlyphNameForGlyph,
        LC32_CG_HOST(font),
        LC32_CG_U32(glyph));
}

CGGlyph CGFontGetGlyphWithGlyphName(CGFontRef font, CFStringRef name) {
    if(!font || !name) return 0;
    return (CGGlyph)LC32_CG_CALL(LC32CoreGraphicsOpFontGetGlyphWithGlyphName,
        LC32_CG_HOST(font),
        LC32_CG_HOST(name));
}

void CGContextEOClip(CGContextRef context) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextEOClip,
        LC32_CG_HOST(context));
}

void CGContextEOFillPath(CGContextRef context) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextEOFillPath,
        LC32_CG_HOST(context));
}

void CGContextReplacePathWithStrokedPath(CGContextRef context) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextReplacePathWithStrokedPath,
        LC32_CG_HOST(context));
}

void CGContextSynchronize(CGContextRef context) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSynchronize,
        LC32_CG_HOST(context));
}

void CGContextSetFlatness(CGContextRef context, CGFloat value) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetFlatness,
        LC32_CG_HOST(context),
        LC32_CG_F32(value));
}

void CGContextSetMiterLimit(CGContextRef context, CGFloat value) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetMiterLimit,
        LC32_CG_HOST(context),
        LC32_CG_F32(value));
}

void CGContextSetFillColorSpace(CGContextRef context, CGColorSpaceRef space) {
    if(!context || !space) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetFillColorSpace,
        LC32_CG_HOST(context),
        LC32_CG_HOST(space));
}

void CGContextSetRenderingIntent(CGContextRef context, CGColorRenderingIntent intent) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetRenderingIntent,
        LC32_CG_HOST(context),
        LC32_CG_U32(intent));
}

void CGContextAddQuadCurveToPoint(CGContextRef context, CGFloat cpx, CGFloat cpy, CGFloat x, CGFloat y) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextAddQuadCurveToPoint,
        LC32_CG_HOST(context),
        LC32_CG_F32(cpx),
        LC32_CG_F32(cpy),
        LC32_CG_F32(x),
        LC32_CG_F32(y));
}

void CGContextSetCMYKFillColor(CGContextRef context, CGFloat cyan, CGFloat magenta, CGFloat yellow, CGFloat black, CGFloat alpha) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetCMYKFillColor,
        LC32_CG_HOST(context),
        LC32_CG_F32(cyan),
        LC32_CG_F32(magenta),
        LC32_CG_F32(yellow),
        LC32_CG_F32(black),
        LC32_CG_F32(alpha));
}

void CGContextSetCMYKStrokeColor(CGContextRef context, CGFloat cyan, CGFloat magenta, CGFloat yellow, CGFloat black, CGFloat alpha) {
    if(!context) return;
    (void)LC32_CG_CALL(LC32CoreGraphicsOpContextSetCMYKStrokeColor,
        LC32_CG_HOST(context),
        LC32_CG_F32(cyan),
        LC32_CG_F32(magenta),
        LC32_CG_F32(yellow),
        LC32_CG_F32(black),
        LC32_CG_F32(alpha));
}

CGContextRef CGContextRetain(CGContextRef object) {
    return object ? (CGContextRef)CFRetain(object) : NULL;
}

CGColorSpaceRef CGColorSpaceRetain(CGColorSpaceRef object) {
    return object ? (CGColorSpaceRef)CFRetain(object) : NULL;
}

CGGradientRef CGGradientRetain(CGGradientRef object) {
    return object ? (CGGradientRef)CFRetain(object) : NULL;
}



#pragma mark CGColor

CGColorRef CGColorCreate(CGColorSpaceRef space, const CGFloat *components) {
    if(!space || !components) return NULL;
    return (CGColorRef)LC32_CG_CALL(LC32CoreGraphicsOpColorCreate,
        LC32_CG_HOST(space), LC32_CG_U32((uintptr_t)components));
}
bool CGColorEqualToColor(CGColorRef color1, CGColorRef color2) {
    if(color1 == color2) return true;
    if(!color1 || !color2) return false;
    return LC32_CG_CALL(LC32CoreGraphicsOpColorEqualToColor,
        LC32_CG_HOST(color1), LC32_CG_HOST(color2)) != 0;
}

void CGColorRelease(CGColorRef color) {
    if(color) CFRelease(color);
}

CGColorRef CGColorRetain(CGColorRef color) {
    return color ? (CGColorRef)CFRetain(color) : NULL;
}

CGColorRef CGColorCreateCopy(CGColorRef color) {
    // CGColor is immutable; a copy carries independent +1 ownership.
    return CGColorRetain(color);
}

CGFloat CGColorGetAlpha(CGColorRef color) {
    if(!color) return 0;
    const uint32_t bits = LC32_CG_CALL(
        LC32CoreGraphicsOpColorGetAlpha, LC32_CG_HOST(color));
    float alpha;
    memcpy(&alpha, &bits, sizeof(alpha));
    return alpha;
}

CGColorSpaceRef CGColorGetColorSpace(CGColorRef color) {
    if(!color) return NULL;
    static char key;
    CGColorSpaceRef result = (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpColorGetColorSpace, LC32_CG_HOST(color));
    LC32CoreGraphicsAnchorBorrowed(color, &key, result);
    return result;
}

size_t CGColorGetNumberOfComponents(CGColorRef color) {
    return color ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpColorGetNumberOfComponents,
        LC32_CG_HOST(color)) : 0;
}

const CGFloat *CGColorGetComponents(CGColorRef color) {
    if(!color) return NULL;
    const size_t count = CGColorGetNumberOfComponents(color);
    if(!count || count > UINT32_MAX / sizeof(CGFloat)) return NULL;

    CGFloat *components = LC32GetAssociatedGuestBuffer(
        (id)color, (uint32_t)(count * sizeof(CGFloat)));
    if(!components) return NULL;
    return LC32_CG_CALL(LC32CoreGraphicsOpColorCopyComponents,
        LC32_CG_HOST(color), LC32_CG_U32((uintptr_t)components),
        LC32_CG_U32(count)) ? components : NULL;
}
CGColorSpaceRef CGColorSpaceCreateDeviceRGB() {
    return (CGColorSpaceRef)LC32_CG_CALL0(
        LC32CoreGraphicsOpColorSpaceCreateDeviceRGB);
}

CGColorSpaceRef CGColorSpaceCreateDeviceGray(void) {
    return (CGColorSpaceRef)LC32_CG_CALL0(
        LC32CoreGraphicsOpColorSpaceCreateDeviceGray);
}

CGColorSpaceRef CGColorSpaceCreateWithName(CFStringRef name) {
    return name ? (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpColorSpaceCreateWithName, LC32_CG_HOST(name)) : NULL;
}

CGColorSpaceModel CGColorSpaceGetModel(CGColorSpaceRef space) {
    return space ? (CGColorSpaceModel)(int32_t)LC32_CG_CALL(
        LC32CoreGraphicsOpColorSpaceGetModel,
        LC32_CG_HOST(space)) : kCGColorSpaceModelUnknown;
}

size_t CGColorSpaceGetNumberOfComponents(CGColorSpaceRef space) {
    return space ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpColorSpaceGetNumberOfComponents,
        LC32_CG_HOST(space)) : 0;
}
void CGColorSpaceRelease(CGColorSpaceRef color) {
    if(!color) return;
    CFRelease(color);
}

#pragma mark CGGradient

CGGradientRef CGGradientCreateWithColorComponents(
        CGColorSpaceRef space, const CGFloat *components,
        const CGFloat *locations, size_t count) {
    if(!components || !count || count > UINT32_MAX) return NULL;
    return (CGGradientRef)LC32_CG_CALL(
        LC32CoreGraphicsOpGradientCreateWithColorComponents,
        LC32_CG_HOST(space), LC32_CG_U32((uintptr_t)components),
        LC32_CG_U32((uintptr_t)locations), LC32_CG_U32(count));
}

CGGradientRef CGGradientCreateWithColors(
        CGColorSpaceRef space, CFArrayRef colors,
        const CGFloat *locations) {
    if(!colors) return NULL;
    return (CGGradientRef)LC32_CG_CALL(
        LC32CoreGraphicsOpGradientCreateWithColors,
        LC32_CG_HOST(space), LC32_CG_HOST(colors),
        LC32_CG_U32((uintptr_t)locations));
}

void CGGradientRelease(CGGradientRef gradient) {
    if(gradient) CFRelease(gradient);
}

CGDataProviderRef CGDataProviderCreateWithURL(CFURLRef url) {
    return url ? (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCreateWithURL,
        LC32_CG_HOST(url)) : NULL;
}

CGDataProviderRef CGDataProviderCreateWithFilename(const char *filename) {
    if(!filename) return NULL;
    const size_t length = strnlen(
        filename, LC32CoreGraphicsMaximumFilenameBytes + 1);
    if(length > LC32CoreGraphicsMaximumFilenameBytes) return NULL;

    /* The dispatcher copies these guest bytes before calling CoreGraphics;
     * an ARM32 pointer must never escape into the native provider. */
    return (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCreateWithFilename,
        LC32_CG_U32((uintptr_t)filename), LC32_CG_U32(length));
}

CGDataProviderRef CGDataProviderCreateWithCFData(CFDataRef data) {
    return data ? (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCreateWithCFData,
        LC32_CG_HOST(data)) : NULL;
}

CGDataProviderRef CGDataProviderCreateWithData(void *info,
        const void *data, size_t size,
        CGDataProviderReleaseDataCallback releaseData) {
    if(size && !data) return NULL;
    return (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCreateWithData,
        LC32_CG_U32((uintptr_t)info), LC32_CG_U32((uintptr_t)data),
        LC32_CG_U32(size), LC32_CG_U32((uintptr_t)releaseData));
}

CGImageRef CGImageCreate(size_t width, size_t height,
        size_t bitsPerComponent, size_t bitsPerPixel, size_t bytesPerRow,
        CGColorSpaceRef space, CGBitmapInfo bitmapInfo,
        CGDataProviderRef provider, const CGFloat *decode,
        bool shouldInterpolate, CGColorRenderingIntent intent) {
    if(!width || !height || !bitsPerComponent || !bitsPerPixel ||
       !bytesPerRow || !provider) {
        return NULL;
    }
    return (CGImageRef)LC32_CG_CALL(LC32CoreGraphicsOpImageCreate,
        LC32_CG_U32(width), LC32_CG_U32(height),
        LC32_CG_U32(bitsPerComponent), LC32_CG_U32(bitsPerPixel),
        LC32_CG_U32(bytesPerRow), LC32_CG_HOST(space),
        LC32_CG_U32(bitmapInfo), LC32_CG_HOST(provider),
        LC32_CG_U32((uintptr_t)decode),
        LC32_CG_U32(shouldInterpolate), LC32_CG_U32(intent));
}

CGImageRef CGImageMaskCreate(size_t width, size_t height,
        size_t bitsPerComponent, size_t bitsPerPixel, size_t bytesPerRow,
        CGDataProviderRef provider, const CGFloat *decode,
        bool shouldInterpolate) {
    if(!width || !height || !bitsPerComponent || !bitsPerPixel ||
       !bytesPerRow || !provider) {
        return NULL;
    }
    return (CGImageRef)LC32_CG_CALL(LC32CoreGraphicsOpImageMaskCreate,
        LC32_CG_U32(width), LC32_CG_U32(height),
        LC32_CG_U32(bitsPerComponent), LC32_CG_U32(bitsPerPixel),
        LC32_CG_U32(bytesPerRow), LC32_CG_HOST(provider),
        LC32_CG_U32((uintptr_t)decode),
        LC32_CG_U32(shouldInterpolate));
}

CGDataProviderRef CGDataProviderCreateSequential(
        void *info, const CGDataProviderSequentialCallbacks *callbacks) {
    if(!callbacks || callbacks->version != 0) return NULL;
    return (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCreateSequential,
        LC32_CG_U32((uintptr_t)info),
        LC32_CG_U32((uintptr_t)callbacks->getBytes),
        LC32_CG_U32((uintptr_t)callbacks->skipForward),
        LC32_CG_U32((uintptr_t)callbacks->rewind),
        LC32_CG_U32((uintptr_t)callbacks->releaseInfo));
}

void CGDataProviderRelease(CGDataProviderRef provider) {
    if(!provider) return;
    /* Native providers do not always support Objective-C weak promotion.
     * Consume the caller-owned reference through the typed CF API, while
     * maintaining the corresponding guest ownership count exactly once. */
    const uint64_t hostProvider = LC32_CG_HOST(provider);
    [(id)provider LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpDataProviderRelease, hostProvider);
}

CGDataProviderRef CGDataProviderRetain(CGDataProviderRef provider) {
    return provider ? (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderRetain,
        LC32_CG_HOST(provider)) : NULL;
}

CFDataRef CGDataProviderCopyData(CGDataProviderRef provider) {
    return provider ? (CFDataRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataProviderCopyData,
        LC32_CG_HOST(provider)) : NULL;
}

#pragma mark CGFont

CGFontRef CGFontCreateWithDataProvider(CGDataProviderRef provider) {
    return provider ? (CGFontRef)LC32_CG_CALL(
        LC32CoreGraphicsOpFontCreateWithDataProvider,
        LC32_CG_HOST(provider)) : NULL;
}

CGFontRef CGFontRetain(CGFontRef font) {
    return font ? (CGFontRef)CFRetain(font) : NULL;
}

CGFontRef CGFontCreateWithFontName(CFStringRef name) {
    return name ? (CGFontRef)LC32_CG_CALL(
        LC32CoreGraphicsOpFontCreateWithFontName, LC32_CG_HOST(name)) : NULL;
}

size_t CGFontGetNumberOfGlyphs(CGFontRef font) {
    return font ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpFontGetNumberOfGlyphs, LC32_CG_HOST(font)) : 0;
}

CGFloat CGFontGetItalicAngle(CGFontRef font) {
    const uint32_t bits = font ? LC32_CG_CALL(
        LC32CoreGraphicsOpFontGetItalicAngle, LC32_CG_HOST(font)) : 0;
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

void CGFontRelease(CGFontRef font) {
    if(font) CFRelease(font);
}

CFDataRef CGFontCopyTableForTag(CGFontRef font, uint32_t tag) {
    return font ? (CFDataRef)LC32_CG_CALL(
        LC32CoreGraphicsOpFontCopyTableForTag,
        LC32_CG_HOST(font), LC32_CG_U32(tag)) : NULL;
}

#define LC32_CG_FONT_METRIC(name) \
    int CGFont##name(CGFontRef font) { \
        return font ? (int32_t)LC32_CG_CALL( \
            LC32CoreGraphicsOpFont##name, LC32_CG_HOST(font)) : 0; \
    }

LC32_CG_FONT_METRIC(GetUnitsPerEm)
LC32_CG_FONT_METRIC(GetAscent)
LC32_CG_FONT_METRIC(GetDescent)
LC32_CG_FONT_METRIC(GetLeading)
LC32_CG_FONT_METRIC(GetCapHeight)
LC32_CG_FONT_METRIC(GetXHeight)

#undef LC32_CG_FONT_METRIC

bool CGFontGetGlyphAdvances(CGFontRef font, const CGGlyph *glyphs,
                            size_t count, int *advances) {
    if(!font || (count && (!glyphs || !advances))) return false;
    return LC32_CG_CALL(LC32CoreGraphicsOpFontGetGlyphAdvances,
        LC32_CG_HOST(font), LC32_CG_U32((uintptr_t)glyphs),
        LC32_CG_U32(count), LC32_CG_U32((uintptr_t)advances)) != 0;
}

bool CGFontGetGlyphBBoxes(CGFontRef font, const CGGlyph *glyphs,
                           size_t count, CGRect *bounds) {
    if(!font || (count && (!glyphs || !bounds))) return false;
    return LC32_CG_CALL(LC32CoreGraphicsOpFontGetGlyphBBoxes,
        LC32_CG_HOST(font), LC32_CG_U32((uintptr_t)glyphs), LC32_CG_U32(count),
        LC32_CG_U32((uintptr_t)bounds)) != 0;
}

#pragma mark CGImage

CGImageRef CGImageCreateWithJPEGDataProvider(
        CGDataProviderRef source, const CGFloat *decode,
        bool shouldInterpolate, CGColorRenderingIntent intent) {
    if(!source) return NULL;
    return (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateWithJPEGDataProvider,
        LC32_CG_HOST(source), LC32_CG_U32((uintptr_t)decode),
        LC32_CG_U32(shouldInterpolate), LC32_CG_U32(intent));
}

CGImageRef CGImageCreateWithPNGDataProvider(
        CGDataProviderRef source, const CGFloat *decode,
        bool shouldInterpolate, CGColorRenderingIntent intent) {
    if(!source) return NULL;
    return (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateWithPNGDataProvider,
        LC32_CG_HOST(source), LC32_CG_U32((uintptr_t)decode),
        LC32_CG_U32(shouldInterpolate), LC32_CG_U32(intent));
}

CGImageRef CGImageRetain(CGImageRef image) {
    return image ? (CGImageRef)CFRetain(image) : NULL;
}

void CGImageRelease(CGImageRef image) {
    if(!image) return;
    CFRelease(image);
}

#pragma mark CGBitmapContext and CGImage

CGContextRef CGBitmapContextCreate(void *data, size_t width, size_t height,
                                   size_t bitsPerComponent,
                                   size_t bytesPerRow,
                                   CGColorSpaceRef space,
                                   CGBitmapInfo bitmapInfo) {
    return (CGContextRef)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextCreate,
        LC32_CG_U32((uintptr_t)data), LC32_CG_U32(width),
        LC32_CG_U32(height), LC32_CG_U32(bitsPerComponent),
        LC32_CG_U32(bytesPerRow), LC32_CG_HOST(space),
        LC32_CG_U32(bitmapInfo));
}

CGImageRef CGBitmapContextCreateImage(CGContextRef context) {
    return context ? (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextCreateImage,
        LC32_CG_HOST(context)) : NULL;
}

size_t CGBitmapContextGetBytesPerRow(CGContextRef context) {
    return context ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextGetBytesPerRow,
        LC32_CG_HOST(context)) : 0;
}

size_t CGBitmapContextGetWidth(CGContextRef context) {
    return context ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextGetWidth, LC32_CG_HOST(context)) : 0;
}

size_t CGBitmapContextGetHeight(CGContextRef context) {
    return context ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextGetHeight, LC32_CG_HOST(context)) : 0;
}

void CGContextFlush(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextFlush, LC32_CG_HOST(context));
}

void CGContextShowGlyphsAtPositions(CGContextRef context, const CGGlyph *glyphs,
                                    const CGPoint *positions, size_t count) {
    if(context && glyphs && positions && count)
        LC32_CG_CALL(LC32CoreGraphicsOpContextShowGlyphsAtPositions,
            LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)glyphs),
            LC32_CG_U32((uintptr_t)positions), LC32_CG_U32(count));
}

void *CGBitmapContextGetData(CGContextRef context) {
    return context ? (void *)(uintptr_t)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextGetData,
        LC32_CG_HOST(context)) : NULL;
}

void CGContextClearRect(CGContextRef context, CGRect rect) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextClearRect,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height));
}

void CGContextDrawImage(CGContextRef context, CGRect rect,
                        CGImageRef image) {
    if(!context || !image) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawImage,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_HOST(image));
}

void CGContextDrawTiledImage(CGContextRef context, CGRect rect,
                             CGImageRef image) {
    if(!context || !image) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawTiledImage,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_HOST(image));
}

void CGContextDrawLinearGradient(CGContextRef context,
                                 CGGradientRef gradient,
                                 CGPoint startPoint, CGPoint endPoint,
                                 CGGradientDrawingOptions options) {
    if(!context || !gradient) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawLinearGradient,
        LC32_CG_HOST(context), LC32_CG_HOST(gradient),
        LC32_CG_F32(startPoint.x), LC32_CG_F32(startPoint.y),
        LC32_CG_F32(endPoint.x), LC32_CG_F32(endPoint.y),
        LC32_CG_U32(options));
}

void CGContextDrawRadialGradient(CGContextRef context,
                                 CGGradientRef gradient,
                                 CGPoint startCenter, CGFloat startRadius,
                                 CGPoint endCenter, CGFloat endRadius,
                                 CGGradientDrawingOptions options) {
    if(!context || !gradient) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawRadialGradient,
        LC32_CG_HOST(context), LC32_CG_HOST(gradient),
        LC32_CG_F32(startCenter.x), LC32_CG_F32(startCenter.y),
        LC32_CG_F32(startRadius), LC32_CG_F32(endCenter.x),
        LC32_CG_F32(endCenter.y), LC32_CG_F32(endRadius),
        LC32_CG_U32(options));
}

void CGContextDrawPath(CGContextRef context, CGPathDrawingMode mode) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextDrawPath,
        LC32_CG_HOST(context), LC32_CG_U32(mode));
}

void CGContextRelease(CGContextRef context) {
    if(!context) return;
    /* Tell the host bridge that this is an explicit guest release. Pixel
     * mutations and CGBitmapContextGetData synchronize while the caller's
     * buffer is still valid. Some legacy clients free that storage before
     * releasing the context, so the shim must not touch it here. */
    LC32_CG_CALL(LC32CoreGraphicsOpContextRelease,
        LC32_CG_HOST(context));
    CFRelease(context);
}

void CGContextTranslateCTM(CGContextRef context, CGFloat tx, CGFloat ty) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextTranslateCTM,
        LC32_CG_HOST(context), LC32_CG_F32(tx), LC32_CG_F32(ty));
}

void CGContextRotateCTM(CGContextRef context, CGFloat angle) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextRotateCTM,
        LC32_CG_HOST(context), LC32_CG_F32(angle));
}

void CGContextSetAlpha(CGContextRef context, CGFloat alpha) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetAlpha,
        LC32_CG_HOST(context), LC32_CG_F32(alpha));
}

void CGContextSaveGState(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSaveGState,
        LC32_CG_HOST(context));
}

void CGContextRestoreGState(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextRestoreGState,
        LC32_CG_HOST(context));
}

void CGContextBeginPath(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextBeginPath,
        LC32_CG_HOST(context));
}

void CGContextBeginTransparencyLayer(CGContextRef context,
                                     CFDictionaryRef auxiliaryInfo) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextBeginTransparencyLayer,
        LC32_CG_HOST(context), LC32_CG_HOST(auxiliaryInfo));
}

void CGContextEndTransparencyLayer(CGContextRef context) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextEndTransparencyLayer,
        LC32_CG_HOST(context));
}

void CGContextSetFont(CGContextRef context, CGFontRef font) {
    if(context && font) LC32_CG_CALL(LC32CoreGraphicsOpContextSetFont,
        LC32_CG_HOST(context), LC32_CG_HOST(font));
}

void CGContextSetFontSize(CGContextRef context, CGFloat size) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetFontSize,
        LC32_CG_HOST(context), LC32_CG_F32(size));
}

void CGContextSetTextDrawingMode(CGContextRef context,
                                 CGTextDrawingMode mode) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetTextDrawingMode,
        LC32_CG_HOST(context), LC32_CG_U32(mode));
}

void CGContextShowGlyphsAtPoint(CGContextRef context, CGFloat x,
        CGFloat y, const CGGlyph *glyphs, size_t count) {
    if(context && glyphs && count) LC32_CG_CALL(
        LC32CoreGraphicsOpContextShowGlyphsAtPoint,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y),
        LC32_CG_U32((uintptr_t)glyphs), LC32_CG_U32(count));
}

void CGContextShowGlyphs(CGContextRef context, const CGGlyph *glyphs,
        size_t count) {
    if(context && glyphs && count) LC32_CG_CALL(
        LC32CoreGraphicsOpContextShowGlyphs, LC32_CG_HOST(context),
        LC32_CG_U32((uintptr_t)glyphs), LC32_CG_U32(count));
}

void CGContextSetCharacterSpacing(CGContextRef context, CGFloat spacing) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetCharacterSpacing,
        LC32_CG_HOST(context), LC32_CG_F32(spacing));
}

void CGContextAddCurveToPoint(CGContextRef context, CGFloat cp1x,
        CGFloat cp1y, CGFloat cp2x, CGFloat cp2y, CGFloat x, CGFloat y) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddCurveToPoint,
        LC32_CG_HOST(context), LC32_CG_F32(cp1x), LC32_CG_F32(cp1y),
        LC32_CG_F32(cp2x), LC32_CG_F32(cp2y),
        LC32_CG_F32(x), LC32_CG_F32(y));
}

CGLayerRef CGLayerCreateWithContext(CGContextRef context, CGSize size,
        CFDictionaryRef auxiliaryInfo) {
    return context ? (CGLayerRef)LC32_CG_CALL(
        LC32CoreGraphicsOpLayerCreateWithContext, LC32_CG_HOST(context),
        LC32_CG_F32(size.width), LC32_CG_F32(size.height),
        LC32_CG_HOST(auxiliaryInfo)) : NULL;
}

CGContextRef CGLayerGetContext(CGLayerRef layer) {
    if(!layer) return NULL;
    static char key;
    CGContextRef result = (CGContextRef)LC32_CG_CALL(
        LC32CoreGraphicsOpLayerGetContext, LC32_CG_HOST(layer));
    LC32CoreGraphicsAnchorBorrowed(layer, &key, result);
    return result;
}

CGLayerRef CGLayerRetain(CGLayerRef layer) {
    return layer ? (CGLayerRef)CFRetain(layer) : NULL;
}

void CGLayerRelease(CGLayerRef layer) {
    if(layer) CFRelease(layer);
}

void CGContextDrawLayerAtPoint(CGContextRef context, CGPoint point,
        CGLayerRef layer) {
    if(context && layer) LC32_CG_CALL(
        LC32CoreGraphicsOpContextDrawLayerAtPoint, LC32_CG_HOST(context),
        LC32_CG_F32(point.x), LC32_CG_F32(point.y), LC32_CG_HOST(layer));
}

void CGContextClosePath(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextClosePath,
        LC32_CG_HOST(context));
}

void CGContextMoveToPoint(CGContextRef context, CGFloat x, CGFloat y) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextMoveToPoint,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y));
}

void CGContextAddLineToPoint(CGContextRef context, CGFloat x, CGFloat y) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddLineToPoint,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y));
}

void CGContextAddLines(CGContextRef context, const CGPoint *points,
                       size_t count) {
    if(context && points && count && count <= UINT32_MAX) LC32_CG_CALL(
        LC32CoreGraphicsOpContextAddLines,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)points),
        LC32_CG_U32(count));
}

void CGContextAddArc(CGContextRef context, CGFloat x, CGFloat y,
                     CGFloat radius, CGFloat startAngle, CGFloat endAngle,
                     int clockwise) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddArc,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y),
        LC32_CG_F32(radius), LC32_CG_F32(startAngle),
        LC32_CG_F32(endAngle), LC32_CG_U32(clockwise));
}

void CGContextAddArcToPoint(CGContextRef context, CGFloat x1, CGFloat y1,
                            CGFloat x2, CGFloat y2, CGFloat radius) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddArcToPoint,
        LC32_CG_HOST(context), LC32_CG_F32(x1), LC32_CG_F32(y1),
        LC32_CG_F32(x2), LC32_CG_F32(y2), LC32_CG_F32(radius));
}

void CGContextAddRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextAddPath(CGContextRef context, CGPathRef path) {
    if(context && path) LC32_CG_CALL(LC32CoreGraphicsOpContextAddPath,
        LC32_CG_HOST(context), LC32_CG_HOST(path));
}

void CGContextClip(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextClip,
        LC32_CG_HOST(context));
}

void CGContextClipToMask(CGContextRef context, CGRect rect,
                         CGImageRef mask) {
    if(context && mask) LC32_CG_CALL(
        LC32CoreGraphicsOpContextClipToMask, LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_HOST(mask));
}

void CGContextFillPath(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextFillPath,
        LC32_CG_HOST(context));
}

void CGContextFillRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextFillRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextStrokePath(CGContextRef context) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextStrokePath,
        LC32_CG_HOST(context));
}

void CGContextStrokeRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextStrokeRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextScaleCTM(CGContextRef context, CGFloat sx, CGFloat sy) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextScaleCTM,
        LC32_CG_HOST(context), LC32_CG_F32(sx), LC32_CG_F32(sy));
}

void CGContextConcatCTM(CGContextRef context, CGAffineTransform transform) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextConcatCTM,
        LC32_CG_HOST(context), LC32_CG_F32(transform.a),
        LC32_CG_F32(transform.b), LC32_CG_F32(transform.c),
        LC32_CG_F32(transform.d), LC32_CG_F32(transform.tx),
        LC32_CG_F32(transform.ty));
}

void CGContextAddEllipseInRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextAddEllipseInRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextClipToRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextClipToRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextFillEllipseInRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextFillEllipseInRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextStrokeEllipseInRect(CGContextRef context, CGRect rect) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextStrokeEllipseInRect,
        LC32_CG_HOST(context), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

void CGContextSetFillColorWithColor(CGContextRef context, CGColorRef color) {
    if(context && color) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetFillColorWithColor,
        LC32_CG_HOST(context), LC32_CG_HOST(color));
}

void CGContextSetFillColor(CGContextRef context,
                           const CGFloat *components) {
    if(context && components) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetFillColor,
        LC32_CG_HOST(context),
        LC32_CG_U32((uintptr_t)components));
}

void CGContextSetStrokeColorWithColor(CGContextRef context,
                                      CGColorRef color) {
    if(context && color) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetStrokeColorWithColor,
        LC32_CG_HOST(context), LC32_CG_HOST(color));
}

void CGContextSetStrokeColorSpace(CGContextRef context,
                                  CGColorSpaceRef space) {
    if(context && space) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetStrokeColorSpace,
        LC32_CG_HOST(context), LC32_CG_HOST(space));
}

void CGContextSetStrokeColor(CGContextRef context,
                             const CGFloat *components) {
    if(context && components) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetStrokeColor,
        LC32_CG_HOST(context),
        LC32_CG_U32((uintptr_t)components));
}

void CGContextStrokeLineSegments(CGContextRef context,
                                 const CGPoint *points,
                                 size_t count) {
    if(context && points && count && count <= UINT32_MAX) LC32_CG_CALL(
        LC32CoreGraphicsOpContextStrokeLineSegments,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)points),
        LC32_CG_U32(count));
}

void CGContextSetGrayFillColor(CGContextRef context, CGFloat gray,
                               CGFloat alpha) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetGrayFillColor,
        LC32_CG_HOST(context), LC32_CG_F32(gray), LC32_CG_F32(alpha));
}

void CGContextSetGrayStrokeColor(CGContextRef context, CGFloat gray,
                                 CGFloat alpha) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetGrayStrokeColor,
        LC32_CG_HOST(context), LC32_CG_F32(gray), LC32_CG_F32(alpha));
}

void CGContextSetRGBFillColor(CGContextRef context, CGFloat red,
                              CGFloat green, CGFloat blue, CGFloat alpha) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetRGBFillColor,
        LC32_CG_HOST(context), LC32_CG_F32(red), LC32_CG_F32(green),
        LC32_CG_F32(blue), LC32_CG_F32(alpha));
}

void CGContextSetRGBStrokeColor(CGContextRef context, CGFloat red,
                                CGFloat green, CGFloat blue, CGFloat alpha) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetRGBStrokeColor,
        LC32_CG_HOST(context), LC32_CG_F32(red), LC32_CG_F32(green),
        LC32_CG_F32(blue), LC32_CG_F32(alpha));
}

void CGContextSetShadowWithColor(CGContextRef context, CGSize offset,
                                 CGFloat blur, CGColorRef color) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetShadowWithColor,
        LC32_CG_HOST(context), LC32_CG_F32(offset.width),
        LC32_CG_F32(offset.height), LC32_CG_F32(blur),
        LC32_CG_HOST(color));
}

void CGContextSetShadow(CGContextRef context, CGSize offset, CGFloat blur) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetShadow,
        LC32_CG_HOST(context), LC32_CG_F32(offset.width),
        LC32_CG_F32(offset.height), LC32_CG_F32(blur));
}

void CGContextSetBlendMode(CGContextRef context, CGBlendMode mode) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetBlendMode,
        LC32_CG_HOST(context), LC32_CG_U32(mode));
}

void CGContextSetInterpolationQuality(CGContextRef context,
                                      CGInterpolationQuality quality) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetInterpolationQuality,
        LC32_CG_HOST(context), LC32_CG_U32(quality));
}

void CGContextSetLineCap(CGContextRef context, CGLineCap cap) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetLineCap,
        LC32_CG_HOST(context), LC32_CG_U32(cap));
}

void CGContextSetLineJoin(CGContextRef context, CGLineJoin join) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetLineJoin,
        LC32_CG_HOST(context), LC32_CG_U32(join));
}

void CGContextSetLineWidth(CGContextRef context, CGFloat width) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetLineWidth,
        LC32_CG_HOST(context), LC32_CG_F32(width));
}

void CGContextSetShouldAntialias(CGContextRef context, bool shouldAntialias) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetShouldAntialias,
        LC32_CG_HOST(context), LC32_CG_U32(shouldAntialias));
}

void CGContextSetAllowsAntialiasing(CGContextRef context, bool allowsAntialiasing) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetAllowsAntialiasing,
        LC32_CG_HOST(context), LC32_CG_U32(allowsAntialiasing));
}

void CGContextSetAllowsFontSubpixelPositioning(CGContextRef context, bool allows) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetAllowsFontSubpixelPositioning,
        LC32_CG_HOST(context), LC32_CG_U32(allows));
}

void CGContextSetShouldSubpixelQuantizeFonts(CGContextRef context, bool should) {
    if(context) LC32_CG_CALL(
        LC32CoreGraphicsOpContextSetShouldSubpixelQuantizeFonts,
        LC32_CG_HOST(context), LC32_CG_U32(should));
}

#define LC32_CG_FONT_OPTION(name) \
    void CGContext##name(CGContextRef context, bool enabled) { \
        if(context) LC32_CG_CALL(LC32CoreGraphicsOpContext##name, \
            LC32_CG_HOST(context), LC32_CG_U32(enabled)); \
    }
LC32_CG_FONT_OPTION(SetAllowsFontSmoothing)
LC32_CG_FONT_OPTION(SetAllowsFontSubpixelQuantization)
LC32_CG_FONT_OPTION(SetShouldSmoothFonts)
LC32_CG_FONT_OPTION(SetShouldSubpixelPositionFonts)
#undef LC32_CG_FONT_OPTION

void CGContextSetTextPosition(CGContextRef context, CGFloat x, CGFloat y) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetTextPosition,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y));
}

CGPoint CGContextGetTextPosition(CGContextRef context) {
    if(!context) return CGPointZero;
    CGPoint result = CGPointZero;
    return LC32_CG_CALL(LC32CoreGraphicsOpContextGetTextPosition,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)&result))
        ? result : CGPointZero;
}

void CGContextSetTextMatrix(CGContextRef context,
                            CGAffineTransform transform) {
    if(context) LC32_CG_CALL(LC32CoreGraphicsOpContextSetTextMatrix,
        LC32_CG_HOST(context), LC32_CG_F32(transform.a),
        LC32_CG_F32(transform.b), LC32_CG_F32(transform.c),
        LC32_CG_F32(transform.d), LC32_CG_F32(transform.tx),
        LC32_CG_F32(transform.ty));
}

size_t CGImageGetHeight(CGImageRef image) {
    return image ? LC32_CG_CALL(LC32CoreGraphicsOpImageGetHeight,
        LC32_CG_HOST(image)) : 0;
}

size_t CGImageGetWidth(CGImageRef image) {
    return image ? LC32_CG_CALL(LC32CoreGraphicsOpImageGetWidth,
        LC32_CG_HOST(image)) : 0;
}

CGImageRef CGImageCreateWithImageInRect(CGImageRef image, CGRect rect) {
    if(!image) return NULL;
    return (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateWithImageInRect,
        LC32_CG_HOST(image), LC32_CG_F32(rect.origin.x),
        LC32_CG_F32(rect.origin.y), LC32_CG_F32(rect.size.width),
        LC32_CG_F32(rect.size.height));
}

CGImageRef CGImageCreateCopy(CGImageRef image) {
    return image ? (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateCopy, LC32_CG_HOST(image)) : NULL;
}

CGImageRef CGImageCreateWithMask(CGImageRef image, CGImageRef mask) {
    if(!image || !mask) return NULL;
    return (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateWithMask,
        LC32_CG_HOST(image), LC32_CG_HOST(mask));
}

CGImageAlphaInfo CGImageGetAlphaInfo(CGImageRef image) {
    return image ? (CGImageAlphaInfo)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetAlphaInfo, LC32_CG_HOST(image))
        : kCGImageAlphaNone;
}

CGBitmapInfo CGImageGetBitmapInfo(CGImageRef image) {
    return image ? (CGBitmapInfo)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetBitmapInfo, LC32_CG_HOST(image)) : 0;
}

size_t CGImageGetBitsPerComponent(CGImageRef image) {
    return image ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetBitsPerComponent,
        LC32_CG_HOST(image)) : 0;
}

size_t CGImageGetBitsPerPixel(CGImageRef image) {
    return image ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetBitsPerPixel,
        LC32_CG_HOST(image)) : 0;
}

size_t CGImageGetBytesPerRow(CGImageRef image) {
    return image ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetBytesPerRow,
        LC32_CG_HOST(image)) : 0;
}

CGColorSpaceRef CGImageGetColorSpace(CGImageRef image) {
    if(!image) return NULL;
    static char key;
    CGColorSpaceRef result = (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetColorSpace, LC32_CG_HOST(image));
    LC32CoreGraphicsAnchorBorrowed(image, &key, result);
    return result;
}

CGDataProviderRef CGImageGetDataProvider(CGImageRef image) {
    if(!image) return NULL;
    static char key;
    CGDataProviderRef result = (CGDataProviderRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageGetDataProvider, LC32_CG_HOST(image));
    LC32CoreGraphicsAnchorBorrowed(image, &key, result);
    return result;
}

#pragma mark CGPath

CGMutablePathRef CGPathCreateMutable() {
    return (CGMutablePathRef)LC32_CG_CALL0(
        LC32CoreGraphicsOpPathCreateMutable);
}

void CGPathAddLineToPoint(CGMutablePathRef path, const CGAffineTransform *m, CGFloat x, CGFloat y) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddLineToPoint,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(x), LC32_CG_F32(y));
}

bool CGPathContainsPoint(CGPathRef path, const CGAffineTransform *m, CGPoint point, bool eoFill) {
    if(!path) return false;
    return LC32_CG_CALL(LC32CoreGraphicsOpPathContainsPoint,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(point.x), LC32_CG_F32(point.y),
        LC32_CG_U32(eoFill)) != 0;
}

void CGPathMoveToPoint(CGMutablePathRef path, const CGAffineTransform *m, CGFloat x, CGFloat y) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathMoveToPoint,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(x), LC32_CG_F32(y));
}

void CGPathCloseSubpath(CGMutablePathRef path) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathCloseSubpath,
        LC32_CG_HOST(path));
}

void CGPathAddArcToPoint(CGMutablePathRef path,
                         const CGAffineTransform *transform,
                         CGFloat x1, CGFloat y1, CGFloat x2, CGFloat y2,
                         CGFloat radius) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddArcToPoint,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(x1), LC32_CG_F32(y1), LC32_CG_F32(x2),
        LC32_CG_F32(y2), LC32_CG_F32(radius));
}

void CGPathAddCurveToPoint(CGMutablePathRef path,
                           const CGAffineTransform *transform,
                           CGFloat cp1x, CGFloat cp1y, CGFloat cp2x,
                           CGFloat cp2y, CGFloat x, CGFloat y) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddCurveToPoint,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(cp1x), LC32_CG_F32(cp1y), LC32_CG_F32(cp2x),
        LC32_CG_F32(cp2y), LC32_CG_F32(x), LC32_CG_F32(y));
}

void CGPathAddRect(CGMutablePathRef path,
                   const CGAffineTransform *transform, CGRect rect) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddRect,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height));
}

void CGPathAddEllipseInRect(CGMutablePathRef path,
        const CGAffineTransform *transform, CGRect rect) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddEllipseInRect,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height));
}

void CGPathAddQuadCurveToPoint(CGMutablePathRef path,
        const CGAffineTransform *transform, CGFloat cpx, CGFloat cpy,
        CGFloat x, CGFloat y) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddQuadCurveToPoint,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(cpx), LC32_CG_F32(cpy), LC32_CG_F32(x), LC32_CG_F32(y));
}

CGPathRef CGPathCreateCopy(CGPathRef path) {
    return path ? (CGPathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateCopy, LC32_CG_HOST(path)) : NULL;
}

CGRect CGPathGetBoundingBox(CGPathRef path) {
    if(!path) return CGRectNull;
    CGRect result = CGRectNull;
    return LC32_CG_CALL(LC32CoreGraphicsOpPathGetBoundingBox,
        LC32_CG_HOST(path), LC32_CG_U32((uintptr_t)&result))
        ? result : CGRectNull;
}

CGPathRef CGPathRetain(CGPathRef path) {
    return path ? (CGPathRef)CFRetain(path) : NULL;
}

void CGPathRelease(CGPathRef cg_nullable path) {
    if(!path) return;
    /* Validate the native peer through the typed bridge, but let CFRelease
     * perform the one paired guest/native ownership decrement. Calling the
     * native CGPathRelease here as well would release the peer twice. */
    LC32_CG_CALL(LC32CoreGraphicsOpPathRelease, LC32_CG_HOST(path));
    CFRelease(path);
}

const CGPoint CGPointZero = {0,0};
const CGAffineTransform CGAffineTransformIdentity = {1,0,0,1,0,0};
const CGRect CGRectInfinite = {
    {-FLT_MAX / 2.0f, -FLT_MAX / 2.0f},
    {FLT_MAX, FLT_MAX},
};
const CGRect CGRectNull = {{INFINITY, INFINITY}, {0, 0}};
const CGRect CGRectZero = {{0,0},{0,0}};
const CGSize CGSizeZero = {0,0};

#pragma mark CGAffineTransform

/*
 * These are value-only operations.  Computing them in ARM32 keeps CGFloat as
 * float and avoids both a host transition and the incompatible ARM64 struct
 * return ABI.
 *
 * The 10.3 SDK maps a few public spellings to private static-inline helpers.
 * Undefine those mappings here so the guest framework still exports the
 * public ABI symbols found in CoreGraphics.tbd.
 */
#undef CGAffineTransformMake
#undef CGPointApplyAffineTransform
#undef CGPointEqualToPoint
#undef CGSizeApplyAffineTransform
#undef CGSizeEqualToSize

CGAffineTransform CGAffineTransformMake(
        CGFloat a, CGFloat b, CGFloat c, CGFloat d,
        CGFloat tx, CGFloat ty) {
    return (CGAffineTransform){a, b, c, d, tx, ty};
}

CGAffineTransform CGAffineTransformMakeTranslation(CGFloat tx, CGFloat ty) {
    return (CGAffineTransform){1, 0, 0, 1, tx, ty};
}

CGAffineTransform CGAffineTransformMakeScale(CGFloat sx, CGFloat sy) {
    return (CGAffineTransform){sx, 0, 0, sy, 0, 0};
}

CGAffineTransform CGAffineTransformMakeRotation(CGFloat angle) {
    CGFloat sine = (CGFloat)sin((double)angle);
    CGFloat cosine = (CGFloat)cos((double)angle);
    const CGFloat epsilon = 0x1p-22f;
    if(fabsf(sine) < epsilon) sine = 0;
    else if(fabsf(sine - 1) < epsilon) sine = 1;
    if(fabsf(cosine) < epsilon) cosine = 0;
    else if(fabsf(cosine - 1) < epsilon) cosine = 1;
    return (CGAffineTransform){cosine, sine, -sine, cosine, 0, 0};
}

bool CGAffineTransformIsIdentity(CGAffineTransform transform) {
    return transform.a == 1 && transform.b == 0 &&
        transform.c == 0 && transform.d == 1 &&
        transform.tx == 0 && transform.ty == 0;
}

bool CGAffineTransformEqualToTransform(
        CGAffineTransform first, CGAffineTransform second) {
    return first.a == second.a && first.b == second.b &&
        first.c == second.c && first.d == second.d &&
        first.tx == second.tx && first.ty == second.ty;
}

CGAffineTransform CGAffineTransformInvert(CGAffineTransform transform) {
    const CGFloat determinant =
        transform.a * transform.d - transform.c * transform.b;
    if(determinant == 0) return transform;
    const CGFloat inverse = 1.0f / determinant;
    return (CGAffineTransform){
        transform.d * inverse,
        -transform.b * inverse,
        -transform.c * inverse,
        transform.a * inverse,
        (transform.c * transform.ty -
            transform.d * transform.tx) * inverse,
        (transform.b * transform.tx -
            transform.a * transform.ty) * inverse,
    };
}

CGAffineTransform CGAffineTransformConcat(CGAffineTransform first,
                                          CGAffineTransform second) {
    return (CGAffineTransform){
        (CGFloat)((double)first.a * second.a +
                  (double)first.b * second.c),
        (CGFloat)((double)first.a * second.b +
                  (double)first.b * second.d),
        (CGFloat)((double)first.c * second.a +
                  (double)first.d * second.c),
        (CGFloat)((double)first.c * second.b +
                  (double)first.d * second.d),
        (CGFloat)((double)first.tx * second.a +
                  (double)first.ty * second.c + second.tx),
        (CGFloat)((double)first.tx * second.b +
                  (double)first.ty * second.d + second.ty),
    };
}

static CGAffineTransform LC32CGAffineTransformConcat(
        CGAffineTransform first, CGAffineTransform second) {
    return (CGAffineTransform){
        (CGFloat)((double)first.a * second.a +
                  (double)first.b * second.c),
        (CGFloat)((double)first.a * second.b +
                  (double)first.b * second.d),
        (CGFloat)((double)first.c * second.a +
                  (double)first.d * second.c),
        (CGFloat)((double)first.c * second.b +
                  (double)first.d * second.d),
        (CGFloat)((double)first.tx * second.a +
                  (double)first.ty * second.c + second.tx),
        (CGFloat)((double)first.tx * second.b +
                  (double)first.ty * second.d + second.ty),
    };
}

CGAffineTransform CGAffineTransformTranslate(
        CGAffineTransform transform, CGFloat tx, CGFloat ty) {
    return LC32CGAffineTransformConcat(
        CGAffineTransformMakeTranslation(tx, ty), transform);
}

CGAffineTransform CGAffineTransformScale(
        CGAffineTransform transform, CGFloat sx, CGFloat sy) {
    return LC32CGAffineTransformConcat(
        CGAffineTransformMakeScale(sx, sy), transform);
}

CGAffineTransform CGAffineTransformRotate(
        CGAffineTransform transform, CGFloat angle) {
    return LC32CGAffineTransformConcat(
        CGAffineTransformMakeRotation(angle), transform);
}

CGPoint CGPointApplyAffineTransform(
        CGPoint point, CGAffineTransform transform) {
    return CGPointMake(
        point.x * transform.a + point.y * transform.c + transform.tx,
        point.x * transform.b + point.y * transform.d + transform.ty);
}

bool CGPointEqualToPoint(CGPoint first, CGPoint second) {
    return first.x == second.x && first.y == second.y;
}

CGSize CGSizeApplyAffineTransform(
        CGSize size, CGAffineTransform transform) {
    return CGSizeMake(
        size.width * transform.a + size.height * transform.c,
        size.width * transform.b + size.height * transform.d);
}

bool CGSizeEqualToSize(CGSize first, CGSize second) {
    return first.width == second.width && first.height == second.height;
}

// We don't call host functions if possible to avoid performance cost.
static CGRect LC32CGRectStandardized(CGRect rect) {
    if(rect.size.width < 0) {
        rect.origin.x += rect.size.width;
        rect.size.width = -rect.size.width;
    }
    if(rect.size.height < 0) {
        rect.origin.y += rect.size.height;
        rect.size.height = -rect.size.height;
    }
    return rect;
}

CGRect CGRectStandardize(CGRect rect) {
    return LC32CGRectStandardized(rect);
}

CGFloat CGRectGetMinX(CGRect rect) {
    return rect.size.width < 0
        ? rect.origin.x + rect.size.width : rect.origin.x;
}

CGFloat CGRectGetMaxX(CGRect rect) {
    return rect.size.width < 0
        ? rect.origin.x : rect.origin.x + rect.size.width;
}

CGFloat CGRectGetMidX(CGRect rect) {
    return CGRectGetMinX(rect) +
           ((CGRectGetMaxX(rect) - CGRectGetMinX(rect)) / 2.f);
}

CGFloat CGRectGetMinY(CGRect rect) {
    return rect.size.height < 0
        ? rect.origin.y + rect.size.height : rect.origin.y;
}

CGFloat CGRectGetMaxY(CGRect rect) {
    return rect.size.height < 0
        ? rect.origin.y : rect.origin.y + rect.size.height;
}

CGFloat CGRectGetMidY(CGRect rect) {
    return CGRectGetMinY(rect) +
           ((CGRectGetMaxY(rect) - CGRectGetMinY(rect)) / 2.f);
}

CGFloat CGRectGetWidth(CGRect rect) {
    return fabsf(rect.size.width);
}

CGFloat CGRectGetHeight(CGRect rect) {
    return fabsf(rect.size.height);
}

bool CGRectContainsPoint(CGRect rect, CGPoint point) {
    if(CGRectIsEmpty(rect)) return false;
    return point.x >= CGRectGetMinX(rect) &&
        point.x < CGRectGetMaxX(rect) &&
        point.y >= CGRectGetMinY(rect) &&
        point.y < CGRectGetMaxY(rect);
}

CGRect CGRectInset(CGRect rect, CGFloat dx, CGFloat dy) {
    rect = LC32CGRectStandardized(rect);
    if(CGRectIsNull(rect)) return rect;
    rect.origin.x += dx;
    rect.origin.y += dy;
    rect.size.width -= dx * 2;
    rect.size.height -= dy * 2;
    if(rect.size.width < 0 || rect.size.height < 0) return CGRectNull;
    return rect;
}

CGRect CGRectOffset(CGRect rect, CGFloat dx, CGFloat dy) {
    rect = LC32CGRectStandardized(rect);
    if(CGRectIsNull(rect)) return rect;
    rect.origin.x += dx;
    rect.origin.y += dy;
    return rect;
}

CGRect CGRectIntegral(CGRect rect) {
    if(CGRectIsNull(rect) || CGRectIsInfinite(rect)) return rect;
    const CGFloat minX = floorf(CGRectGetMinX(rect));
    const CGFloat minY = floorf(CGRectGetMinY(rect));
    const CGFloat maxX = ceilf(CGRectGetMaxX(rect));
    const CGFloat maxY = ceilf(CGRectGetMaxY(rect));
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

bool CGRectIsEmpty(CGRect rect) {
    return CGRectIsNull(rect) || rect.size.width == 0 ||
        rect.size.height == 0;
}

bool CGRectIntersectsRect(CGRect a, CGRect b) {
    return !CGRectIsNull(CGRectIntersection(a, b));
}

CGRect CGRectIntersection(CGRect a, CGRect b) {
    if(CGRectIsEmpty(a) || CGRectIsEmpty(b)) return CGRectNull;

    const CGFloat minX = MAX(CGRectGetMinX(a), CGRectGetMinX(b));
    const CGFloat minY = MAX(CGRectGetMinY(a), CGRectGetMinY(b));
    const CGFloat maxX = MIN(CGRectGetMaxX(a), CGRectGetMaxX(b));
    const CGFloat maxY = MIN(CGRectGetMaxY(a), CGRectGetMaxY(b));
    if(!(minX < maxX && minY < maxY)) return CGRectNull;
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

CGRect CGRectUnion(CGRect a, CGRect b) {
    if(CGRectIsNull(a)) return b;
    if(CGRectIsNull(b)) return a;
    const CGFloat minX = MIN(CGRectGetMinX(a), CGRectGetMinX(b));
    const CGFloat minY = MIN(CGRectGetMinY(a), CGRectGetMinY(b));
    const CGFloat maxX = MAX(CGRectGetMaxX(a), CGRectGetMaxX(b));
    const CGFloat maxY = MAX(CGRectGetMaxY(a), CGRectGetMaxY(b));
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

CGRect CGRectApplyAffineTransform(CGRect rect, CGAffineTransform transform) {
    if(CGRectIsNull(rect) || CGRectIsInfinite(rect)) return rect;
    const CGPoint corners[] = {
        CGPointApplyAffineTransform(
            CGPointMake(CGRectGetMinX(rect), CGRectGetMinY(rect)),
            transform),
        CGPointApplyAffineTransform(
            CGPointMake(CGRectGetMaxX(rect), CGRectGetMinY(rect)),
            transform),
        CGPointApplyAffineTransform(
            CGPointMake(CGRectGetMinX(rect), CGRectGetMaxY(rect)),
            transform),
        CGPointApplyAffineTransform(
            CGPointMake(CGRectGetMaxX(rect), CGRectGetMaxY(rect)),
            transform),
    };
    CGFloat minX = corners[0].x;
    CGFloat minY = corners[0].y;
    CGFloat maxX = corners[0].x;
    CGFloat maxY = corners[0].y;
    for(unsigned int index = 1; index < 4; index++) {
        minX = MIN(minX, corners[index].x);
        minY = MIN(minY, corners[index].y);
        maxX = MAX(maxX, corners[index].x);
        maxY = MAX(maxY, corners[index].y);
    }
    return CGRectMake(minX, minY, maxX - minX, maxY - minY);
}

void CGRectDivide(CGRect rect, CGRect *slice, CGRect *remainder,
                  CGFloat amount, CGRectEdge edge) {
    CGRect normalized = rect;
    const CGFloat minX = MIN(CGRectGetMinX(rect), CGRectGetMaxX(rect));
    const CGFloat minY = MIN(CGRectGetMinY(rect), CGRectGetMaxY(rect));
    normalized.origin = CGPointMake(minX, minY);
    normalized.size = CGSizeMake(fabsf(rect.size.width),
                                 fabsf(rect.size.height));
    const BOOL vertical = edge == CGRectMinYEdge || edge == CGRectMaxYEdge;
    const CGFloat extent = vertical
        ? normalized.size.height : normalized.size.width;
    const CGFloat clampedAmount = MIN(MAX(amount, 0), extent);
    CGRect first = normalized;
    CGRect rest = normalized;
    if(vertical) {
        first.size.height = clampedAmount;
        rest.size.height = extent - clampedAmount;
        if(edge == CGRectMinYEdge) {
            rest.origin.y += clampedAmount;
        } else {
            first.origin.y += extent - clampedAmount;
        }
    } else {
        first.size.width = clampedAmount;
        rest.size.width = extent - clampedAmount;
        if(edge == CGRectMinXEdge) {
            rest.origin.x += clampedAmount;
        } else {
            first.origin.x += extent - clampedAmount;
        }
    }
    if(slice) *slice = first;
    if(remainder) *remainder = rest;
}

bool CGRectEqualToRect(CGRect a, CGRect b) {
    a = LC32CGRectStandardized(a);
    b = LC32CGRectStandardized(b);
    return CGPointEqualToPoint(a.origin, b.origin) &&
           CGSizeEqualToSize(a.size, b.size);
}

bool CGRectIsInfinite(CGRect rect) {
    return CGRectEqualToRect(rect, CGRectInfinite);
}

bool CGRectIsNull(CGRect rect) {
    return rect.origin.x == INFINITY || rect.origin.y == INFINITY;
}

bool CGRectContainsRect(CGRect a, CGRect b) {
    if(CGRectIsNull(a) || CGRectIsNull(b)) return false;
    return CGRectGetMinX(b) >= CGRectGetMinX(a) &&
        CGRectGetMaxX(b) <= CGRectGetMaxX(a) &&
        CGRectGetMinY(b) >= CGRectGetMinY(a) &&
        CGRectGetMaxY(b) <= CGRectGetMaxY(a);
}

#pragma mark Wave 6 CoreGraphics additions

void CGPathAddArc(CGMutablePathRef path, const CGAffineTransform *m,
                  CGFloat x, CGFloat y, CGFloat radius,
                  CGFloat startAngle, CGFloat endAngle, bool clockwise) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddArc,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(x), LC32_CG_F32(y), LC32_CG_F32(radius),
        LC32_CG_F32(startAngle), LC32_CG_F32(endAngle),
        LC32_CG_U32(clockwise != false));
}

void CGPathAddRelativeArc(CGMutablePathRef path, const CGAffineTransform *m,
                          CGFloat x, CGFloat y, CGFloat radius,
                          CGFloat startAngle, CGFloat delta) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddRelativeArc,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(x), LC32_CG_F32(y), LC32_CG_F32(radius),
        LC32_CG_F32(startAngle), LC32_CG_F32(delta));
}

void CGPathAddLines(CGMutablePathRef path, const CGAffineTransform *m,
                    const CGPoint *points, size_t count) {
    if(!path || !points || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddLines,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_U32((uintptr_t)points), LC32_CG_U32(count));
}

void CGPathAddRects(CGMutablePathRef path, const CGAffineTransform *m,
                    const CGRect *rects, size_t count) {
    if(!path || !rects || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddRects,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_U32((uintptr_t)rects), LC32_CG_U32(count));
}

void CGPathAddPath(CGMutablePathRef path1, const CGAffineTransform *m,
                   CGPathRef path2) {
    if(!path1 || !path2) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddPath,
        LC32_CG_HOST(path1), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_HOST(path2));
}

void CGPathAddRoundedRect(CGMutablePathRef path, const CGAffineTransform *m,
                          CGRect rect, CGFloat cornerWidth,
                          CGFloat cornerHeight) {
    if(!path) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathAddRoundedRect,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_F32(cornerWidth), LC32_CG_F32(cornerHeight));
}

CGPathRef CGPathCreateWithRect(CGRect rect, const CGAffineTransform *m) {
    return (CGPathRef)LC32_CG_CALL(LC32CoreGraphicsOpPathCreateWithRect,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0);
}

CGPathRef CGPathCreateWithEllipseInRect(CGRect rect,
                                        const CGAffineTransform *m) {
    return (CGPathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateWithEllipseInRect,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0);
}

CGPathRef CGPathCreateWithRoundedRect(CGRect rect, CGFloat cornerWidth,
                                      CGFloat cornerHeight,
                                      const CGAffineTransform *m) {
    return (CGPathRef)LC32_CG_CALL(LC32CoreGraphicsOpPathCreateWithRoundedRect,
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_F32(cornerWidth), LC32_CG_F32(cornerHeight),
        LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0);
}

CGPathRef CGPathCreateCopyByTransformingPath(CGPathRef path,
                                             const CGAffineTransform *m) {
    if(!path) return NULL;
    return (CGPathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateCopyByTransformingPath,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0);
}

CGMutablePathRef CGPathCreateMutableCopyByTransformingPath(
        CGPathRef path, const CGAffineTransform *m) {
    if(!path) return NULL;
    return (CGMutablePathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateMutableCopyByTransformingPath,
        LC32_CG_HOST(path), LC32_CG_U32(m != NULL),
        m ? LC32_CG_F32(m->a) : 0, m ? LC32_CG_F32(m->b) : 0,
        m ? LC32_CG_F32(m->c) : 0, m ? LC32_CG_F32(m->d) : 0,
        m ? LC32_CG_F32(m->tx) : 0, m ? LC32_CG_F32(m->ty) : 0);
}

void CGContextSetLineDash(CGContextRef context, CGFloat phase,
                          const CGFloat *lengths, size_t count) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextSetLineDash,
        LC32_CG_HOST(context), LC32_CG_F32(phase),
        LC32_CG_U32((uintptr_t)lengths), LC32_CG_U32(count));
}

void CGContextFillRects(CGContextRef context, const CGRect *rects,
                        size_t count) {
    if(!context || !rects || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextFillRects,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)rects),
        LC32_CG_U32(count));
}

void CGContextStrokeRectWithWidth(CGContextRef context, CGRect rect,
                                  CGFloat width) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextStrokeRectWithWidth,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_F32(width));
}

void CGContextClipToRects(CGContextRef context, const CGRect *rects,
                          size_t count) {
    if(!context || !rects || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextClipToRects,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)rects),
        LC32_CG_U32(count));
}

void CGContextAddRects(CGContextRef context, const CGRect *rects,
                       size_t count) {
    if(!context || !rects || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextAddRects,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)rects),
        LC32_CG_U32(count));
}

void CGContextBeginTransparencyLayerWithRect(CGContextRef context, CGRect rect,
                                             CFDictionaryRef auxInfo) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextBeginTransparencyLayerWithRect,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_HOST(auxInfo));
}

CGContextRef CGBitmapContextCreateWithData(
        void *data, size_t width, size_t height, size_t bitsPerComponent,
        size_t bytesPerRow, CGColorSpaceRef space, CGBitmapInfo bitmapInfo,
        CGBitmapContextReleaseDataCallback releaseCallback, void *releaseInfo) {
    return (CGContextRef)LC32_CG_CALL(
        LC32CoreGraphicsOpBitmapContextCreateWithData,
        LC32_CG_U32((uintptr_t)data), LC32_CG_U32(width),
        LC32_CG_U32(height), LC32_CG_U32(bitsPerComponent),
        LC32_CG_U32(bytesPerRow), LC32_CG_HOST(space),
        LC32_CG_U32(bitmapInfo), LC32_CG_U32((uintptr_t)releaseCallback),
        LC32_CG_U32((uintptr_t)releaseInfo));
}

CGColorSpaceRef CGColorSpaceCreateIndexed(CGColorSpaceRef baseSpace,
                                          size_t lastIndex,
                                          const unsigned char *colorTable) {
    if(!baseSpace || !colorTable) return NULL;
    return (CGColorSpaceRef)LC32_CG_CALL(
        LC32CoreGraphicsOpColorSpaceCreateIndexed,
        LC32_CG_HOST(baseSpace), LC32_CG_U32(lastIndex),
        LC32_CG_U32((uintptr_t)colorTable));
}

CGDataConsumerRef CGDataConsumerCreateWithCFData(CFMutableDataRef data) {
    if(!data) return NULL;
    CGDataConsumerRef consumer = (CGDataConsumerRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataConsumerCreateWithCFData,
        LC32_CG_HOST(data));
    if(consumer) {
        objc_setAssociatedObject((id)consumer, kLC32CGDataConsumerData,
            (id)data, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return consumer;
}

CGDataConsumerRef CGDataConsumerCreateWithURL(CFURLRef url) {
    return url ? (CGDataConsumerRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataConsumerCreateWithURL,
        LC32_CG_HOST(url)) : NULL;
}

CGDataConsumerRef CGDataConsumerRetain(CGDataConsumerRef consumer) {
    return consumer ? (CGDataConsumerRef)LC32_CG_CALL(
        LC32CoreGraphicsOpDataConsumerRetain,
        LC32_CG_HOST(consumer)) : NULL;
}

void CGDataConsumerRelease(CGDataConsumerRef consumer) {
    if(!consumer) return;
    const uint64_t hostConsumer = LC32_CG_HOST(consumer);
    [(id)consumer LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpDataConsumerRelease, hostConsumer);
}

CGPDFDocumentRef CGPDFDocumentCreateWithURL(CFURLRef url) {
    return url ? (CGPDFDocumentRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFDocumentCreateWithURL,
        LC32_CG_HOST(url)) : NULL;
}

CGPDFDocumentRef CGPDFDocumentCreateWithProvider(CGDataProviderRef provider) {
    return provider ? (CGPDFDocumentRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFDocumentCreateWithProvider,
        LC32_CG_HOST(provider)) : NULL;
}

size_t CGPDFDocumentGetNumberOfPages(CGPDFDocumentRef document) {
    return document ? (size_t)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFDocumentGetNumberOfPages,
        LC32_CG_HOST(document)) : 0;
}

CGPDFPageRef CGPDFDocumentGetPage(CGPDFDocumentRef document,
                                  size_t pageNumber) {
    if(!document) return NULL;
    static char key;
    CGPDFPageRef result = (CGPDFPageRef)(uintptr_t)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFDocumentGetPage,
        LC32_CG_HOST(document), LC32_CG_U32(pageNumber));
    LC32CoreGraphicsAnchorBorrowed(document, &key, result);
    return result;
}

static pthread_once_t LC32CoreGraphicsPDFOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32CoreGraphicsPDFAddress;

static void LC32CoreGraphicsResolvePDF(void) {
    LC32CoreGraphicsPDFAddress =
        LC32Dlsym("LC32_CoreGraphics_PDF_Dispatch", YES);
}

static uint32_t LC32CoreGraphicsPDFDispatch(uint32_t op,
                                            const uint64_t *slots,
                                            uint32_t slotCount) {
    if(slotCount > LC32CoreGraphicsMaxSlots) return 0;
    pthread_once(&LC32CoreGraphicsPDFOnce, LC32CoreGraphicsResolvePDF);
    if(!LC32CoreGraphicsPDFAddress) return 0;
    LC32CoreGraphicsCall call = {
        .version = LC32CoreGraphicsABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32CoreGraphicsPDFAddress,
        op, (uint32_t)(uintptr_t)&call);
}

int CGPDFPageGetRotationAngle(CGPDFPageRef page) {
    if(!page) return 0;
    const uint64_t slots[] = { LC32_CG_HOST(page) };
    return (int)LC32CoreGraphicsPDFDispatch(1, slots, 1);
}

bool CGPDFDocumentIsEncrypted(CGPDFDocumentRef document) {
    if(!document) return false;
    const uint64_t slots[] = { LC32_CG_HOST(document) };
    return LC32CoreGraphicsPDFDispatch(2, slots, 1) != 0;
}

bool CGPDFDocumentIsUnlocked(CGPDFDocumentRef document) {
    if(!document) return false;
    const uint64_t slots[] = { LC32_CG_HOST(document) };
    return LC32CoreGraphicsPDFDispatch(3, slots, 1) != 0;
}

bool CGPDFDocumentUnlockWithPassword(CGPDFDocumentRef document,
                                     const char *password) {
    if(!document) return false;
    const uint64_t slots[] = {
        LC32_CG_HOST(document),
        LC32_CG_U32((uintptr_t)password),
    };
    return LC32CoreGraphicsPDFDispatch(4, slots, 2) != 0;
}

CGPDFPageRef CGPDFPageRetain(CGPDFPageRef page) {
    if(!page) return NULL;
    const uint64_t slots[] = { LC32_CG_HOST(page) };
    return (CGPDFPageRef)(uintptr_t)LC32CoreGraphicsPDFDispatch(5, slots, 1);
}

void CGPDFPageRelease(CGPDFPageRef page) {
    if(!page) return;
    const uint64_t hostPage = LC32_CG_HOST(page);
    [(id)page LC32_releaseGuestOwnershipOnly];
    const uint64_t slots[] = { hostPage };
    (void)LC32CoreGraphicsPDFDispatch(6, slots, 1);
}

CGPDFDocumentRef CGPDFDocumentRetain(CGPDFDocumentRef document) {
    return document ? (CGPDFDocumentRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFDocumentRetain,
        LC32_CG_HOST(document)) : NULL;
}

void CGPDFDocumentRelease(CGPDFDocumentRef document) {
    if(!document) return;
    const uint64_t hostDocument = LC32_CG_HOST(document);
    [(id)document LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpPDFDocumentRelease, hostDocument);
}

CGRect CGPDFPageGetBoxRect(CGPDFPageRef page, CGPDFBox box) {
    CGRect rect = CGRectZero;
    if(page) LC32_CG_CALL(LC32CoreGraphicsOpPDFPageGetBoxRect,
        LC32_CG_HOST(page), LC32_CG_U32(box),
        LC32_CG_U32((uintptr_t)&rect));
    return rect;
}

CGAffineTransform CGPDFPageGetDrawingTransform(CGPDFPageRef page, CGPDFBox box,
                                               CGRect rect, int rotate,
                                               bool preserveAspectRatio) {
    CGAffineTransform result = CGAffineTransformIdentity;
    if(page) LC32_CG_CALL(LC32CoreGraphicsOpPDFPageGetDrawingTransform,
        LC32_CG_HOST(page), LC32_CG_U32(box),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_U32(rotate), LC32_CG_U32(preserveAspectRatio != false),
        LC32_CG_U32((uintptr_t)&result));
    return result;
}

void CGContextDrawPDFPage(CGContextRef context, CGPDFPageRef page) {
    if(!context || !page) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawPDFPage,
        LC32_CG_HOST(context), LC32_CG_HOST(page));
}

#pragma mark Wave 7 CoreGraphics legacy & remaining gaps

void CGContextSelectFont(CGContextRef context, const char *name, CGFloat size,
                         CGTextEncoding textEncoding) {
    if(!context || !name) return;
    const size_t length = strnlen(name, LC32CoreGraphicsMaximumFilenameBytes + 1);
    if(length > LC32CoreGraphicsMaximumFilenameBytes) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextSelectFont,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)name),
        LC32_CG_U32(length), LC32_CG_F32(size), LC32_CG_U32(textEncoding));
}

void CGContextShowText(CGContextRef context, const char *string, size_t length) {
    if(!context || !string || !length) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextShowText,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)string),
        LC32_CG_U32(length));
}

void CGContextShowTextAtPoint(CGContextRef context, CGFloat x, CGFloat y,
                              const char *string, size_t length) {
    if(!context || !string || !length) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextShowTextAtPoint,
        LC32_CG_HOST(context), LC32_CG_F32(x), LC32_CG_F32(y),
        LC32_CG_U32((uintptr_t)string), LC32_CG_U32(length));
}

void CGContextShowGlyphsWithAdvances(CGContextRef context,
                                     const CGGlyph *glyphs,
                                     const CGSize *advances, size_t count) {
    if(!context || !glyphs || !advances || !count) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextShowGlyphsWithAdvances,
        LC32_CG_HOST(context), LC32_CG_U32((uintptr_t)glyphs),
        LC32_CG_U32((uintptr_t)advances), LC32_CG_U32(count));
}

CGImageRef CGImageCreateWithMaskingColors(CGImageRef image,
                                          const CGFloat *components) {
    if(!image || !components) return NULL;
    return (CGImageRef)LC32_CG_CALL(
        LC32CoreGraphicsOpImageCreateWithMaskingColors,
        LC32_CG_HOST(image), LC32_CG_U32((uintptr_t)components));
}

void CGColorSpaceGetColorTable(CGColorSpaceRef space, uint8_t *table) {
    if(!space || !table) return;
    LC32_CG_CALL(LC32CoreGraphicsOpColorSpaceGetColorTable,
        LC32_CG_HOST(space), LC32_CG_U32((uintptr_t)table));
}

void CGContextDrawLayerInRect(CGContextRef context, CGRect rect,
                              CGLayerRef layer) {
    if(!context || !layer) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawLayerInRect,
        LC32_CG_HOST(context),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height),
        LC32_CG_HOST(layer));
}

CGPathRef CGPathCreateCopyByStrokingPath(CGPathRef path,
                                         const CGAffineTransform *transform,
                                         CGFloat lineWidth, CGLineCap lineCap,
                                         CGLineJoin lineJoin,
                                         CGFloat miterLimit) {
    if(!path) return NULL;
    return (CGPathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateCopyByStrokingPath,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(lineWidth), LC32_CG_U32(lineCap),
        LC32_CG_U32(lineJoin), LC32_CG_F32(miterLimit));
}

CGPathRef CGPathCreateCopyByDashingPath(CGPathRef path,
                                        const CGAffineTransform *transform,
                                        CGFloat phase, const CGFloat *lengths,
                                        size_t count) {
    if(!path) return NULL;
    return (CGPathRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPathCreateCopyByDashingPath,
        LC32_CG_HOST(path), LC32_CG_U32(transform != NULL),
        transform ? LC32_CG_F32(transform->a) : 0,
        transform ? LC32_CG_F32(transform->b) : 0,
        transform ? LC32_CG_F32(transform->c) : 0,
        transform ? LC32_CG_F32(transform->d) : 0,
        transform ? LC32_CG_F32(transform->tx) : 0,
        transform ? LC32_CG_F32(transform->ty) : 0,
        LC32_CG_F32(phase), LC32_CG_U32((uintptr_t)lengths),
        LC32_CG_U32(count));
}

void CGPathApply(CGPathRef path, void *info, CGPathApplierFunction function) {
    if(!path || !function) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPathApply,
        LC32_CG_HOST(path), LC32_CG_U32((uintptr_t)info),
        LC32_CG_U32((uintptr_t)function));
}

CGShadingRef CGShadingCreateAxial(CGColorSpaceRef space, CGPoint start,
                                  CGPoint end, CGFunctionRef function,
                                  bool extendStart, bool extendEnd) {
    if(!space || !function) return NULL;
    return (CGShadingRef)LC32_CG_CALL(LC32CoreGraphicsOpShadingCreateAxial,
        LC32_CG_HOST(space), LC32_CG_F32(start.x), LC32_CG_F32(start.y),
        LC32_CG_F32(end.x), LC32_CG_F32(end.y), LC32_CG_HOST(function),
        LC32_CG_U32(extendStart != false), LC32_CG_U32(extendEnd != false));
}

CGShadingRef CGShadingCreateRadial(CGColorSpaceRef space, CGPoint start,
                                   CGFloat startRadius, CGPoint end,
                                   CGFloat endRadius, CGFunctionRef function,
                                   bool extendStart, bool extendEnd) {
    if(!space || !function) return NULL;
    return (CGShadingRef)LC32_CG_CALL(LC32CoreGraphicsOpShadingCreateRadial,
        LC32_CG_HOST(space), LC32_CG_F32(start.x), LC32_CG_F32(start.y),
        LC32_CG_F32(startRadius), LC32_CG_F32(end.x), LC32_CG_F32(end.y),
        LC32_CG_F32(endRadius), LC32_CG_HOST(function),
        LC32_CG_U32(extendStart != false), LC32_CG_U32(extendEnd != false));
}

CGShadingRef CGShadingRetain(CGShadingRef shading) {
    return shading ? (CGShadingRef)LC32_CG_CALL(
        LC32CoreGraphicsOpShadingRetain, LC32_CG_HOST(shading)) : NULL;
}

void CGShadingRelease(CGShadingRef shading) {
    if(!shading) return;
    const uint64_t hostShading = LC32_CG_HOST(shading);
    [(id)shading LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpShadingRelease, hostShading);
}

void CGContextDrawShading(CGContextRef context, CGShadingRef shading) {
    if(!context || !shading) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextDrawShading,
        LC32_CG_HOST(context), LC32_CG_HOST(shading));
}

CGFunctionRef CGFunctionCreate(void *info, size_t domainDimension,
                               const CGFloat *domain, size_t rangeDimension,
                               const CGFloat *range,
                               const CGFunctionCallbacks *callbacks) {
    if(!callbacks || callbacks->version != 0 || !callbacks->evaluate)
        return NULL;
    return (CGFunctionRef)LC32_CG_CALL(LC32CoreGraphicsOpFunctionCreate,
        LC32_CG_U32((uintptr_t)info), LC32_CG_U32(domainDimension),
        LC32_CG_U32((uintptr_t)domain), LC32_CG_U32(rangeDimension),
        LC32_CG_U32((uintptr_t)range),
        LC32_CG_U32((uintptr_t)callbacks->evaluate),
        LC32_CG_U32((uintptr_t)callbacks->releaseInfo));
}

CGFunctionRef CGFunctionRetain(CGFunctionRef function) {
    return function ? (CGFunctionRef)LC32_CG_CALL(
        LC32CoreGraphicsOpFunctionRetain, LC32_CG_HOST(function)) : NULL;
}

void CGFunctionRelease(CGFunctionRef function) {
    if(!function) return;
    const uint64_t hostFunction = LC32_CG_HOST(function);
    [(id)function LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpFunctionRelease, hostFunction);
}

CGPatternRef CGPatternCreate(void *info, CGRect bounds,
                             CGAffineTransform matrix, CGFloat xStep,
                             CGFloat yStep, CGPatternTiling tiling,
                             bool isColored,
                             const CGPatternCallbacks *callbacks) {
    if(!callbacks || callbacks->version != 0) return NULL;
    const uint64_t packedTilingColored =
        ((uint64_t)(uint32_t)tiling) |
        ((uint64_t)(isColored ? 1u : 0u) << 32);
    return (CGPatternRef)LC32_CG_CALL(LC32CoreGraphicsOpPatternCreate,
        LC32_CG_U32((uintptr_t)info),
        LC32_CG_F32(bounds.origin.x), LC32_CG_F32(bounds.origin.y),
        LC32_CG_F32(bounds.size.width), LC32_CG_F32(bounds.size.height),
        LC32_CG_F32(matrix.a), LC32_CG_F32(matrix.b),
        LC32_CG_F32(matrix.c), LC32_CG_F32(matrix.d),
        LC32_CG_F32(matrix.tx), LC32_CG_F32(matrix.ty),
        LC32_CG_F32(xStep), LC32_CG_F32(yStep),
        packedTilingColored,
        LC32_CG_U32((uintptr_t)callbacks->drawPattern),
        LC32_CG_U32((uintptr_t)callbacks->releaseInfo));
}

CGPatternRef CGPatternRetain(CGPatternRef pattern) {
    return pattern ? (CGPatternRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPatternRetain, LC32_CG_HOST(pattern)) : NULL;
}

void CGPatternRelease(CGPatternRef pattern) {
    if(!pattern) return;
    const uint64_t hostPattern = LC32_CG_HOST(pattern);
    [(id)pattern LC32_releaseGuestOwnershipOnly];
    LC32_CG_CALL(LC32CoreGraphicsOpPatternRelease, hostPattern);
}

CFTypeID CGPatternGetTypeID(void) {
    return (CFTypeID)LC32_CG_CALL0(LC32CoreGraphicsOpPatternGetTypeID);
}

CGColorRef CGColorCreateWithPattern(CGColorSpaceRef space,
                                    CGPatternRef pattern,
                                    const CGFloat *components) {
    if(!space || !pattern || !components) return NULL;
    return (CGColorRef)LC32_CG_CALL(LC32CoreGraphicsOpColorCreateWithPattern,
        LC32_CG_HOST(space), LC32_CG_HOST(pattern),
        LC32_CG_U32((uintptr_t)components));
}

void CGContextSetFillPattern(CGContextRef context, CGPatternRef pattern,
                             const CGFloat *components) {
    if(!context || !pattern || !components) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextSetFillPattern,
        LC32_CG_HOST(context), LC32_CG_HOST(pattern),
        LC32_CG_U32((uintptr_t)components));
}

void CGContextSetStrokePattern(CGContextRef context, CGPatternRef pattern,
                               const CGFloat *components) {
    if(!context || !pattern || !components) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextSetStrokePattern,
        LC32_CG_HOST(context), LC32_CG_HOST(pattern),
        LC32_CG_U32((uintptr_t)components));
}

void CGContextSetPatternPhase(CGContextRef context, CGSize phase) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpContextSetPatternPhase,
        LC32_CG_HOST(context), LC32_CG_F32(phase.width),
        LC32_CG_F32(phase.height));
}

CGContextRef CGPDFContextCreate(CGDataConsumerRef consumer,
                                const CGRect *mediaBox,
                                CFDictionaryRef auxiliaryInfo) {
    if(!consumer) return NULL;
    CGContextRef context = (CGContextRef)LC32_CG_CALL(
        LC32CoreGraphicsOpPDFContextCreate,
        LC32_CG_HOST(consumer),
        LC32_CG_U32(mediaBox != NULL),
        mediaBox ? LC32_CG_F32(mediaBox->origin.x) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->origin.y) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->size.width) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->size.height) : 0,
        LC32_CG_HOST(auxiliaryInfo));
    if(context) {
        id data = objc_getAssociatedObject((id)consumer,
            kLC32CGDataConsumerData);
        if(data) {
            objc_setAssociatedObject((id)context, kLC32CGPDFContextData,
                data, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    return context;
}

CGContextRef CGPDFContextCreateWithURL(CFURLRef url, const CGRect *mediaBox,
                                       CFDictionaryRef auxiliaryInfo) {
    if(!url) return NULL;
    return (CGContextRef)LC32_CG_CALL(LC32CoreGraphicsOpPDFContextCreateWithURL,
        LC32_CG_HOST(url),
        LC32_CG_U32(mediaBox != NULL),
        mediaBox ? LC32_CG_F32(mediaBox->origin.x) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->origin.y) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->size.width) : 0,
        mediaBox ? LC32_CG_F32(mediaBox->size.height) : 0,
        LC32_CG_HOST(auxiliaryInfo));
}

void CGPDFContextBeginPDFPage(CGContextRef context, CFDictionaryRef pageInfo) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPDFContextBeginPDFPage,
        LC32_CG_HOST(context), LC32_CG_HOST(pageInfo));
}

void CGPDFContextEndPDFPage(CGContextRef context) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPDFContextEndPDFPage,
        LC32_CG_HOST(context));
}

void CGPDFContextClose(CGContextRef context) {
    if(!context) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPDFContextClose, LC32_CG_HOST(context));
    id data = objc_getAssociatedObject((id)context, kLC32CGPDFContextData);
    if(data) {
        LC32CGInvalidateDataGuestBuffer(data);
    }
}

void CGPDFContextSetURLForRect(CGContextRef context, CFURLRef url,
                               CGRect rect) {
    if(!context || !url) return;
    LC32_CG_CALL(LC32CoreGraphicsOpPDFContextSetURLForRect,
        LC32_CG_HOST(context), LC32_CG_HOST(url),
        LC32_CG_F32(rect.origin.x), LC32_CG_F32(rect.origin.y),
        LC32_CG_F32(rect.size.width), LC32_CG_F32(rect.size.height));
}
