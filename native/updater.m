#import <AppKit/AppKit.h>
#import <libproc.h>
#import <stdbool.h>
#import "homebrew.h"
#import "driver.h"
#import "sparkle.h"

static NSString *runningExecutable(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), path, sizeof path) <= 0) return nil;
    return canonical([NSString stringWithUTF8String:path]);
}

static const size_t maxBody = 1024 * 1024;

static TFState responseState(NSHTTPURLResponse *http, NSURL *expected) {
    if (![http isKindOfClass:NSHTTPURLResponse.class] || ![http.URL isEqual:expected]) return TFBadResponse;
    if (http.statusCode == 200) return TFResponse;
    if (http.statusCode == 429 || (http.statusCode == 403 &&
        ([[http valueForHTTPHeaderField:@"X-RateLimit-Remaining"] isEqual:@"0"] ||
         [http valueForHTTPHeaderField:@"Retry-After"]))) return TFRateLimit;
    return TFHttp;
}

typedef NSBundle *(*TFDirectProbe)(NSDictionary *, NSString *);

@interface TFSession : NSObject <NSURLSessionDataDelegate>
@property uint64_t token, http, percent;
@property TFState state;
@property TFSource source;
@property TFDirectProbe directProbe;
@property(copy) NSDictionary *config;
@property(weak) NSURLSessionDataTask *request;
@property(strong) NSMutableData *data;
@property(copy) NSData *savedRelease;
@property BOOL automatic;
@property(nonatomic, copy, direct) void (^simulate)(TFSession *);
@property(strong) TFKeg *keg;
@property(copy) NSString *next, *launchPath;
@property(strong) NSPanel *panel;
@property(strong) NSProgressIndicator *bar;
@end

static TFSession *current;
static id<TFUpdateDriver> driver;
static double nextCheck;

@implementation TFSession
// Direct methods stay out of the Objective-C method list, so the linker can
// discard install, transition and upgrade together when tf_install is unused.
- (void)transition:(TFState)state percent:(uint64_t)percent __attribute__((objc_direct)) {
    self.state = state;
    self.percent = percent;
    if (state != TFInstalling) {
        [self.panel orderOut:nil];
        self.panel = nil;
        self.bar = nil;
        return;
    }
    if (![self.config[@"install_ui"] boolValue] || !NSApp) return;
    if (!self.panel) {
        self.panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0,0,320,58)
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        self.panel.title = @"Installing update";
        self.bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20,18,280,22)];
        [self.panel.contentView addSubview:self.bar];
        [self.panel center];
        [self.panel orderFront:nil];
    }
    self.bar.indeterminate = percent > 100;
    if (self.bar.indeterminate) [self.bar startAnimation:nil];
    else self.bar.doubleValue = percent;
}

- (NSURL *)releaseURL {
    NSString *repo = self.config[@"repo"];
    if (!matches(repo, @"[A-Za-z0-9-]{1,39}/[A-Za-z0-9_.-]{1,100}") ||
        [repo.lastPathComponent isEqual:@"."] || [repo.lastPathComponent isEqual:@".."]) {
        self.state = TFConfiguration;
        return nil;
    }
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://api.github.com/repos/%@/releases/latest", repo]];
}

- (void)fetch {
    NSURL *url = [self releaseURL];
    if (!url) return;
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"Transfusion/0.1" forHTTPHeaderField:@"User-Agent"];
    NSURLSessionConfiguration *options = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    options.timeoutIntervalForRequest = 15;
    options.timeoutIntervalForResource = 30;
    options.URLCache = nil;
    options.URLCredentialStorage = nil;
    options.HTTPCookieStorage = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:options delegate:self delegateQueue:NSOperationQueue.mainQueue];
    self.data = [NSMutableData data];
    self.state = TFChecking;
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request];
    self.request = task;
    [task resume];
    [session finishTasksAndInvalidate];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completion {
    completion(nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if (self.state != TFChecking) return;
    if (self.data.length + data.length > maxBody) {
        self.state = TFBadResponse;
        [task cancel];
        return;
    }
    [self.data appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (self.state != TFChecking) return;
    NSHTTPURLResponse *http = (NSHTTPURLResponse *)task.response;
    self.http = http.statusCode;
    self.state = error ? TFNetwork : responseState(http, task.originalRequest.URL);
}

- (void)detect {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *exe = runningExecutable();
        TFKeg *keg = detectKeg(self.config, exe, @[@"/opt/homebrew", @"/usr/local"]);
        NSString *target = [self.config[@"probe_formula"] boolValue] ? self.next : nil;
        TFSource source = keg ? [keg probe:target] :
            (self.directProbe(self.config, exe) ? TFDirect : TFUnknown);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.state != TFChecking) return;
            self.keg = keg;
            self.source = source;
            self.state = self.next.length ? TFAvailable : TFCurrent;
        });
    });
}

