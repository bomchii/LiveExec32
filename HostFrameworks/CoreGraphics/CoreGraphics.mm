@import Darwin;
@import CoreGraphics;
@import CoreText;
@import ObjectiveC;
#include "bridge.h"
#include "LC32CoreGraphicsHost.h"
#include "../../GuestFrameworks/CoreGraphics/LC32CoreGraphicsBridge.h"

#include <algorithm>
#include <cstdio>
#include <cstdlib>
#include <dlfcn.h>
#include <cmath>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>
#include <atomic>
#include <sys/mman.h>

namespace {

constexpr size_t kMaximumBitmapBytes = 256u * 1024u * 1024u;
constexpr size_t kMaximumColorComponents = 1024;
constexpr size_t kMaximumGradientStops = 4096;
constexpr size_t kMaximumGradientComponentsPerStop = 64;
constexpr size_t kMaximumPathPoints = 1024u * 1024u;
constexpr size_t kMaximumFontGlyphs = 1024u * 1024u;

struct BitmapBacking {
    CGContextRef context = nullptr;
    u32 guestData = 0;
    size_t width = 0;
    size_t guestBytesPerRow = 0;
    size_t hostBytesPerRow = 0;
    size_t height = 0;
    size_t guestByteCount = 0;
    size_t mappedGuestByteCount = 0;
    u32 bitsPerComponent = 0;
    u32 bitmapInfo = 0;
    bool ownsGuestData = false;
    bool offscreen = false;
    CGRect offscreenRect = CGRectZero;
    uint8_t *externalBytes = nullptr;
    u32 guestReleaseCallback = 0;
    u32 guestReleaseInfo = 0;
    std::unique_ptr<uint8_t[]> bytes;
};

struct DataProviderBacking {
    std::vector<uint8_t> bytes;
    std::mutex bytesMutex;
    CGDataProviderRef provider = nullptr;
    u32 guestInfo = 0;
    u32 guestData = 0;
    u32 guestSize = 0;
    u32 guestRelease = 0;
    std::atomic<bool> releaseCalled{false};
};

std::mutex dataProviderBackingsMutex;
std::unordered_map<CGDataProviderRef, std::shared_ptr<DataProviderBacking>>
    dataProviderBackings;

void RefreshDataProviderBacking(CGDataProviderRef provider) {
    if(!provider) return;
    std::shared_ptr<DataProviderBacking> backing;
    {
        std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
        auto it = dataProviderBackings.find(provider);
        if(it == dataProviderBackings.end()) return;
        backing = it->second;
    }
    if(!backing || !backing->guestData || !backing->guestSize ||
       backing->releaseCalled.load(std::memory_order_acquire)) {
        return;
    }
    std::vector<uint8_t> scratch(backing->guestSize);
    if(Dynarmic_mem_1read(backing->guestData, backing->guestSize,
            reinterpret_cast<char *>(scratch.data())) != 0) {
        return;
    }
    std::lock_guard<std::mutex> copyLock(backing->bytesMutex);
    if(backing->bytes.size() >= backing->guestSize) {
        std::memcpy(backing->bytes.data(), scratch.data(), backing->guestSize);
    }
}

void RefreshImageDataProvider(CGImageRef image) {
    if(!image) return;
    CGDataProviderRef provider = CGImageGetDataProvider(image);
    if(provider) RefreshDataProviderBacking(provider);
}

CGImageRef CreateArgb1555AlphaPreservingImageIfMixed(
        const uint8_t *bytes, size_t width, size_t height,
        size_t bytesPerRow, u32 bitsPerComponent, u32 bitmapInfo,
        CGColorSpaceRef colorSpace, CGColorRenderingIntent intent,
        bool shouldInterpolate) {
    if(!bytes || !width || !height || bitsPerComponent != 5) return nullptr;
    const u32 byteOrder = bitmapInfo & kCGBitmapByteOrderMask;
    const u32 alphaInfo = bitmapInfo & kCGBitmapAlphaInfoMask;
    if(byteOrder != kCGBitmapByteOrder16Little) return nullptr;
    if(alphaInfo != kCGImageAlphaNoneSkipFirst &&
       alphaInfo != kCGImageAlphaPremultipliedFirst &&
       alphaInfo != kCGImageAlphaFirst) {
        return nullptr;
    }
    if(width > SIZE_MAX / 2 || bytesPerRow < width * 2) return nullptr;
    if(height > kMaximumBitmapBytes / (width * 4)) return nullptr;

    bool sawZero = false;
    bool sawOne = false;
    for(size_t y = 0; y < height && !(sawZero && sawOne); ++y) {
        const uint8_t *row = bytes + y * bytesPerRow;
        for(size_t x = 0; x < width; ++x) {
            const uint8_t hi = row[x * 2 + 1];
            if(hi & 0x80u) sawOne = true;
            else sawZero = true;
            if(sawZero && sawOne) break;
        }
    }
    if(!(sawZero && sawOne)) return nullptr;

    const size_t outRowBytes = width * 4;
    const size_t outSize = outRowBytes * height;
    std::vector<uint8_t> rgba(outSize);
    for(size_t y = 0; y < height; ++y) {
        const uint8_t *src = bytes + y * bytesPerRow;
        uint8_t *dst = rgba.data() + y * outRowBytes;
        for(size_t x = 0; x < width; ++x) {
            const uint16_t px = static_cast<uint16_t>(src[x * 2]) |
                                (static_cast<uint16_t>(src[x * 2 + 1]) << 8);
            if(px & 0x8000u) {
                const uint8_t r5 = static_cast<uint8_t>((px >> 10) & 0x1Fu);
                const uint8_t g5 = static_cast<uint8_t>((px >> 5) & 0x1Fu);
                const uint8_t b5 = static_cast<uint8_t>(px & 0x1Fu);
                dst[x * 4 + 0] = static_cast<uint8_t>((r5 << 3) | (r5 >> 2));
                dst[x * 4 + 1] = static_cast<uint8_t>((g5 << 3) | (g5 >> 2));
                dst[x * 4 + 2] = static_cast<uint8_t>((b5 << 3) | (b5 >> 2));
                dst[x * 4 + 3] = 255u;
            } else {
                dst[x * 4 + 0] = 0u;
                dst[x * 4 + 1] = 0u;
                dst[x * 4 + 2] = 0u;
                dst[x * 4 + 3] = 0u;
            }
        }
    }
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, rgba.data(),
        static_cast<CFIndex>(outSize));
    if(!data) return nullptr;
    CGDataProviderRef provider = CGDataProviderCreateWithCFData(data);
    CFRelease(data);
    if(!provider) return nullptr;
    CGColorSpaceRef space = colorSpace
        ? CGColorSpaceRetain(colorSpace) : CGColorSpaceCreateDeviceRGB();
    CGImageRef image = CGImageCreate(width, height, 8, 32, outRowBytes, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big,
        provider, nullptr, shouldInterpolate, intent);
    CGColorSpaceRelease(space);
    CGDataProviderRelease(provider);
    return image;
}

void ReleaseDataProviderBacking(void *info, const void *, size_t) {
    std::unique_ptr<std::shared_ptr<DataProviderBacking>> owner(
        static_cast<std::shared_ptr<DataProviderBacking> *>(info));
    const auto backing = *owner;
    backing->releaseCalled.store(true, std::memory_order_release);
    if(backing->provider) {
        std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
        auto it = dataProviderBackings.find(backing->provider);
        if(it != dataProviderBackings.end() && it->second == backing) {
            dataProviderBackings.erase(it);
        }
    }
    if(!backing->guestRelease) return;
    u32 arguments[] = {
        backing->guestInfo, backing->guestData, backing->guestSize,
    };
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(backing->guestRelease, false, 3, arguments);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = backing->guestRelease;
    descriptor.argumentCount = 3;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    for(size_t index = 0; index < 3; ++index) {
        descriptor.arguments[index].kind = LC32GuestBlockValueUnsigned32;
        descriptor.arguments[index].value = arguments[index];
    }
    if(!Dynarmic_submit_guest_function_callback(&descriptor)) {
        std::fprintf(stderr,
            "LC32: could not deliver data-provider release callback\n");
    }
}

struct SequentialDataProviderBacking {
    u32 guestInfo = 0;
    u32 guestGetBytes = 0;
    u32 guestSkipForward = 0;
    u32 guestRewind = 0;
    u32 guestReleaseInfo = 0;
    std::atomic<bool> releaseCalled{false};
};

u32 AllocateGuestScratch(u32 byteCount) {
    if(!byteCount || !Dynarmic_guest_thread_is_registered()) return 0;
    static std::atomic<u32> guestMalloc{0};
    u32 fn = guestMalloc.load(std::memory_order_acquire);
    if(!fn) {
        const u32 resolved = guest_dlsym("malloc");
        if(!resolved) return 0;
        if(guestMalloc.compare_exchange_strong(fn, resolved,
                std::memory_order_release, std::memory_order_acquire)) {
            fn = resolved;
        }
    }
    u32 args[] = {byteCount};
    return static_cast<u32>(LC32InvokeGuestC(fn, false, 1, args));
}

size_t SequentialGetBytesBridge(void *info, void *buffer, size_t count) {
    auto *owner = static_cast<std::shared_ptr<SequentialDataProviderBacking> *>(info);
    const auto backing = *owner;
    if(!backing->guestGetBytes || !buffer || !count ||
       !Dynarmic_guest_thread_is_registered()) {
        return 0;
    }
    constexpr size_t kChunkLimit = 256u * 1024u;
    const size_t chunkCap = count < kChunkLimit ? count : kChunkLimit;
    const u32 guestBuffer = AllocateGuestScratch(static_cast<u32>(chunkCap));
    if(!guestBuffer) return 0;

    size_t totalCopied = 0;
    uint8_t *out = static_cast<uint8_t *>(buffer);
    while(totalCopied < count) {
        const size_t remaining = count - totalCopied;
        const u32 request = static_cast<u32>(
            remaining < chunkCap ? remaining : chunkCap);
        u32 args[] = {backing->guestInfo, guestBuffer, request};
        const u32 got = static_cast<u32>(
            LC32InvokeGuestC(backing->guestGetBytes, false, 3, args));
        if(!got) break;
        const u32 clamped = got < request ? got : request;
        if(Dynarmic_mem_1read(guestBuffer, clamped,
                reinterpret_cast<char *>(out + totalCopied)) != 0) {
            break;
        }
        totalCopied += clamped;
        if(clamped < request) break;
    }
    (void)guest_free(guestBuffer);
    return totalCopied;
}

off_t SequentialSkipForwardBridge(void *info, off_t count) {
    auto *owner = static_cast<std::shared_ptr<SequentialDataProviderBacking> *>(info);
    const auto backing = *owner;
    if(!backing->guestSkipForward || !Dynarmic_guest_thread_is_registered())
        return 0;
    /* Darwin's ARM32 ABI packs the 64-bit off_t second argument into r1:r2. */
    const uint64_t rawCount = static_cast<uint64_t>(count);
    u32 args[] = {
        backing->guestInfo,
        static_cast<u32>(rawCount & 0xffffffffu),
        static_cast<u32>(rawCount >> 32),
    };
    return static_cast<off_t>(
        LC32InvokeGuestC(backing->guestSkipForward, true, 3, args));
}

void SequentialRewindBridge(void *info) {
    auto *owner = static_cast<std::shared_ptr<SequentialDataProviderBacking> *>(info);
    const auto backing = *owner;
    if(!backing->guestRewind || !Dynarmic_guest_thread_is_registered()) return;
    u32 args[] = {backing->guestInfo};
    (void)LC32InvokeGuestC(backing->guestRewind, false, 1, args);
}

void SequentialReleaseInfoBridge(void *info) {
    std::unique_ptr<std::shared_ptr<SequentialDataProviderBacking>> owner(
        static_cast<std::shared_ptr<SequentialDataProviderBacking> *>(info));
    const auto backing = *owner;
    backing->releaseCalled.store(true, std::memory_order_release);
    if(!backing->guestReleaseInfo) return;
    u32 args[] = {backing->guestInfo};
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(backing->guestReleaseInfo, false, 1, args);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = backing->guestReleaseInfo;
    descriptor.argumentCount = 1;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = backing->guestInfo;
    (void)Dynarmic_submit_guest_function_callback(&descriptor);
}

std::mutex bitmapBackingsMutex;
std::unordered_map<CGContextRef, BitmapBacking *> bitmapBackings;

struct SelectedFontState {
    std::string fontName;
    CGFloat fontSize = 12.0;
    uint32_t textEncoding = 0; // 0 = FontSpecific, 1 = MacRoman
    CGFloat charSpacing = 0.0;
};

std::mutex selectedFontsMutex;
std::unordered_map<CGContextRef, SelectedFontState> selectedFonts;

constexpr size_t kMaximumFunctionDimension = 64;

struct FunctionBacking {
    u32 guestInfo = 0;
    u32 guestEvaluate = 0;
    u32 guestReleaseInfo = 0;
    size_t domainDimension = 0;
    size_t rangeDimension = 0;
    std::atomic<bool> releaseCalled{false};
};

void FunctionEvaluateBridge(void *info, const CGFloat *inValues,
                            CGFloat *outValues) {
    auto *owner = static_cast<std::shared_ptr<FunctionBacking> *>(info);
    if(!owner || !*owner || !outValues) return;
    const auto backing = *owner;
    if(!backing->guestEvaluate || !Dynarmic_guest_thread_is_registered()) {
        for(size_t i = 0; i < backing->rangeDimension; ++i) outValues[i] = 0;
        return;
    }
    const size_t totalFloats = backing->domainDimension + backing->rangeDimension;
    const size_t totalBytes = totalFloats * sizeof(float);
    const u32 guestScratch = AllocateGuestScratch(static_cast<u32>(totalBytes));
    if(!guestScratch) {
        for(size_t i = 0; i < backing->rangeDimension; ++i) outValues[i] = 0;
        return;
    }
    const u32 guestIn = guestScratch;
    const u32 guestOut = guestScratch +
        static_cast<u32>(backing->domainDimension * sizeof(float));
    std::vector<float> narrowedIn(backing->domainDimension);
    for(size_t i = 0; i < backing->domainDimension; ++i)
        narrowedIn[i] = inValues ? static_cast<float>(inValues[i]) : 0.0f;
    if(Dynarmic_mem_1write(guestIn, narrowedIn.size() * sizeof(float),
            reinterpret_cast<char *>(narrowedIn.data())) != 0) {
        (void)guest_free(guestScratch);
        for(size_t i = 0; i < backing->rangeDimension; ++i) outValues[i] = 0;
        return;
    }
    u32 args[] = {backing->guestInfo, guestIn, guestOut};
    (void)LC32InvokeGuestC(backing->guestEvaluate, false, 3, args);
    std::vector<float> narrowedOut(backing->rangeDimension, 0.0f);
    (void)Dynarmic_mem_1read(guestOut, narrowedOut.size() * sizeof(float),
        reinterpret_cast<char *>(narrowedOut.data()));
    (void)guest_free(guestScratch);
    for(size_t i = 0; i < backing->rangeDimension; ++i)
        outValues[i] = static_cast<CGFloat>(narrowedOut[i]);
}

void FunctionReleaseInfoBridge(void *info) {
    std::unique_ptr<std::shared_ptr<FunctionBacking>> owner(
        static_cast<std::shared_ptr<FunctionBacking> *>(info));
    if(!owner || !*owner) return;
    const auto backing = *owner;
    backing->releaseCalled.store(true, std::memory_order_release);
    if(!backing->guestReleaseInfo) return;
    u32 args[] = {backing->guestInfo};
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(backing->guestReleaseInfo, false, 1, args);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = backing->guestReleaseInfo;
    descriptor.argumentCount = 1;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = backing->guestInfo;
    (void)Dynarmic_submit_guest_function_callback(&descriptor);
}

struct PatternBacking {
    u32 guestInfo = 0;
    u32 guestDrawPattern = 0;
    u32 guestReleaseInfo = 0;
    std::atomic<bool> releaseCalled{false};
};

void PatternDrawBridge(void *info, CGContextRef context) {
    auto *owner = static_cast<std::shared_ptr<PatternBacking> *>(info);
    if(!owner || !*owner || !context) return;
    const auto backing = *owner;
    if(!backing->guestDrawPattern || !Dynarmic_guest_thread_is_registered()) {
        return;
    }
    CGContextRetain(context);
    const u32 guestContext =
        LC32GuestObjectForBorrowedHostResult(reinterpret_cast<id>(context));
    if(guestContext) {
        u32 args[] = {backing->guestInfo, guestContext};
        (void)LC32InvokeGuestC(backing->guestDrawPattern, false, 2, args);
    }
    CGContextRelease(context);
}

void PatternReleaseInfoBridge(void *info) {
    std::unique_ptr<std::shared_ptr<PatternBacking>> owner(
        static_cast<std::shared_ptr<PatternBacking> *>(info));
    if(!owner || !*owner) return;
    const auto backing = *owner;
    backing->releaseCalled.store(true, std::memory_order_release);
    if(!backing->guestReleaseInfo) return;
    u32 args[] = {backing->guestInfo};
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(backing->guestReleaseInfo, false, 1, args);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = backing->guestReleaseInfo;
    descriptor.argumentCount = 1;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = backing->guestInfo;
    (void)Dynarmic_submit_guest_function_callback(&descriptor);
}

bool ReadPatternComponents(CGColorSpaceRef space, u32 guestComponents,
                           std::vector<CGFloat> &outComponents,
                           const CGFloat *&outPointer);

CFDictionaryRef TranslatePDFPageInfoRects(CFDictionaryRef pageInfo) {
    if(!pageInfo) return nullptr;
    static CFStringRef const boxKeys[] = {
        kCGPDFContextMediaBox,
        kCGPDFContextCropBox,
        kCGPDFContextBleedBox,
        kCGPDFContextTrimBox,
        kCGPDFContextArtBox,
    };
    struct GuestCGRect32 {
        float x, y, width, height;
    };
    CFMutableDictionaryRef mutableCopy = nullptr;
    for(CFStringRef key : boxKeys) {
        const void *value = CFDictionaryGetValue(pageInfo, key);
        if(!value || CFGetTypeID(value) != CFDataGetTypeID()) continue;
        CFDataRef data = static_cast<CFDataRef>(value);
        if(CFDataGetLength(data) != static_cast<CFIndex>(sizeof(GuestCGRect32)))
            continue;
        GuestCGRect32 g = {};
        CFDataGetBytes(data, CFRangeMake(0, sizeof(g)),
            reinterpret_cast<UInt8 *>(&g));
        CGRect hostRect = CGRectMake(g.x, g.y, g.width, g.height);
        CFDataRef hostData = CFDataCreate(kCFAllocatorDefault,
            reinterpret_cast<const UInt8 *>(&hostRect),
            static_cast<CFIndex>(sizeof(hostRect)));
        if(!hostData) continue;
        if(!mutableCopy) {
            mutableCopy = CFDictionaryCreateMutableCopy(
                kCFAllocatorDefault, 0, pageInfo);
        }
        if(mutableCopy) CFDictionarySetValue(mutableCopy, key, hostData);
        CFRelease(hostData);
    }
    return mutableCopy;
}

struct PathApplierContext {
    u32 guestInfo = 0;
    u32 guestFunction = 0;
    u32 guestScratch = 0; // 32 bytes: [0..7] CGPathElement32, [8..31] float points[6]
};

