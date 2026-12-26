#import <CoreImage/CoreImage.h>
#import <CoreGraphics/CoreGraphics.h>
#import <LC32/LC32.h>

#include <dlfcn.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/* Stable public Core Image pixel-format encodings used by iOS 10.3. */
CIFormat kCIFormatA8 = 0x0101;
CIFormat kCIFormatR8 = 0x0105;
CIFormat kCIFormatRG8 = 0x0106;
CIFormat kCIFormatRGBA8 = 0x0108;
CIFormat kCIFormatARGB8 = 0x0109;
CIFormat kCIFormatBGRA8 = 0x010a;
CIFormat kCIFormatABGR8 = 0x010b;

CIFormat kCIFormatA16 = 0x0701;
CIFormat kCIFormatR16 = 0x0705;
CIFormat kCIFormatRG16 = 0x0706;

CIFormat kCIFormatAh = 0x0801;
CIFormat kCIFormatRh = 0x0805;
CIFormat kCIFormatRGh = 0x0806;
CIFormat kCIFormatRGBAh = 0x0808;

CIFormat kCIFormatAf = 0x0901;
CIFormat kCIFormatRf = 0x0905;
CIFormat kCIFormatRGf = 0x0906;
CIFormat kCIFormatRGBAf = 0x0908;

typedef struct LC32CoreGraphicsBitmapAPI {
    CGContextRef (*bitmapContextCreate)(void *, size_t, size_t, size_t, size_t,
                                        CGColorSpaceRef, CGBitmapInfo);
    void (*contextDrawImage)(CGContextRef, CGRect, CGImageRef);
    void (*contextFlush)(CGContextRef);
    void (*contextRelease)(CGContextRef);
    CGColorSpaceRef (*colorSpaceCreateDeviceRGB)(void);
    void (*colorSpaceRelease)(CGColorSpaceRef);
    void (*imageRelease)(CGImageRef);
} LC32CoreGraphicsBitmapAPI;

static pthread_once_t LC32CGBitmapAPIOnce = PTHREAD_ONCE_INIT;
static LC32CoreGraphicsBitmapAPI LC32CGBitmapAPI;

static void LC32ResolveCGBitmapAPI(void) {
    /* CoreImage guest shim does not explicitly link CoreGraphics at build
     * time; resolve the guest CoreGraphics shadow-buffer entry points lazily. */
    void *handle = dlopen(
        "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
        RTLD_LAZY);
    if(!handle) handle = RTLD_DEFAULT;

    LC32CGBitmapAPI.bitmapContextCreate =
        dlsym(handle, "CGBitmapContextCreate");
    LC32CGBitmapAPI.contextDrawImage =
        dlsym(handle, "CGContextDrawImage");
    LC32CGBitmapAPI.contextFlush =
        dlsym(handle, "CGContextFlush");
    LC32CGBitmapAPI.contextRelease =
        dlsym(handle, "CGContextRelease");
    LC32CGBitmapAPI.colorSpaceCreateDeviceRGB =
        dlsym(handle, "CGColorSpaceCreateDeviceRGB");
    LC32CGBitmapAPI.colorSpaceRelease =
        dlsym(handle, "CGColorSpaceRelease");
    LC32CGBitmapAPI.imageRelease =
        dlsym(handle, "CGImageRelease");
}

static BOOL LC32CIFormatToBitmapLayout(CIFormat format,
                                       size_t *bitsPerComponentOut,
                                       size_t *bytesPerPixelOut,
                                       CGBitmapInfo *bitmapInfoOut,
                                       BOOL *needsSwizzleFromRGBA8Out) {
    *needsSwizzleFromRGBA8Out = NO;
    if(format == kCIFormatRGBA8 || format == kCIFormatABGR8) {
        *bitsPerComponentOut = 8;
        *bytesPerPixelOut = 4;
        *bitmapInfoOut = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast |
                                        kCGBitmapByteOrder32Big);
        *needsSwizzleFromRGBA8Out = (format == kCIFormatABGR8);
        return YES;
    }
    if(format == kCIFormatARGB8) {
        *bitsPerComponentOut = 8;
        *bytesPerPixelOut = 4;
        *bitmapInfoOut = (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst |
                                        kCGBitmapByteOrder32Big);
        return YES;
    }
    if(format == kCIFormatBGRA8) {
        *bitsPerComponentOut = 8;
        *bytesPerPixelOut = 4;
        *bitmapInfoOut = (CGBitmapInfo)(kCGImageAlphaPremultipliedFirst |
                                        kCGBitmapByteOrder32Little);
        return YES;
    }
    if(format == kCIFormatA8) {
        *bitsPerComponentOut = 8;
        *bytesPerPixelOut = 1;
        *bitmapInfoOut = (CGBitmapInfo)kCGImageAlphaOnly;
        return YES;
    }
    if(format == kCIFormatR8) {
        *bitsPerComponentOut = 8;
        *bytesPerPixelOut = 1;
        *bitmapInfoOut = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast |
                                        kCGBitmapByteOrder32Big);
        *needsSwizzleFromRGBA8Out = YES;
        return YES;
    }
    return NO;
}

@implementation CIContext (LC32BitmapBridge)

