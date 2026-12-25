#!/bin/sh
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$tmp"
mkdir sample
cd sample
cat > package.blood <<'EOF'
Package {
    name: "sample"
    entry: "sample.main"
}
EOF
cp "$root/tests/consumer.txt" main.blood
if [ "$#" -eq 0 ]; then set -- github:cyriltovena/transfusion@v0.1.0-alpha.3; fi
blood pkg add "$@" --allow-ffi
cat package.blood
blood check
blood run
if [ "$(uname -s)" != Darwin ]; then exit 0; fi
blood build --lto full --target x86_64-apple-darwin -o "$tmp/intel"
file "$tmp/intel"
cp package.blood base.txt
cp "$root/tests/callbacks.txt" main.blood
cp "$root/tests/callbacks.m" callbacks.m
sed -i '' '/^Package {/a\
    ffi: Ffi { symbols: ["fixture_*"], macos: Link { c_sources: ["callbacks.m"], c_flags: ["-fobjc-arc"], frameworks: ["AppKit"] } }
' package.blood
blood check
(unset TF_LIVE; blood run)
echo "AppKit fixture passed"
blood build --lto full --target x86_64-apple-darwin -o "$tmp/intel-callbacks"
file "$tmp/intel-callbacks"
if [ -n "${TF_LIVE:-}" ]; then
    blood run
    echo "Live AppKit callbacks passed"
    cp base.txt package.blood
    cp "$root/tests/live.txt" main.blood
    cat > loop.m <<'OBJC'
#import <Foundation/Foundation.h>
void fixture_step(void) {
    @autoreleasepool {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }
}
OBJC
    sed -i '' '/^Package {/a\
    ffi: Ffi { symbols: ["fixture_step"], macos: Link { c_sources: ["loop.m"], frameworks: ["Foundation"] } }
' package.blood
    blood run
    echo "Live consumer passed"
fi
