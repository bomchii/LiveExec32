#import "LC32SettingsViewController.h"
#import "LC32EnvFile.h"
#import "LC32GameLibrary.h"
#include "../../include/LC32JBRoot.h"

#import <dlfcn.h>
#import <limits.h>
#import <stdint.h>
#import <stdlib.h>
#import <unistd.h>

typedef size_t (*LC32ProcAvailableMemoryFn)(void);
typedef int (*LC32CSOpsFn)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

static NSString *const kLC32EnvFilename = @"LiveExec32.env";
static NSString *const kLC32GamesDirectoryName = @"LiveExec32-Games";
static NSString *LC32ResolvedJailbreakPath(const char *relativePath) {
    char buffer[PATH_MAX] = {0};
    const char *resolved = LC32ResolveJBRootPath(relativePath, buffer, sizeof(buffer));
    if (resolved != NULL && resolved[0] != '\0') {
        NSString *path = [NSString stringWithUTF8String:resolved];
        if (path.length > 0) {
            return path;
        }
    }
    return [NSString stringWithFormat:@"/var/jb%s", relativePath];
}

static const unsigned int kLC32CSOpsStatus = 0;
static const uint32_t kLC32CSDebugged = 0x10000000u;
static const uint64_t kLC32BytesPerMB = 1024ULL * 1024ULL;
static const uint64_t kLC32BytesPerGB = 1024ULL * 1024ULL * 1024ULL;
static const uint64_t kLC32RAMWarningThresholdBytes = 1536ULL * 1024ULL * 1024ULL; // 1.5 GB
static const uint64_t kLC32RAMCriticalThresholdBytes = 1024ULL * 1024ULL * 1024ULL; // 1.0 GB

typedef NS_ENUM(NSInteger, LC32SettingsSection) {
    LC32SettingsSectionStatus = 0,
    LC32SettingsSectionCompatibility = 1,
    LC32SettingsSectionInstalledGames = 2,
    LC32SettingsSectionGameOverrides = 3,
};

typedef NS_ENUM(NSInteger, LC32StatusRow) {
    LC32StatusRowVersion = 0,
    LC32StatusRowDistributionMode = 1,
    LC32StatusRowJetsamRAM = 2,
    LC32StatusRowJITStatus = 3,
    LC32StatusRowRootFS = 4,
    LC32StatusRowCount = 5,
};

@interface LC32SettingSpec : NSObject
@property(nonatomic, copy, readonly) NSString *key;
@property(nonatomic, copy, readonly) NSString *label;
@property(nonatomic, copy, readonly, nullable) NSString *defaultValue;
@property(nonatomic, copy, readonly, nullable) NSArray<NSString *> *options;

+ (instancetype)switchWithKey:(NSString *)key label:(NSString *)label;
+ (instancetype)pickerWithKey:(NSString *)key
                        label:(NSString *)label
                      options:(NSArray<NSString *> *)options;
@end

@implementation LC32SettingSpec

- (instancetype)initWithKey:(NSString *)key
                      label:(NSString *)label
                    options:(nullable NSArray<NSString *> *)options {
    self = [super init];
    if (self != nil) {
        _key = [key copy];
        _label = [label copy];
        _options = [options copy];
        _defaultValue = options.firstObject;
    }
    return self;
}

+ (instancetype)switchWithKey:(NSString *)key label:(NSString *)label {
    return [[self alloc] initWithKey:key label:label options:nil];
}

+ (instancetype)pickerWithKey:(NSString *)key
                        label:(NSString *)label
                      options:(NSArray<NSString *> *)options {
    return [[self alloc] initWithKey:key label:label options:options];
}

@end

static NSArray<LC32SettingSpec *> *LC32SwitchSpecs(void) {
    static NSArray<LC32SettingSpec *> *specs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        specs = @[
            [LC32SettingSpec switchWithKey:@"LC32_OFFLINE_MODE"
                                     label:@"Offline Mode"],
            [LC32SettingSpec switchWithKey:@"LC32_DISABLE_LEGACY_ADS"
                                     label:@"Disable Legacy Ads"],
            [LC32SettingSpec switchWithKey:@"LC32_PREFER_GLES2_CONTEXT"
                                     label:@"Prefer GLES2 Context"],
            [LC32SettingSpec switchWithKey:@"LC32_NO_GLES3"
                                     label:@"Disable OpenGL ES 3"],
            [LC32SettingSpec switchWithKey:@"LC32_FORCE_GLES1_CONTEXT"
                                     label:@"Force GLES1 Context"],
            [LC32SettingSpec switchWithKey:@"LC32_FORCE_WKWEBVIEW"
                                     label:@"Force WKWebView"],
            [LC32SettingSpec switchWithKey:@"LC32_TRUST_EXPIRED_CERTS"
                                     label:@"Trust Expired Certificates"],
            [LC32SettingSpec switchWithKey:@"LC32_BYPASS_ASSERT_QUEUE"
                                     label:@"Bypass Queue Assertions"],
            [LC32SettingSpec switchWithKey:@"LC32_FIX_TEXTURE_MIN_FILTER"
                                     label:@"Fix Texture Min Filter"],
            [LC32SettingSpec switchWithKey:@"LC32_SHORT_HOME"
                                     label:@"Short Home Path"],
            [LC32SettingSpec switchWithKey:@"LC32_DEFER_FREE"
                                     label:@"Defer Memory Free"],
            [LC32SettingSpec switchWithKey:@"LC32_LEGACY_FONT_FOLDER"
                                     label:@"Legacy Font Folder"],
            [LC32SettingSpec switchWithKey:@"LC32_IPAD_CLASSIC_SCREEN"
                                     label:@"iPad Classic Screen"],
            [LC32SettingSpec switchWithKey:@"LC32_METAL"
                                     label:@"Enable Metal Bridge"],
            [LC32SettingSpec switchWithKey:@"LC32_GKSESSION_LAN"
                                     label:@"LAN Wi-Fi GKSession"],
            [LC32SettingSpec switchWithKey:@"LC32_FORCE_POSIX_LOCALE"
                                     label:@"Force POSIX Decimal Locale (.)"],
            [LC32SettingSpec switchWithKey:@"LC32_DEFER_SYSTEM_GESTURES"
                                     label:@"Defer Home Indicator & Edges"],
            [LC32SettingSpec switchWithKey:@"LC32_FILTER_STATIONARY_TOUCHES"
                                     label:@"Filter Stationary Touches"],
            [LC32SettingSpec switchWithKey:@"LC32_TILT_FROM_GAMEPAD"
                                     label:@"Map Gamepad Stick to Tilt"],
            [LC32SettingSpec switchWithKey:@"LC32_AOT"
                                     label:@"Enable Signed AOT Module"],
        ];
    });
    return specs;
}

