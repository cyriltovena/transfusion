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

static const size_t maxBody = 1024 * 1024;

// Foundation handles HTTP dates. Preserve the exact numeric fields and
// distinguish missing headers from malformed ones for Blood.
static NSData *headers(NSHTTPURLResponse *http, uint64_t now) {
    NSString *retry = [http valueForHTTPHeaderField:@"Retry-After"];
    uint64_t deadline = 0;
    if (retry.length == 29) {
        NSDateFormatter *formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        formatter.dateFormat = @"EEE, dd MMM yyyy HH:mm:ss 'GMT'";
        NSDate *date = [formatter dateFromString:retry];
        if (date.timeIntervalSince1970 > 0 && [[formatter stringFromDate:date] isEqual:retry])
            deadline = date.timeIntervalSince1970;
    }
    NSDictionary *fields = @{
        @"now": @(now), @"deadline": @(deadline), @"retry": retry ?: NSNull.null,
        @"remaining": [http valueForHTTPHeaderField:@"X-RateLimit-Remaining"] ?: NSNull.null,
        @"reset": [http valueForHTTPHeaderField:@"X-RateLimit-Reset"] ?: NSNull.null
    };
    return [NSJSONSerialization dataWithJSONObject:fields options:0 error:nil];
}

typedef NSBundle *(*TFDirectProbe)(NSDictionary *, NSString *);

@interface TFSession : NSObject <NSURLSessionDataDelegate>
{
    @public TFFlow flow; // Main thread only, including delegate callbacks.
}
@property(atomic) BOOL cancelled; // Also read on the inspection queue.
@property(copy) NSData *headers;
@property TFDirectProbe directProbe;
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
    NSString *endpoint = self.config[@"url"];
    NSURL *url = endpoint.length ? [NSURL URLWithString:endpoint] : nil;
    if (!url) { flow.code = TFConfiguration; return; }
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
    if (self.data.length + data.length > maxBody) {
        flow.code = TFBadResponse;
        [task cancel];
        return;
    }
    [self.data appendData:data];
}
- (void)complete:(NSHTTPURLResponse *)http expected:(NSURL *)url error:(NSError *)error {
    flow.http = [http isKindOfClass:NSHTTPURLResponse.class] ? http.statusCode : 0;
    if (error) flow.code = TFNetwork;
    else if (!flow.http || ![http.URL isEqual:url]) flow.code = TFBadResponse;
    else {
        if (flow.http != 200) {
            self.data = nil;
            self.headers = headers(http, NSDate.date.timeIntervalSince1970);
        }
        flow.code = TFResponse;
    }
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (flow.code != TFChecking) return;
    [self complete:(NSHTTPURLResponse *)task.response expected:task.originalRequest.URL error:error];
}

- (void)detect {
    dispatch_async(inspectionQueue(), ^{
        if (self.cancelled) return;
        NSString *exe = runningExecutable();
        TFKeg *keg = detectKeg(self.config, exe, @[@"/opt/homebrew", @"/usr/local"]);
        NSString *target = [self.config[@"probe_formula"] boolValue] ? self.next : nil;
        if (self.cancelled) return;
        TFSource source = keg ? [keg probe:target] :
            (self.directProbe(self.config, exe) ? TFDirect : TFUnknown);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (flow.code != TFChecking) return;
            self.keg = keg;
            flow.source = source;
            flow.code = source == TFNeedsInfo ? TFInspect : (self.next.length ? TFAvailable : TFCurrent);
        });
    });
}

- (void)install __attribute__((objc_direct)) {
    [self transition:TFInstalling percent:101];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (self.keg) {
            TFSource result = [self.keg probe:self.next];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (result == TFNeedsInfo) flow.code = TFRecheck;
                else {
                    flow.source = result;
                    [self transition:TFUpgrade percent:101];
                }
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
    if (s->flow.code == TFInspect && next->code != TFInspect) s.keg.info = nil;
    if (s->flow.code == TFResponse && next->code != TFResponse) s.headers = nil;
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
        case 2: return s.keg.info;
        case 3: return [s.keg.formula dataUsingEncoding:NSUTF8StringEncoding];
        case 4: return [s.keg.version dataUsingEncoding:NSUTF8StringEncoding];
        case 5: return [s.next dataUsingEncoding:NSUTF8StringEncoding];
        case 6: return s.headers;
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
    if (!session(id) || current->flow.code != TFResponse) return;
    @autoreleasepool {
        current.data = nil;
        if (!valid) { current->flow.code = TFBadResponse; return; }
        if (length) current.savedRelease = [NSData dataWithBytes:cache length:length];
        // Offline sessions have no native probe, even on a manual retry.
        if (!current.directProbe) {
            current->flow.code = size ? TFAvailable : TFCurrent;
            return;
        }
        current.next = [[NSString alloc] initWithBytes:target length:size encoding:NSUTF8StringEncoding];
        // Let the current host callback finish before starting a probe. A
        // synchronous cancel must win even if a worker is immediately free.
        TFSession *s = current;
        s->flow.code = TFChecking;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (s->flow.code == TFChecking) [s detect];
        });
    }
}
bool tf_cask(uint64_t id) { return session(id).keg.caskExecutable != nil; }

static TFSource checkedSource(uint64_t result) {
    return result == TFReady || result == TFUnavailable || result == TFPinned ? result : TFInspectionFailed;
}

// Only the full Updater can consume the second inspection. Move out of
// TFRecheck before dispatch so repeated callbacks cannot start two upgrades.
void tf_upgrade(uint64_t id, uint64_t result) {
    TFSession *s = session(id);
    if (!s || s->flow.code != TFRecheck || s.directProbe != directInstaller || !s.keg.info) return;
    s.keg.info = nil;
    s->flow.source = checkedSource(result);
    if (s->flow.source != TFReady) {
        [s transition:TFUpgrade percent:101];
        return;
    }
    s->flow.code = TFInstalling;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *path = [s.keg upgrade:s.next];
        dispatch_async(dispatch_get_main_queue(), ^{
            s.launchPath = path;
            [s transition:path ? TFRestartRequired : TFUpgrade percent:path ? 100 : 101];
        });
    });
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
