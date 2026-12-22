#import <CoreText/CoreText.h>
#import <Foundation/Foundation+LC32.h>
#import <LC32/LC32.h>
#import "LC32CoreTextBridge.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t LC32CoreTextDispatcherOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32CoreTextDispatcherAddress;

static void LC32CoreTextResolveDispatcher(void) {
    LC32CoreTextDispatcherAddress = LC32Dlsym("LC32_CoreText_Dispatch", YES);
}

static uint32_t LC32CoreTextDispatch(LC32CoreTextOpcode opcode,
                                     const uint64_t *slots,
                                     uint32_t slotCount) {
    if(slotCount > LC32CoreTextMaxSlots) return 0;
    pthread_once(&LC32CoreTextDispatcherOnce, LC32CoreTextResolveDispatcher);
    if(!LC32CoreTextDispatcherAddress) return 0;

    LC32CoreTextCall call = {
        .version = LC32CoreTextABIVersion,
        .slotCount = slotCount,
    };
    if(slotCount) memcpy(call.slots, slots, slotCount * sizeof(*slots));
    return LC32InvokeHostCRet32(LC32CoreTextDispatcherAddress,
        (uint32_t)opcode, (uint32_t)(uintptr_t)&call);
}

static uint64_t LC32CoreTextHostObject(const void *object) {
    return object ? [(id)object host_self] : 0;
}

static uint64_t LC32CoreTextFloat(CGFloat value) {
    union {
        float value;
        uint32_t bits;
    } converted = {.value = (float)value};
    return converted.bits;
}

static uint64_t LC32CoreTextDouble(double value) {
    uint64_t bits;
    memcpy(&bits, &value, sizeof(bits));
    return bits;
}

static CGFloat LC32CoreTextResultFloat(uint32_t bits) {
    float value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static double LC32CoreTextResultDouble(
        const LC32CoreTextTypographicBounds32 *response) {
    const uint64_t bits = (uint64_t)response->valueLow |
        ((uint64_t)response->valueHigh << 32);
    double value;
    memcpy(&value, &bits, sizeof(value));
    return value;
}

static CGRect LC32CoreTextResultRect(const LC32CoreTextRect32 *rect) {
    return CGRectMake(LC32CoreTextResultFloat(rect->x),
        LC32CoreTextResultFloat(rect->y), LC32CoreTextResultFloat(rect->width),
        LC32CoreTextResultFloat(rect->height));
}

static CGAffineTransform LC32CoreTextResultTransform(
        const LC32CoreTextTransform32 *transform) {
    return CGAffineTransformMake(
        LC32CoreTextResultFloat(transform->a),
        LC32CoreTextResultFloat(transform->b),
        LC32CoreTextResultFloat(transform->c),
        LC32CoreTextResultFloat(transform->d),
        LC32CoreTextResultFloat(transform->tx),
        LC32CoreTextResultFloat(transform->ty));
}

#define LC32_CT_CALL0(opcode) \
    LC32CoreTextDispatch((opcode), NULL, 0)
#define LC32_CT_CALL(opcode, ...) \
    LC32CoreTextDispatch((opcode), (const uint64_t[]){__VA_ARGS__}, \
        (uint32_t)(sizeof((const uint64_t[]){__VA_ARGS__}) / sizeof(uint64_t)))
#define LC32_CT_U32(value) ((uint64_t)(uint32_t)(value))
#define LC32_CT_INDEX(value) ((uint64_t)(uint32_t)(int32_t)(value))
#define LC32_CT_F32(value) LC32CoreTextFloat((CGFloat)(value))
#define LC32_CT_HOST(value) LC32CoreTextHostObject((const void *)(value))

CTFontRef CTFontCreateWithName(CFStringRef name, CGFloat size,
                               const CGAffineTransform *matrix) {
    if(!name) return NULL;
    return (CTFontRef)LC32_CT_CALL(LC32CoreTextOpFontCreateWithName,
        LC32_CT_HOST(name), LC32_CT_F32(size), LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0);
}

CTFontDescriptorRef CTFontDescriptorCreateWithAttributes(
        CFDictionaryRef attributes) {
    return attributes ? (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateWithAttributes,
        LC32_CT_HOST(attributes)) : NULL;
}

CTFontRef CTFontCreateWithFontDescriptor(CTFontDescriptorRef descriptor,
                                         CGFloat size,
                                         const CGAffineTransform *matrix) {
    if(!descriptor) return NULL;
    return (CTFontRef)LC32_CT_CALL(
        LC32CoreTextOpFontCreateWithFontDescriptor,
        LC32_CT_HOST(descriptor), LC32_CT_F32(size),
        LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0);
}

CTFontRef CTFontCreateUIFontForLanguage(CTFontUIFontType uiType,
                                        CGFloat size,
                                        CFStringRef language) {
    return (CTFontRef)LC32_CT_CALL(
        LC32CoreTextOpFontCreateUIFontForLanguage,
        LC32_CT_U32(uiType), LC32_CT_F32(size), LC32_CT_HOST(language));
}

CTFontRef CTFontCreateWithGraphicsFont(CGFontRef font, CGFloat size,
                                       const CGAffineTransform *matrix,
                                       CTFontDescriptorRef attributes) {
    if(!font) return NULL;
    return (CTFontRef)LC32_CT_CALL(LC32CoreTextOpFontCreateWithGraphicsFont,
        LC32_CT_HOST(font), LC32_CT_F32(size), LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0,
        LC32_CT_HOST(attributes));
}

CGFontRef CTFontCopyGraphicsFont(CTFontRef font, CTFontDescriptorRef *attributes) {
    if(attributes) *attributes = NULL;
    if(!font) return NULL;
    uint64_t hostAttributes = 0;
    CGFontRef result = (CGFontRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyGraphicsFont, LC32_CT_HOST(font),
        LC32_CT_U32(attributes ? (uintptr_t)&hostAttributes : 0));
    if(attributes)
        *attributes = (CTFontDescriptorRef)LC32HostToGuestOwnedObject(hostAttributes);
    return result;
}

CFStringRef CTFontCopyFamilyName(CTFontRef font) {
    return font ? (CFStringRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyFamilyName, LC32_CT_HOST(font)) : NULL;
}

CTFontDescriptorRef CTFontCopyFontDescriptor(CTFontRef font) {
    return font ? (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyFontDescriptor, LC32_CT_HOST(font)) : NULL;
}

CTFontRef CTFontCreateCopyWithAttributes(CTFontRef font, CGFloat size,
        const CGAffineTransform *matrix, CTFontDescriptorRef attributes) {
    if(!font) return NULL;
    return (CTFontRef)LC32_CT_CALL(LC32CoreTextOpFontCreateCopyWithAttributes,
        LC32_CT_HOST(font), LC32_CT_F32(size), LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0, LC32_CT_HOST(attributes));
}

void CTFontDrawGlyphs(CTFontRef font, const CGGlyph *glyphs,
        const CGPoint *positions, size_t count, CGContextRef context) {
    if(!font || !context || (count && (!glyphs || !positions))) return;
    LC32_CT_CALL(LC32CoreTextOpFontDrawGlyphs, LC32_CT_HOST(font),
        LC32_CT_U32((uintptr_t)glyphs), LC32_CT_U32((uintptr_t)positions),
        LC32_CT_U32(count), LC32_CT_HOST(context));
}

double CTLineGetPenOffsetForFlush(CTLineRef line, CGFloat flush, double width) {
    double result = 0;
    if(line) LC32_CT_CALL(LC32CoreTextOpLineGetPenOffsetForFlush,
        LC32_CT_HOST(line), LC32_CT_F32(flush), LC32CoreTextDouble(width),
        LC32_CT_U32((uintptr_t)&result));
    return result;
}

CFIndex CTTypesetterSuggestLineBreak(CTTypesetterRef typesetter,
                                    CFIndex startIndex, double width) {
    return typesetter ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpTypesetterSuggestLineBreak, LC32_CT_HOST(typesetter),
        LC32_CT_INDEX(startIndex), LC32CoreTextDouble(width)) : 0;
}

