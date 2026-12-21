#import <LC32/LC32.h>
#import <CoreFoundation/CoreFoundation+LC32.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

const CFAllocatorRef kCFAllocatorDefault = NULL;

// Set CF version to iOS 10.3.3
double kCFCoreFoundationVersionNumber = (double)1349.7;

@interface NSObject (LC32OpaqueCFOwnership)
- (void)LC32_releaseGuestOwnershipOnly;
@end

@implementation __NSCFType
- (BOOL)isEqual:(id)other {
    if(self == other) return YES;
    return other && LC32_CF_CALL(LC32CoreFoundationOpEqual,
        self.host_self, [other host_self]);
}

- (NSUInteger)hash {
    return (NSUInteger)LC32_CF_CALL(LC32CoreFoundationOpHash, self.host_self);
}

- (NSString *)description {
    return [(NSString *)LC32_CF_CALL(LC32CoreFoundationOpCopyDescription,
        self.host_self) autorelease];
}

- (instancetype)retain {
    return (id)LC32_CF_CALL(LC32CoreFoundationOpRetain, self.host_self);
}

- (oneway void)release {
    const uint64_t host = self.host_self;
    // Remove guest ownership (and the mapping if final) before consuming the
    // paired native +1. Opaque CF objects have no native-owned guest pin.
    [self LC32_releaseGuestOwnershipOnly];
    LC32_CF_CALL(LC32CoreFoundationOpRelease, host);
}
@end

@implementation __NSCFString
@end
@implementation __NSCFConstantString

/*
 * Compiler-emitted CF/NSString literals live in Mach-O __cfstring storage;
 * they are not heap objects.  NSObject's LC32 ownership bridge must never
 * forward a final release for one of them or the guest runtime will try to
 * free an address inside the image.
 */
- (instancetype)retain {
    return self;
}

- (oneway void)release {
}

- (instancetype)autorelease {
    return self;
}

- (NSUInteger)retainCount {
    return NSUIntegerMax;
}

- (BOOL)_tryRetain {
    return YES;
}

- (BOOL)_isDeallocating {
    return NO;
}

- (BOOL)allowsWeakReference {
    return YES;
}

- (BOOL)retainWeakReference {
    return YES;
}

@end
// clang doesn't support alias on darwin, but we can use this truck
__asm__(" \n \
.section	__DATA,__objc_data \n \
.global ___CFConstantStringClassReference \n \
___CFConstantStringClassReference = _OBJC_CLASS_$___NSCFConstantString \
");

// For convenience, most CF functions are shims of Objective-C
CFURLRef CFURLCreateWithFileSystemPath(CFAllocatorRef allocator, CFStringRef filePath, CFURLPathStyle pathStyle, Boolean isDirectory) {
    (void)allocator;
    if(!filePath) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateWithFileSystemPath,
        LC32_CF_HOST(filePath), LC32_CF_U32(pathStyle),
        LC32_CF_U32(isDirectory));
}

CFURLRef CFURLCreateWithFileSystemPathRelativeToBase(
        CFAllocatorRef allocator, CFStringRef filePath,
        CFURLPathStyle pathStyle, Boolean isDirectory, CFURLRef baseURL) {
    (void)allocator;
    if(!filePath) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateWithFileSystemPathRelativeToBase,
        LC32_CF_HOST(filePath), LC32_CF_U32(pathStyle),
        LC32_CF_U32(isDirectory), LC32_CF_HOST(baseURL));
}

CFURLRef CFURLCreateFromFileSystemRepresentation(
        CFAllocatorRef allocator, const UInt8 *buffer,
        CFIndex bufferLength, Boolean isDirectory) {
    (void)allocator;
    if(bufferLength < 0 || (bufferLength && !buffer)) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateFromFileSystemRepresentation,
        LC32_CF_U32((uintptr_t)buffer), LC32_CF_U32(bufferLength),
        LC32_CF_U32(isDirectory));
}

