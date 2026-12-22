#ifndef LC32_CORE_TEXT_BRIDGE_H
#define LC32_CORE_TEXT_BRIDGE_H

#include <stdint.h>

enum {
    LC32CoreTextABIVersion = 1,
    LC32CoreTextMaxSlots = 16,
    LC32CoreTextMaximumParagraphSettings = 64,
    LC32CoreTextMaximumGlyphs = 1024 * 1024,
};

typedef struct {
    uint32_t version;
    uint32_t slotCount;
    uint64_t slots[LC32CoreTextMaxSlots];
} LC32CoreTextCall;

/* Fixed-width representations used where CoreText's public ABI changes from
 * 32-bit CGFloat/CFIndex to their 64-bit native equivalents. */
typedef struct {
    uint32_t first;
    uint32_t second;
} LC32CoreTextPair32;

typedef struct {
    uint32_t x, y, width, height;
} LC32CoreTextRect32;

typedef struct {
    uint32_t a, b, c, d, tx, ty;
} LC32CoreTextTransform32;

typedef struct {
    uint32_t valueLow;
    uint32_t valueHigh;
    uint32_t ascent;
    uint32_t descent;
    uint32_t leading;
} LC32CoreTextTypographicBounds32;

typedef enum : uint32_t {
    LC32CoreTextParagraphValueByte = 1,
    LC32CoreTextParagraphValueFloat = 2,
    LC32CoreTextParagraphValueObject = 3,
    LC32CoreTextParagraphValueUInt32 = 4,
} LC32CoreTextParagraphValueKind;

typedef struct {
    uint32_t specifier;
    uint32_t kind;
    uint64_t value;
} LC32CoreTextParagraphSetting;

