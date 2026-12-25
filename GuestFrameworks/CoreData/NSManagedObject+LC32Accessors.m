#import <CoreData/CoreData.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <ctype.h>
#include <stdlib.h>
#include <string.h>

static NSString *LC32ManagedAccessorKey(id object, SEL selector) {
    for(Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
        NSString *key = objc_getAssociatedObject(cls, selector);
        if(key) return key;
    }
    return nil;
}

static id LC32ManagedObjectGetter(NSManagedObject *object, SEL selector) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    [object willAccessValueForKey:key];
    id value = [object primitiveValueForKey:key];
    [object didAccessValueForKey:key];
    return value;
}

static void LC32ManagedObjectSetter(NSManagedObject *object, SEL selector, id value) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    [object willChangeValueForKey:key];
    [object setPrimitiveValue:value forKey:key];
    [object didChangeValueForKey:key];
}

static void LC32ManagedObjectAddObject(NSManagedObject *object, SEL selector, id value) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    if(!value) return;
    NSSet *changed = [[NSSet alloc] initWithObjects:&value count:1];
    [object willChangeValueForKey:key
                  withSetMutation:NSKeyValueUnionSetMutation
                     usingObjects:changed];
    id primitive = [object primitiveValueForKey:key];
    if([primitive isKindOfClass:[NSMutableSet class]]) {
        [(NSMutableSet *)primitive addObject:value];
    } else {
        NSMutableSet *updated = primitive
            ? [(NSSet *)primitive mutableCopy]
            : [[NSMutableSet alloc] init];
        [updated addObject:value];
        [object setPrimitiveValue:updated forKey:key];
        [updated release];
    }
    [object didChangeValueForKey:key
                 withSetMutation:NSKeyValueUnionSetMutation
                    usingObjects:changed];
    [changed release];
}

static void LC32ManagedObjectRemoveObject(NSManagedObject *object, SEL selector, id value) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    if(!value) return;
    NSSet *changed = [[NSSet alloc] initWithObjects:&value count:1];
    [object willChangeValueForKey:key
                  withSetMutation:NSKeyValueMinusSetMutation
                     usingObjects:changed];
    id primitive = [object primitiveValueForKey:key];
    if([primitive isKindOfClass:[NSMutableSet class]]) {
        [(NSMutableSet *)primitive removeObject:value];
    } else if(primitive) {
        NSMutableSet *updated = [(NSSet *)primitive mutableCopy];
        [updated removeObject:value];
        [object setPrimitiveValue:updated forKey:key];
        [updated release];
    }
    [object didChangeValueForKey:key
                 withSetMutation:NSKeyValueMinusSetMutation
                    usingObjects:changed];
    [changed release];
}

static void LC32ManagedObjectAddSet(NSManagedObject *object, SEL selector, NSSet *values) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    if(!values || ![values count]) return;
    [object willChangeValueForKey:key
                  withSetMutation:NSKeyValueUnionSetMutation
                     usingObjects:values];
    id primitive = [object primitiveValueForKey:key];
    if([primitive isKindOfClass:[NSMutableSet class]]) {
        [(NSMutableSet *)primitive unionSet:values];
    } else {
        NSMutableSet *updated = primitive
            ? [(NSSet *)primitive mutableCopy]
            : [[NSMutableSet alloc] init];
        [updated unionSet:values];
        [object setPrimitiveValue:updated forKey:key];
        [updated release];
    }
    [object didChangeValueForKey:key
                 withSetMutation:NSKeyValueUnionSetMutation
                    usingObjects:values];
}

static void LC32ManagedObjectRemoveSet(NSManagedObject *object, SEL selector, NSSet *values) {
    NSString *key = LC32ManagedAccessorKey(object, selector);
    if(!values || ![values count]) return;
    [object willChangeValueForKey:key
                  withSetMutation:NSKeyValueMinusSetMutation
                     usingObjects:values];
    id primitive = [object primitiveValueForKey:key];
    if([primitive isKindOfClass:[NSMutableSet class]]) {
        [(NSMutableSet *)primitive minusSet:values];
    } else if(primitive) {
        NSMutableSet *updated = [(NSSet *)primitive mutableCopy];
        [updated minusSet:values];
        [object setPrimitiveValue:updated forKey:key];
        [updated release];
    }
    [object didChangeValueForKey:key
                 withSetMutation:NSKeyValueMinusSetMutation
                    usingObjects:values];
}

