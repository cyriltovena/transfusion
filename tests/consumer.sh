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
if [ "$#" -eq 0 ]; then set -- "file://$root" --name transfusion --rev "$(git -C "$root" rev-parse HEAD)"; fi
blood pkg add "$@" --allow-ffi --allow-callback tf_inspect
cat package.blood
blood pkg graph
blood check
blood run
if [ "$(uname -s)" != Darwin ]; then exit 0; fi
# Inspect the native source selection without a Linux or Windows linker.
for target in x86_64-unknown-linux-gnu x86_64-pc-windows-msvc; do
    blood build --target "$target" --emit ir -o "$tmp/$target"
    grep -q '^native-src: .*/unsupported[.]c ' "$tmp/$target/MANIFEST.txt"
    if grep -q '^native-src: .*/updater[.]m ' "$tmp/$target/MANIFEST.txt"; then exit 1; fi
done
# Inspect both release architectures. Require positive markers too, so a
# stripped symbol table or an empty consumer cannot pass the absence checks.
for target in macos-arm64 x86_64-apple-darwin; do
    cp "$root/tests/consumer.txt" main.blood
    blood build --release --lto full --target "$target" -o "$tmp/full"
    nm "$tmp/full" > "$tmp/symbols"
    grep -q ' _tf_install$' "$tmp/symbols"
    grep -q ' _tf_finish_quit$' "$tmp/symbols"
    grep -q ' _tf_approve_sparkle$' "$tmp/symbols"
    if grep -E ' _tf_fixture($|[._])' "$tmp/symbols"; then
        echo "Unexpected fixture in $target Updater consumer" >&2
        exit 1
    fi
    strings -a "$tmp/full" > "$tmp/strings"
    grep -Fq 'org.sparkle-project.Sparkle' "$tmp/strings"
    grep -qx '/usr/bin/git' "$tmp/strings"
    grep -qx 'upgrade' "$tmp/strings"

    cp "$root/tests/session.txt" main.blood
    blood build --release --lto full --target "$target" -o "$tmp/session"
    nm "$tmp/session" > "$tmp/symbols"
    strings -a "$tmp/session" > "$tmp/strings"
    grep -q ' _tf_check$' "$tmp/symbols"
    grep -q ' _tf_resolve$' "$tmp/symbols"
    grep -q ' _tf_inspect$' "$tmp/symbols"
    grep -Fq 'INSTALL_RECEIPT.json' "$tmp/strings"
    if grep -E 'TFDriver| _tf_(install|approve_sparkle|finish_quit|start|fixture)$' "$tmp/symbols" ||
       grep -E '^upgrade:?$|^/usr/bin/git$|Sparkle[.]framework|org[.]sparkle-project|Transfusion[.]bundle|Installing update|^/bin/sh$' "$tmp/strings"; then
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
blood build --release --lto full --target x86_64-apple-darwin -o "$tmp/intel-callbacks"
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
if [ -n "${BLOOD_ROOT:-}" ]; then
    # Use a local objc workspace member for its std.Unsafe helpers.
    mkdir pkg
    cp -R "$BLOOD_ROOT/pkg/objc" pkg/
    echo 'Workspace { members: [".", "pkg/objc"] }' > workspace.blood
    cp base.txt package.blood
    sed -i '' '/toolchain:/d; /^Package {/a\
    ffi: Ffi { symbols: ["_Block_copy", "fixture_invoke"], macos: Link { c_sources: ["invoke.m"] } }
' package.blood
    cat > invoke.m <<'OBJC'
#include <stdbool.h>
bool fixture_invoke(bool (^block)(bool)) { return block(false); }
OBJC
    cp "$root/tests/block.txt" main.blood
    blood pkg add ./pkg/objc --allow-ffi
    blood build --release -o "$tmp/block"
    "$tmp/block"
    blood build --release --lto full --target x86_64-apple-darwin -o "$tmp/intel-block"
    echo "Captured Updater block passed"
fi