- (void)install __attribute__((objc_direct)) {
    [self transition:TFInstalling percent:101];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.keg) {
            NSString *path = [self.keg upgrade:self.next];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.launchPath = path;
                [self transition:path ? TFRestartRequired : TFUpgrade percent:path ? 100 : 101];
            });
        } else {
            NSBundle *plugin = directInstaller(self.config, runningExecutable());
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!driver && plugin) driver = loadDriver(plugin);
                __weak TFSession *weak = self;
                driver.report = ^(TFState state, uint64_t percent) {
                    if (weak.state < TFConfiguration) [weak transition:state percent:percent];
                };
                if (!plugin || ![driver startVersion:self.next]) [self transition:TFProvider percent:101];
            });
        }
    });
}
@end

static TFSession *session(uint64_t token) {
    return NSThread.isMainThread && token && token == current.token ? current : nil;
}

static BOOL occupied(void) {
    return current.state == TFChecking || current.state == TFResponse ||
        current.state == TFInstalling || current.state == TFRestartRequired ||
        (current.state == TFRestarting && !current.simulate) || driver.sessionInProgress;
}

static TFSession *begin(const uint8_t *bytes, size_t count) {
    if (!NSThread.isMainThread || occupied()) return nil;
    TFSession *s = [TFSession new];
    s.token = current.token + 1;
    s.percent = 101;
    s.config = json([NSData dataWithBytes:bytes length:count]);
    current = s;
    return s;
}

// Keep the full installer probe unreachable from Session-only executables.
uint64_t tf_check(const uint8_t *bytes, size_t count) {
    @autoreleasepool {
        TFSession *s = begin(bytes, count);
        if (!s) return 0;
        nextCheck = NSProcessInfo.processInfo.systemUptime + 86400;
        s.directProbe = directApp;
        [s fetch];
        return s.token;
    }
}

uint64_t tf_create(const uint8_t *bytes, size_t count) {
    @autoreleasepool {
        TFSession *s = begin(bytes, count);
        s.directProbe = directInstaller;
        return s.token;
    }
}

static bool startCheck(TFSession *owner, BOOL automatic) {
    if (!owner || (!owner.simulate && owner.directProbe != directInstaller) || occupied() ||
        owner.state == TFRestarting) return false;
    // Keep the handle stable, but isolate late delegate and worker callbacks
    // on the previous attempt's object, including after cancel + immediate retry.
    TFSession *s = [TFSession new];
    s.token = owner.token;
    s.config = owner.config;
    s.percent = 101;
    s.directProbe = owner.directProbe;
    s.automatic = automatic;
    s.simulate = owner.simulate;
    current = s;
    if (s.simulate) {
        s.state = TFChecking;
    } else {
        nextCheck = NSProcessInfo.processInfo.systemUptime + 86400;
        [s fetch];
    }
    return true;
}

bool tf_start(uint64_t id) {
    @autoreleasepool { return startCheck(session(id), NO); }
}

bool tf_automatic(uint64_t id, bool enabled) {
    @autoreleasepool {
        TFSession *s = session(id);
        if (!s) return false;
        BOOL due = s.simulate ? s.state == TFIdle : NSProcessInfo.processInfo.systemUptime >= nextCheck;
        if (enabled && due && startCheck(s, YES)) return true;
        if (!enabled) s.automatic = NO;
        if (s.simulate) s.simulate(s);
        return s.automatic;
    }
}

static void respond(TFSession *s, uint64_t http, const uint8_t *body, size_t length) {
    NSURL *url = [s releaseURL];
    if (!url) return;
    if (http == 0) {
        s.state = TFNetwork;
    } else if (http < 100 || http > 599 || length > maxBody) {
        s.state = TFBadResponse;
    } else {
        s.http = http;
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:http
            HTTPVersion:@"HTTP/1.1" headerFields:nil];
        s.state = responseState(response, url);
        if (s.state == TFResponse) s.data = [NSMutableData dataWithBytes:body length:length];
    }
}

uint64_t tf_fixture(const uint8_t *bytes, size_t count, uint64_t http, const uint8_t *body, size_t length) {
    @autoreleasepool {
        TFSession *s = begin(bytes, count);
        respond(s, http, body, length);
        return s.token;
    }
}

