#!/bin/bash
# toolkit/release.sh — Archive, Developer ID export, notarize, DMG, minisign, GitHub release.
# Driven by osxr.json. Secrets in ~/.config/osxr/. See skills/setup/SKILL.md.
# Run --help for usage.
set -euo pipefail

TOOLKIT_DIR="$(cd "$(dirname "$0")" && pwd)"

die() { echo "error: $*" >&2; exit 1; }
step() { echo ""; echo "▶ $*"; }

print_help() {
  cat <<'EOF'
release.sh — Archive, Developer ID export, notarize, DMG, minisign, GitHub release.

Driven by osxr.json at the project root (walks up from cwd). Secrets live in
~/.config/osxr/ — never in the repo. See /osxr:setup.

Usage (from anywhere inside a project with osxr.json):
  release.sh                 # dry run: build + sign + DMG; no notarize/publish/push
  release.sh --apply         # full release
  release.sh 0.2 --apply     # set marketing version, bump build, release
  release.sh --dry-run       # same as default (explicit)

Options:
  [VERSION]       Optional marketing version (e.g. 1.2). Build always bumps.
  --apply         Notarize, staple, minisign, land the version bump (push, or a PR that
                  is opened and merged when the branch is protected), gh release create
  --dry-run       Build + sign + DMG only (default)
  -h, --help      Show this help and exit (works without osxr.json)

Environment overrides:
  NOTARY_PROFILE       Keychain profile (default: osxr.json notaryProfile)
  MINISIGN_SECRET_KEY  Path to minisign secret (default: ~/.config/osxr/minisign.key)
  OSXR_PASSWORD_PROMPT gui (default: the password saved in the keychain as osxr-minisign,
                       else a macOS dialog) | terminal (minisign prompts on the tty)
  OSXR_CONFIG          Path to osxr.json (skip walk-up from cwd)
  OSXR_PR_WAIT_SECONDS How long to wait for the bump PR to merge (default 1800)

osxr.json "releaseVia": auto (default; push, else PR) | pr | push
EOF
}

# Parse argv before looking for osxr.json so --help / bad flags work anywhere.
APPLY=false
NEW_VERSION=""
for arg in "$@"; do
  case "$arg" in
    --apply) APPLY=true ;;
    --dry-run) APPLY=false ;;
    -h|--help) print_help; exit 0 ;;
    -*) die "unknown option ${arg}" ;;
    *) NEW_VERSION="$arg" ;;
  esac
done

# The version ends up in a sed expression, a tag and file names, so keep it to safe characters.
check_version() {
  [[ "$1" =~ ^[0-9][A-Za-z0-9.+-]*$ ]] || die "invalid version '$1' (expected something like 1.2)"
}
[ -z "$NEW_VERSION" ] || check_version "$NEW_VERSION"

# Bash arithmetic evaluates whatever it is given, so only do it on plain digits.
next_build() {
  [[ "$1" =~ ^[0-9]+$ ]] || die "CFBundleVersion must be a whole number to bump it (got '$1')"
  echo $((10#$1 + 1))
}

# ── Locate osxr.json ───────────────────────────────────────────────────────────
find_config() {
  if [ -n "${OSXR_CONFIG:-}" ]; then
    [ -f "$OSXR_CONFIG" ] || die "OSXR_CONFIG not found: ${OSXR_CONFIG}"
    printf '%s' "$OSXR_CONFIG"
    return
  fi
  local dir="$PWD"
  while true; do
    if [ -f "${dir}/osxr.json" ]; then
      printf '%s' "${dir}/osxr.json"
      return
    fi
    [ "$dir" = "/" ] && break
    dir="$(dirname "$dir")"
  done
  die "no osxr.json found (walked up from ${PWD}). Run /osxr:setup first."
}

CONFIG_PATH="$(find_config)"
PROJECT_ROOT="$(cd "$(dirname "$CONFIG_PATH")" && pwd)"
cd "$PROJECT_ROOT"

# ── Parse config (python3 — always on macOS) ───────────────────────────────────
# json_get KEY [DEFAULT]
# If DEFAULT is omitted and KEY is missing, exits 1. Pass "" for optional empty.
json_get() {
  local key="$1"
  local has_default=0
  local default=""
  if [ "$#" -ge 2 ]; then
    has_default=1
    default="$2"
  fi
  HAS_DEFAULT="$has_default" DEFAULT_VAL="$default" /usr/bin/python3 - "$CONFIG_PATH" "$key" <<'PY'
import json, os, sys
path, key = sys.argv[1], sys.argv[2]
has_default = os.environ.get("HAS_DEFAULT") == "1"
default = os.environ.get("DEFAULT_VAL", "")
with open(path) as f:
    data = json.load(f)
if key not in data:
    if has_default:
        val = default
    else:
        sys.exit(1)
else:
    val = data[key]
if val is None:
    if has_default:
        val = default
    else:
        sys.exit(1)
if isinstance(val, bool):
    print("true" if val else "false")
elif isinstance(val, list):
    print("\n".join(str(x) for x in val))
else:
    print(val)
PY
}

SCHEME="$(json_get scheme)" || die "osxr.json missing required key: scheme"
PROJECT="$(json_get project)" || die "osxr.json missing required key: project"
APP_NAME="$(json_get appName)" || die "osxr.json missing required key: appName"
# Shown on GitHub only, so it may hold characters a filename can't.
RELEASE_TITLE="$(json_get releaseTitle "$APP_NAME")"
# What follows the name in the release title: version (1.2) or tag (v1.2.34).
RELEASE_TITLE_VERSION="$(json_get releaseTitleVersion version)"
case "$RELEASE_TITLE_VERSION" in
  version|tag) ;;
  *) die "releaseTitleVersion must be version or tag (got '${RELEASE_TITLE_VERSION}')" ;;