CFURLRef CFURLCreateFromFileSystemRepresentationRelativeToBase(
        CFAllocatorRef allocator, const UInt8 *buffer,
        CFIndex bufferLength, Boolean isDirectory, CFURLRef baseURL) {
    (void)allocator;
    if(bufferLength < 0 || (bufferLength && !buffer)) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateFromFileSystemRepresentationRelativeToBase,
        LC32_CF_U32((uintptr_t)buffer), LC32_CF_U32(bufferLength),
        LC32_CF_U32(isDirectory), LC32_CF_HOST(baseURL));
}

CFURLRef CFURLCreateWithString(CFAllocatorRef allocator,
                               CFStringRef URLString,
                               CFURLRef baseURL) {
    (void)allocator;
    if(!URLString) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateWithString,
        LC32_CF_HOST(URLString), LC32_CF_HOST(baseURL));
}

CFURLRef CFURLCreateWithBytes(CFAllocatorRef allocator,
                              const UInt8 *URLBytes, CFIndex length,
                              CFStringEncoding encoding,
                              CFURLRef baseURL) {
    (void)allocator;
    if(length < 0 || (uint64_t)length > INT32_MAX ||
       (length && !URLBytes)) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateWithBytes,
        LC32_CF_U32((uintptr_t)URLBytes), LC32_CF_U32(length),
        LC32_CF_U32(encoding), LC32_CF_HOST(baseURL));
}

CFURLRef CFURLCreateAbsoluteURLWithBytes(CFAllocatorRef allocator,
        const UInt8 *relativeURLBytes, CFIndex length,
        CFStringEncoding encoding, CFURLRef baseURL,
        Boolean useCompatibilityMode) {
    (void)allocator;
    if(length < 0 || (length && !relativeURLBytes)) return NULL;
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateAbsoluteURLWithBytes,
        LC32_CF_U32((uintptr_t)relativeURLBytes), LC32_CF_U32(length),
        LC32_CF_U32(encoding), LC32_CF_HOST(baseURL),
        LC32_CF_U32(useCompatibilityMode));
}

CFStringRef CFURLCopyPathExtension(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyPathExtension,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyFileSystemPath(CFURLRef url,
                                    CFURLPathStyle pathStyle) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyFileSystemPath,
        LC32_CF_HOST(url), LC32_CF_U32(pathStyle)) : NULL;
}

CFTypeID CFURLGetTypeID(void) {
    return (CFTypeID)LC32_CF_CALL0(
        LC32CoreFoundationOpURLGetTypeID);
}

CFStringRef CFURLGetString(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLGetString,
        LC32_CF_HOST(url)) : NULL;
}

CFURLRef CFURLGetBaseURL(CFURLRef url) {
    return url ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLGetBaseURL,
        LC32_CF_HOST(url)) : NULL;
}

Boolean CFURLCanBeDecomposed(CFURLRef url) {
    return url && LC32_CF_CALL(
        LC32CoreFoundationOpURLCanBeDecomposed,
        LC32_CF_HOST(url));
}

CFURLRef CFURLCopyAbsoluteURL(CFURLRef url) {
    return url ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyAbsoluteURL,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyScheme(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyScheme,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyHostName(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyHostName,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyNetLocation(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyNetLocation,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyPath(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyPath,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyStrictPath(CFURLRef url, Boolean *isAbsolute) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyStrictPath,
        LC32_CF_HOST(url), LC32_CF_U32((uintptr_t)isAbsolute)) : NULL;
}

CFStringRef CFURLCopyResourceSpecifier(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyResourceSpecifier,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyUserName(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyUserName,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyPassword(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyPassword,
        LC32_CF_HOST(url)) : NULL;
}

CFStringRef CFURLCopyQueryString(
        CFURLRef url, CFStringRef charactersToLeaveEscaped) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyQueryString,
        LC32_CF_HOST(url), LC32_CF_HOST(charactersToLeaveEscaped)) : NULL;
}

CFStringRef CFURLCopyParameterString(
        CFURLRef url, CFStringRef charactersToLeaveEscaped) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyParameterString,
        LC32_CF_HOST(url), LC32_CF_HOST(charactersToLeaveEscaped)) : NULL;
}

