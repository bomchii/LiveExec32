#import <Foundation/Foundation.h>
#import <CoreText/CoreText.h>
#include <cstring>
#include <limits.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#include "LegacyFontFolder.h"

namespace {

struct LegacyFontEntry {
    const char *filename;
    const char *primaryName;
    const char *fallbackName;
};

constexpr LegacyFontEntry kLegacyFontEntries[] = {
    {"Helvetica.ttc", "Helvetica", nullptr},
    {"HelveticaNeue.ttc", "HelveticaNeue", nullptr},
    {"HelveticaNeueExtras.ttc", "HelveticaNeue", nullptr},
    {"Arial.ttf", "ArialMT", "Arial"},
    {"ArialBold.ttf", "Arial-BoldMT", nullptr},
    {"ArialItalic.ttf", "Arial-ItalicMT", nullptr},
    {"ArialBoldItalic.ttf", "Arial-BoldItalicMT", nullptr},
    {"CourierNew.ttf", "CourierNewPSMT", "Courier"},
    {"Georgia.ttf", "Georgia", nullptr},
    {"TimesNewRoman.ttf", "TimesNewRomanPSMT", "Times New Roman"},
    {"TrebuchetMS.ttf", "TrebuchetMS", nullptr},
    {"Verdana.ttf", "Verdana", nullptr},
    {"MarkerFelt.ttc", "MarkerFelt-Thin", "MarkerFelt-Wide"},
    {"AppleGothic.ttf", "AppleSDGothicNeo-Regular", nullptr},
    {"HiraginoKakuGothicProNW3.otf", "HiraKakuProN-W3", "HiraginoSans-W3"},
    {"HiraginoKakuGothicProNW6.otf", "HiraKakuProN-W6", "HiraginoSans-W6"},
    {"STHeiti-Light.ttc", "STHeitiSC-Light", "PingFangSC-Light"},
    {"STHeiti-Medium.ttc", "STHeitiSC-Medium", "PingFangSC-Medium"},
    {"AmericanTypewriter.ttc", "AmericanTypewriter", nullptr},
    {"Avenir.ttc", "Avenir-Book", "Avenir-Roman"},
    {"Futura.ttc", "Futura-Medium", nullptr},
    {"GillSans.ttc", "GillSans", nullptr},
    {"Optima.ttc", "Optima-Regular", nullptr},
    {"Palatino.ttc", "Palatino-Roman", nullptr},
    {"Zapfino.ttf", "Zapfino", nullptr},
    {"LockClock.ttf", "HelveticaNeue-Light", "HelveticaNeue"},
    {"_H_Helvetica.ttc", "Helvetica", nullptr},
    {"_H_HelveticaNeue.ttc", "HelveticaNeue", nullptr},
};

NSString *ResolveHostFontFilePath(const char *postScriptName) {
    if(!postScriptName || postScriptName[0] == '\0') return nil;
    NSString *name = [NSString stringWithUTF8String:postScriptName];
    if(!name) return nil;

    CTFontDescriptorRef descriptor =
        CTFontDescriptorCreateWithNameAndSize((__bridge CFStringRef)name, 0.0);
    if(!descriptor) return nil;

    CFTypeRef urlAttr = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute);
    CFRelease(descriptor);
    if(!urlAttr) return nil;

    NSString *result = nil;
    if(CFGetTypeID(urlAttr) == CFURLGetTypeID()) {
        NSURL *url = (__bridge NSURL *)urlAttr;
        if(url.isFileURL) {
            NSString *path = url.path;
            if(path.length > 0 && access(path.UTF8String, R_OK) == 0) {
                result = path;
            }
        }
    }
    CFRelease(urlAttr);
    return result;
}

void EnsureSymlink(const char *linkPath, const char *targetPath) {
    if(!linkPath || !targetPath) return;

    struct stat st = {};
    if(lstat(linkPath, &st) == 0) {
        if(S_ISLNK(st.st_mode)) {
            char existing[PATH_MAX];
            ssize_t len = readlink(linkPath, existing, sizeof(existing) - 1);
            if(len >= 0) {
                existing[len] = '\0';
                if(strcmp(existing, targetPath) == 0) {
                    return;
                }
            }
        }
        unlink(linkPath);
    }
    symlink(targetPath, linkPath);
}

} // namespace

extern "C" const char *LC32LegacyFontFolderHostPath(void) {
    static std::string *cachedPath = nullptr;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        @autoreleasepool {
            NSString *tempDir = NSTemporaryDirectory();
            if(tempDir.length == 0) {
                cachedPath = new std::string();
                return;
            }
            NSString *cacheDir =
                [tempDir stringByAppendingPathComponent:@"LC32LegacyFontsCache"];
            NSError *error = nil;
            if(![[NSFileManager defaultManager]
                    createDirectoryAtPath:cacheDir
              withIntermediateDirectories:YES
                               attributes:nil
                                    error:&error]) {
                cachedPath = new std::string();
                return;
            }

            for(const LegacyFontEntry &entry : kLegacyFontEntries) {
                NSString *targetPath = ResolveHostFontFilePath(entry.primaryName);
                if(!targetPath && entry.fallbackName) {
                    targetPath = ResolveHostFontFilePath(entry.fallbackName);
                }
                if(!targetPath) continue;

                NSString *linkPath = [cacheDir stringByAppendingPathComponent:
                    [NSString stringWithUTF8String:entry.filename]];
                if(linkPath.length > 0) {
                    EnsureSymlink(linkPath.UTF8String, targetPath.UTF8String);
                }
            }

            cachedPath = new std::string(cacheDir.UTF8String ?: "");
        }
    });
    return cachedPath->c_str();
}
