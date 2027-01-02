#import <AppKit/AppKit.h>
#import <libproc.h>
#import "control.h"
#import "homebrew.h"
#import "driver.h"
#import "sparkle.h"

static NSString *runningExecutable(void) {
    char path[PROC_PIDPATHINFO_MAXSIZE];
    if (proc_pidpath(getpid(), path, sizeof path) <= 0) return nil;
    return canonical([NSString stringWithUTF8String:path]);
}

// Only tf_start links the Git client. A Session cannot mutate a tap.
typedef TFSource (*TFTapProbe)(TFKeg *, NSString *, BOOL (^)(void));
static TFSource checkTap(TFKeg *keg, NSString *target, BOOL (^cancelled)(void)) {
    return [keg check:target cancelled:cancelled];
}

typedef NSBundle *(*TFDirectProbe)(NSDictionary *, NSString *);

@interface TFSession : NSObject <NSURLSessionDataDelegate>
{
    @public TFFlow flow; // Main thread only, including delegate callbacks.
}
@property(atomic) BOOL cancelled; // Also read on the inspection queue.
@property(copy) NSData *response;
@property BOOL retried, permanentError;
@property double expires;
@property TFDirectProbe directProbe;
@property TFTapProbe tapProbe;
@property(copy) NSDictionary *config;
@property(weak) NSURLSessionDataTask *request;
@property(strong) NSMutableData *data;
@property(copy) NSData *savedRelease;
@property(copy) NSData *input;
@property(strong) TFKeg *keg;
@property(copy) NSString *next, *launchPath;
@property(strong) NSPanel *panel;
@property(strong) NSProgressIndicator *bar;
@end

static TFSession *current;
static id<TFUpdateDriver> driver;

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
    flow.code = state;
    flow.percent = percent;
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

- (void)fetch {
    NSDictionary *plan = self.config[@"request"];
    NSURL *url = plan ? [NSURL URLWithString:plan[@"url"]] : nil;
    if (!url) { flow.code = TFConfiguration; return; }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.allHTTPHeaderFields = plan[@"headers"];
    NSURLSessionConfiguration *options = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    options.timeoutIntervalForRequest = [plan[@"idle_timeout_seconds"] doubleValue];
    double now = NSProcessInfo.processInfo.systemUptime;
    if (!self.retried) self.expires = now + [plan[@"total_timeout_seconds"] doubleValue];
    if (self.expires <= now) { flow.code = TFNetwork; return; }
    options.timeoutIntervalForResource = self.expires - now;
    options.URLCache = nil;
    options.URLCredentialStorage = nil;
    options.HTTPCookieStorage = nil;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:options delegate:self delegateQueue:NSOperationQueue.mainQueue];
    self.data = [NSMutableData data];
    flow.code = TFChecking;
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
    if (flow.code != TFChecking) return;
    NSUInteger limit = [self.config[@"request"][@"max_bytes"] unsignedIntegerValue];
    if (data.length > limit || self.data.length > limit - data.length) {
        self.data = nil;
        flow.code = TFBadResponse;
        [task cancel];
        return;
    }
    [self.data appendData:data];
}
// Preserve transport facts until Blood consumes this attempt. URLSession
// owns TLS, redirect refusal, cancellation and the streaming byte limit.
- (void)complete:(NSHTTPURLResponse *)http error:(NSError *)error {
    if (flow.code != TFChecking) return;
    self.permanentError = error && (![error.domain isEqual:NSURLErrorDomain] ||
        (error.code != NSURLErrorTimedOut && error.code != NSURLErrorNetworkConnectionLost));
    NSDictionary *reply = @{
        @"url": http.URL.absoluteString ?: @"", @"status": @(http.statusCode),
        @"headers": http.allHeaderFields ?: @{}, @"network_error": error ? @YES : @NO,
        @"received_at": @((uint64_t)NSDate.date.timeIntervalSince1970)
    };
    if ([NSJSONSerialization isValidJSONObject:reply])
        self.response = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil];
    flow.code = TFResponse;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSHTTPURLResponse *http = [task.response isKindOfClass:NSHTTPURLResponse.class] ? (id)task.response : nil;
    [self complete:http error:error];
}

- (void)detect {
    dispatch_async(inspectionQueue(), ^{
        if (self.cancelled) return;
        NSString *exe = runningExecutable();
        TFKeg *keg = detectKeg(self.config, exe, @[@"/opt/homebrew", @"/usr/local"]);
        NSString *target = [self.config[@"probe_formula"] boolValue] ? self.next : nil;
        if (self.cancelled) return;
        TFSource source;
        if (!keg) source = self.directProbe(self.config, exe) ? TFDirect : TFUnknown;
        else if (self.tapProbe) source = self.tapProbe(keg, target, ^BOOL{ return self.cancelled; });
        else source = [keg probe:target];
        if (source == TFStale) source = TFUnavailable;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (flow.code != TFChecking) return;
            self.keg = keg;
            flow.source = source;
            flow.code = TFInspect;
        });
    });
}

- (void)install __attribute__((objc_direct)) {
    [self transition:TFInstalling percent:101];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.keg) {
            // Approval is scoped to this attempt. Recheck on the same worker
            // immediately before Homebrew revalidates the receipt and pin.
            TFSource result = [self.keg probe:self.next];
            if (result == TFStale) result = TFUnavailable;
            NSString *path = result == TFReady ? [self.keg upgrade:self.next] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                flow.source = result;
                self.launchPath = path;
                [self transition:path ? TFRestartRequired : TFUpgrade percent:path ? 100 : 101];
            });
        } else {
            NSBundle *plugin = directInstaller(self.config, runningExecutable());
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!driver && plugin) driver = loadDriver(plugin);
                __weak TFSession *weak = self;
                driver.report = ^(TFState state, uint64_t percent) {
                    TFSession *owner = weak;
                    if (owner && owner->flow.code < TFConfiguration) [owner transition:state percent:percent];
                };
                if (!plugin || ![driver startVersion:self.next]) [self transition:TFProvider percent:101];
            });
        }
    });
}
@end