esac
# DMG file name without the version or extension.
DMG_SAFE_NAME="$(json_get dmgName "${APP_NAME// /-}")"
case "$DMG_SAFE_NAME" in
  ""|*/*) die "DMG name '${DMG_SAFE_NAME}' must not be empty or contain '/' (set dmgName in osxr.json)" ;;
esac
# How the version bump reaches RELEASE_BRANCH (see step 11).
RELEASE_VIA="$(json_get releaseVia auto)"
case "$RELEASE_VIA" in auto|pr|push) ;; *) die "releaseVia must be auto, pr or push (got '${RELEASE_VIA}')" ;; esac
NOTARY_PROFILE="${NOTARY_PROFILE:-$(json_get notaryProfile osxr-notary)}"
VERSION_SOURCE="$(json_get versionSource agvtool)"
RELEASE_BRANCH="$(json_get releaseBranch main)"
RUN_TESTS="$(json_get runTests false)"
DMG_BACKGROUND="$(json_get dmgBackground "")"
MINISIGN_PUB_URL="$(json_get minisignPublicKeyURL "")"
PROJECT_YML="$(json_get projectYml project.yml)"
INFO_PLIST="$(json_get infoPlist "")"
# Secret path: env > osxr.json > ~/.config/osxr/minisign.key
if [ -z "${MINISIGN_SECRET_KEY:-}" ]; then
  MINISIGN_SECRET_KEY="$(json_get minisignSecretKey "")"
  [ -z "$MINISIGN_SECRET_KEY" ] && MINISIGN_SECRET_KEY="$HOME/.config/osxr/minisign.key"
  # Expand leading ~/
  case "$MINISIGN_SECRET_KEY" in
    "~/"*) MINISIGN_SECRET_KEY="$HOME/${MINISIGN_SECRET_KEY#~/}" ;;
  esac
fi

ARCHIVE_PATH="build/${SCHEME}.xcarchive"
EXPORT_PATH="build/export"
EXPORT_OPTIONS="build/ExportOptions.plist"
STAGING_DMG="build/staging.dmg"
# Volume names can't have spaces reliably for Finder scripting — strip them.
MOUNT_SAFE_NAME="${APP_NAME// /}"
MOUNT_DIR="/Volumes/${MOUNT_SAFE_NAME}-staging"

cleanup() {
  if [ -d "$MOUNT_DIR" ]; then
    hdiutil detach "$MOUNT_DIR" -quiet -force 2>/dev/null || true
  fi
}

# The version bump edits tracked files before the tests, archive and notarization. If the run
# ends for any reason before the bump is committed (a failed test, a dry run, Ctrl-C), undo it,
# so the next run's clean-tree check passes. The preflight guarantees the tree was clean, so
# every file changed after the bump step belongs to it (including generated ones).
BUMP_PENDING=false
BUMPED_FILES=()
list_bumped_files() {
  local changed
  while IFS= read -r changed; do
    BUMPED_FILES+=("$changed")
  done < <(git diff --name-only)
}
revert_bump() {
  [ "$BUMP_PENDING" = true ] || return 0
  BUMP_PENDING=false
  # The run can stop partway through the bump, before the list is complete.
  if [ "${#BUMPED_FILES[@]}" -eq 0 ]; then
    list_bumped_files
  fi
  [ "${#BUMPED_FILES[@]}" -gt 0 ] || return 0
  git checkout -q -- "${BUMPED_FILES[@]}" 2>/dev/null || true
  if [ "$VERSION_SOURCE" = "xcodegen" ]; then
    xcodegen generate >/dev/null 2>&1 || true
  fi
  echo "  reverted the version bump"
}
PUBLISHED_KEY=""
on_exit() {
  cleanup
  [ -z "$PUBLISHED_KEY" ] || rm -f "$PUBLISHED_KEY"
  revert_bump
}
trap on_exit EXIT

# ── 1. Preflight ───────────────────────────────────────────────────────────────
step "Preflight"

REQUIRED_TOOLS=(gh xcrun hdiutil minisign)
[ "$VERSION_SOURCE" = "xcodegen" ] && REQUIRED_TOOLS+=(xcodegen)
for tool in "${REQUIRED_TOOLS[@]}"; do
  command -v "$tool" >/dev/null || die "${tool} is not installed"
done

[ -f "$MINISIGN_SECRET_KEY" ] || die "minisign secret key not found: ${MINISIGN_SECRET_KEY}
       Generate your own with minisign -G (see /osxr:setup). Default path:
       ~/.config/osxr/minisign.key"

if [ "$APPLY" = true ]; then
  [ -n "$MINISIGN_PUB_URL" ] || die "osxr.json missing minisignPublicKeyURL.
       Publish your minisign.pub over HTTPS and set the URL (see /osxr:setup)."
  case "$MINISIGN_PUB_URL" in
    https://*) ;;
    *) die "minisignPublicKeyURL must start with https:// (got '${MINISIGN_PUB_URL}')" ;;
  esac
  # Fetched now so a dead URL stops the run before the build; step 10 checks the signature with it.
  PUBLISHED_KEY=$(mktemp)
  curl -fsSL --proto '=https' --max-time 30 -o "$PUBLISHED_KEY" "$MINISIGN_PUB_URL" \
    || die "could not download the public key from ${MINISIGN_PUB_URL}"
fi

[ -f "$PROJECT" ] || [ -d "$PROJECT" ] || die "project not found: ${PROJECT}"

BRANCH=$(git rev-parse --abbrev-ref HEAD)
[ "$BRANCH" = "$RELEASE_BRANCH" ] || die "on branch ${BRANCH}, expected ${RELEASE_BRANCH}"

[ -z "$(git status --porcelain)" ] || die "working tree is dirty — commit or stash first"

git fetch --quiet origin "$RELEASE_BRANCH"
LOCAL=$(git rev-parse HEAD)
REMOTE=$(git rev-parse "origin/${RELEASE_BRANCH}")
[ "$LOCAL" = "$REMOTE" ] || die "local ${RELEASE_BRANCH} differs from origin — pull or push first"

if ! security find-identity -v -p codesigning | grep -q "Developer ID Application"; then
  die "no 'Developer ID Application' certificate in the keychain.
       Xcode › Settings › Accounts › Manage Certificates › + › Developer ID Application.
       Requires the Account Holder or an Admin on the team."
fi

TEAM_ID=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -showBuildSettings 2>/dev/null \
  | awk '/[[:space:]]DEVELOPMENT_TEAM = /{print $3; exit}')
[ -n "${TEAM_ID:-}" ] || die "DEVELOPMENT_TEAM is empty.
       Set it in a gitignored local xcconfig (Config/Local.xcconfig or
       Config/Signing.local.xcconfig). See /osxr:setup."

if [ "$APPLY" = true ]; then
  xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 || die \
    "no notary keychain profile named '${NOTARY_PROFILE}'.
       Create it with notarytool store-credentials using ~/.config/osxr/*.p8
       (see /osxr:setup), or override with NOTARY_PROFILE=<name>."
fi

echo "  config ${CONFIG_PATH}"
echo "  branch ${BRANCH}, tree clean, in sync with origin"
echo "  Developer ID certificate present, team ${TEAM_ID}"
echo "  mode: $([ "$APPLY" = true ] && echo apply || echo dry-run)"

# ── 2. Version ─────────────────────────────────────────────────────────────────
step "Version (${VERSION_SOURCE})"

COMMIT_PATHS=()
BUMP_PENDING=true   # from here on, any exit undoes the bump
case "$VERSION_SOURCE" in
  agvtool)
    VERSION=$(xcodebuild -project "$PROJECT" -scheme "$SCHEME" -showBuildSettings 2>/dev/null \
      | awk '/MARKETING_VERSION/{print $3; exit}')
    [ -n "$VERSION" ] || die "could not read MARKETING_VERSION from xcodebuild"
    if [ -n "$NEW_VERSION" ]; then
      VERSION="$NEW_VERSION"
      xcrun agvtool new-marketing-version "$VERSION" >/dev/null
    fi
    xcrun agvtool next-version -all >/dev/null
    BUILD=$(xcrun agvtool what-version -terse)
    COMMIT_PATHS+=("$PROJECT/project.pbxproj")
    ;;

  plist)
    [ -n "$INFO_PLIST" ] || die "versionSource=plist requires infoPlist in osxr.json"
    [ -f "$INFO_PLIST" ] || die "infoPlist not found: ${INFO_PLIST}"
    VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$INFO_PLIST")
    BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$INFO_PLIST")
    [ -n "$VERSION" ] || die "could not read CFBundleShortVersionString from ${INFO_PLIST}"
    [ -n "$BUILD" ] || die "could not read CFBundleVersion from ${INFO_PLIST}"
    [ -n "$NEW_VERSION" ] && VERSION="$NEW_VERSION"
    BUILD=$(next_build "$BUILD")
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${VERSION}" "$INFO_PLIST"
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${BUILD}" "$INFO_PLIST"
    COMMIT_PATHS+=("$INFO_PLIST")
    ;;

  xcodegen)
    [ -f "$PROJECT_YML" ] || die "projectYml not found: ${PROJECT_YML}"
    command -v xcodegen >/dev/null || die "xcodegen is not installed"
    read_yml() { grep -E "^[[:space:]]*$1:" "$PROJECT_YML" | head -1 | sed -E 's/.*"([^"]*)".*/\1/'; }
    VERSION=$(read_yml "MARKETING_VERSION")
    BUILD=$(read_yml "CFBundleVersion")
    [ -n "$VERSION" ] || die "could not read MARKETING_VERSION from ${PROJECT_YML}"
    [ -n "$BUILD" ] || die "could not read CFBundleVersion from ${PROJECT_YML}"
    [ -n "$NEW_VERSION" ] && VERSION="$NEW_VERSION"
    BUILD=$(next_build "$BUILD")
    sed -i '' -E "s/^([[:space:]]*MARKETING_VERSION: )\"[^\"]*\"/\1\"${VERSION}\"/" "$PROJECT_YML"
    # Only literal values: a target that points at $(MARKETING_VERSION) or $(CURRENT_PROJECT_VERSION)
    # must keep the reference, or it becomes a second, stale source of truth.
    sed -i '' -E "s/^([[:space:]]*CFBundleShortVersionString: )\"[^\"\$]*\"/\1\"${VERSION}\"/" "$PROJECT_YML"
    sed -i '' -E "s/^([[:space:]]*CFBundleVersion: )\"[^\"\$]*\"/\1\"${BUILD}\"/" "$PROJECT_YML"
    xcodegen generate >/dev/null
    COMMIT_PATHS+=("$PROJECT_YML" "$PROJECT/project.pbxproj")
    if [ -n "$INFO_PLIST" ] && [ -f "$INFO_PLIST" ]; then
      GENERATED_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFO_PLIST")
      GENERATED_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFO_PLIST")
      [ "$GENERATED_VERSION" = "$VERSION" ] || die "Info.plist says version ${GENERATED_VERSION}, expected ${VERSION}"
      [ "$GENERATED_BUILD" = "$BUILD" ] || die "Info.plist says build ${GENERATED_BUILD}, expected ${BUILD}"
      COMMIT_PATHS+=("$INFO_PLIST")
    fi
    ;;

  *)
    die "unknown versionSource '${VERSION_SOURCE}' (want agvtool|plist|xcodegen)"
    ;;
