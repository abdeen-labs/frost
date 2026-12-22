# Releasing Frost

Two independent trust layers ship a release. Don't conflate them:

- **Apple notarization** — stapled *into* the `.app`/`.dmg`, satisfies Gatekeeper.
  Done locally in Xcode. Lives in the binary, not on any server.
- **Sparkle appcast** — `appcast.xml`, EdDSA-signed with your private key. Hosted
  at the URL hardcoded in `Info.plist` (`SUFeedURL`). This is what lets installed
  copies verify and fetch updates.

## Where things live

| Artifact | Host |
|---|---|
| `Frost-x.y.z.dmg` (notarized) | GitHub Releases (`github.com/abdeen-labs/frost`) |
| `appcast.xml` (EdDSA-signed) | Object `frost/appcast.xml` in the update host's Cloudflare R2 bucket `releases`, served at `updates.abdeen.industries/frost/appcast.xml` |
| Site and download link | `frost.abdeen.dev` — `frost/` in the private `github.com/abdeen-labs/app-sites` repo. Its Worker reads the appcast every 10 minutes, fills the newest release into the page, and redirects `frost.abdeen.dev/download` to that release's DMG |
| Homebrew cask | `Casks/frost.rb` in `github.com/abdeen-labs/homebrew-tap` (`brew install --cask abdeen-labs/tap/frost`); pins the version and the GitHub DMG's SHA-256 |

The update host answers every `GET /<app>/<file>` with the bucket object
`<app>/<file>` itself. Publishing is one upload of `frost/appcast.xml`; the host
never redeploys per release. The appcast's `<enclosure url>` is the full URL of
the GitHub DMG — the DMG is never uploaded to the bucket. The site picks the
release up from the appcast, so nothing on it changes per release.

2.2.1 and 2.2.2 shipped with `SUFeedURL` pointing at
`abdeen.dev/frost/appcast.xml`, which permanently redirects to the update host,
so they keep receiving updates. Builds up to 2.2 shipped with `SUFeedURL`
pointing at `updates.abdeen.dev/frost/appcast.xml`. That alias is retired, so
anything still on 2.2 or older no longer sees updates and has to be reinstalled
by hand from `frost.abdeen.dev`.

## One-time setup

1. **Developer ID Application** certificate in your login Keychain.
2. **Notarization profile**:
   `xcrun notarytool store-credentials "frost-notary" --apple-id <id> --team-id <team> --password <app-specific-pw>`
3. **Sparkle EdDSA key** in your login Keychain. Confirm it matches the app:
   `generate_keys -p` must print `V8xkC2BQlZG91vsCTw7ACPjL1dbRlBKo+ftb9ymNbdM=`.
   If it prints anything else, **stop** — signing with the wrong key breaks
   updates for every installed copy. (`publish-release.sh` also enforces this match
   automatically before signing, along with `stapler validate` and a
   Gatekeeper `spctl` assessment of the exported app.)
4. **`gh auth login`**, and **cf**, Cloudflare's CLI, signed in to the
   account that holds the `releases` bucket: `brew install cloudflare-cli`,
   then `cf auth login`. The upload runs under that sign-in, so there is no
   key pair to keep. No other checkout is needed; the release script uploads
   the appcast itself.
5. **Appcast route**: `updates.abdeen.industries/frost/appcast.xml` (`SUFeedURL`)
   serves the bucket object `frost/appcast.xml`. The key is the URL path, so
   there is nothing to configure per app. The upload sets
   `Content-Type: application/xml`, and the update host serves it with
   `Cache-Control: no-cache`, so clients revalidate instead of reusing a stale
   appcast.
6. **Site**: `frost.abdeen.dev`, deployed from `frost/` in the private
   `app-sites` repo. It reads the appcast, so it doesn't need redeploying per
   version. It links only to DMGs under `github.com/abdeen-labs/frost/releases/download/`, which is
   where the release script puts them. `abdeen.dev/frost` permanently redirects
   to it.
7. **Push access to the tap** over SSH:
   `git@github.com:abdeen-labs/homebrew-tap.git`.