void PathApplierBridge(void *info, const CGPathElement *element) {
    auto *ctx = static_cast<PathApplierContext *>(info);
    if(!ctx || !element || !ctx->guestFunction || !ctx->guestScratch) return;
    size_t pointCount = 0;
    switch(element->type) {
        case kCGPathElementMoveToPoint:
        case kCGPathElementAddLineToPoint:
            pointCount = 1; break;
        case kCGPathElementAddQuadCurveToPoint:
            pointCount = 2; break;
        case kCGPathElementAddCurveToPoint:
            pointCount = 3; break;
        case kCGPathElementCloseSubpath:
        default:
            pointCount = 0; break;
    }
    struct {
        int32_t type;
        uint32_t points;
    } guestElement = {
        static_cast<int32_t>(element->type),
        ctx->guestScratch + 8u,
    };
    if(Dynarmic_mem_1write(ctx->guestScratch, sizeof(guestElement),
            reinterpret_cast<char *>(&guestElement)) != 0) return;
    if(pointCount && element->points) {
        float points[6] = {};
        for(size_t i = 0; i < pointCount; ++i) {
            points[i * 2] = static_cast<float>(element->points[i].x);
            points[i * 2 + 1] = static_cast<float>(element->points[i].y);
        }
        if(Dynarmic_mem_1write(ctx->guestScratch + 8u,
                pointCount * 2 * sizeof(float),
                reinterpret_cast<char *>(points)) != 0) return;
    }
    u32 args[] = {ctx->guestInfo, ctx->guestScratch};
    (void)LC32InvokeGuestC(ctx->guestFunction, false, 2, args);
}

BitmapBacking *FindBitmapBacking(CGContextRef context);
void SyncBitmapBacking(CGContextRef context, BitmapBacking *backing);
void SyncGuestToHostBitmapBacking(CGContextRef context, BitmapBacking *backing);

bool ShowLegacyText(CGContextRef context, bool atPoint, CGFloat x, CGFloat y,
                    u32 guestString, size_t length) {
    if(!context || !guestString || !length ||
       length > LC32CoreGraphicsMaximumFilenameBytes ||
       static_cast<uint64_t>(guestString) + length >
           static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    std::vector<uint8_t> bytes(length);
    if(Dynarmic_mem_1read(guestString, length,
            reinterpret_cast<char *>(bytes.data())) != 0) {
        return false;
    }
    SelectedFontState state;
    {
        std::lock_guard<std::mutex> lock(selectedFontsMutex);
        const auto it = selectedFonts.find(context);
        if(it != selectedFonts.end()) state = it->second;
    }
    const bool hasFontName = !state.fontName.empty();
    CFStringRef fontName = CFStringCreateWithCString(
        kCFAllocatorDefault,
        hasFontName ? state.fontName.c_str() : "Helvetica",
        kCFStringEncodingUTF8);
    if(!fontName) return false;
    CTFontRef ctFont = CTFontCreateWithName(
        fontName, state.fontSize > 0 ? state.fontSize : 12.0, nullptr);
    CFRelease(fontName);
    if(!ctFont) return false;
    if(!hasFontName) {
        CGFontRef cgFont = CTFontCopyGraphicsFont(ctFont, nullptr);
        if(cgFont) {
            CGContextSetFont(context, cgFont);
            CGContextSetFontSize(context, state.fontSize > 0 ? state.fontSize : 12.0);
            CGFontRelease(cgFont);
        }
    }
    const CFStringEncoding encoding = state.textEncoding == 1
        ? kCFStringEncodingMacRoman : kCFStringEncodingUTF8;
    CFStringRef cfString = CFStringCreateWithBytes(
        kCFAllocatorDefault, bytes.data(), static_cast<CFIndex>(length),
        encoding, false);
    if(!cfString && encoding != kCFStringEncodingMacRoman) {
        cfString = CFStringCreateWithBytes(
            kCFAllocatorDefault, bytes.data(), static_cast<CFIndex>(length),
            kCFStringEncodingMacRoman, false);
    }
    if(!cfString) {
        CFRelease(ctFont);
        return false;
    }
    const CFIndex charCount = CFStringGetLength(cfString);
    if(charCount <= 0 || static_cast<size_t>(charCount) > kMaximumFontGlyphs) {
        CFRelease(cfString);
        CFRelease(ctFont);
        return charCount == 0;
    }
    std::vector<UniChar> chars(static_cast<size_t>(charCount));
    CFStringGetCharacters(cfString, CFRangeMake(0, charCount), chars.data());
    CFRelease(cfString);

    std::vector<CGGlyph> glyphs(chars.size(), 0);
    (void)CTFontGetGlyphsForCharacters(
        ctFont, chars.data(), glyphs.data(), charCount);
    std::vector<CGSize> advances(chars.size(), CGSizeZero);
    (void)CTFontGetAdvancesForGlyphs(
        ctFont, kCTFontOrientationHorizontal, glyphs.data(),
        advances.data(), charCount);
    CFRelease(ctFont);

    std::vector<CGPoint> positions(chars.size());
    CGFloat penX = 0;
    for(size_t i = 0; i < chars.size(); ++i) {
        positions[i] = CGPointMake(penX, 0);
        penX += advances[i].width + state.charSpacing;
    }
    if(atPoint) CGContextSetTextPosition(context, x, y);
    BitmapBacking *backing = FindBitmapBacking(context);
    SyncGuestToHostBitmapBacking(context, backing);
    CGContextShowGlyphsAtPositions(
        context, glyphs.data(), positions.data(), glyphs.size());
    const CGAffineTransform tm = CGContextGetTextMatrix(context);
    CGContextSetTextPosition(
        context, tm.tx + penX * tm.a, tm.ty + penX * tm.b);
    SyncBitmapBacking(context, backing);
    return true;
}

using CGContextGetFillColorSpaceFunction =
    CGColorSpaceRef (*)(CGContextRef);

CGContextGetFillColorSpaceFunction GetContextFillColorSpaceFunction() {
    static const auto function =
        reinterpret_cast<CGContextGetFillColorSpaceFunction>(
            dlsym(RTLD_DEFAULT, "CGContextGetFillColorSpace"));
    return function;
}

void ReportMissingContextFillColorSpaceFunction() {
    static std::once_flag once;
    std::call_once(once, [] {
        std::fprintf(stderr,
            "LC32: CGContextSetFillColor is unavailable because the host "
            "does not export CGContextGetFillColorSpace\n");
    });
}

using CGContextGetStrokeColorSpaceFunction =
    CGColorSpaceRef (*)(CGContextRef);

CGContextGetStrokeColorSpaceFunction GetContextStrokeColorSpaceFunction() {
    static const auto function =
        reinterpret_cast<CGContextGetStrokeColorSpaceFunction>(
            dlsym(RTLD_DEFAULT, "CGContextGetStrokeColorSpace"));
    return function;
}

void ReportMissingContextStrokeColorSpaceFunction() {
    static std::once_flag once;
    std::call_once(once, [] {
        std::fprintf(stderr,
            "LC32: CGContextSetStrokeColor is unavailable because the host "
            "does not export CGContextGetStrokeColorSpace\n");
    });
}

struct LegacyFontRemapEntry {
    CFStringRef legacyName;
    CFStringRef primaryReplacement;
    CFStringRef fallbackReplacement;
};

CGFontRef CreateCGFontWithLegacyRemap(CFStringRef name) {
    if(!name) return nullptr;
    if(CGFontRef direct = CGFontCreateWithFontName(name)) {
        return direct;
    }
    static const LegacyFontRemapEntry kLegacyFontRemaps[] = {
        {CFSTR("DBLCDTempBlack"), CFSTR("Menlo-Bold"), CFSTR("CourierNewPS-BoldMT")},
        {CFSTR("LockClock"), CFSTR("HelveticaNeue-UltraLight"), CFSTR("HelveticaNeue-Light")},
        {CFSTR("PhonepadTwo"), CFSTR("HelveticaNeue-Light"), nullptr},
        {CFSTR("AppleGothic"), CFSTR("AppleSDGothicNeo-Regular"), nullptr},
        {CFSTR("STHeitiSC-Light"), CFSTR("PingFangSC-Light"), nullptr},
        {CFSTR("STHeitiSC-Medium"), CFSTR("PingFangSC-Regular"), nullptr},
        {CFSTR("STHeitiTC-Light"), CFSTR("PingFangTC-Light"), nullptr},
        {CFSTR("STHeitiTC-Medium"), CFSTR("PingFangTC-Regular"), nullptr},
        {CFSTR("STHeitiJ-Light"), CFSTR("HiraginoSans-W3"), nullptr},
        {CFSTR("STHeitiK-Light"), CFSTR("AppleSDGothicNeo-Light"), CFSTR("AppleSDGothicNeo-Regular")},
        {CFSTR("HiraKakuProN-W3"), CFSTR("HiraginoSans-W3"), nullptr},
        {CFSTR("HiraKakuProN-W6"), CFSTR("HiraginoSans-W6"), nullptr},
        {CFSTR("HiraMinProN-W3"), CFSTR("HiraginoMinchoProN-W3"), nullptr},
        {CFSTR("HiraMinProN-W6"), CFSTR("HiraginoMinchoProN-W6"), nullptr},
        {CFSTR("Marion-Regular"), CFSTR("Georgia"), nullptr},
        {CFSTR("Marion-Bold"), CFSTR("Georgia-Bold"), nullptr},
        {CFSTR("Helvetica-Oblique"), CFSTR("HelveticaNeue-Italic"), nullptr},
        {CFSTR("Helvetica-BoldOblique"), CFSTR("HelveticaNeue-BoldItalic"), nullptr},
        {CFSTR("Courier-Oblique"), CFSTR("CourierNewPS-ItalicMT"), nullptr},
    };
    for(const LegacyFontRemapEntry &entry : kLegacyFontRemaps) {
        if(CFStringCompare(name, entry.legacyName, 0) == kCFCompareEqualTo) {
            if(CGFontRef font = CGFontCreateWithFontName(entry.primaryReplacement)) {
                return font;
            }
            if(entry.fallbackReplacement) {
                return CGFontCreateWithFontName(entry.fallbackReplacement);
            }
            return nullptr;
        }
    }
    return nullptr;
}

bool ReadCoreGraphicsCall(u32 guestAddress, LC32CoreGraphicsCall &call) {
    struct {
        uint32_t version;
        uint32_t slotCount;
    } header = {};
    if(!guestAddress ||
       Dynarmic_mem_1read(guestAddress, sizeof(header),
           reinterpret_cast<char *>(&header)) != 0 ||
       header.version != LC32CoreGraphicsABIVersion ||
       header.slotCount > LC32CoreGraphicsMaxSlots) {
        return false;
    }

    call = {};
    call.version = header.version;
    call.slotCount = header.slotCount;
    const size_t byteCount = header.slotCount * sizeof(call.slots[0]);
    const uint64_t slotsAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32CoreGraphicsCall, slots);
    if(slotsAddress > UINT32_MAX ||
       slotsAddress + byteCount > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    if(byteCount && Dynarmic_mem_1read(
            static_cast<u32>(slotsAddress),
            byteCount, reinterpret_cast<char *>(call.slots)) != 0) {
        return false;
    }
    return true;
}

bool RequireCoreGraphicsSlots(const LC32CoreGraphicsCall &call,
                              uint32_t count) {
    return call.slotCount == count;
}

u32 SlotU32(const LC32CoreGraphicsCall &call, size_t index) {
    return static_cast<u32>(call.slots[index]);
}

template<typename T>
T SlotHostObject(const LC32CoreGraphicsCall &call, size_t index) {
    return reinterpret_cast<T>(
        static_cast<uintptr_t>(call.slots[index]));
}

CGFloat SlotCGFloat(const LC32CoreGraphicsCall &call, size_t index) {
    const uint32_t bits = SlotU32(call, index);
    float value;
    memcpy(&value, &bits, sizeof(value));
    return static_cast<CGFloat>(value);
}

u32 ReturnCGFloat(CGFloat value) {
    const float narrowed = static_cast<float>(value);
    u32 bits;
    memcpy(&bits, &narrowed, sizeof(bits));
    return bits;
}

bool ReadGuestCGFloatArray(u32 guestAddress, size_t count,
                           bool nullable,
                           std::vector<CGFloat> &hostValues,
                           const CGFloat *&hostPointer) {
    hostPointer = nullptr;
    hostValues.clear();
    if(!guestAddress) return nullable;
    if(!count || count >
            (kMaximumGradientComponentsPerStop + 1) *
                kMaximumGradientStops ||
       count > SIZE_MAX / sizeof(float)) {
        return false;
    }

    const size_t byteCount = count * sizeof(float);
    if(static_cast<uint64_t>(guestAddress) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }

    std::vector<float> guestValues(count);
    if(Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(guestValues.data())) != 0) {
        return false;
    }
    hostValues.resize(count);
    for(size_t index = 0; index < count; ++index)
        hostValues[index] = static_cast<CGFloat>(guestValues[index]);
    hostPointer = hostValues.data();
    return true;
}

bool ReadPatternComponents(CGColorSpaceRef space, u32 guestComponents,
                           std::vector<CGFloat> &outComponents,
                           const CGFloat *&outPointer) {
    outPointer = nullptr;
    if(!space || !guestComponents) return false;
    if(CGColorSpaceGetModel(space) != kCGColorSpaceModelPattern) return false;
    const size_t baseCount = CGColorSpaceGetNumberOfComponents(space);
    if(baseCount >= kMaximumColorComponents) return false;
    const size_t totalCount = baseCount + 1;
    return ReadGuestCGFloatArray(guestComponents, totalCount, true,
        outComponents, outPointer);
}

bool ReadGuestGradientLocations(u32 guestAddress, size_t count,
                                std::vector<CGFloat> &hostValues,
                                const CGFloat *&hostPointer) {
    if(!ReadGuestCGFloatArray(guestAddress, count, true,
            hostValues, hostPointer)) {
        return false;
    }
    if(!hostPointer) return true;

    CGFloat previous = 0;
    for(size_t index = 0; index < count; ++index) {
        const CGFloat location = hostPointer[index];
        if(!std::isfinite(location) || location < 0 || location > 1 ||
           (index && location < previous)) {
            return false;
        }
        previous = location;
    }
    return true;
}

bool ReadGuestPoints(u32 guestAddress, size_t count,
                     std::vector<CGPoint> &hostPoints) {
    hostPoints.clear();
    if(!guestAddress || !count || count > kMaximumPathPoints) {
        return false;
    }

    const size_t componentCount = count * 2;
    const size_t byteCount = componentCount * sizeof(float);
    if(static_cast<uint64_t>(guestAddress) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }

    std::vector<float> guestValues(componentCount);
    if(Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(guestValues.data())) != 0) {
        return false;
    }

    hostPoints.resize(count);
    for(size_t index = 0; index < count; ++index) {
        hostPoints[index] = CGPointMake(
            static_cast<CGFloat>(guestValues[index * 2]),
            static_cast<CGFloat>(guestValues[index * 2 + 1]));
    }
    return true;
}

bool ReadGuestRects(u32 guestAddress, size_t count,
                    std::vector<CGRect> &hostRects) {
    hostRects.clear();
    if(!guestAddress || !count || count > kMaximumPathPoints / 2) {
        return false;
    }

    const size_t componentCount = count * 4;
    const size_t byteCount = componentCount * sizeof(float);
    if(static_cast<uint64_t>(guestAddress) + byteCount >
            static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }

    std::vector<float> guestValues(componentCount);
    if(Dynarmic_mem_1read(guestAddress, byteCount,
            reinterpret_cast<char *>(guestValues.data())) != 0) {
        return false;
    }

    hostRects.resize(count);
    for(size_t index = 0; index < count; ++index) {
        const size_t base = index * 4;
        hostRects[index] = CGRectMake(
            static_cast<CGFloat>(guestValues[base]),
            static_cast<CGFloat>(guestValues[base + 1]),
            static_cast<CGFloat>(guestValues[base + 2]),
            static_cast<CGFloat>(guestValues[base + 3]));
    }
    return true;
}

// Geometry is CGFloat/double on the host and tightly packed float on ARM32.
bool WriteGuestGeometry(u32 address, const CGFloat *values, size_t count) {
    if(!address || count > 6 || static_cast<uint64_t>(address) +
            count * sizeof(float) > static_cast<uint64_t>(UINT32_MAX) + 1)
        return false;
    float narrowed[6];
    for(size_t i = 0; i < count; ++i) narrowed[i] = static_cast<float>(values[i]);
    return Dynarmic_mem_1write(address, count * sizeof(float),
        reinterpret_cast<char *>(narrowed)) == 0;
}