esac

# Optional extra commit paths from config
while IFS= read -r extra; do
  [ -n "$extra" ] && COMMIT_PATHS+=("$extra")
done < <(json_get commitPaths "" 2>/dev/null || true)

list_bumped_files

check_version "$VERSION"
TAG="v${VERSION}.${BUILD}"
git rev-parse "$TAG" >/dev/null 2>&1 && die "tag ${TAG} already exists"

DMG_PATH="build/${DMG_SAFE_NAME}-${VERSION}.dmg"
mkdir -p build

if [ "$RELEASE_TITLE_VERSION" = "tag" ]; then
  RELEASE_NAME="${RELEASE_TITLE} ${TAG}"
else
  RELEASE_NAME="${RELEASE_TITLE} ${VERSION}"
fi

echo "  ${APP_NAME} ${VERSION} (build ${BUILD}) → ${TAG}"
echo "  release title: ${RELEASE_NAME}"

# ── 3. Tests (optional) ────────────────────────────────────────────────────────
if [ "$RUN_TESTS" = "true" ]; then
  step "Tests"
  set +e
  xcodebuild -project "$PROJECT" -scheme "$SCHEME" -destination 'platform=macOS' test 2>&1 \
    | tee build/test.log \
    | grep -E "Test run with|TEST SUCCEEDED|TEST FAILED|error:" | tail -3
  TEST_STATUS=${PIPESTATUS[0]}
  set -e
  [ "$TEST_STATUS" -eq 0 ] || die "tests failed — not releasing. Full log: build/test.log"
