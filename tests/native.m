#import "../native/updater.m"
#import <assert.h>
#import <stddef.h>

// Keep both architectures in sync with the Blood layout test.
_Static_assert(sizeof(TFFlow) == 128 && sizeof(TFScript) == 48, "updater state size");
_Static_assert(offsetof(TFFlow, deadline) == 64 && offsetof(TFFlow, automatic) == 72 &&
               offsetof(TFFlow, offline) == 73 && offsetof(TFFlow, plan) == 80 &&
               offsetof(TFFlow, plan.restarted) == 120, "updater state offsets");

static void spin(TFState state) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (current->flow.code == state && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    assert(current->flow.code != state);
}

@interface ReplyTask : NSObject
@property(strong) NSHTTPURLResponse *response;
@property(strong) NSURLRequest *originalRequest;
@end
@implementation ReplyTask
@end

static void checkRetry(void) {
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/"];
    NSHTTPURLResponse *(^response)(NSInteger, NSDictionary *) = ^(NSInteger status, NSDictionary *headers) {
        return [[NSHTTPURLResponse alloc] initWithURL:url statusCode:status HTTPVersion:@"HTTP/1.1"
            headerFields:headers];
    };
    ReplyTask *task = [ReplyTask new];
    task.originalRequest = [NSURLRequest requestWithURL:url];
    for (NSNumber *delay in @[@60, @300]) {
        task.response = response(429, @{@"retry-after": delay.stringValue});
        current = [TFSession new];
        current->flow.token = 2;
        current->flow.code = TFChecking;
        [current URLSession:NSURLSession.sharedSession task:(id)task didCompleteWithError:nil];
        NSDictionary *reply = json(payload(2, 2));
        assert(tf_load().code == TFResponse && [reply[@"status"] integerValue] == 429);
        assert([reply[@"headers"] isEqual:task.response.allHeaderFields]);
        assert([reply[@"url"] isEqual:url.absoluteString] && [reply[@"received_at"] unsignedLongLongValue]);
        assert([reply[@"network_error"] isEqual:@NO]);
    }
}

static unsigned probes;
static NSBundle *countProbe(NSDictionary *config, NSString *exe) {
    probes++;
    return nil;
}

// Exercise native cleanup after the Blood owner revokes consent.
static void cancelCurrent(void) {
    TFFlow f = tf_load();
    f.code = TFCancelled;
    f.automatic = false;
    f.source = TFUnknown;
    tf_store(&f);
}

static void checkOptOut(void) {
    current = [TFSession new];
    current->flow.token = 3;
    current->flow.code = TFResponse;
    current->flow.automatic = YES;
    current.data = [NSMutableData dataWithLength:32];
    cancelCurrent();
    assert(tf_load().code == TFCancelled && !tf_size(3, false));
    TFFlow next = {.token = 3, .code = TFChecking};
    tf_resolve(&next, (const uint8_t *)"2.0.0", 5, NULL, 0);
    assert(tf_load().code == TFCancelled);
    current->flow.code = TFResponse;
    current.cancelled = NO;
    current->flow.automatic = YES;
    current.directProbe = countProbe;
    current.config = @{};
    tf_resolve(&next, (const uint8_t *)"2.0.0", 5, (const uint8_t *)"{}", 2);
    assert(tf_load().code == TFChecking && tf_size(3, false) == 2);
    cancelCurrent();
    assert(!tf_size(3, false));
    // Also cancel a check already queued behind another inspection.
    dispatch_suspend(inspectionQueue());
    TFSession *queued = [TFSession new];
    queued->flow.token = 4;
    queued->flow.code = TFChecking;
    queued.config = @{};
    queued.directProbe = countProbe;
    current = queued;
    [queued detect];
    cancelCurrent();
    dispatch_resume(inspectionQueue());
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    dispatch_sync(inspectionQueue(), ^{});
    assert(!probes && tf_load().code == TFCancelled && tf_load().source == TFUnknown);
    // A non-cancelled check still reaches the provider.
    current.cancelled = NO;
    current->flow.code = TFChecking;
    [current detect];
    spin(TFChecking);
    assert(probes == 1 && tf_load().code == TFInspect);
}

