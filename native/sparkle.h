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
    return [url.scheme isEqual:@"https"] && url.host.length && !url.user && !url.password && key.length == 32;
}

static BOOL directIdentity(NSDictionary *config, NSBundle *app, NSString *exe, NSString *home) {
    NSDictionary *info = app.infoDictionary;
    if (![exe isEqual:app.executablePath] || !safeFeed(info)) return NO;
    NSDictionary *request = @{
        @"home": home, @"path": app.bundlePath, @"exe": exe, @"bundle": bundleIdentity(info),
        @"current": config[@"current"] ?: @"", @"bundle_id": config[@"bundle_id"] ?: @"",
        @"feed": @{
            @"signed_feed": info[@"SURequireSignedFeed"] ?: NSNull.null,
            @"match_bundle": info[@"SURequireFeedBundleIdentifier"] ?: NSNull.null,
            @"verify_before_extraction": info[@"SUVerifyUpdateBeforeExtraction"] ?: NSNull.null,
            @"failure_expiration": info[@"SUSignedFeedFailureExpirationInterval"] ?: NSNull.null,
            @"package_updates": info[@"SUAllowsPackageUpdates"] ?: NSNull.null,
            @"automatic_checks": info[@"SUEnableAutomaticChecks"] ?: NSNull.null,
            @"automatic_updates": info[@"SUAutomaticallyUpdate"] ?: NSNull.null
        }
    };
    if (![NSJSONSerialization isValidJSONObject:request]) return NO;
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    return tf_inspect(TFDirectIdentity, bytes.bytes, bytes.length, NULL, 0, NULL, 0) == 1;
}

static NSBundle *directApp(NSDictionary *config, NSString *exe) {
    NSBundle *app = NSBundle.mainBundle;
    return directIdentity(config, app, exe, NSHomeDirectory()) && signedBundle(app.bundlePath) ? app : nil;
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
