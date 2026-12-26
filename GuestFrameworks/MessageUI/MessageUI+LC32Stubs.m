#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

/*
 * Guest-only safe stubs for MFMailComposeViewController and
 * MFMessageComposeViewController. Reports mail/SMS as unavailable so apps
 * never invoke host compose XPC services.
 * Compiled under MRC. Requires MessageUI_FRAMEWORKS = LC32 UIKit Foundation.
 */

@interface MFMailComposeViewController : UINavigationController {
@private
    id _mailComposeDelegate;
    NSString *_subject;
    NSArray *_toRecipients;
    NSArray *_ccRecipients;
    NSArray *_bccRecipients;
    NSString *_messageBody;
    BOOL _messageBodyIsHTML;
}

@property(nonatomic, assign) id mailComposeDelegate;

+ (BOOL)canSendMail;
+ (BOOL)canSendMailSourceAccountManagement:(NSInteger)management;
+ (BOOL)isMailDropConfigured;
+ (BOOL)hasAutosavedMessageWithIdentifier:(NSString *)identifier;
+ (NSUInteger)maximumAttachmentSize;

- (void)setSubject:(NSString *)subject;
- (void)setToRecipients:(NSArray *)toRecipients;
- (void)setCcRecipients:(NSArray *)ccRecipients;
- (void)setBccRecipients:(NSArray *)bccRecipients;
- (void)setMessageBody:(NSString *)body isHTML:(BOOL)isHTML;
- (void)addAttachmentData:(NSData *)attachment
                 mimeType:(NSString *)mimeType
                 fileName:(NSString *)filename;
- (void)setPreferredSendingEmailAddress:(NSString *)emailAddress;

@end

@implementation MFMailComposeViewController

@synthesize mailComposeDelegate = _mailComposeDelegate;

+ (BOOL)canSendMail { return NO; }

+ (BOOL)canSendMailSourceAccountManagement:(NSInteger)management {
    (void)management;
    return NO;
}

+ (BOOL)isMailDropConfigured { return NO; }

+ (BOOL)hasAutosavedMessageWithIdentifier:(NSString *)identifier {
    (void)identifier;
    return NO;
}

+ (NSUInteger)maximumAttachmentSize { return 0; }

- (void)dealloc {
    _mailComposeDelegate = nil;
    [_subject release];
    [_toRecipients release];
    [_ccRecipients release];
    [_bccRecipients release];
    [_messageBody release];
    [super dealloc];
}

- (void)setSubject:(NSString *)subject {
    if(_subject != subject) {
        [_subject release];
        _subject = [subject copy];
    }
}

- (void)setToRecipients:(NSArray *)toRecipients {
    if(_toRecipients != toRecipients) {
        [_toRecipients release];
        _toRecipients = [toRecipients copy];
    }
}

- (void)setCcRecipients:(NSArray *)ccRecipients {
    if(_ccRecipients != ccRecipients) {
        [_ccRecipients release];
        _ccRecipients = [ccRecipients copy];
    }
}

- (void)setBccRecipients:(NSArray *)bccRecipients {
    if(_bccRecipients != bccRecipients) {
        [_bccRecipients release];
        _bccRecipients = [bccRecipients copy];
    }
}

- (void)setMessageBody:(NSString *)body isHTML:(BOOL)isHTML {
    if(_messageBody != body) {
        [_messageBody release];
        _messageBody = [body copy];
    }
    _messageBodyIsHTML = isHTML;
}

- (void)addAttachmentData:(NSData *)attachment
                 mimeType:(NSString *)mimeType
                 fileName:(NSString *)filename {
    (void)attachment;
    (void)mimeType;
    (void)filename;
}

- (void)setPreferredSendingEmailAddress:(NSString *)emailAddress {
    (void)emailAddress;
}

@end

@interface MFMessageComposeViewController : UINavigationController {
@private
    id _messageComposeDelegate;
    NSArray *_recipients;
    NSString *_body;
    NSString *_subject;
}

@property(nonatomic, assign) id messageComposeDelegate;
@property(nonatomic, copy) NSArray *recipients;
@property(nonatomic, copy) NSString *body;
@property(nonatomic, copy) NSString *subject;
@property(nonatomic, readonly) NSArray *attachments;
@property(nonatomic, readonly) NSArray *attachmentURLs;

+ (BOOL)canSendText;
+ (BOOL)canSendSubject;
+ (BOOL)canSendAttachments;
+ (BOOL)canSendPhotos:(NSInteger)photos videos:(NSInteger)videos audioClips:(NSInteger)audioClips;
+ (BOOL)isMMSEnabled;
+ (BOOL)isiMessageEnabled;
+ (BOOL)isSupportedAttachmentUTI:(NSString *)uti;

- (BOOL)canAddAttachmentURL:(NSURL *)attachmentURL;
- (BOOL)addAttachmentURL:(NSURL *)attachmentURL
   withAlternateFilename:(NSString *)alternateFilename;
- (BOOL)addAttachmentData:(NSData *)attachmentData
           typeIdentifier:(NSString *)uti
                 filename:(NSString *)filename;
- (void)disableUserAttachments;

@end

@implementation MFMessageComposeViewController

@synthesize messageComposeDelegate = _messageComposeDelegate;
@synthesize recipients = _recipients;
@synthesize body = _body;
@synthesize subject = _subject;

+ (BOOL)canSendText { return NO; }
+ (BOOL)canSendSubject { return NO; }
+ (BOOL)canSendAttachments { return NO; }

+ (BOOL)canSendPhotos:(NSInteger)photos videos:(NSInteger)videos audioClips:(NSInteger)audioClips {
    (void)photos;
    (void)videos;
    (void)audioClips;
    return NO;
}

+ (BOOL)isMMSEnabled { return NO; }
+ (BOOL)isiMessageEnabled { return NO; }

+ (BOOL)isSupportedAttachmentUTI:(NSString *)uti {
    (void)uti;
    return NO;
}

- (void)dealloc {
    _messageComposeDelegate = nil;
    [_recipients release];
    [_body release];
    [_subject release];
    [super dealloc];
}

- (NSArray *)attachments { return @[]; }
- (NSArray *)attachmentURLs { return @[]; }

- (BOOL)canAddAttachmentURL:(NSURL *)attachmentURL {
    (void)attachmentURL;
    return NO;
}

- (BOOL)addAttachmentURL:(NSURL *)attachmentURL
   withAlternateFilename:(NSString *)alternateFilename {
    (void)attachmentURL;
    (void)alternateFilename;
    return NO;
}

- (BOOL)addAttachmentData:(NSData *)attachmentData
           typeIdentifier:(NSString *)uti
                 filename:(NSString *)filename {
    (void)attachmentData;
    (void)uti;
    (void)filename;
    return NO;
}

- (void)disableUserAttachments {
}

@end
