#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <dlfcn.h>

static char LC32BundleLoadedKey;

static BOOL LC32ForwardHostBundleLoad(NSBundle *bundle, NSError **error) {
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(loadAndReturnError:), NO);
    uint64_t hostError = 0;
    const uint64_t ok = LC32InvokeHostSelector(
        bundle.host_self, selector,
        error ? LC32HostIndirectArgument(&hostError) : (uint64_t)0,
        (uint64_t)0);
    if(!ok && error) {
        *error = hostError
            ? LC32ReturnBorrowedGuestObject(LC32HostToGuestObject(hostError))
            : nil;
    }
    return ok != 0;
}

@implementation NSBundle (LC32Loading)

- (BOOL)load {
    return [self loadAndReturnError:NULL];
}

- (BOOL)loadAndReturnError:(NSError **)error {
    if(error) *error = nil;
    if(self == [NSBundle mainBundle]) {
        return YES;
    }

    @synchronized(self) {
        if(objc_getAssociatedObject(self, &LC32BundleLoadedKey)) {
            return YES;
        }

        NSString *executablePath = self.executablePath;
        const char *path = executablePath.length
            ? executablePath.fileSystemRepresentation
            : NULL;
        if(path && path[0] != '\0') {
            /*
             * Unity 5 and plugin-based apps call -[NSBundle load] /
             * -loadAndReturnError: expecting guest ARM32 symbols and ObjC
             * classes to become visible in guest dyld.  Load the guest image
             * with RTLD_LAZY | RTLD_GLOBAL and keep the handle open so
             * registered classes remain valid for the process lifetime.
             */
            void *handle = dlopen(path, RTLD_LAZY | RTLD_GLOBAL);
            if(handle) {
                objc_setAssociatedObject(self, &LC32BundleLoadedKey,
                    @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return YES;
            }

            const char *dlError = dlerror();
            if(LC32ForwardHostBundleLoad(self, error)) {
                objc_setAssociatedObject(self, &LC32BundleLoadedKey,
                    @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                return YES;
            }
            if(error && !*error) {
                NSString *message = dlError
                    ? [NSString stringWithUTF8String:dlError]
                    : @"Failed to load guest bundle executable";
                *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                             code:3587 /* NSExecutableLoadError */
                                         userInfo:@{
                    NSLocalizedDescriptionKey: message,
                    NSFilePathErrorKey: executablePath,
                }];
            }
            return NO;
        }

        if(LC32ForwardHostBundleLoad(self, error)) {
            objc_setAssociatedObject(self, &LC32BundleLoadedKey,
                @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return YES;
        }
        return NO;
    }
}

@end