CFStringRef CFURLCopyFragment(
        CFURLRef url, CFStringRef charactersToLeaveEscaped) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyFragment,
        LC32_CF_HOST(url), LC32_CF_HOST(charactersToLeaveEscaped)) : NULL;
}

CFStringRef CFURLCopyLastPathComponent(CFURLRef url) {
    return url ? (CFStringRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyLastPathComponent,
        LC32_CF_HOST(url)) : NULL;
}

SInt32 CFURLGetPortNumber(CFURLRef url) {
    return url ? (SInt32)LC32_CF_CALL(
        LC32CoreFoundationOpURLGetPortNumber,
        LC32_CF_HOST(url)) : -1;
}

Boolean CFURLHasDirectoryPath(CFURLRef url) {
    return url && LC32_CF_CALL(
        LC32CoreFoundationOpURLHasDirectoryPath,
        LC32_CF_HOST(url));
}

CFURLRef CFURLCreateCopyAppendingPathComponent(
        CFAllocatorRef allocator, CFURLRef url,
        CFStringRef pathComponent, Boolean isDirectory) {
    (void)allocator;
    return url && pathComponent ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateCopyAppendingPathComponent,
        LC32_CF_HOST(url), LC32_CF_HOST(pathComponent),
        LC32_CF_U32(isDirectory)) : NULL;
}

CFURLRef CFURLCreateCopyDeletingLastPathComponent(
        CFAllocatorRef allocator, CFURLRef url) {
    (void)allocator;
    return url ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateCopyDeletingLastPathComponent,
        LC32_CF_HOST(url)) : NULL;
}

CFURLRef CFURLCreateCopyAppendingPathExtension(
        CFAllocatorRef allocator, CFURLRef url, CFStringRef extension) {
    (void)allocator;
    return url && extension ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateCopyAppendingPathExtension,
        LC32_CF_HOST(url), LC32_CF_HOST(extension)) : NULL;
}

CFURLRef CFURLCreateCopyDeletingPathExtension(
        CFAllocatorRef allocator, CFURLRef url) {
    (void)allocator;
    return url ? (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateCopyDeletingPathExtension,
        LC32_CF_HOST(url)) : NULL;
}

Boolean CFURLGetFileSystemRepresentation(
        CFURLRef url, Boolean resolveAgainstBase,
        UInt8 *buffer, CFIndex maxBufferLength) {
    if(!url || maxBufferLength < 0 ||
       (maxBufferLength && !buffer)) return false;
    return LC32_CF_CALL(
        LC32CoreFoundationOpURLGetFileSystemRepresentation,
        LC32_CF_HOST(url), LC32_CF_U32(resolveAgainstBase),
        LC32_CF_U32((uintptr_t)buffer),
        LC32_CF_U32(maxBufferLength));
}

CFIndex CFURLGetBytes(CFURLRef url, UInt8 *buffer,
                      CFIndex bufferLength) {
    if(!url || bufferLength < 0) return -1;
    return (CFIndex)(int32_t)LC32_CF_CALL(
        LC32CoreFoundationOpURLGetBytes,
        LC32_CF_HOST(url), LC32_CF_U32((uintptr_t)buffer),
        LC32_CF_U32(bufferLength));
}

CFRange CFURLGetByteRangeForComponent(
        CFURLRef url, CFURLComponentType component,
        CFRange *rangeIncludingSeparators) {
    CFRange result = CFRangeMake(kCFNotFound, 0);
    if(!url) {
        if(rangeIncludingSeparators)
            *rangeIncludingSeparators = result;
        return result;
    }
    if(!LC32_CF_CALL(
            LC32CoreFoundationOpURLGetByteRangeForComponent,
            LC32_CF_HOST(url), LC32_CF_U32(component),
            LC32_CF_U32((uintptr_t)&result),
            LC32_CF_U32((uintptr_t)rangeIncludingSeparators))) {
        result = CFRangeMake(kCFNotFound, 0);
        if(rangeIncludingSeparators)
            *rangeIncludingSeparators = result;
    }
    return result;
}

