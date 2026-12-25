#import "../native/updater.m"
#import <assert.h>

static void spin(TFState state) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (current.state == state && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    assert(current.state != state);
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
        current.token = 2;
        current.state = TFChecking;
        [current URLSession:NSURLSession.sharedSession task:(id)task didCompleteWithError:nil];
        assert(tf_state(2) == TFRateLimit && tf_http(2) == 429);
        assert(tf_retry_after(2) == delay.unsignedLongLongValue);
        uint64_t next = tf_create(NULL, 0);
        assert(next && !tf_retry_after(next) && !tf_retry_after(2));
    }
    const double now = 1700000000;
    assert(retryDelay(response(429, @{@"Retry-After":@"Tue, 14 Nov 2023 22:14:20 GMT"}), now) == 60);
    assert(retryDelay(response(429, @{@"X-RateLimit-Reset":@"1700000300"}), now) == 300);
    assert(retryDelay(response(429, @{@"X-RateLimit-Reset":@"1699999999"}), now) == 0);
    for (NSString *bad in @[@"0", @"-1", @"60s", @"1.5", @"86401", @"18446744073709551616", @"now"]) {
        assert(!retryDelay(response(429, @{@"Retry-After":bad}), now));
        assert(!retryDelay(response(429, @{@"X-RateLimit-Reset":bad}), now));
    }
    [current complete:response(403, @{@"Retry-After":@"60"}) expected:url error:nil];
    assert(current.state == TFRateLimit && current.retryAfter == 60);
    [current complete:response(403, @{@"X-RateLimit-Remaining":@"0",
        @"X-RateLimit-Reset":@(time(NULL) + 60).stringValue}) expected:url error:nil];
    assert(current.state == TFRateLimit && current.retryAfter && current.retryAfter <= 60);
    [current complete:response(503, @{@"Retry-After":@"60"}) expected:url error:nil];
    assert(current.state == TFHttp && !current.retryAfter);
    [current complete:response(429, @{@"Retry-After":@"60"}) expected:[NSURL URLWithString:@"https://example.org"] error:nil];
    assert(current.state == TFBadResponse && !current.retryAfter);
}

static unsigned probes;
static NSBundle *countProbe(NSDictionary *config, NSString *exe) {
    probes++;
    return nil;
}

static void checkOptOut(void) {
    current = [TFSession new];
    current.token = 3;
    current.state = TFResponse;
    current.automatic = YES;
    current.data = [NSMutableData dataWithLength:32];
    assert(!tf_automatic(3, false, false));
    assert(tf_state(3) == TFCancelled && !tf_size(3, false));
    tf_resolve(3, (const uint8_t *)"2.0.0", 5, true, NULL, 0);
    assert(tf_state(3) == TFCancelled);
    current.state = TFResponse;
    assert(!tf_automatic(3, false, false) && tf_state(3) == TFResponse);
    current.automatic = YES;
    current.directProbe = countProbe;
    current.config = @{};
    tf_resolve(3, (const uint8_t *)"2.0.0", 5, true, (const uint8_t *)"{}", 2);
    assert(tf_state(3) == TFChecking && tf_size(3, false) == 2);
    assert(!tf_automatic(3, false, false) && !tf_size(3, false));
    // Also cancel a check already queued behind another inspection.
    dispatch_suspend(inspectionQueue());
    TFSession *queued = [TFSession new];
    queued.token = 4;
    queued.state = TFChecking;
    queued.config = @{};
    queued.directProbe = countProbe;
    current = queued;
    [queued detect];
    assert(tf_cancel(4));
    dispatch_resume(inspectionQueue());
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    dispatch_sync(inspectionQueue(), ^{});
    assert(!probes && tf_state(4) == TFCancelled && tf_source(4) == TFUnknown);
    // A non-cancelled check still reaches the provider.
    current.state = TFChecking;
    [current detect];
    spin(TFChecking);
    assert(probes == 1 && tf_state(4) == TFCurrent);
}

static void checkHTTP(void) {
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/"];
    NSHTTPURLResponse *(^response)(NSInteger) = ^(NSInteger status) {
        return [[NSHTTPURLResponse alloc] initWithURL:url statusCode:status HTTPVersion:@"HTTP/1.1"
            headerFields:@{@"X-RateLimit-Remaining":@"0"}];
    };
    assert(responseState(response(200), url) == TFResponse);
    assert(responseState(response(200), [NSURL URLWithString:@"https://example.org/"]) == TFBadResponse);
    assert(responseState(response(404), url) == TFHttp);
    assert(responseState(response(403), url) == TFRateLimit);
    assert(responseState(response(429), url) == TFRateLimit);
    NSURLSession *session = NSURLSession.sharedSession;
    NSURLSessionDataTask *task = [session dataTaskWithURL:url];
    TFSession *s = [TFSession new];
    s.state = TFChecking;
    [s URLSession:session task:task didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:-1001 userInfo:nil]];
    assert(s.state == TFNetwork);
    s.state = TFChecking;
    [s URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:1024 * 1024 + 1]];
    assert(s.state == TFBadResponse);
    __block BOOL refused = NO;
    [s URLSession:session task:task willPerformHTTPRedirection:response(302) newRequest:[NSURLRequest requestWithURL:url]
        completionHandler:^(NSURLRequest *r) { refused = r == nil; }];
    assert(refused);
    current = s;
    s.token = 1;
    s.state = TFChecking;
    assert(tf_cancel(1) && !tf_cancel(1));
    [s URLSession:session task:task didCompleteWithError:nil];
    assert(tf_state(1) == TFCancelled && !tf_install(1));
}