fi

# run_xcodebuild LOG PATTERN ARGS... — keep the full output in LOG, show the lines matching
# PATTERN, and stop if xcodebuild fails, even if it left some output behind.
run_xcodebuild() {
  local log="$1" pattern="$2" status
  shift 2
  set +e
  xcodebuild "$@" 2>&1 | tee "$log" | grep -E "$pattern"
  status=${PIPESTATUS[0]}
  set -e
  if [ "$status" -ne 0 ]; then
    grep -E "error:" "$log" | tail -5 >&2 || true
    die "xcodebuild failed (exit ${status}) — not releasing. Full log: ${log}"
  fi
}

# ── 4. Archive ─────────────────────────────────────────────────────────────────
step "Archiving"
rm -rf "$ARCHIVE_PATH" "$EXPORT_PATH"
run_xcodebuild build/archive.log "^(warning:|Archive succeeded)" archive \
  -project "$PROJECT" \
  -scheme "$SCHEME" \
  -configuration Release \
  -archivePath "$ARCHIVE_PATH" \
  -destination "generic/platform=macOS" \
  -allowProvisioningUpdates

[ -d "$ARCHIVE_PATH" ] || die "archive not produced"

# ── 5. Export ──────────────────────────────────────────────────────────────────
step "Exporting (Developer ID, team ${TEAM_ID})"
cat > "$EXPORT_OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>developer-id</string>
    <key>teamID</key><string>${TEAM_ID}</string>
    <key>signingStyle</key><string>automatic</string>
    <key>stripSwiftSymbols</key><true/>
