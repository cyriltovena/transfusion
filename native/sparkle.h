// The tap build has no Sparkle dependency. Type-check the same driver against
// the pinned SDK in the native tests. Resolve the framework only in direct apps.
#if __has_include(<Sparkle/Sparkle.h>)
#import <Sparkle/Sparkle.h>
#define TF_PROTOCOLS <SPUUserDriver, SPUUpdaterDelegate>
#else
#define TF_PROTOCOLS
@class SPUUpdatePermissionRequest, SPUDownloadData;
enum { SPUUserUpdateStageInstalling = 2 };
@interface SPUUserUpdateState : NSObject
@property(readonly) NSInteger stage;
@end
typedef NSInteger SPUUpdateCheck;
typedef NS_ENUM(NSInteger, SPUUserUpdateChoice) {
    SPUUserUpdateChoiceSkip, SPUUserUpdateChoiceInstall, SPUUserUpdateChoiceDismiss
};
enum { SPUAppcastSigningValidationStatusSucceeded = 1, SPUUpdateCheckUpdates = 0 };
@interface SUAppcastItem : NSObject
@property(readonly) NSInteger signingValidationStatus;
@property(readonly) NSString *displayVersionString, *installationType;
@property(readonly) NSURL *fileURL;
@end
@interface SUUpdatePermissionResponse : NSObject
- (instancetype)initWithAutomaticUpdateChecks:(BOOL)checks sendSystemProfile:(BOOL)profile;
@end
@interface SPUUpdater : NSObject
- (instancetype)initWithHostBundle:(NSBundle *)host applicationBundle:(NSBundle *)app userDriver:(id)driver delegate:(id)delegate;
- (BOOL)startUpdater:(NSError **)error;
@property(readonly) BOOL canCheckForUpdates, sessionInProgress;
- (void)checkForUpdates;
@end
#endif

#import <Security/Security.h>

static BOOL signedBundle(NSString *path) {
    SecStaticCodeRef code = NULL;
    if (SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                    kSecCSDefaultFlags, &code) != errSecSuccess) return NO;
    OSStatus status = SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckNestedCode, NULL);
    CFRelease(code);
    return status == errSecSuccess;
}

static BOOL safeFeed(NSDictionary *info) {
    if (![info[@"SUFeedURL"] isKindOfClass:NSString.class] || ![info[@"SUPublicEDKey"] isKindOfClass:NSString.class]) return NO;
    NSURL *url = [NSURL URLWithString:info[@"SUFeedURL"] ?: @""];
    NSData *key = [[NSData alloc] initWithBase64EncodedString:info[@"SUPublicEDKey"] ?: @"" options:0];
    return [url.scheme isEqual:@"https"] && url.host.length && !url.user && !url.password && key.length == 32 &&
        [info[@"SURequireSignedFeed"] isEqual:@YES] && [info[@"SURequireFeedBundleIdentifier"] isEqual:@YES] &&
        [info[@"SUVerifyUpdateBeforeExtraction"] isEqual:@YES] &&
        [info[@"SUSignedFeedFailureExpirationInterval"] isEqual:@0] &&
        [info[@"SUAllowsPackageUpdates"] isEqual:@NO] && [info[@"SUEnableAutomaticChecks"] isEqual:@NO] &&
        [info[@"SUAutomaticallyUpdate"] isEqual:@NO];
}

static NSBundle *directFramework(NSDictionary *config, NSString *exe) {
    NSBundle *app = NSBundle.mainBundle;
    NSString *path = app.bundlePath;
    NSString *parent = path.stringByDeletingLastPathComponent;
    if (![parent isEqual:@"/Applications"] &&
        ![parent isEqual:[NSHomeDirectory() stringByAppendingString:@"/Applications"]]) return nil;
    NSString *version = config[@"current"];
    if ([version hasPrefix:@"v"]) version = [version substringFromIndex:1];
    if (!config[@"bundle_id"] || ![path.pathExtension isEqual:@"app"] ||
        ![canonical(path) isEqual:path] || ![exe isEqual:app.executablePath] ||
        ![app.bundleIdentifier isEqual:config[@"bundle_id"]] ||
        ![app.infoDictionary[@"CFBundleShortVersionString"] isEqual:version] ||
        !safeFeed(app.infoDictionary) || !signedBundle(path)) return nil;
    NSString *framework = [path stringByAppendingString:@"/Contents/Frameworks/Sparkle.framework"];
    if (![canonical(framework) isEqual:framework]) return nil;
    NSBundle *sdk = [NSBundle bundleWithPath:framework];
    if (![sdk.bundleIdentifier isEqual:@"org.sparkle-project.Sparkle"] ||
        ![sdk.infoDictionary[@"CFBundleShortVersionString"] isEqual:@"2.11.1"] ||
        ![canonical(sdk.executablePath) hasPrefix:[framework stringByAppendingString:@"/"]]) return nil;
    return sdk;
}