bool WriteGuestRect(u32 guestAddress, CGRect rect) {
    if(!guestAddress || static_cast<uint64_t>(guestAddress) +
            4 * sizeof(float) > static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    float guestRect[] = {
        static_cast<float>(rect.origin.x),
        static_cast<float>(rect.origin.y),
        static_cast<float>(rect.size.width),
        static_cast<float>(rect.size.height),
    };
    return Dynarmic_mem_1write(guestAddress, sizeof(guestRect),
        reinterpret_cast<char *>(guestRect)) == 0;
}

CGRect SlotRect(const LC32CoreGraphicsCall &call, size_t first) {
    return CGRectMake(SlotCGFloat(call, first),
        SlotCGFloat(call, first + 1), SlotCGFloat(call, first + 2),
        SlotCGFloat(call, first + 3));
}

bool SlotOptionalTransform(const LC32CoreGraphicsCall &call,
                           size_t presenceIndex, size_t first,
                           CGAffineTransform &storage,
                           const CGAffineTransform *&transform) {
    const u32 present = SlotU32(call, presenceIndex);
    if(!present) {
        transform = nullptr;
        return true;
    }
    if(present != 1) return false;
    storage = CGAffineTransformMake(
        SlotCGFloat(call, first), SlotCGFloat(call, first + 1),
        SlotCGFloat(call, first + 2), SlotCGFloat(call, first + 3),
        SlotCGFloat(call, first + 4), SlotCGFloat(call, first + 5));
    transform = &storage;
    return true;
}

BitmapBacking *FindBitmapBacking(CGContextRef context) {
    std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
    const auto iterator = bitmapBackings.find(context);
    return iterator == bitmapBackings.end() ? nullptr : iterator->second;
}

void SyncBitmapBacking(CGContextRef context,
                       BitmapBacking *backing) {
    if(!backing || !backing->guestData || !backing->guestByteCount) return;
    if(backing->offscreen) return;
    CGContextFlush(context);
    auto *data = backing->externalBytes
        ? backing->externalBytes
        : static_cast<uint8_t *>(CGBitmapContextGetData(context));
    if(!data) return;
    if(backing->guestBytesPerRow == backing->hostBytesPerRow) {
        (void)Dynarmic_mem_1write(backing->guestData,
            backing->guestByteCount, reinterpret_cast<char *>(data));
        return;
    }
    for(size_t row = 0; row < backing->height; ++row) {
        const u32 guestRow = backing->guestData +
            static_cast<u32>(row * backing->guestBytesPerRow);
        (void)Dynarmic_mem_1write(guestRow, backing->guestBytesPerRow,
            reinterpret_cast<char *>(data + row * backing->hostBytesPerRow));
    }
}

void SyncGuestToHostBitmapBacking(CGContextRef context,
                                  BitmapBacking *backing) {
    if(!backing || !backing->guestData || !backing->guestByteCount) return;
    auto *data = backing->externalBytes
        ? backing->externalBytes
        : backing->bytes.get();
    if(!data) return;
    if(context && !backing->offscreen) CGContextFlush(context);
    if(backing->guestBytesPerRow == backing->hostBytesPerRow) {
        (void)Dynarmic_mem_1read(backing->guestData,
            backing->guestByteCount, reinterpret_cast<char *>(data));
        return;
    }
    for(size_t row = 0; row < backing->height; ++row) {
        const u32 guestRow = backing->guestData +
            static_cast<u32>(row * backing->guestBytesPerRow);
        (void)Dynarmic_mem_1read(guestRow, backing->guestBytesPerRow,
            reinterpret_cast<char *>(data + row * backing->hostBytesPerRow));
    }
}

CGFloat QueryGuestMainScreenScaleForMirror() {
    using ScaleFn = CGFloat (*)(void);
    static ScaleFn scaleFn = reinterpret_cast<ScaleFn>(
        dlsym(RTLD_DEFAULT, "LC32UIKitGuestMainScreenScale"));
    if(scaleFn) {
        const CGFloat s = scaleFn();
        if(s >= 1.0 && std::isfinite(s)) return s;
    }
    return 2.0;
}

bool TraceBitmapMirrors() {
    static const bool enabled = []() {
        const char *env = std::getenv("LC32_TRACE_CG_MIRRORS");
        return env && env[0] == '1' && env[1] == '\0';
    }();
    return enabled;
}

u32 AllocateOffscreenMirrorBytes(size_t byteCount, size_t &mappedSizeOut) {
    mappedSizeOut = 0;
    if(!byteCount || byteCount > kMaximumBitmapBytes) return 0;
    const size_t mappedSize =
        (byteCount + DYN_PAGE_MASK) & ~size_t(DYN_PAGE_MASK);
    const u32 mapped = Dynarmic_mmap(
        0, mappedSize, PROT_READ | PROT_WRITE,
        MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if(mapped == UINT32_MAX || mapped == 0) return 0;
    mappedSizeOut = mappedSize;
    return mapped;
}

/* iOS 3/4 drew UIView content into a CPU bitmap (unpadded 32-bit BGRx rows of
 * the layer's device size), and games wrote it directly. Recreate that for a
 * drawRect: context that has no pixels: the clip box in backing pixels,
 * capped at the screen scale the guest sees (the host context may be at a
 * higher native scale, e.g. 3x vs 2x in Wild Frontier, or lowered by the game
 * via setContentScaleFactor:1.0f, as in Inotia 1 / feanor2i), opaque
 * little-endian xRGB. */
u32 MirrorOffscreen(CGContextRef context) {
    if(LC32GuestCallbackDepth() == 0) return 0;
    const CGRect clip = CGContextGetClipBoundingBox(context);
    if(CGRectIsNull(clip) || CGRectIsInfinite(clip) || CGRectIsEmpty(clip))
        return 0;
    const CGAffineTransform ctm = CGContextGetCTM(context);
    const CGFloat det = ctm.a * ctm.d - ctm.b * ctm.c;
    if(!(std::fabs(det) > 1e-6) || !std::isfinite(det)) return 0;
    const CGRect backingRect = CGRectApplyAffineTransform(clip, ctm);
    if(CGRectIsNull(backingRect) || CGRectIsInfinite(backingRect) ||
            CGRectIsEmpty(backingRect))
        return 0;
    CGFloat guestScale = QueryGuestMainScreenScaleForMirror();
    if(!(guestScale >= 1.0) || !std::isfinite(guestScale)) guestScale = 1.0;
    const CGFloat ctmScale = std::min(
        std::hypot(ctm.a, ctm.b), std::hypot(ctm.c, ctm.d));
    const CGFloat scaleFactor =
        (ctmScale > guestScale && std::isfinite(ctmScale))
            ? (guestScale / ctmScale) : 1.0;
    const size_t width = static_cast<size_t>(
        std::lround(backingRect.size.width * scaleFactor));
    const size_t height = static_cast<size_t>(
        std::lround(backingRect.size.height * scaleFactor));
    if(TraceBitmapMirrors()) {
        std::fprintf(stderr,
            "LC32 CG mirror: offscreen clip=(%.1f,%.1f %.1fx%.1f) "
            "backing=(%.1f,%.1f %.1fx%.1f) guestScale=%.1f ctmScale=%.2f "
            "pixels=%zux%zu\n",
            clip.origin.x, clip.origin.y, clip.size.width, clip.size.height,
            backingRect.origin.x, backingRect.origin.y,
            backingRect.size.width, backingRect.size.height,
            guestScale, ctmScale, width, height);
    }
    if(!width || !height || width > 16384 || height > 16384) return 0;
    const size_t bytesPerRow = width * 4;
    if(bytesPerRow > kMaximumBitmapBytes / height) return 0;
    const size_t byteCount = bytesPerRow * height;
    size_t mappedSize = 0;
    const u32 guestData = AllocateOffscreenMirrorBytes(byteCount, mappedSize);
    if(!guestData) return 0;
    auto *backing = new BitmapBacking();
    backing->bytes = std::make_unique<uint8_t[]>(byteCount);
    memset(backing->bytes.get(), 0, byteCount);
    if(Dynarmic_mem_1write(guestData, byteCount,
            reinterpret_cast<char *>(backing->bytes.get())) != 0) {
        (void)Dynarmic_munmap(guestData, mappedSize);
        delete backing;
        return 0;
    }
    backing->context = context;
    backing->guestData = guestData;
    backing->guestBytesPerRow = bytesPerRow;
    backing->hostBytesPerRow = bytesPerRow;
    backing->width = width;
    backing->height = height;
    backing->guestByteCount = byteCount;
    backing->mappedGuestByteCount = mappedSize;
    backing->ownsGuestData = true;
    backing->offscreen = true;
    backing->offscreenRect = backingRect;
    {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        bitmapBackings[context] = backing;
    }
    return guestData;
}

void CompositeOffscreen(BitmapBacking *backing) {
    if(!backing || !backing->context || !backing->bytes ||
       !backing->guestByteCount) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    /* drawRect: contexts record a display list and decode the image later,
     * so copy the pixels into immutable CFData owned by the image. */
    CFDataRef data = CFDataCreate(kCFAllocatorDefault, backing->bytes.get(),
        static_cast<CFIndex>(backing->guestByteCount));
    CGDataProviderRef provider = data ? CGDataProviderCreateWithCFData(data) : nullptr;
    if(data) CFRelease(data);
    CGImageRef image = space && provider ? CGImageCreate(backing->width,
        backing->height, 8, 32, backing->hostBytesPerRow, space,
        kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst, provider,
        nullptr, false, kCGRenderingIntentDefault) : nullptr;
    if(image) {
        /* CGBitmapContextGetData writes raw backing pixels independent of the
         * guest's CTM (Inotia 1 / feanor2i flips CTM before calling GetData
         * and leaves it flipped). Invert the current CTM back to Y-up backing
         * space so CGContextDrawImage always places row 0 at the top of the
         * view. */
        const CGAffineTransform currentCTM = CGContextGetCTM(backing->context);
        const CGFloat det =
            currentCTM.a * currentCTM.d - currentCTM.b * currentCTM.c;
        if(std::fabs(det) > 1e-6 && std::isfinite(det)) {
            CGContextSaveGState(backing->context);
            CGContextConcatCTM(backing->context,
                CGAffineTransformInvert(currentCTM));
            CGContextSetBlendMode(backing->context, kCGBlendModeCopy);
            CGContextSetInterpolationQuality(backing->context,
                kCGInterpolationNone);
            CGContextDrawImage(backing->context, backing->offscreenRect, image);
            CGContextRestoreGState(backing->context);
        }
        CGImageRelease(image);
    }
    if(provider) CGDataProviderRelease(provider);
    if(space) CGColorSpaceRelease(space);
}

u32 MirrorHostBitmap(CGContextRef context) {
    CGContextFlush(context);
    auto *hostBytes = static_cast<uint8_t *>(CGBitmapContextGetData(context));
    const size_t bytesPerRow = CGBitmapContextGetBytesPerRow(context);
    const size_t height = CGBitmapContextGetHeight(context);
    if(TraceBitmapMirrors()) {
        std::fprintf(stderr,
            "LC32 CG mirror: request context=%p data=%p %zux%zu bpr=%zu bpc=%zu bpp=%zu info=0x%x depth=%u\n",
            context, hostBytes, CGBitmapContextGetWidth(context), height,
            bytesPerRow, CGBitmapContextGetBitsPerComponent(context),
            CGBitmapContextGetBitsPerPixel(context),
            static_cast<unsigned>(CGBitmapContextGetBitmapInfo(context)),
            LC32GuestCallbackDepth());
    }
    if(!hostBytes) return MirrorOffscreen(context);
    if(!bytesPerRow || !height ||
            bytesPerRow > kMaximumBitmapBytes / height) return 0;
    const size_t byteCount = bytesPerRow * height;
    size_t mappedSize = 0;
    const u32 guestData = AllocateOffscreenMirrorBytes(byteCount, mappedSize);
    if(!guestData) return 0;
    if(Dynarmic_mem_1write(guestData, byteCount,
            reinterpret_cast<char *>(hostBytes)) != 0) {
        (void)Dynarmic_munmap(guestData, mappedSize);
        return 0;
    }
    auto *backing = new BitmapBacking();
    backing->context = context;
    backing->guestData = guestData;
    backing->guestBytesPerRow = bytesPerRow;
    backing->hostBytesPerRow = bytesPerRow;
    backing->width = CGBitmapContextGetWidth(context);
    backing->height = height;
    backing->guestByteCount = byteCount;
    backing->mappedGuestByteCount = mappedSize;
    backing->ownsGuestData = true;
    backing->externalBytes = hostBytes;
    {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        bitmapBackings[context] = backing;
    }
    return guestData;
}

bool TryPremultipliedBitmapInfoFallback(u32 bitmapInfo, u32 &fallbackOut) {
    const u32 alphaInfo = bitmapInfo & static_cast<u32>(kCGBitmapAlphaInfoMask);
    if(alphaInfo == kCGImageAlphaLast) {
        fallbackOut = (bitmapInfo & ~static_cast<u32>(kCGBitmapAlphaInfoMask)) |
                      static_cast<u32>(kCGImageAlphaPremultipliedLast);
        return true;
    }
    if(alphaInfo == kCGImageAlphaFirst) {
        fallbackOut = (bitmapInfo & ~static_cast<u32>(kCGBitmapAlphaInfoMask)) |
                      static_cast<u32>(kCGImageAlphaPremultipliedFirst);
        return true;
    }
    return false;
}

void InvokeBitmapReleaseCallback(u32 callback, u32 releaseInfo, u32 guestData) {
    if(!callback) return;
    u32 args[] = {releaseInfo, guestData};
    if(Dynarmic_guest_thread_is_registered()) {
        (void)LC32InvokeGuestC(callback, false, 2, args);
        return;
    }
    LC32GuestBlockCallbackDescriptor descriptor = {};
    descriptor.kind = LC32GuestBlockCallbackKindFunction;
    descriptor.guestInvoke = callback;
    descriptor.argumentCount = 2;
    descriptor.resultKind = LC32GuestBlockValueVoid;
    descriptor.arguments[0].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[0].value = releaseInfo;
    descriptor.arguments[1].kind = LC32GuestBlockValueUnsigned32;
    descriptor.arguments[1].value = guestData;
    (void)Dynarmic_submit_guest_function_callback(&descriptor);
}

void ReleaseBitmapBacking(void *releaseInfo, void *) {
    auto *backing = static_cast<BitmapBacking *>(releaseInfo);
    if(!backing) return;
#ifdef LC32_TRACE_COREGRAPHICS
    {
        std::fprintf(stderr,
            "LC32 CG: release bitmap backing=%p context=%p guest=0x%08x bytes=%zu\n",
            backing, backing->context, backing->guestData,
            backing->guestByteCount);
    }
#endif
    /* A failed CGBitmapContextCreateWithData can synchronously invoke the
     * release callback before returning NULL. The creator still owns the
     * bookkeeping object until it has observed that return value. */
    if(!backing->context) return;
    /*
     * Do not copy pixels back here. Core Graphics invokes this callback only
     * while destroying the context, after the guest is allowed to have freed
     * the buffer supplied to CGBitmapContextCreate. Mutating operations and
     * CGBitmapContextGetData synchronize while that guest buffer is live.
     */
    if(backing->context) {
        std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
        const auto iterator = bitmapBackings.find(backing->context);
        if(iterator != bitmapBackings.end() && iterator->second == backing)
            bitmapBackings.erase(iterator);
    }
    if(backing->context) {
        std::lock_guard<std::mutex> lock(selectedFontsMutex);
        selectedFonts.erase(backing->context);
    }
    if(backing->guestReleaseCallback && !backing->ownsGuestData) {
        InvokeBitmapReleaseCallback(backing->guestReleaseCallback,
            backing->guestReleaseInfo, backing->guestData);
    }
    if(backing->ownsGuestData && backing->guestData != 0 &&
            backing->mappedGuestByteCount > 0) {
        (void)Dynarmic_munmap(backing->guestData,
            backing->mappedGuestByteCount);
    }
    delete backing;
}

} // namespace

__BEGIN_DECLS

void LC32CoreGraphicsSyncBitmapBacking(CGContextRef context) {
    if(!context) return;
    BitmapBacking *backing = FindBitmapBacking(context);
    if(!backing) return;
    if(backing->offscreen) {
        SyncGuestToHostBitmapBacking(context, backing);
        CompositeOffscreen(backing);
        {
            std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
            const auto it = bitmapBackings.find(context);
            if(it != bitmapBackings.end() && it->second == backing)
                bitmapBackings.erase(it);
        }
        if(backing->ownsGuestData && backing->guestData != 0 &&
           backing->mappedGuestByteCount > 0) {
            (void)Dynarmic_munmap(backing->guestData,
                backing->mappedGuestByteCount);
        }
        delete backing;
        return;
    }
    if(backing->externalBytes) {
        SyncGuestToHostBitmapBacking(context, backing);
        {
            std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
            const auto it = bitmapBackings.find(context);
            if(it != bitmapBackings.end() && it->second == backing)
                bitmapBackings.erase(it);
        }
        if(backing->ownsGuestData && backing->guestData != 0 &&
           backing->mappedGuestByteCount > 0) {
            (void)Dynarmic_munmap(backing->guestData,
                backing->mappedGuestByteCount);
        }
        delete backing;
        return;
    }
    SyncBitmapBacking(context, backing);
}

u32 LC32_CoreGraphics_Dispatch(u32 opcode, u32 guestCall, u32) {
    LC32CoreGraphicsCall call;
    if(!ReadCoreGraphicsCall(guestCall, call)) return 0;

    switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
        case LC32CoreGraphicsOpBitmapContextCreate:
        case LC32CoreGraphicsOpBitmapContextCreateWithData: {
            const bool hasRelease =
                opcode == LC32CoreGraphicsOpBitmapContextCreateWithData;
            if(!RequireCoreGraphicsSlots(call, hasRelease ? 9 : 7)) return 0;
            const size_t width = SlotU32(call, 1);
            const size_t height = SlotU32(call, 2);
            const size_t bytesPerRow = SlotU32(call, 4);
            if(height && bytesPerRow > kMaximumBitmapBytes / height)
                return 0;
            const size_t byteCount = bytesPerRow * height;
            if(byteCount > kMaximumBitmapBytes) return 0;
            const u32 guestData = SlotU32(call, 0);
#ifdef LC32_TRACE_COREGRAPHICS
            {
                std::fprintf(stderr,
                    "LC32 CG: bitmap create guest=0x%08x size=%zux%zu bpc=%u bpr=%zu cs=%p info=0x%08x bytes=%zu\n",
                    guestData, width, height, SlotU32(call, 3), bytesPerRow,
                    SlotHostObject<CGColorSpaceRef>(call, 5),
                    SlotU32(call, 6), byteCount);
            }
#endif
            if(guestData && static_cast<uint64_t>(guestData) + byteCount >
                    static_cast<uint64_t>(UINT32_MAX) + 1)
                return 0;

            BitmapBacking *backing = nullptr;
            void *hostData = nullptr;
            CGColorSpaceRef colorSpace =
                SlotHostObject<CGColorSpaceRef>(call, 5);
            size_t hostBytesPerRow = bytesPerRow;
            const u32 alphaInfo = SlotU32(call, 6) &
                static_cast<u32>(kCGBitmapAlphaInfoMask);
            const bool isEightBitRGBA = SlotU32(call, 3) == 8 &&
                colorSpace &&
                CGColorSpaceGetModel(colorSpace) == kCGColorSpaceModelRGB &&
                alphaInfo >= kCGImageAlphaPremultipliedLast &&
                alphaInfo <= kCGImageAlphaNoneSkipFirst &&
                bytesPerRow >= width * 4;
            if(guestData && isEightBitRGBA && hostBytesPerRow % 16) {
                hostBytesPerRow = (hostBytesPerRow + 15) & ~size_t(15);
            }
            if(height && hostBytesPerRow > kMaximumBitmapBytes / height)
                return 0;
            const size_t hostByteCount = hostBytesPerRow * height;
            u32 effectiveBitmapInfo = SlotU32(call, 6);
            u32 fallbackBitmapInfo = 0;
            const bool hasAlphaFallback = TryPremultipliedBitmapInfoFallback(
                effectiveBitmapInfo, fallbackBitmapInfo);
            if(guestData) {
                backing = new BitmapBacking();
                backing->guestData = guestData;
                backing->width = width;
                backing->guestBytesPerRow = bytesPerRow;
                backing->hostBytesPerRow = hostBytesPerRow;
                backing->height = height;
                backing->guestByteCount = byteCount;
                backing->bitsPerComponent = SlotU32(call, 3);
                backing->bitmapInfo = effectiveBitmapInfo;
                if(hostByteCount) {
                    backing->bytes = std::make_unique<uint8_t[]>(hostByteCount);
                    memset(backing->bytes.get(), 0, hostByteCount);
                    bool copied = true;
                    for(size_t row = 0; row < height; ++row) {
                        const u32 guestRow = guestData +
                            static_cast<u32>(row * bytesPerRow);
                        if(Dynarmic_mem_1read(guestRow, bytesPerRow,
                                reinterpret_cast<char *>(backing->bytes.get() +
                                    row * hostBytesPerRow)) != 0) {
                            copied = false;
                            break;
                        }
                    }
                    if(!copied) {
                            delete backing;
                            return 0;
                    }
                    hostData = backing->bytes.get();
                }
            } else if(width > 0 && height > 0) {
                CGContextRef probe = CGBitmapContextCreate(
                    nullptr, width, height, SlotU32(call, 3), bytesPerRow,
                    colorSpace, effectiveBitmapInfo);
                if(!probe && hasAlphaFallback) {
                    probe = CGBitmapContextCreate(
                        nullptr, width, height, SlotU32(call, 3), bytesPerRow,
                        colorSpace, fallbackBitmapInfo);
                    if(probe) effectiveBitmapInfo = fallbackBitmapInfo;
                }
                if(!probe) return 0;
                const size_t effectiveBpr = CGBitmapContextGetBytesPerRow(probe);
                CGContextRelease(probe);
                if(!effectiveBpr || effectiveBpr > kMaximumBitmapBytes / height)
                    return 0;
                const size_t effectiveByteCount = effectiveBpr * height;
                if(effectiveByteCount > kMaximumBitmapBytes) return 0;
                hostBytesPerRow = effectiveBpr;
                backing = new BitmapBacking();
                backing->ownsGuestData = true;
                backing->guestData = 0;
                backing->width = width;
                backing->guestBytesPerRow = effectiveBpr;
                backing->hostBytesPerRow = effectiveBpr;
                backing->height = height;
                backing->guestByteCount = effectiveByteCount;
                backing->bitsPerComponent = SlotU32(call, 3);
                backing->bitmapInfo = effectiveBitmapInfo;
                backing->bytes = std::make_unique<uint8_t[]>(effectiveByteCount);
                memset(backing->bytes.get(), 0, effectiveByteCount);
                hostData = backing->bytes.get();
            }

            CGContextRef context = backing
                ? CGBitmapContextCreateWithData(hostData, width, height,
                    SlotU32(call, 3), hostBytesPerRow, colorSpace,
                    effectiveBitmapInfo, ReleaseBitmapBacking, backing)
                : CGBitmapContextCreate(nullptr, width, height,
                    SlotU32(call, 3), bytesPerRow, colorSpace,
                    effectiveBitmapInfo);
            if(!context && hasAlphaFallback &&
               effectiveBitmapInfo != fallbackBitmapInfo) {
                effectiveBitmapInfo = fallbackBitmapInfo;
                if(backing) backing->bitmapInfo = effectiveBitmapInfo;
                context = backing
                    ? CGBitmapContextCreateWithData(hostData, width, height,
                        SlotU32(call, 3), hostBytesPerRow, colorSpace,
                        effectiveBitmapInfo, ReleaseBitmapBacking, backing)
                    : CGBitmapContextCreate(nullptr, width, height,
                        SlotU32(call, 3), bytesPerRow, colorSpace,
                        effectiveBitmapInfo);
            }
#ifdef LC32_TRACE_COREGRAPHICS
            {
                std::fprintf(stderr,
                    "LC32 CG: bitmap result context=%p backing=%p guest-bpr=%zu host-bpr=%zu\n",
                    context, backing, bytesPerRow, hostBytesPerRow);
            }
#endif
            if(!context) {
                delete backing;
                return 0;
            }
            if(backing) {
                if(hasRelease) {
                    backing->guestReleaseCallback = SlotU32(call, 7);
                    backing->guestReleaseInfo = SlotU32(call, 8);
                }
                backing->context = context;
                std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
                bitmapBackings.emplace(context, backing);
            }
            return LC32GuestObjectForOwnedHostObject(context);
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceRGB: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
            if(!colorSpace) return 0;
            return LC32GuestObjectForOwnedHostObject(colorSpace);
        }
        case LC32CoreGraphicsOpColorSpaceCreateWithName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFStringRef name = SlotHostObject<CFStringRef>(call, 0);
            CGColorSpaceRef colorSpace = name ? CGColorSpaceCreateWithName(name) : nullptr;
            return colorSpace ? LC32GuestObjectForOwnedHostObject(colorSpace) : 0;
        }
        case LC32CoreGraphicsOpColorSpaceRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            return 0;
        }
        case LC32CoreGraphicsOpContextClearRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextClearRect(context, SlotRect(call, 1));
            SyncBitmapBacking(context, backing);
            return 0;
        }
        case LC32CoreGraphicsOpContextDrawImage:
        case LC32CoreGraphicsOpContextDrawTiledImage: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGImageRef image = SlotHostObject<CGImageRef>(call, 5);
            if(!context || !image) return 0;
            RefreshImageDataProvider(image);
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            if(opcode == LC32CoreGraphicsOpContextDrawTiledImage)
                CGContextDrawTiledImage(context, SlotRect(call, 1), image);
            else
                CGContextDrawImage(context, SlotRect(call, 1), image);
            SyncBitmapBacking(context, backing);
            return 0;
        }
        case LC32CoreGraphicsOpContextRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            /* The guest backing may already have been freed before release. */
            return 0;
        }
        case LC32CoreGraphicsOpContextTranslateCTM: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(context) CGContextTranslateCTM(context,
                SlotCGFloat(call, 1), SlotCGFloat(call, 2));
            return 0;
        }
        case LC32CoreGraphicsOpImageGetHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetHeight(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetWidth: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetWidth(image)) : 0;
        }
        case LC32CoreGraphicsOpImageRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            return 0;
        }
        case LC32CoreGraphicsOpColorGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            CGColorSpaceRef space = color
                ? CGColorGetColorSpace(color) : nullptr;
            return space ? [(id)space guest_self] : 0;
        }
        case LC32CoreGraphicsOpColorGetNumberOfComponents: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            if(!color) return 0;
            const size_t count = CGColorGetNumberOfComponents(color);
            return count <= kMaximumColorComponents
                ? static_cast<u32>(count) : 0;
        }
        case LC32CoreGraphicsOpColorCopyComponents: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            const size_t capacity = SlotU32(call, 2);
            if(!color || !guestComponents ||
               capacity > kMaximumColorComponents) return 0;

            const size_t count = CGColorGetNumberOfComponents(color);
            const CGFloat *components = CGColorGetComponents(color);
            if(!components || count == 0 || count > capacity ||
               count > kMaximumColorComponents ||
               static_cast<uint64_t>(guestComponents) +
                   count * sizeof(float) >
                       static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }
            std::vector<float> guestValues(count);
            for(size_t index = 0; index < count; ++index)
                guestValues[index] = static_cast<float>(components[index]);
            return Dynarmic_mem_1write(guestComponents,
                guestValues.size() * sizeof(guestValues[0]),
                reinterpret_cast<char *>(guestValues.data())) == 0;
        }
        case LC32CoreGraphicsOpColorSpaceGetModel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            return static_cast<u32>(space
                ? CGColorSpaceGetModel(space)
                : kCGColorSpaceModelUnknown);
        }
        case LC32CoreGraphicsOpContextSetAlpha: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetAlpha(context, SlotCGFloat(call, 1));
            return 1;
        }
        case LC32CoreGraphicsOpColorSpaceGetNumberOfComponents: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            return space ? static_cast<u32>(CGColorSpaceGetNumberOfComponents(space)) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithFilename: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            const u32 guestFilename = SlotU32(call, 0);
            const size_t length = SlotU32(call, 1);
            if(!guestFilename ||
               length > LC32CoreGraphicsMaximumFilenameBytes ||
               static_cast<uint64_t>(guestFilename) + length + 1 >
                   static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }

            std::vector<char> filename(length + 1);
            if(Dynarmic_mem_1read(guestFilename, filename.size(),
                    filename.data()) != 0 || filename[length] != '\0' ||
               memchr(filename.data(), '\0', length) != nullptr) {
                return 0;
            }

            CGDataProviderRef provider =
                CGDataProviderCreateWithFilename(filename.data());
            if(!provider) return 0;
            return LC32GuestObjectForOwnedHostObject(provider);
        }
        case LC32CoreGraphicsOpDataProviderCreateWithCFData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFDataRef data = SlotHostObject<CFDataRef>(call, 0);
            if(!data || CFGetTypeID(data) != CFDataGetTypeID()) return 0;
            CGDataProviderRef provider =
                CGDataProviderCreateWithCFData(data);
            return provider
                ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithData: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            const u32 guestData = SlotU32(call, 1);
            const size_t size = SlotU32(call, 2);
            if(size > kMaximumBitmapBytes || (size && !guestData) ||
               static_cast<uint64_t>(guestData) + size >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            auto backing = std::make_shared<DataProviderBacking>();
            backing->bytes.resize(size ? size : 1);
            if(size && Dynarmic_mem_1read(guestData, size,
                    reinterpret_cast<char *>(backing->bytes.data())) != 0)
                return 0;
            backing->guestInfo = SlotU32(call, 0);
            backing->guestData = guestData;
            backing->guestSize = static_cast<u32>(size);
            backing->guestRelease = SlotU32(call, 3);
            auto *owner = new std::shared_ptr<DataProviderBacking>(backing);
            CGDataProviderRef provider = CGDataProviderCreateWithData(owner,
                backing->bytes.data(), size, ReleaseDataProviderBacking);
            /* CoreGraphics may invoke its release callback synchronously
             * when creation fails. The creator keeps its own reference so
             * either failure path can dispose the backing exactly once. */
            if(!provider &&
                    !backing->releaseCalled.load(std::memory_order_acquire))
                delete owner;
            if(provider &&
                    !backing->releaseCalled.load(std::memory_order_acquire)) {
                std::lock_guard<std::mutex> lock(dataProviderBackingsMutex);
                backing->provider = provider;
                dataProviderBackings[provider] = backing;
            }
            return provider
                ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpDataProviderRelease:
        case LC32CoreGraphicsOpDataProviderRetain: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            if(opcode == LC32CoreGraphicsOpDataProviderRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGDataProviderRetain(provider));
            CGDataProviderRelease(provider);
            return 0;
        }
        case LC32CoreGraphicsOpDataProviderCopyData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            RefreshDataProviderBacking(provider);
            CFDataRef data = CGDataProviderCopyData(provider);
            return data ? LC32GuestObjectForOwnedHostObject(data) : 0;
        }
        case LC32CoreGraphicsOpFontCreateWithDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            CGFontRef font = CGFontCreateWithDataProvider(provider);
            return font ? LC32GuestObjectForOwnedHostObject(font) : 0;
        }
        case LC32CoreGraphicsOpFontCopyTableForTag: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID()) return 0;
            CFDataRef table = CGFontCopyTableForTag(font, SlotU32(call, 1));
            if(!table) return 0;
            /* CoreGraphics can return a no-copy view into the font's mapped
             * provider. Keep the guest's Copy result valid even after the
             * guest releases its font before accessing the table bytes. */
            CFDataRef data = CFDataCreate(kCFAllocatorDefault,
                CFDataGetBytePtr(table), CFDataGetLength(table));
            CFRelease(table);
            return data ? LC32GuestObjectForOwnedHostObject(data) : 0;
        }
        case LC32CoreGraphicsOpFontCreateWithFontName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFStringRef name = SlotHostObject<CFStringRef>(call, 0);
            CGFontRef font = name ? CreateCGFontWithLegacyRemap(name) : nullptr;
            return font ? LC32GuestObjectForOwnedHostObject(font) : 0;
        }
        case LC32CoreGraphicsOpFontGetItalicAngle: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            return font ? ReturnCGFloat(CGFontGetItalicAngle(font)) : 0;
        }
        case LC32CoreGraphicsOpFontGetUnitsPerEm:
        case LC32CoreGraphicsOpFontGetAscent:
        case LC32CoreGraphicsOpFontGetDescent:
        case LC32CoreGraphicsOpFontGetCapHeight:
        case LC32CoreGraphicsOpFontGetLeading:
        case LC32CoreGraphicsOpFontGetNumberOfGlyphs:
        case LC32CoreGraphicsOpFontGetXHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID()) return 0;
            int value;
            switch(opcode) {
                case LC32CoreGraphicsOpFontGetUnitsPerEm:
                    value = CGFontGetUnitsPerEm(font); break;
                case LC32CoreGraphicsOpFontGetAscent:
                    value = CGFontGetAscent(font); break;
                case LC32CoreGraphicsOpFontGetDescent:
                    value = CGFontGetDescent(font); break;
                case LC32CoreGraphicsOpFontGetCapHeight:
                    value = CGFontGetCapHeight(font); break;
                case LC32CoreGraphicsOpFontGetLeading:
                    value = CGFontGetLeading(font); break;
                case LC32CoreGraphicsOpFontGetNumberOfGlyphs:
                    return static_cast<u32>(CGFontGetNumberOfGlyphs(font));
                default:
                    value = CGFontGetXHeight(font); break;
            }
            return static_cast<u32>(value);
        }
        case LC32CoreGraphicsOpFontGetGlyphAdvances:
        case LC32CoreGraphicsOpFontGetGlyphBBoxes: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, 1);
            const size_t count = SlotU32(call, 2);
            const u32 guestAdvances = SlotU32(call, 3);
            if(!font || CFGetTypeID(font) != CGFontGetTypeID() ||
               count > kMaximumFontGlyphs) return 0;
            if(!count) return 1;
            static_assert(sizeof(CGGlyph) == 2 && sizeof(int) == 4,
                "CGFont glyphs and advances must match the ARM32 ABI");
            const size_t glyphBytes = count * sizeof(CGGlyph);
            const bool wantsBounds = opcode == LC32CoreGraphicsOpFontGetGlyphBBoxes;
            const size_t advanceBytes = count * (wantsBounds ? 4 * sizeof(float) : sizeof(int));
            if(!guestGlyphs || !guestAdvances ||
               static_cast<uint64_t>(guestGlyphs) + glyphBytes >
                   static_cast<uint64_t>(UINT32_MAX) + 1 ||
               static_cast<uint64_t>(guestAdvances) + advanceBytes >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;

            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, glyphBytes,
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
            if(wantsBounds) {
                std::vector<CGRect> bounds(count);
                if(!CGFontGetGlyphBBoxes(font, glyphs.data(), count, bounds.data())) return 0;
                std::vector<float> narrowed(count * 4);
                for(size_t i = 0; i < count; ++i) {
                    narrowed[i * 4] = bounds[i].origin.x;
                    narrowed[i * 4 + 1] = bounds[i].origin.y;
                    narrowed[i * 4 + 2] = bounds[i].size.width;
                    narrowed[i * 4 + 3] = bounds[i].size.height;
                }
                return Dynarmic_mem_1write(guestAdvances, advanceBytes,
                    reinterpret_cast<char *>(narrowed.data())) == 0;
            }
            std::vector<int> advances(count);
            if(!CGFontGetGlyphAdvances(font, glyphs.data(), count, advances.data())) return 0;
            return Dynarmic_mem_1write(guestAdvances, advanceBytes,
                reinterpret_cast<char *>(advances.data())) == 0;
        }
        case LC32CoreGraphicsOpImageCreate: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            const size_t width = SlotU32(call, 0);
            const size_t height = SlotU32(call, 1);
            const size_t bitsPerComponent = SlotU32(call, 2);
            const size_t bitsPerPixel = SlotU32(call, 3);
            const size_t bytesPerRow = SlotU32(call, 4);
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 5);
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 7);
            const u32 guestDecode = SlotU32(call, 8);
            const u32 shouldInterpolate = SlotU32(call, 9);
            const u32 intentValue = SlotU32(call, 10);

            if(!width || !height || !bitsPerComponent || !bitsPerPixel ||
               !bytesPerRow || !provider || shouldInterpolate > 1 ||
               intentValue > kCGRenderingIntentSaturation ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID() ||
               (space && CFGetTypeID(space) != CGColorSpaceGetTypeID())) {
                return 0;
            }

            /* Keep pathological guest metadata from making CoreGraphics
             * reserve an unbounded image. The row must contain every pixel,
             * and the represented backing remains within the same limit as
             * the bitmap-context bridge. */
            if(width > (SIZE_MAX - 7) / bitsPerPixel) return 0;
            const size_t minimumBytesPerRow =
                (width * bitsPerPixel + 7) / 8;
            if(bytesPerRow < minimumBytesPerRow ||
               bytesPerRow > kMaximumBitmapBytes / height) {
                return 0;
            }

            std::vector<CGFloat> decodeValues;
            const CGFloat *decode = nullptr;
            if(guestDecode) {
                if(!space) return 0;
                const size_t componentCount =
                    CGColorSpaceGetNumberOfComponents(space);
                if(!componentCount ||
                   componentCount > kMaximumColorComponents ||
                   componentCount > SIZE_MAX / 2 ||
                   !ReadGuestCGFloatArray(guestDecode,
                       componentCount * 2, false,
                       decodeValues, decode)) {
                    return 0;
                }
            }

            RefreshDataProviderBacking(provider);
            CGImageRef image = CGImageCreate(width, height,
                bitsPerComponent, bitsPerPixel, bytesPerRow, space,
                static_cast<CGBitmapInfo>(SlotU32(call, 6)), provider,
                decode, shouldInterpolate != 0,
                static_cast<CGColorRenderingIntent>(intentValue));
            return image ? LC32GuestObjectForOwnedHostObject(image) : 0;
        }
        case LC32CoreGraphicsOpImageMaskCreate: {
            if(!RequireCoreGraphicsSlots(call, 8)) return 0;
            const size_t width = SlotU32(call, 0);
            const size_t height = SlotU32(call, 1);
            const size_t bitsPerComponent = SlotU32(call, 2);
            const size_t bitsPerPixel = SlotU32(call, 3);
            const size_t bytesPerRow = SlotU32(call, 4);
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 5);
            const u32 guestDecode = SlotU32(call, 6);
            const u32 shouldInterpolate = SlotU32(call, 7);

            if(!width || !height || !bitsPerComponent || !bitsPerPixel ||
               !bytesPerRow || !provider || shouldInterpolate > 1 ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) {
                return 0;
            }
            if(width > (SIZE_MAX - 7) / bitsPerPixel) return 0;
            const size_t minimumBytesPerRow =
                (width * bitsPerPixel + 7) / 8;
            if(bytesPerRow < minimumBytesPerRow ||
               bytesPerRow > kMaximumBitmapBytes / height) {
                return 0;
            }

            std::vector<CGFloat> decodeValues;
            const CGFloat *decode = nullptr;
            if(guestDecode && !ReadGuestCGFloatArray(
                    guestDecode, 2, false, decodeValues, decode)) {
                return 0;
            }

            RefreshDataProviderBacking(provider);
            CGImageRef mask = CGImageMaskCreate(width, height,
                bitsPerComponent, bitsPerPixel, bytesPerRow, provider,
                decode, shouldInterpolate != 0);
            return mask ? LC32GuestObjectForOwnedHostObject(mask) : 0;
        }
        case LC32CoreGraphicsOpDataProviderCreateSequential: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            auto backing = std::make_shared<SequentialDataProviderBacking>();
            backing->guestInfo = SlotU32(call, 0);
            backing->guestGetBytes = SlotU32(call, 1);
            backing->guestSkipForward = SlotU32(call, 2);
            backing->guestRewind = SlotU32(call, 3);
            backing->guestReleaseInfo = SlotU32(call, 4);
            CGDataProviderSequentialCallbacks callbacks = {
                0,
                backing->guestGetBytes ? SequentialGetBytesBridge : nullptr,
                backing->guestSkipForward ? SequentialSkipForwardBridge : nullptr,
                backing->guestRewind ? SequentialRewindBridge : nullptr,
                SequentialReleaseInfoBridge,
            };
            auto *owner =
                new std::shared_ptr<SequentialDataProviderBacking>(backing);
            CGDataProviderRef provider =
                CGDataProviderCreateSequential(owner, &callbacks);
            if(!provider &&
                    !backing->releaseCalled.load(std::memory_order_acquire)) {
                delete owner;
            }
            return provider
                ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpImageCreateWithJPEGDataProvider:
        case LC32CoreGraphicsOpImageCreateWithPNGDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) {
                return 0;
            }

            const u32 guestDecode = SlotU32(call, 1);
            const bool shouldInterpolate = SlotU32(call, 2) != 0;
            const u32 intentValue = SlotU32(call, 3);
            if(intentValue > kCGRenderingIntentSaturation) return 0;
            const auto intent = static_cast<CGColorRenderingIntent>(intentValue);
            const bool isJPEG = static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                LC32CoreGraphicsOpImageCreateWithJPEGDataProvider;
            RefreshDataProviderBacking(provider);

            if(!guestDecode) {
                CGImageRef image = isJPEG
                    ? CGImageCreateWithJPEGDataProvider(provider, nullptr,
                        shouldInterpolate, intent)
                    : CGImageCreateWithPNGDataProvider(provider, nullptr,
                        shouldInterpolate, intent);
                if(!image) return 0;
                return LC32GuestObjectForOwnedHostObject(image);
            }

            /* Snapshot the provider so we can determine the image color space
             * component count without double-consuming a sequential provider,
             * then marshal the guest float decode array to host CGFloat[]. */
            CFDataRef providerData = CGDataProviderCopyData(provider);
            if(!providerData) return 0;
            CGDataProviderRef replayProvider =
                CGDataProviderCreateWithCFData(providerData);
            CFRelease(providerData);
            if(!replayProvider) return 0;

            CGImageRef probe = isJPEG
                ? CGImageCreateWithJPEGDataProvider(replayProvider, nullptr,
                    shouldInterpolate, intent)
                : CGImageCreateWithPNGDataProvider(replayProvider, nullptr,
                    shouldInterpolate, intent);
            if(!probe) {
                CGDataProviderRelease(replayProvider);
                return 0;
            }

            CGColorSpaceRef colorSpace = CGImageGetColorSpace(probe);
            const size_t componentCount = colorSpace
                ? CGColorSpaceGetNumberOfComponents(colorSpace) : 0;
            CGImageRelease(probe);

            std::vector<CGFloat> decodeValues;
            const CGFloat *decode = nullptr;
            if(!componentCount ||
               componentCount > kMaximumColorComponents ||
               componentCount > SIZE_MAX / 2 ||
               !ReadGuestCGFloatArray(guestDecode,
                   componentCount * 2, false,
                   decodeValues, decode)) {
                CGDataProviderRelease(replayProvider);
                return 0;
            }

            CGImageRef image = isJPEG
                ? CGImageCreateWithJPEGDataProvider(replayProvider, decode,
                    shouldInterpolate, intent)
                : CGImageCreateWithPNGDataProvider(replayProvider, decode,
                    shouldInterpolate, intent);
            CGDataProviderRelease(replayProvider);
            if(!image) return 0;
            return LC32GuestObjectForOwnedHostObject(image);
        }
        case LC32CoreGraphicsOpLayerCreateWithContext: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef auxiliaryInfo = SlotHostObject<CFDictionaryRef>(call, 3);
            if(!context || (auxiliaryInfo &&
                CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID())) return 0;
            CGLayerRef layer = CGLayerCreateWithContext(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)), auxiliaryInfo);
            return layer ? LC32GuestObjectForOwnedHostObject(layer) : 0;
        }
        case LC32CoreGraphicsOpLayerGetContext: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 0);
            CGContextRef context = layer ? CGLayerGetContext(layer) : nullptr;
            return context ? [(id)context guest_self] : 0;
        }
        case LC32CoreGraphicsOpContextDrawLayerAtPoint: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 3);
            if(!context || !layer) return 0;
            CGContextDrawLayerAtPoint(context,
                CGPointMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)), layer);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpPathCreateMutable: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGMutablePathRef path = CGPathCreateMutable();
            if(!path) return 0;
            /* CGPathCreateMutable returns +1. Keep that ownership paired with
             * the +1 guest proxy returned by -guest_self. */
            return LC32GuestObjectForOwnedHostObject(path);
        }
        case LC32CoreGraphicsOpPathAddLineToPoint:
        case LC32CoreGraphicsOpPathMoveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 10)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpPathAddLineToPoint) {
                CGPathAddLineToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            } else {
                CGPathMoveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            }
            return 1;
        }
        case LC32CoreGraphicsOpPathContainsPoint: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            const CGPoint point = CGPointMake(
                SlotCGFloat(call, 8), SlotCGFloat(call, 9));
            return CGPathContainsPoint(path, transform, point,
                SlotU32(call, 10) != 0);
        }
        case LC32CoreGraphicsOpPathCloseSubpath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGPathCloseSubpath(path);
            return 1;
        }
        case LC32CoreGraphicsOpPathRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            /* Guest CFRelease performs the paired proxy/native decrement.
             * This opcode deliberately validates without releasing again. */
            return SlotHostObject<CGPathRef>(call, 0) != nullptr;
        }
        case LC32CoreGraphicsOpColorCreate: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!space || !guestComponents) return 0;

            const size_t colorComponents =
                CGColorSpaceGetNumberOfComponents(space);
            if(colorComponents >= kMaximumColorComponents) return 0;
            const size_t count = colorComponents + 1;
            const size_t byteCount = count * sizeof(float);
            if(static_cast<uint64_t>(guestComponents) + byteCount >
                    static_cast<uint64_t>(UINT32_MAX) + 1) {
                return 0;
            }

            std::vector<float> guestValues(count);
            if(Dynarmic_mem_1read(guestComponents, byteCount,
                    reinterpret_cast<char *>(guestValues.data())) != 0) {
                return 0;
            }
            std::vector<CGFloat> hostValues(count);
            for(size_t index = 0; index < count; ++index)
                hostValues[index] = guestValues[index];
            CGColorRef color = CGColorCreate(space, hostValues.data());
            return color ? LC32GuestObjectForOwnedHostObject(color) : 0;
        }
        case LC32CoreGraphicsOpColorEqualToColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorRef color1 = SlotHostObject<CGColorRef>(call, 0);
            CGColorRef color2 = SlotHostObject<CGColorRef>(call, 1);
            return CGColorEqualToColor(color1, color2);
        }
        case LC32CoreGraphicsOpColorGetAlpha: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            return color ? ReturnCGFloat(CGColorGetAlpha(color)) : 0;
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceGray: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceGray();
            return colorSpace
                ? LC32GuestObjectForOwnedHostObject(colorSpace) : 0;
        }
        case LC32CoreGraphicsOpGradientCreateWithColorComponents: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            const size_t stopCount = SlotU32(call, 3);
            if(!stopCount || stopCount > kMaximumGradientStops) return 0;

            /* CoreGraphics uses Generic RGB when the space is NULL. Every
             * stop contains the color-space components followed by alpha. */
            size_t colorComponentCount = space
                ? CGColorSpaceGetNumberOfComponents(space) : 3;
            if(!colorComponentCount ||
               colorComponentCount > kMaximumGradientComponentsPerStop ||
               colorComponentCount + 1 > SIZE_MAX / stopCount) {
                return 0;
            }
            if(space) {
                const CGColorSpaceModel model = CGColorSpaceGetModel(space);
                if(model == kCGColorSpaceModelIndexed ||
                   model == kCGColorSpaceModelPattern) {
                    return 0;
                }
            }

            const size_t componentCount =
                (colorComponentCount + 1) * stopCount;
            std::vector<CGFloat> components;
            const CGFloat *componentPointer;
            if(!ReadGuestCGFloatArray(SlotU32(call, 1), componentCount,
                    false, components, componentPointer)) {
                return 0;
            }
            std::vector<CGFloat> locations;
            const CGFloat *locationPointer;
            if(!ReadGuestGradientLocations(SlotU32(call, 2), stopCount,
                    locations, locationPointer)) {
                return 0;
            }

            CGGradientRef gradient = CGGradientCreateWithColorComponents(
                space, componentPointer, locationPointer, stopCount);
            return gradient
                ? LC32GuestObjectForOwnedHostObject(gradient) : 0;
        }
        case LC32CoreGraphicsOpGradientCreateWithColors: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorSpaceRef space =
                SlotHostObject<CGColorSpaceRef>(call, 0);
            CFArrayRef colors = SlotHostObject<CFArrayRef>(call, 1);
            if(!colors || CFGetTypeID(colors) != CFArrayGetTypeID()) return 0;
            const CFIndex signedCount = CFArrayGetCount(colors);
            if(signedCount <= 0 ||
               static_cast<uint64_t>(signedCount) > kMaximumGradientStops) {
                return 0;
            }
            const size_t stopCount = static_cast<size_t>(signedCount);
            for(CFIndex index = 0; index < signedCount; ++index) {
                CFTypeRef color = static_cast<CFTypeRef>(
                    CFArrayGetValueAtIndex(colors, index));
                if(!color || CFGetTypeID(color) != CGColorGetTypeID())
                    return 0;
            }

            std::vector<CGFloat> locations;
            const CGFloat *locationPointer;
            if(!ReadGuestGradientLocations(SlotU32(call, 2), stopCount,
                    locations, locationPointer)) {
                return 0;
            }
            CGGradientRef gradient = CGGradientCreateWithColors(
                space, colors, locationPointer);
            return gradient
                ? LC32GuestObjectForOwnedHostObject(gradient) : 0;
        }
        case LC32CoreGraphicsOpBitmapContextCreateImage: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            if(backing && backing->bytes && backing->bitsPerComponent == 5) {
                CGImageRef alphaImage = CreateArgb1555AlphaPreservingImageIfMixed(
                    backing->bytes.get(), backing->width, backing->height,
                    backing->hostBytesPerRow, backing->bitsPerComponent,
                    backing->bitmapInfo, CGBitmapContextGetColorSpace(context),
                    kCGRenderingIntentDefault, false);
                if(alphaImage) {
                    return LC32GuestObjectForOwnedHostObject(alphaImage);
                }
            }
            CGImageRef image = CGBitmapContextCreateImage(context);
            return image ? LC32GuestObjectForOwnedHostObject(image) : 0;
        }
        case LC32CoreGraphicsOpBitmapContextGetWidth:
        case LC32CoreGraphicsOpBitmapContextGetHeight: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            return static_cast<u32>(opcode == LC32CoreGraphicsOpBitmapContextGetWidth
                ? CGBitmapContextGetWidth(context) : CGBitmapContextGetHeight(context));
        }
        case LC32CoreGraphicsOpBitmapContextGetBytesPerRow: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            BitmapBacking *backing = context
                ? FindBitmapBacking(context) : nullptr;
            return backing ? static_cast<u32>(backing->guestBytesPerRow)
                : context ? static_cast<u32>(CGBitmapContextGetBytesPerRow(context))
                : 0;
        }
        case LC32CoreGraphicsOpBitmapContextGetData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = nullptr;
            bool needsGuestAllocation = false;
            size_t guestByteCount = 0;
            {
                std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
                const auto iterator = bitmapBackings.find(context);
                if(iterator == bitmapBackings.end()) {
                    backing = nullptr;
                } else {
                    backing = iterator->second;
                    if(backing && backing->ownsGuestData &&
                            backing->guestData == 0 &&
                            backing->guestByteCount > 0) {
                        needsGuestAllocation = true;
                        guestByteCount = backing->guestByteCount;
                    }
                }
            }
            if(!backing) {
                return MirrorHostBitmap(context);
            }
            if(needsGuestAllocation) {
                const size_t mappedSize =
                    (guestByteCount + DYN_PAGE_MASK) & ~size_t(DYN_PAGE_MASK);
                const u32 mapped = Dynarmic_mmap(
                    0, mappedSize, PROT_READ | PROT_WRITE,
                    MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
                if(mapped == UINT32_MAX) return 0;
                u32 redundantMapping = 0;
                {
                    std::lock_guard<std::mutex> lock(bitmapBackingsMutex);
                    if(backing->guestData == 0) {
                        backing->guestData = mapped;
                        backing->mappedGuestByteCount = mappedSize;
                    } else {
                        redundantMapping = mapped;
                    }
                }
                if(redundantMapping != 0) {
                    (void)Dynarmic_munmap(redundantMapping, mappedSize);
                }
            }
            SyncBitmapBacking(context, backing);
            return backing->guestData;
        }
        case LC32CoreGraphicsOpContextSetFont: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFontRef font = SlotHostObject<CGFontRef>(call, 1);
            if(context && font && CFGetTypeID(font) == CGFontGetTypeID()) {
                CGContextSetFont(context, font);
                CFStringRef psName = CGFontCopyPostScriptName(font);
                if(psName) {
                    char buffer[512] = {};
                    if(CFStringGetCString(psName, buffer, sizeof(buffer),
                            kCFStringEncodingUTF8)) {
                        std::lock_guard<std::mutex> lock(selectedFontsMutex);
                        selectedFonts[context].fontName = buffer;
                    }
                    CFRelease(psName);
                }
            }
            return 0;
        }
        case LC32CoreGraphicsOpContextSetCharacterSpacing:
        case LC32CoreGraphicsOpContextSetFontSize: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGFloat value = SlotCGFloat(call, 1);
            if(opcode == LC32CoreGraphicsOpContextSetFontSize) {
                CGContextSetFontSize(context, value);
                std::lock_guard<std::mutex> lock(selectedFontsMutex);
                selectedFonts[context].fontSize = value;
            } else {
                CGContextSetCharacterSpacing(context, value);
                std::lock_guard<std::mutex> lock(selectedFontsMutex);
                selectedFonts[context].charSpacing = value;
            }
            return 0;
        }
        case LC32CoreGraphicsOpContextSetTextDrawingMode: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 mode = SlotU32(call, 1);
            if(context && mode <= kCGTextClip)
                CGContextSetTextDrawingMode(context,
                    static_cast<CGTextDrawingMode>(mode));
            return 0;
        }
        case LC32CoreGraphicsOpContextShowGlyphsAtPoint:
        case LC32CoreGraphicsOpContextShowGlyphs: {
            const bool atPoint = opcode ==
                LC32CoreGraphicsOpContextShowGlyphsAtPoint;
            if(!RequireCoreGraphicsSlots(call, atPoint ? 5 : 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, atPoint ? 3 : 1);
            const size_t count = SlotU32(call, atPoint ? 4 : 2);
            if(!context || !guestGlyphs || !count ||
               count > kMaximumFontGlyphs ||
               static_cast<uint64_t>(guestGlyphs) + count * sizeof(CGGlyph) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, count * sizeof(CGGlyph),
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            if(atPoint) {
                CGContextShowGlyphsAtPoint(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), glyphs.data(), count);
            } else {
                CGContextShowGlyphs(context, glyphs.data(), count);
            }
#pragma clang diagnostic pop
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextShowGlyphsAtPositions: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, 1);
            const size_t count = SlotU32(call, 3);
            std::vector<CGPoint> positions;
            if(!context || !guestGlyphs || count > kMaximumFontGlyphs ||
               static_cast<uint64_t>(guestGlyphs) + count * sizeof(CGGlyph) >
                   static_cast<uint64_t>(UINT32_MAX) + 1 ||
               !ReadGuestPoints(SlotU32(call, 2), count, positions)) return 0;
            std::vector<CGGlyph> glyphs(count);
            if(Dynarmic_mem_1read(guestGlyphs, count * sizeof(CGGlyph),
                    reinterpret_cast<char *>(glyphs.data())) != 0) return 0;
            CGContextShowGlyphsAtPositions(context, glyphs.data(), positions.data(), count);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextBeginTransparencyLayer: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef auxiliaryInfo =
                SlotHostObject<CFDictionaryRef>(call, 1);
            if(!context || (auxiliaryInfo &&
                CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID()))
                return 0;
            CGContextBeginTransparencyLayer(context, auxiliaryInfo);
            return 1;
        }
        case LC32CoreGraphicsOpContextEndTransparencyLayer: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextEndTransparencyLayer(context);
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpContextSaveGState:
        case LC32CoreGraphicsOpContextRestoreGState:
        case LC32CoreGraphicsOpContextBeginPath:
        case LC32CoreGraphicsOpContextClosePath:
        case LC32CoreGraphicsOpContextClip:
        case LC32CoreGraphicsOpContextFlush:
        case LC32CoreGraphicsOpContextFillPath:
        case LC32CoreGraphicsOpContextStrokePath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextSaveGState:
                    CGContextSaveGState(context);
                    break;
                case LC32CoreGraphicsOpContextRestoreGState:
                    CGContextRestoreGState(context);
                    break;
                case LC32CoreGraphicsOpContextBeginPath:
                    CGContextBeginPath(context);
                    break;
                case LC32CoreGraphicsOpContextClosePath:
                    CGContextClosePath(context);
                    break;
                case LC32CoreGraphicsOpContextClip:
                    CGContextClip(context);
                    break;
                case LC32CoreGraphicsOpContextFlush:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextFlush(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextFillPath:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextFillPath(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokePath:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextStrokePath(context);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawPath(context,
                static_cast<CGPathDrawingMode>(SlotU32(call, 1)));
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextMoveToPoint:
        case LC32CoreGraphicsOpContextAddLineToPoint:
        case LC32CoreGraphicsOpContextScaleCTM:
        case LC32CoreGraphicsOpContextSetGrayFillColor:
        case LC32CoreGraphicsOpContextSetGrayStrokeColor:
        case LC32CoreGraphicsOpContextSetTextPosition: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGFloat first = SlotCGFloat(call, 1);
            const CGFloat second = SlotCGFloat(call, 2);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextMoveToPoint:
                    CGContextMoveToPoint(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextAddLineToPoint:
                    CGContextAddLineToPoint(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextScaleCTM:
                    CGContextScaleCTM(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetGrayFillColor:
                    CGContextSetGrayFillColor(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetGrayStrokeColor:
                    CGContextSetGrayStrokeColor(context, first, second);
                    break;
                case LC32CoreGraphicsOpContextSetTextPosition:
                    CGContextSetTextPosition(context, first, second);
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextGetTextPosition: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestAddress = SlotU32(call, 1);
            if(!context || !guestAddress ||
               static_cast<uint64_t>(guestAddress) + 2 * sizeof(float) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            const CGPoint position = CGContextGetTextPosition(context);
            float guestPosition[] = {
                static_cast<float>(position.x),
                static_cast<float>(position.y),
            };
            return Dynarmic_mem_1write(guestAddress, sizeof(guestPosition),
                reinterpret_cast<char *>(guestPosition)) == 0;
        }
        case LC32CoreGraphicsOpContextAddCurveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddCurveToPoint(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6));
            return 1;
        }
        case LC32CoreGraphicsOpContextAddLines: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGPoint> points;
            if(!context || !ReadGuestPoints(SlotU32(call, 1),
                    SlotU32(call, 2), points)) {
                return 0;
            }
            CGContextAddLines(context, points.data(), points.size());
            return 1;
        }
        case LC32CoreGraphicsOpContextRotateCTM: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(context) CGContextRotateCTM(context, SlotCGFloat(call, 1));
            return context ? 1 : 0;
        }
        case LC32CoreGraphicsOpContextAddArc: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddArc(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                SlotCGFloat(call, 4), SlotCGFloat(call, 5),
                SlotU32(call, 6) != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextAddArcToPoint: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextAddArcToPoint(context, SlotCGFloat(call, 1),
                SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            return 1;
        }
        case LC32CoreGraphicsOpContextAddRect:
        case LC32CoreGraphicsOpContextFillRect:
        case LC32CoreGraphicsOpContextStrokeRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGRect rect = SlotRect(call, 1);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextAddRect:
                    CGContextAddRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextFillRect:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextFillRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokeRect:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextStrokeRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextAddPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGPathRef path = SlotHostObject<CGPathRef>(call, 1);
            if(!context || !path) return 0;
            CGContextAddPath(context, path);
            return 1;
        }
        case LC32CoreGraphicsOpContextClipToMask: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGImageRef mask = SlotHostObject<CGImageRef>(call, 5);
            if(!context || !mask) return 0;
            RefreshImageDataProvider(mask);
            CGContextClipToMask(context, SlotRect(call, 1), mask);
            return 1;
        }
        case LC32CoreGraphicsOpContextConcatCTM: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextConcatCTM(context, CGAffineTransformMake(
                SlotCGFloat(call, 1), SlotCGFloat(call, 2),
                SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6)));
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawLinearGradient: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGGradientRef gradient =
                SlotHostObject<CGGradientRef>(call, 1);
            const u32 options = SlotU32(call, 6);
            const u32 validOptions = kCGGradientDrawsBeforeStartLocation |
                kCGGradientDrawsAfterEndLocation;
            if(!context || !gradient || (options & ~validOptions)) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawLinearGradient(context, gradient,
                CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3)),
                CGPointMake(SlotCGFloat(call, 4), SlotCGFloat(call, 5)),
                static_cast<CGGradientDrawingOptions>(options));
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextDrawRadialGradient: {
            if(!RequireCoreGraphicsSlots(call, 9)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGGradientRef gradient =
                SlotHostObject<CGGradientRef>(call, 1);
            if(!context || !gradient) return 0;
            const u32 options = SlotU32(call, 8);
            const u32 validOptions = kCGGradientDrawsBeforeStartLocation |
                kCGGradientDrawsAfterEndLocation;
            if(options & ~validOptions) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawRadialGradient(context, gradient,
                CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3)),
                SlotCGFloat(call, 4),
                CGPointMake(SlotCGFloat(call, 5), SlotCGFloat(call, 6)),
                SlotCGFloat(call, 7),
                static_cast<CGGradientDrawingOptions>(options));
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextAddEllipseInRect:
        case LC32CoreGraphicsOpContextClipToRect:
        case LC32CoreGraphicsOpContextFillEllipseInRect:
        case LC32CoreGraphicsOpContextStrokeEllipseInRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGRect rect = SlotRect(call, 1);
            switch(static_cast<LC32CoreGraphicsOpcode>(opcode)) {
                case LC32CoreGraphicsOpContextAddEllipseInRect:
                    CGContextAddEllipseInRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextClipToRect:
                    CGContextClipToRect(context, rect);
                    break;
                case LC32CoreGraphicsOpContextFillEllipseInRect:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextFillEllipseInRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                case LC32CoreGraphicsOpContextStrokeEllipseInRect:
                    SyncGuestToHostBitmapBacking(context, FindBitmapBacking(context));
                    CGContextStrokeEllipseInRect(context, rect);
                    SyncBitmapBacking(context, FindBitmapBacking(context));
                    break;
                default:
                    break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColorWithColor:
        case LC32CoreGraphicsOpContextSetStrokeColorWithColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRef color = SlotHostObject<CGColorRef>(call, 1);
            if(!context || !color) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpContextSetFillColorWithColor) {
                CGContextSetFillColorWithColor(context, color);
            } else {
                CGContextSetStrokeColorWithColor(context, color);
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetRGBFillColor:
        case LC32CoreGraphicsOpContextSetRGBStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            if(static_cast<LC32CoreGraphicsOpcode>(opcode) ==
                    LC32CoreGraphicsOpContextSetRGBFillColor) {
                CGContextSetRGBFillColor(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                    SlotCGFloat(call, 4));
            } else {
                CGContextSetRGBStrokeColor(context, SlotCGFloat(call, 1),
                    SlotCGFloat(call, 2), SlotCGFloat(call, 3),
                    SlotCGFloat(call, 4));
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShadowWithColor: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRef color = SlotHostObject<CGColorRef>(call, 4);
            if(!context) return 0;
            CGContextSetShadowWithColor(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                SlotCGFloat(call, 3), color);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShadow: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetShadow(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                SlotCGFloat(call, 3));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!context || !guestComponents) return 0;

            const auto getFillColorSpace =
                GetContextFillColorSpaceFunction();
            if(!getFillColorSpace) {
                ReportMissingContextFillColorSpaceFunction();
                return 0;
            }

            CGColorSpaceRef space = getFillColorSpace(context);
            if(!space ||
               CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                return 0;
            }
            const size_t colorComponentCount =
                CGColorSpaceGetNumberOfComponents(space);
            if(!colorComponentCount ||
               colorComponentCount >= kMaximumColorComponents) {
                return 0;
            }

            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadGuestCGFloatArray(guestComponents,
                    colorComponentCount + 1, false,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetFillColor(context, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetBlendMode: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 mode = SlotU32(call, 1);
            if(!context || mode > kCGBlendModePlusLighter) return 0;
            CGContextSetBlendMode(context, static_cast<CGBlendMode>(mode));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetInterpolationQuality: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 quality = SlotU32(call, 1);
            if(!context || quality > kCGInterpolationMedium) return 0;
            CGContextSetInterpolationQuality(context,
                static_cast<CGInterpolationQuality>(quality));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineCap: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 cap = SlotU32(call, 1);
            if(!context || cap > kCGLineCapSquare) return 0;
            CGContextSetLineCap(context, static_cast<CGLineCap>(cap));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineJoin: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 join = SlotU32(call, 1);
            if(!context || join > kCGLineJoinBevel) return 0;
            CGContextSetLineJoin(context, static_cast<CGLineJoin>(join));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetLineWidth: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetLineWidth(context, SlotCGFloat(call, 1));
            return 1;
        }
        case LC32CoreGraphicsOpContextSetAllowsAntialiasing: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 allowsAntialiasing = SlotU32(call, 1);
            if(!context || allowsAntialiasing > 1) return 0;
            CGContextSetAllowsAntialiasing(context, allowsAntialiasing != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetAllowsFontSubpixelPositioning:
        case LC32CoreGraphicsOpContextSetAllowsFontSmoothing:
        case LC32CoreGraphicsOpContextSetAllowsFontSubpixelQuantization:
        case LC32CoreGraphicsOpContextSetShouldSmoothFonts:
        case LC32CoreGraphicsOpContextSetShouldSubpixelPositionFonts:
        case LC32CoreGraphicsOpContextSetShouldSubpixelQuantizeFonts: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 enabled = SlotU32(call, 1);
            if(!context || enabled > 1) return 0;
            switch(opcode) {
                case LC32CoreGraphicsOpContextSetAllowsFontSubpixelPositioning:
                    CGContextSetAllowsFontSubpixelPositioning(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetAllowsFontSmoothing:
                    CGContextSetAllowsFontSmoothing(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetAllowsFontSubpixelQuantization:
                    CGContextSetAllowsFontSubpixelQuantization(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetShouldSmoothFonts:
                    CGContextSetShouldSmoothFonts(context, enabled != 0); break;
                case LC32CoreGraphicsOpContextSetShouldSubpixelPositionFonts:
                    CGContextSetShouldSubpixelPositionFonts(context, enabled != 0); break;
                default: CGContextSetShouldSubpixelQuantizeFonts(context, enabled != 0); break;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetShouldAntialias: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 shouldAntialias = SlotU32(call, 1);
            if(!context || shouldAntialias > 1) return 0;
            CGContextSetShouldAntialias(context, shouldAntialias != 0);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetTextMatrix: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetTextMatrix(context, CGAffineTransformMake(
                SlotCGFloat(call, 1), SlotCGFloat(call, 2),
                SlotCGFloat(call, 3), SlotCGFloat(call, 4),
                SlotCGFloat(call, 5), SlotCGFloat(call, 6)));
            return 1;
        }
        case LC32CoreGraphicsOpImageCreateWithImageInRect: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            if(!image) return 0;
            CGImageRef result = CGImageCreateWithImageInRect(
                image, SlotRect(call, 1));
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageCreateWithMask: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGImageRef mask = SlotHostObject<CGImageRef>(call, 1);
            if(!image || !mask) return 0;
            CGImageRef result = CGImageCreateWithMask(image, mask);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageCreateCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            if(!image) return 0;
            CGImageRef result = CGImageCreateCopy(image);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpImageGetAlphaInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetAlphaInfo(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBitmapInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBitmapInfo(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBitsPerComponent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image
                ? static_cast<u32>(CGImageGetBitsPerComponent(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGColorSpaceRef space = image
                ? CGImageGetColorSpace(image) : nullptr;
            return space ? [(id)space guest_self] : 0;
        }
        case LC32CoreGraphicsOpImageGetDataProvider: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGDataProviderRef provider = image
                ? CGImageGetDataProvider(image) : nullptr;
            return provider ? [(id)provider guest_self] : 0;
        }
        case LC32CoreGraphicsOpPathAddArcToPoint:
        case LC32CoreGraphicsOpPathAddCurveToPoint:
        case LC32CoreGraphicsOpPathAddRect:
        case LC32CoreGraphicsOpPathAddEllipseInRect:
        case LC32CoreGraphicsOpPathAddQuadCurveToPoint: {
            const auto operation =
                static_cast<LC32CoreGraphicsOpcode>(opcode);
            const u32 expectedSlots =
                operation == LC32CoreGraphicsOpPathAddArcToPoint ? 13 :
                operation == LC32CoreGraphicsOpPathAddCurveToPoint ? 14 : 12;
            if(!RequireCoreGraphicsSlots(call, expectedSlots)) return 0;
            CGMutablePathRef path =
                SlotHostObject<CGMutablePathRef>(call, 0);
            if(!path) return 0;
            CGAffineTransform transformStorage;
            const CGAffineTransform *transform;
            if(!SlotOptionalTransform(call, 1, 2, transformStorage,
                    transform)) return 0;
            if(operation == LC32CoreGraphicsOpPathAddArcToPoint) {
                CGPathAddArcToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                    SlotCGFloat(call, 12));
            } else if(operation ==
                    LC32CoreGraphicsOpPathAddCurveToPoint) {
                CGPathAddCurveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                    SlotCGFloat(call, 12), SlotCGFloat(call, 13));
            } else if(operation == LC32CoreGraphicsOpPathAddQuadCurveToPoint) {
                CGPathAddQuadCurveToPoint(path, transform,
                    SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                    SlotCGFloat(call, 10), SlotCGFloat(call, 11));
            } else {
                if(operation == LC32CoreGraphicsOpPathAddEllipseInRect)
                    CGPathAddEllipseInRect(path, transform, SlotRect(call, 8));
                else
                    CGPathAddRect(path, transform, SlotRect(call, 8));
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextSetStrokeColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!context || !space) return 0;
            CGContextSetStrokeColorSpace(context, space);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!context || !guestComponents) return 0;

            const auto getStrokeColorSpace =
                GetContextStrokeColorSpaceFunction();
            if(!getStrokeColorSpace) {
                ReportMissingContextStrokeColorSpaceFunction();
                return 0;
            }

            CGColorSpaceRef space = getStrokeColorSpace(context);
            if(!space ||
               CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                return 0;
            }
            const size_t colorComponentCount =
                CGColorSpaceGetNumberOfComponents(space);
            if(!colorComponentCount ||
               colorComponentCount >= kMaximumColorComponents) {
                return 0;
            }

            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadGuestCGFloatArray(guestComponents,
                    colorComponentCount + 1, false,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetStrokeColor(context, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextStrokeLineSegments: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGPoint> points;
            if(!context || !ReadGuestPoints(SlotU32(call, 1),
                    SlotU32(call, 2), points)) {
                return 0;
            }
            CGContextStrokeLineSegments(
                context, points.data(), points.size());
            SyncBitmapBacking(context, FindBitmapBacking(context));
            return 1;
        }
        case LC32CoreGraphicsOpImageGetBitsPerPixel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBitsPerPixel(image)) : 0;
        }
        case LC32CoreGraphicsOpImageGetBytesPerRow: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            return image ? static_cast<u32>(CGImageGetBytesPerRow(image)) : 0;
        }
        case LC32CoreGraphicsOpPathCreateCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            if(!path) return 0;
            CGPathRef result = CGPathCreateCopy(path);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpColorGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGColorGetTypeID());
        }
        case LC32CoreGraphicsOpColorSpaceGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGColorSpaceGetTypeID());
        }
        case LC32CoreGraphicsOpContextGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGContextGetTypeID());
        }
        case LC32CoreGraphicsOpPathGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGPathGetTypeID());
        }
        case LC32CoreGraphicsOpImageGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGImageGetTypeID());
        }
        case LC32CoreGraphicsOpLayerGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGLayerGetTypeID());
        }
        case LC32CoreGraphicsOpFontGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGFontGetTypeID());
        }
        case LC32CoreGraphicsOpGradientGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGGradientGetTypeID());
        }
        case LC32CoreGraphicsOpDataProviderGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGDataProviderGetTypeID());
        }
        case LC32CoreGraphicsOpBitmapContextGetAlphaInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetAlphaInfo(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitmapInfo: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitmapInfo(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitsPerComponent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitsPerComponent(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetBitsPerPixel: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGBitmapContextGetBitsPerPixel(object));
        }
        case LC32CoreGraphicsOpContextGetInterpolationQuality: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGContextGetInterpolationQuality(object));
        }
        case LC32CoreGraphicsOpContextIsPathEmpty: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGContextIsPathEmpty(object));
        }
        case LC32CoreGraphicsOpPathIsEmpty: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGPathIsEmpty(object));
        }
        case LC32CoreGraphicsOpImageIsMask: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageIsMask(object));
        }
        case LC32CoreGraphicsOpImageGetShouldInterpolate: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageGetShouldInterpolate(object));
        }
        case LC32CoreGraphicsOpImageGetRenderingIntent: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGImageRef object = SlotHostObject<CGImageRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGImageGetRenderingIntent(object));
        }
        case LC32CoreGraphicsOpColorSpaceGetColorTableCount: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceGetColorTableCount(object));
        }
        case LC32CoreGraphicsOpColorSpaceSupportsOutput: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceSupportsOutput(object));
        }
        case LC32CoreGraphicsOpColorSpaceIsWideGamutRGB: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return static_cast<u32>(CGColorSpaceIsWideGamutRGB(object));
        }
        case LC32CoreGraphicsOpBitmapContextGetColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGColorSpaceRef result = CGBitmapContextGetColorSpace(object);
            return result ? [(id)result guest_self] : 0;
        }
        case LC32CoreGraphicsOpColorSpaceGetBaseColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            CGColorSpaceRef result = CGColorSpaceGetBaseColorSpace(object);
            return result ? [(id)result guest_self] : 0;
        }
        case LC32CoreGraphicsOpFontCopyFullName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyFullName(object));
        }
        case LC32CoreGraphicsOpFontCopyPostScriptName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyPostScriptName(object));
        }
        case LC32CoreGraphicsOpFontCopyTableTags: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyTableTags(object));
        }
        case LC32CoreGraphicsOpFontCopyVariationAxes: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyVariationAxes(object));
        }
        case LC32CoreGraphicsOpFontCopyVariations: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyVariations(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyName: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyName(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyICCData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyICCData(object));
        }
        case LC32CoreGraphicsOpColorSpaceCopyICCProfile: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef object = SlotHostObject<CGColorSpaceRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCopyICCData(object));
        }
        case LC32CoreGraphicsOpPathCreateMutableCopy: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGPathCreateMutableCopy(object));
        }
        case LC32CoreGraphicsOpContextCopyPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGContextCopyPath(object));
        }
        case LC32CoreGraphicsOpColorSpaceCreateWithICCProfile: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFDataRef object = SlotHostObject<CFDataRef>(call, 0);
            if(!object) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreateWithICCData(object));
        }
        case LC32CoreGraphicsOpColorSpaceCreateDeviceCMYK: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreateDeviceCMYK());
        }
        case LC32CoreGraphicsOpColorSpaceCreatePattern: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGColorSpaceRef base = SlotHostObject<CGColorSpaceRef>(call, 0);
            return LC32GuestObjectForOwnedHostObject(CGColorSpaceCreatePattern(base));
        }
        case LC32CoreGraphicsOpColorCreateCopyWithAlpha: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorRef color = SlotHostObject<CGColorRef>(call, 0);
            CGFloat alpha = SlotCGFloat(call, 1);
            if(!color) return 0;
            return LC32GuestObjectForOwnedHostObject(CGColorCreateCopyWithAlpha(color, alpha));
        }
        case LC32CoreGraphicsOpImageCreateCopyWithColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!image || !space) return 0;
            return LC32GuestObjectForOwnedHostObject(CGImageCreateCopyWithColorSpace(image, space));
        }
        case LC32CoreGraphicsOpFontCreateCopyWithVariations: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CFDictionaryRef variations = SlotHostObject<CFDictionaryRef>(call, 1);
            if(!font) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCreateCopyWithVariations(font, variations));
        }
        case LC32CoreGraphicsOpPathEqualToPath: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef first = SlotHostObject<CGPathRef>(call, 0);
            CGPathRef second = SlotHostObject<CGPathRef>(call, 1);
            if(!first || !second) return 0;
            return static_cast<u32>(CGPathEqualToPath(first, second));
        }
        case LC32CoreGraphicsOpFontCopyGlyphNameForGlyph: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CGGlyph glyph = static_cast<CGGlyph>(SlotU32(call, 1));
            if(!font) return 0;
            return LC32GuestObjectForOwnedHostObject(CGFontCopyGlyphNameForGlyph(font, glyph));
        }
        case LC32CoreGraphicsOpFontGetGlyphWithGlyphName: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef font = SlotHostObject<CGFontRef>(call, 0);
            CFStringRef name = SlotHostObject<CFStringRef>(call, 1);
            if(!font || !name) return 0;
            return static_cast<u32>(CGFontGetGlyphWithGlyphName(font, name));
        }
        case LC32CoreGraphicsOpContextEOClip: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextEOClip(context);
            return 1;
        }
        case LC32CoreGraphicsOpContextEOFillPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextEOFillPath(context);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextReplacePathWithStrokedPath: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextReplacePathWithStrokedPath(context);
            return 1;
        }
        case LC32CoreGraphicsOpContextSynchronize: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextSynchronize(context);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFlatness: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat value = SlotCGFloat(call, 1);
            if(!context) return 0;
            CGContextSetFlatness(context, value);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetMiterLimit: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat value = SlotCGFloat(call, 1);
            if(!context) return 0;
            CGContextSetMiterLimit(context, value);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetFillColorSpace: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 1);
            if(!context || !space) return 0;
            CGContextSetFillColorSpace(context, space);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetRenderingIntent: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGColorRenderingIntent intent = static_cast<CGColorRenderingIntent>(SlotU32(call, 1));
            if(!context) return 0;
            CGContextSetRenderingIntent(context, intent);
            return 1;
        }
        case LC32CoreGraphicsOpContextAddQuadCurveToPoint: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cpx = SlotCGFloat(call, 1);
            CGFloat cpy = SlotCGFloat(call, 2);
            CGFloat x = SlotCGFloat(call, 3);
            CGFloat y = SlotCGFloat(call, 4);
            if(!context) return 0;
            CGContextAddQuadCurveToPoint(context, cpx, cpy, x, y);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetCMYKFillColor: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cyan = SlotCGFloat(call, 1);
            CGFloat magenta = SlotCGFloat(call, 2);
            CGFloat yellow = SlotCGFloat(call, 3);
            CGFloat black = SlotCGFloat(call, 4);
            CGFloat alpha = SlotCGFloat(call, 5);
            if(!context) return 0;
            CGContextSetCMYKFillColor(context, cyan, magenta, yellow, black, alpha);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetCMYKStrokeColor: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGFloat cyan = SlotCGFloat(call, 1);
            CGFloat magenta = SlotCGFloat(call, 2);
            CGFloat yellow = SlotCGFloat(call, 3);
            CGFloat black = SlotCGFloat(call, 4);
            CGFloat alpha = SlotCGFloat(call, 5);
            if(!context) return 0;
            CGContextSetCMYKStrokeColor(context, cyan, magenta, yellow, black, alpha);
            return 1;
        }
        case LC32CoreGraphicsOpContextGetCTM: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetCTM(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetTextMatrix: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetTextMatrix(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetUserSpaceToDeviceSpaceTransform: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGAffineTransform result = CGContextGetUserSpaceToDeviceSpaceTransform(object);
            const CGFloat values[] = {result.a, result.b, result.c, result.d, result.tx, result.ty};
            return WriteGuestGeometry(SlotU32(call, 1), values, 6);
        }
        case LC32CoreGraphicsOpContextGetClipBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGContextGetClipBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextGetPathBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGContextGetPathBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpPathGetPathBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGPathGetPathBoundingBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpFontGetFontBBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGFontRef object = SlotHostObject<CGFontRef>(call, 0);
            if(!object) return 0;
            CGRect result = CGFontGetFontBBox(object);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextGetPathCurrentPoint: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint result = CGContextGetPathCurrentPoint(object);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpPathGetCurrentPoint: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef object = SlotHostObject<CGPathRef>(call, 0);
            if(!object) return 0;
            CGPoint result = CGPathGetCurrentPoint(object);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpLayerGetSize: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGLayerRef object = SlotHostObject<CGLayerRef>(call, 0);
            if(!object) return 0;
            CGSize result = CGLayerGetSize(object);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertPointToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint input = CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGPoint result = CGContextConvertPointToUserSpace(object, input);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertPointToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGPoint input = CGPointMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGPoint result = CGContextConvertPointToDeviceSpace(object, input);
            const CGFloat values[] = {result.x, result.y};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertSizeToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGSize input = CGSizeMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGSize result = CGContextConvertSizeToUserSpace(object, input);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertSizeToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGSize input = CGSizeMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3));
            CGSize result = CGContextConvertSizeToDeviceSpace(object, input);
            const CGFloat values[] = {result.width, result.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 2);
        }
        case LC32CoreGraphicsOpContextConvertRectToUserSpace: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect input = CGRectMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            CGRect result = CGContextConvertRectToUserSpace(object, input);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpContextConvertRectToDeviceSpace: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef object = SlotHostObject<CGContextRef>(call, 0);
            if(!object) return 0;
            CGRect input = CGRectMake(SlotCGFloat(call, 2), SlotCGFloat(call, 3), SlotCGFloat(call, 4), SlotCGFloat(call, 5));
            CGRect result = CGContextConvertRectToDeviceSpace(object, input);
            const CGFloat values[] = {result.origin.x, result.origin.y, result.size.width, result.size.height};
            return WriteGuestGeometry(SlotU32(call, 1), values, 4);
        }
        case LC32CoreGraphicsOpPathGetBoundingBox: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            return path && WriteGuestRect(
                SlotU32(call, 1), CGPathGetBoundingBox(path));
        }
        case LC32CoreGraphicsOpPathAddArc: {
            if(!RequireCoreGraphicsSlots(call, 14)) return 0;
            CGMutablePathRef path = SlotHostObject<CGMutablePathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            CGPathAddArc(path, transform,
                SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                SlotCGFloat(call, 12), SlotU32(call, 13) != 0);
            return 1;
        }
        case LC32CoreGraphicsOpPathAddRelativeArc: {
            if(!RequireCoreGraphicsSlots(call, 13)) return 0;
            CGMutablePathRef path = SlotHostObject<CGMutablePathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            CGPathAddRelativeArc(path, transform,
                SlotCGFloat(call, 8), SlotCGFloat(call, 9),
                SlotCGFloat(call, 10), SlotCGFloat(call, 11),
                SlotCGFloat(call, 12));
            return 1;
        }
        case LC32CoreGraphicsOpPathAddLines: {
            if(!RequireCoreGraphicsSlots(call, 10)) return 0;
            CGMutablePathRef path = SlotHostObject<CGMutablePathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            std::vector<CGPoint> points;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform) ||
               !ReadGuestPoints(SlotU32(call, 8), SlotU32(call, 9), points))
                return 0;
            CGPathAddLines(path, transform, points.data(), points.size());
            return 1;
        }
        case LC32CoreGraphicsOpPathAddRects: {
            if(!RequireCoreGraphicsSlots(call, 10)) return 0;
            CGMutablePathRef path = SlotHostObject<CGMutablePathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            std::vector<CGRect> rects;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform) ||
               !ReadGuestRects(SlotU32(call, 8), SlotU32(call, 9), rects))
                return 0;
            CGPathAddRects(path, transform, rects.data(), rects.size());
            return 1;
        }
        case LC32CoreGraphicsOpPathAddPath: {
            if(!RequireCoreGraphicsSlots(call, 9)) return 0;
            CGMutablePathRef path1 = SlotHostObject<CGMutablePathRef>(call, 0);
            CGPathRef path2 = SlotHostObject<CGPathRef>(call, 8);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path1 || !path2 ||
               !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            CGPathAddPath(path1, transform, path2);
            return 1;
        }
        case LC32CoreGraphicsOpPathAddRoundedRect: {
            if(!RequireCoreGraphicsSlots(call, 14)) return 0;
            CGMutablePathRef path = SlotHostObject<CGMutablePathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            CGPathAddRoundedRect(path, transform, SlotRect(call, 8),
                SlotCGFloat(call, 12), SlotCGFloat(call, 13));
            return 1;
        }
        case LC32CoreGraphicsOpPathCreateWithRect: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!SlotOptionalTransform(call, 4, 5, storage, transform)) return 0;
            CGPathRef path = CGPathCreateWithRect(SlotRect(call, 0), transform);
            return path ? LC32GuestObjectForOwnedHostObject(path) : 0;
        }
        case LC32CoreGraphicsOpPathCreateWithEllipseInRect: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!SlotOptionalTransform(call, 4, 5, storage, transform)) return 0;
            CGPathRef path = CGPathCreateWithEllipseInRect(
                SlotRect(call, 0), transform);
            return path ? LC32GuestObjectForOwnedHostObject(path) : 0;
        }
        case LC32CoreGraphicsOpPathCreateWithRoundedRect: {
            if(!RequireCoreGraphicsSlots(call, 13)) return 0;
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!SlotOptionalTransform(call, 6, 7, storage, transform)) return 0;
            CGPathRef path = CGPathCreateWithRoundedRect(SlotRect(call, 0),
                SlotCGFloat(call, 4), SlotCGFloat(call, 5), transform);
            return path ? LC32GuestObjectForOwnedHostObject(path) : 0;
        }
        case LC32CoreGraphicsOpPathCreateCopyByTransformingPath:
        case LC32CoreGraphicsOpPathCreateMutableCopyByTransformingPath: {
            if(!RequireCoreGraphicsSlots(call, 8)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            CGPathRef copy =
                (opcode == LC32CoreGraphicsOpPathCreateCopyByTransformingPath)
                ? CGPathCreateCopyByTransformingPath(path, transform)
                : CGPathCreateMutableCopyByTransformingPath(path, transform);
            return copy ? LC32GuestObjectForOwnedHostObject(copy) : 0;
        }
        case LC32CoreGraphicsOpContextSetLineDash: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            const CGFloat phase = SlotCGFloat(call, 1);
            const u32 guestLengths = SlotU32(call, 2);
            const size_t count = SlotU32(call, 3);
            if(!count || !guestLengths) {
                CGContextSetLineDash(context, phase, nullptr, 0);
                return 1;
            }
            if(count > 65536) return 0;
            const size_t byteCount = count * sizeof(float);
            if(static_cast<uint64_t>(guestLengths) + byteCount >
               static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<float> guestValues(count);
            if(Dynarmic_mem_1read(guestLengths, byteCount,
                    reinterpret_cast<char *>(guestValues.data())) != 0)
                return 0;
            std::vector<CGFloat> hostLengths(count);
            for(size_t i = 0; i < count; ++i)
                hostLengths[i] = static_cast<CGFloat>(guestValues[i]);
            CGContextSetLineDash(context, phase, hostLengths.data(), count);
            return 1;
        }
        case LC32CoreGraphicsOpContextFillRects: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGRect> rects;
            if(!context || !ReadGuestRects(SlotU32(call, 1),
                    SlotU32(call, 2), rects)) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextFillRects(context, rects.data(), rects.size());
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextStrokeRectWithWidth: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextStrokeRectWithWidth(context, SlotRect(call, 1),
                SlotCGFloat(call, 5));
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpContextClipToRects: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGRect> rects;
            if(!context || !ReadGuestRects(SlotU32(call, 1),
                    SlotU32(call, 2), rects)) return 0;
            CGContextClipToRects(context, rects.data(), rects.size());
            return 1;
        }
        case LC32CoreGraphicsOpContextAddRects: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            std::vector<CGRect> rects;
            if(!context || !ReadGuestRects(SlotU32(call, 1),
                    SlotU32(call, 2), rects)) return 0;
            CGContextAddRects(context, rects.data(), rects.size());
            return 1;
        }
        case LC32CoreGraphicsOpContextBeginTransparencyLayerWithRect: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef auxInfo = SlotHostObject<CFDictionaryRef>(call, 5);
            if(!context || (auxInfo &&
                CFGetTypeID(auxInfo) != CFDictionaryGetTypeID()))
                return 0;
            CGContextBeginTransparencyLayerWithRect(context,
                SlotRect(call, 1), auxInfo);
            return 1;
        }
        case LC32CoreGraphicsOpColorSpaceCreateIndexed: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorSpaceRef baseSpace = SlotHostObject<CGColorSpaceRef>(call, 0);
            const size_t lastIndex = SlotU32(call, 1);
            const u32 guestTable = SlotU32(call, 2);
            if(!baseSpace || lastIndex > 255 || !guestTable) return 0;
            const size_t components = CGColorSpaceGetNumberOfComponents(baseSpace);
            if(!components || components > 16) return 0;
            const size_t byteCount = (lastIndex + 1) * components;
            if(static_cast<uint64_t>(guestTable) + byteCount >
               static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<unsigned char> table(byteCount);
            if(Dynarmic_mem_1read(guestTable, byteCount,
                    reinterpret_cast<char *>(table.data())) != 0)
                return 0;
            CGColorSpaceRef space = CGColorSpaceCreateIndexed(
                baseSpace, lastIndex, table.data());
            return space ? LC32GuestObjectForOwnedHostObject(space) : 0;
        }
        case LC32CoreGraphicsOpDataConsumerCreateWithCFData: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFMutableDataRef data = SlotHostObject<CFMutableDataRef>(call, 0);
            if(!data || CFGetTypeID(data) != CFDataGetTypeID()) return 0;
            CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData(data);
            return consumer ? LC32GuestObjectForOwnedHostObject(consumer) : 0;
        }
        case LC32CoreGraphicsOpDataConsumerCreateWithURL: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
            if(!url || CFGetTypeID(url) != CFURLGetTypeID()) return 0;
            CGDataConsumerRef consumer = CGDataConsumerCreateWithURL(url);
            return consumer ? LC32GuestObjectForOwnedHostObject(consumer) : 0;
        }
        case LC32CoreGraphicsOpDataConsumerRetain:
        case LC32CoreGraphicsOpDataConsumerRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataConsumerRef consumer =
                SlotHostObject<CGDataConsumerRef>(call, 0);
            if(!consumer ||
               CFGetTypeID(consumer) != CGDataConsumerGetTypeID()) return 0;
            if(opcode == LC32CoreGraphicsOpDataConsumerRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGDataConsumerRetain(consumer));
            CGDataConsumerRelease(consumer);
            return 0;
        }
        case LC32CoreGraphicsOpPDFDocumentCreateWithURL: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
            if(!url || CFGetTypeID(url) != CFURLGetTypeID()) return 0;
            CGPDFDocumentRef document = CGPDFDocumentCreateWithURL(url);
            return document ? LC32GuestObjectForOwnedHostObject(document) : 0;
        }
        case LC32CoreGraphicsOpPDFDocumentCreateWithProvider: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGDataProviderRef provider =
                SlotHostObject<CGDataProviderRef>(call, 0);
            if(!provider ||
               CFGetTypeID(provider) != CGDataProviderGetTypeID()) return 0;
            CGPDFDocumentRef document =
                CGPDFDocumentCreateWithProvider(provider);
            return document ? LC32GuestObjectForOwnedHostObject(document) : 0;
        }
        case LC32CoreGraphicsOpPDFDocumentGetNumberOfPages: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            return static_cast<u32>(CGPDFDocumentGetNumberOfPages(document));
        }
        case LC32CoreGraphicsOpPDFDocumentGetPage: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            CGPDFPageRef page = CGPDFDocumentGetPage(
                document, static_cast<size_t>(SlotU32(call, 1)));
            return page ? [(id)page guest_self] : 0;
        }
        case LC32CoreGraphicsOpPDFDocumentRetain:
        case LC32CoreGraphicsOpPDFDocumentRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            if(opcode == LC32CoreGraphicsOpPDFDocumentRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGPDFDocumentRetain(document));
            CGPDFDocumentRelease(document);
            return 0;
        }
        case LC32CoreGraphicsOpPDFPageGetBoxRect: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 0);
            if(!page || CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            const CGRect rect = CGPDFPageGetBoxRect(
                page, static_cast<CGPDFBox>(SlotU32(call, 1)));
            return WriteGuestRect(SlotU32(call, 2), rect);
        }
        case LC32CoreGraphicsOpPDFPageGetDrawingTransform: {
            if(!RequireCoreGraphicsSlots(call, 9)) return 0;
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 0);
            if(!page || CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            const CGAffineTransform transform = CGPDFPageGetDrawingTransform(
                page, static_cast<CGPDFBox>(SlotU32(call, 1)),
                SlotRect(call, 2), static_cast<int>(SlotU32(call, 6)),
                SlotU32(call, 7) != 0);
            const CGFloat values[] = {
                transform.a, transform.b, transform.c,
                transform.d, transform.tx, transform.ty,
            };
            return WriteGuestGeometry(SlotU32(call, 8), values, 6);
        }
        case LC32CoreGraphicsOpContextDrawPDFPage: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 1);
            if(!context || !page ||
               CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawPDFPage(context, page);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpDataProviderCreateWithURL: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
            if(!url || CFGetTypeID(url) != CFURLGetTypeID()) return 0;
            CGDataProviderRef provider = CGDataProviderCreateWithURL(url);
            return provider ? LC32GuestObjectForOwnedHostObject(provider) : 0;
        }
        case LC32CoreGraphicsOpContextSelectFont: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestName = SlotU32(call, 1);
            const size_t length = SlotU32(call, 2);
            const CGFloat size = SlotCGFloat(call, 3);
            const uint32_t encoding = SlotU32(call, 4);
            if(!context || !guestName ||
               length > LC32CoreGraphicsMaximumFilenameBytes ||
               static_cast<uint64_t>(guestName) + length + 1 >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<char> name(length + 1);
            if(Dynarmic_mem_1read(guestName, name.size(), name.data()) != 0 ||
               name[length] != '\0' || memchr(name.data(), '\0', length) != nullptr) {
                return 0;
            }
            CFStringRef cfName = CFStringCreateWithCString(
                kCFAllocatorDefault, name.data(), kCFStringEncodingUTF8);
            if(!cfName) return 0;
            CGFontRef cgFont = CreateCGFontWithLegacyRemap(cfName);
            if(!cgFont) {
                CTFontRef ctFont = CTFontCreateWithName(
                    cfName, size > 0 ? size : 12.0, nullptr);
                if(ctFont) {
                    cgFont = CTFontCopyGraphicsFont(ctFont, nullptr);
                    CFRelease(ctFont);
                }
            }
            CFRelease(cfName);
            if(cgFont) {
                CGContextSetFont(context, cgFont);
                CGContextSetFontSize(context, size);
                CGFontRelease(cgFont);
            }
            {
                std::lock_guard<std::mutex> lock(selectedFontsMutex);
                auto &state = selectedFonts[context];
                state.fontName.assign(name.data(), length);
                state.fontSize = size;
                state.textEncoding = encoding;
            }
            return 1;
        }
        case LC32CoreGraphicsOpContextShowText: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            return ShowLegacyText(
                SlotHostObject<CGContextRef>(call, 0), false, 0, 0,
                SlotU32(call, 1), SlotU32(call, 2)) ? 1 : 0;
        }
        case LC32CoreGraphicsOpContextShowTextAtPoint: {
            if(!RequireCoreGraphicsSlots(call, 5)) return 0;
            return ShowLegacyText(
                SlotHostObject<CGContextRef>(call, 0), true,
                SlotCGFloat(call, 1), SlotCGFloat(call, 2),
                SlotU32(call, 3), SlotU32(call, 4)) ? 1 : 0;
        }
        case LC32CoreGraphicsOpContextShowGlyphsWithAdvances: {
            if(!RequireCoreGraphicsSlots(call, 4)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            const u32 guestGlyphs = SlotU32(call, 1);
            const u32 guestAdvances = SlotU32(call, 2);
            const size_t count = SlotU32(call, 3);
            if(!context || !guestGlyphs || !guestAdvances || !count ||
               count > kMaximumFontGlyphs ||
               static_cast<uint64_t>(guestGlyphs) + count * sizeof(CGGlyph) >
                   static_cast<uint64_t>(UINT32_MAX) + 1 ||
               static_cast<uint64_t>(guestAdvances) + count * 2 * sizeof(float) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<CGGlyph> glyphs(count);
            std::vector<float> rawAdvances(count * 2);
            if(Dynarmic_mem_1read(guestGlyphs, count * sizeof(CGGlyph),
                    reinterpret_cast<char *>(glyphs.data())) != 0 ||
               Dynarmic_mem_1read(guestAdvances, count * 2 * sizeof(float),
                    reinterpret_cast<char *>(rawAdvances.data())) != 0) {
                return 0;
            }
            std::vector<CGPoint> positions(count);
            CGFloat penX = 0, penY = 0;
            for(size_t i = 0; i < count; ++i) {
                positions[i] = CGPointMake(penX, penY);
                penX += static_cast<CGFloat>(rawAdvances[i * 2]);
                penY += static_cast<CGFloat>(rawAdvances[i * 2 + 1]);
            }
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextShowGlyphsAtPositions(
                context, glyphs.data(), positions.data(), count);
            const CGAffineTransform tm = CGContextGetTextMatrix(context);
            CGContextSetTextPosition(
                context,
                tm.tx + penX * tm.a + penY * tm.c,
                tm.ty + penX * tm.b + penY * tm.d);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpImageCreateWithMaskingColors: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGImageRef image = SlotHostObject<CGImageRef>(call, 0);
            const u32 guestComponents = SlotU32(call, 1);
            if(!image || !guestComponents) return 0;
            CGColorSpaceRef space = CGImageGetColorSpace(image);
            if(!space) return 0;
            const size_t componentCount = CGColorSpaceGetNumberOfComponents(space);
            if(!componentCount || componentCount > kMaximumColorComponents ||
               componentCount > SIZE_MAX / 2) return 0;
            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadGuestCGFloatArray(guestComponents, componentCount * 2,
                    false, components, componentPointer)) return 0;
            CGImageRef result = CGImageCreateWithMaskingColors(
                image, componentPointer);
            return result ? LC32GuestObjectForOwnedHostObject(result) : 0;
        }
        case LC32CoreGraphicsOpColorSpaceGetColorTable: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            const u32 guestTable = SlotU32(call, 1);
            if(!space || !guestTable ||
               CGColorSpaceGetModel(space) != kCGColorSpaceModelIndexed) return 0;
            CGColorSpaceRef base = CGColorSpaceGetBaseColorSpace(space);
            const size_t count = CGColorSpaceGetColorTableCount(space);
            const size_t components = base
                ? CGColorSpaceGetNumberOfComponents(base) : 0;
            if(!count || !components || count > 256 || components > 16) return 0;
            const size_t byteCount = count * components;
            if(static_cast<uint64_t>(guestTable) + byteCount >
               static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<uint8_t> table(byteCount, 0);
            CGColorSpaceGetColorTable(space, table.data());
            return Dynarmic_mem_1write(guestTable, byteCount,
                reinterpret_cast<char *>(table.data())) == 0;
        }
        case LC32CoreGraphicsOpContextDrawLayerInRect: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGLayerRef layer = SlotHostObject<CGLayerRef>(call, 5);
            if(!context || !layer) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawLayerInRect(context, SlotRect(call, 1), layer);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpPathCreateCopyByStrokingPath: {
            if(!RequireCoreGraphicsSlots(call, 12)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            const u32 lineCap = SlotU32(call, 9);
            const u32 lineJoin = SlotU32(call, 10);
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform) ||
               lineCap > kCGLineCapSquare || lineJoin > kCGLineJoinBevel) {
                return 0;
            }
            CGPathRef copy = CGPathCreateCopyByStrokingPath(
                path, transform, SlotCGFloat(call, 8),
                static_cast<CGLineCap>(lineCap),
                static_cast<CGLineJoin>(lineJoin),
                SlotCGFloat(call, 11));
            return copy ? LC32GuestObjectForOwnedHostObject(copy) : 0;
        }
        case LC32CoreGraphicsOpPathCreateCopyByDashingPath: {
            if(!RequireCoreGraphicsSlots(call, 11)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            CGAffineTransform storage;
            const CGAffineTransform *transform = nullptr;
            if(!path || !SlotOptionalTransform(call, 1, 2, storage, transform))
                return 0;
            const CGFloat phase = SlotCGFloat(call, 8);
            const u32 guestLengths = SlotU32(call, 9);
            const size_t count = SlotU32(call, 10);
            if(!count || !guestLengths) {
                CGPathRef copy = CGPathCreateCopyByDashingPath(
                    path, transform, phase, nullptr, 0);
                return copy ? LC32GuestObjectForOwnedHostObject(copy) : 0;
            }
            if(count > 65536 ||
               static_cast<uint64_t>(guestLengths) + count * sizeof(float) >
                   static_cast<uint64_t>(UINT32_MAX) + 1) return 0;
            std::vector<float> guestValues(count);
            if(Dynarmic_mem_1read(guestLengths, count * sizeof(float),
                    reinterpret_cast<char *>(guestValues.data())) != 0) return 0;
            std::vector<CGFloat> hostLengths(count);
            for(size_t i = 0; i < count; ++i)
                hostLengths[i] = static_cast<CGFloat>(guestValues[i]);
            CGPathRef copy = CGPathCreateCopyByDashingPath(
                path, transform, phase, hostLengths.data(), count);
            return copy ? LC32GuestObjectForOwnedHostObject(copy) : 0;
        }
        case LC32CoreGraphicsOpPathApply: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGPathRef path = SlotHostObject<CGPathRef>(call, 0);
            const u32 guestInfo = SlotU32(call, 1);
            const u32 guestFunction = SlotU32(call, 2);
            if(!path || !guestFunction || !Dynarmic_guest_thread_is_registered())
                return 0;
            const u32 guestScratch = AllocateGuestScratch(32);
            if(!guestScratch) return 0;
            PathApplierContext ctx = {guestInfo, guestFunction, guestScratch};
            CGPathApply(path, &ctx, PathApplierBridge);
            (void)guest_free(guestScratch);
            return 1;
        }
        case LC32CoreGraphicsOpShadingCreateAxial: {
            if(!RequireCoreGraphicsSlots(call, 8)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            CGFunctionRef function = SlotHostObject<CGFunctionRef>(call, 5);
            if(!space || !function ||
               CFGetTypeID(function) != CGFunctionGetTypeID()) return 0;
            CGShadingRef shading = CGShadingCreateAxial(
                space,
                CGPointMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                CGPointMake(SlotCGFloat(call, 3), SlotCGFloat(call, 4)),
                function, SlotU32(call, 6) != 0, SlotU32(call, 7) != 0);
            return shading ? LC32GuestObjectForOwnedHostObject(shading) : 0;
        }
        case LC32CoreGraphicsOpShadingCreateRadial: {
            if(!RequireCoreGraphicsSlots(call, 10)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            CGFunctionRef function = SlotHostObject<CGFunctionRef>(call, 7);
            if(!space || !function ||
               CFGetTypeID(function) != CGFunctionGetTypeID()) return 0;
            CGShadingRef shading = CGShadingCreateRadial(
                space,
                CGPointMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)),
                SlotCGFloat(call, 3),
                CGPointMake(SlotCGFloat(call, 4), SlotCGFloat(call, 5)),
                SlotCGFloat(call, 6),
                function, SlotU32(call, 8) != 0, SlotU32(call, 9) != 0);
            return shading ? LC32GuestObjectForOwnedHostObject(shading) : 0;
        }
        case LC32CoreGraphicsOpShadingRetain:
        case LC32CoreGraphicsOpShadingRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGShadingRef shading = SlotHostObject<CGShadingRef>(call, 0);
            if(!shading || CFGetTypeID(shading) != CGShadingGetTypeID())
                return 0;
            if(opcode == LC32CoreGraphicsOpShadingRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGShadingRetain(shading));
            CGShadingRelease(shading);
            return 0;
        }
        case LC32CoreGraphicsOpContextDrawShading: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGShadingRef shading = SlotHostObject<CGShadingRef>(call, 1);
            if(!context || !shading ||
               CFGetTypeID(shading) != CGShadingGetTypeID()) return 0;
            BitmapBacking *backing = FindBitmapBacking(context);
            SyncGuestToHostBitmapBacking(context, backing);
            CGContextDrawShading(context, shading);
            SyncBitmapBacking(context, backing);
            return 1;
        }
        case LC32CoreGraphicsOpFunctionCreate: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            const size_t domainDim = SlotU32(call, 1);
            const size_t rangeDim = SlotU32(call, 3);
            const u32 guestEvaluate = SlotU32(call, 5);
            if(!guestEvaluate || !domainDim || !rangeDim ||
               domainDim > kMaximumFunctionDimension ||
               rangeDim > kMaximumFunctionDimension) return 0;
            std::vector<CGFloat> domainValues;
            const CGFloat *domainPointer = nullptr;
            if(!ReadGuestCGFloatArray(SlotU32(call, 2), domainDim * 2, true,
                    domainValues, domainPointer)) return 0;
            std::vector<CGFloat> rangeValues;
            const CGFloat *rangePointer = nullptr;
            if(!ReadGuestCGFloatArray(SlotU32(call, 4), rangeDim * 2, true,
                    rangeValues, rangePointer)) return 0;
            auto backing = std::make_shared<FunctionBacking>();
            backing->guestInfo = SlotU32(call, 0);
            backing->guestEvaluate = guestEvaluate;
            backing->guestReleaseInfo = SlotU32(call, 6);
            backing->domainDimension = domainDim;
            backing->rangeDimension = rangeDim;
            auto *owner = new std::shared_ptr<FunctionBacking>(backing);
            CGFunctionCallbacks callbacks = {
                0, FunctionEvaluateBridge, FunctionReleaseInfoBridge,
            };
            CGFunctionRef function = CGFunctionCreate(
                owner, domainDim, domainPointer, rangeDim, rangePointer,
                &callbacks);
            if(!function &&
               !backing->releaseCalled.load(std::memory_order_acquire)) {
                delete owner;
            }
            return function ? LC32GuestObjectForOwnedHostObject(function) : 0;
        }
        case LC32CoreGraphicsOpFunctionRetain:
        case LC32CoreGraphicsOpFunctionRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGFunctionRef function = SlotHostObject<CGFunctionRef>(call, 0);
            if(!function || CFGetTypeID(function) != CGFunctionGetTypeID())
                return 0;
            if(opcode == LC32CoreGraphicsOpFunctionRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGFunctionRetain(function));
            CGFunctionRelease(function);
            return 0;
        }
        case LC32CoreGraphicsOpPatternCreate: {
            if(!RequireCoreGraphicsSlots(call, 16)) return 0;
            const u32 guestInfo = SlotU32(call, 0);
            const CGRect bounds = SlotRect(call, 1);
            const CGAffineTransform matrix = CGAffineTransformMake(
                SlotCGFloat(call, 5), SlotCGFloat(call, 6),
                SlotCGFloat(call, 7), SlotCGFloat(call, 8),
                SlotCGFloat(call, 9), SlotCGFloat(call, 10));
            const CGFloat xStep = SlotCGFloat(call, 11);
            const CGFloat yStep = SlotCGFloat(call, 12);
            const uint64_t packed = call.slots[13];
            const CGPatternTiling tiling =
                static_cast<CGPatternTiling>(static_cast<uint32_t>(packed));
            const bool isColored = ((packed >> 32) & 1u) != 0;
            const u32 guestDraw = SlotU32(call, 14);
            const u32 guestRelease = SlotU32(call, 15);
            auto backing = std::make_shared<PatternBacking>();
            backing->guestInfo = guestInfo;
            backing->guestDrawPattern = guestDraw;
            backing->guestReleaseInfo = guestRelease;
            auto *owner = new std::shared_ptr<PatternBacking>(backing);
            CGPatternCallbacks callbacks = {
                0,
                guestDraw ? PatternDrawBridge : nullptr,
                PatternReleaseInfoBridge,
            };
            CGPatternRef pattern = CGPatternCreate(
                owner, bounds, matrix, xStep, yStep, tiling, isColored,
                &callbacks);
            if(!pattern &&
               !backing->releaseCalled.load(std::memory_order_acquire)) {
                delete owner;
            }
            return pattern ? LC32GuestObjectForOwnedHostObject(pattern) : 0;
        }
        case LC32CoreGraphicsOpPatternRetain:
        case LC32CoreGraphicsOpPatternRelease: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPatternRef pattern = SlotHostObject<CGPatternRef>(call, 0);
            if(!pattern || CFGetTypeID(pattern) != CGPatternGetTypeID())
                return 0;
            if(opcode == LC32CoreGraphicsOpPatternRetain)
                return LC32GuestObjectForOwnedHostObject(
                    CGPatternRetain(pattern));
            CGPatternRelease(pattern);
            return 0;
        }
        case LC32CoreGraphicsOpPatternGetTypeID: {
            if(!RequireCoreGraphicsSlots(call, 0)) return 0;
            return static_cast<u32>(CGPatternGetTypeID());
        }
        case LC32CoreGraphicsOpColorCreateWithPattern: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGColorSpaceRef space = SlotHostObject<CGColorSpaceRef>(call, 0);
            CGPatternRef pattern = SlotHostObject<CGPatternRef>(call, 1);
            if(!space || !pattern ||
               CFGetTypeID(space) != CGColorSpaceGetTypeID() ||
               CFGetTypeID(pattern) != CGPatternGetTypeID()) {
                return 0;
            }
            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(!ReadPatternComponents(space, SlotU32(call, 2),
                    components, componentPointer)) {
                return 0;
            }
            CGColorRef color = CGColorCreateWithPattern(
                space, pattern, componentPointer);
            return color ? LC32GuestObjectForOwnedHostObject(color) : 0;
        }
        case LC32CoreGraphicsOpContextSetFillPattern: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGPatternRef pattern = SlotHostObject<CGPatternRef>(call, 1);
            if(!context || !pattern ||
               CFGetTypeID(pattern) != CGPatternGetTypeID()) {
                return 0;
            }
            const auto getFillColorSpace = GetContextFillColorSpaceFunction();
            CGColorSpaceRef space =
                getFillColorSpace ? getFillColorSpace(context) : nullptr;
            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(space && CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                if(!ReadPatternComponents(space, SlotU32(call, 2),
                        components, componentPointer)) {
                    return 0;
                }
            } else if(!ReadGuestCGFloatArray(SlotU32(call, 2), 1, true,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetFillPattern(context, pattern, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetStrokePattern: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CGPatternRef pattern = SlotHostObject<CGPatternRef>(call, 1);
            if(!context || !pattern ||
               CFGetTypeID(pattern) != CGPatternGetTypeID()) {
                return 0;
            }
            const auto getStrokeColorSpace =
                GetContextStrokeColorSpaceFunction();
            CGColorSpaceRef space =
                getStrokeColorSpace ? getStrokeColorSpace(context) : nullptr;
            std::vector<CGFloat> components;
            const CGFloat *componentPointer = nullptr;
            if(space && CGColorSpaceGetModel(space) == kCGColorSpaceModelPattern) {
                if(!ReadPatternComponents(space, SlotU32(call, 2),
                        components, componentPointer)) {
                    return 0;
                }
            } else if(!ReadGuestCGFloatArray(SlotU32(call, 2), 1, true,
                    components, componentPointer)) {
                return 0;
            }
            CGContextSetStrokePattern(context, pattern, componentPointer);
            return 1;
        }
        case LC32CoreGraphicsOpContextSetPatternPhase: {
            if(!RequireCoreGraphicsSlots(call, 3)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGContextSetPatternPhase(context,
                CGSizeMake(SlotCGFloat(call, 1), SlotCGFloat(call, 2)));
            return 1;
        }
        case LC32CoreGraphicsOpPDFContextCreate: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CGDataConsumerRef consumer =
                SlotHostObject<CGDataConsumerRef>(call, 0);
            if(!consumer ||
               CFGetTypeID(consumer) != CGDataConsumerGetTypeID()) {
                return 0;
            }
            CGRect mediaBox = CGRectZero;
            const CGRect *mediaBoxPtr = nullptr;
            if(SlotU32(call, 1) != 0) {
                mediaBox = SlotRect(call, 2);
                mediaBoxPtr = &mediaBox;
            }
            CFDictionaryRef auxiliaryInfo =
                SlotHostObject<CFDictionaryRef>(call, 6);
            if(auxiliaryInfo &&
               CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID()) {
                return 0;
            }
            CGContextRef context = CGPDFContextCreate(
                consumer, mediaBoxPtr, auxiliaryInfo);
            return context ? LC32GuestObjectForOwnedHostObject(context) : 0;
        }
        case LC32CoreGraphicsOpPDFContextCreateWithURL: {
            if(!RequireCoreGraphicsSlots(call, 7)) return 0;
            CFURLRef url = SlotHostObject<CFURLRef>(call, 0);
            if(!url || CFGetTypeID(url) != CFURLGetTypeID()) return 0;
            CGRect mediaBox = CGRectZero;
            const CGRect *mediaBoxPtr = nullptr;
            if(SlotU32(call, 1) != 0) {
                mediaBox = SlotRect(call, 2);
                mediaBoxPtr = &mediaBox;
            }
            CFDictionaryRef auxiliaryInfo =
                SlotHostObject<CFDictionaryRef>(call, 6);
            if(auxiliaryInfo &&
               CFGetTypeID(auxiliaryInfo) != CFDictionaryGetTypeID()) {
                return 0;
            }
            CGContextRef context = CGPDFContextCreateWithURL(
                url, mediaBoxPtr, auxiliaryInfo);
            return context ? LC32GuestObjectForOwnedHostObject(context) : 0;
        }
        case LC32CoreGraphicsOpPDFContextBeginPDFPage: {
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFDictionaryRef pageInfo =
                SlotHostObject<CFDictionaryRef>(call, 1);
            if(!context) return 0;
            if(pageInfo &&
               CFGetTypeID(pageInfo) != CFDictionaryGetTypeID()) {
                return 0;
            }
            CFDictionaryRef translated = TranslatePDFPageInfoRects(pageInfo);
            CGPDFContextBeginPDFPage(context,
                translated ? translated : pageInfo);
            if(translated) CFRelease(translated);
            return 1;
        }
        case LC32CoreGraphicsOpPDFContextEndPDFPage: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGPDFContextEndPDFPage(context);
            return 1;
        }
        case LC32CoreGraphicsOpPDFContextClose: {
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            if(!context) return 0;
            CGPDFContextClose(context);
            return 1;
        }
        case LC32CoreGraphicsOpPDFContextSetURLForRect: {
            if(!RequireCoreGraphicsSlots(call, 6)) return 0;
            CGContextRef context = SlotHostObject<CGContextRef>(call, 0);
            CFURLRef url = SlotHostObject<CFURLRef>(call, 1);
            if(!context || !url || CFGetTypeID(url) != CFURLGetTypeID())
                return 0;
            CGPDFContextSetURLForRect(context, url, SlotRect(call, 2));
            return 1;
        }
    }
    return 0;
}

