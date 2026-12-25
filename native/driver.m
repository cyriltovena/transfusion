// Built by the direct-app staging script against the pinned SDK.
#import "driver.h"
#import <Sparkle/Sparkle.h>

@interface TFDriver : NSObject <TFUpdateDriver, SPUUserDriver, SPUUpdaterDelegate>
@property(strong) SPUUpdater *updater;
@property(copy) NSString *version;
@property(copy) void (^report)(TFState, uint64_t);
@property(copy) void (^ready)(SPUUserUpdateChoice);
@property uint64_t expected, received;
@property BOOL approved;
@end

@implementation TFDriver
- (BOOL)sessionInProgress { return self.updater.sessionInProgress; }
- (BOOL)readyToRestart { return self.ready != nil; }

- (BOOL)prepare {
    if (self.updater) return YES;
    NSBundle *app = NSBundle.mainBundle;
    NSString *expected = [app.privateFrameworksPath stringByAppendingPathComponent:@"Sparkle.framework"];
    if (![[NSBundle bundleForClass:SPUUpdater.class].bundlePath isEqual:expected]) return NO;
    SPUUpdater *updater = [[SPUUpdater alloc] initWithHostBundle:app applicationBundle:app userDriver:self delegate:self];
    if (![updater startUpdater:nil]) return NO;
    self.updater = updater;
    return YES;
}

- (BOOL)startVersion:(NSString *)version {
    if (![self prepare]) return NO;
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
    reply([[SUUpdatePermissionResponse alloc] initWithAutomaticUpdateChecks:NO sendSystemProfile:NO]);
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