#define LC32_CT_RUN_ARRAY(name, type, opcode) \
    void name(CTRunRef run, CFRange range, type *buffer) { \
        if(run && buffer && range.location >= 0 && range.length >= 0) \
            LC32_CT_CALL(opcode, LC32_CT_HOST(run), \
                LC32_CT_INDEX(range.location), LC32_CT_INDEX(range.length), \
                LC32_CT_U32((uintptr_t)buffer)); \
    }
LC32_CT_RUN_ARRAY(CTRunGetGlyphs, CGGlyph, LC32CoreTextOpRunGetGlyphs)
LC32_CT_RUN_ARRAY(CTRunGetPositions, CGPoint, LC32CoreTextOpRunGetPositions)
LC32_CT_RUN_ARRAY(CTRunGetAdvances, CGSize, LC32CoreTextOpRunGetAdvances)
LC32_CT_RUN_ARRAY(CTRunGetStringIndices, CFIndex, LC32CoreTextOpRunGetStringIndices)
#undef LC32_CT_RUN_ARRAY

#define LC32_CT_FONT_METRIC(name, opcode) \
    CGFloat name(CTFontRef font) { \
        return font ? LC32CoreTextResultFloat(LC32_CT_CALL( \
            opcode, LC32_CT_HOST(font))) : 0; \
    }
LC32_CT_FONT_METRIC(CTFontGetAscent, LC32CoreTextOpFontGetAscent)
LC32_CT_FONT_METRIC(CTFontGetDescent, LC32CoreTextOpFontGetDescent)
LC32_CT_FONT_METRIC(CTFontGetLeading, LC32CoreTextOpFontGetLeading)
LC32_CT_FONT_METRIC(CTFontGetSize, LC32CoreTextOpFontGetSize)
LC32_CT_FONT_METRIC(CTFontGetSlantAngle, LC32CoreTextOpFontGetSlantAngle)
LC32_CT_FONT_METRIC(CTFontGetUnderlineThickness, LC32CoreTextOpFontGetUnderlineThickness)
LC32_CT_FONT_METRIC(CTFontGetCapHeight, LC32CoreTextOpFontGetCapHeight)
LC32_CT_FONT_METRIC(CTFontGetXHeight, LC32CoreTextOpFontGetXHeight)
LC32_CT_FONT_METRIC(CTFontGetUnderlinePosition, LC32CoreTextOpFontGetUnderlinePosition)
#undef LC32_CT_FONT_METRIC

CTFontSymbolicTraits CTFontGetSymbolicTraits(CTFontRef font) {
    return font ? (CTFontSymbolicTraits)LC32_CT_CALL(
        LC32CoreTextOpFontGetSymbolicTraits, LC32_CT_HOST(font)) : 0;
}

CFIndex CTFontGetGlyphCount(CTFontRef font) {
    return font ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpFontGetGlyphCount, LC32_CT_HOST(font)) : 0;
}

bool CTFontGetGlyphsForCharacters(CTFontRef font, const UniChar *characters,
                                  CGGlyph *glyphs, CFIndex count) {
    if(!font || !characters || !glyphs || count < 0) return false;
    return LC32_CT_CALL(LC32CoreTextOpFontGetGlyphsForCharacters,
        LC32_CT_HOST(font), LC32_CT_U32((uintptr_t)characters),
        LC32_CT_U32((uintptr_t)glyphs), LC32_CT_INDEX(count)) != 0;
}

double CTFontGetAdvancesForGlyphs(CTFontRef font, CTFontOrientation orientation,
                                  const CGGlyph *glyphs, CGSize *advances,
                                  CFIndex count) {
    if(!font || !glyphs || count < 0) return 0;
    uint64_t resultBits = 0;
    LC32_CT_CALL(LC32CoreTextOpFontGetAdvancesForGlyphs,
        LC32_CT_HOST(font), LC32_CT_U32(orientation),
        LC32_CT_U32((uintptr_t)glyphs), LC32_CT_U32((uintptr_t)advances),
        LC32_CT_INDEX(count), LC32_CT_U32((uintptr_t)&resultBits));
    double result;
    memcpy(&result, &resultBits, sizeof(result));
    return result;
}

CGRect CTFontGetBoundingRectsForGlyphs(CTFontRef font, CTFontOrientation orientation,
                                       const CGGlyph *glyphs, CGRect *rects,
                                       CFIndex count) {
    LC32CoreTextRect32 result = {};
    if(font && glyphs && count >= 0)
        LC32_CT_CALL(LC32CoreTextOpFontGetBoundingRectsForGlyphs,
            LC32_CT_HOST(font), LC32_CT_U32(orientation),
            LC32_CT_U32((uintptr_t)glyphs), LC32_CT_U32((uintptr_t)rects),
            LC32_CT_INDEX(count), LC32_CT_U32((uintptr_t)&result));
    return LC32CoreTextResultRect(&result);
}

