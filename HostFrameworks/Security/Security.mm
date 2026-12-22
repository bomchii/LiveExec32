@import Foundation;
@import Security;

#include "bridge.h"
#include "../../GuestFrameworks/Security/LC32SecurityBridge.h"

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>

extern "C" CFDictionaryRef SecTrustCopyInfo(SecTrustRef trust)
    __attribute__((weak_import));

namespace {

static_assert(sizeof(LC32SecurityCall) == 32,
              "Security bridge ABI must remain ARM32-compatible");
static_assert(offsetof(LC32SecurityCall, slots) == 16,
              "Security bridge slot offset changed");

bool ReadSecurityCall(u32 guestAddress, LC32SecurityCall &call) {
    if(!guestAddress ||
       static_cast<uint64_t>(guestAddress) + sizeof(call) >
           static_cast<uint64_t>(UINT32_MAX) + 1 ||
       Dynarmic_mem_1read(guestAddress, sizeof(call),
           reinterpret_cast<char *>(&call)) != 0) {
        return false;
    }
    return call.version == LC32SecurityABIVersion &&
        call.slotCount <= LC32SecurityMaxSlots && call.reserved == 0;
}

bool WriteSecurityStatus(u32 guestAddress, OSStatus status) {
    const uint64_t statusAddress = static_cast<uint64_t>(guestAddress) +
        offsetof(LC32SecurityCall, status);
    if(statusAddress + sizeof(int32_t) >
       static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    int32_t value = status;
    return Dynarmic_mem_1write(static_cast<u32>(statusAddress),
        sizeof(value), reinterpret_cast<char *>(&value)) == 0;
}

bool RequireSlots(const LC32SecurityCall &call, uint32_t count) {
    return call.slotCount == count;
}

template<typename T>
T SlotHostObject(const LC32SecurityCall &call, size_t index) {
    return reinterpret_cast<T>(
        static_cast<uintptr_t>(call.slots[index]));
}

class SecurityHostCallQuiescence {
public:
    SecurityHostCallQuiescence()
        : active(Dynarmic_guest_host_call_quiescence_begin()) {}

    ~SecurityHostCallQuiescence() {
        if(active) Dynarmic_guest_host_call_quiescence_end();
    }

    SecurityHostCallQuiescence(const SecurityHostCallQuiescence &) = delete;
    SecurityHostCallQuiescence &operator=(
        const SecurityHostCallQuiescence &) = delete;

private:
    bool active;
};

bool LC32UseHostKeychain() {
    const char *env = getenv("LC32_USE_HOST_KEYCHAIN");
    return env && env[0] != '\0' && strcmp(env, "0") != 0;
}

CFTypeRef LC32RetainCFObject(id obj) {
    if(!obj) return nullptr;
#if __has_feature(objc_arc)
    return (__bridge_retained CFTypeRef)obj;
#else
    return CFRetain((__bridge CFTypeRef)obj);
#endif
}

NSString *LC32KeychainGuestHome() {
    const char *guestHome = getenv("LC32_GUEST_HOME");
    if(guestHome && guestHome[0] != '\0') {
        return [NSString stringWithUTF8String:guestHome];
    }
    const char *home = getenv("HOME");
    if(home && home[0] != '\0') {
        return [NSString stringWithUTF8String:home];
    }
    return NSHomeDirectory();
}

NSString *LC32KeychainFilePath() {
    NSString *home = LC32KeychainGuestHome();
    if(!home || home.length == 0) return nil;
    NSString *prefsDir =
        [home stringByAppendingPathComponent:@"Library/Preferences"];
    return [prefsDir stringByAppendingPathComponent:@".lc32_keychain.plist"];
}

NSString *LC32KeychainAppScope() {
    const char *guestExec = getenv("LC32_GUEST_EXECUTABLE");
    if(guestExec && guestExec[0] != '\0') {
        NSString *execPath = [NSString stringWithUTF8String:guestExec];
        NSBundle *bundle = [NSBundle bundleWithPath:
            execPath.stringByDeletingLastPathComponent];
        NSString *bundleID = bundle.bundleIdentifier;
        if(bundleID && bundleID.length > 0) {
            return [NSString stringWithFormat:@"bid:%@", bundleID];
        }
        return [NSString stringWithFormat:@"exec:%@",
            [execPath stringByStandardizingPath]];
    }
    NSString *mainID = NSBundle.mainBundle.bundleIdentifier;
    if(mainID && mainID.length > 0) {
        return [NSString stringWithFormat:@"bid:%@", mainID];
    }
    return @"default";
}

BOOL LC32IsKeychainControlKey(NSString *key) {
    if(!key) return YES;
    static NSSet<NSString *> *sControlKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sControlKeys = [[NSSet alloc] initWithObjects:
            (__bridge NSString *)kSecAttrAccessGroup,
            (__bridge NSString *)kSecAttrAccessControl,
            (__bridge NSString *)kSecReturnData,
            (__bridge NSString *)kSecReturnAttributes,
            (__bridge NSString *)kSecReturnRef,
            (__bridge NSString *)kSecReturnPersistentRef,
            (__bridge NSString *)kSecMatchLimit,
            (__bridge NSString *)kSecMatchCaseInsensitive,
            (__bridge NSString *)kSecMatchPolicy,
            (__bridge NSString *)kSecMatchIssuers,
            (__bridge NSString *)kSecMatchEmailAddressIfPresent,
            (__bridge NSString *)kSecMatchSubjectContains,
            (__bridge NSString *)kSecMatchTrustedOnly,
            (__bridge NSString *)kSecMatchValidOnDate,
            @"m_SearchList",
            (__bridge NSString *)kSecMatchItemList,
            @"u_NoAuthUI",
            @"u_OpPrompt",
            @"u_AuthUI",
            @"u_AuthCtx",
            @"u_ItemList",
            nil];
    });
    return [sControlKeys containsObject:key];
}

