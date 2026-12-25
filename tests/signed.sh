#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sdk=${SPARKLE_SDK:?Set SPARKLE_SDK to the Sparkle 2.11.1 distribution}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
bash tests/inspection.sh "$tmp"
cat > "$tmp/key.swift" <<'SWIFT'
import CryptoKit
import Foundation
let key = Curve25519.Signing.PrivateKey()
try key.rawRepresentation.base64EncodedData().write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
print(key.publicKey.rawRepresentation.base64EncodedString())
SWIFT
public=$(swift "$tmp/key.swift" "$tmp/key")
swift "$tmp/key.swift" "$tmp/wrong" >/dev/null
app="$tmp/Fixture.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundleIdentifier</key><string>org.example.transfusion.fixture</string>
<key>CFBundleShortVersionString</key><string>1.2.3</string>
<key>CFBundleVersion</key><string>123</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
cat > "$tmp/fixture.m" <<'OBJC'
#import "updater.m"
#import <assert.h>
#import <Sparkle/Sparkle.h>
#ifdef TF_BLOOD_UI
#import "ui_abi.h"
#import "ui_host_abi.h"
#endif
@interface InvalidItem : NSObject
@end
@implementation InvalidItem
- (NSInteger)signingValidationStatus { return SPUAppcastSigningValidationStatusFailed; }
@end
static void checkDriver(id instance) {
    id<TFUpdateDriver, SPUUserDriver, SPUUpdaterDelegate> d = instance;
    __block TFState phase = TFIdle;
    __block uint64_t percent = 0;
    d.report = ^(TFState state, uint64_t progress) { phase = state; percent = progress; };
    [d showDownloadDidReceiveExpectedContentLength:500];
    [d showDownloadDidReceiveDataOfLength:125];
    assert(phase == TFInstalling && percent == 25);
    __block NSInteger choice = -1;
    id item = [InvalidItem new];
    [d showUpdateFoundWithAppcastItem:item state:item reply:^(SPUUserUpdateChoice c) { choice = c; }];
    assert(phase == TFSignature && choice == SPUUserUpdateChoiceDismiss);
    choice = -1;
    driver = d;
    current = [TFSession new];
    current->flow.token = 1;
    current->flow.source = TFDirect;
    current->flow.code = TFRestartRequired;
#ifdef TF_BLOOD_UI
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
    uint64_t host = blood_ui_open(96, 64, (const uint8_t *)"Test", 4,
        UI_WINDOW_STANDARD | UI_WINDOW_START_HIDDEN | UI_WINDOW_SCALE_1X);
    assert(host && NSApp.delegate);
    HostEvent events[64];
    while (blood_ui_poll(host, 0, events, 64)) {}
#endif
    [d showReadyToInstallAndRelaunch:^(SPUUserUpdateChoice c) {
        choice = c;
#ifdef TF_BLOOD_UI
        // Stand in for Sparkle's quit event. Exercise the real Blood delegate
        // without asking AppKit to terminate the process.
        assert([NSApp.delegate applicationShouldTerminate:NSApp] == NSTerminateCancel);
#endif
    }];
    assert(phase == TFRestartRequired && choice == -1 && ![d updaterShouldRelaunchApplication:item]);
    assert(tf_approve_sparkle(1) == 1 && tf_load().code == TFRestarting && !d.readyToRestart);
    assert(!tf_approve_sparkle(1));
    [d showInstallingUpdateWithApplicationTerminated:NO retryTerminatingApplication:^{ assert(false); }];
#ifdef TF_BLOOD_UI
    unsigned quits = 0;
    uint64_t n;
    while ((n = blood_ui_poll(host, 0, events, 64))) {
        for (uint64_t i = 0; i < n; ++i) {
            if (events[i].kind == 10 && events[i].mods == UI_QUIT_APP) ++quits;
        }
    }
    assert(quits == 1);
    blood_ui_close(host);
#endif
    assert(choice == SPUUserUpdateChoiceInstall && [d updaterShouldRelaunchApplication:item]);
}
int main(void) {
    @autoreleasepool {
        NSBundle *app = NSBundle.mainBundle;
        assert(safeFeed(app.infoDictionary) && signedBundle(app.bundlePath));
        NSDictionary *config = @{@"current":@"1.2.3", @"bundle_id":app.bundleIdentifier};
        if (getenv("CHECK_IDENTITY")) {
            NSString *parent = app.bundlePath.stringByDeletingLastPathComponent;
            assert(directIdentity(config, app, runningExecutable(), parent.stringByDeletingLastPathComponent));
            assert(!directIdentity(config, app, runningExecutable(), @"/unrelated"));
            return 0;
        }
        assert(!directInstaller(config, runningExecutable()));
        NSBundle *plugin = embeddedInstaller(app);
        if (getenv("EXPECT_MISSING_DRIVER")) {
            assert(!plugin);
            return 0;
        }
        assert(plugin && !plugin.loaded);
        driver = loadDriver(plugin);
        assert(driver && [driver prepare] && !driver.sessionInProgress && !driver.readyToRestart);
        checkDriver(driver);
    }
}
OBJC
extra=(-Inative)
if [[ -n ${BLOOD_ROOT:-} ]]; then
    ui="$BLOOD_ROOT/pkg/ui"
    extra+=(-DTF_BLOOD_UI -std=c23 -I"$ui" -I"$ui/mac" "$ui/mac/"{shell,metal,a11y}_mac.m
        -framework Metal -framework QuartzCore -framework CoreText -framework ImageIO
        -framework UniformTypeIdentifiers -framework Carbon -framework CoreVideo -framework IOSurface -framework CoreGraphics)