@interface TFDriver : NSObject TF_PROTOCOLS
@property(strong) SPUUpdater *updater;
@property(copy) NSString *version;
@property(copy) void (^report)(TFState, uint64_t);
@property(copy) void (^ready)(SPUUserUpdateChoice);
@property uint64_t expected, received;
@property BOOL approved;
@end

@implementation TFDriver
- (BOOL)start:(NSBundle *)sdk version:(NSString *)version {
    if (!self.updater) {
        if (![sdk loadAndReturnError:nil]) return NO;
        Class cls = [sdk classNamed:@"SPUUpdater"];
        if (!cls || ![[NSBundle bundleForClass:cls].bundlePath isEqual:sdk.bundlePath]) return NO;
        NSBundle *app = NSBundle.mainBundle;
        SPUUpdater *updater = [[cls alloc] initWithHostBundle:app applicationBundle:app userDriver:self delegate:self];
        if (![updater startUpdater:nil]) return NO;
        self.updater = updater;
    }
    if (!self.updater.canCheckForUpdates || self.updater.sessionInProgress) return NO;
    self.version = version;
    self.approved = NO;
    self.received = self.expected = 0;
    [self.updater checkForUpdates];
    return YES;
}
- (BOOL)updater:(SPUUpdater *)updater mayPerformUpdateCheck:(SPUUpdateCheck)check error:(NSError **)error {
    return check == SPUUpdateCheckUpdates && self.version != nil;
}
- (NSString *)feedURLStringForUpdater:(SPUUpdater *)updater {
    return NSBundle.mainBundle.infoDictionary[@"SUFeedURL"];
}
- (BOOL)updaterShouldPromptForPermissionToCheckForUpdates:(SPUUpdater *)updater { return NO; }
- (BOOL)updater:(SPUUpdater *)updater shouldDownloadReleaseNotesForUpdate:(SUAppcastItem *)item { return NO; }
- (BOOL)updaterShouldRelaunchApplication:(SPUUpdater *)updater { return self.approved; }
- (void)showUpdatePermissionRequest:(SPUUpdatePermissionRequest *)request reply:(void (^)(SUUpdatePermissionResponse *))reply {
    reply([[NSClassFromString(@"SUUpdatePermissionResponse") alloc] initWithAutomaticUpdateChecks:NO sendSystemProfile:NO]);
}
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))cancel {}
- (void)showUpdateFoundWithAppcastItem:(SUAppcastItem *)item state:(SPUUserUpdateState *)state reply:(void (^)(SPUUserUpdateChoice))reply {
    if (item.signingValidationStatus != SPUAppcastSigningValidationStatusSucceeded ||
        ![item.displayVersionString isEqual:self.version] || ![item.fileURL.scheme isEqual:@"https"] ||
        ![item.installationType isEqual:@"application"]) {
        self.report(TFSignature, 101);
        reply(SPUUserUpdateChoiceDismiss);
        return;
    }
    if (state.stage == SPUUserUpdateStageInstalling) {
        [self showReadyToInstallAndRelaunch:reply];
        return;
    }
    reply(SPUUserUpdateChoiceInstall);
}
- (void)showUpdateReleaseNotesWithDownloadData:(SPUDownloadData *)data {}
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)error {}
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))ack {
    self.report(TFProvider, 101);
    ack();
}
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))ack {
    self.ready = nil;
    self.report(TFUpgrade, 101);
    ack();
}
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))cancel {}
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length { self.expected = length; }
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length {
    self.received += length;
    if (self.expected) self.report(TFInstalling, MIN(100., 100. * self.received / self.expected));
}
- (void)showDownloadDidStartExtractingUpdate { self.report(TFInstalling, 0); }
- (void)showExtractionReceivedProgress:(double)progress { self.report(TFInstalling, 100 * progress); }
- (void)showReadyToInstallAndRelaunch:(void (^)(SPUUserUpdateChoice))reply {
    self.ready = reply;
    self.report(TFRestartRequired, 100);
}
- (void)approve {
    void (^reply)(SPUUserUpdateChoice) = self.ready;
    self.ready = nil;
    self.approved = YES;
    reply(SPUUserUpdateChoiceInstall);
}
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry {
    // Never force or retry termination after a host veto.
}
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))ack { ack(); }
- (void)dismissUpdateInstallation {}
- (void)updater:(SPUUpdater *)updater didFinishUpdateCycleForUpdateCheck:(SPUUpdateCheck)check error:(NSError *)error {
    if (self.version && !self.approved) self.report(TFProvider, 101);
    self.version = nil;
    self.ready = nil;
}
@end
