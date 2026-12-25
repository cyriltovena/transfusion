#import "../native/updater.m"
#import <assert.h>

static void spin(TFState state) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (current.state == state && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
    assert(current.state != state);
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
    uint64_t token = tf_start(config.bytes, config.length, false);
    assert(token && !tf_due() && !tf_start(config.bytes, config.length, false));
    spin(TFChecking);
    assert(tf_state(token) == TFResponse && tf_http(token) == 200);
    NSMutableData *data = [NSMutableData dataWithLength:tf_size(token, false)];
    assert(tf_read(token, false, data.mutableBytes, data.length));
    assert([json(data)[@"tag_name"] hasPrefix:@"v"]);
    tf_resolve(token, (const uint8_t *)"1.0.0", 5, true, NULL, 0);
    spin(TFChecking);
    assert(tf_state(token) == TFAvailable && tf_source(token) == TFUnknown);
    assert(!tf_install(token) && !tf_restart(token));
    NSLog(@"HTTPS %@", json(data)[@"tag_name"]);
}

static void checkKeg(NSString *prefix, NSString *name) {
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
    current.keg = keg;
    current.next = @"2.0.0";
    current.source = TFReady;
    current.state = TFAvailable;
    assert(!tf_install(8) && tf_install(9) && !tf_install(9));
    spin(TFInstalling);
    assert(tf_state(9) == TFRestartRequired && tf_progress(9) == 100);
    assert([current.launchPath containsString:@"/2.0.0/"]);
    assert(!tf_restart(8));
    if (binary) {
        assert(tf_restart(9) && !tf_restart(9));
    } else {
        assert(([fm removeItemAtPath:[prefix stringByAppendingFormat:@"/opt/%@", name] error:nil]));
        assert(!tf_restart(9) && tf_state(9) == TFRelaunch);
    }
}

static void checkDriver(void) {
    TFDriver *d = [TFDriver new];
    __block TFState phase = TFIdle;
    __block uint64_t percent = 0;
    d.report = ^(TFState state, uint64_t progress) { phase = state; percent = progress; };
    [d showDownloadDidReceiveExpectedContentLength:500];
    [d showDownloadDidReceiveDataOfLength:125];
    assert(phase == TFInstalling && percent == 25);
    __block NSInteger choice = -1;
    [d showUpdateFoundWithAppcastItem:nil state:nil reply:^(SPUUserUpdateChoice c) { choice = c; }];
    assert(phase == TFSignature && choice == SPUUserUpdateChoiceDismiss);
    choice = -1;
    [d showReadyToInstallAndRelaunch:^(SPUUserUpdateChoice c) { choice = c; }];
    assert(phase == TFRestartRequired && choice == -1 && ![d updaterShouldRelaunchApplication:nil]);
    [d approve];
    assert(choice == SPUUserUpdateChoiceInstall && [d updaterShouldRelaunchApplication:nil]);
    assert(!safeFeed(@{}));
    assert(!directFramework(@{}, runningExecutable()));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        checkHTTP();
        checkDriver();
        if (getenv("TF_LIVE")) checkLive();
        NSString *root = canonical([NSString stringWithUTF8String:argv[1]]);
        for (NSString *name in @[@"pulse", @"bloodshot", @"leech"]) {
            NSString *suffix = [name isEqual:@"bloodshot"] ? @"/usr/local" : @"/opt/homebrew";
            checkKeg([root stringByAppendingString:suffix], name);
        }
    }
}