static void checkHTTP(void) {
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/"];
    NSHTTPURLResponse *(^response)(NSInteger) = ^(NSInteger status) {
        return [[NSHTTPURLResponse alloc] initWithURL:url statusCode:status HTTPVersion:@"HTTP/1.1"
            headerFields:@{@"X-RateLimit-Remaining":@"0"}];
    };
    NSURLSession *session = NSURLSession.sharedSession;
    NSURLSessionDataTask *task = [session dataTaskWithURL:url];
    TFSession *s = [TFSession new];
    s->flow.code = TFChecking;
    [s URLSession:session task:task didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:-1001 userInfo:nil]];
    assert(s->flow.code == TFResponse && [json(s.response)[@"network_error"] isEqual:@YES]);
    s->flow.code = TFChecking;
    s.config = @{@"request": @{@"max_bytes": @1024}};
    s.data = [NSMutableData data];
    [s URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:1000]];
    [s URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:24]];
    assert(s->flow.code == TFChecking && s.data.length == 1024);
    [s URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:1]];
    assert(s->flow.code == TFBadResponse && !s.data);
    [s URLSession:session task:task didCompleteWithError:nil];
    assert(s->flow.code == TFBadResponse);
    __block BOOL refused = NO;
    [s URLSession:session task:task willPerformHTTPRedirection:response(302) newRequest:[NSURLRequest requestWithURL:url]
        completionHandler:^(NSURLRequest *r) { refused = r == nil; }];
    assert(refused);
    current = s;
    s->flow.token = 1;
    s->flow.code = TFChecking;
    cancelCurrent();
    [s URLSession:session task:task didCompleteWithError:nil];
    assert(tf_load().code == TFCancelled && !tf_install(1));
}

static void checkLive(void) {
    NSDictionary *plan = @{@"url": @"https://api.github.com/repos/cyriltovena/leech/releases/latest",
        @"headers": @{@"Accept": @"application/vnd.github+json", @"User-Agent": @"Transfusion/0.1"},
        @"idle_timeout_seconds": @15, @"total_timeout_seconds": @30, @"max_bytes": @1048576};
    NSData *config = [NSJSONSerialization dataWithJSONObject:@{@"request": plan, @"current": @"0.0.1"} options:0 error:nil];
    uint64_t token = 5;
    TFFlow f = {.token = token, .code = TFChecking};
    assert(tf_begin(&f, config.bytes, config.length) && tf_start(&f));
    TFSession *old = current;
    NSURLSessionDataTask *attempt = old.request;
    assert([[attempt.originalRequest valueForHTTPHeaderField:@"Accept"] isEqual:plan[@"headers"][@"Accept"]]);
    cancelCurrent();
    assert(tf_start(&f));
    assert(current != old && current->flow.token == old->flow.token);
    [old URLSession:NSURLSession.sharedSession task:attempt didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:-999 userInfo:nil]];
    assert(old->flow.code == TFCancelled && tf_load().code == TFChecking);
    spin(TFChecking);
    assert(tf_load().code == TFResponse && [json(payload(token, 2))[@"status"] integerValue] == 200);
    NSMutableData *data = [NSMutableData dataWithLength:tf_size(token, false)];
    assert(tf_read(token, false, data.mutableBytes, data.length));
    assert([json(data)[@"tag_name"] hasPrefix:@"v"]);
    tf_resolve(&f, (const uint8_t *)"1.0.0", 5, NULL, 0);
    spin(TFChecking);
    assert(tf_load().code == TFInspect && tf_load().source == TFUnknown);
    assert(!tf_install(token) && !tf_finish_quit(token));
    NSLog(@"HTTPS %@", json(data)[@"tag_name"]);
}