CTTypesetterRef CTTypesetterCreateWithAttributedString(CFAttributedStringRef string) {
    return string ? (CTTypesetterRef)LC32_CT_CALL(
        LC32CoreTextOpTypesetterCreateWithAttributedString, LC32_CT_HOST(string)) : NULL;
}

CTLineRef CTTypesetterCreateLine(CTTypesetterRef typesetter, CFRange range) {
    return typesetter ? (CTLineRef)LC32_CT_CALL(LC32CoreTextOpTypesetterCreateLine,
        LC32_CT_HOST(typesetter), LC32_CT_INDEX(range.location),
        LC32_CT_INDEX(range.length)) : NULL;
}

void CTFrameDraw(CTFrameRef frame, CGContextRef context) {
    if(!frame || !context) return;
    (void)LC32_CT_CALL(LC32CoreTextOpFrameDraw,
        LC32_CT_HOST(frame), LC32_CT_HOST(context));
}

void CTFrameGetLineOrigins(CTFrameRef frame, CFRange range,
                           CGPoint origins[]) {
    if(!frame || !origins) return;
    (void)LC32_CT_CALL(LC32CoreTextOpFrameGetLineOrigins,
        LC32_CT_HOST(frame), LC32_CT_INDEX(range.location),
        LC32_CT_INDEX(range.length), LC32_CT_U32((uintptr_t)origins));
}

CFArrayRef CTFrameGetLines(CTFrameRef frame) {
    return frame ? (CFArrayRef)LC32_CT_CALL(
        LC32CoreTextOpFrameGetLines, LC32_CT_HOST(frame)) : NULL;
}

CGPathRef CTFrameGetPath(CTFrameRef frame) {
    return frame ? (CGPathRef)LC32_CT_CALL(
        LC32CoreTextOpFrameGetPath, LC32_CT_HOST(frame)) : NULL;
}

CTFrameRef CTFramesetterCreateFrame(CTFramesetterRef framesetter,
                                    CFRange stringRange, CGPathRef path,
                                    CFDictionaryRef frameAttributes) {
    if(!framesetter || !path) return NULL;
    return (CTFrameRef)LC32_CT_CALL(LC32CoreTextOpFramesetterCreateFrame,
        LC32_CT_HOST(framesetter), LC32_CT_INDEX(stringRange.location),
        LC32_CT_INDEX(stringRange.length), LC32_CT_HOST(path),
        LC32_CT_HOST(frameAttributes));
}

CTFramesetterRef CTFramesetterCreateWithAttributedString(
        CFAttributedStringRef string) {
    return string ? (CTFramesetterRef)LC32_CT_CALL(
        LC32CoreTextOpFramesetterCreateWithAttributedString,
        LC32_CT_HOST(string)) : NULL;
}

CGSize CTFramesetterSuggestFrameSizeWithConstraints(
        CTFramesetterRef framesetter, CFRange stringRange,
        CFDictionaryRef frameAttributes, CGSize constraints,
        CFRange *fitRange) {
    if(!framesetter) return CGSizeMake(0, 0);
    LC32CoreTextPair32 size = {};
    LC32CoreTextPair32 fit = {};
    const uint32_t ok = LC32_CT_CALL(
        LC32CoreTextOpFramesetterSuggestFrameSizeWithConstraints,
        LC32_CT_HOST(framesetter), LC32_CT_INDEX(stringRange.location),
        LC32_CT_INDEX(stringRange.length), LC32_CT_HOST(frameAttributes),
        LC32_CT_F32(constraints.width), LC32_CT_F32(constraints.height),
        LC32_CT_U32((uintptr_t)&size), LC32_CT_U32(fitRange != NULL),
        LC32_CT_U32((uintptr_t)&fit));
    if(!ok) return CGSizeMake(0, 0);
    if(fitRange) {
        fitRange->location = (CFIndex)(int32_t)fit.first;
        fitRange->length = (CFIndex)(int32_t)fit.second;
    }
    return CGSizeMake(LC32CoreTextResultFloat(size.first),
        LC32CoreTextResultFloat(size.second));
}

CTLineRef CTLineCreateTruncatedLine(CTLineRef line, double width,
                                    CTLineTruncationType truncationType,
                                    CTLineRef truncationToken) {
    if(!line) return NULL;
    return (CTLineRef)LC32_CT_CALL(LC32CoreTextOpLineCreateTruncatedLine,
        LC32_CT_HOST(line), LC32CoreTextDouble(width),
        LC32_CT_U32(truncationType), LC32_CT_HOST(truncationToken));
}

CTLineRef CTLineCreateWithAttributedString(CFAttributedStringRef string) {
    return string ? (CTLineRef)LC32_CT_CALL(
        LC32CoreTextOpLineCreateWithAttributedString,
        LC32_CT_HOST(string)) : NULL;
}

void CTLineDraw(CTLineRef line, CGContextRef context) {
    if(!line || !context) return;
    (void)LC32_CT_CALL(LC32CoreTextOpLineDraw,
        LC32_CT_HOST(line), LC32_CT_HOST(context));
}

CFArrayRef CTLineGetGlyphRuns(CTLineRef line) {
    return line ? (CFArrayRef)LC32_CT_CALL(
        LC32CoreTextOpLineGetGlyphRuns, LC32_CT_HOST(line)) : NULL;
}

CFIndex CTLineGetGlyphCount(CTLineRef line) {
    return line ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpLineGetGlyphCount, LC32_CT_HOST(line)) : 0;
}

CGRect CTLineGetImageBounds(CTLineRef line, CGContextRef context) {
    LC32CoreTextRect32 bounds = {};
    if(line)
        LC32_CT_CALL(LC32CoreTextOpLineGetImageBounds, LC32_CT_HOST(line),
            LC32_CT_HOST(context), LC32_CT_U32((uintptr_t)&bounds));
    return LC32CoreTextResultRect(&bounds);
}