id LC32SanitizePlistValue(id value) {
    if(!value) return nil;
    if([value isKindOfClass:[NSString class]] ||
       [value isKindOfClass:[NSData class]] ||
       [value isKindOfClass:[NSNumber class]] ||
       [value isKindOfClass:[NSDate class]]) {
        return [value copy];
    }
    if([value isKindOfClass:[NSArray class]]) {
        NSMutableArray *sanitized = [NSMutableArray array];
        for(id element in (NSArray *)value) {
            id clean = LC32SanitizePlistValue(element);
            if(clean) {
                [sanitized addObject:clean];
#if !__has_feature(objc_arc)
                [clean release];
#endif
            }
        }
        return [sanitized copy];
    }
    if([value isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *sanitized = [NSMutableDictionary dictionary];
        for(id key in (NSDictionary *)value) {
            if(![key isKindOfClass:[NSString class]]) continue;
            id clean = LC32SanitizePlistValue(((NSDictionary *)value)[key]);
            if(clean) {
                sanitized[key] = clean;
#if !__has_feature(objc_arc)
                [clean release];
#endif
            }
        }
        return [sanitized copy];
    }
    return nil;
}

NSMutableDictionary *LC32SanitizeItemDictionary(NSDictionary *source) {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    if(!source) return result;
    for(id rawKey in source) {
        if(![rawKey isKindOfClass:[NSString class]]) continue;
        NSString *key = (NSString *)rawKey;
        if(LC32IsKeychainControlKey(key)) continue;
        if([key isEqualToString:(__bridge NSString *)kSecAttrSynchronizable]) {
            id val = source[key];
            if([val isKindOfClass:[NSString class]] &&
               [(NSString *)val isEqualToString:
                   (__bridge NSString *)kSecAttrSynchronizableAny]) {
                continue;
            }
        }
        id clean = LC32SanitizePlistValue(source[key]);
        if(clean) {
            result[key] = clean;
#if !__has_feature(objc_arc)
            [clean release];
#endif
        }
    }
    return result;
}

NSDictionary *LC32BuildMatchCriteria(NSDictionary *query) {
    NSMutableDictionary *criteria = LC32SanitizeItemDictionary(query);
    [criteria removeObjectForKey:(__bridge NSString *)kSecValueData];
    [criteria removeObjectForKey:(__bridge NSString *)kSecValueRef];
    [criteria removeObjectForKey:(__bridge NSString *)kSecValuePersistentRef];
    return criteria;
}

BOOL LC32ValuesEqual(id a, id b) {
    if(a == b) return YES;
    if(!a || !b) return NO;
    return [a isEqual:b];
}

NSArray<NSString *> *LC32PrimaryKeyAttributesForClass(NSString *secClass) {
    if([secClass isEqualToString:(__bridge NSString *)kSecClassGenericPassword]) {
        return @[
            (__bridge NSString *)kSecAttrService,
            (__bridge NSString *)kSecAttrAccount,
        ];
    }
    if([secClass isEqualToString:(__bridge NSString *)kSecClassInternetPassword]) {
        return @[
            (__bridge NSString *)kSecAttrAccount,
            (__bridge NSString *)kSecAttrServer,
            (__bridge NSString *)kSecAttrProtocol,
            (__bridge NSString *)kSecAttrAuthenticationType,
            (__bridge NSString *)kSecAttrPort,
            (__bridge NSString *)kSecAttrPath,
            (__bridge NSString *)kSecAttrSecurityDomain,
        ];
    }
    if([secClass isEqualToString:(__bridge NSString *)kSecClassKey]) {
        return @[
            (__bridge NSString *)kSecAttrApplicationLabel,
            (__bridge NSString *)kSecAttrApplicationTag,
            (__bridge NSString *)kSecAttrKeyType,
            (__bridge NSString *)kSecAttrKeySizeInBits,
            (__bridge NSString *)kSecAttrEffectiveKeySize,
            (__bridge NSString *)kSecAttrKeyClass,
        ];
    }
    if([secClass isEqualToString:(__bridge NSString *)kSecClassCertificate]) {
        return @[
            (__bridge NSString *)kSecAttrCertificateType,
            (__bridge NSString *)kSecAttrIssuer,
            (__bridge NSString *)kSecAttrSerialNumber,
        ];
    }
    if([secClass isEqualToString:(__bridge NSString *)kSecClassIdentity]) {
        return @[
            (__bridge NSString *)kSecAttrLabel,
            (__bridge NSString *)kSecAttrApplicationLabel,
            (__bridge NSString *)kSecAttrApplicationTag,
        ];
    }
    return @[];
}

BOOL LC32ItemsHaveSamePrimaryKey(NSDictionary *a, NSDictionary *b) {
    NSString *classKey = (__bridge NSString *)kSecClass;
    NSString *classA = a[classKey];
    NSString *classB = b[classKey];
    if(!LC32ValuesEqual(classA, classB)) return NO;
    NSArray<NSString *> *keys = LC32PrimaryKeyAttributesForClass(classA);
    for(NSString *key in keys) {
        if(!LC32ValuesEqual(a[key], b[key])) return NO;
    }
    return YES;
}

BOOL LC32ItemMatchesCriteria(NSDictionary *item, NSDictionary *criteria) {
    for(NSString *key in criteria) {
        if(!LC32ValuesEqual(item[key], criteria[key])) return NO;
    }
    return YES;
}

NSData *LC32MakePersistentRef(NSDictionary *item) {
    NSString *classKey = (__bridge NSString *)kSecClass;
    NSString *secClass = item[classKey];
    if(!secClass) return nil;
    NSMutableDictionary *refDict = [NSMutableDictionary dictionary];
    refDict[classKey] = secClass;
    for(NSString *key in LC32PrimaryKeyAttributesForClass(secClass)) {
        if(item[key]) refDict[key] = item[key];
    }
    return [NSPropertyListSerialization
        dataWithPropertyList:refDict
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:nil];
}

NSDictionary *LC32DecodePersistentRef(NSData *refData) {
    if(!refData || refData.length == 0) return nil;
    id parsed = [NSPropertyListSerialization
        propertyListWithData:refData
                     options:NSPropertyListImmutable
                      format:NULL
                       error:NULL];
    return [parsed isKindOfClass:[NSDictionary class]]
        ? (NSDictionary *)parsed : nil;
}

id LC32FormatKeychainResult(NSDictionary *item, NSDictionary *query) {
    if(!item || !query) return nil;
    BOOL returnData = [query[(__bridge NSString *)kSecReturnData] boolValue];
    BOOL returnAttributes =
        [query[(__bridge NSString *)kSecReturnAttributes] boolValue];
    BOOL returnRef = [query[(__bridge NSString *)kSecReturnRef] boolValue];
    BOOL returnPersistentRef =
        [query[(__bridge NSString *)kSecReturnPersistentRef] boolValue];

    if(returnData && !returnAttributes && !returnRef && !returnPersistentRef) {
        id data = item[(__bridge NSString *)kSecValueData];
        if([data isKindOfClass:[NSData class]]) {
            return [[data copy] autorelease];
        }
        return [NSData data];
    }
    if(returnPersistentRef && !returnAttributes && !returnData && !returnRef) {
        return LC32MakePersistentRef(item);
    }
    if(returnAttributes || returnRef || returnPersistentRef) {
        NSMutableDictionary *out =
            [NSMutableDictionary dictionaryWithDictionary:item];
        if(!returnData) {
            [out removeObjectForKey:(__bridge NSString *)kSecValueData];
        }
        return [[out copy] autorelease];
    }
    return nil;
}

std::mutex &LC32KeychainMutex() {
    static std::mutex sMutex;
    return sMutex;
}

NSMutableDictionary *LC32LoadRootLocked(NSString *filePath) {
    static NSMutableDictionary *sStoresByPath = nil;
    if(!sStoresByPath) {
        sStoresByPath = [[NSMutableDictionary alloc] init];
    }
    NSMutableDictionary *root = sStoresByPath[filePath];
    if(root) return root;

    NSData *data = [NSData dataWithContentsOfFile:filePath];
    if(data.length > 0) {
        id parsed = [NSPropertyListSerialization
            propertyListWithData:data
                         options:NSPropertyListMutableContainersAndLeaves
                          format:NULL
                           error:NULL];
        if([parsed isKindOfClass:[NSMutableDictionary class]] &&
           [parsed[@"scopes"] isKindOfClass:[NSMutableDictionary class]]) {
            root = parsed;
        }
    }
    if(!root) {
        root = [NSMutableDictionary dictionaryWithObjectsAndKeys:
            @1, @"version",
            [NSMutableDictionary dictionary], @"scopes",
            nil];
    }
    sStoresByPath[filePath] = root;
    return root;
}

NSMutableArray *LC32ScopeItemsLocked(NSString *filePath, NSString *scope) {
    NSMutableDictionary *root = LC32LoadRootLocked(filePath);
    NSMutableDictionary *scopes = root[@"scopes"];
    NSMutableArray *items = scopes[scope];
    if(![items isKindOfClass:[NSMutableArray class]]) {
        items = [NSMutableArray array];
        scopes[scope] = items;
    }
    return items;
}

BOOL LC32PersistRootLocked(NSString *filePath) {
    if(!filePath || filePath.length == 0) return NO;
    NSString *dir = filePath.stringByDeletingLastPathComponent;
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dir
        withIntermediateDirectories:YES
                         attributes:nil
                              error:nil];
    NSMutableDictionary *root = LC32LoadRootLocked(filePath);
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization
        dataWithPropertyList:root
                      format:NSPropertyListBinaryFormat_v1_0
                     options:0
                       error:&error];
    if(!data || error) return NO;
    return [data writeToFile:filePath options:NSDataWritingAtomic error:nil];
}

