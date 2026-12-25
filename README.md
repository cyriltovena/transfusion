# Transfusion

A shared updater for [Blood](https://blood-lang.org/) apps. MIT. Preview
`v0.1.0-alpha.6`, tested with Blood 0.0.23. The host owns the changelog,
the automatic update preference and the decision to quit.

## Install or upgrade

```sh
blood pkg add github:cyriltovena/transfusion@v0.1.0-alpha.6 --allow-ffi
```

For an existing dependency, change its Git tag and add `allow_ffi: true` on
the Transfusion `Dep`. Run `blood pkg update transfusion`. Commit both the
manifest and the lock. The FFI grant allows native code in this dependency.
Building a consumer needs no host symbols, callbacks, SDK download or
Sparkle link flags. If you distribute a direct app with installation
support, also use this tag's staging script and sign the new nested
plug-in. Read-only and Homebrew builds need no packaging changes.
A workspace that grants FFI indirectly must grant the path to Transfusion.

The pure API still works. `from_github(current, json)?` returns only newer
stable releases. Use `latest(current, json)?` to keep the current changelog.
A `Release` now has `tag` (exact), `version` (normalized), `available` (newer)
and `notes` (untrusted plain text). Update any literal constructors.
`release_url("owner/repo", release.tag)` returns an optional canonical
GitHub HTTPS link. It ignores remote URLs. Never execute release text, load
it as HTML or pass it to a shell.

## AppKit callbacks

Use `Session` for manual, read-only checks across independent callbacks.
It is an opaque `@repr(C) @derive(Copy)` value with one 64-bit field. The
library retains the configuration and release. Keep only the session in
the native instance variable. No nested run loop, host URL session or
private bridge symbols are necessary. Use the same storage pattern with
`Updater` for installs and automatic checks.

A release build that uses only `Session` keeps the GitHub client and
source checks. It drops the upgrade, install UI and relaunch code.
`.Direct` in a read-only snapshot reports a signed app with matching
identity, location, version and feed policy. Only `Updater` checks the
embedded installer and offers installation. Never infer install
permission from the source alone.

In a main-thread callback, use a valid aligned slot for a `Session`.
The host owns the slot. Write it only when the check starts.

```blood
// Inside the host's check callback, which returns bool.
provide { std.Unsafe, transfusion.Native } {
    let config = transfusion.Config {
        repo: "cyriltovena/pulse", current: "0.1.3",
        formula: "cyriltovena/tap/pulse", bundle_id: "dev.cyriltovena.pulse",
        probe_formula: false
    }
    let .Some(session) = transfusion.Session.check(config) else { return false }
    let slot = std.ffi.MutPtr.from_raw<transfusion.Session>(raw)
    slot.write(session)
    true
}
```

In a later timer callback, read the initialized slot under the same grants.

```blood
let slot = std.ffi.MutPtr.from_raw<transfusion.Session>(raw)
let session = slot.read()
let snapshot = session.poll()
```

Poll while the status is `.Checking`. Use `session.cancel()` when the user
leaves. Copies refer to the same check. A new check invalidates the old
handle. A stale copy polls as `.Cancelled` and cannot cancel the new check.
Capture the session value for delayed work. Reading a reused slot instead
would select its new session. Do not retain a pointer to a local variable.

Use one check at a time per process across both APIs. A start returns
`.None` if busy, off the main thread or outside macOS. A session always
returns `.ShowRelease`. It never installs or restarts. Set `probe_formula: false` to avoid brew commands. The [callback consumer](tests/callbacks.txt)
and [AppKit harness](tests/callbacks.m) exercise this path.

For deterministic macOS tests, substitute
`transfusion.Session.fixture(config, 200, json)` for the start call.
Poll and cancel as usual. Fixtures use the same release parser and the
same session slot. They skip the network and provider probes. Use status
0 for a network failure, 429 for rate limiting, 404 for an HTTP error or
200 with malformed JSON for a response error.

## App integration with installation support

**Migration from alpha.4**. Construct one `Updater` on the main thread.
`Updater.new` now needs `transfusion.Native`. Use `provide { transfusion.Native }`
in the root or callback and `needs { transfusion.Native }` in helpers.
Read-only `Session` callers need no changes.

`Updater` is an opaque one-word `@repr(C) @derive(Copy)` value. Keep it in
a Blood state record, an aligned AppKit ivar or a main-thread block.
Transfusion owns the configuration, release and consent for the current
check. All copies address the same operation, including after a retry.
Discard obsolete timers and prompts before a new check. Use one process
owner and one poll timer. Do not mix `Session` and `Updater` in that process.
A new owner replaces an idle or completed owner. Old handles then report
`.Cancelled`. Construction during active work produces an inert handle
that reports `.Failed(.Configuration)`. Keep the main event loop responsive.

```blood
let updates = transfusion.Updater.new(transfusion.Config {
    repo: "cyriltovena/pulse", current: "0.1.3",
    formula: "cyriltovena/tap/pulse", bundle_id: "dev.cyriltovena.pulse",
    probe_formula: false
})
let started = updates.check()
```

For an AppKit host, store the handle once with `slot.write(updates)`.
Use `provide { std.Unsafe, transfusion.Native }` for the host's pointer access.
Read the handle in each callback. No write-back is necessary.

```blood
let slot = std.ffi.MutPtr.from_raw<transfusion.Updater>(raw)
let updates = slot.read()
let snapshot = updates.poll(transfusion.Policy { automatic: opted_in, busy: busy })
```

See the [callback test](tests/callbacks.txt) and [block test](tests/block.txt).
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

### Blood UI quit event

For direct apps, `restart(false)` returns false even when Sparkle accepts
the handoff. Check for `.Restarting` and continue to pump the host loop.
Blood 0.0.23 returns `NSTerminateCancel` for a live window and queues
`EV_QUIT(UI_QUIT_APP)`. Check the veto again on that event. If safe,
perform normal loop teardown and exit. If busy, keep the app open.
Transfusion never retries the quit request. Once safe, the host can quit
voluntarily. Do not call `restart` again or start a second installer.

### Offline install tests

Use a disposable test host. **Record the restart result without exiting.**
Replace only the constructor in a test build. Keep the fixture out of
production entry points. No environment variable or release field enables it.

```blood
let updates = transfusion.Updater.fixture(config, transfusion.Fixture {
    body: r#"{"tag_name":"v2.0.0","body":"Plain text","draft":false,"prerelease":false}"#,
    installation: .Homebrew(.Ready)
})
```

- Use a lower current version. Call `check()` and poll once for `.Available`.
  Or start with `poll(Policy { automatic: true })` for `.Checking`. The next
  poll delivers the response. The fixture clock never advances to another day.
  Manual retries reuse the same input. Set `http_status` to 0 for network
  failure or 429 for rate limit. The default is 200.
- Use `.Unknown` (default), `.Homebrew(.Pinned)` or `.Homebrew(.Unavailable)`
  for display only. Use `.Homebrew(.Ready)` or `.Direct` to test installs.
  An automatic install waits while busy. Pass the current consent on every poll.
- Installation starts at 0 percent. The next poll reports 50 percent,
  then `.RestartRequired` at 100 percent. Set `outcome` to `.InstallFailure`,
  `.SignatureFailure` or `.RestartFailure` to test errors. The default is
  `.Success`. A busy veto leaves the restart pending.
- Successful handoff sets `.Restarting` and returns true for Homebrew or
  false for direct apps. The fixture sends no quit event. It never uses
  the network, probes, commands, install UI, Sparkle or a relaunch helper.
  Test the host's final quit decision separately.

## Provider boundaries

The macOS client uses ephemeral native HTTPS for public GitHub releases.
It refuses redirects, mismatched URLs, non-200 responses, invalid UTF-8
and bodies over 1 MiB. Request and resource timeouts are 15 and 30 seconds.
The stable SemVer comparison ignores build metadata. Neither notes nor
asset URLs enter the installer. Linux and Windows have no native installer
or network client here. They return `.Failed(.Unsupported)` and can use
the pure API. The package still needs its FFI grant.

- **Homebrew formulae** support standard Intel and Apple Silicon prefixes, selected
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
- **Homebrew casks** use the same host configuration and Homebrew state.
  Set `formula: "owner/tap/name"` and the app's `bundle_id`. The library
  checks for the corresponding `owner/tap/owner-name` cask in the standard
  Intel and Apple silicon prefixes. Its receipt, staged link, running app,
  identifier and version must agree. The native installer checks the pin,
  installed version, available version and full token before invoking
  `brew upgrade --cask owner/tap/owner-name`. It rechecks the replacement
  at the same path before restart. A manual copy does not match the link.
- **Direct apps** must live directly in /Applications or ~/Applications.
  Transfusion checks the running executable, bundle identity, version,
  code signature and required signing settings. Installation also requires
  embedded Sparkle 2.11.1 and the Transfusion plug-in. A missing plug-in
  leaves the app in display-only mode.
  The custom Sparkle driver requires a validated signed feed, HTTPS app
  archive and matching display version. It never renders release notes.
  Use an unsandboxed app with the standard AppKit quit flow.
- **Other installs** remain display only. This includes loose binaries
  outside a verified keg, translocated apps and custom prefixes. The
  updater never replaces a Homebrew path with a Sparkle download.

## Release automation for direct apps

Keep two artifacts. The [tap verifier](https://github.com/cyriltovena/homebrew-tap/blob/074c04381e1e75f65089c5e1c9810d603fe9a21a/scripts/update.py)
accepts regular files and directories only. Keep the existing universal
tarball free of Sparkle and the driver plug-in. Preserve framework symlinks
in a separate direct ZIP. Do not flatten the framework or relax the tap check.

Run from this checkout in a macOS release job. Use a clean staging directory.
Supply a persistent per-app Sparkle public key. Keep the corresponding
private key in a protected CI secret file outside the build tree. Never
commit it. The tools below do not create or change Keychain identities.

```sh
export SPARKLE_SDK="$(mktemp -d)/sdk"
scripts/sdk.sh "$SPARKLE_SDK"
python3 scripts/sparkle.py stage "$SPARKLE_SDK" owner/sample build/Sample.app direct --public-key "$PUBLIC_KEY"
# Apply the host's usual nested signing, app signing and notarization here.
python3 scripts/sparkle.py release "$SPARKLE_SDK" owner/sample direct/Sample.app out --key "$KEY_FILE"
```

Stage copies the app, adds the framework and its license, and configures
[the signed feed and pre-extraction verification](https://sparkle-project.org/documentation/customization/).
It compiles the universal `Contents/PlugIns/Transfusion.bundle` against
the SDK using Xcode command line tools. The driver receives an ad hoc
signature for staging. Sign it with the host's distribution identity
alongside the framework before signing the outer app. Do not copy this
plug-in into a release-only build. Use increasing numeric CFBundleVersion
values and stable X.Y.Z short versions. Release verifies both architectures
in the executable, driver and framework. It checks the app signature and
key match, then signs and verifies the ZIP and the bundle-specific appcast.
Upload both output files unchanged to the same stable GitHub release
`vX.Y.Z` as the tap tarball, before making it latest. The feed URL is
`https://github.com/owner/sample/releases/latest/download/appcast.xml`.
Do not publish test keys or ad hoc fixtures as production updates.

## Verification

```sh
blood check
blood test
blood lint
tests/native.sh
tests/signed.sh
tests/consumer.sh
```

Keep the SDK outside the Blood package and use the export above.
The native tests use fake prefixes, receipts and brew commands.
The signing test uses temporary CryptoKit keys and an ad hoc fixture.
Consumer tests fetch the published
tag by default. They use `nm` and `strings` on both release architectures
to check the read-only and installer builds. Set `TF_LIVE=1` for public
Leech HTTPS checks in native and consumer tests. The Intel consumer uses `blood build --lto full --target
x86_64-apple-darwin` to avoid a Blood 0.0.23 LLVM relocation error.
Set `BLOOD_ROOT` to an absolute Blood v0.0.23 source checkout for two
additional tests. The consumer uses its local `pkg/objc` workspace member
for a captured one-shot block. The signing test sends a simulated Sparkle
quit request to the actual Blood window delegate in a disposable app.
It checks the queued quit event and skips real termination.
Test a complete direct update with your real distribution signature,
notarization and host veto before enabling automatic installs.