CGFloat CTLineGetOffsetForStringIndex(CTLineRef line, CFIndex charIndex,
                                      CGFloat *secondaryOffset) {
    if(!line) return 0;
    uint32_t secondaryBits = 0;
    const uint32_t result = LC32_CT_CALL(
        LC32CoreTextOpLineGetOffsetForStringIndex, LC32_CT_HOST(line),
        LC32_CT_INDEX(charIndex), LC32_CT_U32(secondaryOffset != NULL),
        LC32_CT_U32((uintptr_t)&secondaryBits));
    if(secondaryOffset)
        *secondaryOffset = LC32CoreTextResultFloat(secondaryBits);
    return LC32CoreTextResultFloat(result);
}

CFIndex CTLineGetStringIndexForPosition(CTLineRef line, CGPoint position) {
    if(!line) return kCFNotFound;
    return (CFIndex)(int32_t)LC32_CT_CALL(
        LC32CoreTextOpLineGetStringIndexForPosition, LC32_CT_HOST(line),
        LC32_CT_F32(position.x), LC32_CT_F32(position.y));
}

CFRange CTLineGetStringRange(CTLineRef line) {
    LC32CoreTextPair32 range = {};
    if(!line || !LC32_CT_CALL(LC32CoreTextOpLineGetStringRange,
            LC32_CT_HOST(line), LC32_CT_U32((uintptr_t)&range))) {
        return CFRangeMake(0, 0);
    }
    return CFRangeMake((CFIndex)(int32_t)range.first,
        (CFIndex)(int32_t)range.second);
}

double CTLineGetTypographicBounds(CTLineRef line, CGFloat *ascent,
                                  CGFloat *descent, CGFloat *leading) {
    LC32CoreTextTypographicBounds32 response = {};
    if(!line || !LC32_CT_CALL(LC32CoreTextOpLineGetTypographicBounds,
            LC32_CT_HOST(line), LC32_CT_U32((uintptr_t)&response))) return 0;
    if(ascent) *ascent = LC32CoreTextResultFloat(response.ascent);
    if(descent) *descent = LC32CoreTextResultFloat(response.descent);
    if(leading) *leading = LC32CoreTextResultFloat(response.leading);
    return LC32CoreTextResultDouble(&response);
}

static BOOL LC32CoreTextSerializeParagraphSetting(
        const CTParagraphStyleSetting *source,
        LC32CoreTextParagraphSetting *destination) {
    if(!source || !destination || !source->value) return NO;
    destination->specifier = source->spec;

    switch(source->spec) {
        case kCTParagraphStyleSpecifierAlignment:
        case kCTParagraphStyleSpecifierLineBreakMode:
        case kCTParagraphStyleSpecifierBaseWritingDirection: {
            if(source->valueSize != sizeof(uint8_t)) return NO;
            uint8_t value;
            memcpy(&value, source->value, sizeof(value));
            destination->kind = LC32CoreTextParagraphValueByte;
            destination->value = value;
            return YES;
        }
        case kCTParagraphStyleSpecifierFirstLineHeadIndent:
        case kCTParagraphStyleSpecifierHeadIndent:
        case kCTParagraphStyleSpecifierTailIndent:
        case kCTParagraphStyleSpecifierDefaultTabInterval:
        case kCTParagraphStyleSpecifierLineHeightMultiple:
        case kCTParagraphStyleSpecifierMaximumLineHeight:
        case kCTParagraphStyleSpecifierMinimumLineHeight:
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        case kCTParagraphStyleSpecifierLineSpacing:
#pragma clang diagnostic pop
        case kCTParagraphStyleSpecifierParagraphSpacing:
        case kCTParagraphStyleSpecifierParagraphSpacingBefore:
        case kCTParagraphStyleSpecifierMaximumLineSpacing:
        case kCTParagraphStyleSpecifierMinimumLineSpacing:
        case kCTParagraphStyleSpecifierLineSpacingAdjustment: {
            if(source->valueSize != sizeof(CGFloat)) return NO;
            CGFloat value;
            memcpy(&value, source->value, sizeof(value));
            destination->kind = LC32CoreTextParagraphValueFloat;
            destination->value = LC32CoreTextFloat(value);
            return YES;
        }
        case kCTParagraphStyleSpecifierTabStops: {
            if(source->valueSize != sizeof(CFArrayRef)) return NO;
            CFArrayRef value;
            memcpy(&value, source->value, sizeof(value));
            destination->kind = LC32CoreTextParagraphValueObject;
            destination->value = LC32_CT_HOST(value);
            return YES;
        }
        case kCTParagraphStyleSpecifierLineBoundsOptions: {
            if(source->valueSize != sizeof(CTLineBoundsOptions)) return NO;
            CTLineBoundsOptions value;
            memcpy(&value, source->value, sizeof(value));
            destination->kind = LC32CoreTextParagraphValueUInt32;
            destination->value = (uint32_t)value;
            return YES;
        }
        default:
            return NO;
    }
}

CTParagraphStyleRef CTParagraphStyleCreate(
        const CTParagraphStyleSetting *settings, size_t settingCount) {
    if(settingCount > LC32CoreTextMaximumParagraphSettings ||
       (settingCount && !settings)) return NULL;

    LC32CoreTextParagraphSetting *serialized = NULL;
    if(settingCount) {
        serialized = calloc(settingCount, sizeof(*serialized));
        if(!serialized) return NULL;
        for(size_t index = 0; index < settingCount; index++) {
            if(!LC32CoreTextSerializeParagraphSetting(
                    &settings[index], &serialized[index])) {
                free(serialized);
                return NULL;
            }
        }
    }

    CTParagraphStyleRef result = (CTParagraphStyleRef)LC32_CT_CALL(
        LC32CoreTextOpParagraphStyleCreate,
        LC32_CT_U32((uintptr_t)serialized), LC32_CT_U32(settingCount));
    free(serialized);
    return result;
}

CFDictionaryRef CTRunGetAttributes(CTRunRef run) {
    return run ? (CFDictionaryRef)LC32_CT_CALL(
        LC32CoreTextOpRunGetAttributes, LC32_CT_HOST(run)) : NULL;
}