</dict>
</plist>
PLIST

run_xcodebuild build/export.log "^Export succeeded" -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -allowProvisioningUpdates

APP_PATH=$(find "$EXPORT_PATH" -maxdepth 1 -name "*.app" | head -1)
[ -n "$APP_PATH" ] || die "no .app found in ${EXPORT_PATH}"

# ── 6. Verify signature ────────────────────────────────────────────────────────
step "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP_PATH" 2>&1 | tail -2

CS_INFO=$(codesign -dv --verbose=4 "$APP_PATH" 2>&1) \
  || die "codesign could not read ${APP_PATH}:
${CS_INFO}"

grep -qE "flags=.*runtime" <<<"$CS_INFO" \
  || die "hardened runtime is not enabled — notarization will reject this"

grep -q "Developer ID Application" <<<"$CS_INFO" \
  || die "app is not signed with Developer ID Application"

echo "  signed, hardened runtime on"

# ── 7. Notarize app (apply only) ───────────────────────────────────────────────
# Staple the app before packing the DMG so the dragged-out bundle has a ticket offline.
if [ "$APPLY" = true ]; then
  step "Notarizing the app (takes a few minutes)"
  APP_ZIP="build/${DMG_SAFE_NAME}-app.zip"
  rm -f "$APP_ZIP"
  ditto -c -k --keepParent "$APP_PATH" "$APP_ZIP"
  xcrun notarytool submit "$APP_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
  rm -f "$APP_ZIP"

  step "Stapling the app"
  xcrun stapler staple "$APP_PATH"
  xcrun stapler validate "$APP_PATH" \
    || die "the app has no stapled ticket — it would not launch offline"
fi

# ── 8. DMG ─────────────────────────────────────────────────────────────────────
step "Creating DMG"
APP_BUNDLE=$(basename "$APP_PATH")
rm -f "$STAGING_DMG"
cleanup

APP_SIZE_MB=$(du -sm "$APP_PATH" | awk '{print $1}')
hdiutil create \
  -megabytes $((APP_SIZE_MB + 20)) \
  -volname "${APP_NAME} ${VERSION}" \
  -fs HFS+ -ov "$STAGING_DMG" >/dev/null

hdiutil attach "$STAGING_DMG" -mountpoint "$MOUNT_DIR" -noautoopen -readwrite >/dev/null
cp -R "$APP_PATH" "$MOUNT_DIR/"

BACKGROUND_CLAUSE=""
BG_SRC="$DMG_BACKGROUND"
if [ -z "$BG_SRC" ] && [ -f "Assets/DMGBackground.png" ]; then
  BG_SRC="Assets/DMGBackground.png"
fi
if [ -n "$BG_SRC" ] && [ -f "$BG_SRC" ]; then
  mkdir -p "$MOUNT_DIR/.background"
  cp "$BG_SRC" "$MOUNT_DIR/.background/DMGBackground.png"
  BG_DIR="$(dirname "$BG_SRC")"
  BG_BASE="$(basename "$BG_SRC" .png)"
  [ -f "${BG_DIR}/${BG_BASE}@2x.png" ] && \
    cp "${BG_DIR}/${BG_BASE}@2x.png" "$MOUNT_DIR/.background/DMGBackground@2x.png"
  BACKGROUND_CLAUSE='set background picture of viewOptions to file ".background:DMGBackground.png"'