static NSArray<LC32SettingSpec *> *LC32PickerSpecs(void) {
    static NSArray<LC32SettingSpec *> *specs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        specs = @[
            [LC32SettingSpec pickerWithKey:@"LC32_ASPECT"
                                     label:@"Aspect Ratio"
                                   options:@[@"auto", @"original", @"3:2", @"4:3", @"16:9", @"wide", @"fill"]],
            [LC32SettingSpec pickerWithKey:@"LC32_CANVAS_SCALE"
                                     label:@"Canvas Scale"
                                   options:@[@"auto", @"1", @"2", @"3"]],
            [LC32SettingSpec pickerWithKey:@"LC32_MAX_FPS"
                                     label:@"Max Frame Rate"
                                   options:@[@"auto", @"30", @"60"]],
            [LC32SettingSpec pickerWithKey:@"LC32_HW_MACHINE"
                                     label:@"Hardware Model"
                                   options:@[@"default", @"iPhone4,1", @"iPhone5,2", @"iPhone6,1", @"iPhone7,2", @"iPad2,1", @"iPad3,4", @"iPad4,1"]],
            [LC32SettingSpec pickerWithKey:@"LC32_IOS_VERSION"
                                     label:@"Reported iOS Version"
                                   options:@[@"default", @"10.3.3", @"9.3.5", @"8.4.1", @"7.1.2", @"6.1.3"]],
            [LC32SettingSpec pickerWithKey:@"LC32_REMOTEIO_LATENCY_MS"
                                     label:@"RemoteIO Latency (ms)"
                                   options:@[@"auto", @"adaptive", @"32", @"64", @"96"]],
            [LC32SettingSpec pickerWithKey:@"LC32_GL_RENDERER"
                                     label:@"GL Renderer String"
                                   options:@[@"default", @"host", @"PowerVR SGX 554", @"PowerVR SGX 543", @"Apple A7 GPU"]],
            [LC32SettingSpec pickerWithKey:@"LC32_MAX_GL_TEXTURE_SIZE"
                                     label:@"Max GL Texture Size"
                                   options:@[@"auto", @"2048", @"4096", @"8192", @"host"]],
            [LC32SettingSpec pickerWithKey:@"LC32_ACCEL_ROTATION"
                                     label:@"Accelerometer Rotation"
                                   options:@[@"auto", @"0", @"90", @"180", @"270"]],
            [LC32SettingSpec pickerWithKey:@"LC32_JIT_TRANSLATIONS"
                                     label:@"JIT Translation Cache"
                                   options:@[@"shared", @"disk", @"off"]],
            [LC32SettingSpec pickerWithKey:@"LC32_EXECUTION_MODE"
                                     label:@"CPU Execution Mode"
                                   options:@[@"auto", @"jit", @"interpreter"]],
        ];
    });
    return specs;
}

static NSSet<NSString *> *LC32ManagedKeys(void) {
    static NSSet<NSString *> *keys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableSet<NSString *> *set = [NSMutableSet set];
        for (LC32SettingSpec *spec in LC32SwitchSpecs()) {
            [set addObject:spec.key];
        }
        for (LC32SettingSpec *spec in LC32PickerSpecs()) {
            [set addObject:spec.key];
        }
        keys = [set copy];
    });
    return keys;
}

static BOOL LC32IsDefaultOrEmptyValue(NSString * _Nullable value) {
    if (value == nil || value.length == 0) {
        return YES;
    }
    NSString *lower = value.lowercaseString;
    return [lower isEqualToString:@"default"] || [lower isEqualToString:@"auto"];
}

static BOOL LC32BoolFromEnvValue(NSString * _Nullable value) {
    if (value == nil || value.length == 0) {
        return NO;
    }
    NSString *lower = value.lowercaseString;
    return ![lower isEqualToString:@"0"] &&
           ![lower isEqualToString:@"false"] &&
           ![lower isEqualToString:@"no"];
}