const CGPoint *CTRunGetPositionsPtr(CTRunRef run) {
    if(!run) return NULL;
    const uint32_t count = LC32_CT_CALL(LC32CoreTextOpRunCopyPositions,
        LC32_CT_HOST(run), 0, 0);
    if(!count || count > LC32CoreTextMaximumGlyphs) return NULL;

    // A run is immutable. Reserve separate, stable regions for both pointer
    // accessors so asking for glyphs never overwrites the returned positions.
    CGPoint *positions = LC32GetAssociatedGuestBuffer(
        (id)run, count * (uint32_t)(sizeof(CGPoint) + sizeof(CGGlyph)));
    if(!positions) return NULL;
    return LC32_CT_CALL(LC32CoreTextOpRunCopyPositions,
        LC32_CT_HOST(run), LC32_CT_U32((uintptr_t)positions),
        LC32_CT_U32(count)) ? positions : NULL;
}

CFIndex CTRunGetGlyphCount(CTRunRef run) {
    return run ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpRunGetGlyphCount, LC32_CT_HOST(run)) : 0;
}

const CGGlyph *CTRunGetGlyphsPtr(CTRunRef run) {
    const CFIndex count = CTRunGetGlyphCount(run);
    if(count <= 0 || count > LC32CoreTextMaximumGlyphs) return NULL;
    char *storage = LC32GetAssociatedGuestBuffer((id)run,
        (uint32_t)count * (uint32_t)(sizeof(CGPoint) + sizeof(CGGlyph)));
    if(!storage) return NULL;
    CGGlyph *glyphs = (CGGlyph *)(storage + count * sizeof(CGPoint));
    return LC32_CT_CALL(LC32CoreTextOpRunCopyGlyphs,
        LC32_CT_HOST(run), LC32_CT_U32((uintptr_t)glyphs),
        LC32_CT_INDEX(count)) ? glyphs : NULL;
}

CTRunStatus CTRunGetStatus(CTRunRef run) {
    return run ? (CTRunStatus)LC32_CT_CALL(
        LC32CoreTextOpRunGetStatus, LC32_CT_HOST(run))
        : kCTRunStatusNoStatus;
}

CFRange CTRunGetStringRange(CTRunRef run) {
    LC32CoreTextPair32 range = {};
    if(!run || !LC32_CT_CALL(LC32CoreTextOpRunGetStringRange,
            LC32_CT_HOST(run), LC32_CT_U32((uintptr_t)&range))) {
        return CFRangeMake(0, 0);
    }
    return CFRangeMake((CFIndex)(int32_t)range.first,
        (CFIndex)(int32_t)range.second);
}

double CTRunGetTypographicBounds(CTRunRef run, CFRange range,
                                 CGFloat *ascent, CGFloat *descent,
                                 CGFloat *leading) {
    LC32CoreTextTypographicBounds32 response = {};
    if(!run || !LC32_CT_CALL(LC32CoreTextOpRunGetTypographicBounds,
            LC32_CT_HOST(run), LC32_CT_INDEX(range.location),
            LC32_CT_INDEX(range.length),
            LC32_CT_U32((uintptr_t)&response))) return 0;
    if(ascent) *ascent = LC32CoreTextResultFloat(response.ascent);
    if(descent) *descent = LC32CoreTextResultFloat(response.descent);
    if(leading) *leading = LC32CoreTextResultFloat(response.leading);
    return LC32CoreTextResultDouble(&response);
}

bool CTFontManagerRegisterGraphicsFont(CGFontRef font, CFErrorRef *error) {
    if(error) *error = NULL;
    if(!font) return false;
    uint64_t hostError = 0;
    const bool ok = LC32_CT_CALL(LC32CoreTextOpFontManagerRegisterGraphicsFont,
        LC32_CT_HOST(font),
        LC32_CT_U32(error ? (uintptr_t)&hostError : 0)) != 0;
    if(error && hostError)
        *error = (CFErrorRef)LC32HostToGuestOwnedObject(hostError);
    return ok;
}

bool CTFontManagerUnregisterGraphicsFont(CGFontRef font, CFErrorRef *error) {
    if(error) *error = NULL;
    if(!font) return false;
    uint64_t hostError = 0;
    const bool ok = LC32_CT_CALL(LC32CoreTextOpFontManagerUnregisterGraphicsFont,
        LC32_CT_HOST(font),
        LC32_CT_U32(error ? (uintptr_t)&hostError : 0)) != 0;
    if(error && hostError)
        *error = (CFErrorRef)LC32HostToGuestOwnedObject(hostError);
    return ok;
}

#pragma mark Wave 7: custom font registration & creation/fallback

bool CTFontManagerRegisterFontsForURL(CFURLRef fontURL,
                                      CTFontManagerScope scope,
                                      CFErrorRef *error) {
    if(error) *error = NULL;
    if(!fontURL) return false;
    uint64_t hostError = 0;
    const bool ok = LC32_CT_CALL(LC32CoreTextOpFontManagerRegisterFontsForURL,
        LC32_CT_HOST(fontURL), LC32_CT_U32(scope),
        LC32_CT_U32(error ? (uintptr_t)&hostError : 0)) != 0;
    if(error && hostError)
        *error = (CFErrorRef)LC32HostToGuestOwnedObject(hostError);
    return ok;
}

bool CTFontManagerUnregisterFontsForURL(CFURLRef fontURL,
                                        CTFontManagerScope scope,
                                        CFErrorRef *error) {
    if(error) *error = NULL;
    if(!fontURL) return false;
    uint64_t hostError = 0;
    const bool ok = LC32_CT_CALL(LC32CoreTextOpFontManagerUnregisterFontsForURL,
        LC32_CT_HOST(fontURL), LC32_CT_U32(scope),
        LC32_CT_U32(error ? (uintptr_t)&hostError : 0)) != 0;
    if(error && hostError)
        *error = (CFErrorRef)LC32HostToGuestOwnedObject(hostError);
    return ok;
}

bool CTFontManagerRegisterFontsForURLs(CFArrayRef fontURLs,
                                       CTFontManagerScope scope,
                                       CFArrayRef *errors) {
    if(errors) *errors = NULL;
    if(!fontURLs) return false;
    uint64_t hostErrors = 0;
    const bool ok = LC32_CT_CALL(LC32CoreTextOpFontManagerRegisterFontsForURLs,
        LC32_CT_HOST(fontURLs), LC32_CT_U32(scope),
        LC32_CT_U32(errors ? (uintptr_t)&hostErrors : 0)) != 0;
    if(errors && hostErrors)
        *errors = (CFArrayRef)LC32HostToGuestOwnedObject(hostErrors);
    return ok;
}