static TFSession *session(uint64_t token) {
    return NSThread.isMainThread && current && token && token == current->flow.token ? current : nil;
}

TFFlow tf_load(void) {
    if (!NSThread.isMainThread) return (TFFlow){.code = TFUnsupported, .percent = 101};
    return current ? current->flow : (TFFlow){.percent = 101};
}

void tf_store(const TFFlow *next) {
    TFSession *s = session(next->token);
    if (!s) return;
    if (s->flow.code == TFResponse && next->code != TFResponse) {
        s.response = nil;
        s.data = nil;
    }
    s->flow = *next;
    if (next->code == TFCancelled && !s.cancelled) {
        s.cancelled = YES;
        [s.request cancel];
        s.data = nil;
        s.savedRelease = nil;
        s.keg = nil;
    }
}

double tf_uptime(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

bool tf_begin(const TFFlow *initial, const uint8_t *bytes, size_t count) {
    @autoreleasepool {
        if (!NSThread.isMainThread || driver.sessionInProgress) return false;
        TFSession *s = [TFSession new];
        s->flow = *initial;
        s.config = json([NSData dataWithBytes:bytes length:count]);
        current = s;
        return true;
    }
}

// Keep the installer probe unreachable from Session-only executables.
void tf_check(uint64_t id) {
    @autoreleasepool {
        TFSession *s = session(id);
        if (!s || s->flow.offline) return;
        s.directProbe = directApp;
        [s fetch];
    }
}

// Keep the same owner and the original timeout budget across the one retry.
// A queued retry must not revive a cancelled or replaced check.
bool tf_retry(uint64_t token) {
    TFSession *s = session(token);
    if (!s || s->flow.code != TFResponse || s->flow.offline || s.retried || s.permanentError ||
        s.expires - tf_uptime() < 2) return false;
    s.retried = YES;
    s.response = nil;
    s.data = nil;
    s->flow.code = TFChecking;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (s == current && !s.cancelled && s->flow.code == TFChecking) [s fetch];
    });
    return true;
}

bool tf_start(const TFFlow *next) {
    @autoreleasepool {
        TFSession *owner = session(next->token);
        if (!owner || driver.sessionInProgress || owner->flow.offline != next->offline) return false;
        // A fresh object isolates late callbacks after a cancel and retry.
        TFSession *s = [TFSession new];
        s->flow = *next;
        s.config = owner.config;
        s.input = owner.input;
        current = s;
        if (!next->offline) {
            s.directProbe = directInstaller;
            if ([s.config[@"refresh_tap"] boolValue]) s.tapProbe = checkTap;
            [s fetch];
        }
        return true;
    }
}

void tf_fixture(uint64_t id, const uint8_t *body, size_t length) {
    TFSession *s = session(id);
    if (s && s->flow.offline) s.input = [NSData dataWithBytes:body length:length];
}

// A response is readable only until the first poll consumes it. Later
// callbacks see only the validated Release, never the original GitHub JSON.
static NSData *payload(uint64_t token, uint64_t field) {
    TFSession *s = session(token);
    if (!s) return nil;
    switch (field) {
        case 0: return s->flow.code == TFResponse ? (s->flow.offline ? s.input : s.data) : s.savedRelease;
        case 1: return [s.config[@"current"] dataUsingEncoding:NSUTF8StringEncoding];
        case 2: return s.response;
        case 3: return [s.config[@"repo"] dataUsingEncoding:NSUTF8StringEncoding];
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
void tf_resolve(const TFFlow *next, const uint8_t *target, size_t size, const uint8_t *cache, size_t length) {
    TFSession *s = session(next->token);
    if (!s || s->flow.code != TFResponse) return;
    @autoreleasepool {
        tf_store(next);
        if (length) s.savedRelease = [NSData dataWithBytes:cache length:length];
        if (next->offline) return;
        s.next = [[NSString alloc] initWithBytes:target length:size encoding:NSUTF8StringEncoding];
        // Let the current host callback finish before starting a probe. A
        // synchronous cancel must win even if a worker is immediately free.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s->flow.code == TFChecking) [s detect];
        });
    }
}

bool tf_install(uint64_t id) {
    TFSession *s = session(id);
    if (!s || s->flow.code != TFAvailable || s.directProbe != directInstaller ||
        (s->flow.source != TFReady && s->flow.source != TFDirect)) return false;
    [s install];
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

bool tf_approve_sparkle(uint64_t id) {
    TFSession *s = session(id);
    if (!s || s->flow.offline || s->flow.code != TFRestartRequired || s->flow.source != TFDirect) return false;
    s->flow.code = TFRestarting;
    if (driver.readyToRestart) [driver approve];
    else s->flow.code = TFRelaunch;
    return s->flow.code == TFRestarting;
}

bool tf_finish_quit(uint64_t id) {
    TFSession *s = session(id);
    if (!s || s->flow.offline || s->flow.code != TFRestartRequired || s->flow.source != TFReady) return false;
    s->flow.code = TFRestarting;
    if (s.launchPath && [[s.keg target:s.next] isEqual:s.launchPath] && waitForExit(s.launchPath)) return true;
    s->flow.code = TFRelaunch;
    return false;
}