8. **dmgbuild**, which makes the DMG, at `~/.venvs/tools/bin/dmgbuild`
   (`~/.venvs/tools/bin/python -m pip install dmgbuild`), or set `DMGBUILD`.

## Cutting a release

1. **Update the changelog.** In `CHANGELOG.md`, leave the `## [Unreleased]`
   heading and its comment in place and insert a new `## [x.y.z] - YYYY-MM-DD`
   heading directly below them (e.g. `## [1.0.1] - 2026-07-14`), so this
   release's accumulated entries fall under it. Repoint the `[Unreleased]` link
   at the new tag and add a matching compare-link at the bottom of the file.
   That version section becomes **both** the GitHub release notes and the
   Sparkle update description, so write it for a user. Commit it.
2. **Bump the version** in the Xcode target (both must change; `CURRENT_PROJECT_VERSION`
   must strictly increase — Sparkle compares it):
   - `MARKETING_VERSION` → e.g. `1.0.1` (the display + tag version)
   - `CURRENT_PROJECT_VERSION` → e.g. `2`
3. **Push** `main` so the tag will reference a real remote commit.
4. **Archive → Distribute → Developer ID** in Xcode: sign, notarize, staple,
   export `Frost.app` to `~/Developer/exports`.
5. **Run the release script** (builds the DMG, signs the appcast, creates the
   GitHub release, and uploads the appcast to the update host), signed in to
   cf as in setup step 4:
   ```sh
   scripts/publish-release.sh
   ```
   It checks that cf can reach the bucket before building anything, so a
   missing sign-in never leaves a release half-cut. Add `UPLOAD=0` to build +
   create the release but leave the signed appcast in `dist/appcast.xml` without
   uploading it.

   The script is not resumable: if it fails after `gh release create`, re-run
   only the upload, then confirm the feed serves the new appcast:
   ```sh
   CLOUDFLARE_ACCOUNT_ID=5066c7b87b14cacd85077043db05ef6e \
     cf r2 objects put frost/appcast.xml --bucket-name releases \
     --file dist/appcast.xml --content-type application/xml
   curl -fsSL https://updates.abdeen.industries/frost/appcast.xml | cmp - dist/appcast.xml
   ```
6. **Verify**: open the GitHub release, confirm the `.dmg` downloads and opens
   without a Gatekeeper warning, then confirm an older build sees the update via
   *Check for Updates…* — and that the update dialog now shows the release notes
   from the changelog.

## What `publish-release.sh` does

Tag is `v$MARKETING_VERSION`. It refuses to overwrite an existing release, and
refuses to start until cf can reach the bucket unless `UPLOAD=0`. It builds
the DMG with dmgbuild (the window is `scripts/dmg/settings.py`, behind it the
picture `scripts/dmg/draw-background.swift` draws; run that with `swift` to
redraw it), checks the app inside is still signed, stapled, and taken by
Gatekeeper, and runs `generate_appcast` with the GitHub asset URL as the download
prefix, then `gh release create … <dmg>`, then uploads the appcast to
the bucket as `frost/appcast.xml` (`cf r2 objects put`) and reads
it back through `updates.abdeen.industries`, reporting success only once the
public feed serves exactly that file. Last, it sets `version` and `sha256` in
the tap's `Casks/frost.rb` and pushes the tap; with `UPLOAD=0` the cask is left
alone. It checks that the tap is reachable before building anything. If the
cask step fails, the release and appcast are already out: set the two lines in
the cask by hand. Apple and Sparkle private keys stay in your Keychain the
whole time.

Release notes for **both** the GitHub release and the appcast's `<description>`
come from the matching `CHANGELOG.md` section, extracted by `scripts/changelog.sh`:
`publish-release.sh` passes it to `gh release create --notes-file`, and
writes it next to the DMG as `Frost-<version>.md` so `generate_appcast
--embed-release-notes` renders it into the appcast. If the version has no
changelog section yet, the GitHub release falls back to `--generate-notes` and
the appcast item ships without notes (the script prints a warning for each) — so a
forgotten changelog degrades gracefully instead of blocking the release.
