#import <Foundation/Foundation.h>
#import <objc/message.h>

/*
 * Guest-only TCC-safe compatibility stub for CLLocationManager.
 * Reports denied authorization and fails location updates asynchronously
 * without loading the host CoreLocation daemon or triggering TCC aborts.
 * Compiled under MRC.
 */

extern NSString *const kCLErrorDomain;

enum {
    LC32CLAuthorizationStatusDenied = 2,
    LC32CLAccuracyAuthorizationReducedAccuracy = 1,
    LC32CLErrorDenied = 1,
};

static NSError *LC32CoreLocationDeniedError(void) {
    NSString *domain = kCLErrorDomain ?: @"kCLErrorDomain";
    return [NSError errorWithDomain:domain
                               code:LC32CLErrorDenied
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Location services are denied"
    }];
}

@interface CLLocationManager : NSObject {
@private
    id _delegate;
    double _desiredAccuracy;
    double _distanceFilter;
    NSInteger _activityType;
    BOOL _pausesLocationUpdatesAutomatically;
    BOOL _allowsBackgroundLocationUpdates;
    BOOL _showsBackgroundLocationIndicator;
    double _headingFilter;
    int _headingOrientation;
    NSString *_purpose;
}

@property(nonatomic, assign) id delegate;
@property(nonatomic, assign) double desiredAccuracy;
@property(nonatomic, assign) double distanceFilter;
@property(nonatomic, assign) NSInteger activityType;
@property(nonatomic, assign) BOOL pausesLocationUpdatesAutomatically;
@property(nonatomic, assign) BOOL allowsBackgroundLocationUpdates;
@property(nonatomic, assign) BOOL showsBackgroundLocationIndicator;
@property(nonatomic, assign) double headingFilter;
@property(nonatomic, assign) int headingOrientation;
@property(nonatomic, copy) NSString *purpose;
@property(nonatomic, readonly) id location;
@property(nonatomic, readonly) id heading;
@property(nonatomic, readonly) BOOL locationServicesEnabled;
@property(nonatomic, readonly) BOOL headingAvailable;
@property(nonatomic, readonly) BOOL significantLocationChangeMonitoringAvailable;
@property(nonatomic, readonly) NSSet *monitoredRegions;
@property(nonatomic, readonly) NSSet *rangedRegions;
@property(nonatomic, readonly) double maximumRegionMonitoringDistance;
@property(nonatomic, readonly) int authorizationStatus;
@property(nonatomic, readonly) NSInteger accuracyAuthorization;

+ (BOOL)locationServicesEnabled;
+ (BOOL)headingAvailable;
+ (BOOL)significantLocationChangeMonitoringAvailable;
+ (BOOL)isMonitoringAvailableForClass:(Class)regionClass;
+ (BOOL)regionMonitoringAvailable;
+ (BOOL)regionMonitoringEnabled;
+ (BOOL)isRangingAvailable;
+ (BOOL)deferredLocationUpdatesAvailable;
+ (int)authorizationStatus;

- (void)requestWhenInUseAuthorization;
- (void)requestAlwaysAuthorization;
- (void)startUpdatingLocation;
- (void)stopUpdatingLocation;
- (void)requestLocation;
- (void)startUpdatingHeading;
- (void)stopUpdatingHeading;
- (void)dismissHeadingCalibrationDisplay;
- (void)startMonitoringSignificantLocationChanges;
- (void)stopMonitoringSignificantLocationChanges;
- (void)startMonitoringForRegion:(id)region;
- (void)startMonitoringForRegion:(id)region desiredAccuracy:(double)accuracy;
- (void)stopMonitoringForRegion:(id)region;
- (void)requestStateForRegion:(id)region;
- (void)startRangingBeaconsInRegion:(id)region;
- (void)stopRangingBeaconsInRegion:(id)region;
- (void)startMonitoringVisits;
- (void)stopMonitoringVisits;
- (void)allowDeferredLocationUpdatesUntilTraveled:(double)distance
                                          timeout:(NSTimeInterval)timeout;
- (void)disallowDeferredLocationUpdates;

@end

@implementation CLLocationManager

@synthesize delegate = _delegate;
@synthesize desiredAccuracy = _desiredAccuracy;
@synthesize distanceFilter = _distanceFilter;
@synthesize activityType = _activityType;
@synthesize pausesLocationUpdatesAutomatically = _pausesLocationUpdatesAutomatically;
@synthesize allowsBackgroundLocationUpdates = _allowsBackgroundLocationUpdates;
@synthesize showsBackgroundLocationIndicator = _showsBackgroundLocationIndicator;
@synthesize headingFilter = _headingFilter;
@synthesize headingOrientation = _headingOrientation;
@synthesize purpose = _purpose;

