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

// Keep date parsing in Foundation. Blood interprets the headers and applies
// the retry limits. Preserve a malformed Retry-After as present.
typedef struct {
    uint64_t now, seconds, deadline, reset;
    bool hasRetry, hasRemaining, exhausted;
} TFHeaders;

static uint64_t decimalHeader(NSString *value) {
    if (value.length > 10) return 0;
    for (NSUInteger i = 0; i < value.length; ++i) {
        unichar c = [value characterAtIndex:i];
        if (c < '0' || c > '9') return 0;
    }
    return value.longLongValue;
}

static TFHeaders headers(NSHTTPURLResponse *http, uint64_t now) {
    NSString *retry = [http valueForHTTPHeaderField:@"Retry-After"];
    NSString *remaining = [http valueForHTTPHeaderField:@"X-RateLimit-Remaining"];
    TFHeaders h = {now, decimalHeader(retry), 0, decimalHeader([http valueForHTTPHeaderField:@"X-RateLimit-Reset"]),
                   retry != nil, remaining != nil, [remaining isEqual:@"0"]};
    if (retry.length == 29) {
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
        NSDate *date = [formatter dateFromString:retry];
        if (date.timeIntervalSince1970 > 0 && [[formatter stringFromDate:date] isEqual:retry])
            h.deadline = date.timeIntervalSince1970;
    }
    return h;
}

typedef NSBundle *(*TFDirectProbe)(NSDictionary *, NSString *);

@interface TFSession : NSObject <NSURLSessionDataDelegate>
@property uint64_t token, http, percent, pendingQuit, retryAfter;
@property TFState state;
@property TFHeaders headers;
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

// Do not fan out brew info processes on cancel/retry. An inspection already
// running can finish on this queue. Upgrades use a separate path.
static dispatch_queue_t inspectionQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("transfusion.inspection",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    return queue;
}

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
    if (!repo.length) {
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
- (void)complete:(NSHTTPURLResponse *)http expected:(NSURL *)url error:(NSError *)error {
    self.http = [http isKindOfClass:NSHTTPURLResponse.class] ? http.statusCode : 0;
    if (error) self.state = TFNetwork;
    else if (!self.http || ![http.URL isEqual:url]) self.state = TFBadResponse;
    else {
        self.headers = headers(http, NSDate.date.timeIntervalSince1970);
        self.state = TFResponse;
    }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (self.state != TFChecking) return;
    [self complete:(NSHTTPURLResponse *)task.response expected:task.originalRequest.URL error:error];
}

- (void)detect {
    dispatch_async(inspectionQueue(), ^{
        if (self.state != TFChecking) return;
        NSString *exe = runningExecutable();
        TFKeg *keg = detectKeg(self.config, exe, @[@"/opt/homebrew", @"/usr/local"]);
        NSString *target = [self.config[@"probe_formula"] boolValue] ? self.next : nil;
        if (self.state != TFChecking) return;
        TFSource source = keg ? [keg probe:target] :
            (self.directProbe(self.config, exe) ? TFDirect : TFUnknown);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.state != TFChecking) return;
            self.keg = keg;
            self.source = source;
            self.state = source == TFNeedsInfo ? TFInspect : (self.next.length ? TFAvailable : TFCurrent);
        });
    });
}

