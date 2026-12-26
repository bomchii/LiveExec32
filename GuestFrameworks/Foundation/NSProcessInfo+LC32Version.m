// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>

#include <errno.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static BOOL LC32ParseGuestIOSVersion(const char *raw,
                                     NSOperatingSystemVersion *outVersion) {
    if(!raw || !raw[0] || !outVersion) return NO;
    NSInteger parts[3] = {0, 0, 0};
    const char *cursor = raw;
    for(int index = 0; index < 3; ++index) {
        if(*cursor < '0' || *cursor > '9') return NO;
        errno = 0;
        char *end = NULL;
        const long value = strtol(cursor, &end, 10);
        if(errno != 0 || end == cursor || value < 0 || value > 999) {
            return NO;
        }
        if(index == 0 && value < 1) return NO;
        parts[index] = (NSInteger)value;
        cursor = end;
        if(*cursor == '\0') {
            outVersion->majorVersion = parts[0];
            outVersion->minorVersion = parts[1];
            outVersion->patchVersion = parts[2];
            return YES;
        }
        if(*cursor != '.') return NO;
        ++cursor;
    }
    return NO;
}

@implementation NSProcessInfo (LC32Version)

- (NSOperatingSystemVersion)operatingSystemVersion {
    const char *env = getenv("LC32_IOS_VERSION");
    if(env && strcmp(env, "host") == 0) {
        // Host NSOperatingSystemVersion contains three 64-bit NSInteger fields.
        struct {
            int64_t majorVersion;
            int64_t minorVersion;
            int64_t patchVersion;
        } hostVersion = {0, 0, 0};
        static uint64_t hostSelector __attribute__((aligned(8)));
        const uint64_t selector = LC32CachedHostSelector(
            &hostSelector, @selector(operatingSystemVersion), YES);
        LC32InvokeHostSelector(self.host_self, selector,
            &hostVersion, sizeof(hostVersion), (uint64_t)0);
        NSOperatingSystemVersion result = {
            (NSInteger)hostVersion.majorVersion,
            (NSInteger)hostVersion.minorVersion,
            (NSInteger)hostVersion.patchVersion,
        };
        return result;
    }

    NSOperatingSystemVersion version = {10, 3, 3};
    if(env && env[0]) {
        NSOperatingSystemVersion parsed = {0, 0, 0};
        if(LC32ParseGuestIOSVersion(env, &parsed)) {
            version = parsed;
        }
    }
    return version;
}

- (BOOL)isOperatingSystemAtLeastVersion:(NSOperatingSystemVersion)version {
    NSOperatingSystemVersion current = self.operatingSystemVersion;
    if(current.majorVersion != version.majorVersion) {
        return current.majorVersion > version.majorVersion;
    }
    if(current.minorVersion != version.minorVersion) {
        return current.minorVersion > version.minorVersion;
    }
    return current.patchVersion >= version.patchVersion;
}

- (unsigned long long)physicalMemory {
    static const unsigned long long kDefaultMemoryBytes = 0x40000000ULL;
    // Cap at 2047 MiB to avoid 32-bit signed/unsigned wraparound (4096 -> 0, 2048 -> negative).
    static const long kMaxMemoryLimitMB = 2047L;
    const char *env = getenv("LC32_MEMORY_LIMIT_MB");
    if(env && env[0]) {
        errno = 0;
        char *end = NULL;
        const long megabytes = strtol(env, &end, 10);
        if(errno == 0 && end != env && *end == '\0' && megabytes > 0) {
            const long clamped = megabytes > kMaxMemoryLimitMB
                ? kMaxMemoryLimitMB
                : megabytes;
            return (unsigned long long)clamped * 1024ULL * 1024ULL;
        }
    }
    return kDefaultMemoryBytes;
}

@end