static BOOL LC32IsLiveContainerMode(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    return lcHome != NULL && lcHome[0] != '\0';
}

static NSString *LC32DistributionModeString(void) {
    if (LC32IsLiveContainerMode()) {
        return @"LiveContainer";
    }
    if (LC32IsRootHideEnvironment()) {
        return @"Jailbreak (RootHide)";
    }
#ifdef LC32_JAILBREAK_PACKAGE
    return @"Jailbreak (.deb)";
#else
    NSString *jbAppPath = LC32ResolvedJailbreakPath("/Applications/LiveExec32.app");
    if ([[NSFileManager defaultManager] fileExistsAtPath:jbAppPath]) {
        return @"Jailbreak (.deb)";
    }
    return @"Standalone";
#endif
}

static NSString *LC32VersionString(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    NSString *shortVersion = [bundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *buildVersion = [bundle objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![shortVersion isKindOfClass:NSString.class] || shortVersion.length == 0) {
        shortVersion = @"Unknown";
    }
    if ([buildVersion isKindOfClass:NSString.class] && buildVersion.length > 0) {
        return [NSString stringWithFormat:@"%@ (%@)", shortVersion, buildVersion];
    }
    return shortVersion;
}

@interface LC32SettingsViewController ()
@property(nonatomic, copy) NSString *envFilePath;
@property(nonatomic, assign) BOOL isGameOverride;
@property(nonatomic, strong) LC32EnvFile *envFile;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *envValues;
@property(nonatomic, strong) NSArray<LC32GameEntry *> *installedGames;
@property(nonatomic, strong) NSMutableArray<NSString *> *gameOverrides;
@property(nonatomic, assign) BOOL hasAvailableMemory;
@property(nonatomic, assign) uint64_t availableMemoryBytes;
@property(nonatomic, assign) BOOL hasCSDebuggedStatus;
@property(nonatomic, assign) BOOL isCSDebugged;
@property(nonatomic, assign) BOOL isRootFSPresent;
@end

@implementation LC32SettingsViewController

+ (NSString *)configurationDirectory {
    NSFileManager *fm = [NSFileManager defaultManager];
    const char *lcHomeEnv = getenv("LC_HOME_PATH");
    if (lcHomeEnv != NULL && lcHomeEnv[0] != '\0') {
        NSString *lcHome = [NSString stringWithUTF8String:lcHomeEnv];
        BOOL isDir = NO;
        if (lcHome.length > 0 &&
            [fm fileExistsAtPath:lcHome isDirectory:&isDir] &&
            isDir &&
            [fm isWritableFileAtPath:lcHome]) {
            return lcHome;
        }
    }

    BOOL isDir = NO;
    NSString *jbPrefsDir = LC32ResolvedJailbreakPath("/var/mobile/Library/Preferences");
    if ([fm fileExistsAtPath:jbPrefsDir isDirectory:&isDir] &&
        isDir &&
        [fm isWritableFileAtPath:jbPrefsDir]) {
        return jbPrefsDir;
    }

    NSString *libraryDir = NSSearchPathForDirectoriesInDomains(
        NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    if (libraryDir.length > 0) {
        return [libraryDir stringByAppendingPathComponent:@"Preferences"];
    }
    return NSTemporaryDirectory();
}

+ (NSString *)gamesDirectory {
    return [[self configurationDirectory] stringByAppendingPathComponent:kLC32GamesDirectoryName];
}

+ (BOOL)isValidBundleIdentifier:(NSString *)bundleIdentifier {
    if (bundleIdentifier.length == 0 || bundleIdentifier.length > 255) {
        return NO;
    }
    if ([bundleIdentifier hasPrefix:@"."] ||
        [bundleIdentifier hasSuffix:@"."] ||
        [bundleIdentifier containsString:@".."] ||
        [bundleIdentifier containsString:@"/"] ||
        [bundleIdentifier containsString:@"\\"]) {
        return NO;
    }
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-"];
    NSCharacterSet *actual = [NSCharacterSet characterSetWithCharactersInString:bundleIdentifier];
    return [allowed isSupersetOfSet:actual];
}

- (instancetype)init {
    NSString *envPath = [[LC32SettingsViewController configurationDirectory]
        stringByAppendingPathComponent:kLC32EnvFilename];
    return [self initWithEnvFilePath:envPath title:@"LiveExec32" isGameOverride:NO];
}

- (instancetype)initForBundleIdentifier:(NSString *)bundleIdentifier {
    NSString *filename = [bundleIdentifier stringByAppendingPathExtension:@"env"];
    NSString *envPath = [[LC32SettingsViewController gamesDirectory]
        stringByAppendingPathComponent:filename];
    return [self initWithEnvFilePath:envPath title:bundleIdentifier isGameOverride:YES];
}

- (instancetype)initWithEnvFilePath:(NSString *)envFilePath
                              title:(NSString *)title
                     isGameOverride:(BOOL)isGameOverride {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (self != nil) {
        _envFilePath = [envFilePath copy];
        _isGameOverride = isGameOverride;
        _envFile = [[LC32EnvFile alloc] initWithPath:_envFilePath];
        _envValues = [NSMutableDictionary dictionary];
        _installedGames = @[];
        _gameOverrides = [NSMutableArray array];
        self.title = title;
    }
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];

    if (self.isGameOverride) {
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    } else {
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
            initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
                                 target:self
                                 action:@selector(promptAddGameOverride)];
        UIRefreshControl *refreshControl = [[UIRefreshControl alloc] init];
        [refreshControl addTarget:self
                           action:@selector(handleRefresh:)
                 forControlEvents:UIControlEventValueChanged];
        self.refreshControl = refreshControl;
    }

    [self reloadAllData];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadAllData];
    [self.tableView reloadData];
}

