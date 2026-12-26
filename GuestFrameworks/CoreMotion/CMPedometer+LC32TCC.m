#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stubs for CoreMotion activity/pedometer
 * APIs (CMPedometer, CMMotionActivityManager, CMStepCounter).
 * CMMotionManager is intentionally left untouched.
 * Compiled under MRC.
 */

enum {
    LC32CMAuthorizationStatusDenied = 2,
    LC32CMErrorMotionActivityNotAuthorized = 105,
};

static NSError *LC32CoreMotionDeniedError(void) {
    return [NSError errorWithDomain:@"CMErrorDomain"
                               code:LC32CMErrorMotionActivityNotAuthorized
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Motion and fitness access is denied"
    }];
}

static void LC32DispatchMotionQueue(NSOperationQueue *queue,
                                    dispatch_block_t block) {
    if(!block) return;
    if(queue) {
        [queue addOperationWithBlock:block];
    } else {
        dispatch_async(dispatch_get_main_queue(), block);
    }
}

@interface CMPedometer : NSObject

+ (BOOL)isStepCountingAvailable;
+ (BOOL)isDistanceAvailable;
+ (BOOL)isFloorCountingAvailable;
+ (BOOL)isPaceAvailable;
+ (BOOL)isCadenceAvailable;
+ (BOOL)isPedometerEventTrackingAvailable;
+ (NSInteger)authorizationStatus;

- (void)queryPedometerDataFromDate:(NSDate *)start
                            toDate:(NSDate *)end
                       withHandler:(void (^)(id pedometerData, NSError *error))handler;
- (void)startPedometerUpdatesFromDate:(NSDate *)start
                          withHandler:(void (^)(id pedometerData, NSError *error))handler;
- (void)stopPedometerUpdates;
- (void)startPedometerEventUpdatesWithHandler:(void (^)(id pedometerEvent, NSError *error))handler;
- (void)stopPedometerEventUpdates;

@end

@implementation CMPedometer

+ (BOOL)isStepCountingAvailable { return NO; }
+ (BOOL)isDistanceAvailable { return NO; }
+ (BOOL)isFloorCountingAvailable { return NO; }
+ (BOOL)isPaceAvailable { return NO; }
+ (BOOL)isCadenceAvailable { return NO; }
+ (BOOL)isPedometerEventTrackingAvailable { return NO; }

+ (NSInteger)authorizationStatus {
    return LC32CMAuthorizationStatusDenied;
}

- (void)queryPedometerDataFromDate:(NSDate *)start
                            toDate:(NSDate *)end
                       withHandler:(void (^)(id pedometerData, NSError *error))handler {
    (void)start;
    (void)end;
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)startPedometerUpdatesFromDate:(NSDate *)start
                          withHandler:(void (^)(id pedometerData, NSError *error))handler {
    (void)start;
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)stopPedometerUpdates {
}

