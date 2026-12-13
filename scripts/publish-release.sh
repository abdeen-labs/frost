#!/usr/bin/env bash
#
# publish-release.sh — cut a Frost release end-to-end from an already-notarized
# app.
#
# Run this LOCALLY after you have archived, Developer ID-signed, NOTARIZED, and
# STAPLED Frost.app in Xcode and exported it to ~/Developer/exports, where this
# script takes it from. It does the repeatable parts:
#
#   1. Build the DMG and EdDSA-sign the Sparkle appcast (private key read from
#      your login Keychain — it never leaves this machine).
#   2. Create the GitHub Release for tag v<version> and upload the DMG.
#   3. Publish the signed appcast by uploading it to the update host's bucket,
#      then read it back through the public feed URL.
#   4. Set the Homebrew cask (Casks/frost.rb in abdeen-labs/homebrew-tap) to
#      this version and the DMG's SHA-256, and push the tap.
#
# Hosting model: the DMG lives on GitHub Releases (the appcast's <enclosure url>
# points back at that asset). The appcast is the object frost/appcast.xml in the
# update host's R2 bucket, releases, which the host serves as the SUFeedURL,
# https://updates.abdeen.industries/frost/appcast.xml, so publishing is a single
# upload and nothing redeploys per release. Builds 2.2.1–2.2.2 poll
# abdeen.dev/frost/appcast.xml, which permanently redirects here; builds up to
# 2.2 polled the retired updates.abdeen.dev alias and no longer see updates
# (see RELEASING.md). The site, frost.abdeen.dev, reads the appcast and links
# the newest DMG itself, so it is not touched here.
#
# Usage:
#   scripts/publish-release.sh                 # build, release, upload
#   UPLOAD=0 scripts/publish-release.sh        # build + release, leave appcast in dist/
#
# Environment:
#   TAP_REMOTE                  The Homebrew tap holding Casks/frost.rb
#                               (default: git@github.com:abdeen-labs/homebrew-tap.git).
#                               Pushed to only when the appcast is uploaded.
#   SPARKLE_BIN                 Dir containing generate_appcast (auto-discovered
#                               otherwise).
#   DMGBUILD                    dmgbuild, which makes the DMG
#                               (default: ~/.venvs/tools/bin/dmgbuild).
#
# Prereqs: gh (authenticated); cf (brew install cloudflare-cli), signed in with
# `cf auth login` to the account that holds the bucket, unless UPLOAD=0;
# Sparkle's tools (found in Xcode's DerivedData); and dmgbuild.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_SLUG="${REPO_SLUG:-abdeen-labs/frost}"
EXPORTS_DIR="$HOME/Developer/exports"
APP_PATH="$EXPORTS_DIR/Frost.app"
TAP_REMOTE="${TAP_REMOTE:-git@github.com:abdeen-labs/homebrew-tap.git}"
DMGBUILD="${DMGBUILD:-$HOME/.venvs/tools/bin/dmgbuild}"
DIST_DIR="$REPO_ROOT/dist"
# The update host's bucket. An object's key is its path on the host.
BUCKET="releases"
# cf, Cloudflare's CLI, from Homebrew (brew install cloudflare-cli), pointed
# at the Cloudflare account that holds the bucket. --quiet drops the banner it
# prints on a terminal; errors still print.
CLOUDFLARE_ACCOUNT="5066c7b87b14cacd85077043db05ef6e"
cf() { CLOUDFLARE_ACCOUNT_ID="$CLOUDFLARE_ACCOUNT" command cf --quiet "$@"; }

if [ ! -d "$APP_PATH" ]; then
  echo "error: no Frost.app in $EXPORTS_DIR. Export a Developer ID-signed," >&2
  echo "notarized, stapled app there from Xcode first." >&2
  exit 1
fi
if [ ! -x "$DMGBUILD" ]; then
  echo "error: no dmgbuild at $DMGBUILD, which makes the DMG. Install it with" >&2
  echo "~/.venvs/tools/bin/python -m pip install dmgbuild, or set DMGBUILD." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

# --- Version + tag ----------------------------------------------------------
PLIST="$APP_PATH/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST")"
BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
TAG="v$VERSION"
DMG="$DIST_DIR/Frost-$VERSION.dmg"
APPCAST="$DIST_DIR/appcast.xml"

echo "Releasing Frost $VERSION (tag $TAG) to $REPO_SLUG"