NSDictionary *LC32EffectiveQueryCriteria(NSDictionary *query) {
    id persistentRef = query[(__bridge NSString *)kSecValuePersistentRef];
    if([persistentRef isKindOfClass:[NSData class]]) {
        NSDictionary *decoded = LC32DecodePersistentRef((NSData *)persistentRef);
        if(decoded) {
            NSMutableDictionary *merged =
                [NSMutableDictionary dictionaryWithDictionary:
                    LC32BuildMatchCriteria(query)];
            [merged addEntriesFromDictionary:decoded];
            return merged;
        }
    }
    return LC32BuildMatchCriteria(query);
}

OSStatus LocalItemAdd(CFDictionaryRef attributesRef, CFTypeRef *result) {
    if(!attributesRef) return errSecParam;
    NSDictionary *attributes = (__bridge NSDictionary *)attributesRef;
    NSMutableDictionary *item = LC32SanitizeItemDictionary(attributes);
    if(!item[(__bridge NSString *)kSecClass]) {
        return errSecParam;
    }

    NSString *filePath = LC32KeychainFilePath();
    NSString *scope = LC32KeychainAppScope();
    if(!filePath) return errSecIO;

    std::lock_guard<std::mutex> lock(LC32KeychainMutex());
    NSMutableArray *items = LC32ScopeItemsLocked(filePath, scope);
    for(id existing in items) {
        if([existing isKindOfClass:[NSDictionary class]] &&
           LC32ItemsHaveSamePrimaryKey((NSDictionary *)existing, item)) {
            return errSecDuplicateItem;
        }
    }

    NSDate *now = [NSDate date];
    if(!item[(__bridge NSString *)kSecAttrCreationDate]) {
        item[(__bridge NSString *)kSecAttrCreationDate] = now;
    }
    if(!item[(__bridge NSString *)kSecAttrModificationDate]) {
        item[(__bridge NSString *)kSecAttrModificationDate] = now;
    }
    [items addObject:item];
    if(!LC32PersistRootLocked(filePath)) {
        [items removeLastObject];
        return errSecIO;
    }

    if(result) {
        id formatted = LC32FormatKeychainResult(item, attributes);
        *result = LC32RetainCFObject(formatted);
    }
    return errSecSuccess;
}

