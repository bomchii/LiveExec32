#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

/*
 * NSMethodSignature's -getArgumentTypeAtIndex: and -methodReturnType return
 * raw C string pointers owned by the host object on ARM64. Copy each type
 * string into guest-owned storage associated with the signature so callers
 * can safely dereference the returned const char * inside ARM32 guest code.
 * Compiled under MRC.
 */

@interface LC32MethodSignatureTypeCache : LC32GuestBuffer {
@public
    char *returnType;
    NSMutableDictionary *argumentTypes;
}
@end

@implementation LC32MethodSignatureTypeCache

- (instancetype)init {
    self = [super init];
    if(self) {
        argumentTypes = [[NSMutableDictionary alloc] init];
    }
    return self;
}

- (void)dealloc {
    free(returnType);
    returnType = NULL;
    [argumentTypes release];
    argumentTypes = nil;
    [super dealloc];
}

@end

static const void *kLC32MethodSignatureTypeCacheKey =
    &kLC32MethodSignatureTypeCacheKey;

static LC32MethodSignatureTypeCache *LC32GetTypeCache(
        NSMethodSignature *signature) {
    LC32MethodSignatureTypeCache *cache = objc_getAssociatedObject(
        signature, kLC32MethodSignatureTypeCacheKey);
    if(!cache) {
        cache = [[LC32MethodSignatureTypeCache alloc] init];
        objc_setAssociatedObject(signature, kLC32MethodSignatureTypeCacheKey,
            cache, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [cache release];
    }
    return cache;
}

static char *LC32CopyHostTypeEncoding(uint64_t hostCString) {
    if(!hostCString) return NULL;
    const uint32_t required = LC32CopyHostCString(hostCString, NULL, 0);
    if(!required) return NULL;
    char *buffer = malloc(required);
    if(!buffer) return NULL;
    if(LC32CopyHostCString(hostCString, buffer, required) != required) {
        free(buffer);
        return NULL;
    }
    return buffer;
}

@implementation NSMethodSignature (LC32Types)

- (const char *)getArgumentTypeAtIndex:(NSUInteger)idx {
    @synchronized(self) {
        LC32MethodSignatureTypeCache *cache = LC32GetTypeCache(self);
        NSNumber *key = @(idx);
        NSData *cached = [cache->argumentTypes objectForKey:key];
        if(cached) {
            return (const char *)cached.bytes;
        }

        static uint64_t hostSelector __attribute__((aligned(8)));
        const uint64_t selector = LC32CachedHostSelector(
            &hostSelector, _cmd, NO);
        const uint64_t hostType = LC32InvokeHostSelector(
            self.host_self, selector, (uint64_t)idx, (uint64_t)0);
        char *copied = LC32CopyHostTypeEncoding(hostType);
        if(!copied) return "";
        NSData *stored = [[NSData alloc] initWithBytesNoCopy:copied
                                                      length:strlen(copied) + 1
                                                freeWhenDone:YES];
        if(!stored) {
            free(copied);
            return "";
        }
        [cache->argumentTypes setObject:stored forKey:key];
        [stored release];
        return (const char *)stored.bytes;
    }
}

- (const char *)methodReturnType {
    @synchronized(self) {
        LC32MethodSignatureTypeCache *cache = LC32GetTypeCache(self);
        if(cache->returnType) {
            return cache->returnType;
        }

        static uint64_t hostSelector __attribute__((aligned(8)));
        const uint64_t selector = LC32CachedHostSelector(
            &hostSelector, _cmd, NO);
        const uint64_t hostType = LC32InvokeHostSelector(
            self.host_self, selector, (uint64_t)0);
        char *copied = LC32CopyHostTypeEncoding(hostType);
        if(!copied) return "";
        cache->returnType = copied;
        return cache->returnType;
    }
}

@end
