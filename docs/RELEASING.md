# Releasing and updates

Lyte's Mac app is released by the script it shares with the author's other
Mac apps, in [shreeve/homebrew-tap](https://github.com/shreeve/homebrew-tap/tree/main/release).
That page has the steps, the one-time setup and the files in a release. The
Linux host is not part of this; it deploys with `Host/Scripts/deploy-host.sh`
([OPERATIONS.md](OPERATIONS.md)).

```bash
cd ~/Data/Code/homebrew-tap
release/release lyte X.Y.Z --notes      # the notes it would publish
release/release lyte X.Y.Z --dry-run    # build and notarize; publish nothing
release/release lyte X.Y.Z              # publish, and update the Homebrew cask
```

First give the version's section in `CHANGELOG.md` its date in place of
`Unreleased` and commit it on `main`. It becomes the GitHub release notes and
what Sparkle shows in the update window. Even `--dry-run` submits the app to
Apple.

## What is Lyte's own

| Piece | Where | Does |
| --- | --- | --- |
| Settings | `release/apps/lyte.sh` in the tap | Names, the lowest macOS, the root helper the installer waits for, and how to build |
| Website | `website/` | The [product page](https://shreeve.github.io/lyte/). The release rebuilds `website/dist` with its version, and a push to `main` that changes it deploys it ([how](../website/README.md)) |
| Installer | `install.sh` | A rendered copy of the shared installer; change the shared one. `Scripts/install.sh` runs it for old links, and `Scripts/Tests/test-install.sh` drives it in the macOS gate |
| Updater | `Client/Sources/Lyte/AppUpdater.swift` | Starts Sparkle only in a bundle whose Info.plist has `SUFeedURL` and `SUPublicEDKey` and is not a diagnostic build; adds **Lyte → Check for Updates…**. Sparkle owns the rest: the update window, install on quit, relaunch |
| Bundle | `Scripts/make-app.sh` | Embeds `Sparkle.framework`, thinned to arm64 and without its XPC services (Lyte is not sandboxed). Development and release apps carry the same feed URL, public key and `SUEnableAutomaticChecks`, which checks once a day without asking first. Diagnostic bundles omit all three. With `LYTE_RELEASE_VERSION` set, the bundle also claims `lyte://` links; no other build does, so a click never starts a development copy |
| Signing | `Scripts/sign-dev.sh` | Development: the Apple Development identity, else the self-signed Lyte Dev, whose app alone carries `disable-library-validation` so it can load Sparkle ([MACOS-SIGNING.md](MACOS-SIGNING.md#hardened-runtime)). Releases: `LYTE_SIGNING_IDENTITY="Developer ID Application: …"`, with a secure timestamp and a team-anchored requirement |
| Key | `Client/Updates/sparkle-public-key.txt` | The public half of the update key; the private half is in the login keychain as `lyte`. Never generate a replacement to resolve a mismatch: installed copies trust the original |

Two signatures, two jobs:

- **Gatekeeper** checks a downloaded app on first launch. Homebrew marks its
  downloads as quarantined, so the app must be signed with a Developer ID
  and notarized; the release staples Apple's ticket into the app and the
  disk image.
  `curl` does not quarantine, so `install.sh` runs the same assessment
  (`spctl --assess`) itself before it installs anything.
- **Sparkle** accepts an update when its code signature is valid and the
  archive's EdDSA signature (the enclosure's `sparkle:edSignature`)
  matches the installed copy's `SUPublicEDKey`.

A Developer ID signature is also what keeps the app's identity stable from
one release to the next: its designated requirement names the team, not a
per-build hash, so the Local Network permission and the helper's approval
carry across updates, and `HelperRegistration` re-registers the embedded
helper when an update replaced it.

Versions: `CFBundleShortVersionString` is the release's `X.Y.Z`, and a
development build's is the newest `vX.Y.Z` tag it descends from;
`CFBundleVersion` stays `make-app.sh`'s increasing build number, which is
what Sparkle orders updates by.

An interactive development build can offer a newer published release.
Installing it replaces that particular bundle. A local build with a higher
build number can report that it is current even when its display version
matches an older tag. The diagnostic bundle still links Sparkle but has
neither `SUFeedURL` nor `SUPublicEDKey`.

Up to 0.7.1, a release carried `Lyte-X.Y.Z.zip` and `Lyte.zip` in place of
`Lyte.dmg`.

## Testing an update before shipping it

1. Dry-run the new version, then write a feed for a local server beside its
   disk image in `.release/X.Y.Z/feed`: Sparkle's
   `generate_appcast --account lyte --download-url-prefix http://127.0.0.1:8765/ <folder>`.
2. Serve the folder: `python3 -m http.server 8765 --bind 127.0.0.1`.
3. Install the current release in a scratch folder, `… | DEST=/tmp/t bash`,
   and quit every other Lyte (one physical copy per bundle identity; see
   [MACOS-SIGNING.md](MACOS-SIGNING.md)).
4. `defaults write dev.shreeve.lyte SUFeedURL http://127.0.0.1:8765/appcast.xml`,
   open the scratch copy, and choose **Check for Updates…**.
5. Clean up: `defaults delete dev.shreeve.lyte SUFeedURL`, stop the server
   and delete the folders.

## If something goes wrong

- **Notarization is refused.** The script prints Apple's log, which names
  each file: usually a piece without the hardened runtime or a secure
  timestamp, or a new executable `make-app.sh` does not sign.
- **A rerun is refused because a release exists.** A killed run may leave a
  draft: `gh release delete vX.Y.Z --repo shreeve/lyte`.
- **Installed copies do not see the release.** It must be the repository's
  latest release, and its `CFBundleVersion` higher than theirs.
- **A bad release is out.** Publish a fixed, higher version; Sparkle only
  moves forward.
