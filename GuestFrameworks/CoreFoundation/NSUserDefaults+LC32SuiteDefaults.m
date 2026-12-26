// SPDX-License-Identifier: Apache-2.0
#import <Foundation/Foundation.h>
#import <LC32/LC32.h>
#import <objc/runtime.h>

#include <pthread.h>

/*
 * Route +[NSUserDefaults standardUserDefaults] through a per-app suite named
 * after the guest bundle identifier so emulated 32-bit titles do not share
 * one preference domain with the host app or with each other.
 *
 * Adapted from dai-1228/LiveExec32 (3ea9618, Apache-2.0). Compiled under MRC.
 */

static pthread_mutex_t LC32UserDefaultsDomainLock = PTHREAD_MUTEX_INITIALIZER;
static NSUserDefaults *LC32UserDefaultsSuiteInstance;
static NSUserDefaults *LC32UserDefaultsCustomInstance;

static NSUserDefaults *LC32SwapInUserDefaultsSuiteInstance(
        NSUserDefaults *created) {
    pthread_mutex_lock(&LC32UserDefaultsDomainLock);
    NSUserDefaults *winner = LC32UserDefaultsSuiteInstance;
    if(!winner) {
        LC32UserDefaultsSuiteInstance = created;
        winner = created;
        created = nil;
    }
    pthread_mutex_unlock(&LC32UserDefaultsDomainLock);
    [created release];
    return winner;
}

static void LC32RecordUserDefaultsCustomInstance(
        NSUserDefaults *instance) {
    [instance retain];
    pthread_mutex_lock(&LC32UserDefaultsDomainLock);
    NSUserDefaults *previous = LC32UserDefaultsCustomInstance;
    LC32UserDefaultsCustomInstance = instance;
    pthread_mutex_unlock(&LC32UserDefaultsDomainLock);
    [previous release];
}

static void LC32ClearUserDefaultsSharedInstances(void) {
    pthread_mutex_lock(&LC32UserDefaultsDomainLock);
    NSUserDefaults *suite = LC32UserDefaultsSuiteInstance;
    LC32UserDefaultsSuiteInstance = nil;
    NSUserDefaults *custom = LC32UserDefaultsCustomInstance;
    LC32UserDefaultsCustomInstance = nil;
    pthread_mutex_unlock(&LC32UserDefaultsDomainLock);
    [suite release];
    [custom release];
}

static void LC32ExchangeUserDefaultsClassMethod(
        Class cls, SEL original, SEL replacement) {
    Method originalMethod = class_getClassMethod(cls, original);
    Method replacementMethod = class_getClassMethod(cls, replacement);
    if(originalMethod && replacementMethod) {
        method_exchangeImplementations(originalMethod, replacementMethod);
    }
}

@implementation NSUserDefaults (LC32SuiteDefaults)

+ (void)load {
    LC32ExchangeUserDefaultsClassMethod(self,
        @selector(standardUserDefaults),
        @selector(lc32_standardUserDefaults));
    LC32ExchangeUserDefaultsClassMethod(self,
        @selector(setStandardUserDefaults:),
        @selector(lc32_setStandardUserDefaults:));
    LC32ExchangeUserDefaultsClassMethod(self,
        @selector(resetStandardUserDefaults),
        @selector(lc32_resetStandardUserDefaults));
}

+ (NSUserDefaults *)lc32_standardUserDefaults {
    pthread_mutex_lock(&LC32UserDefaultsDomainLock);
    NSUserDefaults *custom = LC32UserDefaultsCustomInstance;
    NSUserDefaults *cached = LC32UserDefaultsSuiteInstance;
    pthread_mutex_unlock(&LC32UserDefaultsDomainLock);
    if(custom) return custom;
    if(cached) return cached;

    NSString *domain = [[NSBundle mainBundle] bundleIdentifier];
    NSUserDefaults *suite = [domain length]
        ? [[NSUserDefaults alloc] initWithSuiteName:domain] : nil;
    if(suite) {
        return LC32SwapInUserDefaultsSuiteInstance(suite);
    }

    /* Fall back to host standard defaults when bundle identity is not yet
     * resolved. Forward the original selector explicitly because the
     * generated forwarder resolves its host selector from _cmd. */
    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(standardUserDefaults), NO);
    return LC32ReturnBorrowedGuestObject(LC32InvokeHostObjectSelector(
        self.host_self, selector, (uint64_t)0));
}

+ (void)lc32_setStandardUserDefaults:(NSUserDefaults *)instance {
    LC32RecordUserDefaultsCustomInstance(instance);

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(setStandardUserDefaults:), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector,
        [instance host_self], (uint64_t)0);
}

+ (void)lc32_resetStandardUserDefaults {
    LC32ClearUserDefaultsSharedInstances();

    static uint64_t hostSelector __attribute__((aligned(8)));
    const uint64_t selector = LC32CachedHostSelector(
        &hostSelector, @selector(resetStandardUserDefaults), NO);
    (void)LC32InvokeHostSelector(self.host_self, selector, (uint64_t)0);
}

@end