static void checkKeg(NSString *prefix, NSString *name, NSString *app, NSString *bundleID) {
    BOOL binary = app == nil;
    NSString *target = binary ? [@"bin/" stringByAppendingString:name] :
        [NSString stringWithFormat:@"libexec/%@.app", app];
    NSString *relative = binary ? target : [target stringByAppendingFormat:@"/Contents/MacOS/%@", app];
    NSString *exe = [prefix stringByAppendingFormat:@"/Cellar/%@/1.0.0/%@", name, relative];
    NSDictionary *config = @{@"current":@"1.0.0", @"formula":[@"cyriltovena/tap/" stringByAppendingString:name],
        @"cask":[@"cyriltovena/tap/cyriltovena-" stringByAppendingString:name],
        @"bundle_id":bundleID};
    assert(!detectKeg(config, @"/tmp/elsewhere", @[prefix]));
    assert(!detectKeg(config, exe, @[@"/unrelated"]));
    NSMutableDictionary *wrong = config.mutableCopy;
    if ([name isEqual:@"bloodclip"]) {
        wrong[@"bundle_id"] = @"dev.cyriltovena.bloodclip";
        assert(!detectKeg(wrong, exe, @[prefix]));
        wrong[@"bundle_id"] = bundleID;
    }
    wrong[@"formula"] = [@"other/tap/" stringByAppendingString:name];
    assert(!detectKeg(wrong, exe, @[prefix]));
    wrong[@"formula"] = @"--unsafe";
    assert(!detectKeg(wrong, exe, @[prefix]));
    TFKeg *keg = detectKeg(config, exe, @[prefix]);
    assert(keg);
    assert([keg probe:@"2.0.0"] == TFReady);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *pin = [prefix stringByAppendingFormat:@"/var/homebrew/pinned/%@", name];
    assert([fm createSymbolicLinkAtPath:pin withDestinationPath:@"missing" error:nil]);
    assert([keg probe:@"2.0.0"] == TFPinned && ![keg upgrade:@"2.0.0"]);
    assert([fm removeItemAtPath:pin error:nil]);
    NSString *fail = [prefix stringByAppendingString:@"/fail"];
    assert([fm createFileAtPath:fail contents:nil attributes:nil]);
    assert(![keg upgrade:@"2.0.0"]);
    assert([fm removeItemAtPath:fail error:nil]);
    current = [TFSession new];
    current->flow.token = 9;
    current.directProbe = directApp;
    current.keg = keg;
    current.next = @"2.0.0";
    current->flow.source = TFReady;
    current->flow.code = TFAvailable;
    assert(!tf_install(9) && tf_load().code == TFAvailable);
    current.directProbe = directInstaller;
    assert(!tf_install(8) && tf_install(9) && !tf_install(9));
    spin(TFInstalling);
    assert(tf_load().code == TFRestartRequired && tf_load().percent == 100);
    NSString *expected = [prefix stringByAppendingFormat:@"/Cellar/%@/2.0.0/%@", name, target];
    assert([current.launchPath isEqual:expected]);
    assert(!tf_finish_quit(8));
    if (binary) {
        assert(tf_finish_quit(9) && !tf_finish_quit(9));
        assert(tf_load().code == TFRestarting);
    } else {
        assert(([fm removeItemAtPath:[prefix stringByAppendingFormat:@"/opt/%@", name] error:nil]));
        assert(!tf_finish_quit(9) && tf_load().code == TFRelaunch);
    }
}

static void checkDirect(void) {
    assert(!safeFeed(@{}));
    assert(!directInstaller(@{}, runningExecutable()));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *root = canonical([NSString stringWithUTF8String:argv[1]]);
        checkHTTP();
        checkRetry();
        checkOptOut();
        checkDirect();
        if (getenv("TF_LIVE")) checkLive();
        NSString *prefix = [root stringByAppendingString:@"/opt/homebrew"];
        checkKeg(prefix, @"pulse", @"Pulse", @"dev.cyriltovena.pulse");
        checkKeg([root stringByAppendingString:@"/usr/local"], @"bloodclip", @"BloodClip", @"dev.cyriltovena.bloodshot");
        checkKeg(prefix, @"leech", nil, @"com.github.cyriltovena.leech");
    }
}
