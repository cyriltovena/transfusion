#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
bash tests/inspection.sh "$tmp"
flags=(-fobjc-arc -Wall -Werror -mmacosx-version-min=15.0)
if [[ -n ${SPARKLE_SDK:-} ]]; then
    clang "${flags[@]}" -F"$SPARKLE_SDK" -fsyntax-only native/driver.m
fi
clang "${flags[@]}" -arch arm64 -arch x86_64 tests/native.m "$tmp/inspect.dylib" -Wl,-rpath,@loader_path -framework AppKit -framework Foundation -framework Security -o "$tmp/test"
for name in pulse bloodclip leech; do
    prefix="$tmp/opt/homebrew"
    if [[ $name == bloodclip ]]; then
        prefix="$tmp/usr/local"
        app=BloodClip
        bundle_id=dev.cyriltovena.bloodshot
    elif [[ $name == pulse ]]; then
        app=Pulse
        bundle_id=dev.cyriltovena.pulse
    fi
    mkdir -p "$prefix"/{bin,opt,var/homebrew/pinned}
    cat > "$prefix/bin/brew" <<'SH'
#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
test "$HOMEBREW_NO_AUTO_UPDATE" = 1
case "$*" in
    "info --json=v2 --formula cyriltovena/tap/"*)
        printf '{"formulae":[{"full_name":"%s","linked_keg":"1.0.0","versions":{"stable":"2.0.0"},"pinned":false,"outdated":true}]}' "$4" ;;
    "upgrade --formula cyriltovena/tap/"*)
        test ! -f fail
        name=${3##*/}
        test ! -L "var/homebrew/pinned/$name"
        ln -sfn "../Cellar/$name/2.0.0" "opt/$name" ;;
    *) exit 2 ;;
esac
SH
    chmod +x "$prefix/bin/brew"
    ln -s "../Cellar/$name/1.0.0" "$prefix/opt/$name"
    for version in 1.0.0 2.0.0; do
        keg="$prefix/Cellar/$name/$version"
        mkdir -p "$keg/bin"
        echo '{"source":{"tap":"cyriltovena/tap"}}' > "$keg/INSTALL_RECEIPT.json"
        if [[ $name == leech ]]; then
            printf '#!/bin/sh\ntouch "%s/relaunched"\n' "$tmp" > "$keg/bin/leech"
            chmod +x "$keg/bin/leech"
        else
            contents="$keg/libexec/$app.app/Contents"
            mkdir -p "$contents/MacOS"
            cp /usr/bin/true "$contents/MacOS/$app"
            cat > "$contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$app</string>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
        fi
    done
done
# Use separate installations so each host can upgrade its own test binary.
for mode in veto approve; do
    cp -R "$tmp/opt/homebrew" "$tmp/$mode"
    printf '#!/bin/sh\necho launched >> "%s/%s.log"\n' "$tmp" "$mode" > "$tmp/$mode/Cellar/leech/2.0.0/bin/leech"
done
"$tmp/test" "$tmp"
echo "Native fixtures passed"

# A cask receipt names the staged path. Homebrew leaves a link there to the installed app.
clang "${flags[@]}" -arch arm64 -arch x86_64 tests/casks.m "$tmp/inspect.dylib" -Wl,-rpath,@loader_path -framework Foundation -o "$tmp/casks"
prefix="$tmp/cask"
mkdir -p "$prefix"/{Apps/Pulse.app/Contents/MacOS,bin,var/homebrew/pinned_casks}
cp /usr/bin/true "$prefix/Apps/Pulse.app/Contents/MacOS/Pulse"
cat > "$prefix/bin/brew" <<'SH'
#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
case "$*" in
    "info --json=v2 --cask cyriltovena/tap/cyriltovena-pulse")
        if [ -f stale ] && ! grep -qs '2.0.0' Library/Taps/cyriltovena/homebrew-tap/version; then
            echo '{"casks":[{"full_token":"cyriltovena/tap/cyriltovena-pulse","installed":"1.0.0","version":"1.0.0","outdated":false,"pinned":false}]}'
            exit 0
        fi
        if [ -f change-pin ]; then
            if [ -f checked ]; then
                echo '{"casks":[{"full_token":"cyriltovena/tap/cyriltovena-pulse","installed":"1.0.0","version":"2.0.0","outdated":true,"pinned":true}]}'
                exit 0
            fi
            touch checked
        fi
        if [ -f untrusted ]; then
            echo "Refusing to load cask cyriltovena-pulse from untrusted tap cyriltovena/tap." >&2
            exit 1
        fi
        if [ -f failed ]; then exit 1; fi
        if [ -f empty ]; then exit 0; fi
        if [ -f malformed ]; then echo '{'; exit 0; fi
        if [ -f incomplete ]; then echo '{"casks":[{}]}'; exit 0; fi
        echo '{"casks":[{"full_token":"cyriltovena/tap/cyriltovena-pulse","installed":"1.0.0","version":"2.0.0","outdated":true,"pinned":false}]}'
        exit 0 ;;
    init) version=1.0.0 ;;
    "upgrade --cask cyriltovena/tap/cyriltovena-pulse") touch upgraded; version=2.0.0 ;;
    *) exit 2 ;;
