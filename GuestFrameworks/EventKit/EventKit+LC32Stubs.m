#import <Foundation/Foundation.h>
#include <Block.h>

/*
 * Guest-only TCC-safe compatibility stub for EKEventStore.
 * Reports denied authorization and denies access asynchronously without
 * invoking the host EventKit daemon or triggering TCC aborts.
 * Compiled under MRC.
 */

enum {
    LC32EKAuthorizationStatusDenied = 2,
    LC32EKErrorEventStoreNotAuthorized = 29,
};

static NSError *LC32EventKitDeniedError(void) {
    return [NSError errorWithDomain:@"EKErrorDomain"
                               code:LC32EKErrorEventStoreNotAuthorized
                           userInfo:@{
        NSLocalizedDescriptionKey: @"Access to calendars and reminders is denied"
    }];
}

@interface EKEventStore : NSObject

+ (NSInteger)authorizationStatusForEntityType:(NSUInteger)entityType;
- (instancetype)initWithAccessToEntityTypes:(NSUInteger)entityTypes;
- (instancetype)initWithSources:(NSArray *)sources;
- (void)requestAccessToEntityType:(NSUInteger)entityType
                       completion:(void (^)(BOOL granted, NSError *error))completion;
- (NSString *)eventStoreIdentifier;
- (NSArray *)sources;
- (NSArray *)delegateSources;
- (id)sourceWithIdentifier:(NSString *)identifier;
- (NSArray *)calendars;
- (NSArray *)calendarsForEntityType:(NSUInteger)entityType;
- (id)defaultCalendarForNewEvents;
- (id)defaultCalendarForNewReminders;
- (id)calendarWithIdentifier:(NSString *)identifier;
- (id)calendarItemWithIdentifier:(NSString *)identifier;
- (NSArray *)calendarItemsWithExternalIdentifier:(NSString *)externalIdentifier;
- (id)eventWithIdentifier:(NSString *)identifier;
- (NSArray *)eventsMatchingPredicate:(NSPredicate *)predicate;
- (void)enumerateEventsMatchingPredicate:(NSPredicate *)predicate
                              usingBlock:(void (^)(id event, BOOL *stop))block;
- (NSPredicate *)predicateForEventsWithStartDate:(NSDate *)startDate
                                         endDate:(NSDate *)endDate
                                       calendars:(NSArray *)calendars;
- (NSPredicate *)predicateForRemindersInCalendars:(NSArray *)calendars;
- (NSPredicate *)predicateForIncompleteRemindersWithDueDateStarting:(NSDate *)startDate
                                                             ending:(NSDate *)endDate
                                                          calendars:(NSArray *)calendars;
- (NSPredicate *)predicateForCompletedRemindersWithCompletionDateStarting:(NSDate *)startDate
                                                                   ending:(NSDate *)endDate
                                                                calendars:(NSArray *)calendars;
- (id)fetchRemindersMatchingPredicate:(NSPredicate *)predicate
                           completion:(void (^)(NSArray *reminders))completion;
- (void)cancelFetchRequest:(id)fetchIdentifier;
- (BOOL)saveEvent:(id)event span:(NSInteger)span error:(NSError **)error;
- (BOOL)saveEvent:(id)event
             span:(NSInteger)span
           commit:(BOOL)commit
            error:(NSError **)error;
- (BOOL)removeEvent:(id)event span:(NSInteger)span error:(NSError **)error;
- (BOOL)removeEvent:(id)event
               span:(NSInteger)span
             commit:(BOOL)commit
              error:(NSError **)error;
- (BOOL)saveCalendar:(id)calendar commit:(BOOL)commit error:(NSError **)error;
- (BOOL)removeCalendar:(id)calendar commit:(BOOL)commit error:(NSError **)error;
- (BOOL)saveReminder:(id)reminder commit:(BOOL)commit error:(NSError **)error;
- (BOOL)removeReminder:(id)reminder commit:(BOOL)commit error:(NSError **)error;
- (BOOL)commit:(NSError **)error;
- (void)reset;
- (void)refreshSourcesIfNecessary;

@end

@implementation EKEventStore

+ (NSInteger)authorizationStatusForEntityType:(NSUInteger)entityType {
    (void)entityType;
    return LC32EKAuthorizationStatusDenied;
}

- (instancetype)initWithAccessToEntityTypes:(NSUInteger)entityTypes {
    (void)entityTypes;
    return [super init];
}

- (instancetype)initWithSources:(NSArray *)sources {
    (void)sources;
    return [super init];
}