OSStatus LocalItemCopyMatching(CFDictionaryRef queryRef, CFTypeRef *result) {
    if(!queryRef) return errSecParam;
    NSDictionary *query = (__bridge NSDictionary *)queryRef;
    NSDictionary *criteria = LC32EffectiveQueryCriteria(query);
    if(!criteria[(__bridge NSString *)kSecClass]) {
        return errSecParam;
    }

    NSString *filePath = LC32KeychainFilePath();
    NSString *scope = LC32KeychainAppScope();
    if(!filePath) return errSecItemNotFound;

    BOOL matchAll = [query[(__bridge NSString *)kSecMatchLimit]
        isEqual:(__bridge id)kSecMatchLimitAll];

    std::lock_guard<std::mutex> lock(LC32KeychainMutex());
    NSMutableArray *items = LC32ScopeItemsLocked(filePath, scope);
    NSMutableArray *matches = [NSMutableArray array];
    for(id candidate in items) {
        if([candidate isKindOfClass:[NSDictionary class]] &&
           LC32ItemMatchesCriteria((NSDictionary *)candidate, criteria)) {
            [matches addObject:candidate];
            if(!matchAll) break;
        }
    }
    if(matches.count == 0) {
        return errSecItemNotFound;
    }

    if(result) {
        if(matchAll) {
            NSMutableArray *formattedItems = [NSMutableArray array];
            for(NSDictionary *match in matches) {
                id formatted = LC32FormatKeychainResult(match, query);
                if(formatted) [formattedItems addObject:formatted];
            }
            *result = formattedItems.count > 0
                ? LC32RetainCFObject([[formattedItems copy] autorelease])
                : nullptr;
        } else {
            id formatted = LC32FormatKeychainResult(matches[0], query);
            *result = LC32RetainCFObject(formatted);
        }
    }
    return errSecSuccess;
}