esac
root=Caskroom/cyriltovena-pulse
mkdir -p "$root/.metadata" "$root/$version/archive"
ln -s "$PWD/Apps/Pulse.app" "$root/$version/archive/Pulse.app"
cat > "$root/.metadata/INSTALL_RECEIPT.json" <<JSON
{"source":{"tap":"cyriltovena/tap","version":"$version"},"uninstall_artifacts":[{"zap":["prefs"]},{"app":["archive/Pulse.app",{"target":"Pulse.app"}]}]}
JSON
cat > Apps/Pulse.app/Contents/Info.plist <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Pulse</string>
<key>CFBundleIdentifier</key><string>dev.cyriltovena.pulse</string>
<key>CFBundleShortVersionString</key><string>$version</string>
</dict></plist>
PLIST
SH
chmod +x "$prefix/bin/brew"
"$prefix/bin/brew" init
cp -R "$prefix/Apps" "$prefix/Copy"
"$tmp/casks" "$prefix" 2>"$tmp/cask-stderr" || { cat "$tmp/cask-stderr" >&2; exit 1; }
if grep -q 'Refusing to load cask' "$tmp/cask-stderr"; then exit 1; fi
echo "Cask fixtures passed"

# Exercise the real asynchronous bridge. Only the executable, prefixes and
# GitHub reply are replaced, in a disposable copy with no production switches.
mkdir "$tmp/host"
cp -R native package.blood package.lock *.blood "$tmp/host/"
cp tests/provider.txt "$tmp/host/main.blood"
(
    cd "$tmp/host"
    python3 - <<'PY'
from pathlib import Path
path = Path("native/updater.m")
s = path.read_text()
a = s.index("- (void)fetch {")
b = s.index("- (void)URLSession:", a)
s = s[:a] + r'''
- (void)fetch {
    int mode = atoi(getenv("TEST_MODE"));
    NSURL *url = [NSURL URLWithString:self.config[@"request"][@"url"]];
    if (mode == 7) url = [NSURL URLWithString:@"https://api.github.com/repos/other/repo/releases/latest"];
    if (!self.retried) self.expires = NSProcessInfo.processInfo.systemUptime + 30;
    BOOL timeout = mode == 8 || (mode == 11 && !self.retried);
    int status = mode == 4 ? 429 : (mode == 10 || ((mode == 9 || mode == 12) && !self.retried)) ? 504 : 200;
    NSHTTPURLResponse *http = timeout ? nil : [[NSHTTPURLResponse alloc] initWithURL:url statusCode:status
        HTTPVersion:@"HTTP/1.1" headerFields:mode == 4 ? @{@"Retry-After":@"300"} : @{}];
    NSString *json = @"{\"tag_name\":\"v2.0.0\",\"draft\":false,\"prerelease\":false,\"body\":null}";
    self.data = [[json dataUsingEncoding:NSUTF8StringEncoding] mutableCopy];
    [self complete:http error:timeout ? [NSError errorWithDomain:NSURLErrorDomain code:-1001 userInfo:nil] : nil];
}
''' + s[b:]
assert s.count('NSString *exe = runningExecutable();') == 1
assert s.count('@[@"/opt/homebrew", @"/usr/local"]') == 1
s = s.replace('NSString *exe = runningExecutable();', '''
        NSString *prefix = canonical(@(getenv("TEST_PREFIX")));
        NSString *suffix = (atoi(getenv("TEST_MODE")) == 5 || atoi(getenv("TEST_MODE")) == 6) ? @"/Cellar/leech/1.0.0/bin/leech" :
            @"/Apps/Pulse.app/Contents/MacOS/Pulse";
        NSString *exe = [prefix stringByAppendingString:suffix];''')
s = s.replace('@[@"/opt/homebrew", @"/usr/local"]', '@[prefix]')
path.write_text(s + '''
void tf_test_step(void) {
    @autoreleasepool {
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    }
}
uint64_t tf_test_mode(void) { return atoi(getenv("TEST_MODE")); }
''')
PY
    # Only the disposable host can use a local Git remote.
    sed -i '' 's/@"https"/@"file"/' native/tap.h
    sed -i '' 's|@"https://github.com/"|@(getenv("TEST_REMOTE"))|' native/homebrew.h
    blood build transfusion.main --release -o "$tmp/host-test"
)
prefix="$tmp/bridge"
mkdir -p "$prefix"/{Apps/Pulse.app/Contents/MacOS,bin}
cp /usr/bin/true "$prefix/Apps/Pulse.app/Contents/MacOS/Pulse"
cp "$tmp/cask/bin/brew" "$prefix/bin/brew"
"$prefix/bin/brew" init
export TEST_PREFIX="$prefix"
for mode in 9 10 11 12; do TEST_MODE=$mode "$tmp/host-test"; done
export TEST_REMOTE="file://$tmp/origin/"
remote="$tmp/origin/cyriltovena/homebrew-tap"
tap="$prefix/Library/Taps/cyriltovena/homebrew-tap"
git init -q -b main "$remote"
for version in 1.0.0 2.0.0; do
    echo "$version" > "$remote/version"
    git -C "$remote" add version
    git -C "$remote" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false commit -qm "$version"
    if [[ $version == 1.0.0 ]]; then git clone -q "${TEST_REMOTE}cyriltovena/homebrew-tap" "$tap"; fi