- (void)handleRefresh:(UIRefreshControl *)sender {
    [self reloadAllData];
    [self.tableView reloadData];
    [sender endRefreshing];
}

- (void)reloadAllData {
    [self loadEnvFile];
    if (!self.isGameOverride) {
        [self refreshRuntimeHealth];
        self.installedGames = [LC32GameLibrary gamesForSettingsPath:self.envFilePath];
        [self loadGameOverrides];
    }
}

- (void)refreshRuntimeHealth {
    LC32ProcAvailableMemoryFn availMemFn = (LC32ProcAvailableMemoryFn)dlsym(
        RTLD_DEFAULT, "os_proc_available_memory");
    if (availMemFn != NULL) {
        self.availableMemoryBytes = (uint64_t)availMemFn();
        self.hasAvailableMemory = (self.availableMemoryBytes > 0);
    } else {
        self.availableMemoryBytes = 0;
        self.hasAvailableMemory = NO;
    }

    LC32CSOpsFn csopsFn = (LC32CSOpsFn)dlsym(RTLD_DEFAULT, "csops");
    if (csopsFn != NULL) {
        uint32_t flags = 0;
        if (csopsFn(getpid(), kLC32CSOpsStatus, &flags, sizeof(flags)) == 0) {
            self.hasCSDebuggedStatus = YES;
            self.isCSDebugged = (flags & kLC32CSDebugged) != 0;
        } else {
            self.hasCSDebuggedStatus = NO;
            self.isCSDebugged = NO;
        }
    } else {
        self.hasCSDebuggedStatus = NO;
        self.isCSDebugged = NO;
    }

    NSString *dyldPath = [NSBundle.mainBundle.bundlePath
        stringByAppendingPathComponent:@"RootFS/usr/lib/dyld"];
    self.isRootFSPresent = [[NSFileManager defaultManager] fileExistsAtPath:dyldPath];
}

- (void)loadEnvFile {
    [self.envValues removeAllObjects];
    if (self.envFile == nil) {
        self.envFile = [[LC32EnvFile alloc] initWithPath:self.envFilePath];
    } else {
        [self.envFile reload];
    }
    for (NSString *key in [self.envFile keys]) {
        if ([self.envFile isEnabled:key]) {
            NSString *value = [self.envFile valueForKey:key];
            if (value.length > 0) {
                self.envValues[key] = value;
            }
        }
    }
}

- (BOOL)saveEnvFile {
    if (self.envFile == nil) {
        self.envFile = [[LC32EnvFile alloc] initWithPath:self.envFilePath];
    }

    NSMutableSet<NSString *> *managedKeys = [LC32ManagedKeys() mutableCopy];
    for (NSString *key in managedKeys) {
        NSString *value = self.envValues[key];
        if (value.length > 0 && !LC32IsDefaultOrEmptyValue(value)) {
            [self.envFile setValue:value forKey:key enabled:YES];
        } else if ([self.envFile isEnabled:key]) {
            [self.envFile disableKey:key];
        }
    }

    // Preserve any non-managed LC32_* keys already set in self.envValues.
    for (NSString *key in self.envValues) {
        if ([managedKeys containsObject:key]) {
            continue;
        }
        NSString *value = self.envValues[key];
        if ([LC32EnvFile isValidKey:key] && [LC32EnvFile isValidValue:value] &&
            value.length > 0) {
            [self.envFile setValue:value forKey:key enabled:YES];
        }
    }

    // Remove the file cleanly when no enabled or commented entries remain.
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![self.envFile hasEnabledEntries] && [self.envFile keys].count == 0) {
        if ([fm fileExistsAtPath:self.envFilePath]) {
            NSError *removeError = nil;
            if (![fm removeItemAtPath:self.envFilePath error:&removeError]) {
                [self presentErrorAlertWithTitle:@"Unable to Save Settings"
                                         message:removeError.localizedDescription];
                return NO;
            }
        }
        return YES;
    }

    NSError *writeError = nil;
    if (![self.envFile save:&writeError]) {
        [self presentErrorAlertWithTitle:@"Unable to Save Settings"
                                 message:writeError.localizedDescription];
        return NO;
    }
    return YES;
}

- (void)loadGameOverrides {
    [self.gameOverrides removeAllObjects];
    NSString *gamesDir = [LC32SettingsViewController gamesDirectory];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:gamesDir isDirectory:&isDir] || !isDir) {
        return;
    }

    NSError *error = nil;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:gamesDir error:&error];
    if (entries == nil) {
        return;
    }

    for (NSString *entry in entries) {
        if (![entry.pathExtension isEqualToString:@"env"]) {
            continue;
        }
        NSString *bundleID = [entry stringByDeletingPathExtension];
        if ([LC32SettingsViewController isValidBundleIdentifier:bundleID]) {
            [self.gameOverrides addObject:bundleID];
        }
    }
    [self.gameOverrides sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
}

