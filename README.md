# Transfusion

A shared updater for [Blood](https://blood-lang.org/) apps. MIT. Preview
`v0.1.0-alpha.2`, tested with Blood 0.0.23. The host owns the changelog,
the automatic update preference and the decision to quit.

## Install or migrate from alpha.1

```sh
blood pkg add github:cyriltovena/transfusion@v0.1.0-alpha.2 --allow-ffi
```

For an existing dependency, change its Git tag and add `allow_ffi: true` on
the Transfusion `Dep`. Run `blood pkg update transfusion`. Commit both the
manifest and the lock. The FFI grant allows native code in this dependency.
No host symbols, callbacks, SDK download or Sparkle link flags are needed.
A workspace that grants FFI indirectly must grant the path to Transfusion.

The pure API still works. `from_github(current, json)?` returns only newer
stable releases. Use `latest(current, json)?` to keep the current changelog.
A `Release` now has `tag` (exact), `version` (normalized), `available` (newer)
and `notes` (untrusted plain text). Update any literal constructors.
`release_url("owner/repo", release.tag)` returns an optional canonical
GitHub HTTPS link. It ignores remote URLs. Never execute release text, load
it as HTML or pass it to a shell.

## App integration

Create one updater per process. Keep it in the host's state. Use
`provide { transfusion.Native }` in the root. Give helpers
`needs { transfusion.Native }`. Use the main thread with an active macOS
event loop. A tight loop that blocks AppKit will also block callbacks.

```blood
let updates = transfusion.Updater.new(transfusion.Config {
    repo: "cyriltovena/pulse", current: "0.1.3",
    formula: "cyriltovena/tap/pulse", bundle_id: "dev.cyriltovena.pulse",
    probe_formula: false
})
let started = updates.check()
```

Use the **running** version and trusted constants. For Leech, use the binary's
formula and omit the bundle ID. For Bloodshot, use its formula and bundle ID.
Omit both fields for GitHub metadata only. Use `probe_formula: false` for
local receipt and pin checks without any brew process. The default is true.
Leave `install_ui` false for no UI. True shows only native install progress.

```blood
// In the host timer, for example every 250 ms while a check runs.
let snapshot = updates.poll(transfusion.Policy { automatic: opted_in, busy: busy })
if snapshot.release is .Some(release) {
    // Use release.notes as plain text in the host layout.
}
```

- `check()` requests a manual check and returns false if one cannot start.
  `cancel()` cancels a pending check and discards late results. It cannot
  interrupt installation. Poll until the status leaves `.Checking`.
- `Policy {}` defaults to manual checks and busy. Pass `automatic: true`
  only after explicit consent. Poll periodically even when idle in this
  mode. The first poll starts a check. Further automatic checks run at most
  once per 24 hours of uptime in this process. Manual checks reset the timer.
  Automatic checks start eligible installs only while idle. Opting out stops
  future automatic work. An install already in progress continues.
- Read `snapshot.status`, `release`, `installation`, `action`, `progress`
  (optional percent per phase) and `http_status` (zero without a response).
  `.Current` means no newer stable release. `.Available` can still be manual
  only. `.Failed(error)` distinguishes configuration, network, rate limit,
  HTTP, malformed response, provider, upgrade, signature, relaunch and
  unsupported errors. `.Cancelled` differs from failure. Retry with `check()`.
- Use `install(busy)` for a manual install after `.UpgradeFormula` or
  `.AskSparkle`. It returns true when work starts. `.ShowRelease` permits
  display only. `.Defer` means wait. Neither grants permission to restart.
- At `.RestartRequired`, save work and check the host veto again. Call
  `restart(busy)` with the **current** veto. True means Homebrew has a
  relaunch helper ready and the host must exit normally now. False means
  **do not exit yourself**. Sparkle sends its own quit event after approval.
  Keep the host's normal termination veto active. Never force quit.
  `.Restarting` means handoff began. Busy vetoes keep the request pending.
  Sparkle can finish a prepared update on a later voluntary quit.

## Provider boundaries

The macOS client uses ephemeral native HTTPS for public GitHub releases.
It refuses redirects, mismatched URLs, non-200 responses, invalid UTF-8
and bodies over 1 MiB. Request and resource timeouts are 15 and 30 seconds.
The stable SemVer comparison ignores build metadata. Neither notes nor
asset URLs enter the installer. Linux and Windows have no native installer
or network client here. They return `.Failed(.Unsupported)` and can use
the pure API. The package still needs its FFI grant.

- **Homebrew** supports standard Intel and Apple Silicon prefixes, selected
  from the resolved process path. The current Cellar version, opt link,
  tap receipt, executable and applicable bundle ID must agree. Supported
  layouts are `bin/<formula>` and `libexec/<Name>.app/Contents/MacOS/<exe>`.
  A pin or missing proof blocks installation. With a matching newer stable
  version in local `brew info --json=v2 --formula`, Transfusion rechecks
  eligibility and runs only `brew upgrade --formula owner/tap/name` using
  the matching absolute brew path. No global refresh, cleanup or direct
  writes. Homebrew controls dependencies. A stale tap stays manual until
  refreshed separately. The helper waits up to 60 seconds for host exit
  and opens the verified new keg target without replaying old arguments.
- **Direct apps** must live directly in /Applications or ~/Applications.
  Transfusion checks the running executable, bundle identity, version,
  code signature, embedded Sparkle 2.11.1 and required signing settings.
  The custom Sparkle driver requires a validated signed feed, HTTPS app
  archive and matching display version. It never renders release notes.
  Use an unsandboxed app with the standard AppKit quit flow.
- **Other installs** remain display only. This includes loose binaries
  outside a verified keg, translocated apps and custom prefixes. The
  updater never replaces a Homebrew path with a Sparkle download.

## Release automation for direct apps

Keep two artifacts. The [tap verifier](https://github.com/cyriltovena/homebrew-tap/blob/074c04381e1e75f65089c5e1c9810d603fe9a21a/scripts/update.py)
accepts regular files and directories only. Keep the existing universal
tarball free of Sparkle. Preserve framework symlinks in a separate direct
ZIP. Do not flatten the framework or relax the tap check.

Run from this checkout in a macOS release job. Use a clean staging directory.
Supply a persistent per-app Sparkle public key. Keep the corresponding
private key in a protected CI secret file outside the build tree. Never
commit it. The tools below do not create or change Keychain identities.

```sh
scripts/sdk.sh sdk
python3 scripts/sparkle.py stage sdk owner/sample build/Sample.app direct --public-key "$PUBLIC_KEY"
# Apply the host's usual nested signing, app signing and notarization here.
python3 scripts/sparkle.py release sdk owner/sample direct/Sample.app out --key "$KEY_FILE"
```

Stage copies the app, adds the framework and its license, and configures
[the signed feed and pre-extraction verification](https://sparkle-project.org/documentation/customization/).
Use increasing numeric CFBundleVersion values and stable X.Y.Z short
versions. Sign embedded code for the host's hardened runtime. Release
verifies the universal executable and framework, app signature and key
match. It signs and verifies the ZIP and the bundle-specific appcast.
Upload both output files unchanged to the same stable GitHub release
`vX.Y.Z` as the tap tarball, before making it latest. The feed URL is
`https://github.com/owner/sample/releases/latest/download/appcast.xml`.
Do not publish test keys or ad hoc fixtures as production updates.

## Verification

```sh
blood check
blood test
blood lint
export SPARKLE_SDK="$PWD/sdk"
tests/native.sh
tests/signed.sh
tests/consumer.sh
```

Use a fresh SDK directory from the step above. The native tests use fake
prefixes, receipts and brew commands. The signing test uses temporary
CryptoKit keys and an ad hoc fixture. Consumer tests fetch the published
tag by default. Set `TF_LIVE=1` for public Leech HTTPS checks in native
and consumer tests. The Intel consumer uses `blood build --lto full --target
x86_64-apple-darwin` to avoid a Blood 0.0.23 LLVM relocation error.
Test a complete direct update with your real distribution signature,
notarization and host veto before enabling automatic installs.