CFArrayRef CTFontManagerCreateFontDescriptorsFromURL(CFURLRef fileURL) {
    return fileURL ? (CFArrayRef)LC32_CT_CALL(
        LC32CoreTextOpFontManagerCreateFontDescriptorsFromURL,
        LC32_CT_HOST(fileURL)) : NULL;
}

CTFontRef CTFontCreateForString(CTFontRef currentFont, CFStringRef string,
                                CFRange range) {
    if(!currentFont || !string) return NULL;
    return (CTFontRef)LC32_CT_CALL(LC32CoreTextOpFontCreateForString,
        LC32_CT_HOST(currentFont), LC32_CT_HOST(string),
        LC32_CT_INDEX(range.location), LC32_CT_INDEX(range.length));
}

CTFontRef CTFontCreateCopyWithSymbolicTraits(
        CTFontRef font, CGFloat size, const CGAffineTransform *matrix,
        CTFontSymbolicTraits symTraitValue,
        CTFontSymbolicTraits symTraitMask) {
    if(!font) return NULL;
    return (CTFontRef)LC32_CT_CALL(
        LC32CoreTextOpFontCreateCopyWithSymbolicTraits,
        LC32_CT_HOST(font), LC32_CT_F32(size), LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0,
        LC32_CT_U32(symTraitValue), LC32_CT_U32(symTraitMask));
}

CGPathRef CTFontCreatePathForGlyph(CTFontRef font, CGGlyph glyph,
                                   const CGAffineTransform *matrix) {
    if(!font) return NULL;
    return (CGPathRef)LC32_CT_CALL(LC32CoreTextOpFontCreatePathForGlyph,
        LC32_CT_HOST(font), LC32_CT_U32(glyph), LC32_CT_U32(matrix != NULL),
        matrix ? LC32_CT_F32(matrix->a) : 0,
        matrix ? LC32_CT_F32(matrix->b) : 0,
        matrix ? LC32_CT_F32(matrix->c) : 0,
        matrix ? LC32_CT_F32(matrix->d) : 0,
        matrix ? LC32_CT_F32(matrix->tx) : 0,
        matrix ? LC32_CT_F32(matrix->ty) : 0);
}

void CTRunDraw(CTRunRef run, CGContextRef context, CFRange range) {
    if(!run || !context) return;
    (void)LC32_CT_CALL(LC32CoreTextOpRunDraw, LC32_CT_HOST(run),
        LC32_CT_HOST(context), LC32_CT_INDEX(range.location),
        LC32_CT_INDEX(range.length));
}

#pragma mark Wave 7: font names, metrics, tables & glyph lookup

CFStringRef CTFontCopyPostScriptName(CTFontRef font) {
    return font ? (CFStringRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyPostScriptName, LC32_CT_HOST(font)) : NULL;
}

CFStringRef CTFontCopyFullName(CTFontRef font) {
    return font ? (CFStringRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyFullName, LC32_CT_HOST(font)) : NULL;
}

CFStringRef CTFontCopyDisplayName(CTFontRef font) {
    return font ? (CFStringRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyDisplayName, LC32_CT_HOST(font)) : NULL;
}

CFStringRef CTFontCopyName(CTFontRef font, CFStringRef nameKey) {
    if(!font || !nameKey) return NULL;
    return (CFStringRef)LC32_CT_CALL(LC32CoreTextOpFontCopyName,
        LC32_CT_HOST(font), LC32_CT_HOST(nameKey));
}

CFStringRef CTFontCopyLocalizedName(CTFontRef font, CFStringRef nameKey,
                                    CFStringRef *actualLanguage) {
    if(actualLanguage) *actualLanguage = NULL;
    if(!font || !nameKey) return NULL;
    uint64_t hostLanguage = 0;
    CFStringRef result = (CFStringRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyLocalizedName, LC32_CT_HOST(font),
        LC32_CT_HOST(nameKey),
        LC32_CT_U32(actualLanguage ? (uintptr_t)&hostLanguage : 0));
    if(actualLanguage && hostLanguage)
        *actualLanguage = (CFStringRef)LC32HostToGuestOwnedObject(hostLanguage);
    return result;
}

CFTypeRef CTFontCopyAttribute(CTFontRef font, CFStringRef attribute) {
    if(!font || !attribute) return NULL;
    return (CFTypeRef)LC32_CT_CALL(LC32CoreTextOpFontCopyAttribute,
        LC32_CT_HOST(font), LC32_CT_HOST(attribute));
}

CFDictionaryRef CTFontCopyTraits(CTFontRef font) {
    return font ? (CFDictionaryRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyTraits, LC32_CT_HOST(font)) : NULL;
}

CFCharacterSetRef CTFontCopyCharacterSet(CTFontRef font) {
    return font ? (CFCharacterSetRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyCharacterSet, LC32_CT_HOST(font)) : NULL;
}

CFDataRef CTFontCopyTable(CTFontRef font, CTFontTableTag table,
                          CTFontTableOptions options) {
    if(!font) return NULL;
    return (CFDataRef)LC32_CT_CALL(LC32CoreTextOpFontCopyTable,
        LC32_CT_HOST(font), LC32_CT_U32(table), LC32_CT_U32(options));
}

CFArrayRef CTFontCopyAvailableTables(CTFontRef font,
                                     CTFontTableOptions options) {
    if(!font) return NULL;
    return (CFArrayRef)LC32_CT_CALL(LC32CoreTextOpFontCopyAvailableTables,
        LC32_CT_HOST(font), LC32_CT_U32(options));
}

CFArrayRef CTFontCopyDefaultCascadeListForLanguages(
        CTFontRef font, CFArrayRef languagePrefList) {
    if(!font) return NULL;
    return (CFArrayRef)LC32_CT_CALL(
        LC32CoreTextOpFontCopyDefaultCascadeListForLanguages,
        LC32_CT_HOST(font), LC32_CT_HOST(languagePrefList));
}

unsigned CTFontGetUnitsPerEm(CTFontRef font) {
    return font ? LC32_CT_CALL(
        LC32CoreTextOpFontGetUnitsPerEm, LC32_CT_HOST(font)) : 0;
}