// Only the explicit fixture constructor links the simulated provider. A fixture
// has no live probe, keg or driver. Its clock advances only on a host poll.
uint64_t tf_simulate(const uint8_t *bytes, size_t count, uint64_t http, const uint8_t *body,
                     size_t length, TFSource source, TFState failure) {
    @autoreleasepool {
        TFSession *owner = begin(bytes, count);
        if (!owner) return 0;
        NSData *input = length <= maxBody ? [NSData dataWithBytes:body length:length] : nil;
        owner.simulate = ^(TFSession *s) {
            if (s.state == TFChecking) {
                respond(s, http, input.bytes, length);
                if (s.state == TFResponse) s.source = source;
            } else if (s.state == TFInstalling) {
                if (!s.percent) {
                    s.percent = 50;
                } else if (failure == TFUpgrade || failure == TFSignature) {
                    s.state = failure;
                    s.percent = 101;
                } else {
                    s.state = TFRestartRequired;
                    s.percent = 100;
                }
            } else if (s.state == TFRestarting && failure == TFRelaunch) {
                s.state = TFRelaunch;
            }
        };
        return owner.token;
    }
}

uint64_t tf_state(uint64_t id) {
    if (!NSThread.isMainThread) return TFUnsupported;
    if (!id) return TFConfiguration;
    return session(id) ? current.state : TFCancelled;
}
bool tf_cancel(uint64_t id) {
    if (tf_state(id) != TFChecking && tf_state(id) != TFResponse) return false;
    current.state = TFCancelled;
    [current.request cancel];
    current.data = nil;
    current.savedRelease = nil;
    return true;
}
uint64_t tf_source(uint64_t id) { return session(id).source; }
uint64_t tf_http(uint64_t id) { return session(id).http; }
uint64_t tf_progress(uint64_t id) { return session(id) ? current.percent : 101; }

// A response is readable only until the first poll consumes it. Later
// callbacks see only the validated Release, never the original GitHub JSON.
static NSData *payload(uint64_t token, bool installed) {
    TFSession *s = session(token);
    if (installed) return [s.config[@"current"] dataUsingEncoding:NSUTF8StringEncoding];
    return s.state == TFResponse ? s.data : s.savedRelease;
}
uint64_t tf_size(uint64_t id, bool installed) {
    @autoreleasepool { return payload(id, installed).length; }
}
bool tf_read(uint64_t id, bool installed, uint8_t *out, size_t size) {
    @autoreleasepool {
        NSData *bytes = payload(id, installed);
        if (!size || size != bytes.length) return false;
        [bytes getBytes:out length:size];
        return true;
    }
}
void tf_resolve(uint64_t id, const uint8_t *target, size_t size, bool valid,
                const uint8_t *cache, size_t length) {
    if (tf_state(id) != TFResponse) return;
    @autoreleasepool {
        current.data = nil;
        if (!valid) { current.state = TFBadResponse; return; }
        if (length) current.savedRelease = [NSData dataWithBytes:cache length:length];
        // Offline sessions have no native probe, even on a manual retry.
        if (!current.directProbe) {
            current.state = size ? TFAvailable : TFCurrent;
            return;
        }
        current.next = [[NSString alloc] initWithBytes:target length:size encoding:NSUTF8StringEncoding];
        current.state = TFChecking;
        [current detect];
    }
}
bool tf_install(uint64_t id) {
    if (tf_state(id) != TFAvailable ||
        (current.source != TFReady && current.source != TFDirect)) return false;
    if (current.simulate) {
        current.state = TFInstalling;
        current.percent = 0;
        return true;
    }
    if (current.directProbe != directInstaller) return false;
    [current install];
    return true;
}

// The script is constant. Only a PID and the verified new keg path are arguments.
// Give up if the host does not exit. Never kill it or replay its original argv.
static BOOL waitForExit(NSString *path) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    task.environment = @{@"HOME": NSHomeDirectory(), @"PATH": @"/usr/bin:/bin"};
    task.standardInput = task.standardOutput = task.standardError = NSFileHandle.fileHandleWithNullDevice;
    task.arguments = @[@"-c",
        (@"i=0; while kill -0 \"$1\" 2>/dev/null; do [ \"$i\" -lt 60 ] || exit 1; "
         "i=$((i+1)); /bin/sleep 1; done; case \"$2\" in *.app) exec /usr/bin/open \"$2\";; *) exec \"$2\";; esac"),
        @"transfusion", @(getpid()).stringValue, path];
    return [task launchAndReturnError:nil];
}

bool tf_restart(uint64_t id) {
    if (tf_state(id) != TFRestartRequired) return false;
    current.state = TFRestarting;
    if (current.simulate) {
        current.simulate(current);
        return current.source == TFReady && current.state == TFRestarting;
    }
    if (current.source == TFDirect && driver.readyToRestart) {
        [driver approve];
        return false;
    }
    if (current.launchPath && [[current.keg target:current.next] isEqual:current.launchPath] &&
        waitForExit(current.launchPath)) return true;
    current.state = TFRelaunch;
    return false;
}