/* Private PDF extension dispatcher (avoids modifying LC32CoreGraphicsBridge.h). */
u32 LC32_CoreGraphics_PDF_Dispatch(u32 op, u32 guestCall, u32) {
    LC32CoreGraphicsCall call;
    if(!ReadCoreGraphicsCall(guestCall, call)) return 0;
    switch(op) {
        case 1: { // CGPDFPageGetRotationAngle
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 0);
            if(!page || CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            return static_cast<u32>(CGPDFPageGetRotationAngle(page));
        }
        case 2: { // CGPDFDocumentIsEncrypted
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            return CGPDFDocumentIsEncrypted(document) ? 1u : 0u;
        }
        case 3: { // CGPDFDocumentIsUnlocked
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            return CGPDFDocumentIsUnlocked(document) ? 1u : 0u;
        }
        case 4: { // CGPDFDocumentUnlockWithPassword
            if(!RequireCoreGraphicsSlots(call, 2)) return 0;
            CGPDFDocumentRef document =
                SlotHostObject<CGPDFDocumentRef>(call, 0);
            const u32 guestPassword = SlotU32(call, 1);
            if(!document ||
               CFGetTypeID(document) != CGPDFDocumentGetTypeID()) return 0;
            if(!guestPassword) {
                return CGPDFDocumentUnlockWithPassword(document, "") ? 1u : 0u;
            }
            char buffer[1024] = {};
            size_t len = 0;
            while(len + 1 < sizeof(buffer)) {
                char c = 0;
                if(Dynarmic_mem_1read(guestPassword + len, 1, &c) != 0)
                    return 0;
                buffer[len++] = c;
                if(c == '\0') break;
            }
            buffer[sizeof(buffer) - 1] = '\0';
            return CGPDFDocumentUnlockWithPassword(document, buffer) ? 1u : 0u;
        }
        case 5: { // CGPDFPageRetain
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 0);
            if(!page || CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            return LC32GuestObjectForOwnedHostObject(CGPDFPageRetain(page));
        }
        case 6: { // CGPDFPageRelease
            if(!RequireCoreGraphicsSlots(call, 1)) return 0;
            CGPDFPageRef page = SlotHostObject<CGPDFPageRef>(call, 0);
            if(!page || CFGetTypeID(page) != CGPDFPageGetTypeID()) return 0;
            CGPDFPageRelease(page);
            return 0;
        }
        default:
            return 0;
    }
}

__END_DECLS
