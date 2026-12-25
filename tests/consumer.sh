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
if [ "$#" -eq 0 ]; then set -- github:cyriltovena/transfusion@v0.1.0-alpha.4; fi
blood pkg add "$@" --allow-ffi
cat package.blood
blood check
blood run
if [ "$(uname -s)" != Darwin ]; then exit 0; fi
# Inspect both release architectures. Require positive markers too, so a
# stripped symbol table or an empty consumer cannot pass the absence checks.
for target in macos-arm64 x86_64-apple-darwin; do
    cp "$root/tests/consumer.txt" main.blood
    blood build --release --lto full --target "$target" -o "$tmp/full"
    nm "$tmp/full" > "$tmp/symbols"
    grep -q ' _tf_install$' "$tmp/symbols"
    grep -q ' _tf_restart$' "$tmp/symbols"
    strings -a "$tmp/full" > "$tmp/strings"
    grep -Fq 'org.sparkle-project.Sparkle' "$tmp/strings"
    grep -qx 'upgrade' "$tmp/strings"

    cp "$root/tests/session.txt" main.blood
    blood build --release --lto full --target "$target" -o "$tmp/session"
    nm "$tmp/session" > "$tmp/symbols"
    strings -a "$tmp/session" > "$tmp/strings"
    grep -q ' _tf_check$' "$tmp/symbols"
    grep -q ' _tf_resolve$' "$tmp/symbols"
    grep -Fq '/INSTALL_RECEIPT.json' "$tmp/strings"
    if grep -E 'TFDriver| _tf_(install|restart|start|fixture)$' "$tmp/symbols" ||
       grep -E '^upgrade:?$|Sparkle[.]framework|org[.]sparkle-project|Transfusion[.]bundle|Installing update|^/bin/sh$' "$tmp/strings"; then
        echo "Unexpected installer in $target Session consumer" >&2
        exit 1
    fi
    echo "$target release footprint passed"
done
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
