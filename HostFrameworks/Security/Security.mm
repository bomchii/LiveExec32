@import Foundation;
@import Security;

#include "bridge.h"
#include "../../GuestFrameworks/Security/LC32SecurityBridge.h"

#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <vector>

extern "C" CFDictionaryRef SecTrustCopyInfo(SecTrustRef trust)
    __attribute__((weak_import));

namespace {

static_assert(sizeof(LC32SecurityCall) == 64,
              "Security bridge ABI must remain ARM32-compatible");
static_assert(offsetof(LC32SecurityCall, slots) == 16,
              "Security bridge slot offset changed");

constexpr size_t kLC32SecurityMaxBufferBytes = 16u * 1024u * 1024u;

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
    NSString *genericKey = (__bridge NSString *)kSecAttrGeneric;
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
            if([key isEqualToString:genericKey] &&
               [clean isKindOfClass:[NSString class]]) {
                NSData *utf8 = [(NSString *)clean dataUsingEncoding:NSUTF8StringEncoding];
#if !__has_feature(objc_arc)
                [clean release];
#endif
                if(utf8) {
                    result[key] = utf8;
                }
                continue;
            }
            result[key] = clean;
#if !__has_feature(objc_arc)
            [clean release];
#endif
        }
    }
    return result;
}

CFDictionaryRef LC32CopyHostSanitizedDictionary(CFDictionaryRef sourceRef) {
    if(!sourceRef) return nullptr;
    NSDictionary *source = (__bridge NSDictionary *)sourceRef;
    NSString *genericKey = (__bridge NSString *)kSecAttrGeneric;
    id genericVal = source[genericKey];
    if(!genericVal || ![genericVal isKindOfClass:[NSString class]]) {
        return (CFDictionaryRef)CFRetain(sourceRef);
    }
    NSData *utf8 = [(NSString *)genericVal dataUsingEncoding:NSUTF8StringEncoding];
    if(!utf8) {
        return (CFDictionaryRef)CFRetain(sourceRef);
    }
    NSMutableDictionary *copy = [source mutableCopy];
    copy[genericKey] = utf8;
    return (CFDictionaryRef)copy;
}

NSDictionary *LC32BuildMatchCriteria(NSDictionary *query) {
    NSMutableDictionary *criteria = LC32SanitizeItemDictionary(query);
    [criteria removeObjectForKey:(__bridge NSString *)kSecValueData];
    [criteria removeObjectForKey:(__bridge NSString *)kSecValueRef];
    [criteria removeObjectForKey:(__bridge NSString *)kSecValuePersistentRef];
    return criteria;
}

BOOL LC32ValuesEqual(id a, id b, NSString *key = nil) {
    if(a == b) return YES;
    if(!a || !b) return NO;
    if([a isEqual:b]) return YES;
    if(key && [key isEqualToString:(__bridge NSString *)kSecAttrGeneric]) {
        if([a isKindOfClass:[NSString class]] &&
           [b isKindOfClass:[NSData class]]) {
            NSData *utf8 = [(NSString *)a dataUsingEncoding:NSUTF8StringEncoding];
            return utf8 && [utf8 isEqualToData:(NSData *)b];
        }
        if([a isKindOfClass:[NSData class]] &&
           [b isKindOfClass:[NSString class]]) {
            NSData *utf8 = [(NSString *)b dataUsingEncoding:NSUTF8StringEncoding];
            return utf8 && [(NSData *)a isEqualToData:utf8];
        }
    }
    return NO;
}

BOOL LC32StringAttributeIsAbsentOrEmpty(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if(!value) return YES;
    if([value isKindOfClass:[NSString class]]) {
        return [(NSString *)value length] == 0;
    }
    return NO;
}

id LC32NormalizedGenericPasswordAttr(NSDictionary *dict, NSString *key) {
    id value = dict[key];
    if(!value &&
       ([key isEqualToString:(__bridge NSString *)kSecAttrService] ||
        [key isEqualToString:(__bridge NSString *)kSecAttrAccount])) {
        return @"";
    }
    return value;
}

