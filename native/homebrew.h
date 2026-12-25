// Homebrew is the only writer. Run these checks on a worker queue.
#import <Foundation/Foundation.h>
#import <sys/stat.h>

typedef NS_ENUM(uint64_t, TFSource) {
    TFUnknown, TFUnavailable, TFPinned, TFReady, TFDirect, TFInspectionFailed
};

static NSString *canonical(NSString *path) {
    char resolved[PATH_MAX];
    if (!path || !realpath(path.fileSystemRepresentation, resolved)) return nil;
    return [NSString stringWithUTF8String:resolved];
}

static BOOL matches(NSString *s, NSString *pattern) {
    return [s isKindOfClass:NSString.class] &&
        [s rangeOfString:pattern options:NSRegularExpressionSearch].length == s.length && s.length > 0;
}

static NSDictionary *dictionary(id value) {
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}

static NSDictionary *json(NSData *data) {
    return data ? dictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) : nil;
}

@interface TFKeg : NSObject
@property(copy) NSString *prefix, *formula, *version, *relative, *bundleID;
@property(copy) NSString *caskExecutable;
- (NSString *)target:(NSString *)version;
- (TFSource)probe:(NSString *)next;
- (NSString *)upgrade:(NSString *)next __attribute__((objc_direct));
@end

@implementation TFKeg
- (NSString *)name { return self.formula.lastPathComponent; }

- (BOOL)pinned {
    NSString *dir = self.caskExecutable ? @"pinned_casks" : @"pinned";
    NSString *path = [self.prefix stringByAppendingFormat:@"/var/homebrew/%@/%@", dir, self.name];
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) == 0 || errno != ENOENT;
}

// A cask moves its bundle outside the prefix. Require the exact receipt and
// staged link to this executable, including after Homebrew replaces the app.
- (NSString *)caskTarget:(NSString *)version {
    NSString *root = [self.prefix stringByAppendingFormat:@"/Caskroom/%@", self.name];
    NSString *receipt = [root stringByAppendingString:@"/.metadata/INSTALL_RECEIPT.json"];
    if (![canonical(receipt) isEqual:receipt]) return nil;
    NSDictionary *tab = json([NSData dataWithContentsOfFile:receipt]);
    NSDictionary *source = dictionary(tab[@"source"]);
    if (![source[@"tap"] isEqual:self.formula.stringByDeletingLastPathComponent] ||
        ![source[@"version"] isEqual:version]) return nil;
    NSString *exe = self.caskExecutable;
    NSString *app = exe.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    if (![app.pathExtension isEqual:@"app"] || ![canonical(exe) isEqual:exe] ||
        ![NSFileManager.defaultManager isExecutableFileAtPath:exe]) return nil;
    // NSBundle caches Info.plist for the lifetime of the running process.
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:
        [NSURL fileURLWithPath:[app stringByAppendingString:@"/Contents/Info.plist"]] error:nil];
    if (![info[@"CFBundleIdentifier"] isEqual:self.bundleID] ||
        ![info[@"CFBundleShortVersionString"] isEqual:version] ||
        ![info[@"CFBundleExecutable"] isEqual:exe.lastPathComponent] ||
        ![[app stringByAppendingFormat:@"/Contents/MacOS/%@", exe.lastPathComponent] isEqual:exe]) return nil;
    NSArray *artifacts = tab[@"uninstall_artifacts"];
    if (![artifacts isKindOfClass:NSArray.class]) return nil;
    for (id artifact in artifacts) {
        id paths = dictionary(artifact)[@"app"];
        if (![paths isKindOfClass:NSArray.class] || ![paths count]) continue;
        NSString *path = [paths firstObject];
        if (![path isKindOfClass:NSString.class] || path.isAbsolutePath ||
            [path.pathComponents containsObject:@".."] || ![path.lastPathComponent isEqual:app.lastPathComponent]) continue;
        NSString *link = [root stringByAppendingFormat:@"/%@/%@", version, path];
        struct stat st;
        if ([canonical(link.stringByDeletingLastPathComponent) isEqual:link.stringByDeletingLastPathComponent] &&
            lstat(link.fileSystemRepresentation, &st) == 0 && S_ISLNK(st.st_mode) && [canonical(link) isEqual:app]) return app;
    }
    return nil;
}

- (NSString *)target:(NSString *)version {
    if (self.caskExecutable) return [self caskTarget:version];
    NSString *root = [self.prefix stringByAppendingFormat:@"/Cellar/%@/%@", self.name, version];
    NSString *opt = [self.prefix stringByAppendingFormat:@"/opt/%@", self.name];
    if (![canonical(opt) isEqual:root]) return nil;
    NSString *receipt = [root stringByAppendingString:@"/INSTALL_RECEIPT.json"];
    if (![canonical(receipt) isEqual:receipt]) return nil;
    NSDictionary *tab = json([NSData dataWithContentsOfFile:receipt]);
    if (![dictionary(tab[@"source"])[@"tap"] isEqual:self.formula.stringByDeletingLastPathComponent]) return nil;
    NSString *exe = [root stringByAppendingPathComponent:self.relative];
    if (![canonical(exe) isEqual:exe] || ![NSFileManager.defaultManager isExecutableFileAtPath:exe]) return nil;
    if ([self.relative hasPrefix:@"bin/"]) return exe;
    NSString *app = exe.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
    NSBundle *bundle = [NSBundle bundleWithPath:app];
    if (![bundle.bundleIdentifier isEqual:self.bundleID] || ![canonical(bundle.executablePath) isEqual:exe] ||
        ![bundle.infoDictionary[@"CFBundleShortVersionString"] isEqual:version]) return nil;
    return app;
}

