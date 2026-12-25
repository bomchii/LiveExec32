#import <ExternalAccessory/ExternalAccessory.h>
#import <Foundation/Foundation.h>

@implementation EAAccessoryManager {
    BOOL _registeredForLocalNotifications;
}

+ (EAAccessoryManager *)sharedAccessoryManager {
    static EAAccessoryManager *sharedManager;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedManager = [[EAAccessoryManager alloc] init];
    });
    return sharedManager;
}

- (NSArray<EAAccessory *> *)connectedAccessories {
    return @[];
}

- (void)registerForLocalNotifications {
    _registeredForLocalNotifications = YES;
}

- (void)unregisterForLocalNotifications {
    _registeredForLocalNotifications = NO;
}

- (void)showBluetoothAccessoryPickerWithNameFilter:(NSPredicate *)predicate
                                        completion:
        (EABluetoothAccessoryPickerCompletion)completion {
    (void)predicate;
    if(!completion) return;
    EABluetoothAccessoryPickerCompletion copied = [completion copy];
    dispatch_async(dispatch_get_main_queue(), ^{
        NSError *error = [NSError errorWithDomain:EABluetoothAccessoryPickerErrorDomain
                                             code:EABluetoothAccessoryPickerResultFailed
                                         userInfo:@{
            NSLocalizedDescriptionKey:
                @"Bluetooth accessory picker is unavailable offline"
        }];
        copied(error);
#if !__has_feature(objc_arc)
        [copied release];
#endif
    });
}

@end