fi

osascript <<APPLESCRIPT >/dev/null
tell application "Finder"
  set theDisk to disk "${MOUNT_SAFE_NAME}-staging"
  make new alias file to folder "Applications" of startup disk at theDisk
  tell theDisk
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {100, 100, 540, 400}
    set viewOptions to icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to 128
    ${BACKGROUND_CLAUSE}
    set position of item "${APP_BUNDLE}" of container window to {130, 160}
    set position of item "Applications" of container window to {370, 160}
    update without registering applications
    delay 2
    close
  end tell
end tell
APPLESCRIPT

sync
sleep 1
hdiutil detach "$MOUNT_DIR" -quiet
hdiutil convert "$STAGING_DMG" -format UDZO -imagekey zlib-level=9 -o "$DMG_PATH" -ov >/dev/null
rm -f "$STAGING_DMG"
echo "  ${DMG_PATH}"

# Sign the DMG too, before it is notarized (signing changes the file). Identities are picked by
# hash because a keychain can hold several valid certificates with the same name, which
# codesign rejects as ambiguous. Prefer the certificate that signed the app.
step "Signing the DMG"
DMG_IDENTITIES=$(security find-identity -v -p codesigning \
  | awk -v team="(${TEAM_ID})" '/Developer ID Application/ && index($0, team) {print $2}')
[ -n "$DMG_IDENTITIES" ] || die "no 'Developer ID Application' certificate for team ${TEAM_ID} in the keychain"
CERT_DIR=$(mktemp -d)
codesign -d --extract-certificates="${CERT_DIR}/cert" "$APP_PATH" 2>/dev/null || true
APP_IDENTITY=""
[ -f "${CERT_DIR}/cert0" ] && \
  APP_IDENTITY=$(shasum -a 1 "${CERT_DIR}/cert0" | awk '{print toupper($1)}')
rm -rf "$CERT_DIR"
if [ -n "$APP_IDENTITY" ] && grep -qx "$APP_IDENTITY" <<<"$DMG_IDENTITIES"; then
  DMG_IDENTITY="$APP_IDENTITY"
else
  DMG_IDENTITY=$(head -1 <<<"$DMG_IDENTITIES")
fi
codesign --force --sign "$DMG_IDENTITY" --timestamp "$DMG_PATH" || die "could not sign ${DMG_PATH}"
codesign --verify --strict "$DMG_PATH" || die "the DMG signature does not verify"
echo "  signed with Developer ID"

if [ "$APPLY" = false ]; then
  echo ""
  echo "✅ Dry run complete — built and signed, nothing notarized or published."
  echo "   DMG: ${DMG_PATH}"
  echo "   The version bump is reverted on exit, so the tree is clean for --apply."
  echo "   Full release: $0 --apply"
  exit 0
fi

# ── 9. Notarize DMG ────────────────────────────────────────────────────────────
step "Notarizing the DMG (takes a few minutes)"
xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait

step "Stapling the DMG"
xcrun stapler staple "$DMG_PATH"
xcrun stapler validate "$DMG_PATH"

spctl --assess --type execute --verbose=2 "$APP_PATH" 2>&1 | tail -2
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG_PATH" 2>&1 | tail -2