# Refuse to overwrite an existing release — bump the version instead.
if gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then
  echo "error: release $TAG already exists. Bump MARKETING_VERSION /" >&2
  echo "CURRENT_PROJECT_VERSION, re-export, and retry." >&2
  exit 1
fi

# --- Provenance: the tag must name the source that is inside the DMG --------
# `gh release create` creates the tag server-side from the default branch's
# current HEAD. Nothing else here ties that commit to the .app being shipped,
# so a release cut after archiving-then-committing would tag source that is not
# the source in the DMG — and the CHANGELOG compare-links would describe a diff
# the release does not contain. Assert the three things that make the tag
# meaningful, then pin it explicitly with --target.
if ! git -C "$REPO_ROOT" diff --quiet || ! git -C "$REPO_ROOT" diff --cached --quiet; then
  echo "error: the working tree has uncommitted changes. Commit or stash them" >&2
  echo "so the tag names exactly the source that was archived." >&2
  exit 1
fi

HEAD_SHA="$(git -C "$REPO_ROOT" rev-parse HEAD)"
if ! git -C "$REPO_ROOT" fetch --quiet origin 2>/dev/null; then
  echo "warning: could not fetch origin; the pushed-state check may be stale." >&2
fi
if [ "$HEAD_SHA" != "$(git -C "$REPO_ROOT" rev-parse origin/main)" ]; then
  echo "error: HEAD is not origin/main. Push (or check out) the reviewed commit" >&2
  echo "before cutting the release." >&2
  exit 1
fi

# Read the shipping app target's Release value: FrostTests carries its own
# MARKETING_VERSION (1.0), so a project-wide search reads the wrong one. Xcode's
# xcodeproj tool prints the value as stored in the project file:
#     Release: '2.2.3'
PROJECT_VERSION="$(xcrun xcodeproj setting get MARKETING_VERSION \
  --project "$REPO_ROOT/Frost.xcodeproj" --target Frost --config Release 2>/dev/null \
  | sed -n "s/^  Release: '\\(.*\\)'\$/\\1/p" || true)"
if [ -z "$PROJECT_VERSION" ]; then
  echo "error: could not read the Frost target's Release MARKETING_VERSION" >&2
  echo "from Frost.xcodeproj." >&2
  exit 1
fi
if [ "$PROJECT_VERSION" != "$VERSION" ]; then
  echo "error: the exported app is $VERSION but Frost.xcodeproj says" >&2
  echo "MARKETING_VERSION = $PROJECT_VERSION. Re-export from the committed source." >&2
  exit 1
fi

# --- Upload access ----------------------------------------------------------
# Checked before anything is built or released: a sign-in found missing only at
# step 3 would leave a published GitHub release whose appcast never went out, so
# no installed copy would ever be offered it. cf uploads under your Cloudflare
# login; there is no key pair to keep.
if [ "${UPLOAD:-1}" = "1" ]; then
  if ! type -P cf >/dev/null; then
    echo "error: the upload needs cf (brew install cloudflare-cli). Run with" >&2
    echo "UPLOAD=0 to build and release without uploading the appcast." >&2
    exit 1
  fi
  if ! cf r2 buckets get "$BUCKET" >/dev/null; then
    echo "error: cf can't reach the $BUCKET bucket (its error is above)." >&2
    echo "Sign in with cf auth login (see RELEASING.md), or run with UPLOAD=0" >&2
    echo "to build and release without uploading the appcast." >&2
    exit 1
  fi
  # The cask is pushed last; an unreachable tap found only then would leave the
  # release out but Homebrew installing the previous version.
  if ! git ls-remote --exit-code "$TAP_REMOTE" HEAD >/dev/null; then
    echo "error: can't reach the Homebrew tap at $TAP_REMOTE, which the release" >&2
    echo "pushes the cask to. Check SSH access to it, or set TAP_REMOTE." >&2
    exit 1
  fi
fi

# --- Verify the app is notarized + stapled ----------------------------------
# The contract is an already-signed, notarized, stapled app. A mis-exported
# build would otherwise ship and hit Gatekeeper on every user's machine.
echo "Validating notarization/stapling of $APP_PATH..."
if ! xcrun stapler validate "$APP_PATH"; then
  echo "error: $APP_PATH has no valid notarization staple." >&2
  echo "Notarize + staple in Xcode first (Distribute -> Developer ID)." >&2
  exit 1