- (LC32SettingsSection)logicalSectionForIndex:(NSInteger)section {
    if (self.isGameOverride) {
        return LC32SettingsSectionCompatibility;
    }
    if (self.installedGames.count == 0 && section >= LC32SettingsSectionInstalledGames) {
        return (LC32SettingsSection)(section + 1);
    }
    return (LC32SettingsSection)section;
}

- (NSInteger)switchCount {
    return (NSInteger)LC32SwitchSpecs().count;
}

- (NSInteger)pickerCount {
    return (NSInteger)LC32PickerSpecs().count;
}

- (NSInteger)resetRowIndex {
    return [self switchCount] + [self pickerCount];
}

#pragma mark - UITableViewDataSource

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    if (self.isGameOverride) {
        return 1;
    }
    return self.installedGames.count > 0 ? 4 : 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    switch ([self logicalSectionForIndex:section]) {
        case LC32SettingsSectionStatus:
            return LC32StatusRowCount;
        case LC32SettingsSectionCompatibility:
            return [self switchCount] + [self pickerCount] + 1;
        case LC32SettingsSectionInstalledGames:
            return (NSInteger)self.installedGames.count;
        case LC32SettingsSectionGameOverrides:
            return self.gameOverrides.count > 0 ? (NSInteger)self.gameOverrides.count : 1;
    }
    return 0;
}

- (nullable NSString *)tableView:(UITableView *)tableView
         titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    switch ([self logicalSectionForIndex:section]) {
        case LC32SettingsSectionStatus:
            return @"Runtime Health & Status";
        case LC32SettingsSectionCompatibility:
            return self.isGameOverride
                ? @"Compatibility Overrides"
                : @"Global Compatibility Settings";
        case LC32SettingsSectionInstalledGames:
            return @"Installed 32-Bit Games";
        case LC32SettingsSectionGameOverrides:
            return @"Per-Game Overrides";
    }
    return nil;
}

- (nullable NSString *)tableView:(UITableView *)tableView
         titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    switch ([self logicalSectionForIndex:section]) {
        case LC32SettingsSectionStatus:
            if (LC32IsLiveContainerMode()) {
                return @"To use 32-bit apps, set LiveExec32 as default and launch your app from LiveContainer.";
            }
            return @"LiveExec32 requires installation inside LiveContainer to launch 32-bit apps.";
        case LC32SettingsSectionCompatibility:
            if (self.isGameOverride) {
                return [NSString stringWithFormat:@"Overrides stored in %@. Values set to default or auto are omitted.", self.envFilePath.lastPathComponent];
            }
            return [NSString stringWithFormat:@"Stored in %@. Comments and switched-off entries are preserved.", self.envFilePath.lastPathComponent];
        case LC32SettingsSectionInstalledGames:
            return @"Detected 32-bit apps in Applications/. Tap a game to edit LiveExec32-Games/<folder>.env.";
        case LC32SettingsSectionGameOverrides:
            return @"Overrides live in LiveExec32-Games/<bundleID>.env. Swipe left to delete.";
    }
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView
         cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    switch ([self logicalSectionForIndex:indexPath.section]) {
        case LC32SettingsSectionStatus:
            return [self statusCellForTableView:tableView row:(LC32StatusRow)indexPath.row];
        case LC32SettingsSectionCompatibility:
            return [self compatibilityCellForTableView:tableView row:indexPath.row];
        case LC32SettingsSectionInstalledGames:
            return [self installedGameCellForTableView:tableView row:indexPath.row];
        case LC32SettingsSectionGameOverrides:
            return [self gameOverrideCellForTableView:tableView row:indexPath.row];
    }
    return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
}