+ (BOOL)locationServicesEnabled {
    return NO;
}

+ (BOOL)headingAvailable {
    return NO;
}

+ (BOOL)significantLocationChangeMonitoringAvailable {
    return NO;
}

+ (BOOL)isMonitoringAvailableForClass:(Class)regionClass {
    (void)regionClass;
    return NO;
}

+ (BOOL)regionMonitoringAvailable {
    return NO;
}

+ (BOOL)regionMonitoringEnabled {
    return NO;
}

+ (BOOL)isRangingAvailable {
    return NO;
}

+ (BOOL)deferredLocationUpdatesAvailable {
    return NO;
}

+ (int)authorizationStatus {
    return LC32CLAuthorizationStatusDenied;
}

- (instancetype)init {
    self = [super init];
    if(self) {
        _desiredAccuracy = -1.0; // kCLLocationAccuracyBest
        _distanceFilter = -1.0;  // kCLDistanceFilterNone
        _headingFilter = 1.0;
        _headingOrientation = 1; // CLDeviceOrientationPortrait
        _pausesLocationUpdatesAutomatically = YES;
    }
    return self;
}

- (void)dealloc {
    _delegate = nil;
    [_purpose release];
    _purpose = nil;
    [super dealloc];
}

- (void)lc32_notifyAuthorizationDenied {
    id delegate = _delegate;
    if(!delegate) return;
    [self retain];
    [delegate retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL legacySel = @selector(locationManager:didChangeAuthorizationStatus:);
        SEL modernSel = @selector(locationManagerDidChangeAuthorization:);
        if([delegate respondsToSelector:legacySel]) {
            ((void (*)(id, SEL, id, int))objc_msgSend)(
                delegate, legacySel, self, LC32CLAuthorizationStatusDenied);
        }
        if([delegate respondsToSelector:modernSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(
                delegate, modernSel, self);
        }
        [delegate release];
        [self release];
    });
}

- (void)lc32_notifyLocationDenied {
    id delegate = _delegate;
    if(!delegate) return;
    SEL failSel = @selector(locationManager:didFailWithError:);
    if(![delegate respondsToSelector:failSel]) return;
    [self retain];
    [delegate retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        if([delegate respondsToSelector:failSel]) {
            ((void (*)(id, SEL, id, NSError *))objc_msgSend)(
                delegate, failSel, self, LC32CoreLocationDeniedError());
        }
        [delegate release];
        [self release];
    });
}

- (id)location {
    return nil;
}

- (id)heading {
    return nil;
}

- (BOOL)locationServicesEnabled {
    return NO;
}

- (BOOL)headingAvailable {
    return NO;
}

- (BOOL)significantLocationChangeMonitoringAvailable {
    return NO;
}

- (NSSet *)monitoredRegions {
    return [NSSet set];
}

- (NSSet *)rangedRegions {
    return [NSSet set];
}

- (double)maximumRegionMonitoringDistance {
    return -1.0;
}

- (int)authorizationStatus {
    return LC32CLAuthorizationStatusDenied;
}

- (NSInteger)accuracyAuthorization {
    return LC32CLAccuracyAuthorizationReducedAccuracy;
}

- (void)requestWhenInUseAuthorization {
    [self lc32_notifyAuthorizationDenied];
}

- (void)requestAlwaysAuthorization {
    [self lc32_notifyAuthorizationDenied];
}

- (void)startUpdatingLocation {
    [self lc32_notifyLocationDenied];
}

- (void)stopUpdatingLocation {
}

- (void)requestLocation {
    [self lc32_notifyLocationDenied];
}

- (void)startUpdatingHeading {
}

- (void)stopUpdatingHeading {
}

- (void)dismissHeadingCalibrationDisplay {
}

- (void)startMonitoringSignificantLocationChanges {
    [self lc32_notifyLocationDenied];
}

- (void)stopMonitoringSignificantLocationChanges {
}

- (void)startMonitoringForRegion:(id)region {
    (void)region;
}

- (void)startMonitoringForRegion:(id)region desiredAccuracy:(double)accuracy {
    (void)region;
    (void)accuracy;
}

- (void)stopMonitoringForRegion:(id)region {
    (void)region;
}

- (void)requestStateForRegion:(id)region {
    (void)region;
}

- (void)startRangingBeaconsInRegion:(id)region {
    (void)region;
}

- (void)stopRangingBeaconsInRegion:(id)region {
    (void)region;
}

- (void)startMonitoringVisits {
}

- (void)stopMonitoringVisits {
}

- (void)allowDeferredLocationUpdatesUntilTraveled:(double)distance
                                          timeout:(NSTimeInterval)timeout {
    (void)distance;
    (void)timeout;
}

- (void)disallowDeferredLocationUpdates {
}

@end