fi
if ! spctl --assess --type exec -v "$APP_PATH"; then
  echo "error: Gatekeeper assessment failed for $APP_PATH." >&2
  exit 1
fi

# --- Locate Sparkle's generate_appcast -------------------------------------
# The path under DerivedData contains a per-project hash, so discover it rather
# than hardcoding. Search is scoped to this user's DerivedData only.
find_sparkle_bin() {
  if [ -n "${SPARKLE_BIN:-}" ] && [ -x "$SPARKLE_BIN/generate_appcast" ]; then
    echo "$SPARKLE_BIN"
    return 0
  fi
  local derived="$HOME/Library/Developer/Xcode/DerivedData"
  local hit
  # Multiple Frost-* DerivedData dirs can hold different Sparkle versions;
  # prefer the most recently built one instead of whichever find lists first.
  # -path is case-sensitive; the bracket covers dirs from before the project
  # was renamed from frost to Frost.
  hit="$(/usr/bin/find "$derived" -type f \
        -path "$derived/[Ff]rost-*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_appcast" 2>/dev/null \
        -print0 | xargs -0 ls -t 2>/dev/null | head -n 1)"
  if [ -n "$hit" ]; then
    dirname "$hit"
    return 0
  fi
  return 1
}

SPARKLE_BIN="$(find_sparkle_bin || true)"
if [ -z "${SPARKLE_BIN:-}" ] || [ ! -x "$SPARKLE_BIN/generate_appcast" ]; then
  echo "error: could not find Sparkle's generate_appcast." >&2
  echo "Set SPARKLE_BIN to the dir containing it, e.g.:" >&2
  echo "  export SPARKLE_BIN=~/Library/Developer/Xcode/DerivedData/Frost-*/SourcePackages/artifacts/sparkle/Sparkle/bin" >&2
  exit 1
fi
echo "Using Sparkle tools: $SPARKLE_BIN"

# --- Verify the Keychain signing key matches the app's public key -----------
# generate_appcast signs with whatever EdDSA key the login Keychain holds. If
# that key was ever regenerated, it would sign happily — and every existing
# install would silently fail to verify updates against the SUPublicEDKey it
# shipped with. Fail before signing anything.
if [ -x "$SPARKLE_BIN/generate_keys" ]; then
  KEYCHAIN_PUBLIC_KEY="$("$SPARKLE_BIN/generate_keys" -p)"
  APP_PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$PLIST")"
  if [ "$KEYCHAIN_PUBLIC_KEY" != "$APP_PUBLIC_KEY" ]; then
    echo "error: the Keychain's Sparkle public key does not match the app's" >&2
    echo "SUPublicEDKey:" >&2
    echo "  Keychain: $KEYCHAIN_PUBLIC_KEY" >&2
    echo "  App:      $APP_PUBLIC_KEY" >&2
    echo "Signing with this key would break updates for every existing install." >&2
    echo "Restore the original private key before publishing (see RELEASING.md)." >&2
    exit 1
  fi
  echo "Sparkle signing key matches the app's SUPublicEDKey."
else
  echo "warning: generate_keys not found next to generate_appcast;" >&2
  echo "skipping the signing-key match check." >&2
fi

# --- 1. DMG + signed appcast pointing at the GitHub asset -------------------
echo "Packaging Frost $VERSION (build $BUILD_VERSION)"
mkdir -p "$DIST_DIR"
APPCAST_INPUT="$WORK_DIR/appcast-input"
MOUNT="$WORK_DIR/mount"
mkdir "$APPCAST_INPUT" "$MOUNT"

# The app and a link to Applications, in the window scripts/dmg lays out
# (settings.py, with the background from draw-background.swift).
rm -f "$DMG"
if ! "$DMGBUILD" -s "$REPO_ROOT/scripts/dmg/settings.py" -D app="$APP_PATH" \
  -D background="$REPO_ROOT/scripts/dmg/background.png" Frost "$DMG"; then
  rm -f "$DMG"
  echo "error: dmgbuild couldn't make the DMG." >&2
  exit 1
fi
# People run the copy in the DMG: it must still be signed, stapled, and taken
# by Gatekeeper.
hdiutil attach -quiet -readonly -nobrowse -mountpoint "$MOUNT" "$DMG"
DMG_OK=1
codesign --verify --deep --strict "$MOUNT/Frost.app" 2>/dev/null &&
  xcrun stapler validate -q "$MOUNT/Frost.app" &&
  spctl --assess --type exec "$MOUNT/Frost.app" 2>/dev/null || DMG_OK=0
