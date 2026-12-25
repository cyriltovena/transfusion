#import "../native/homebrew.h"
#import <assert.h>

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        NSString *prefix = canonical([NSString stringWithUTF8String:argv[1]]);
        NSString *exe = [prefix stringByAppendingString:@"/Apps/Pulse.app/Contents/MacOS/Pulse"];
        NSMutableDictionary *config = [@{@"current":@"1.0.0", @"bundle_id":@"dev.cyriltovena.pulse",
            @"formula":@"cyriltovena/tap/pulse", @"cask":@"cyriltovena/tap/cyriltovena-pulse"} mutableCopy];
        assert(!detectKeg(config, [prefix stringByAppendingString:@"/Copy/Pulse.app/Contents/MacOS/Pulse"], @[prefix]));
        config[@"bundle_id"] = @"org.example.pulse";
        assert(!detectKeg(config, exe, @[prefix]));
        config[@"bundle_id"] = @"dev.cyriltovena.pulse";
        config[@"cask"] = @"cyriltovena/other/cyriltovena-pulse";
        assert(!detectKeg(config, exe, @[prefix]));
        config[@"cask"] = @"cyriltovena/tap/cyriltovena-pulse";
        TFKeg *keg = detectKeg(config, exe, @[prefix]);
        assert(keg && [keg probe:nil] == TFUnavailable);
        assert([keg probe:@"2.0.0"] == TFNeedsInfo && keg.info.length);
        NSString *pin = [prefix stringByAppendingString:@"/var/homebrew/pinned_casks/cyriltovena-pulse"];
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *mode in @[@"untrusted", @"failed", @"empty", @"malformed", @"incomplete"]) {
            NSString *flag = [prefix stringByAppendingPathComponent:mode];
            assert([fm createFileAtPath:flag contents:nil attributes:nil]);
            BOOL hasBody = [mode isEqual:@"malformed"] || [mode isEqual:@"incomplete"];
            assert([keg probe:@"2.0.0"] == (hasBody ? TFNeedsInfo : TFInspectionFailed));
            assert(![fm fileExistsAtPath:[prefix stringByAppendingString:@"/upgraded"]]);
            assert([fm removeItemAtPath:flag error:nil]);
        }
        assert([fm createSymbolicLinkAtPath:pin withDestinationPath:@"missing" error:nil]);
        assert([keg probe:@"2.0.0"] == TFPinned && ![keg upgrade:@"2.0.0"]);
        assert([fm removeItemAtPath:pin error:nil]);
        assert([[keg upgrade:@"2.0.0"] isEqual:[prefix stringByAppendingString:@"/Apps/Pulse.app"]]);
        assert(![keg target:@"1.0.0"]);
        assert([fm removeItemAtPath:[prefix stringByAppendingString:
            @"/Caskroom/cyriltovena-pulse/2.0.0/archive/Pulse.app"] error:nil]);
        assert(![keg target:@"2.0.0"]);
    }
}
