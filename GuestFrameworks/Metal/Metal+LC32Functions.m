#import <Metal/Metal.h>
#import <LC32/LC32.h>

#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t LC32MetalDefaultDeviceOnce = PTHREAD_ONCE_INIT;
static uint64_t LC32MetalDefaultDeviceAddress;

static void LC32ResolveMetalDefaultDevice(void) {
    if(!LC32LoadHostFramework("Metal")) return;
    LC32MetalDefaultDeviceAddress = LC32Dlsym(
        "LC32_Metal_MTLCreateSystemDefaultDevice", YES);
}

id<MTLDevice> MTLCreateSystemDefaultDevice(void) {
    const char *disable = getenv("LC32_DISABLE_METAL");
    if(disable && disable[0] != '\0' && strcmp(disable, "0") != 0) {
        return nil;
    }

    pthread_once(&LC32MetalDefaultDeviceOnce,
        LC32ResolveMetalDefaultDevice);
    if(!LC32MetalDefaultDeviceAddress) return nil;

    return (id<MTLDevice>)(uintptr_t)LC32InvokeHostCRet32(
        LC32MetalDefaultDeviceAddress);
}