Boolean CFURLSetResourcePropertyForKey(
        CFURLRef url, CFStringRef key, CFTypeRef propertyValue,
        CFErrorRef *error) {
    if(!url || !key) {
        if(error) *error = NULL;
        return false;
    }
    return LC32_CF_CALL(
        LC32CoreFoundationOpURLSetResourcePropertyForKey,
        LC32_CF_HOST(url), LC32_CF_HOST(key),
        LC32_CF_HOST(propertyValue), LC32_CF_U32((uintptr_t)error));
}

Boolean CFURLCopyResourcePropertyForKey(
        CFURLRef url, CFStringRef key, void *propertyValueTypeRefPtr,
        CFErrorRef *error) {
    if(!url || !key || !propertyValueTypeRefPtr) {
        if(error) *error = NULL;
        return false;
    }
    return LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyResourcePropertyForKey,
        LC32_CF_HOST(url), LC32_CF_HOST(key),
        LC32_CF_U32((uintptr_t)propertyValueTypeRefPtr),
        LC32_CF_U32((uintptr_t)error));
}

CFDictionaryRef CFURLCopyResourcePropertiesForKeys(
        CFURLRef url, CFArrayRef keys, CFErrorRef *error) {
    if(!url || !keys) {
        if(error) *error = NULL;
        return NULL;
    }
    return (CFDictionaryRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCopyResourcePropertiesForKeys,
        LC32_CF_HOST(url), LC32_CF_HOST(keys),
        LC32_CF_U32((uintptr_t)error));
}

Boolean CFURLSetResourcePropertiesForKeys(
        CFURLRef url, CFDictionaryRef keyedPropertyValues,
        CFErrorRef *error) {
    if(!url || !keyedPropertyValues) {
        if(error) *error = NULL;
        return false;
    }
    return LC32_CF_CALL(
        LC32CoreFoundationOpURLSetResourcePropertiesForKeys,
        LC32_CF_HOST(url), LC32_CF_HOST(keyedPropertyValues),
        LC32_CF_U32((uintptr_t)error));
}

Boolean CFURLResourceIsReachable(CFURLRef url, CFErrorRef *error) {
    if(!url) {
        if(error) *error = NULL;
        return false;
    }
    return LC32_CF_CALL(
        LC32CoreFoundationOpURLResourceIsReachable,
        LC32_CF_HOST(url), LC32_CF_U32((uintptr_t)error));
}

CFURLRef CFURLCreateFilePathURL(
        CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    (void)allocator;
    if(!url) {
        if(error) *error = NULL;
        return NULL;
    }
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateFilePathURL,
        LC32_CF_HOST(url), LC32_CF_U32((uintptr_t)error));
}

CFURLRef CFURLCreateFileReferenceURL(
        CFAllocatorRef allocator, CFURLRef url, CFErrorRef *error) {
    (void)allocator;
    if(!url) {
        if(error) *error = NULL;
        return NULL;
    }
    return (CFURLRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateFileReferenceURL,
        LC32_CF_HOST(url), LC32_CF_U32((uintptr_t)error));
}

CFDataRef CFURLCreateData(CFAllocatorRef allocator, CFURLRef url,
                          CFStringEncoding encoding,
                          Boolean escapeWhitespace) {
    (void)allocator;
    return url ? (CFDataRef)LC32_CF_CALL(
        LC32CoreFoundationOpURLCreateData,
        LC32_CF_HOST(url), LC32_CF_U32(encoding),
        LC32_CF_U32(escapeWhitespace)) : NULL;
}

Boolean CFURLIsFileReferenceURL(CFURLRef url) {
    return url && LC32_CF_CALL(
        LC32CoreFoundationOpURLIsFileReferenceURL,
        LC32_CF_HOST(url));
}

void CFURLClearResourcePropertyCacheForKey(CFURLRef url, CFStringRef key) {
    if(url && key) {
        (void)LC32_CF_CALL(
            LC32CoreFoundationOpURLClearResourcePropertyCacheForKey,
            LC32_CF_HOST(url), LC32_CF_HOST(key));
    }
}

void CFURLClearResourcePropertyCache(CFURLRef url) {
    if(url) {
        (void)LC32_CF_CALL(
            LC32CoreFoundationOpURLClearResourcePropertyCache,
            LC32_CF_HOST(url));
    }
}