hdiutil detach -quiet "$MOUNT"
if [ "$DMG_OK" != "1" ]; then
  rm -f "$DMG"
  echo "error: the app in the new DMG isn't signed, stapled, and accepted by" >&2
  echo "Gatekeeper like the exported Frost.app." >&2
  exit 1
fi
echo "Built DMG: $DMG"

# generate_appcast signs every archive it sees, so feed it a clean staging dir
# containing only this release's DMG. That keeps stray/aborted files in dist/
# out of the public appcast.
cp -p "$DMG" "$APPCAST_INPUT/"

# Drop any existing item for THIS marketing version before regenerating.
#
# generate_appcast deliberately merges into the -o file and keeps items whose
# archives are absent — that is what preserves the release history other
# versions need, so we must not regenerate from scratch. But it keys items on
# CFBundleVersion, while the DMG filename (and therefore the enclosure URL)
# is keyed on CFBundleShortVersionString. Re-exporting the same marketing
# version with a bumped build — a re-notarization, a fixed export — therefore
# appends a SECOND item pointing at the SAME enclosure URL with a different
# length and edSignature. Only one can match the uploaded asset; the other can
# never verify, and it still consumes one of the --maximum-versions slots,
# silently pushing a genuinely older release out of the feed.
#
# Pruning by shortVersionString makes re-publishing a version idempotent:
# generate_appcast re-adds it below from the DMG we just signed, with the
# correct length and signature. History for every OTHER version is untouched.
if [ -f "$APPCAST" ]; then
  PRUNED="$WORK_DIR/appcast-pruned.xml"
  if awk -v ver="$VERSION" '
      /<item>/ { buf = $0 "\n"; in_item = 1; drop = 0; next }
      in_item {
        buf = buf $0 "\n"
        if (index($0, "<sparkle:shortVersionString>" ver "</sparkle:shortVersionString>")) drop = 1
        if (index($0, "</item>")) {
          if (!drop) printf "%s", buf; else dropped++
          in_item = 0; buf = ""
        }
        next
      }
      { print }
      END { if (dropped) print "pruned " dropped " stale item(s)" > "/dev/stderr" }
    ' "$APPCAST" >"$PRUNED"; then
    if ! cmp -s "$APPCAST" "$PRUNED"; then
      echo "Replacing the existing appcast item(s) for $VERSION."
      # generate_appcast reads and rewrites the -o path, so prune in place there.
      cp "$PRUNED" "$APPCAST"
    fi
  else
    echo "warning: could not prune $APPCAST; leaving it as-is." >&2
  fi
fi

# Attach this version's CHANGELOG.md section as release notes. generate_appcast
# picks up a notes file whose name matches the archive (minus extension), so
# name it to match the DMG; --embed-release-notes renders the Markdown inline
# into the item's <description>. The GitHub release below uses the same text —
# one source, so the update dialog and GitHub agree.
NOTES_MD="$APPCAST_INPUT/Frost-$VERSION.md"
if "$REPO_ROOT/scripts/changelog.sh" "$VERSION" >"$NOTES_MD" 2>/dev/null; then
  echo "Attached release notes for $VERSION from CHANGELOG.md."
else
  rm -f "$NOTES_MD"
  echo "warning: no CHANGELOG.md section for $VERSION;" >&2
  echo "the appcast item will ship without release notes." >&2
fi

# The appcast's <enclosure url> points at the GitHub Releases asset for the
# tag created below: only the appcast is served from the update host.
"$SPARKLE_BIN/generate_appcast" \
  --embed-release-notes \
  --download-url-prefix "https://github.com/$REPO_SLUG/releases/download/$TAG/" \
  -o "$APPCAST" \
  "$APPCAST_INPUT"

# --- 2. GitHub Release (uploads the DMG) ------------------------------------
# Prefer the curated CHANGELOG.md section (the same notes Sparkle embeds in the
# appcast). Fall back to GitHub's auto-generated notes if this version has no
# changelog entry yet, so a forgotten changelog never blocks a release.
echo "Creating GitHub release ${TAG}..."
NOTES_FILE="$WORK_DIR/release-notes.md"
if "$REPO_ROOT/scripts/changelog.sh" "$VERSION" >"$NOTES_FILE" 2>/dev/null; then
  echo "Using CHANGELOG.md notes for $VERSION."
  gh release create "$TAG" "$DMG" \
    --repo "$REPO_SLUG" \
    --target "$HEAD_SHA" \
    --title "Frost $VERSION" \
    --notes-file "$NOTES_FILE"