- (NSData *)brew:(NSArray *)args {
    NSString *brew = [self.prefix stringByAppendingString:@"/bin/brew"];
    NSString *resolved = canonical(brew);
    if (![resolved isEqual:brew] && ![resolved isEqual:[self.prefix stringByAppendingString:@"/Homebrew/bin/brew"]]) return nil;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:brew];
    task.arguments = args;
    task.currentDirectoryURL = [NSURL fileURLWithPath:@"/"];
    task.environment = @{@"HOME": NSHomeDirectory(), @"USER": NSUserName(),
        @"PATH": [self.prefix stringByAppendingString:@"/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
        @"HOMEBREW_NO_AUTO_UPDATE": @"1", @"HOMEBREW_NO_INSTALL_CLEANUP": @"1",
        @"HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK": @"1", @"HOMEBREW_NO_ANALYTICS": @"1",
        @"HOMEBREW_NO_ENV_HINTS": @"1", @"NONINTERACTIVE": @"1"};
    task.standardInput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    NSPipe *output = [NSPipe pipe];
    BOOL info = [args.firstObject isEqual:@"info"];
    task.standardOutput = info ? (id)output : NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:nil]) return nil;
    if (info) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC),
            dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (task.running) [task terminate];
            });
    }
    NSData *data = info ? [output.fileHandleForReading readDataToEndOfFile] : NSData.data;
    [task waitUntilExit];
    return task.terminationStatus == 0 ? data : nil;
}

- (TFSource)probe:(NSString *)next {
    if (![self target:self.version]) return TFUnknown;
    if ([self pinned]) return TFPinned;
    if (!next.length) return TFUnavailable;
    BOOL cask = self.caskExecutable != nil;
    NSArray *args = @[@"info", @"--json=v2", cask ? @"--cask" : @"--formula", self.formula];
    NSArray *rows = json([self brew:args])[cask ? @"casks" : @"formulae"];
    if (![rows isKindOfClass:NSArray.class] || rows.count != 1) return TFInspectionFailed;
    NSDictionary *row = dictionary(rows.firstObject);
    NSString *latest = cask ? row[@"version"] : dictionary(row[@"versions"])[@"stable"];
    if (![row[cask ? @"full_token" : @"full_name"] isEqual:self.formula] ||
        ![row[cask ? @"installed" : @"linked_keg"] isEqual:self.version]) return TFInspectionFailed;
    if (row[@"pinned"] == (__bridge id)kCFBooleanTrue) return TFPinned;
    if (row[@"pinned"] != (__bridge id)kCFBooleanFalse ||
        (row[@"outdated"] != (__bridge id)kCFBooleanTrue && row[@"outdated"] != (__bridge id)kCFBooleanFalse) ||
        ![latest isKindOfClass:NSString.class] || !latest.length) return TFInspectionFailed;
    return [row[@"outdated"] boolValue] && [latest isEqual:next] ? TFReady : TFUnavailable;
}

- (NSString *)upgrade:(NSString *)next {
    if ([self probe:next] != TFReady || [self pinned] || ![self target:self.version]) return nil;
    if (![self brew:@[@"upgrade", self.caskExecutable ? @"--cask" : @"--formula", self.formula]]) return nil;
    return [self target:next];
}
@end

static TFKeg *detectKeg(NSDictionary *config, NSString *exe, NSArray<NSString *> *prefixes) {
    NSString *formula = config[@"formula"];
    if (!matches(formula, @"[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9-]*")) return nil;
    NSString *name = formula.lastPathComponent;
    NSString *version = config[@"current"];
    if ([version hasPrefix:@"v"]) version = [version substringFromIndex:1];
    if (!matches(version, @"[0-9]+\\.[0-9]+\\.[0-9]+")) return nil;
    if (exe.length && [config[@"bundle_id"] length] && [exe containsString:@".app/Contents/MacOS/"]) {
        NSString *owner = formula.pathComponents.firstObject;
        for (NSString *prefix in prefixes) {
            TFKeg *cask = [TFKeg new];
            cask.prefix = prefix;
            cask.formula = [formula.stringByDeletingLastPathComponent stringByAppendingFormat:@"/%@-%@", owner, name];
            cask.version = version;
            cask.bundleID = config[@"bundle_id"];
            cask.caskExecutable = exe;
            if ([cask target:version]) return cask;
        }
    }
    for (NSString *prefix in prefixes) {
        NSString *root = [prefix stringByAppendingFormat:@"/Cellar/%@/%@/", name, version];
        if (![exe hasPrefix:root]) continue;
        NSString *relative = [exe substringFromIndex:root.length];
        if (![relative isEqual:[@"bin/" stringByAppendingString:name]]) {
            NSArray *parts = relative.pathComponents;
            if (parts.count != 5 || ![parts[0] isEqual:@"libexec"] || ![parts[1] hasSuffix:@".app"] ||
                ![parts[2] isEqual:@"Contents"] || ![parts[3] isEqual:@"MacOS"] ||
                ![config[@"bundle_id"] length]) return nil;
        }
        TFKeg *keg = [TFKeg new];
        keg.prefix = prefix;
        keg.formula = formula;
        keg.version = version;
        keg.relative = relative;
        keg.bundleID = config[@"bundle_id"];
        if ([keg target:version]) return keg;
    }
    return nil;
}