void CFURLSetTemporaryResourcePropertyForKey(
        CFURLRef url, CFStringRef key, CFTypeRef propertyValue) {
    if(url && key) {
        (void)LC32_CF_CALL(
            LC32CoreFoundationOpURLSetTemporaryResourcePropertyForKey,
            LC32_CF_HOST(url), LC32_CF_HOST(key),
            LC32_CF_HOST(propertyValue));
    }
}

Boolean CFURLStartAccessingSecurityScopedResource(CFURLRef url) {
    return url && LC32_CF_CALL(
        LC32CoreFoundationOpURLStartAccessingSecurityScopedResource,
        LC32_CF_HOST(url));
}

void CFURLStopAccessingSecurityScopedResource(CFURLRef url) {
    if(url) {
        (void)LC32_CF_CALL(
            LC32CoreFoundationOpURLStopAccessingSecurityScopedResource,
            LC32_CF_HOST(url));
    }
}

static Boolean LC32URLDesiredProperty(CFArrayRef desiredProperties,
                                      CFStringRef key) {
    if(!desiredProperties) return true;
    const CFIndex count = CFArrayGetCount(desiredProperties);
    for(CFIndex index = 0; index < count; ++index) {
        const void *candidate = CFArrayGetValueAtIndex(desiredProperties, index);
        if(candidate == key || (candidate && CFEqual((CFTypeRef)candidate, key)))
            return true;
    }
    return false;
}