typedef enum : uint32_t {
    LC32CoreTextOpFontCreateWithName = 1,
    LC32CoreTextOpFrameDraw = 2,
    LC32CoreTextOpFrameGetLineOrigins = 3,
    LC32CoreTextOpFrameGetLines = 4,
    LC32CoreTextOpFramesetterCreateFrame = 5,
    LC32CoreTextOpFramesetterCreateWithAttributedString = 6,
    LC32CoreTextOpFramesetterSuggestFrameSizeWithConstraints = 7,
    LC32CoreTextOpLineCreateTruncatedLine = 8,
    LC32CoreTextOpLineCreateWithAttributedString = 9,
    LC32CoreTextOpLineDraw = 10,
    LC32CoreTextOpLineGetGlyphRuns = 11,
    LC32CoreTextOpLineGetOffsetForStringIndex = 12,
    LC32CoreTextOpLineGetStringIndexForPosition = 13,
    LC32CoreTextOpLineGetStringRange = 14,
    LC32CoreTextOpLineGetTypographicBounds = 15,
    LC32CoreTextOpParagraphStyleCreate = 16,
    LC32CoreTextOpRunGetAttributes = 17,
    LC32CoreTextOpRunGetStringRange = 18,
    LC32CoreTextOpRunGetTypographicBounds = 19,
    LC32CoreTextOpFontDescriptorCreateWithAttributes = 20,
    LC32CoreTextOpFontCreateWithFontDescriptor = 21,
    LC32CoreTextOpFontCreateUIFontForLanguage = 22,
    LC32CoreTextOpFrameGetPath = 23,
    LC32CoreTextOpRunCopyPositions = 24,
    LC32CoreTextOpRunGetStatus = 25,
    LC32CoreTextOpFontCreateWithGraphicsFont = 26,
    LC32CoreTextOpFontCopyGraphicsFont = 27,
    LC32CoreTextOpTypesetterCreateWithAttributedString = 28,
    LC32CoreTextOpTypesetterCreateLine = 29,
    LC32CoreTextOpFontGetAscent = 30,
    LC32CoreTextOpFontGetDescent = 31,
    LC32CoreTextOpFontGetLeading = 32,
    LC32CoreTextOpFontGetSize = 33,
    LC32CoreTextOpFontGetSlantAngle = 34,
    LC32CoreTextOpFontGetSymbolicTraits = 35,
    LC32CoreTextOpFontGetGlyphCount = 36,
    LC32CoreTextOpFontGetGlyphsForCharacters = 37,
    LC32CoreTextOpFontGetAdvancesForGlyphs = 38,
    LC32CoreTextOpFontGetBoundingRectsForGlyphs = 39,
    LC32CoreTextOpLineGetGlyphCount = 40,
    LC32CoreTextOpLineGetImageBounds = 41,
    LC32CoreTextOpRunGetGlyphCount = 42,
    LC32CoreTextOpRunCopyGlyphs = 43,
    LC32CoreTextOpFontCopyFamilyName = 44,
    LC32CoreTextOpFontCopyFontDescriptor = 45,
    LC32CoreTextOpFontCreateCopyWithAttributes = 46,
    LC32CoreTextOpFontGetUnderlineThickness = 47,
    LC32CoreTextOpFontDrawGlyphs = 48,
    LC32CoreTextOpLineGetPenOffsetForFlush = 49,
    LC32CoreTextOpRunGetGlyphs = 50,
    LC32CoreTextOpRunGetPositions = 51,
    LC32CoreTextOpRunGetAdvances = 52,
    LC32CoreTextOpRunGetStringIndices = 53,
    LC32CoreTextOpTypesetterSuggestLineBreak = 54,
    LC32CoreTextOpFontManagerRegisterGraphicsFont = 55,
    LC32CoreTextOpFontManagerUnregisterGraphicsFont = 56,
    /* Wave 7: custom font registration & creation/fallback */
    LC32CoreTextOpFontManagerRegisterFontsForURL = 57,
    LC32CoreTextOpFontManagerUnregisterFontsForURL = 58,
    LC32CoreTextOpFontManagerRegisterFontsForURLs = 59,
    LC32CoreTextOpFontManagerCreateFontDescriptorsFromURL = 60,
    LC32CoreTextOpFontCreateForString = 61,
    LC32CoreTextOpFontCreateCopyWithSymbolicTraits = 62,
    LC32CoreTextOpFontCreatePathForGlyph = 63,
    LC32CoreTextOpRunDraw = 64,
    /* Wave 7: font names, metrics, tables & glyph lookup */
    LC32CoreTextOpFontCopyPostScriptName = 65,
    LC32CoreTextOpFontCopyFullName = 66,
    LC32CoreTextOpFontCopyDisplayName = 67,
    LC32CoreTextOpFontCopyName = 68,
    LC32CoreTextOpFontCopyLocalizedName = 69,
    LC32CoreTextOpFontCopyAttribute = 70,
    LC32CoreTextOpFontCopyTraits = 71,
    LC32CoreTextOpFontCopyCharacterSet = 72,
    LC32CoreTextOpFontCopyTable = 73,
    LC32CoreTextOpFontCopyAvailableTables = 74,
    LC32CoreTextOpFontCopyDefaultCascadeListForLanguages = 75,
    LC32CoreTextOpFontGetUnitsPerEm = 76,
    LC32CoreTextOpFontGetCapHeight = 77,
    LC32CoreTextOpFontGetXHeight = 78,
    LC32CoreTextOpFontGetUnderlinePosition = 79,
    LC32CoreTextOpFontGetBoundingBox = 80,
    LC32CoreTextOpFontGetGlyphWithName = 81,
    LC32CoreTextOpFontGetMatrix = 82,
    /* Wave 7: descriptors, frames, lines, typesetters, runs, styles, tabs & delegates */
    LC32CoreTextOpFontDescriptorCreateWithNameAndSize = 83,
    LC32CoreTextOpFontDescriptorCreateCopyWithAttributes = 84,
    LC32CoreTextOpFontDescriptorCreateCopyWithSymbolicTraits = 85,
    LC32CoreTextOpFontDescriptorCopyAttributes = 86,
    LC32CoreTextOpFontDescriptorCopyAttribute = 87,
    LC32CoreTextOpFontDescriptorCreateMatchingFontDescriptors = 88,
    LC32CoreTextOpFontDescriptorCreateMatchingFontDescriptor = 89,
    LC32CoreTextOpFrameGetVisibleStringRange = 90,
    LC32CoreTextOpFrameGetStringRange = 91,
    LC32CoreTextOpFrameGetFrameAttributes = 92,
    LC32CoreTextOpLineCreateJustifiedLine = 93,
    LC32CoreTextOpLineGetTrailingWhitespaceWidth = 94,
    LC32CoreTextOpTypesetterCreateWithAttributedStringAndOptions = 95,
    LC32CoreTextOpTypesetterCreateLineWithOffset = 96,
    LC32CoreTextOpTypesetterSuggestLineBreakWithOffset = 97,
    LC32CoreTextOpTypesetterSuggestClusterBreak = 98,
    LC32CoreTextOpTypesetterSuggestClusterBreakWithOffset = 99,
    LC32CoreTextOpRunGetImageBounds = 100,
    LC32CoreTextOpRunGetTextMatrix = 101,
    LC32CoreTextOpParagraphStyleGetValueForSpecifier = 102,
    LC32CoreTextOpParagraphStyleCreateCopy = 103,
    LC32CoreTextOpTextTabCreate = 104,
    LC32CoreTextOpTextTabGetAlignment = 105,
    LC32CoreTextOpTextTabGetLocation = 106,
    LC32CoreTextOpRunDelegateCreate = 107,
    LC32CoreTextOpRunDelegateGetRefCon = 108,
    LC32CoreTextOpRunDelegateGetTypeID = 109,
    /* Wave 7: CF TypeIDs */
    LC32CoreTextOpFontGetTypeID = 110,
    LC32CoreTextOpFontDescriptorGetTypeID = 111,
    LC32CoreTextOpFrameGetTypeID = 112,
    LC32CoreTextOpFramesetterGetTypeID = 113,
    LC32CoreTextOpLineGetTypeID = 114,
    LC32CoreTextOpRunGetTypeID = 115,
    LC32CoreTextOpTypesetterGetTypeID = 116,
    LC32CoreTextOpParagraphStyleGetTypeID = 117,
} LC32CoreTextOpcode;

#endif
