#!/bin/bash
# Build the read-only callback with just the filesystem bindings. The
# Objective-C harnesses compile the rest of the bridge themselves.
set -euo pipefail
out=$1
mkdir "$out/inspection"
cp *.blood package.lock native/files.m "$out/inspection/"
cd "$out/inspection"
sed -i '' 's|native/updater.m|files.m|' package.blood
for target in macos-arm64 macos-x64; do
    blood build transfusion --target "$target" --release --lto full --emit cdylib -o "$target.dylib"
done
lipo -create macos-arm64.dylib macos-x64.dylib -output "$out/inspect.dylib"
install_name_tool -id @rpath/inspect.dylib "$out/inspect.dylib"
codesign --force --sign - "$out/inspect.dylib"