NSArray<NSString *> *LC32PrimaryKeyAttributesForClass(
        NSString *secClass, NSDictionary *item = nil) {
    if([secClass isEqualToString:(__bridge NSString *)kSecClassGenericPassword]) {
        NSString *serviceKey = (__bridge NSString *)kSecAttrService;
        NSString *accountKey = (__bridge NSString *)kSecAttrAccount;
        if(item &&
           LC32StringAttributeIsAbsentOrEmpty(item, serviceKey) &&
           LC32StringAttributeIsAbsentOrEmpty(item, accountKey)) {
            return @[
                serviceKey,
                accountKey,
                (__bridge NSString *)kSecAttrGeneric,
            ];
        }
        return @[
            serviceKey,
            accountKey,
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
    BOOL isGeneric =
        [classA isEqualToString:(__bridge NSString *)kSecClassGenericPassword];
    NSArray<NSString *> *keys = LC32PrimaryKeyAttributesForClass(classA, a);
    if(isGeneric) {
        NSArray<NSString *> *keysB = LC32PrimaryKeyAttributesForClass(classB, b);
        if(keysB.count > keys.count) keys = keysB;
    }
    for(NSString *key in keys) {
        id valA = isGeneric ? LC32NormalizedGenericPasswordAttr(a, key) : a[key];
        id valB = isGeneric ? LC32NormalizedGenericPasswordAttr(b, key) : b[key];
        if(!LC32ValuesEqual(valA, valB, key)) return NO;
    }
    return YES;
}

BOOL LC32ItemMatchesCriteria(NSDictionary *item, NSDictionary *criteria) {
    BOOL isGeneric = [criteria[(__bridge NSString *)kSecClass]
        isEqualToString:(__bridge NSString *)kSecClassGenericPassword];
    for(NSString *key in criteria) {
        id itemVal = isGeneric
            ? LC32NormalizedGenericPasswordAttr(item, key) : item[key];
        id critVal = isGeneric
            ? LC32NormalizedGenericPasswordAttr(criteria, key) : criteria[key];
        if(!LC32ValuesEqual(itemVal, critVal, key)) return NO;
    }
    return YES;
}

NSData *LC32MakePersistentRef(NSDictionary *item) {
    NSString *classKey = (__bridge NSString *)kSecClass;
    NSString *secClass = item[classKey];
    if(!secClass) return nil;
    NSMutableDictionary *refDict = [NSMutableDictionary dictionary];
    refDict[classKey] = secClass;
    for(NSString *key in LC32PrimaryKeyAttributesForClass(secClass, item)) {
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
    CFDictionaryRef hostAttributes = LC32CopyHostSanitizedDictionary(attributes);
    SecurityHostCallQuiescence quiescence;
    OSStatus status = SecItemAdd(hostAttributes, result);
    if(hostAttributes) CFRelease(hostAttributes);
    return status;
}

OSStatus CallItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if(!LC32UseHostKeychain()) return LocalItemCopyMatching(query, result);
    CFDictionaryRef hostQuery = LC32CopyHostSanitizedDictionary(query);
    SecurityHostCallQuiescence quiescence;
    OSStatus status = SecItemCopyMatching(hostQuery, result);
    if(hostQuery) CFRelease(hostQuery);
    return status;
}

OSStatus CallItemDelete(CFDictionaryRef query) {
    if(!LC32UseHostKeychain()) return LocalItemDelete(query);
    CFDictionaryRef hostQuery = LC32CopyHostSanitizedDictionary(query);
    SecurityHostCallQuiescence quiescence;
    OSStatus status = SecItemDelete(hostQuery);
    if(hostQuery) CFRelease(hostQuery);
    return status;
}

OSStatus CallItemUpdate(CFDictionaryRef query,
                        CFDictionaryRef attributes) {
    if(!LC32UseHostKeychain()) return LocalItemUpdate(query, attributes);
    CFDictionaryRef hostQuery = LC32CopyHostSanitizedDictionary(query);
    CFDictionaryRef hostAttributes = LC32CopyHostSanitizedDictionary(attributes);
    SecurityHostCallQuiescence quiescence;
    OSStatus status = SecItemUpdate(hostQuery, hostAttributes);
    if(hostQuery) CFRelease(hostQuery);
    if(hostAttributes) CFRelease(hostAttributes);
    return status;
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

template<typename T>
bool ReadGuestValue(u32 guestAddress, T &value) {
    if(!guestAddress ||
       static_cast<uint64_t>(guestAddress) + sizeof(T) >
           static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    return Dynarmic_mem_1read(guestAddress, sizeof(T),
        reinterpret_cast<char *>(&value)) == 0;
}

template<typename T>
bool WriteGuestValue(u32 guestAddress, const T &value) {
    if(!guestAddress ||
       static_cast<uint64_t>(guestAddress) + sizeof(T) >
           static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    T copy = value;
    return Dynarmic_mem_1write(guestAddress, sizeof(T),
        reinterpret_cast<char *>(&copy)) == 0;
}

bool ReadGuestBytes(u32 guestAddress, size_t length,
                    std::vector<uint8_t> &out) {
    out.clear();
    if(!length) return true;
    if(length > kLC32SecurityMaxBufferBytes || !guestAddress ||
       static_cast<uint64_t>(guestAddress) + length >
           static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    out.resize(length);
    return Dynarmic_mem_1read(guestAddress, length,
        reinterpret_cast<char *>(out.data())) == 0;
}

bool WriteGuestBytes(u32 guestAddress, const uint8_t *data, size_t length) {
    if(!length) return true;
    if(!guestAddress || !data ||
       static_cast<uint64_t>(guestAddress) + length >
           static_cast<uint64_t>(UINT32_MAX) + 1) {
        return false;
    }
    return Dynarmic_mem_1write(guestAddress, length,
        reinterpret_cast<char *>(const_cast<uint8_t *>(data))) == 0;
}

void WriteOwnedGuestError(u32 guestErrorOutPtr, CFErrorRef cfError) {
    if(!cfError) return;
    if(!guestErrorOutPtr) {
        CFRelease(cfError);
        return;
    }
    const u32 guestError = LC32GuestObjectForOwnedHostObject(cfError);
    if(!guestError) return;
    if(!WriteGuestValue(guestErrorOutPtr, guestError)) {
        CFRelease(cfError);
    }
}

OSStatus WriteHostTypeID(u32 guestOutPtr, CFTypeID typeID) {
    if(!guestOutPtr) return errSecParam;
    if(typeID > static_cast<CFTypeID>(UINT32_MAX)) return errSecInternalComponent;
    return WriteGuestValue(guestOutPtr, static_cast<uint32_t>(typeID))
        ? errSecSuccess : errSecIO;
}

using KeyTransformFn = OSStatus (*)(SecKeyRef, SecPadding,
                                    const uint8_t *, size_t,
                                    uint8_t *, size_t *);

OSStatus DispatchKeyBufferOp(const LC32SecurityCall &call,
                             KeyTransformFn transform) {
    if(!RequireSlots(call, 6)) return errSecParam;
    SecKeyRef key = SlotHostObject<SecKeyRef>(call, 0);
    const SecPadding padding = static_cast<SecPadding>(call.slots[1]);
    const u32 guestInPtr = static_cast<u32>(call.slots[2]);
    const size_t inLen = static_cast<size_t>(call.slots[3]);
    const u32 guestOutPtr = static_cast<u32>(call.slots[4]);
    const u32 guestOutLenPtr = static_cast<u32>(call.slots[5]);
    if(!key || !guestOutLenPtr) return errSecParam;

    std::vector<uint8_t> inBuf;
    if(!ReadGuestBytes(guestInPtr, inLen, inBuf)) return errSecParam;

    uint32_t guestOutLen = 0;
    if(!ReadGuestValue(guestOutLenPtr, guestOutLen)) return errSecParam;
    if(guestOutLen > kLC32SecurityMaxBufferBytes) return errSecParam;

    std::vector<uint8_t> outBuf;
    uint8_t *outPtr = nullptr;
    if(guestOutPtr && guestOutLen > 0) {
        outBuf.resize(guestOutLen);
        outPtr = outBuf.data();
    }
    size_t hostOutLen = guestOutLen;

    OSStatus status = errSecUnimplemented;
    {
        SecurityHostCallQuiescence quiescence;
        status = transform(key, padding,
                           inBuf.empty() ? nullptr : inBuf.data(),
                           inBuf.size(),
                           outPtr, &hostOutLen);
    }

    if(hostOutLen > static_cast<size_t>(UINT32_MAX)) {
        return errSecInternalComponent;
    }
    if(!WriteGuestValue(guestOutLenPtr, static_cast<uint32_t>(hostOutLen))) {
        return errSecIO;
    }
    if(status == errSecSuccess && guestOutPtr && hostOutLen > 0) {
        if(!outPtr || hostOutLen > outBuf.size()) return errSecInternalComponent;
        if(!WriteGuestBytes(guestOutPtr, outBuf.data(), hostOutLen)) {
            return errSecIO;
        }
    }
    return status;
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

            /* Certificates */
            case LC32SecurityOpCertificateCreateWithData: {
                if(!RequireSlots(call, 1)) break;
                CFDataRef data = SlotHostObject<CFDataRef>(call, 0);
                if(!data) break;
                SecCertificateRef cert = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    cert = SecCertificateCreateWithData(
                        kCFAllocatorDefault, data);
                }
                status = cert ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, cert);
                break;
            }
            case LC32SecurityOpCertificateCreateWithBytes: {
                if(!RequireSlots(call, 2)) break;
                const u32 guestBytes = static_cast<u32>(call.slots[0]);
                const size_t length = static_cast<size_t>(call.slots[1]);
                if(!length) break;
                std::vector<uint8_t> bytes;
                if(!ReadGuestBytes(guestBytes, length, bytes)) break;
                SecCertificateRef cert = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    CFDataRef data = CFDataCreate(
                        kCFAllocatorDefault, bytes.data(),
                        static_cast<CFIndex>(bytes.size()));
                    if(data) {
                        cert = SecCertificateCreateWithData(
                            kCFAllocatorDefault, data);
                        CFRelease(data);
                    }
                }
                status = cert ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, cert);
                break;
            }
            case LC32SecurityOpCertificateCopyData: {
                if(!RequireSlots(call, 1)) break;
                SecCertificateRef cert =
                    SlotHostObject<SecCertificateRef>(call, 0);
                if(!cert) break;
                CFDataRef data = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    data = SecCertificateCopyData(cert);
                }
                status = data ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, data);
                break;
            }
            case LC32SecurityOpCertificateCopySubjectSummary: {
                if(!RequireSlots(call, 1)) break;
                SecCertificateRef cert =
                    SlotHostObject<SecCertificateRef>(call, 0);
                if(!cert) break;
                CFStringRef summary = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    summary = SecCertificateCopySubjectSummary(cert);
                }
                status = summary ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, summary);
                break;
            }
            case LC32SecurityOpCertificateCopyPublicKey: {
                if(!RequireSlots(call, 1)) break;
                SecCertificateRef cert =
                    SlotHostObject<SecCertificateRef>(call, 0);
                if(!cert) break;
                SecKeyRef key = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    key = SecCertificateCopyPublicKey(cert);
#pragma clang diagnostic pop
                }
                status = key ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, key);
                break;
            }
            case LC32SecurityOpCertificateGetTypeID: {
                if(!RequireSlots(call, 1)) break;
                status = WriteHostTypeID(
                    static_cast<u32>(call.slots[0]),
                    SecCertificateGetTypeID());
                break;
            }

            /* Policies */
            case LC32SecurityOpPolicyCreateBasicX509: {
                if(!RequireSlots(call, 0)) break;
                SecPolicyRef policy = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    policy = SecPolicyCreateBasicX509();
                }
                status = policy ? errSecSuccess : errSecAllocate;
                guestResult = FinishOwnedResult(status, policy);
                break;
            }
            case LC32SecurityOpPolicyCreateSSL: {
                if(!RequireSlots(call, 2)) break;
                const Boolean server = call.slots[0] != 0;
                CFStringRef hostname = SlotHostObject<CFStringRef>(call, 1);
                SecPolicyRef policy = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    policy = SecPolicyCreateSSL(server, hostname);
                }
                status = policy ? errSecSuccess : errSecAllocate;
                guestResult = FinishOwnedResult(status, policy);
                break;
            }
            case LC32SecurityOpPolicyGetTypeID: {
                if(!RequireSlots(call, 1)) break;
                status = WriteHostTypeID(
                    static_cast<u32>(call.slots[0]),
                    SecPolicyGetTypeID());
                break;
            }

            /* Trust */
            case LC32SecurityOpTrustCreateWithCertificates: {
                if(!RequireSlots(call, 2)) break;
                CFTypeRef certs = SlotHostObject<CFTypeRef>(call, 0);
                CFTypeRef policies = SlotHostObject<CFTypeRef>(call, 1);
                if(!certs) break;
                SecTrustRef trust = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    status = SecTrustCreateWithCertificates(
                        certs, policies, &trust);
                }
                guestResult = FinishOwnedResult(status, trust);
                break;
            }
            case LC32SecurityOpTrustEvaluate: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                const u32 guestOutPtr = static_cast<u32>(call.slots[1]);
                if(!trust) break;
                SecTrustResultType trustResult = kSecTrustResultInvalid;
                {
                    SecurityHostCallQuiescence quiescence;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    status = SecTrustEvaluate(trust, &trustResult);
#pragma clang diagnostic pop
                }
                if(status == errSecSuccess && guestOutPtr) {
                    if(!WriteGuestValue(
                           guestOutPtr, static_cast<uint32_t>(trustResult))) {
                        status = errSecIO;
                    }
                }
                break;
            }
            case LC32SecurityOpTrustCopyPublicKey: {
                if(!RequireSlots(call, 1)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                if(!trust) break;
                SecKeyRef key = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    key = SecTrustCopyPublicKey(trust);
#pragma clang diagnostic pop
                }
                status = key ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, key);
                break;
            }
            case LC32SecurityOpTrustSetAnchorCertificates: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                CFArrayRef anchors = SlotHostObject<CFArrayRef>(call, 1);
                if(!trust) break;
                SecurityHostCallQuiescence quiescence;
                status = SecTrustSetAnchorCertificates(trust, anchors);
                break;
            }
            case LC32SecurityOpTrustSetAnchorCertificatesOnly: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                if(!trust) break;
                SecurityHostCallQuiescence quiescence;
                status = SecTrustSetAnchorCertificatesOnly(
                    trust, call.slots[1] != 0);
                break;
            }
            case LC32SecurityOpTrustSetVerifyDate: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                CFDateRef verifyDate = SlotHostObject<CFDateRef>(call, 1);
                if(!trust || !verifyDate) break;
                SecurityHostCallQuiescence quiescence;
                status = SecTrustSetVerifyDate(trust, verifyDate);
                break;
            }
            case LC32SecurityOpTrustGetTrustResult: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                const u32 guestOutPtr = static_cast<u32>(call.slots[1]);
                if(!trust || !guestOutPtr) break;
                SecTrustResultType trustResult = kSecTrustResultInvalid;
                {
                    SecurityHostCallQuiescence quiescence;
                    status = SecTrustGetTrustResult(trust, &trustResult);
                }
                if(status == errSecSuccess &&
                   !WriteGuestValue(
                       guestOutPtr, static_cast<uint32_t>(trustResult))) {
                    status = errSecIO;
                }
                break;
            }
            case LC32SecurityOpTrustGetCertificateCount: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                const u32 guestOutPtr = static_cast<u32>(call.slots[1]);
                if(!trust || !guestOutPtr) break;
                CFIndex count = 0;
                {
                    SecurityHostCallQuiescence quiescence;
                    count = SecTrustGetCertificateCount(trust);
                }
                if(count < static_cast<CFIndex>(INT32_MIN) ||
                   count > static_cast<CFIndex>(INT32_MAX)) {
                    status = errSecInternalComponent;
                    break;
                }
                status = WriteGuestValue(
                    guestOutPtr, static_cast<int32_t>(count))
                    ? errSecSuccess : errSecIO;
                break;
            }
            case LC32SecurityOpTrustGetCertificateAtIndex: {
                if(!RequireSlots(call, 2)) break;
                SecTrustRef trust = SlotHostObject<SecTrustRef>(call, 0);
                const CFIndex index = static_cast<CFIndex>(
                    static_cast<int32_t>(call.slots[1]));
                if(!trust || index < 0) break;
                SecCertificateRef cert = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    cert = SecTrustGetCertificateAtIndex(trust, index);
#pragma clang diagnostic pop
                }
                status = errSecSuccess;
                guestResult = cert
                    ? LC32GuestObjectForBorrowedHostResult((__bridge id)cert)
                    : 0;
                break;
            }
            case LC32SecurityOpTrustGetTypeID: {
                if(!RequireSlots(call, 1)) break;
                status = WriteHostTypeID(
                    static_cast<u32>(call.slots[0]),
                    SecTrustGetTypeID());
                break;
            }

            /* Keys */
            case LC32SecurityOpKeyGetBlockSize: {
                if(!RequireSlots(call, 2)) break;
                SecKeyRef key = SlotHostObject<SecKeyRef>(call, 0);
                const u32 guestOutPtr = static_cast<u32>(call.slots[1]);
                if(!key || !guestOutPtr) break;
                size_t blockSize = 0;
                {
                    SecurityHostCallQuiescence quiescence;
                    blockSize = SecKeyGetBlockSize(key);
                }
                if(blockSize > static_cast<size_t>(UINT32_MAX)) {
                    status = errSecInternalComponent;
                    break;
                }
                status = WriteGuestValue(
                    guestOutPtr, static_cast<uint32_t>(blockSize))
                    ? errSecSuccess : errSecIO;
                break;
            }
            case LC32SecurityOpKeyEncrypt: {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                status = DispatchKeyBufferOp(call, SecKeyEncrypt);
#pragma clang diagnostic pop
                break;
            }
            case LC32SecurityOpKeyDecrypt: {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                status = DispatchKeyBufferOp(call, SecKeyDecrypt);
#pragma clang diagnostic pop
                break;
            }
            case LC32SecurityOpKeyRawSign: {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                status = DispatchKeyBufferOp(call, SecKeyRawSign);
#pragma clang diagnostic pop
                break;
            }
            case LC32SecurityOpKeyRawVerify: {
                if(!RequireSlots(call, 6)) break;
                SecKeyRef key = SlotHostObject<SecKeyRef>(call, 0);
                const SecPadding padding =
                    static_cast<SecPadding>(call.slots[1]);
                const u32 guestDataPtr = static_cast<u32>(call.slots[2]);
                const size_t dataLen = static_cast<size_t>(call.slots[3]);
                const u32 guestSigPtr = static_cast<u32>(call.slots[4]);
                const size_t sigLen = static_cast<size_t>(call.slots[5]);
                if(!key) break;
                std::vector<uint8_t> dataBuf;
                std::vector<uint8_t> sigBuf;
                if(!ReadGuestBytes(guestDataPtr, dataLen, dataBuf) ||
                   !ReadGuestBytes(guestSigPtr, sigLen, sigBuf)) {
                    break;
                }
                SecurityHostCallQuiescence quiescence;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                status = SecKeyRawVerify(
                    key, padding,
                    dataBuf.empty() ? nullptr : dataBuf.data(),
                    dataBuf.size(),
                    sigBuf.empty() ? nullptr : sigBuf.data(),
                    sigBuf.size());
#pragma clang diagnostic pop
                break;
            }
            case LC32SecurityOpKeyCreateWithData: {
                if(!RequireSlots(call, 3)) break;
                CFDataRef keyData = SlotHostObject<CFDataRef>(call, 0);
                CFDictionaryRef attributes =
                    SlotHostObject<CFDictionaryRef>(call, 1);
                const u32 guestErrorOutPtr = static_cast<u32>(call.slots[2]);
                if(!keyData || !attributes) break;
                CFErrorRef cfError = nullptr;
                SecKeyRef key = nullptr;
                {
                    SecurityHostCallQuiescence quiescence;
                    key = SecKeyCreateWithData(
                        keyData, attributes,
                        guestErrorOutPtr ? &cfError : nullptr);
                }
                if(cfError) {
                    WriteOwnedGuestError(guestErrorOutPtr, cfError);
                }
                status = key ? errSecSuccess : errSecDecode;
                guestResult = FinishOwnedResult(status, key);
                break;
            }
            case LC32SecurityOpKeyVerifySignature: {
                if(!RequireSlots(call, 6)) break;
                SecKeyRef key = SlotHostObject<SecKeyRef>(call, 0);
                SecKeyAlgorithm algorithm =
                    SlotHostObject<SecKeyAlgorithm>(call, 1);
                CFDataRef signedData = SlotHostObject<CFDataRef>(call, 2);
                CFDataRef signature = SlotHostObject<CFDataRef>(call, 3);
                const u32 guestErrorOutPtr = static_cast<u32>(call.slots[4]);
                const u32 guestBoolOutPtr = static_cast<u32>(call.slots[5]);
                if(!key || !algorithm || !signedData || !signature ||
                   !guestBoolOutPtr) {
                    break;
                }
                CFErrorRef cfError = nullptr;
                Boolean ok = false;
                {
                    SecurityHostCallQuiescence quiescence;
                    ok = SecKeyVerifySignature(
                        key, algorithm, signedData, signature,
                        guestErrorOutPtr ? &cfError : nullptr);
                }
                if(cfError) {
                    WriteOwnedGuestError(guestErrorOutPtr, cfError);
                }
                status = WriteGuestValue(
                    guestBoolOutPtr, static_cast<uint8_t>(ok ? 1 : 0))
                    ? errSecSuccess : errSecIO;
                break;
            }
            case LC32SecurityOpKeyGetTypeID: {
                if(!RequireSlots(call, 1)) break;
                status = WriteHostTypeID(
                    static_cast<u32>(call.slots[0]),
                    SecKeyGetTypeID());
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
