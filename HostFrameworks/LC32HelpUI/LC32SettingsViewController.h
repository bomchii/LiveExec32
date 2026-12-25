#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/**
 * Settings and runtime diagnostics view controller for LiveExec32.
 * Displays runtime health status, global compatibility settings stored in
 * LiveExec32.env, and per-game overrides under LiveExec32-Games/.
 */
@interface LC32SettingsViewController : UITableViewController

/** Initializes the controller for the global LiveExec32.env configuration. */
- (instancetype)init;

/** Initializes the controller to edit a specific game bundle ID override. */
- (instancetype)initForBundleIdentifier:(NSString *)bundleIdentifier;

/** Initializes the controller for an explicit .env file path. */
- (instancetype)initWithEnvFilePath:(NSString *)envFilePath
                              title:(NSString *)title
                     isGameOverride:(BOOL)isGameOverride;

/** Resolves the preferred writable directory for LiveExec32.env. */
+ (NSString *)configurationDirectory;

/** Resolves the LiveExec32-Games directory for per-game .env overrides. */
+ (NSString *)gamesDirectory;

/** Validates a bundle identifier for safe use as a per-game .env filename. */
+ (BOOL)isValidBundleIdentifier:(NSString *)bundleIdentifier;

@end

NS_ASSUME_NONNULL_END
