#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
flags=(-fobjc-arc -Wall -Werror -mmacosx-version-min=15.0)
if [[ -n ${SPARKLE_SDK:-} ]]; then
    clang "${flags[@]}" -F"$SPARKLE_SDK" -fsyntax-only native/updater.m
fi
clang "${flags[@]}" -arch arm64 -arch x86_64 tests/native.m -framework AppKit -framework Foundation -framework Security -o "$tmp/test"
for name in pulse bloodshot leech; do
    prefix="$tmp/opt/homebrew"
    if [[ $name == bloodshot ]]; then prefix="$tmp/usr/local"; fi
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
            app=Pulse
            if [[ $name == bloodshot ]]; then app=Bloodshot; fi
            contents="$keg/libexec/$app.app/Contents"
            mkdir -p "$contents/MacOS"
            cp /usr/bin/true "$contents/MacOS/$app"
            cat > "$contents/Info.plist" <<PLIST
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$app</string>
<key>CFBundleIdentifier</key><string>dev.cyriltovena.$name</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
        fi
    done
done
"$tmp/test" "$tmp"
for i in {1..30}; do
    if [[ -f $tmp/relaunched ]]; then echo "Native fixtures passed"; exit 0; fi
    sleep 0.1
done
exit 1