OSStatus LocalItemUpdate(CFDictionaryRef queryRef,
                         CFDictionaryRef attributesRef) {
    if(!queryRef || !attributesRef) return errSecParam;
    NSDictionary *query = (__bridge NSDictionary *)queryRef;
    NSDictionary *criteria = LC32EffectiveQueryCriteria(query);
    if(!criteria[(__bridge NSString *)kSecClass]) {
        return errSecParam;
    }
    NSMutableDictionary *updates =
        LC32SanitizeItemDictionary((__bridge NSDictionary *)attributesRef);

    NSString *filePath = LC32KeychainFilePath();
    NSString *scope = LC32KeychainAppScope();
    if(!filePath) return errSecItemNotFound;

    std::lock_guard<std::mutex> lock(LC32KeychainMutex());
    NSMutableArray *items = LC32ScopeItemsLocked(filePath, scope);
    BOOL updatedAny = NO;
    NSDate *now = [NSDate date];
    for(NSUInteger i = 0; i < items.count; ++i) {
        id candidate = items[i];
        if(![candidate isKindOfClass:[NSDictionary class]]) continue;
        if(!LC32ItemMatchesCriteria((NSDictionary *)candidate, criteria)) {
            continue;
        }
        NSMutableDictionary *replacement =
            [NSMutableDictionary dictionaryWithDictionary:
                (NSDictionary *)candidate];
        [replacement addEntriesFromDictionary:updates];
        replacement[(__bridge NSString *)kSecAttrModificationDate] = now;
        items[i] = replacement;
        updatedAny = YES;
    }
    if(!updatedAny) return errSecItemNotFound;
    if(!LC32PersistRootLocked(filePath)) return errSecIO;
    return errSecSuccess;
}

OSStatus LocalItemDelete(CFDictionaryRef queryRef) {
    if(!queryRef) return errSecParam;
    NSDictionary *query = (__bridge NSDictionary *)queryRef;
    NSDictionary *criteria = LC32EffectiveQueryCriteria(query);
    if(!criteria[(__bridge NSString *)kSecClass]) {
        return errSecParam;
    }

    NSString *filePath = LC32KeychainFilePath();
    NSString *scope = LC32KeychainAppScope();
    if(!filePath) return errSecItemNotFound;

    std::lock_guard<std::mutex> lock(LC32KeychainMutex());
    NSMutableArray *items = LC32ScopeItemsLocked(filePath, scope);
    NSMutableIndexSet *toRemove = [NSMutableIndexSet indexSet];
    for(NSUInteger i = 0; i < items.count; ++i) {
        id candidate = items[i];
        if([candidate isKindOfClass:[NSDictionary class]] &&
           LC32ItemMatchesCriteria((NSDictionary *)candidate, criteria)) {
            [toRemove addIndex:i];
        }
    }
    if(toRemove.count == 0) return errSecItemNotFound;
    [items removeObjectsAtIndexes:toRemove];
    if(!LC32PersistRootLocked(filePath)) return errSecIO;
    return errSecSuccess;
}

