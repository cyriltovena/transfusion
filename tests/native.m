#import "../native/updater.m"
#import <assert.h>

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
        assert(tf_load().code == TFResponse && tf_load().http == 429);
        assert([json(payload(2, 6))[@"retry"] isEqual:delay.stringValue]);
        assert(!current.data);
    }
    const uint64_t now = 1700000000;
    NSData *date = headers(response(429, @{@"Retry-After":@"Tue, 14 Nov 2023 22:14:20 GMT"}), now);
    assert([json(date)[@"deadline"] unsignedLongLongValue] == now + 60);
    NSDictionary *h = json(headers(response(403, @{@"X-RateLimit-Reset":@"1700000300",
        @"X-RateLimit-Remaining":@"0"}), now));
    assert([h[@"reset"] isEqual:@"1700000300"] && [h[@"remaining"] isEqual:@"0"] && h[@"retry"] == NSNull.null);
    [current complete:response(429, @{@"Retry-After":@"60"}) expected:[NSURL URLWithString:@"https://example.org"] error:nil];
    assert(current->flow.code == TFBadResponse && !current->flow.delay);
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
    tf_resolve(3, (const uint8_t *)"2.0.0", 5, true, NULL, 0);
    assert(tf_load().code == TFCancelled);
    current->flow.code = TFResponse;
    current.cancelled = NO;
    current->flow.automatic = YES;
    current.directProbe = countProbe;
    current.config = @{};
    tf_resolve(3, (const uint8_t *)"2.0.0", 5, true, (const uint8_t *)"{}", 2);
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
    assert(probes == 1 && tf_load().code == TFCurrent);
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
    assert(s->flow.code == TFNetwork);
    s->flow.code = TFChecking;
    [s URLSession:session dataTask:task didReceiveData:[NSMutableData dataWithLength:1024 * 1024 + 1]];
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
    NSData *config = [@"{\"url\":\"https://api.github.com/repos/cyriltovena/leech/releases/latest\",\"current\":\"0.0.1\"}" dataUsingEncoding:NSUTF8StringEncoding];
    uint64_t token = 5;
    TFFlow f = {.token = token, .code = TFChecking};
    assert(tf_begin(&f, config.bytes, config.length) && tf_start(&f));
    TFSession *old = current;
    NSURLSessionDataTask *attempt = old.request;
    cancelCurrent();
    assert(tf_start(&f));
    assert(current != old && current->flow.token == old->flow.token);
    [old URLSession:NSURLSession.sharedSession task:attempt didCompleteWithError:[NSError errorWithDomain:NSURLErrorDomain code:-999 userInfo:nil]];
    assert(old->flow.code == TFCancelled && tf_load().code == TFChecking);
    spin(TFChecking);
    assert(tf_load().code == TFResponse && tf_load().http == 200);
    NSMutableData *data = [NSMutableData dataWithLength:tf_size(token, false)];
    assert(tf_read(token, false, data.mutableBytes, data.length));
    assert([json(data)[@"tag_name"] hasPrefix:@"v"]);
    tf_resolve(token, (const uint8_t *)"1.0.0", 5, true, NULL, 0);
    spin(TFChecking);
    assert(tf_load().code == TFAvailable && tf_load().source == TFUnknown);
    assert(!tf_install(token) && !tf_finish_quit(token));
    NSLog(@"HTTPS %@", json(data)[@"tag_name"]);
}

static void checkKeg(NSString *prefix, NSString *name) {
    NSString *app = name.capitalizedString;
    BOOL binary = [name isEqual:@"leech"];
    NSString *relative = binary ? @"bin/leech" :
        [NSString stringWithFormat:@"libexec/%@.app/Contents/MacOS/%@", app, app];
    NSString *exe = [prefix stringByAppendingFormat:@"/Cellar/%@/1.0.0/%@", name, relative];
    NSDictionary *config = @{@"current":@"1.0.0", @"formula":[@"cyriltovena/tap/" stringByAppendingString:name],
        @"cask":[@"cyriltovena/tap/cyriltovena-" stringByAppendingString:name],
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
    assert([keg probe:@"2.0.0"] == TFNeedsInfo && keg.info.length);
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
    assert(tf_load().code == TFRecheck);
    assert(!tf_cask(9) && tf_size(9, 2) && tf_size(9, 3) && tf_size(9, 4) && tf_size(9, 5));
    tf_upgrade(8, TFReady);
    assert(tf_load().code == TFRecheck);
    tf_upgrade(9, TFReady);
    tf_upgrade(9, TFUnavailable);
    spin(TFInstalling);
    assert(tf_load().code == TFRestartRequired && tf_load().percent == 100);
    assert([current.launchPath containsString:@"/2.0.0/"]);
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
        for (NSString *name in @[@"pulse", @"bloodshot", @"leech"]) {
            NSString *suffix = [name isEqual:@"bloodshot"] ? @"/usr/local" : @"/opt/homebrew";
            checkKeg([root stringByAppendingString:suffix], name);
        }
    }
}
