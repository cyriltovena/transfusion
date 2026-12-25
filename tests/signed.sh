#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
sdk=${SPARKLE_SDK:?Set SPARKLE_SDK to the Sparkle 2.11.1 distribution}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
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
int main(void) {
    @autoreleasepool {
        NSBundle *app = NSBundle.mainBundle;
        assert(safeFeed(app.infoDictionary) && signedBundle(app.bundlePath));
        assert(!directFramework(@{@"current":@"1.2.3", @"bundle_id":app.bundleIdentifier}, runningExecutable()));
        NSBundle *sdk = [NSBundle bundleWithPath:[app.privateFrameworksPath stringByAppendingPathComponent:@"Sparkle.framework"]];
        assert([sdk loadAndReturnError:nil]);
        Class cls = [sdk classNamed:@"SPUUpdater"];
        assert(cls && [[NSBundle bundleForClass:cls].bundlePath isEqual:sdk.bundlePath]);
        TFDriver *driver = [TFDriver new];
        SPUUpdater *updater = [[cls alloc] initWithHostBundle:app applicationBundle:app userDriver:driver delegate:driver];
        assert(updater && [updater startUpdater:nil] && updater.canCheckForUpdates);
    }
}
OBJC
clang -Inative -fobjc-arc -arch arm64 -arch x86_64 -mmacosx-version-min=15.0 -framework Foundation -framework AppKit -framework Security "$tmp/fixture.m" -o "$app/Contents/MacOS/Fixture"
python3 scripts/sparkle.py stage "$sdk" owner/sample "$app" "$tmp/direct" --public-key "$public"
test ! -e "$app/Contents/Frameworks"
direct="$tmp/direct/Fixture.app"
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
test -L "$tmp/unpacked/Fixture.app/Contents/Frameworks/Sparkle.framework/Versions/Current"
sed -i '' 's/owner\/sample/owner\/forged/' "$feed"
if "$sdk/bin/sign_update" --ed-key-file "$tmp/key" --verify "$feed" >"$tmp/tamper" 2>&1; then exit 1; fi
grep -q "failed to pass signing verification" "$tmp/tamper"
echo 'Signed feed fixtures passed'