OSStatus CallItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if(!LC32UseHostKeychain()) return LocalItemAdd(attributes, result);
    SecurityHostCallQuiescence quiescence;
    return SecItemAdd(attributes, result);
}

OSStatus CallItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if(!LC32UseHostKeychain()) return LocalItemCopyMatching(query, result);
    SecurityHostCallQuiescence quiescence;
    return SecItemCopyMatching(query, result);
}

OSStatus CallItemDelete(CFDictionaryRef query) {
    if(!LC32UseHostKeychain()) return LocalItemDelete(query);
    SecurityHostCallQuiescence quiescence;
    return SecItemDelete(query);
}

OSStatus CallItemUpdate(CFDictionaryRef query,
                        CFDictionaryRef attributes) {
    if(!LC32UseHostKeychain()) return LocalItemUpdate(query, attributes);
    SecurityHostCallQuiescence quiescence;
    return SecItemUpdate(query, attributes);
}

CFDictionaryRef CallTrustCopyInfo(SecTrustRef trust) {
    SecurityHostCallQuiescence quiescence;
    return SecTrustCopyInfo(trust);
}

u32 FinishOwnedResult(OSStatus &status, CFTypeRef nativeResult) {
    if(status != errSecSuccess) {
        if(nativeResult) CFRelease(nativeResult);
        return 0;
    }
    if(!nativeResult) return 0;

    const u32 guestResult =
        LC32GuestObjectForOwnedHostObject(nativeResult);
    if(!guestResult) status = errSecAllocate;
    return guestResult;
}

} // namespace

__BEGIN_DECLS

u32 LC32_Security_Dispatch(u32 opcodeValue, u32 guestCall, u32) {
    LC32SecurityCall call = {};
    if(!ReadSecurityCall(guestCall, call)) return 0;

    OSStatus status = errSecParam;
    u32 guestResult = 0;
    @autoreleasepool {
        switch(static_cast<LC32SecurityOpcode>(opcodeValue)) {
            case LC32SecurityOpItemAdd: {
                if(!RequireSlots(call, 2)) break;
                CFTypeRef nativeResult = nullptr;
                status = CallItemAdd(
                    SlotHostObject<CFDictionaryRef>(call, 0),
                    call.slots[1] ? &nativeResult : nullptr);
                guestResult = FinishOwnedResult(status, nativeResult);
                break;
            }
            case LC32SecurityOpItemCopyMatching: {
                if(!RequireSlots(call, 2)) break;
                CFTypeRef nativeResult = nullptr;
                status = CallItemCopyMatching(
                    SlotHostObject<CFDictionaryRef>(call, 0),
                    call.slots[1] ? &nativeResult : nullptr);
                guestResult = FinishOwnedResult(status, nativeResult);
                break;
            }
            case LC32SecurityOpItemDelete:
                if(RequireSlots(call, 1)) {
                    status = CallItemDelete(
                        SlotHostObject<CFDictionaryRef>(call, 0));
                }
                break;
            case LC32SecurityOpItemUpdate:
                if(RequireSlots(call, 2)) {
                    status = CallItemUpdate(
                        SlotHostObject<CFDictionaryRef>(call, 0),
                        SlotHostObject<CFDictionaryRef>(call, 1));
                }
                break;
            case LC32SecurityOpTrustCopyInfo: {
                if(!RequireSlots(call, 1)) break;
                if(!SecTrustCopyInfo) {
                    status = errSecUnimplemented;
                    break;
                }
                status = errSecSuccess;
                CFDictionaryRef nativeResult = CallTrustCopyInfo(
                    SlotHostObject<SecTrustRef>(call, 0));
                guestResult = FinishOwnedResult(status, nativeResult);
                break;
            }
        }
    }

    /*
     * If this write unexpectedly fails, the guest-side call retains its
     * initialized errSecUnimplemented status and releases guestResult before
     * returning.  That keeps the native Create/Copy ownership balanced.
     */
    (void)WriteSecurityStatus(guestCall, status);
    return guestResult;
}

__END_DECLS