else
  echo "warning: no CHANGELOG.md section for $VERSION; using --generate-notes." >&2
  gh release create "$TAG" "$DMG" \
    --repo "$REPO_SLUG" \
    --target "$HEAD_SHA" \
    --title "Frost $VERSION" \
    --generate-notes
fi

# --- 3. Publish the appcast to the update host ------------------------------
# The appcast is one object in the update host's bucket, and the host serves
# GET /frost/appcast.xml from the object of the same key, so publishing is a
# single upload: nothing to commit, nothing to redeploy.
APPCAST_KEY="frost/appcast.xml"
FEED_URL="https://updates.abdeen.industries/$APPCAST_KEY"
if [ "${UPLOAD:-1}" = "1" ]; then
  echo "Uploading the appcast to $BUCKET/$APPCAST_KEY..."
  # The update host serves it with Cache-Control: no-cache, so clients
  # revalidate rather than reuse a stale appcast.
  if ! cf r2 objects put "$APPCAST_KEY" --bucket-name "$BUCKET" --file "$APPCAST" \
    --content-type application/xml >/dev/null; then
    echo "error: uploading the appcast failed (cf's error is above)." >&2
    echo "The GitHub release exists; re-run only the upload (see RELEASING.md)." >&2
    exit 1
  fi
  # Read it back through the public feed URL, so the script only reports
  # success once installed copies can see this appcast.
  if ! curl --fail --silent --show-error --location "$FEED_URL" | cmp -s - "$APPCAST"; then
    echo "error: $FEED_URL does not serve the appcast just uploaded." >&2
    echo "The GitHub release exists; re-run only the upload (see RELEASING.md)." >&2
    exit 1
  fi
  echo "Published $FEED_URL"
else
  echo "UPLOAD=0 — appcast left at $APPCAST, not uploaded."
fi

# --- 4. Homebrew cask -------------------------------------------------------
# The cask names the GitHub DMG by version and pins its SHA-256, so new
# installs through Homebrew start on this release. It moves only once the
# appcast is out, so Homebrew and Sparkle agree on the newest version.
if [ "${UPLOAD:-1}" = "1" ]; then
  TAP_DIR="$WORK_DIR/tap"
  CASK_FAILED="error: the release and appcast are out, but the Homebrew cask wasn't
updated. Set version \"$VERSION\" and its sha256 in Casks/frost.rb in $TAP_REMOTE by hand."
  if ! git clone --quiet --depth 1 "$TAP_REMOTE" "$TAP_DIR"; then
    echo "$CASK_FAILED" >&2
    exit 1
  fi
  CASK="$TAP_DIR/Casks/frost.rb"
  SHA256="$(shasum -a 256 "$DMG" | cut -d ' ' -f 1)"
  if [ ! -f "$CASK" ]; then
    echo "$CASK_FAILED" >&2
    exit 1
  fi
  sed -i '' -E \
    -e "s/^(  version )\"[^\"]*\"\$/\\1\"$VERSION\"/" \
    -e "s/^(  sha256 )\"[^\"]*\"\$/\\1\"$SHA256\"/" \
    "$CASK"
  if ! grep -qx "  version \"$VERSION\"" "$CASK" || ! grep -qx "  sha256 \"$SHA256\"" "$CASK"; then
    echo "$CASK_FAILED" >&2
    exit 1
  fi
  if git -C "$TAP_DIR" diff --quiet; then
    echo "The Homebrew cask is already at $VERSION."
  elif ! git -C "$TAP_DIR" commit --quiet --all --message "Frost $VERSION" ||
    ! git -C "$TAP_DIR" push --quiet origin HEAD; then
    echo "$CASK_FAILED" >&2
    exit 1
  else
    echo "Updated the Homebrew cask to $VERSION."
  fi
fi

echo
echo "Done."
echo "  Release: https://github.com/$REPO_SLUG/releases/tag/$TAG"
echo "  Appcast: $FEED_URL"
echo "  Brew:    brew install --cask abdeen-labs/tap/frost"
echo "  Verify:  open the release page, confirm the .dmg downloads, then check an"
echo "           older build sees the update via Check for Updates..."