- (void)install __attribute__((objc_direct)) {
    [self transition:TFInstalling percent:101];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.keg) {
            TFSource result = [self.keg probe:self.next];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (result == TFNeedsInfo) self.state = TFRecheck;
                else {
                    self.source = result;
                    [self transition:TFUpgrade percent:101];
                }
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
        current.state == TFInspect || current.state == TFRecheck ||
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

bool tf_start(uint64_t id, bool automatic) {
    @autoreleasepool { return startCheck(session(id), automatic); }
}

bool tf_cancel(uint64_t id) {
    TFSession *s = session(id);
    if (s.state != TFChecking && s.state != TFResponse && s.state != TFInspect) return false;
    s.state = TFCancelled;
    s.automatic = NO;
    [s.request cancel];
    s.data = nil;
    s.savedRelease = nil;
    s.keg = nil;
    s.source = TFUnknown;
    return true;
}

bool tf_due(uint64_t id) {
    TFSession *s = session(id);
    return s && (s.simulate ? s.state == TFIdle : NSProcessInfo.processInfo.systemUptime >= nextCheck);
}
bool tf_background(uint64_t id) { return session(id).automatic; }
void tf_manual(uint64_t id) { session(id).automatic = NO; }
void tf_veto(uint64_t id) { session(id).pendingQuit = 0; }
void tf_tick(uint64_t id) {
    @autoreleasepool {
        TFSession *s = session(id);
        if (s.simulate) s.simulate(s);
    }
}

typedef struct {
    uint64_t response, http, retry, source, installed, restarted;
} TFScript;

static void respond(TFSession *s, TFScript plan, NSData *data) {
    s.state = plan.response;
    s.http = plan.http;
    s.source = plan.source;
    s.headers = (TFHeaders){.seconds = plan.retry, .hasRetry = plan.retry != 0};
    s.data = data.mutableCopy;
}

uint64_t tf_fixture(const uint8_t *bytes, size_t count, const TFScript *plan, const uint8_t *body, size_t length) {
    @autoreleasepool {
        TFSession *s = begin(bytes, count);
        if (!s) return 0;
        respond(s, *plan, plan->http == 200 ? [NSData dataWithBytes:body length:length] : nil);
        return s.token;
    }
}

// Capture a value copy, never a pointer into a Blood callback's stack frame.
// Only the explicit fixture constructor links the simulated provider.
uint64_t tf_simulate(const uint8_t *bytes, size_t count, const TFScript *script, const uint8_t *body, size_t length) {
    @autoreleasepool {
        TFSession *owner = begin(bytes, count);
        if (!owner) return 0;
        TFScript plan = *script;
        NSData *input = plan.http == 200 ? [NSData dataWithBytes:body length:length] : nil;
        owner.simulate = ^(TFSession *s) {
            if (s.state == TFChecking) respond(s, plan, input);
            else if (s.state == TFInstalling && !s.percent) s.percent = 50;
            else if (s.state == TFInstalling) {
                s.state = plan.installed;
                s.percent = s.state == TFRestartRequired ? 100 : 101;
            } else if (s.state == TFRestarting) s.state = plan.restarted;
        };
        return owner.token;
    }
}

uint64_t tf_state(uint64_t id) {
    if (!NSThread.isMainThread) return TFUnsupported;
    if (!id) return TFConfiguration;
    return session(id) ? current.state : TFCancelled;
}
TFHeaders tf_headers(uint64_t id) { return session(id).headers; }
void tf_reject(uint64_t id, bool limited, uint64_t delay) {
    if (tf_state(id) != TFResponse) return;
    current.data = nil;
    current.retryAfter = delay;
    current.state = limited ? TFRateLimit : TFHttp;
}
uint64_t tf_source(uint64_t id) { return session(id).source; }
uint64_t tf_http(uint64_t id) { return session(id).http; }
uint64_t tf_retry_after(uint64_t id) { return session(id).retryAfter; }
uint64_t tf_progress(uint64_t id) { return session(id) ? current.percent : 101; }

// A response is readable only until the first poll consumes it. Later
// callbacks see only the validated Release, never the original GitHub JSON.
static NSData *payload(uint64_t token, uint64_t field) {
    TFSession *s = session(token);
    switch (field) {
        case 0: return s.state == TFResponse ? s.data : s.savedRelease;
        case 1: return [s.config[@"current"] dataUsingEncoding:NSUTF8StringEncoding];
        case 2: return s.keg.info;
        case 3: return [s.keg.formula dataUsingEncoding:NSUTF8StringEncoding];
        case 4: return [s.keg.version dataUsingEncoding:NSUTF8StringEncoding];
        case 5: return [s.next dataUsingEncoding:NSUTF8StringEncoding];
        default: return nil;
    }
}
uint64_t tf_size(uint64_t id, uint64_t field) {
    @autoreleasepool { return payload(id, field).length; }
}
bool tf_read(uint64_t id, uint64_t field, uint8_t *out, size_t size) {
    @autoreleasepool {
        NSData *bytes = payload(id, field);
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
        // Let the current host callback finish before starting a probe. A
        // synchronous cancel must win even if a worker is immediately free.
        TFSession *s = current;
        s.state = TFChecking;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s.state == TFChecking) [s detect];
        });
    }
}
bool tf_cask(uint64_t id) { return session(id).keg.caskExecutable != nil; }

static TFSource checkedSource(uint64_t result) {
    return result == TFReady || result == TFUnavailable || result == TFPinned ? result : TFInspectionFailed;
}

void tf_inspected(uint64_t id, uint64_t result) {
    if (tf_state(id) != TFInspect) return;
    current.keg.info = nil;
    current.source = checkedSource(result);
    current.state = TFAvailable;
}

// Only the full Updater can consume the second inspection. Move out of
// TFRecheck before dispatch so repeated callbacks cannot start two upgrades.
void tf_upgrade(uint64_t id, uint64_t result) {
    TFSession *s = session(id);
    if (s.state != TFRecheck || s.directProbe != directInstaller || !s.keg.info) return;
    s.keg.info = nil;
    s.source = checkedSource(result);
    if (s.source != TFReady) {
        [s transition:TFUpgrade percent:101];
        return;
    }
    s.state = TFInstalling;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *path = [s.keg upgrade:s.next];
        dispatch_async(dispatch_get_main_queue(), ^{
            s.launchPath = path;
            [s transition:path ? TFRestartRequired : TFUpgrade percent:path ? 100 : 101];
        });
    });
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

// Reserve an attempt without starting the helper while the host can veto.
uint64_t tf_request_quit(uint64_t id) {
    static uint64_t serial = 1;
    TFSession *s = session(id);
    if (s.state != TFRestartRequired || s.source != TFReady || s.pendingQuit) return 0;
    if (serial == UINT64_MAX) { s.state = TFRelaunch; return 0; }
    s.pendingQuit = ++serial;
    return s.pendingQuit;
}

bool tf_approve_sparkle(uint64_t id) {
    TFSession *s = session(id);
    if (s.state != TFRestartRequired || s.source != TFDirect) return false;
    s.state = TFRestarting;
    if (s.simulate) s.simulate(s);
    else if (driver.readyToRestart) [driver approve];
    else s.state = TFRelaunch;
    return s.state == TFRestarting;
}

bool tf_finish_quit(uint64_t request, bool approved) {
    if (!NSThread.isMainThread || !request || request != current.pendingQuit ||
        current.state != TFRestartRequired || current.source != TFReady) return false;
    current.pendingQuit = 0;
    if (!approved) return false;
    current.state = TFRestarting;
    if (current.simulate) {
        current.simulate(current);
        return current.state == TFRestarting;
    }
    if (current.launchPath && [[current.keg target:current.next] isEqual:current.launchPath] &&
        waitForExit(current.launchPath)) return true;
    current.state = TFRelaunch;
    return false;
}
