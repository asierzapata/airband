#!/usr/bin/env bash
# Cut a signed, notarized Airband release from this Mac and publish it on Tangled.
# Usage: ./scripts/release.sh <version> [--skip-notarize] [--skip-tap] [--artifact-rkey <rkey>] [--remote <name>]
#
# Local prerequisites:
#   - "Developer ID Application: Kaeden Murphy (28AUT7GBK3)" in login keychain
#   - Sparkle EdDSA private key in login keychain under account "codes.kaeden.airband"
#   - For notarization (unless --skip-notarize): keychain profile "airband-notary"
#     (create once: xcrun notarytool store-credentials airband-notary --key ~/.appstoreconnect/private_keys/AuthKey_P54349A42N.p8 --key-id P54349A42N --issuer <ISSUER_ID>)
#   - For automated Tangled artifact upload (unless passing --artifact-rkey after uploading in the Tangled UI):
#     TANGLED_APP_PASSWORD env var (or keychain item "airband-tangled-app-password" for account "kaeden.codes")
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION=""
SKIP_NOTARIZE=0
SKIP_TAP=0
REMOTE="origin"
ARTIFACT_RKEY=""
NOTARY_PROFILE="${NOTARY_PROFILE:-airband-notary}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-codes.kaeden.airband}"
TANGLED_HANDLE="${TANGLED_HANDLE:-kaeden.codes}"
TANGLED_PDS="${TANGLED_PDS:-https://pds.kaeden.codes}"
TANGLED_KNOT="${TANGLED_KNOT:-knot.kaeden.codes}"
TANGLED_REPO_DID="${TANGLED_REPO_DID:-did:plc:zezgnuosvfetf5p2h3nkgg4f}"
TANGLED_REPO_SLUG="${TANGLED_REPO_SLUG:-kaeden.codes/airband}"
HOMEBREW_TAP_REMOTE="${HOMEBREW_TAP_REMOTE:-git@knot.kaeden.codes:did:plc:xwnxs2mxmlhsucsvgaavxdgv}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --skip-notarize)
      SKIP_NOTARIZE=1
      shift
      ;;
    --skip-tap)
      SKIP_TAP=1
      shift
      ;;
    --artifact-rkey)
      ARTIFACT_RKEY="${2:-}"
      shift 2
      ;;
    --remote)
      REMOTE="${2:-}"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 <version> [--skip-notarize] [--skip-tap] [--artifact-rkey <rkey>] [--remote <name>]"
      exit 0
      ;;
    *)
      if [[ -z "$VERSION" ]]; then
        VERSION="$1"
        shift
      else
        echo "Unexpected argument: $1" >&2
        exit 1
      fi
      ;;
  esac
done

if [[ -z "$VERSION" ]]; then
  echo "Usage: $0 <version> [--skip-notarize] [--artifact-rkey <rkey>] [--remote <name>]" >&2
  exit 1
fi

TAG="v${VERSION}"
DMG_NAME="Airband-${VERSION}.dmg"

if [[ -n "$(git status --porcelain)" ]]; then
  echo "Working tree is not clean; commit changes before releasing." >&2
  exit 1
fi

COMMIT_SHA="$(git rev-parse HEAD)"
BUILD_NUMBER="$(git rev-list --count HEAD)"
export VERSION BUILD_NUMBER

if git show-ref --verify --quiet "refs/tags/$TAG"; then
  EXISTING_TAG_SHA="$(git rev-list -n 1 "$TAG")"
  if [[ -n "$ARTIFACT_RKEY" && "$EXISTING_TAG_SHA" == "$COMMIT_SHA" ]]; then
    echo "==> Reusing existing tag ${TAG} at ${COMMIT_SHA:0:7}..."
  else
    echo "Tag already exists: $TAG" >&2
    exit 1
  fi
fi

