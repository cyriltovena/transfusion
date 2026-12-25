# Transfusion

In-app updates for macOS apps written with [Blood](https://blood-lang.org/).
Your app decides where to show the changelog and when it is safe to restart.

## Install the preview

Tested with Blood 0.0.23. Run this from your Blood package and commit the resulting lock file.

```sh
blood pkg add github:cyriltovena/transfusion@v0.1.0-alpha.1
```

## Read release notes

This first preview parses a GitHub release response and selects the update action.
It has no UI, network access or installer. Use your platform HTTPS client to get
a successful response from GitHub's `/repos/{owner}/{repo}/releases/latest` endpoint.

```blood
let next = transfusion.from_github("1.9.9", response)?
if next is .Some(release) {
    // Render release.version and release.notes in your own UI.
}
```

Both versions accept an optional leading `v`. The function skips drafts, prereleases
and versions that are the same or older. Handle JSON and version errors separately
from a successful check with no update. Treat notes as untrusted text.

## Choose an action

```blood
let decision = transfusion.action(.Homebrew(.Ready), false)
assert decision is .UpgradeFormula
```

Pass the verified installation source and whether the app is busy. Only pass
`.Ready` when the installed formula belongs to this app, is unpinned and offers
the update. Pinned or unavailable formulas and unknown installations only show
release information. A busy app defers installation. A direct app asks Sparkle
to check its own signed update. Recheck state before quitting.

## Next

- Native, asynchronous release checks and installation source detection.
- Signed updates with Sparkle for direct app bundles and scoped upgrades through Homebrew.
- Optional install progress, opt-in automatic updates and safe relaunch.

Keep release notes and presentation in the host app. A GitHub response alone
never authorizes code execution.

## Development

Run `blood test`, `blood check` and `blood lint`. MIT licensed.
