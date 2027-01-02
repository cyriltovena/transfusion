// Homebrew alone installs packages. Git may fast-forward a verified tap. Run these checks on a worker queue.
#import <Foundation/Foundation.h>
#import "files.m"
#import "tap.h"

typedef NS_ENUM(uint64_t, TFSource) {
    TFUnknown, TFUnavailable, TFPinned, TFReady, TFDirect, TFInspectionFailed, TFStale
};

static NSDictionary *json(NSData *data) {
    return data ? dictionary([NSJSONSerialization JSONObjectWithData:data options:0 error:nil]) : nil;
}

// The only callback into the package is read-only. Blood returns the
// verified identity. Native code owns process execution and ARC lifetimes.
typedef NS_ENUM(uint64_t, TFInspection) { TFLocation, TFDirectIdentity, TFBrewInfo };
extern uint64_t tf_inspect(TFInspection, const uint8_t *, size_t, const uint8_t *, size_t, uint8_t *, size_t);

static NSDictionary *inspect(NSDictionary *request) {
    @autoreleasepool {
        NSData *bytes = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
        uint8_t reply[8192];
        uint64_t size = tf_inspect(TFLocation, bytes.bytes, bytes.length, NULL, 0, reply, sizeof reply);
        return size && size <= sizeof reply ? json([NSData dataWithBytes:reply length:size]) : nil;
    }
}

@interface TFKeg : NSObject
@property(copy) NSDictionary *request, *identity;
@property(readonly) NSString *formula, *version;
@property(readonly) BOOL cask;
- (NSString *)target:(NSString *)version;
- (TFSource)probe:(NSString *)next;
- (TFSource)check:(NSString *)next cancelled:(BOOL (^)(void))cancelled __attribute__((objc_direct));
- (NSString *)upgrade:(NSString *)next __attribute__((objc_direct));
@end

@implementation TFKeg
- (NSString *)formula { return self.identity[@"formula"]; }
- (NSString *)version { return self.request[@"current"]; }
- (BOOL)cask { return [self.identity[@"cask"] boolValue]; }

- (NSDictionary *)verify:(NSString *)version {
    NSMutableDictionary *request = self.request.mutableCopy;
    request[@"version"] = version;
    NSDictionary *now = inspect(request);
    if (![now[@"prefix"] isEqual:self.identity[@"prefix"]] ||
        ![now[@"formula"] isEqual:self.formula] || ![now[@"cask"] isEqual:self.identity[@"cask"]]) return nil;
    return now;
}

- (NSString *)target:(NSString *)version { return [self verify:version][@"path"]; }

- (NSData *)brew:(NSString *)brew arguments:(NSArray *)args {
    if (!brew.length) return nil;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:brew];
    task.arguments = args;
    task.currentDirectoryURL = [NSURL fileURLWithPath:@"/"];
    task.environment = @{@"HOME": NSHomeDirectory(), @"USER": NSUserName(),
        @"PATH": [self.identity[@"prefix"] stringByAppendingString:@"/bin:/usr/bin:/bin:/usr/sbin:/sbin"],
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
    NSDictionary *verified = [self verify:self.version];
    if (!verified) return TFUnknown;
    if ([verified[@"pinned"] boolValue]) return TFPinned;
    if (!next.length) return TFUnavailable;
    NSArray *args = @[@"info", @"--json=v2", self.cask ? @"--cask" : @"--formula", self.formula];
    NSData *data = [self brew:verified[@"brew"] arguments:args];
    NSDictionary *target = @{@"name": self.formula, @"installed": self.version, @"target": next, @"cask": @(self.cask)};
    NSData *request = [NSJSONSerialization dataWithJSONObject:target options:0 error:nil];
    TFSource source = tf_inspect(TFBrewInfo, request.bytes, request.length, data.bytes, data.length, NULL, 0);
    return source == TFReady || source == TFUnavailable || source == TFPinned || source == TFStale
        ? source : TFInspectionFailed;
}

// Only the full updater can request this. Keep checks for Session read-only.
- (TFSource)check:(NSString *)next cancelled:(BOOL (^)(void))cancelled {
    TFSource source = [self probe:next];
    if (source != TFStale) return source;
    if (cancelled()) return TFUnavailable;
    NSDictionary *verified = [self verify:self.version];
    if (!verified || [verified[@"pinned"] boolValue]) return TFUnavailable;
    // The Blood receipt verifier has already restricted all three components.
    NSArray *parts = [self.formula componentsSeparatedByString:@"/"];
    NSString *repo = [NSString stringWithFormat:@"%@/homebrew-%@", parts[0], parts[1]];
    NSString *prefix = verified[@"prefix"];
    NSString *root = [canonical(verified[@"brew"]) stringByDeletingLastPathComponent].stringByDeletingLastPathComponent;
    if (![root isEqual:prefix] && ![root isEqual:[prefix stringByAppendingString:@"/Homebrew"]]) return TFUnavailable;
    NSString *path = [root stringByAppendingFormat:@"/Library/Taps/%@", repo];
    NSString *url = [@"https://github.com/" stringByAppendingString:repo];
    if (![canonical(path) isEqual:path]) return TFUnavailable;
    NSString *origin = tapGit(path, @[@"remote", @"get-url", @"origin"]);
    if ([origin isEqual:[url stringByAppendingString:@".git"]]) url = origin;
    if (!cleanTap(path, url) || cancelled()) return TFUnavailable;
    if (!tapGit(path, @[@"fetch", @"--quiet", @"--no-tags", @"--no-recurse-submodules",
        @"--no-auto-maintenance", @"--no-write-fetch-head", @"--refmap=", url,
        @"refs/heads/main:refs/remotes/origin/main"])) return TFInspectionFailed;
    if (cancelled() || !cleanTap(path, url)) return TFUnavailable;
    verified = [self verify:self.version];
    if (!verified || [verified[@"pinned"] boolValue] || cancelled()) return TFUnavailable;
    if (!tapGit(path, @[@"merge", @"--ff-only", @"--no-autostash", @"--no-overwrite-ignore",
        @"--no-edit", @"refs/remotes/origin/main"])) return TFInspectionFailed;
    if (cancelled()) return TFUnavailable;
    source = [self probe:next];
    return source == TFStale ? TFUnavailable : source;
}

- (NSString *)upgrade:(NSString *)next {
    NSDictionary *verified = [self verify:self.version];
    if (!verified || [verified[@"pinned"] boolValue]) return nil;
    NSArray *args = @[@"upgrade", self.cask ? @"--cask" : @"--formula", self.formula];
    if (![self brew:verified[@"brew"] arguments:args]) return nil;
    return [self target:next];
}
@end

static TFKeg *detectKeg(NSDictionary *config, NSString *exe, NSArray<NSString *> *prefixes) {
    if (!exe || ![config[@"formula"] length]) return nil;
    NSMutableDictionary *request = config.mutableCopy;
    request[@"exe"] = exe;
    request[@"prefixes"] = prefixes;
    request[@"version"] = config[@"current"];
    NSDictionary *identity = inspect(request);
    if (!identity) return nil;
    TFKeg *keg = [TFKeg new];
    keg.request = request;
    keg.identity = identity;
    return keg;
}
