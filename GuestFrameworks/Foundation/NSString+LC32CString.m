#import <Foundation/Foundation+LC32.h>
#import <CoreFoundation/CoreFoundation.h>

#include <stdint.h>
#include <string.h>

@implementation NSString (LC32CString)

- (BOOL)getCString:(char *)buffer
          maxLength:(NSUInteger)maximumLength
           encoding:(NSStringEncoding)encoding {
    /*
     * The generated selector bridge cannot pass an ARM32 output pointer to
     * native Foundation.  CoreFoundation already stages the destination in
     * guest memory, including the terminating NUL required by this method.
     */
    if(!buffer || maximumLength == 0 || maximumLength > INT32_MAX)
        return NO;
    const CFStringEncoding cfEncoding =
        CFStringConvertNSStringEncodingToEncoding(encoding);
    if(cfEncoding == kCFStringEncodingInvalidId) return NO;
    return CFStringGetCString((CFStringRef)self, buffer,
                              (CFIndex)maximumLength, cfEncoding);
}

- (const char *)UTF8String {
    uint32_t required = LC32CopyHostStringUTF8(self.host_self, NULL, 0);
    if(!required) return NULL;
    char *bytes = LC32GetAssociatedGuestBuffer(self, required);
    if(!bytes) return NULL;
    return LC32CopyHostStringUTF8(self.host_self, bytes, required) == required
        ? bytes : NULL;
}

- (const char *)cStringUsingEncoding:(NSStringEncoding)encoding {
    uint32_t required = LC32CopyHostStringBytes(
        self.host_self, (uint32_t)encoding, NULL, 0);
    if(!required) return NULL;
    char *bytes = LC32GetAssociatedGuestBuffer(self, required);
    if(!bytes) return NULL;
    return LC32CopyHostStringBytes(
        self.host_self, (uint32_t)encoding, bytes, required) == required
        ? bytes : NULL;
}

- (const char *)cString {
    /* This deprecated API uses the process's default C-string encoding,
     * not necessarily UTF-8. Reuse the guest-owned buffer adapter rather
     * than forwarding a native char pointer into ARM32 address space. */
    return [self cStringUsingEncoding:[NSString defaultCStringEncoding]];
}

- (NSUInteger)cStringLength {
    const char *bytes = [self cString];
    return bytes ? strlen(bytes) : 0;
}

- (void)getCString:(char *)bytes {
    if(!bytes) return;
    const char *source = [self cString];
    if(!source) {
        bytes[0] = '\0';
        return;
    }
    strcpy(bytes, source);
}

- (void)getCString:(char *)bytes maxLength:(NSUInteger)maxLength {
    if(!bytes) return;
    const char *source = [self cString];
    if(!source) {
        bytes[0] = '\0';
        return;
    }
    const size_t len = strlen(source);
    const size_t copyLen = len < maxLength ? len : maxLength;
    if(copyLen) memcpy(bytes, source, copyLen);
    bytes[copyLen] = '\0';
}

- (void)getCString:(char *)bytes
         maxLength:(NSUInteger)maxLength
             range:(NSRange)aRange
    remainingRange:(NSRangePointer)leftoverRange {
    if(!bytes) return;
    NSString *sub = [self substringWithRange:aRange];
    const char *source = [sub cString];
    if(!source) {
        bytes[0] = '\0';
        if(leftoverRange) *leftoverRange = NSMakeRange(aRange.location, aRange.length);
        return;
    }
    const size_t len = strlen(source);
    const size_t copyLen = len < maxLength ? len : maxLength;
    if(copyLen) memcpy(bytes, source, copyLen);
    bytes[copyLen] = '\0';
    if(leftoverRange) {
        if(len <= maxLength) {
            *leftoverRange = NSMakeRange(NSMaxRange(aRange), 0);
        } else {
            const NSUInteger consumed = copyLen < aRange.length ? copyLen : aRange.length;
            *leftoverRange = NSMakeRange(aRange.location + consumed,
                                         aRange.length - consumed);
        }
    }
}

- (const char *)fileSystemRepresentation {
    /* Darwin paths are UTF-8.  Keep the bytes in guest-owned associated
     * storage so POSIX calls can safely consume the returned pointer. */
    return self.UTF8String;
}

- (BOOL)getFileSystemRepresentation:(char *)buffer
                           maxLength:(NSUInteger)maximumLength {
    if(!buffer) return NO;
    const char *source = self.fileSystemRepresentation;
    if(!source) return NO;
    const size_t required = strlen(source) + 1;
    if(required > maximumLength) return NO;
    memcpy(buffer, source, required);
    return YES;
}

@end

@implementation NSFileManager (LC32PathRepresentation)

- (const char *)fileSystemRepresentationWithPath:(NSString *)path {
    return path.fileSystemRepresentation;
}

- (BOOL)getFileSystemRepresentation:(char *)buffer
                           maxLength:(NSUInteger)maximumLength
                            withPath:(NSString *)path {
    return [path getFileSystemRepresentation:buffer maxLength:maximumLength];
}

@end