Boolean CFURLCreateDataAndPropertiesFromResource(
        CFAllocatorRef alloc,
        CFURLRef url,
        CFDataRef *resourceData,
        CFDictionaryRef *properties,
        CFArrayRef desiredProperties,
        SInt32 *errorCode) {
    if(resourceData) *resourceData = NULL;
    if(properties) *properties = NULL;
    if(errorCode) *errorCode = 0;
    if(!url) {
        if(errorCode) *errorCode = kCFURLImproperArgumentsError;
        return false;
    }

    CFStringRef pathString = CFURLCopyFileSystemPath(url, kCFURLPOSIXPathStyle);
    if(!pathString) {
        if(errorCode) *errorCode = kCFURLImproperArgumentsError;
        return false;
    }
    char pathBuffer[PATH_MAX];
    const Boolean gotPath = CFStringGetCString(
        pathString, pathBuffer, (CFIndex)sizeof(pathBuffer),
        kCFStringEncodingUTF8);
    CFRelease(pathString);
    if(!gotPath || !pathBuffer[0]) {
        if(errorCode) *errorCode = kCFURLImproperArgumentsError;
        return false;
    }

    struct stat info;
    if(stat(pathBuffer, &info) != 0) {
        if(errorCode) {
            *errorCode = (errno == EACCES || errno == EPERM)
                ? kCFURLResourceAccessViolationError
                : kCFURLResourceNotFoundError;
        }
        return false;
    }

    Boolean succeeded = true;
    if(resourceData) {
        if(S_ISDIR(info.st_mode)) {
            if(errorCode) *errorCode = kCFURLImproperArgumentsError;
            succeeded = false;
        } else {
            const int fd = open(pathBuffer, O_RDONLY);
            if(fd < 0) {
                if(errorCode) {
                    *errorCode = (errno == EACCES || errno == EPERM)
                        ? kCFURLResourceAccessViolationError
                        : kCFURLResourceNotFoundError;
                }
                succeeded = false;
            } else {
                size_t capacity = info.st_size > 0
                    ? (size_t)info.st_size : 0;
                if(info.st_size < 0 || (uint64_t)info.st_size > (256u * 1024u * 1024u)) {
                    close(fd);
                    if(errorCode) *errorCode = kCFURLUnknownError;
                    return false;
                }
                UInt8 *bytes = capacity ? malloc(capacity) : NULL;
                if(capacity && !bytes) {
                    close(fd);
                    if(errorCode) *errorCode = kCFURLUnknownError;
                    return false;
                }
                size_t total = 0;
                while(total < capacity) {
                    const ssize_t n = read(fd, bytes + total, capacity - total);
                    if(n < 0) {
                        if(errno == EINTR) continue;
                        succeeded = false;
                        break;
                    }
                    if(n == 0) break;
                    total += (size_t)n;
                }
                close(fd);
                if(succeeded) {
                    *resourceData = CFDataCreate(alloc, bytes, (CFIndex)total);
                    if(!*resourceData) {
                        succeeded = false;
                        if(errorCode) *errorCode = kCFURLUnknownError;
                    }
                } else if(errorCode) {
                    *errorCode = kCFURLUnknownError;
                }
                free(bytes);
            }
        }
    }

    if(succeeded && properties) {
        CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
            alloc, 0, &kCFTypeDictionaryKeyCallBacks,
            &kCFTypeDictionaryValueCallBacks);
        if(dict) {
            if(LC32URLDesiredProperty(desiredProperties, kCFURLFileExists)) {
                CFDictionarySetValue(dict, kCFURLFileExists, kCFBooleanTrue);
            }
            if(LC32URLDesiredProperty(desiredProperties, kCFURLFileLength)) {
                SInt64 length = (SInt64)info.st_size;
                CFNumberRef num = CFNumberCreate(alloc, kCFNumberSInt64Type, &length);
                if(num) {
                    CFDictionarySetValue(dict, kCFURLFileLength, num);
                    CFRelease(num);
                }
            }
            if(LC32URLDesiredProperty(desiredProperties, kCFURLFilePOSIXMode)) {
                SInt32 mode = (SInt32)(info.st_mode & 07777);
                CFNumberRef num = CFNumberCreate(alloc, kCFNumberSInt32Type, &mode);
                if(num) {
                    CFDictionarySetValue(dict, kCFURLFilePOSIXMode, num);
                    CFRelease(num);
                }
            }
            if(LC32URLDesiredProperty(desiredProperties, kCFURLFileOwnerID)) {
                SInt32 uid = (SInt32)info.st_uid;
                CFNumberRef num = CFNumberCreate(alloc, kCFNumberSInt32Type, &uid);
                if(num) {
                    CFDictionarySetValue(dict, kCFURLFileOwnerID, num);
                    CFRelease(num);
                }
            }
            if(LC32URLDesiredProperty(desiredProperties, kCFURLFileLastModificationTime)) {
                const CFAbsoluteTime absTime =
                    (CFAbsoluteTime)info.st_mtime - kCFAbsoluteTimeIntervalSince1970;
                CFDateRef date = CFDateCreate(alloc, absTime);
                if(date) {
                    CFDictionarySetValue(dict, kCFURLFileLastModificationTime, date);
                    CFRelease(date);
                }
            }
            if(S_ISDIR(info.st_mode) &&
               LC32URLDesiredProperty(desiredProperties, kCFURLFileDirectoryContents)) {
                CFMutableArrayRef contents = CFArrayCreateMutable(
                    alloc, 0, &kCFTypeArrayCallBacks);
                DIR *dir = contents ? opendir(pathBuffer) : NULL;
                if(dir) {
                    struct dirent *entry;
                    while((entry = readdir(dir)) != NULL) {
                        if(strcmp(entry->d_name, ".") == 0 ||
                           strcmp(entry->d_name, "..") == 0) continue;
                        CFStringRef name = CFStringCreateWithCString(
                            alloc, entry->d_name, kCFStringEncodingUTF8);
                        if(name) {
                            CFArrayAppendValue(contents, name);
                            CFRelease(name);
                        }
                    }
                    closedir(dir);
                    CFDictionarySetValue(dict, kCFURLFileDirectoryContents, contents);
                }
                if(contents) CFRelease(contents);
            }
            *properties = dict;
        }
    }
    return succeeded;
}

void CFRelease(CFTypeRef ref) {
    [(id)ref release];
}

CFTypeRef CFRetain(CFTypeRef ref) {
    return [(id)ref retain];
}

__attribute__((constructor)) void __CFInitialize() {
    // Since we cannot link against Foundation, we have to change superclass at runtime
    // Actually, internal CF does this aswel
    class_setSuperclass(objc_getClass("__NSCFString"), objc_getClass("NSMutableString"));
}