# ── 10. Minisign ───────────────────────────────────────────────────────────────
step "Signing SHA256SUMS with minisign"
SUMS_PATH="build/SHA256SUMS"
(
  cd "$(dirname "$DMG_PATH")"
  shasum -a 256 "$(basename "$DMG_PATH")"
) > "$SUMS_PATH"
minisign_sign() {
  local trusted="SHA256SUMS for $(basename "$DMG_PATH")"
  # OSXR_PASSWORD_PROMPT=terminal lets minisign prompt on the tty itself.
  if [ "${OSXR_PASSWORD_PROMPT:-gui}" = "terminal" ] || [ "$(uname)" != "Darwin" ]; then
    minisign -Sm "$SUMS_PATH" -s "$MINISIGN_SECRET_KEY" -t "$trusted"
    return
  fi
  # Default: use the password saved in the keychain, if there is one (see /osxr:setup).
  local attempt pw
  if pw="$(security find-generic-password -s osxr-minisign -w 2>/dev/null)"; then
    if printf '%s\n' "$pw" | minisign -Sm "$SUMS_PATH" -s "$MINISIGN_SECRET_KEY" -t "$trusted"; then
      pw=""
      return 0
    fi
    echo "  the password saved in the keychain did not work — asking for it" >&2
  fi
  # Otherwise ask in a native dialog (hidden input) and feed minisign over stdin, so signing
  # works with or without a terminal (e.g. when run from an agent shell).
  for attempt in 1 2 3; do
    pw="$(osascript -e 'text returned of (display dialog "Minisign key password for the release signature:" default answer "" with hidden answer with title "osxr release" with icon note buttons {"Cancel", "Sign"} default button "Sign")' 2>/dev/null)" \
      || die "minisign password prompt cancelled"
    if printf '%s\n' "$pw" | minisign -Sm "$SUMS_PATH" -s "$MINISIGN_SECRET_KEY" -t "$trusted"; then
      pw=""
      return 0
    fi
    pw=""
    echo "  minisign signing failed (attempt ${attempt}/3) — wrong password?" >&2
  done
  die "minisign signing failed after 3 attempts"
}
# The key's type decides the file name: .minisig2 for the current default, .minisig for Ed25519.
rm -f "${SUMS_PATH}.minisig2" "${SUMS_PATH}.minisig"
minisign_sign
VERIFY_NEEDS=""
if [ -f "${SUMS_PATH}.minisig2" ]; then
  SIG_PATH="${SUMS_PATH}.minisig2"
  VERIFY_NEEDS=" (needs minisign 2 or later)"
elif [ -f "${SUMS_PATH}.minisig" ]; then
  SIG_PATH="${SUMS_PATH}.minisig"
else
  die "minisign did not write a signature for ${SUMS_PATH}"
fi
# Check it the way a downloader will, with the published key rather than the local one.
minisign -Vm "$SUMS_PATH" -x "$SIG_PATH" -p "$PUBLISHED_KEY" >/dev/null \
  || die "the signature does not verify with the public key at ${MINISIGN_PUB_URL}.
Publish the .pub that matches ${MINISIGN_SECRET_KEY}, or fix minisignPublicKeyURL."
CHECKSUM=$(awk '{print $1}' "$SUMS_PATH")
echo "  ${SUMS_PATH} + ${SIG_PATH}"

# ── 11. Land the version bump, then publish ───────────────────────────────────
# The bump is committed on its own branch first. Then it reaches RELEASE_BRANCH either by a
# direct push or, when that branch only takes pull requests, through a PR that is opened and
# merged here. Either way the release is created against the commit on RELEASE_BRANCH.
#   releaseVia (osxr.json): auto (default) = try a push, fall back to a PR if it is rejected
#                           pr   = always use a PR
#                           push = push only; fail if the branch is protected
PR_WAIT_SECONDS="${OSXR_PR_WAIT_SECONDS:-1800}"

# The build and notarization take a while. If the branch moved meanwhile, a direct push would be
# rejected and a PR would merge the bump on top of source that is not in the DMG.
git fetch --quiet origin "$RELEASE_BRANCH"
[ "$(git rev-parse "origin/${RELEASE_BRANCH}")" = "$LOCAL" ] \
  || die "${RELEASE_BRANCH} changed on origin during the build, so the DMG does not match it.
Nothing was published. Pull and run the release again."

step "Committing ${TAG}"
BUMP_BRANCH="release/${TAG}"
git checkout -q -b "$BUMP_BRANCH"
git add "${COMMIT_PATHS[@]}"
git commit -q -m "Release ${TAG}"
BUMP_SHA=$(git rev-parse HEAD)   # exactly what was built; gh may delete the branch when it merges
BUMP_PENDING=false   # committed on the bump branch; nothing left to undo
# Files the bump touched that are not part of the release commit (generated ones, such as an
# Info.plist xcodegen rewrites) would otherwise stay modified: put them back.
for bumped in "${BUMPED_FILES[@]}"; do
  in_commit=false
  for committed in "${COMMIT_PATHS[@]}"; do [ "$bumped" = "$committed" ] && in_commit=true; done
  if [ "$in_commit" = false ]; then
    git checkout -q -- "$bumped" 2>/dev/null || true
    echo "  not part of the release commit, reverted: ${bumped}"
  fi
done

LANDED=false
RELEASE_SHA="$BUMP_SHA"   # a PR replaces this with its merge commit
if [ "$RELEASE_VIA" != "pr" ]; then
  if git push -q origin "${BUMP_BRANCH}:${RELEASE_BRANCH}"; then
    LANDED=true
  elif [ "$RELEASE_VIA" = "push" ]; then
    die "push to ${RELEASE_BRANCH} was rejected and releaseVia=push.
       The notarized DMG is in ${DMG_PATH}; the bump commit is on branch ${BUMP_BRANCH}."
  else
    echo "  push to ${RELEASE_BRANCH} was rejected (protected branch?) — using a pull request"
  fi