- (void)requestAccessToEntityType:(NSUInteger)entityType
                       completion:(void (^)(BOOL granted, NSError *error))completion {
    (void)entityType;
    if(!completion) return;
    void (^copied)(BOOL, NSError *) = Block_copy(completion);
    dispatch_async(dispatch_get_main_queue(), ^{
        copied(NO, nil);
        Block_release(copied);
    });
}

- (NSString *)eventStoreIdentifier {
    return @"lc32.eventstore";
}

- (NSArray *)sources {
    return @[];
}

- (NSArray *)delegateSources {
    return @[];
}

- (id)sourceWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return nil;
}

- (NSArray *)calendars {
    return @[];
}

- (NSArray *)calendarsForEntityType:(NSUInteger)entityType {
    (void)entityType;
    return @[];
}

- (id)defaultCalendarForNewEvents {
    return nil;
}

- (id)defaultCalendarForNewReminders {
    return nil;
}

- (id)calendarWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return nil;
}

- (id)calendarItemWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return nil;
}

- (NSArray *)calendarItemsWithExternalIdentifier:(NSString *)externalIdentifier {
    (void)externalIdentifier;
    return @[];
}

- (id)eventWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return nil;
}

- (NSArray *)eventsMatchingPredicate:(NSPredicate *)predicate {
    (void)predicate;
    return @[];
}

- (void)enumerateEventsMatchingPredicate:(NSPredicate *)predicate
                              usingBlock:(void (^)(id event, BOOL *stop))block {
    (void)predicate;
    (void)block;
}

- (NSPredicate *)predicateForEventsWithStartDate:(NSDate *)startDate
                                         endDate:(NSDate *)endDate
                                       calendars:(NSArray *)calendars {
    (void)startDate;
    (void)endDate;
    (void)calendars;
    return [NSPredicate predicateWithValue:NO];
}

- (NSPredicate *)predicateForRemindersInCalendars:(NSArray *)calendars {
    (void)calendars;
    return [NSPredicate predicateWithValue:NO];
}

- (NSPredicate *)predicateForIncompleteRemindersWithDueDateStarting:(NSDate *)startDate
                                                             ending:(NSDate *)endDate
                                                          calendars:(NSArray *)calendars {
    (void)startDate;
    (void)endDate;
    (void)calendars;
    return [NSPredicate predicateWithValue:NO];
}

- (NSPredicate *)predicateForCompletedRemindersWithCompletionDateStarting:(NSDate *)startDate
                                                                   ending:(NSDate *)endDate
                                                                calendars:(NSArray *)calendars {
    (void)startDate;
    (void)endDate;
    (void)calendars;
    return [NSPredicate predicateWithValue:NO];
}

- (id)fetchRemindersMatchingPredicate:(NSPredicate *)predicate
                           completion:(void (^)(NSArray *reminders))completion {
    (void)predicate;
    if(completion) {
        void (^copied)(NSArray *) = Block_copy(completion);
        dispatch_async(dispatch_get_main_queue(), ^{
            copied(@[]);
            Block_release(copied);
        });
    }
    return nil;
}

- (void)cancelFetchRequest:(id)fetchIdentifier {
    (void)fetchIdentifier;
}

- (BOOL)saveEvent:(id)event span:(NSInteger)span error:(NSError **)error {
    return [self saveEvent:event span:span commit:YES error:error];
}

- (BOOL)saveEvent:(id)event
             span:(NSInteger)span
           commit:(BOOL)commit
            error:(NSError **)error {
    (void)event;
    (void)span;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)removeEvent:(id)event span:(NSInteger)span error:(NSError **)error {
    return [self removeEvent:event span:span commit:YES error:error];
}

- (BOOL)removeEvent:(id)event
               span:(NSInteger)span
             commit:(BOOL)commit
              error:(NSError **)error {
    (void)event;
    (void)span;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)saveCalendar:(id)calendar commit:(BOOL)commit error:(NSError **)error {
    (void)calendar;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)removeCalendar:(id)calendar commit:(BOOL)commit error:(NSError **)error {
    (void)calendar;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)saveReminder:(id)reminder commit:(BOOL)commit error:(NSError **)error {
    (void)reminder;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)removeReminder:(id)reminder commit:(BOOL)commit error:(NSError **)error {
    (void)reminder;
    (void)commit;
    if(error) *error = LC32EventKitDeniedError();
    return NO;
}

- (BOOL)commit:(NSError **)error {
    (void)error;
    return YES;
}

- (void)reset {
}

- (void)refreshSourcesIfNecessary {
}

@end