- (UITableViewCell *)statusCellForTableView:(UITableView *)tableView row:(LC32StatusRow)row {
    static NSString *const kReuseID = @"LC32StatusCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kReuseID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:kReuseID];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
    switch (row) {
        case LC32StatusRowVersion:
            content.text = @"Version";
            content.secondaryText = LC32VersionString();
            break;
        case LC32StatusRowDistributionMode:
            content.text = @"Distribution Mode";
            content.secondaryText = LC32DistributionModeString();
            break;
        case LC32StatusRowJetsamRAM: {
            content.text = @"Available RAM";
            if (!self.hasAvailableMemory) {
                content.secondaryText = @"Unavailable";
                content.image = [UIImage systemImageNamed:@"circle.fill"];
                content.imageProperties.tintColor = UIColor.secondaryLabelColor;
            } else {
                NSString *formatted;
                if (self.availableMemoryBytes >= kLC32BytesPerGB) {
                    double gb = (double)self.availableMemoryBytes / (double)kLC32BytesPerGB;
                    formatted = [NSString stringWithFormat:@"%.2f GB", gb];
                } else {
                    double mb = (double)self.availableMemoryBytes / (double)kLC32BytesPerMB;
                    formatted = [NSString stringWithFormat:@"%.0f MB", mb];
                }
                if (self.availableMemoryBytes < kLC32RAMCriticalThresholdBytes) {
                    content.secondaryText = [formatted stringByAppendingString:@" (Critical)"];
                    content.imageProperties.tintColor = UIColor.systemRedColor;
                } else if (self.availableMemoryBytes < kLC32RAMWarningThresholdBytes) {
                    content.secondaryText = [formatted stringByAppendingString:@" (Low)"];
                    content.imageProperties.tintColor = UIColor.systemYellowColor;
                } else {
                    content.secondaryText = formatted;
                    content.imageProperties.tintColor = UIColor.systemGreenColor;
                }
                content.image = [UIImage systemImageNamed:@"circle.fill"];
            }
            break;
        }
        case LC32StatusRowJITStatus:
            content.text = @"JIT / CS_DEBUGGED";
            content.image = [UIImage systemImageNamed:@"circle.fill"];
            if (!self.hasCSDebuggedStatus) {
                content.secondaryText = @"Unavailable";
                content.imageProperties.tintColor = UIColor.secondaryLabelColor;
            } else if (self.isCSDebugged) {
                content.secondaryText = @"Enabled";
                content.imageProperties.tintColor = UIColor.systemGreenColor;
            } else {
                content.secondaryText = @"Disabled (No-JIT + AOT Ready)";
                content.imageProperties.tintColor = UIColor.systemOrangeColor;
            }
            break;
        case LC32StatusRowRootFS:
            content.text = @"RootFS Verification";
            if (self.isRootFSPresent) {
                content.secondaryText = @"Verified";
                content.image = [UIImage systemImageNamed:@"checkmark.circle.fill"];
                content.imageProperties.tintColor = UIColor.systemGreenColor;
            } else {
                content.secondaryText = @"Missing";
                content.image = [UIImage systemImageNamed:@"xmark.circle.fill"];
                content.imageProperties.tintColor = UIColor.systemRedColor;
            }
            break;
        case LC32StatusRowCount:
            break;
    }

    cell.contentConfiguration = content;
    return cell;
}

- (UITableViewCell *)compatibilityCellForTableView:(UITableView *)tableView row:(NSInteger)row {
    NSInteger numSwitches = [self switchCount];
    if (row < numSwitches) {
        static NSString *const kSwitchReuseID = @"LC32SwitchCell";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kSwitchReuseID];
        UISwitch *toggle = nil;
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:kSwitchReuseID];
            toggle = [[UISwitch alloc] init];
            [toggle addTarget:self
                       action:@selector(switchValueChanged:)
             forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
        } else if ([cell.accessoryView isKindOfClass:UISwitch.class]) {
            toggle = (UISwitch *)cell.accessoryView;
        } else {
            toggle = [[UISwitch alloc] init];
            [toggle addTarget:self
                       action:@selector(switchValueChanged:)
             forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
        }
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;

        LC32SettingSpec *spec = LC32SwitchSpecs()[(NSUInteger)row];
        UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
        content.text = spec.label;
        content.secondaryText = spec.key;
        content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
        cell.contentConfiguration = content;

        toggle.tag = row;
        toggle.on = LC32BoolFromEnvValue(self.envValues[spec.key]);
        return cell;
    }

    if (row < [self resetRowIndex]) {
        static NSString *const kPickerReuseID = @"LC32PickerCell";
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kPickerReuseID];
        if (cell == nil) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:kPickerReuseID];
        }
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;

        LC32SettingSpec *spec = LC32PickerSpecs()[(NSUInteger)(row - numSwitches)];
        NSString *currentValue = self.envValues[spec.key];
        if (currentValue.length == 0) {
            currentValue = spec.defaultValue ?: @"default";
        }

        UIListContentConfiguration *content = [UIListContentConfiguration valueCellConfiguration];
        content.text = spec.label;
        content.secondaryText = currentValue;
        cell.contentConfiguration = content;
        return cell;
    }

    static NSString *const kResetReuseID = @"LC32ResetCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kResetReuseID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:kResetReuseID];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    UIListContentConfiguration *content = [UIListContentConfiguration cellConfiguration];
    content.text = @"Reset to Defaults";
    content.textProperties.color = UIColor.systemRedColor;
    content.textProperties.alignment = UIListContentTextAlignmentCenter;
    cell.contentConfiguration = content;
    return cell;
}

- (UITableViewCell *)installedGameCellForTableView:(UITableView *)tableView row:(NSInteger)row {
    static NSString *const kInstalledReuseID = @"LC32InstalledGameCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kInstalledReuseID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:kInstalledReuseID];
    }
    cell.accessoryView = nil;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;

    LC32GameEntry *entry = self.installedGames[(NSUInteger)row];
    UIListContentConfiguration *content = [UIListContentConfiguration subtitleCellConfiguration];
    content.text = entry.displayName;
    content.secondaryText = [NSString stringWithFormat:@"%@ \u2022 %@",
        [entry sdkDescription], [entry originalShapeDescription]];
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    content.secondaryTextProperties.numberOfLines = 2;
    content.image = entry.icon ?: [UIImage systemImageNamed:@"gamecontroller"];
    content.imageProperties.maximumSize = CGSizeMake(36.0, 36.0);
    content.imageProperties.cornerRadius = 8.0;
    cell.contentConfiguration = content;
    return cell;
}

