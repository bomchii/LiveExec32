#include <CoreFoundation/CoreFoundation.h>
#include <stdint.h>

#define LC32_MA_EXPORT __attribute__((visibility("default")))

typedef int32_t LC32MADisplayType;
typedef int32_t LC32MADomain;
typedef int32_t LC32MABehavior;
typedef int32_t LC32MATextStyle;
typedef int32_t LC32MATextEdgeStyle;

LC32_MA_EXPORT
const CFStringRef kMACaptionAppearanceSettingsChangedNotification =
    CFSTR("kMACaptionAppearanceSettingsChangedNotification");

LC32_MA_EXPORT
LC32MADisplayType MACaptionAppearanceGetDisplayType(LC32MADomain domain) {
    (void)domain;
    return 0; /* kMACaptionAppearanceDisplayTypeForcedOnly */
}

LC32_MA_EXPORT
void MACaptionAppearanceSetDisplayType(LC32MADomain domain,
                                       LC32MADisplayType displayType) {
    (void)domain;
    (void)displayType;
}

LC32_MA_EXPORT
CFArrayRef MACaptionAppearanceCopySelectedLanguages(LC32MADomain domain) {
    (void)domain;
    return CFArrayCreate(
        kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
}

LC32_MA_EXPORT
Boolean MACaptionAppearanceAddSelectedLanguage(LC32MADomain domain,
                                               CFStringRef language) {
    (void)domain;
    (void)language;
    return false;
}

LC32_MA_EXPORT
CFArrayRef MACaptionAppearanceCopyPreferredCaptioningMediaCharacteristics(
        LC32MADomain domain) {
    (void)domain;
    return CFArrayCreate(
        kCFAllocatorDefault, NULL, 0, &kCFTypeArrayCallBacks);
}

LC32_MA_EXPORT
void *MACaptionAppearanceCopyForegroundColor(LC32MADomain domain,
                                             LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return NULL;
}

LC32_MA_EXPORT
void *MACaptionAppearanceCopyBackgroundColor(LC32MADomain domain,
                                             LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return NULL;
}

LC32_MA_EXPORT
void *MACaptionAppearanceCopyWindowColor(LC32MADomain domain,
                                         LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return NULL;
}

LC32_MA_EXPORT
float MACaptionAppearanceGetForegroundOpacity(LC32MADomain domain,
                                              LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 1.0f;
}

LC32_MA_EXPORT
float MACaptionAppearanceGetBackgroundOpacity(LC32MADomain domain,
                                              LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 0.0f;
}

LC32_MA_EXPORT
float MACaptionAppearanceGetWindowOpacity(LC32MADomain domain,
                                          LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 0.0f;
}

LC32_MA_EXPORT
float MACaptionAppearanceGetWindowRoundedCornerRadius(LC32MADomain domain,
                                                      LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 0.0f;
}

LC32_MA_EXPORT
float MACaptionAppearanceGetRelativeCharacterSize(LC32MADomain domain,
                                                  LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 1.0f;
}

LC32_MA_EXPORT
void *MACaptionAppearanceCopyFontDescriptorForStyle(LC32MADomain domain,
                                                    LC32MABehavior *behavior,
                                                    LC32MATextStyle fontStyle) {
    (void)domain;
    (void)fontStyle;
    if(behavior) *behavior = 0;
    return NULL;
}

LC32_MA_EXPORT
LC32MATextEdgeStyle MACaptionAppearanceGetTextEdgeStyle(
        LC32MADomain domain, LC32MABehavior *behavior) {
    (void)domain;
    if(behavior) *behavior = 0;
    return 0;
}
