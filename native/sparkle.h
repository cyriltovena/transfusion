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

static NSBundle *directApp(NSDictionary *config, NSString *exe) {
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
    return app;
}

static NSBundle *embeddedInstaller(NSBundle *app) {
    NSString *root = canonical(app.bundlePath);
    NSString *framework = [root stringByAppendingString:@"/Contents/Frameworks/Sparkle.framework"];
    if (![canonical(framework) isEqual:framework]) return nil;
    NSBundle *sdk = [NSBundle bundleWithPath:framework];
    if (![sdk.bundleIdentifier isEqual:@"org.sparkle-project.Sparkle"] ||
        ![sdk.infoDictionary[@"CFBundleShortVersionString"] isEqual:@"2.11.1"] ||
        ![canonical(sdk.executablePath) hasPrefix:[framework stringByAppendingString:@"/"]]) return nil;
    NSString *path = [root stringByAppendingString:@"/Contents/PlugIns/Transfusion.bundle"];
    if (![canonical(path) isEqual:path]) return nil;
    NSBundle *plugin = [NSBundle bundleWithPath:path];
    if (![plugin.bundleIdentifier isEqual:@"dev.cyriltovena.transfusion.driver"] ||
        ![plugin.infoDictionary[@"CFBundleVersion"] isEqual:@"1"] ||
        ![canonical(plugin.executablePath) hasPrefix:[path stringByAppendingString:@"/"]]) return nil;
    return plugin;
}

static NSBundle *directInstaller(NSDictionary *config, NSString *exe) {
    NSBundle *app = directApp(config, exe);
    return app ? embeddedInstaller(app) : nil;
}

static id<TFUpdateDriver> loadDriver(NSBundle *plugin) {
    if (![plugin loadAndReturnError:nil]) return nil;
    Class cls = plugin.principalClass;
    if (!cls || ![[NSBundle bundleForClass:cls].bundlePath isEqual:plugin.bundlePath] ||
        ![cls conformsToProtocol:@protocol(TFUpdateDriver)]) return nil;
    return [cls new];
}