- (void)startPedometerEventUpdatesWithHandler:(void (^)(id pedometerEvent, NSError *error))handler {
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(nil, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)stopPedometerEventUpdates {
}

@end

@interface CMMotionActivityManager : NSObject

+ (BOOL)isActivityAvailable;
+ (NSInteger)authorizationStatus;

- (void)queryActivityStartingFromDate:(NSDate *)start
                               toDate:(NSDate *)end
                              toQueue:(NSOperationQueue *)queue
                          withHandler:(void (^)(NSArray *activities, NSError *error))handler;
- (void)startActivityUpdatesToQueue:(NSOperationQueue *)queue
                        withHandler:(void (^)(id activity))handler;
- (void)stopActivityUpdates;

@end

@implementation CMMotionActivityManager

+ (BOOL)isActivityAvailable { return NO; }

+ (NSInteger)authorizationStatus {
    return LC32CMAuthorizationStatusDenied;
}

- (void)queryActivityStartingFromDate:(NSDate *)start
                               toDate:(NSDate *)end
                              toQueue:(NSOperationQueue *)queue
                          withHandler:(void (^)(NSArray *activities, NSError *error))handler {
    (void)start;
    (void)end;
    if(!handler) return;
    void (^copied)(NSArray *, NSError *) = Block_copy(handler);
    LC32DispatchMotionQueue(queue, ^{
        copied(nil, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)startActivityUpdatesToQueue:(NSOperationQueue *)queue
                        withHandler:(void (^)(id activity))handler {
    (void)queue;
    (void)handler;
}

- (void)stopActivityUpdates {
}

@end

@interface CMStepCounter : NSObject {
@private
    BOOL _enabled;
}

+ (BOOL)isStepCountingAvailable;

@property(nonatomic, assign) BOOL enabled;

- (void)queryStepCountStartingFrom:(NSDate *)start
                                to:(NSDate *)end
                           toQueue:(NSOperationQueue *)queue
                       withHandler:(void (^)(NSInteger numberOfSteps, NSError *error))handler;
- (void)startStepCountingUpdatesToQueue:(NSOperationQueue *)queue
                               updateOn:(NSInteger)stepCounts
                            withHandler:(void (^)(NSInteger numberOfSteps, NSDate *timestamp, NSError *error))handler;
- (void)stopStepCountingUpdates;
- (void)getTotalCountToQueue:(NSOperationQueue *)queue
                 withHandler:(void (^)(NSInteger numberOfSteps, NSError *error))handler;
- (void)deleteHistory;

@end

@implementation CMStepCounter

@synthesize enabled = _enabled;

+ (BOOL)isStepCountingAvailable { return NO; }

- (void)queryStepCountStartingFrom:(NSDate *)start
                                to:(NSDate *)end
                           toQueue:(NSOperationQueue *)queue
                       withHandler:(void (^)(NSInteger numberOfSteps, NSError *error))handler {
    (void)start;
    (void)end;
    if(!handler) return;
    void (^copied)(NSInteger, NSError *) = Block_copy(handler);
    LC32DispatchMotionQueue(queue, ^{
        copied(0, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)startStepCountingUpdatesToQueue:(NSOperationQueue *)queue
                               updateOn:(NSInteger)stepCounts
                            withHandler:(void (^)(NSInteger numberOfSteps, NSDate *timestamp, NSError *error))handler {
    (void)stepCounts;
    if(!handler) return;
    void (^copied)(NSInteger, NSDate *, NSError *) = Block_copy(handler);
    LC32DispatchMotionQueue(queue, ^{
        copied(0, [NSDate date], LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)stopStepCountingUpdates {
}

- (void)getTotalCountToQueue:(NSOperationQueue *)queue
                 withHandler:(void (^)(NSInteger numberOfSteps, NSError *error))handler {
    if(!handler) return;
    void (^copied)(NSInteger, NSError *) = Block_copy(handler);
    LC32DispatchMotionQueue(queue, ^{
        copied(0, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)deleteHistory {
}

@end

@interface CMAltimeter : NSObject

+ (BOOL)isRelativeAltitudeAvailable;
+ (NSInteger)authorizationStatus;

- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue
                                withHandler:(void (^)(id altitudeData, NSError *error))handler;
- (void)stopRelativeAltitudeUpdates;

@end

@implementation CMAltimeter

+ (BOOL)isRelativeAltitudeAvailable { return NO; }

+ (NSInteger)authorizationStatus {
    return LC32CMAuthorizationStatusDenied;
}

- (void)startRelativeAltitudeUpdatesToQueue:(NSOperationQueue *)queue
                                withHandler:(void (^)(id altitudeData, NSError *error))handler {
    if(!handler) return;
    void (^copied)(id, NSError *) = Block_copy(handler);
    LC32DispatchMotionQueue(queue, ^{
        copied(nil, LC32CoreMotionDeniedError());
        Block_release(copied);
    });
}

- (void)stopRelativeAltitudeUpdates {
}

@end
