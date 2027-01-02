# Transfusion

A shared updater for [Blood](https://blood-lang.org/) apps. MIT. Preview
`v0.1.0-alpha.11`, tested with Blood 0.0.30. The host owns the changelog,
the automatic update preference and the decision to quit.

## Install or upgrade

Build with Blood 0.0.30. On Apple silicon use Apple Clang 17 or newer.
For an existing alpha.9 consumer, update the toolchain and Blood package pins
together. Run `blood pkg update` and review `blood pkg graph`. The callback
grant is unchanged. For an existing alpha.10 consumer, the only new option
is `Config.refresh_tap`. It defaults to false.

```sh
blood pkg add github:cyriltovena/transfusion@v0.1.0-alpha.11 --allow-ffi --allow-callback tf_inspect
```

For an existing dependency, set `tag: "v0.1.0-alpha.11"`, keep `allow_ffi: true`
and add `allow_callbacks: ["tf_inspect"]` to the Transfusion `Dep`.
Run `blood pkg update transfusion`. Commit the manifest and lock.
Blood checks the grant for all targets, including read-only and cross-platform
consumers. Transfusion implements the callback. The host supplies no new code.
Indirect workspace grants must cover the path to Transfusion.

No SDK download or Sparkle link flags are needed to build a consumer.
For a direct app with installation support, also use the matching staging
script and sign the nested plug-in. Read-only and Homebrew builds need
no changes to their app bundles.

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

**Migration from alpha.7 or alpha.8**. Apply the callback grant above.
The public API and copyable handles stay the same. Continue to poll during
both `.Checking` and `.Installing`. The worker evaluates Homebrew replies
and checks eligibility again immediately before an upgrade.

**Migration from alpha.6**. Replace the boolean `restart` branch with a
match on [the restart decision](#restart-and-final-quit). Add
`.Homebrew(.InspectionFailed)` to exhaustive installation matches. Both
`Updater` and `Session` expose optional `Snapshot.retry_after_seconds`.
Pass the current opt-in to every updater poll, including the first poll
after opt-out. Remove any host flag used only to cancel background checks.

Construct one `Updater` on the main thread. Use `provide { transfusion.Native }`
in the root or callback and `needs { transfusion.Native }` in helpers.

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
Use the **running** version and trusted constants. For both the Leech binary
and the Leech app bundle, set `formula: "cyriltovena/tap/leech"` and
`bundle_id: "com.github.cyriltovena.leech"`. Transfusion needs the bundle ID
to identify the app cask and ignores it for the formula's `bin/leech`.

For [BloodClip](https://github.com/cyriltovena/bloodclip), set
`repo: "cyriltovena/bloodclip"`, `formula: "cyriltovena/tap/bloodclip"` and
`bundle_id: "dev.cyriltovena.bloodshot"`. BloodClip kept its original macOS
bundle ID when the app changed names.

Omit `formula` and `bundle_id` for GitHub metadata only. Use `probe_formula: false` for
local receipt and pin checks without any brew process. The default is true.
Set `refresh_tap: true` only if a check may update the matching Homebrew
catalog. This requires `Updater` and `probe_formula: true`. It works on manual
checks and on automatic checks after host consent. `Session` stays read-only.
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
  Automatic checks start eligible installs only while idle. On opt-out,
  poll immediately with `automatic: false`. Transfusion cancels an in-flight
  automatic check, including a queued response or provider probe. It preserves
  manual checks, completed releases and installations in progress. At most one
  background inspection runs at a time. An active `brew info` can finish,
  but its cancelled result cannot authorize an install.
- Read `snapshot.status`, `release`, `installation`, `action`, `progress`
  (optional percent per phase) and `http_status` (zero without a response).
  `.Current` means no newer stable release. `.Available` can still be manual
  only. `.Failed(error)` distinguishes configuration, network, rate limit,
  HTTP, malformed response, provider, upgrade, signature, relaunch and
  unsupported errors. `.Cancelled` differs from failure. Retry with `check()`.
- Use `install(busy)` for a manual install after `.UpgradeFormula` or
  `.AskSparkle`. It returns true when work starts. `.ShowRelease` permits
  display only. `.Defer` means wait. Neither grants permission to restart.

### Restart and final quit

Call `restart(busy)` only for an explicit restart at `.RestartRequired`.
Pass the host's current veto. Never issue a restart from the poll timer.

For example, route the decision to host callbacks.

```blood
match updates.restart(busy) {
    .Homebrew(request) => ask_host_to_quit(request)
    .Sparkle => wait_for_sparkle_quit()
    .Vetoed => keep_open()
    .NotReady => refresh_status()
    .Failed(error) => show_error(error)
}
```

**Homebrew**. The first call leaves the status at `.RestartRequired`.
It starts no helper. Keep the one-word, copyable `QuitRequest` with that
specific quit attempt. Recheck the veto after capture, document and other
host callbacks. Consume the request once and clear the stored value.

- If the host cancels or refuses the quit, call `request.finish(false)`.
  A busy poll or `restart(true)` also invalidates the request. A fresh
  explicit restart is possible. Old copies cannot approve a later request.
- **Call `request.finish(true)` only after all vetoes, at final exit.**
  For AppKit use the matching [`applicationWillTerminate:`](https://developer.apple.com/documentation/AppKit/NSApplicationDelegate/applicationWillTerminate%28_%3A%29) callback. For a
  host-owned loop use its final teardown path. Never approve in the button
  handler, before a cancellable `terminate:`, or on an unrelated quit.
  Transfusion rechecks the target and starts the helper only here.
  A stale request returns false. If the target check fails or the helper
  cannot start, Transfusion sets `.Failed(.Relaunch)`. True means only that
  the helper started. Exit normally and promptly. After exit, the old host
  cannot report a timeout or a [Gatekeeper refusal](#gatekeeper-and-distribution).
  If the host cannot identify a final quit, leave restart manual.
- No timer retries a veto. The [AppKit test](tests/callbacks.txt) passes
  the request between callbacks and exercises veto, retry and stale copies.

**Direct apps**. `.Sparkle` means the driver accepted the handoff.
It does not confirm that macOS launched the replacement.
Keep the normal host termination veto active and pump the event loop.
Blood 0.0.30 returns `NSTerminateCancel` for a live window and queues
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
  failure or 429 for rate limit. Set `retry_after_seconds: 60` for a test
  delay. The default HTTP status is 200.
- Use `.Unknown` (default), `.Homebrew(.Pinned)`, `.Homebrew(.InspectionFailed)`
  or `.Homebrew(.Unavailable)` for display only. Use `.Homebrew(.Ready)` or
  `.Direct` to test installs.
  An automatic install waits while busy. Pass the current consent on every poll.
- Installation starts at 0 percent. The next poll reports 50 percent,
  then `.RestartRequired` at 100 percent. Set `outcome` to `.InstallFailure`,
  `.SignatureFailure` or `.RestartFailure` to test errors. The default is
  `.Success`. A veto leaves the status at `.RestartRequired`.
- A successful `request.finish(true)` or `.Sparkle` sets `.Restarting`.
  The fixture sends no quit event. It never uses
  the network, probes, commands, install UI, Sparkle or a relaunch helper.
  Test the host's final quit decision separately.

## Portable release checks

Use the same Blood request and response rules with your own HTTPS client
on any platform. The macOS `Session` and `Updater` already do this for you.

```blood
let config = transfusion.Config { repo: "owner/repo", current: "1.0.0" }
let .Some(plan) = config.request() else { return }
// Send the GET with your client. On completion, pass the actual response.
let result = config.response(transfusion.Response {
    url: final_url, status: http_status, headers, received_at: unix_seconds,
    network_error
}, body)
```

Send `plan.url` with `plan.headers`. Require certificate validation and
refuse redirects, cookies and credentials. Enforce `idle_timeout_seconds`
and `total_timeout_seconds`. Stop at `max_bytes` while reading the body.
Pass the body as bytes and the headers as a `Map<str, str>`. Use the receipt
time in Unix seconds for absolute retry dates. On transport failure, set
`network_error` to true. Use an empty URL and status zero if no reply arrived.
The result is a read-only `Snapshot`. It cannot authorize an install or restart.

## Provider boundaries

Blood builds the GitHub URL, validates package names and release data,
interprets HTTP headers, compares versions and evaluates Homebrew JSON.
The private `tf_inspect` callback runs the Blood rules for Cellar and Caskroom
paths, receipts, pins, bundle identity, staged links and signed feed settings.
It can read file metadata and inspect bytes. It cannot run commands or quit
the app. Blood owns the session lifecycle, the daily deadline, cancellation, consent,
one-use quit approvals and offline test scenarios. A new owner keeps the
deadline and quit sequence. A stale handle cannot affect a new owner.

The macOS bridge keeps a value copy of the session between callbacks.
It uses a new native object for each check so late callbacks cannot change
a retry. Objective-C handles URLSession, files and processes,
code signatures, AppKit and Sparkle. All provider commands run off the
main thread. Only the main thread reads or writes the session record.

The macOS client uses ephemeral native HTTPS for public GitHub releases.
It refuses redirects, mismatched URLs, non-200 responses, invalid UTF-8
and bodies over 1 MiB. Request and resource timeouts are 15 and 30 seconds.
If time permits, the client waits one second and repeats the same GET once
after HTTP 502, 503 or 504, or a timeout or lost connection before a reply.
Both attempts share the original 30-second budget. Cancellation, rate limits,
Retry-After, invalid replies and TLS failures do not trigger this retry.
The stable SemVer comparison ignores build metadata. Neither notes nor
asset URLs enter the installer. Linux and Windows have no native installer
or network client here. They return `.Failed(.Unsupported)` and can use
the pure API. The package still needs its FFI grant.

On `.Failed(.RateLimit)`, `retry_after_seconds` is a delay measured at
response receipt. It stays constant across polls. Each new check clears it.
Transfusion accepts positive delays up to 24 hours. It reads `Retry-After`
as seconds or an HTTP date in IMF-fixdate format. Without that field, it
uses `X-RateLimit-Reset` in UTC epoch seconds unless the response indicates
remaining quota. Missing, malformed, past or excessive values give `.None`.
No retry is scheduled. See [GitHub rate limits](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)
and [HTTP Retry-After](https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.3).

- **Homebrew inspection**. A failed command, invalid reply, reply over
  2 MiB or mismatched identity returns `.Homebrew(.InspectionFailed)`. Keep the release link.
  Use wording such as “Could not check Homebrew.” The library discards
  stderr and never changes tap trust. A valid probe without a matching
  update, or a skipped probe, returns `.Homebrew(.Unavailable)`. Both
  states permit display only. For a cask, inspect the exact qualified
  token with the matching prefix's `brew info --json=v2 --cask owner/tap/owner-name`.
  Review any trust issue separately. A failed probe alone cannot identify its cause.
- **Homebrew formulae** support standard Intel and Apple Silicon prefixes, selected
  from the resolved process path. The current Cellar version, opt link,
  tap receipt, executable and applicable bundle ID must agree. Supported
  layouts are `bin/<formula>` and `libexec/<Name>.app/Contents/MacOS/<exe>`.
  A pin or missing proof blocks installation. With a matching newer stable
  version in local `brew info --json=v2 --formula`, Transfusion rechecks
  eligibility and runs only `brew upgrade --formula owner/tap/name` using
  the matching absolute brew path. No global refresh, cleanup or direct
  writes. Homebrew controls dependencies. The helper waits up to 60 seconds for host exit
  and attempts to open the verified new keg target without replaying old arguments.
- **Optional tap refresh** applies to formulae and casks. Only a verified,
  unpinned package with an older stable catalog version qualifies. Git fetches
  only the configured tap's main branch from its canonical HTTPS GitHub origin.
  The checkout must be clean, on main, tracking origin/main and able to fast-forward.
  No reset, stash, trust change or hook runs. Other configurations stay manual.
  Transfusion repeats the receipt, pin and `brew info` checks. A failed refresh
  never authorizes an install. Cancellation discards the result. A Git operation
  already in progress may finish. Older apps may need `brew update` once.
- **Homebrew casks** use the same host configuration and Homebrew state.
  Set `formula: "owner/tap/name"` and the app's `bundle_id`. The library
  checks for the corresponding `owner/tap/owner-name` cask in the standard
  Intel and Apple silicon prefixes. Its receipt, staged link, running app,
  identifier and version must agree. Transfusion checks the pin,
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

## Gatekeeper and distribution

A Homebrew receipt identifies the install. A valid code signature or signed
Sparkle feed does not guarantee that macOS will launch the update.
[Gatekeeper](https://support.apple.com/guide/security/gatekeeper-and-runtime-protection-sec5599b66df/web)
checks developer identity, notarization and integrity. For public macOS
distribution outside the App Store, sign with Developer ID and notarize
the release. An ad hoc build can pass `codesign --verify` and still fail
before the updater runs.

[Homebrew quarantines cask downloads](https://docs.brew.sh/Supply-Chain-Security).
If a formula and a cask share an archive, the formula can reuse a quarantined
download. Pulse reproduced this with identical archive hashes. A formula-only
test with an empty cache missed the failure.

Test the published downloads in disposable prefixes and app directories
with default macOS protections. Test the cask and formula separately with
fresh caches, then install the cask before the formula with a shared cache.
Check the first launch and the version that actually starts after an update.
If macOS blocks launch, record the alert and distribution path. Correct the
release artifact. Do not remove quarantine, bypass Gatekeeper or change trust.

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
blood pkg fetch --frozen
blood pkg graph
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
Consumer tests fetch the current local Git commit by default.
Commit changes first or pass a specific Git source and revision. They use `nm` and `strings` on both release architectures
to check the read-only and installer builds. Set `TF_LIVE=1` for public
Leech HTTPS checks in native and consumer tests. The Intel consumer uses `blood build --lto full --target
x86_64-apple-darwin`.
Set `BLOOD_ROOT` to an absolute Blood v0.0.30 source checkout for two
additional tests. The consumer uses its local `pkg/objc` workspace member
for a captured one-shot block. The signing test sends a simulated Sparkle
quit request to the actual Blood window delegate in a disposable app.
It checks the queued quit event and skips real termination.
Test a complete direct update with your real distribution signature,
notarization and host veto before enabling automatic installs.