CGRect CTFontGetBoundingBox(CTFontRef font) {
    LC32CoreTextRect32 rect = {};
    if(!font || !LC32_CT_CALL(LC32CoreTextOpFontGetBoundingBox,
            LC32_CT_HOST(font), LC32_CT_U32((uintptr_t)&rect))) {
        return CGRectNull;
    }
    return LC32CoreTextResultRect(&rect);
}

CGGlyph CTFontGetGlyphWithName(CTFontRef font, CFStringRef glyphName) {
    if(!font || !glyphName) return 0;
    return (CGGlyph)LC32_CT_CALL(LC32CoreTextOpFontGetGlyphWithName,
        LC32_CT_HOST(font), LC32_CT_HOST(glyphName));
}

CGAffineTransform CTFontGetMatrix(CTFontRef font) {
    LC32CoreTextTransform32 transform = {};
    if(!font || !LC32_CT_CALL(LC32CoreTextOpFontGetMatrix,
            LC32_CT_HOST(font), LC32_CT_U32((uintptr_t)&transform))) {
        return CGAffineTransformIdentity;
    }
    return LC32CoreTextResultTransform(&transform);
}

#pragma mark Wave 7: descriptors, frames, lines, typesetters, runs, styles, tabs & delegates

CTFontDescriptorRef CTFontDescriptorCreateWithNameAndSize(
        CFStringRef name, CGFloat size) {
    if(!name) return NULL;
    return (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateWithNameAndSize,
        LC32_CT_HOST(name), LC32_CT_F32(size));
}

CTFontDescriptorRef CTFontDescriptorCreateCopyWithAttributes(
        CTFontDescriptorRef original, CFDictionaryRef attributes) {
    if(!original || !attributes) return NULL;
    return (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateCopyWithAttributes,
        LC32_CT_HOST(original), LC32_CT_HOST(attributes));
}

CTFontDescriptorRef CTFontDescriptorCreateCopyWithSymbolicTraits(
        CTFontDescriptorRef original, CTFontSymbolicTraits symTraitValue,
        CTFontSymbolicTraits symTraitMask) {
    if(!original) return NULL;
    return (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateCopyWithSymbolicTraits,
        LC32_CT_HOST(original), LC32_CT_U32(symTraitValue),
        LC32_CT_U32(symTraitMask));
}

CFDictionaryRef CTFontDescriptorCopyAttributes(
        CTFontDescriptorRef descriptor) {
    return descriptor ? (CFDictionaryRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCopyAttributes,
        LC32_CT_HOST(descriptor)) : NULL;
}

CFTypeRef CTFontDescriptorCopyAttribute(CTFontDescriptorRef descriptor,
                                        CFStringRef attribute) {
    if(!descriptor || !attribute) return NULL;
    return (CFTypeRef)LC32_CT_CALL(LC32CoreTextOpFontDescriptorCopyAttribute,
        LC32_CT_HOST(descriptor), LC32_CT_HOST(attribute));
}

CFArrayRef CTFontDescriptorCreateMatchingFontDescriptors(
        CTFontDescriptorRef descriptor, CFSetRef mandatoryAttributes) {
    if(!descriptor) return NULL;
    return (CFArrayRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateMatchingFontDescriptors,
        LC32_CT_HOST(descriptor), LC32_CT_HOST(mandatoryAttributes));
}

CTFontDescriptorRef CTFontDescriptorCreateMatchingFontDescriptor(
        CTFontDescriptorRef descriptor, CFSetRef mandatoryAttributes) {
    if(!descriptor) return NULL;
    return (CTFontDescriptorRef)LC32_CT_CALL(
        LC32CoreTextOpFontDescriptorCreateMatchingFontDescriptor,
        LC32_CT_HOST(descriptor), LC32_CT_HOST(mandatoryAttributes));
}

CFRange CTFrameGetVisibleStringRange(CTFrameRef frame) {
    LC32CoreTextPair32 range = {};
    if(!frame || !LC32_CT_CALL(LC32CoreTextOpFrameGetVisibleStringRange,
            LC32_CT_HOST(frame), LC32_CT_U32((uintptr_t)&range))) {
        return CFRangeMake(0, 0);
    }
    return CFRangeMake((CFIndex)(int32_t)range.first,
        (CFIndex)(int32_t)range.second);
}

CFRange CTFrameGetStringRange(CTFrameRef frame) {
    LC32CoreTextPair32 range = {};
    if(!frame || !LC32_CT_CALL(LC32CoreTextOpFrameGetStringRange,
            LC32_CT_HOST(frame), LC32_CT_U32((uintptr_t)&range))) {
        return CFRangeMake(0, 0);
    }
    return CFRangeMake((CFIndex)(int32_t)range.first,
        (CFIndex)(int32_t)range.second);
}

CFDictionaryRef CTFrameGetFrameAttributes(CTFrameRef frame) {
    return frame ? (CFDictionaryRef)LC32_CT_CALL(
        LC32CoreTextOpFrameGetFrameAttributes, LC32_CT_HOST(frame)) : NULL;
}

CTLineRef CTLineCreateJustifiedLine(CTLineRef line,
                                    CGFloat justificationFactor,
                                    double justificationWidth) {
    if(!line) return NULL;
    return (CTLineRef)LC32_CT_CALL(LC32CoreTextOpLineCreateJustifiedLine,
        LC32_CT_HOST(line), LC32_CT_F32(justificationFactor),
        LC32CoreTextDouble(justificationWidth));
}

double CTLineGetTrailingWhitespaceWidth(CTLineRef line) {
    double result = 0;
    if(line) LC32_CT_CALL(LC32CoreTextOpLineGetTrailingWhitespaceWidth,
        LC32_CT_HOST(line), LC32_CT_U32((uintptr_t)&result));
    return result;
}

CTTypesetterRef CTTypesetterCreateWithAttributedStringAndOptions(
        CFAttributedStringRef string, CFDictionaryRef options) {
    if(!string) return NULL;
    return (CTTypesetterRef)LC32_CT_CALL(
        LC32CoreTextOpTypesetterCreateWithAttributedStringAndOptions,
        LC32_CT_HOST(string), LC32_CT_HOST(options));
}