- (UITableViewCell *)gameOverrideCellForTableView:(UITableView *)tableView row:(NSInteger)row {
    static NSString *const kGameReuseID = @"LC32GameOverrideCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:kGameReuseID];
    if (cell == nil) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                      reuseIdentifier:kGameReuseID];
    }
    cell.accessoryView = nil;

    UIListContentConfiguration *content = [UIListContentConfiguration cellConfiguration];
    if (self.gameOverrides.count == 0) {
        content.text = @"No Per-Game Overrides";
        content.textProperties.color = UIColor.secondaryLabelColor;
        content.secondaryText = @"Tap + to add a bundle ID (e.g. com.disney.ClubPenguin)";
        content.secondaryTextProperties.color = UIColor.tertiaryLabelColor;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        content.text = self.gameOverrides[(NSUInteger)row];
        content.image = [UIImage systemImageNamed:@"gamecontroller"];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }

    cell.contentConfiguration = content;
    return cell;
}

#pragma mark - UITableViewDelegate

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    LC32SettingsSection section = [self logicalSectionForIndex:indexPath.section];
    if (section == LC32SettingsSectionCompatibility) {
        NSInteger numSwitches = [self switchCount];
        if (indexPath.row >= numSwitches && indexPath.row < [self resetRowIndex]) {
            LC32SettingSpec *spec = LC32PickerSpecs()[(NSUInteger)(indexPath.row - numSwitches)];
            UITableViewCell *cell = [tableView cellForRowAtIndexPath:indexPath];
            [self presentPickerForSpec:spec sourceCell:cell];
        } else if (indexPath.row == [self resetRowIndex]) {
            [self promptResetToDefaults];
        }
    } else if (section == LC32SettingsSectionInstalledGames &&
               indexPath.row >= 0 &&
               (NSUInteger)indexPath.row < self.installedGames.count) {
        LC32GameEntry *entry = self.installedGames[(NSUInteger)indexPath.row];
        LC32SettingsViewController *gameVC = [[LC32SettingsViewController alloc]
            initWithEnvFilePath:entry.settingsPath
                          title:entry.displayName
                 isGameOverride:YES];
        [self.navigationController pushViewController:gameVC animated:YES];
    } else if (section == LC32SettingsSectionGameOverrides && self.gameOverrides.count > 0) {
        NSString *bundleID = self.gameOverrides[(NSUInteger)indexPath.row];
        LC32SettingsViewController *gameVC = [[LC32SettingsViewController alloc]
            initForBundleIdentifier:bundleID];
        [self.navigationController pushViewController:gameVC animated:YES];
    }

    [tableView deselectRowAtIndexPath:indexPath animated:YES];
}

- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)indexPath {
    (void)tableView;
    return ([self logicalSectionForIndex:indexPath.section] == LC32SettingsSectionGameOverrides &&
            self.gameOverrides.count > 0);
}

- (void)tableView:(UITableView *)tableView
    commitEditingStyle:(UITableViewCellEditingStyle)editingStyle
     forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (editingStyle != UITableViewCellEditingStyleDelete) {
        return;
    }
    if ([self logicalSectionForIndex:indexPath.section] != LC32SettingsSectionGameOverrides ||
        indexPath.row < 0 || (NSUInteger)indexPath.row >= self.gameOverrides.count) {
        return;
    }

    NSString *bundleID = self.gameOverrides[(NSUInteger)indexPath.row];
    NSString *filename = [bundleID stringByAppendingPathExtension:@"env"];
    NSString *path = [[LC32SettingsViewController gamesDirectory]
        stringByAppendingPathComponent:filename];
    NSError *error = nil;
    if ([[NSFileManager defaultManager] fileExistsAtPath:path] &&
        ![[NSFileManager defaultManager] removeItemAtPath:path error:&error]) {
        [self presentErrorAlertWithTitle:@"Unable to Delete Override"
                                 message:error.localizedDescription];
        return;
    }

    [self.gameOverrides removeObjectAtIndex:(NSUInteger)indexPath.row];
    if (self.gameOverrides.count == 0) {
        [tableView reloadSections:[NSIndexSet indexSetWithIndex:(NSUInteger)indexPath.section]
                 withRowAnimation:UITableViewRowAnimationAutomatic];
    } else {
        [tableView deleteRowsAtIndexPaths:@[indexPath]
                         withRowAnimation:UITableViewRowAnimationAutomatic];
    }
}

#pragma mark - Actions

- (void)switchValueChanged:(UISwitch *)sender {
    NSInteger row = sender.tag;
    if (row < 0 || row >= [self switchCount]) {
        return;
    }
    LC32SettingSpec *spec = LC32SwitchSpecs()[(NSUInteger)row];
    NSString *previousValue = self.envValues[spec.key];
    if (sender.isOn) {
        self.envValues[spec.key] = @"1";
    } else {
        [self.envValues removeObjectForKey:spec.key];
    }

    if (![self saveEnvFile]) {
        if (previousValue != nil) {
            self.envValues[spec.key] = previousValue;
        } else {
            [self.envValues removeObjectForKey:spec.key];
        }
        [sender setOn:LC32BoolFromEnvValue(previousValue) animated:YES];
    }
}