static BOOL LC32MatchToManyMutator(const char *selectorName,
                                   const char *propertyName,
                                   IMP *outIMP) {
    if(!selectorName || !propertyName || !propertyName[0] || !outIMP) {
        return NO;
    }
    const size_t keyLen = strlen(propertyName);
    const char cap = (char)toupper((unsigned char)propertyName[0]);
    const char *rest = propertyName + 1;

    /* add<Key>Object: */
    if(!strncmp(selectorName, "add", 3) && selectorName[3] == cap &&
       !strncmp(selectorName + 4, rest, keyLen - 1) &&
       !strcmp(selectorName + 3 + keyLen, "Object:")) {
        *outIMP = (IMP)LC32ManagedObjectAddObject;
        return YES;
    }
    /* remove<Key>Object: */
    if(!strncmp(selectorName, "remove", 6) && selectorName[6] == cap &&
       !strncmp(selectorName + 7, rest, keyLen - 1) &&
       !strcmp(selectorName + 6 + keyLen, "Object:")) {
        *outIMP = (IMP)LC32ManagedObjectRemoveObject;
        return YES;
    }
    /* add<Key>: */
    if(!strncmp(selectorName, "add", 3) && selectorName[3] == cap &&
       !strncmp(selectorName + 4, rest, keyLen - 1) &&
       !strcmp(selectorName + 3 + keyLen, ":")) {
        *outIMP = (IMP)LC32ManagedObjectAddSet;
        return YES;
    }
    /* remove<Key>: */
    if(!strncmp(selectorName, "remove", 6) && selectorName[6] == cap &&
       !strncmp(selectorName + 7, rest, keyLen - 1) &&
       !strcmp(selectorName + 6 + keyLen, ":")) {
        *outIMP = (IMP)LC32ManagedObjectRemoveSet;
        return YES;
    }
    return NO;
}

@implementation NSManagedObject (LC32Accessors)

+ (BOOL)resolveInstanceMethod:(SEL)selector {
    /* Native Core Data synthesizes native IMPs, not ARM32 methods. Supply the
     * guest half of object-valued @dynamic accessors using Core Data's custom
     * accessor protocol, preserving faulting and change notifications. Never
     * treat a native IMP (or an arbitrary scalar property) as a guest method. */
    const char *selectorName = sel_getName(selector);
    for(Class cls = self; cls && cls != [NSManagedObject class];
            cls = class_getSuperclass(cls)) {
        unsigned count = 0;
        objc_property_t *properties = class_copyPropertyList(cls, &count);
        for(unsigned i = 0; i < count; ++i) {
            objc_property_t property = properties[i];
            char *dynamic = property_copyAttributeValue(property, "D");
            char *type = property_copyAttributeValue(property, "T");
            BOOL supported = dynamic && type && type[0] == '@' && type[1] != '?';
            BOOL isSetType = supported &&
                (!strcmp(type, "@\"NSSet\"") ||
                 !strcmp(type, "@\"NSMutableSet\"") ||
                 !strcmp(type, "@"));
            free(dynamic);
            free(type);
            if(!supported) continue;

            const char *name = property_getName(property);
            char *getter = property_copyAttributeValue(property, "G");
            BOOL isGetter = !strcmp(selectorName, getter ?: name);
            free(getter);
            char *readonly = property_copyAttributeValue(property, "R");
            char *setter = property_copyAttributeValue(property, "S");
            if(!setter) {
                size_t length = strlen(name);
                setter = malloc(length + 5);
                if(setter) {
                    memcpy(setter, "set", 3);
                    memcpy(setter + 3, name, length);
                    setter[3] = toupper((unsigned char)setter[3]);
                    setter[length + 3] = ':';
                    setter[length + 4] = 0;
                }
            }
            BOOL isSetter = !readonly && setter && !strcmp(selectorName, setter);
            free(readonly);
            free(setter);
            IMP toManyIMP = NULL;
            BOOL isToMany = !isGetter && !isSetter && isSetType &&
                LC32MatchToManyMutator(selectorName, name, &toManyIMP);
            if(!isGetter && !isSetter && !isToMany) continue;

            /* Bind the exact property name before publishing the IMP. Do not
             * infer it from setURL:, custom accessors, or an inherited method. */
            objc_setAssociatedObject(self, selector,
                [NSString stringWithUTF8String:name], OBJC_ASSOCIATION_RETAIN);
            IMP imp = isGetter
                ? (IMP)LC32ManagedObjectGetter
                : (isSetter ? (IMP)LC32ManagedObjectSetter : toManyIMP);
            const char *types = isGetter ? "@8@0:4" : "v12@0:4@8";
            BOOL added = class_addMethod(self, selector, imp, types);
            free(properties);
            return added;
        }
        free(properties);
    }
    return [super resolveInstanceMethod:selector];
}

@end