CTLineRef CTTypesetterCreateLineWithOffset(CTTypesetterRef typesetter,
                                           CFRange stringRange,
                                           double offset) {
    if(!typesetter) return NULL;
    return (CTLineRef)LC32_CT_CALL(LC32CoreTextOpTypesetterCreateLineWithOffset,
        LC32_CT_HOST(typesetter), LC32_CT_INDEX(stringRange.location),
        LC32_CT_INDEX(stringRange.length), LC32CoreTextDouble(offset));
}

CFIndex CTTypesetterSuggestLineBreakWithOffset(CTTypesetterRef typesetter,
                                               CFIndex startIndex,
                                               double width, double offset) {
    return typesetter ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpTypesetterSuggestLineBreakWithOffset,
        LC32_CT_HOST(typesetter), LC32_CT_INDEX(startIndex),
        LC32CoreTextDouble(width), LC32CoreTextDouble(offset)) : 0;
}

CFIndex CTTypesetterSuggestClusterBreak(CTTypesetterRef typesetter,
                                        CFIndex startIndex, double width) {
    return typesetter ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpTypesetterSuggestClusterBreak,
        LC32_CT_HOST(typesetter), LC32_CT_INDEX(startIndex),
        LC32CoreTextDouble(width)) : 0;
}

CFIndex CTTypesetterSuggestClusterBreakWithOffset(CTTypesetterRef typesetter,
                                                  CFIndex startIndex,
                                                  double width,
                                                  double offset) {
    return typesetter ? (CFIndex)LC32_CT_CALL(
        LC32CoreTextOpTypesetterSuggestClusterBreakWithOffset,
        LC32_CT_HOST(typesetter), LC32_CT_INDEX(startIndex),
        LC32CoreTextDouble(width), LC32CoreTextDouble(offset)) : 0;
}

CGRect CTRunGetImageBounds(CTRunRef run, CGContextRef context, CFRange range) {
    LC32CoreTextRect32 bounds = {};
    if(run) LC32_CT_CALL(LC32CoreTextOpRunGetImageBounds, LC32_CT_HOST(run),
        LC32_CT_HOST(context), LC32_CT_INDEX(range.location),
        LC32_CT_INDEX(range.length), LC32_CT_U32((uintptr_t)&bounds));
    return LC32CoreTextResultRect(&bounds);
}

CGAffineTransform CTRunGetTextMatrix(CTRunRef run) {
    LC32CoreTextTransform32 transform = {};
    if(!run || !LC32_CT_CALL(LC32CoreTextOpRunGetTextMatrix,
            LC32_CT_HOST(run), LC32_CT_U32((uintptr_t)&transform))) {
        return CGAffineTransformIdentity;
    }
    return LC32CoreTextResultTransform(&transform);
}

bool CTParagraphStyleGetValueForSpecifier(CTParagraphStyleRef paragraphStyle,
                                          CTParagraphStyleSpecifier spec,
                                          size_t valueBufferSize,
                                          void *valueBuffer) {
    if(!paragraphStyle || !valueBuffer || !valueBufferSize) return false;
    return LC32_CT_CALL(LC32CoreTextOpParagraphStyleGetValueForSpecifier,
        LC32_CT_HOST(paragraphStyle), LC32_CT_U32(spec),
        LC32_CT_U32(valueBufferSize), LC32_CT_U32((uintptr_t)valueBuffer)) != 0;
}

CTParagraphStyleRef CTParagraphStyleCreateCopy(
        CTParagraphStyleRef paragraphStyle) {
    return paragraphStyle ? (CTParagraphStyleRef)LC32_CT_CALL(
        LC32CoreTextOpParagraphStyleCreateCopy,
        LC32_CT_HOST(paragraphStyle)) : NULL;
}

CTTextTabRef CTTextTabCreate(CTTextAlignment alignment, double location,
                             CFDictionaryRef options) {
    return (CTTextTabRef)LC32_CT_CALL(LC32CoreTextOpTextTabCreate,
        LC32_CT_U32(alignment), LC32CoreTextDouble(location),
        LC32_CT_HOST(options));
}

CTTextAlignment CTTextTabGetAlignment(CTTextTabRef tab) {
    return tab ? (CTTextAlignment)LC32_CT_CALL(
        LC32CoreTextOpTextTabGetAlignment, LC32_CT_HOST(tab))
        : kCTTextAlignmentNatural;
}

double CTTextTabGetLocation(CTTextTabRef tab) {
    double result = 0;
    if(tab) LC32_CT_CALL(LC32CoreTextOpTextTabGetLocation,
        LC32_CT_HOST(tab), LC32_CT_U32((uintptr_t)&result));
    return result;
}

CTRunDelegateRef CTRunDelegateCreate(const CTRunDelegateCallbacks *callbacks,
                                     void *refCon) {
    if(!callbacks || callbacks->version != kCTRunDelegateVersion1)
        return NULL;
    return (CTRunDelegateRef)LC32_CT_CALL(LC32CoreTextOpRunDelegateCreate,
        LC32_CT_U32((uintptr_t)callbacks->dealloc),
        LC32_CT_U32((uintptr_t)callbacks->getAscent),
        LC32_CT_U32((uintptr_t)callbacks->getDescent),
        LC32_CT_U32((uintptr_t)callbacks->getWidth),
        LC32_CT_U32((uintptr_t)refCon));
}

void *CTRunDelegateGetRefCon(CTRunDelegateRef runDelegate) {
    if(!runDelegate) return NULL;
    return (void *)(uintptr_t)LC32_CT_CALL(LC32CoreTextOpRunDelegateGetRefCon,
        LC32_CT_HOST(runDelegate));
}

#pragma mark Wave 7: CF TypeIDs

CFTypeID CTRunDelegateGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpRunDelegateGetTypeID);
}

CFTypeID CTFontGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpFontGetTypeID);
}

CFTypeID CTFontDescriptorGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpFontDescriptorGetTypeID);
}

CFTypeID CTFrameGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpFrameGetTypeID);
}

CFTypeID CTFramesetterGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpFramesetterGetTypeID);
}

CFTypeID CTLineGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpLineGetTypeID);
}

CFTypeID CTRunGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpRunGetTypeID);
}

CFTypeID CTTypesetterGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpTypesetterGetTypeID);
}

CFTypeID CTParagraphStyleGetTypeID(void) {
    return (CFTypeID)LC32_CT_CALL0(LC32CoreTextOpParagraphStyleGetTypeID);
}
