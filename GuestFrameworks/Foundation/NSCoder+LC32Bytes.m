#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * NSCoder's raw byte APIs cannot pass ARM32 guest buffer pointers straight to
 * native Foundation or expose native ARM64 pointers back to the guest.
 * Bridge keyed bytes through NSData (which already copies across guest/host
 * memory) and provide a safe guest-owned buffer for returned pointers.
 * Compiled under MRC.
 */

static const void *kLC32CoderDecodedBuffersKey = &kLC32CoderDecodedBuffersKey;

static const uint8_t *LC32CoderStoreGuestBytes(NSCoder *coder, NSData *data,
                                               NSUInteger *lengthp) {
    if(!data) {
        if(lengthp) *lengthp = 0;
        return NULL;
    }
    const NSUInteger length = data.length;
    if(lengthp) *lengthp = length;
    if(length == 0) {
        static const uint8_t kEmpty = 0;
        return &kEmpty;
    }
    @synchronized(coder) {
        NSMutableArray *buffers = objc_getAssociatedObject(
            coder, kLC32CoderDecodedBuffersKey);
        if(!buffers) {
            buffers = [[NSMutableArray alloc] init];
            objc_setAssociatedObject(coder, kLC32CoderDecodedBuffersKey,
                buffers, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            [buffers release];
        }
        [buffers addObject:data];
    }
    return (const uint8_t *)data.bytes;
}

@implementation NSCoder (LC32Bytes)

- (void)encodeBytes:(const uint8_t *)bytes
             length:(NSUInteger)length
             forKey:(NSString *)key {
    if(!key) return;
    NSData *data = (bytes && length > 0)
        ? [NSData dataWithBytes:bytes length:length]
        : [NSData data];
    if(!data) return;
    [self encodeObject:data forKey:key];
}

- (const uint8_t *)decodeBytesForKey:(NSString *)key
                      returnedLength:(NSUInteger *)lengthp {
    if(lengthp) *lengthp = 0;
    if(!key) return NULL;

    id decoded = nil;
    @try {
        decoded = [self decodeObjectForKey:key];
    } @catch(NSException *exception) {
        (void)exception;
        decoded = nil;
    }
    if([decoded isKindOfClass:[NSData class]]) {
        return LC32CoderStoreGuestBytes(self, (NSData *)decoded, lengthp);
    }

    return NULL;
}

- (void *)decodeBytesWithReturnedLength:(NSUInteger *)lengthp {
    if(lengthp) *lengthp = 0;
    id decoded = nil;
    @try {
        decoded = [self decodeObject];
    } @catch(NSException *exception) {
        (void)exception;
        decoded = nil;
    }
    if(![decoded isKindOfClass:[NSData class]]) {
        return NULL;
    }
    NSData *data = (NSData *)decoded;
    const NSUInteger length = data.length;
    if(lengthp) *lengthp = length;
    if(length == 0) return NULL;
    /* -decodeBytesWithReturnedLength: returns an autoreleased mutable buffer. */
    NSMutableData *mutableCopy = [[data mutableCopy] autorelease];
    return mutableCopy ? mutableCopy.mutableBytes : NULL;
}

@end
