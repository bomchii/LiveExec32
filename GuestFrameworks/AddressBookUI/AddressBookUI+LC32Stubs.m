#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#include <stdint.h>

/*
 * Guest-only TCC-safe compatibility stubs for removed/deprecated
 * AddressBookUI view controllers.  Compiled under MRC.
 */

@interface ABPeoplePickerNavigationController : UINavigationController {
@private
    id _peoplePickerDelegate;
    const void *_addressBook;
    NSArray *_displayedProperties;
    NSPredicate *_predicateForEnablingPerson;
    NSPredicate *_predicateForSelectionOfPerson;
    NSPredicate *_predicateForSelectionOfProperty;
}

@property(nonatomic, assign) id peoplePickerDelegate;
@property(nonatomic, assign) const void *addressBook;
@property(nonatomic, copy) NSArray *displayedProperties;
@property(nonatomic, copy) NSPredicate *predicateForEnablingPerson;
@property(nonatomic, copy) NSPredicate *predicateForSelectionOfPerson;
@property(nonatomic, copy) NSPredicate *predicateForSelectionOfProperty;

@end

@implementation ABPeoplePickerNavigationController

@synthesize peoplePickerDelegate = _peoplePickerDelegate;
@synthesize addressBook = _addressBook;
@synthesize displayedProperties = _displayedProperties;
@synthesize predicateForEnablingPerson = _predicateForEnablingPerson;
@synthesize predicateForSelectionOfPerson = _predicateForSelectionOfPerson;
@synthesize predicateForSelectionOfProperty = _predicateForSelectionOfProperty;

- (void)dealloc {
    _peoplePickerDelegate = nil;
    _addressBook = NULL;
    [_displayedProperties release];
    [_predicateForEnablingPerson release];
    [_predicateForSelectionOfPerson release];
    [_predicateForSelectionOfProperty release];
    [super dealloc];
}

@end

@interface ABPersonViewController : UIViewController {
@private
    id _personViewDelegate;
    const void *_addressBook;
    const void *_displayedPerson;
    NSArray *_displayedProperties;
    BOOL _allowsEditing;
    BOOL _allowsActions;
    BOOL _shouldShowLinkedPeople;
}

@property(nonatomic, assign) id personViewDelegate;
@property(nonatomic, assign) const void *addressBook;
@property(nonatomic, assign) const void *displayedPerson;
@property(nonatomic, copy) NSArray *displayedProperties;
@property(nonatomic, assign) BOOL allowsEditing;
@property(nonatomic, assign) BOOL allowsActions;
@property(nonatomic, assign) BOOL shouldShowLinkedPeople;

- (void)setHighlightedItemForProperty:(int32_t)property
                       withIdentifier:(int32_t)identifier;

@end

@implementation ABPersonViewController

@synthesize personViewDelegate = _personViewDelegate;
@synthesize addressBook = _addressBook;
@synthesize displayedPerson = _displayedPerson;
@synthesize displayedProperties = _displayedProperties;
@synthesize allowsEditing = _allowsEditing;
@synthesize allowsActions = _allowsActions;
@synthesize shouldShowLinkedPeople = _shouldShowLinkedPeople;

- (void)dealloc {
    _personViewDelegate = nil;
    _addressBook = NULL;
    _displayedPerson = NULL;
    [_displayedProperties release];
    [super dealloc];
}

- (void)setHighlightedItemForProperty:(int32_t)property
                       withIdentifier:(int32_t)identifier {
    (void)property;
    (void)identifier;
}

@end

@interface ABNewPersonViewController : UIViewController {
@private
    id _newPersonViewDelegate;
    const void *_addressBook;
    const void *_displayedPerson;
    const void *_parentGroup;
}

@property(nonatomic, assign) id newPersonViewDelegate;
@property(nonatomic, assign) const void *addressBook;
@property(nonatomic, assign) const void *displayedPerson;
@property(nonatomic, assign) const void *parentGroup;

@end

@implementation ABNewPersonViewController

@synthesize newPersonViewDelegate = _newPersonViewDelegate;
@synthesize addressBook = _addressBook;
@synthesize displayedPerson = _displayedPerson;
@synthesize parentGroup = _parentGroup;

- (void)dealloc {
    _newPersonViewDelegate = nil;
    _addressBook = NULL;
    _displayedPerson = NULL;
    _parentGroup = NULL;
    [super dealloc];
}

@end