fi
clang "${extra[@]}" -F"$sdk" -fno-autolink -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 -framework Foundation -framework AppKit -framework Security "$tmp/fixture.m" "$tmp/inspect.dylib" -Wl,-rpath,@loader_path/../Frameworks -o "$app/Contents/MacOS/Fixture"
python3 scripts/sparkle.py stage "$sdk" owner/sample "$app" "$tmp/Applications" --public-key "$public"
test ! -e "$app/Contents/Frameworks"
test ! -e "$app/Contents/PlugIns"
direct="$tmp/Applications/Fixture.app"
cp "$tmp/inspect.dylib" "$direct/Contents/Frameworks/"
mv "$direct/Contents/PlugIns/Transfusion.bundle" "$tmp/Transfusion.bundle"
codesign --force --sign - "$direct"
# The inspector requires the canonical executable path. On macOS the
# temporary directory under /var is an alias for /private/var.
CHECK_IDENTITY=1 "$(cd "$direct" && pwd -P)/Contents/MacOS/Fixture"
EXPECT_MISSING_DRIVER=1 "$direct/Contents/MacOS/Fixture"
mv "$tmp/Transfusion.bundle" "$direct/Contents/PlugIns/"
codesign --force --sign - "$direct"
"$direct/Contents/MacOS/Fixture"
if python3 scripts/sparkle.py release "$sdk" owner/sample "$direct" "$tmp/rejected" --key "$tmp/wrong" 2>"$tmp/error"; then exit 1; fi
grep -q 'does not match SUPublicEDKey' "$tmp/error" || { cat "$tmp/error"; exit 1; }
test ! -e "$tmp/rejected"
python3 scripts/sparkle.py release "$sdk" owner/sample "$direct" "$tmp/out" --key "$tmp/key"
feed="$tmp/out/appcast.xml"
grep -q 'sparkle:bundleIdentifier>org.example.transfusion.fixture' "$feed"
grep -q 'releases/download/v1.2.3/sample-1.2.3-direct-universal.zip' "$feed"
ditto -x -k "$tmp/out/"*.zip "$tmp/unpacked"
codesign --verify --deep --strict "$tmp/unpacked/Fixture.app"
"$tmp/unpacked/Fixture.app/Contents/MacOS/Fixture"
test -L "$tmp/unpacked/Fixture.app/Contents/Frameworks/Sparkle.framework/Versions/Current"
sed -i '' 's/owner\/sample/owner\/forged/' "$feed"
if "$sdk/bin/sign_update" --ed-key-file "$tmp/key" --verify "$feed" >"$tmp/tamper" 2>&1; then exit 1; fi
grep -q "failed to pass signing verification" "$tmp/tamper"
echo 'Signed feed fixtures passed'