static void checkLive(void) {
    NSData *config = [@"{\"repo\":\"cyriltovena/leech\",\"current\":\"0.0.1\"}" dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t token = tf_create(config.bytes, config.length);
    assert(token && tf_start(token) && !tf_start(token) && !tf_automatic(token, true, false));
    assert(!tf_create(config.bytes, config.length));
    TFSession *old = current;
    NSURLSessionDataTask *attempt = old.request;
    assert(tf_cancel(token) && tf_start(token));
    assert(current != old && current.token == old.token);
    [old URLSession:NSURLSession.sharedSession task:attempt didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:-999 userInfo:nil]];
    assert(old.state == TFCancelled && tf_state(token) == TFChecking);
    spin(TFChecking);
    assert(tf_state(token) == TFResponse && tf_http(token) == 200);
    NSMutableData *data = [NSMutableData dataWithLength:tf_size(token, false)];
    assert(tf_read(token, false, data.mutableBytes, data.length));
    assert([json(data)[@"tag_name"] hasPrefix:@"v"]);
    tf_resolve(token, (const uint8_t *)"1.0.0", 5, true, NULL, 0);
    spin(TFChecking);
    assert(tf_state(token) == TFAvailable && tf_source(token) == TFUnknown);
    assert(!tf_install(token) && !tf_restart(token, false));
    NSLog(@"HTTPS %@", json(data)[@"tag_name"]);
}

static void checkKeg(NSString *prefix, NSString *name, BOOL vetoOnly) {
    NSString *app = name.capitalizedString;
    BOOL binary = [name isEqual:@"leech"];
    NSString *relative = binary ? @"bin/leech" :
        [NSString stringWithFormat:@"libexec/%@.app/Contents/MacOS/%@", app, app];
    NSString *exe = [prefix stringByAppendingFormat:@"/Cellar/%@/1.0.0/%@", name, relative];
    NSDictionary *config = @{@"current":@"1.0.0", @"formula":[@"cyriltovena/tap/" stringByAppendingString:name],
        @"bundle_id":[@"dev.cyriltovena." stringByAppendingString:name]};
    assert(!detectKeg(config, @"/tmp/elsewhere", @[prefix]));
    assert(!detectKeg(config, exe, @[@"/unrelated"]));
    NSMutableDictionary *wrong = config.mutableCopy;
    wrong[@"formula"] = [@"other/tap/" stringByAppendingString:name];
    assert(!detectKeg(wrong, exe, @[prefix]));
    wrong[@"formula"] = @"--unsafe";
    assert(!detectKeg(wrong, exe, @[prefix]));
    TFKeg *keg = detectKeg(config, exe, @[prefix]);
    assert(keg);
    assert([keg probe:@"3.0.0"] == TFUnavailable);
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
    current.token = 9;
    current.directProbe = directApp;
    current.keg = keg;
    current.next = @"2.0.0";
    current.source = TFReady;
    current.state = TFAvailable;
    assert(!tf_install(9) && tf_state(9) == TFAvailable);
    current.directProbe = directInstaller;
    assert(!tf_install(8) && tf_install(9) && !tf_install(9));
    spin(TFInstalling);
    assert(tf_state(9) == TFRestartRequired && tf_progress(9) == 100);
    assert([current.launchPath containsString:@"/2.0.0/"]);
    assert(!tf_restart(8, false));
    uint64_t rejected = tf_restart(9, false);
    assert(rejected > 1 && !tf_restart(9, false) && tf_state(9) == TFRestartRequired);
    assert(!tf_finish_quit(rejected, false) && !tf_finish_quit(rejected, true));
    if (vetoOnly) return;
    uint64_t request = tf_restart(9, false);
    assert(request > 1 && request != rejected && !tf_finish_quit(rejected, true));
    if (binary) {
        assert(tf_finish_quit(request, true) && !tf_finish_quit(request, true));
        assert(tf_state(9) == TFRestarting && !tf_restart(9, false));
    } else {
        assert(([fm removeItemAtPath:[prefix stringByAppendingFormat:@"/opt/%@", name] error:nil]));
        assert(!tf_finish_quit(request, true) && tf_state(9) == TFRelaunch);
    }
}

static void checkDirect(void) {
    assert(!safeFeed(@{}));
    assert(!directInstaller(@{}, runningExecutable()));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2 || argc == 3);
        NSString *root = canonical([NSString stringWithUTF8String:argv[1]]);
        if (argc == 3) {
            checkKeg([root stringByAppendingString:@"/opt/homebrew"], @"leech", YES);
            return 0;
        }
        checkHTTP();
        checkRetry();
        checkOptOut();
        checkDirect();
        if (getenv("TF_LIVE")) checkLive();
        for (NSString *name in @[@"pulse", @"bloodshot", @"leech"]) {
            NSString *suffix = [name isEqual:@"bloodshot"] ? @"/usr/local" : @"/opt/homebrew";
            checkKeg([root stringByAppendingString:suffix], name, NO);
        }
    }
}