- (void)presentPickerForSpec:(LC32SettingSpec *)spec sourceCell:(nullable UITableViewCell *)cell {
    NSString *sheetMessage = spec.key;
    if ([spec.key isEqualToString:@"LC32_ASPECT"]) {
        // Reflect 4cdc065 (GTA III 1.3.13): wide forces 16:9 even on SDK 11+
        // and iPhone X launch-art bundles.
        sheetMessage = @"LC32_ASPECT \u2022 wide forces 16:9 (320\u00d7568, or 375\u00d7667 / 414\u00d7736 for iOS 8+ games), even for 3:2 or iPhone X games.";
    }
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:spec.label
                         message:sheetMessage
                  preferredStyle:UIAlertControllerStyleActionSheet];

    NSString *currentValue = self.envValues[spec.key];
    if (currentValue.length == 0) {
        currentValue = spec.defaultValue ?: @"default";
    }

    __weak typeof(self) weakSelf = self;
    for (NSString *option in spec.options) {
        BOOL isSelected = [option isEqualToString:currentValue];
        NSString *actionTitle = isSelected
            ? [NSString stringWithFormat:@"\u2713 %@", option]
            : option;
        UIAlertAction *action = [UIAlertAction
            actionWithTitle:actionTitle
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *selectedAction) {
                        (void)selectedAction;
                        typeof(self) strongSelf = weakSelf;
                        if (strongSelf == nil) {
                            return;
                        }
                        NSString *previousValue = strongSelf.envValues[spec.key];
                        if (LC32IsDefaultOrEmptyValue(option)) {
                            [strongSelf.envValues removeObjectForKey:spec.key];
                        } else {
                            strongSelf.envValues[spec.key] = option;
                        }
                        if (![strongSelf saveEnvFile]) {
                            if (previousValue != nil) {
                                strongSelf.envValues[spec.key] = previousValue;
                            } else {
                                [strongSelf.envValues removeObjectForKey:spec.key];
                            }
                        }
                        [strongSelf.tableView reloadData];
                    }];
        [sheet addAction:action];
    }

    [sheet addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover != nil) {
        if (cell != nil) {
            popover.sourceView = cell;
            popover.sourceRect = cell.bounds;
        } else {
            popover.sourceView = self.tableView;
            popover.sourceRect = CGRectMake(CGRectGetMidX(self.tableView.bounds),
                                            CGRectGetMidY(self.tableView.bounds),
                                            1.0,
                                            1.0);
        }
        popover.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }

    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)promptResetToDefaults {
    NSString *targetName = self.isGameOverride ? self.title : kLC32EnvFilename;
    NSString *message = [NSString stringWithFormat:
        @"Clear all managed compatibility settings in %@?", targetName];
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Reset to Defaults"
                         message:message
                  preferredStyle:UIAlertControllerStyleAlert];

    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Reset"
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
                                                (void)action;
                                                typeof(self) strongSelf = weakSelf;
                                                if (strongSelf == nil) {
                                                    return;
                                                }
                                                NSDictionary<NSString *, NSString *> *backup = [strongSelf.envValues copy];
                                                for (NSString *key in LC32ManagedKeys()) {
                                                    [strongSelf.envValues removeObjectForKey:key];
                                                }
                                                if (![strongSelf saveEnvFile]) {
                                                    strongSelf.envValues = [backup mutableCopy];
                                                }
                                                [strongSelf.tableView reloadData];
                                            }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptAddGameOverride {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:@"Add Game Override"
                         message:@"Enter the app's bundle identifier (e.g. com.disney.ClubPenguin)."
                  preferredStyle:UIAlertControllerStyleAlert];

    [alert addTextFieldWithConfigurationHandler:^(UITextField *textField) {
        textField.placeholder = @"com.example.App";
        textField.autocapitalizationType = UITextAutocapitalizationTypeNone;
        textField.autocorrectionType = UITextAutocorrectionTypeNo;
        textField.spellCheckingType = UITextSpellCheckingTypeNo;
        textField.keyboardType = UIKeyboardTypeASCIICapable;
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel"
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Add"
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                (void)action;
                                                typeof(self) strongSelf = weakSelf;
                                                UIAlertController *strongAlert = weakAlert;
                                                if (strongSelf == nil || strongAlert == nil) {
                                                    return;
                                                }
                                                NSString *raw = strongAlert.textFields.firstObject.text ?: @"";
                                                NSString *bundleID = [raw stringByTrimmingCharactersInSet:
                                                    [NSCharacterSet whitespaceAndNewlineCharacterSet]];
                                                if (![LC32SettingsViewController isValidBundleIdentifier:bundleID]) {
                                                    [strongSelf presentErrorAlertWithTitle:@"Invalid Bundle Identifier"
                                                                                   message:@"Use only letters, numbers, dots, underscores, and hyphens (no '..', '/', or leading/trailing dots)."];
                                                    return;
                                                }
                                                LC32SettingsViewController *gameVC = [[LC32SettingsViewController alloc]
                                                    initForBundleIdentifier:bundleID];
                                                [strongSelf.navigationController pushViewController:gameVC animated:YES];
                                            }]];

    [self presentViewController:alert animated:YES completion:nil];
}

- (void)presentErrorAlertWithTitle:(NSString *)title message:(nullable NSString *)message {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:title
                         message:message ?: @"An unknown error occurred."
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK"
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

@end