- (void)render:(CIImage *)image
      toBitmap:(void *)data
      rowBytes:(ptrdiff_t)rowBytes
        bounds:(CGRect)bounds
        format:(CIFormat)format
    colorSpace:(CGColorSpaceRef)colorSpace {
    if(!image || !data || rowBytes <= 0) return;

    const double widthD = ceil(bounds.size.width);
    const double heightD = ceil(bounds.size.height);
    if(!(widthD > 0.0) || !(heightD > 0.0) ||
       !isfinite(widthD) || !isfinite(heightD)) {
        return;
    }
    const size_t width = (size_t)widthD;
    const size_t height = (size_t)heightD;
    const size_t stride = (size_t)rowBytes;

    pthread_once(&LC32CGBitmapAPIOnce, LC32ResolveCGBitmapAPI);
    if(!LC32CGBitmapAPI.bitmapContextCreate ||
       !LC32CGBitmapAPI.contextDrawImage ||
       !LC32CGBitmapAPI.contextFlush ||
       !LC32CGBitmapAPI.contextRelease) {
        return;
    }

    size_t bpc = 8;
    size_t bpp = 4;
    CGBitmapInfo bitmapInfo = (CGBitmapInfo)(kCGImageAlphaPremultipliedLast |
                                             kCGBitmapByteOrder32Big);
    BOOL needsSwizzle = NO;
    if(!LC32CIFormatToBitmapLayout(format, &bpc, &bpp, &bitmapInfo,
                                   &needsSwizzle)) {
        return;
    }
    if(width > SIZE_MAX / bpp || stride < width * bpp) {
        return;
    }

    /* Render via the bridged +1 createCGImage:fromRect:format:colorSpace: (or
     * fallback createCGImage:fromRect:) into a guest-backed CGBitmapContext so
     * CoreGraphics' shadow buffer copies the pixels back into guest memory. */
    CGColorSpaceRef ownedSpace = NULL;
    CGColorSpaceRef effectiveSpace = colorSpace;
    if(!effectiveSpace && format != kCIFormatA8 &&
       LC32CGBitmapAPI.colorSpaceCreateDeviceRGB) {
        ownedSpace = LC32CGBitmapAPI.colorSpaceCreateDeviceRGB();
        effectiveSpace = ownedSpace;
    }

    CGImageRef cgImage = NULL;
    if([self respondsToSelector:
            @selector(createCGImage:fromRect:format:colorSpace:)]) {
        cgImage = [self createCGImage:image
                             fromRect:bounds
                               format:format
                           colorSpace:effectiveSpace];
    }
    if(!cgImage && [self respondsToSelector:@selector(createCGImage:fromRect:)]) {
        cgImage = [self createCGImage:image fromRect:bounds];
    }
    if(!cgImage) {
        if(ownedSpace && LC32CGBitmapAPI.colorSpaceRelease) {
            LC32CGBitmapAPI.colorSpaceRelease(ownedSpace);
        }
        return;
    }

    const CGRect drawRect = CGRectMake(0, 0, (CGFloat)width, (CGFloat)height);
    if(!needsSwizzle) {
        CGContextRef ctx = LC32CGBitmapAPI.bitmapContextCreate(
            data, width, height, bpc, stride,
            (format == kCIFormatA8) ? NULL : effectiveSpace,
            bitmapInfo);
        if(ctx) {
            LC32CGBitmapAPI.contextDrawImage(ctx, drawRect, cgImage);
            LC32CGBitmapAPI.contextFlush(ctx);
            LC32CGBitmapAPI.contextRelease(ctx);
        }
    } else {
        if(width <= SIZE_MAX / 4 && height <= SIZE_MAX / (width * 4)) {
            const size_t stagingRowBytes = width * 4;
            uint8_t *staging = calloc(height, stagingRowBytes);
            if(staging) {
                CGContextRef ctx = LC32CGBitmapAPI.bitmapContextCreate(
                    staging, width, height, 8, stagingRowBytes,
                    effectiveSpace, bitmapInfo);
                if(ctx) {
                    LC32CGBitmapAPI.contextDrawImage(ctx, drawRect, cgImage);
                    LC32CGBitmapAPI.contextFlush(ctx);
                    LC32CGBitmapAPI.contextRelease(ctx);

                    uint8_t *dst = (uint8_t *)data;
                    for(size_t y = 0; y < height; y++) {
                        const uint8_t *srcRow = staging + y * stagingRowBytes;
                        uint8_t *dstRow = dst + y * stride;
                        if(format == kCIFormatR8) {
                            for(size_t x = 0; x < width; x++) {
                                dstRow[x] = srcRow[x * 4];
                            }
                        } else if(format == kCIFormatABGR8) {
                            for(size_t x = 0; x < width; x++) {
                                dstRow[x * 4 + 0] = srcRow[x * 4 + 3];
                                dstRow[x * 4 + 1] = srcRow[x * 4 + 2];
                                dstRow[x * 4 + 2] = srcRow[x * 4 + 1];
                                dstRow[x * 4 + 3] = srcRow[x * 4 + 0];
                            }
                        }
                    }
                }
                free(staging);
            }
        }
    }

    if(LC32CGBitmapAPI.imageRelease) {
        LC32CGBitmapAPI.imageRelease(cgImage);
    }
    if(ownedSpace && LC32CGBitmapAPI.colorSpaceRelease) {
        LC32CGBitmapAPI.colorSpaceRelease(ownedSpace);
    }
}

@end