done
touch "$prefix/stale"
TEST_MODE=13 "$tmp/host-test" # default off
TEST_MODE=16 "$tmp/host-test" # read-only Session even with refresh_tap
git -C "$tap" switch -qc private-branch
TEST_MODE=14 "$tmp/host-test"
git -C "$tap" switch -q main
touch "$tap/untracked"
TEST_MODE=14 "$tmp/host-test" # dirty checkout
rm "$tap/untracked"
git -C "$tap" remote set-url origin "file://$tmp/other"
TEST_MODE=14 "$tmp/host-test"
git -C "$tap" remote set-url origin "${TEST_REMOTE}cyriltovena/homebrew-tap"
test "$(cat "$tap/version")" = 1.0.0
TEST_MODE=15 "$tmp/host-test"
test "$(cat "$tap/version")" = 2.0.0
test ! -e "$prefix/upgraded"
rm "$prefix/stale"
TEST_MODE=7 "$tmp/host-test"
TEST_MODE=8 "$tmp/host-test"
TEST_MODE=4 "$tmp/host-test"
TEST_MODE=0 "$tmp/host-test"
for mode in malformed incomplete untrusted empty failed; do
    touch "$prefix/$mode"
    TEST_MODE=1 "$tmp/host-test"
    rm "$prefix/$mode"
    test ! -f "$prefix/upgraded"
done
touch "$prefix/change-pin"
TEST_MODE=2 "$tmp/host-test"
test ! -f "$prefix/upgraded"
rm "$prefix/change-pin"
TEST_MODE=3 "$tmp/host-test"
test -f "$prefix/upgraded"
# Exercise the real helper only with disposable executables. The second
# host vetoes once and then grants a fresh approval before exit.
TEST_PREFIX="$tmp/veto" TEST_MODE=5 "$tmp/host-test"
TEST_PREFIX="$tmp/approve" TEST_MODE=6 "$tmp/host-test"
for i in {1..50}; do
    if [[ -f $tmp/approve.log && -f $tmp/relaunched ]]; then break; fi
    sleep 0.1
done
test -f "$tmp/relaunched"
test ! -e "$tmp/veto.log"
test "$(cat "$tmp/approve.log")" = launched
echo "Blood provider bridge passed"