fi

if [ "$LANDED" = false ]; then
  step "Landing the bump through a pull request"
  git push -q -u origin "$BUMP_BRANCH"
  PR_URL=$(gh pr create --base "$RELEASE_BRANCH" --head "$BUMP_BRANCH" \
    --title "Release ${TAG}" \
    --body "Version bump for ${APP_NAME} ${VERSION} (build ${BUILD}), opened by osxr release.sh. The GitHub release is created from the merge commit once this lands.")
  echo "  ${PR_URL}"

  # Merge it now if the rules allow; otherwise set auto-merge. A person can also merge it
  # while this waits (required reviews or checks).
  MERGE_METHOD_OK=false
  for method in --merge --squash --rebase; do
    if gh pr merge "$PR_URL" "$method" --delete-branch >/dev/null 2>&1; then MERGE_METHOD_OK=true; break; fi
  done
  if [ "$MERGE_METHOD_OK" = false ]; then
    for method in --merge --squash --rebase; do
      if gh pr merge "$PR_URL" "$method" --auto --delete-branch >/dev/null 2>&1; then break; fi
    done
  fi

  echo "  waiting for the PR to merge (up to $((PR_WAIT_SECONDS / 60)) min) — merge it on GitHub if it needs a review"
  WAITED=0
  until [ "$(gh pr view "$PR_URL" --json state -q .state)" = "MERGED" ]; do
    [ "$(gh pr view "$PR_URL" --json state -q .state)" = "CLOSED" ] && die "${PR_URL} was closed without merging"
    [ "$WAITED" -lt "$PR_WAIT_SECONDS" ] || die "timed out waiting for ${PR_URL} to merge.
       The notarized DMG, SHA256SUMS and signature are in build/. If it merges before
       anything else lands on ${RELEASE_BRANCH}, create the release by hand:
       gh release create ${TAG} ${DMG_PATH} ${SUMS_PATH} ${SIG_PATH} \\
         --target \$(gh pr view ${PR_URL} --json mergeCommit -q .mergeCommit.oid) --title \"${RELEASE_NAME}\""
    sleep 10
    WAITED=$((WAITED + 10))
  done
  RELEASE_SHA=$(gh pr view "$PR_URL" --json mergeCommit -q .mergeCommit.oid)
fi

git checkout -q "$RELEASE_BRANCH"
git pull -q --ff-only origin "$RELEASE_BRANCH"
git branch -D "$BUMP_BRANCH" >/dev/null 2>&1 || true
# The tag must point at the source in the DMG. If something else landed before the PR merged, the
# merge commit holds more than that: tag the bump commit, if the merge method kept it.
if [ "$(git rev-parse "${RELEASE_SHA}^{tree}")" != "$(git rev-parse "${BUMP_SHA}^{tree}")" ]; then
  git merge-base --is-ancestor "$BUMP_SHA" "origin/${RELEASE_BRANCH}" \
    || die "other changes landed on ${RELEASE_BRANCH} before the release PR merged, so no commit there
       matches the DMG. The version bump landed, but no release was created. Run the release again."
  echo "  other changes landed first — tagging the release commit itself"
  RELEASE_SHA="$BUMP_SHA"
fi
# gh wants a branch or a full SHA as the target, not an abbreviation.
git merge-base --is-ancestor "$RELEASE_SHA" "origin/${RELEASE_BRANCH}" \
  || die "${RELEASE_BRANCH} is not in sync with origin after landing the bump"

step "Publishing GitHub release"
# The file name a downloader ends up with: minisign.pub, unless the URL names its own .pub.
PUB_FILE="minisign.pub"
case "$MINISIGN_PUB_URL" in
  *.pub) PUB_FILE="${MINISIGN_PUB_URL##*/}" ;;
esac
gh release create "$TAG" \
  "$DMG_PATH" \
  "$SUMS_PATH" \
  "$SIG_PATH" \
  --target "$RELEASE_SHA" \
  --title "${RELEASE_NAME}" \
  --notes "$(cat <<EOF
SHA-256: ${CHECKSUM}

### Verify checksums

Download \`SHA256SUMS\` and \`$(basename "$SIG_PATH")\` alongside the DMG${VERIFY_NEEDS}.
Public key: ${MINISIGN_PUB_URL}

\`\`\`
minisign -Vm SHA256SUMS -p ${PUB_FILE}
shasum -a 256 -c SHA256SUMS
\`\`\`
EOF
)" \
  --generate-notes

echo ""
echo "✅ Released ${TAG}"
echo "   DMG: ${DMG_PATH}"
echo "   Checksums: ${SUMS_PATH} (signed)"
