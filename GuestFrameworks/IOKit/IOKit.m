#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach.h>
#include <stdint.h>
#include <string.h>

#define LC32_IOKIT_EXPORT __attribute__((visibility("default")))

typedef mach_port_t io_object_t;
typedef io_object_t io_registry_entry_t;
typedef io_object_t io_service_t;
typedef io_object_t io_iterator_t;
typedef char io_name_t[128];
typedef char io_string_t[512];
typedef uint32_t IOOptionBits;

#ifndef LC32_IO_OBJECT_NULL
#define LC32_IO_OBJECT_NULL ((io_object_t)0)
#endif

#ifndef kIOReturnSuccess
#define kIOReturnSuccess ((kern_return_t)0)
#endif

#ifndef kIOReturnNotFound
#define kIOReturnNotFound ((kern_return_t)0xE00002F0U)
#endif

#ifndef kIOReturnBadArgument
#define kIOReturnBadArgument ((kern_return_t)0xE00002C2U)
#endif

#ifndef kIOReturnUnsupported
#define kIOReturnUnsupported ((kern_return_t)0xE00002C7U)
#endif

LC32_IOKIT_EXPORT const mach_port_t kIOMasterPortDefault = 0;

static CFMutableDictionaryRef LC32IOKitCreateMatchingDictionary(
        CFStringRef key, const char *name) {
    if (!name) return NULL;
    CFStringRef value = CFStringCreateWithCString(
        kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    if (!value) return NULL;
    CFMutableDictionaryRef dict = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0,
        &kCFTypeDictionaryKeyCallBacks,
        &kCFTypeDictionaryValueCallBacks);
    if (dict) {
        CFDictionarySetValue(dict, key, value);
    }
    CFRelease(value);
    return dict;
}

LC32_IOKIT_EXPORT
CFMutableDictionaryRef IOServiceMatching(const char *name) {
    return LC32IOKitCreateMatchingDictionary(CFSTR("IOProviderClass"), name);
}

LC32_IOKIT_EXPORT
CFMutableDictionaryRef IOServiceNameMatching(const char *name) {
    return LC32IOKitCreateMatchingDictionary(CFSTR("IONameMatch"), name);
}

LC32_IOKIT_EXPORT
io_service_t IOServiceGetMatchingService(mach_port_t masterPort,
                                         CFDictionaryRef matching) {
    (void)masterPort;
    if (matching) CFRelease(matching);
    return LC32_IO_OBJECT_NULL;
}

LC32_IOKIT_EXPORT
kern_return_t IOServiceGetMatchingServices(mach_port_t masterPort,
                                           CFDictionaryRef matching,
                                           io_iterator_t *existing) {
    (void)masterPort;
    if (matching) CFRelease(matching);
    if (existing) *existing = LC32_IO_OBJECT_NULL;
    return KERN_SUCCESS;
}

LC32_IOKIT_EXPORT
io_registry_entry_t IORegistryEntryFromPath(mach_port_t masterPort,
                                            const io_string_t path) {
    (void)masterPort;
    (void)path;
    return LC32_IO_OBJECT_NULL;
}

LC32_IOKIT_EXPORT
CFTypeRef IORegistryEntryCreateCFProperty(io_registry_entry_t entry,
                                          CFStringRef key,
                                          CFAllocatorRef allocator,
                                          IOOptionBits options) {
    (void)entry;
    (void)key;
    (void)allocator;
    (void)options;
    return NULL;
}

LC32_IOKIT_EXPORT
kern_return_t IORegistryEntryCreateCFProperties(
        io_registry_entry_t entry,
        CFMutableDictionaryRef *properties,
        CFAllocatorRef allocator,
        IOOptionBits options) {
    (void)entry;
    (void)allocator;
    (void)options;
    if (properties) *properties = NULL;
    return kIOReturnNotFound;
}

LC32_IOKIT_EXPORT
kern_return_t IORegistryEntryGetParentEntry(io_registry_entry_t entry,
                                            const io_name_t plane,
                                            io_registry_entry_t *parent) {
    (void)entry;
    (void)plane;
    if (parent) *parent = LC32_IO_OBJECT_NULL;
    return kIOReturnNotFound;
}

LC32_IOKIT_EXPORT
kern_return_t IORegistryEntryGetName(io_registry_entry_t entry,
                                     io_name_t name) {
    (void)entry;
    if (name) name[0] = '\0';
    return kIOReturnNotFound;
}

LC32_IOKIT_EXPORT
io_object_t IOIteratorNext(io_iterator_t iterator) {
    (void)iterator;
    return LC32_IO_OBJECT_NULL;
}

LC32_IOKIT_EXPORT
void IOIteratorReset(io_iterator_t iterator) {
    (void)iterator;
}

LC32_IOKIT_EXPORT
boolean_t IOIteratorIsValid(io_iterator_t iterator) {
    (void)iterator;
    return FALSE;
}

LC32_IOKIT_EXPORT
kern_return_t IOObjectRetain(io_object_t object) {
    (void)object;
    return KERN_SUCCESS;
}

LC32_IOKIT_EXPORT
kern_return_t IOObjectRelease(io_object_t object) {
    (void)object;
    return KERN_SUCCESS;
}