TMP_DIR="$(mktemp -d)"
FEED_WORKTREE="$TMP_DIR/releases-wt"
cleanup() {
  if [[ -d "$FEED_WORKTREE" ]]; then
    git worktree remove --force "$FEED_WORKTREE" >/dev/null 2>&1 || true
  fi
  git branch -D releases-tmp >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> Running swift test..."
swift test

echo "==> Building and Developer ID signing Airband ${VERSION} (${BUILD_NUMBER})..."
./scripts/build-app.sh

STAMPED_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' dist/Airband.app/Contents/Info.plist)"
STAMPED_BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' dist/Airband.app/Contents/Info.plist)"
if [[ "$STAMPED_VERSION" != "$VERSION" || "$STAMPED_BUILD" != "$BUILD_NUMBER" ]]; then
  echo "error: dist/Airband.app stamped ${STAMPED_VERSION} (${STAMPED_BUILD}), expected ${VERSION} (${BUILD_NUMBER})" >&2
  exit 1
fi

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "==> Notarizing and stapling dist/Airband.app..."
  ditto -c -k --keepParent dist/Airband.app "$TMP_DIR/Airband-notarize.zip"
  xcrun notarytool submit "$TMP_DIR/Airband-notarize.zip" \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait --timeout 30m
  xcrun stapler staple dist/Airband.app
  spctl --assess --type execute --verbose=2 dist/Airband.app
else
  echo "==> Skipping notarization (--skip-notarize)"
fi

echo "==> Building signed dist/Airband.dmg..."
./scripts/make-dmg.sh

if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  echo "==> Notarizing and stapling dist/Airband.dmg..."
  xcrun notarytool submit dist/Airband.dmg \
    --keychain-profile "$NOTARY_PROFILE" \
    --wait --timeout 30m
  xcrun stapler staple dist/Airband.dmg
  spctl --assess --type open --context context:primary-signature --verbose=2 dist/Airband.dmg
fi

cp dist/Airband.dmg "dist/${DMG_NAME}"

if ! git show-ref --verify --quiet "refs/tags/$TAG"; then
  echo "==> Creating annotated tag ${TAG}..."
  git tag -a "$TAG" "$COMMIT_SHA" -m "Airband ${VERSION}"
fi
echo "==> Pushing tag ${TAG} to ${REMOTE}..."
git push "$REMOTE" "refs/tags/$TAG"

if [[ -z "$ARTIFACT_RKEY" ]]; then
  APP_PASSWORD="${TANGLED_APP_PASSWORD:-}"
  if [[ -z "$APP_PASSWORD" ]]; then
    APP_PASSWORD="$(security find-generic-password -a "$TANGLED_HANDLE" -s "airband-tangled-app-password" -w 2>/dev/null || true)"
  fi
  if [[ -z "$APP_PASSWORD" ]]; then
    echo ""
    echo "Tag ${TAG} pushed to Tangled and dist/${DMG_NAME} is ready." >&2
    echo "To finish automatically next time, store an ATProto app password in Keychain:" >&2
    echo "  security add-generic-password -a ${TANGLED_HANDLE} -s airband-tangled-app-password -w <APP_PASSWORD>" >&2
    echo "Or upload dist/${DMG_NAME} on https://tangled.org/${TANGLED_REPO_SLUG}/tags and publish appcast.xml with the artifact rkey." >&2
    exit 1
  fi

  echo "==> Uploading ${DMG_NAME} to Tangled (${TANGLED_KNOT})..."
  ARTIFACT_RKEY="$(
    TANGLED_APP_PASSWORD="$APP_PASSWORD" \
    TANGLED_HANDLE="$TANGLED_HANDLE" \
    TANGLED_PDS="$TANGLED_PDS" \
    TANGLED_KNOT="$TANGLED_KNOT" \
    TANGLED_REPO_DID="$TANGLED_REPO_DID" \
    COMMIT_SHA="$COMMIT_SHA" \
    DMG_PATH="dist/${DMG_NAME}" \
    DMG_NAME="$DMG_NAME" \
    python3 - <<'PY'
import datetime, json, os, urllib.parse, urllib.request

pds = os.environ["TANGLED_PDS"].rstrip("/")
knot = os.environ["TANGLED_KNOT"]
repo_did = os.environ["TANGLED_REPO_DID"]
handle = os.environ["TANGLED_HANDLE"]
password = os.environ["TANGLED_APP_PASSWORD"]
commit_sha = os.environ["COMMIT_SHA"]
dmg_path = os.environ["DMG_PATH"]
dmg_name = os.environ["DMG_NAME"]

def post_json(url, payload, token=None):
    headers = {"content-type": "application/json", "accept": "application/json"}
    if token:
        headers["authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
    with urllib.request.urlopen(req) as resp:
        return json.loads(resp.read().decode())

def get_service_auth(access_jwt, lxm):
    q = urllib.parse.urlencode({"aud": repo_did, "lxm": lxm})
    req = urllib.request.Request(
        f"{pds}/xrpc/com.atproto.server.getServiceAuth?{q}",
        headers={"authorization": f"Bearer {access_jwt}", "accept": "application/json"},
    )
    with urllib.request.urlopen(req) as resp:
        return json.loads(resp.read().decode())["token"]

session = post_json(f"{pds}/xrpc/com.atproto.server.createSession", {
    "identifier": handle,
    "password": password,
})
access_jwt = session["accessJwt"]

blob_jwt = get_service_auth(access_jwt, "com.atproto.repo.uploadBlob")
with open(dmg_path, "rb") as f:
    dmg_bytes = f.read()
blob_req = urllib.request.Request(
    f"https://{knot}/xrpc/com.atproto.repo.uploadBlob",
    data=dmg_bytes,
    headers={
        "authorization": f"Bearer {blob_jwt}",
        "content-type": "application/x-apple-diskimage",
        "accept": "application/json",
    },
    method="POST",
)
with urllib.request.urlopen(blob_req) as resp:
    blob = json.loads(resp.read().decode())["blob"]

rec_jwt = get_service_auth(access_jwt, "com.atproto.repo.createRecord")
created = post_json(
    f"https://{knot}/xrpc/com.atproto.repo.createRecord",
    {
        "repo": repo_did,
        "collection": "org.tangled.repo.artifact",
        "record": {
            "$type": "org.tangled.repo.artifact",
            "subject": {"$type": "org.tangled.git.oid", "oid": commit_sha},
            "name": dmg_name,
            "artifact": blob,
            "createdAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        },
    },
    token=rec_jwt,
)
uri = created["uri"]
print(uri.rsplit("/", 1)[-1])
PY
  )"
  echo "Uploaded Tangled artifact rkey: ${ARTIFACT_RKEY}"
fi

echo "==> Generating signed Sparkle appcast.xml..."
mkdir -p "$TMP_DIR/feed"
cp "dist/${DMG_NAME}" "$TMP_DIR/feed/${DMG_NAME}"
.build/artifacts/sparkle/Sparkle/bin/generate_appcast \
  --account "$SPARKLE_ACCOUNT" \
  --download-url-prefix "https://tangled.org/${TANGLED_REPO_SLUG}/artifacts/" \
  --full-release-notes-url "https://tangled.org/${TANGLED_REPO_SLUG}/tags/${TAG}" \
  --link "https://tangled.org/${TANGLED_REPO_SLUG}" \
  -o dist/appcast.xml "$TMP_DIR/feed"

# generate_appcast resolves DMG filenames relative to --download-url-prefix,
# so rewrite the enclosure URL to the Tangled artifact rkey URL and re-sign the feed.
ARTIFACT_URL="https://tangled.org/${TANGLED_REPO_SLUG}/artifacts/${ARTIFACT_RKEY}"
EXPECTED_PLACEHOLDER="https://tangled.org/${TANGLED_REPO_SLUG}/artifacts/${DMG_NAME}"
ARTIFACT_URL="$ARTIFACT_URL" EXPECTED_PLACEHOLDER="$EXPECTED_PLACEHOLDER" python3 - <<'PY'
import os, sys
path = "dist/appcast.xml"
old = os.environ["EXPECTED_PLACEHOLDER"]
new = os.environ["ARTIFACT_URL"]
text = open(path, "r", encoding="utf-8").read()
if old not in text:
    sys.exit(f"error: expected enclosure URL {old} not found in {path}")
open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
PY

.build/artifacts/sparkle/Sparkle/bin/sign_update --account "$SPARKLE_ACCOUNT" dist/appcast.xml
.build/artifacts/sparkle/Sparkle/bin/sign_update --account "$SPARKLE_ACCOUNT" --verify dist/appcast.xml

grep -q "sparkle-signatures:" dist/appcast.xml || {
  echo "error: dist/appcast.xml is not signed" >&2
  exit 1
}
grep -qF "$ARTIFACT_URL" dist/appcast.xml || {
  echo "error: dist/appcast.xml missing expected artifact URL ${ARTIFACT_URL}" >&2
  exit 1
}

echo "==> Publishing dist/appcast.xml to Tangled 'releases' branch..."
if git ls-remote --exit-code --heads "$REMOTE" releases >/dev/null 2>&1; then
  git fetch "$REMOTE" releases:refs/remotes/"$REMOTE"/releases
  git worktree add --detach "$FEED_WORKTREE" "refs/remotes/${REMOTE}/releases"
else
  git worktree add --orphan -b releases-tmp "$FEED_WORKTREE"
fi
cp dist/appcast.xml "$FEED_WORKTREE/appcast.xml"
git -C "$FEED_WORKTREE" add appcast.xml
git -C "$FEED_WORKTREE" commit -m "release: publish Airband ${VERSION} appcast"
git -C "$FEED_WORKTREE" push "$REMOTE" HEAD:refs/heads/releases
git worktree remove --force "$FEED_WORKTREE"
git branch -D releases-tmp 2>/dev/null || true

if [[ "$SKIP_TAP" -eq 0 && -n "$HOMEBREW_TAP_REMOTE" ]]; then
  echo "==> Updating Homebrew tap (${HOMEBREW_TAP_REMOTE})..."
  DMG_SHA256="$(shasum -a 256 "dist/${DMG_NAME}" | awk '{print $1}')"
  TAP_DIR="$TMP_DIR/homebrew-tap"
  git clone --depth 1 "$HOMEBREW_TAP_REMOTE" "$TAP_DIR"
  VERSION="$VERSION" ARTIFACT_RKEY="$ARTIFACT_RKEY" DMG_SHA256="$DMG_SHA256" TAP_CASK="$TAP_DIR/Casks/airband.rb" python3 - <<'PY'
import os, re, sys

path = os.environ["TAP_CASK"]
version = os.environ["VERSION"]
rkey = os.environ["ARTIFACT_RKEY"]
sha256 = os.environ["DMG_SHA256"]

text = open(path, "r", encoding="utf-8").read()
updated, n_ver = re.subn(r'version "[^"]+"', f'version "{version},{rkey}"', text, count=1)
if n_ver != 1:
    sys.exit(f"error: failed to update version in {path}")
updated, n_sha = re.subn(r'sha256 "[^"]+"', f'sha256 "{sha256}"', updated, count=1)
if n_sha != 1:
    sys.exit(f"error: failed to update sha256 in {path}")
open(path, "w", encoding="utf-8").write(updated)
PY
  ruby -c "$TAP_DIR/Casks/airband.rb" >/dev/null
  if [[ -n "$(git -C "$TAP_DIR" status --porcelain)" ]]; then
    git -C "$TAP_DIR" add Casks/airband.rb
    git -C "$TAP_DIR" commit -m "airband ${VERSION}"
    git -C "$TAP_DIR" push origin HEAD:refs/heads/main
  else
    echo "Homebrew tap already up to date for Airband ${VERSION}"
  fi
fi

echo "==> Released Airband ${VERSION} (${TAG}) on https://tangled.org/${TANGLED_REPO_SLUG}/tags"
