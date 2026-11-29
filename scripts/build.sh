#!/usr/bin/env bash
# Builds Proof.app, signs it, installs it to ~/Applications and launches it.
# Usage:  ./scripts/build.sh            (release build)
#         ./scripts/build.sh debug      (debug build, faster to compile)
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="Proof"
BUNDLE_ID="app.proof.local"
CONFIG="${1:-release}"
SIGN_IDENTITY="Proof Local Signing"   # optional stable certificate, see README
INSTALL_DIR="/Applications"
if [ ! -w "$INSTALL_DIR" ]; then INSTALL_DIR="$HOME/Applications"; fi

# 1. Toolchain check
if ! command -v swift >/dev/null 2>&1; then
  echo "Swift is not installed. Run:  xcode-select --install   then run this script again."
  exit 1
fi

# 2. Minimum macOS = whatever is installed on this Mac (major.minor)
OS_VERSION="$(sw_vers -productVersion)"
MIN_MACOS="$(echo "$OS_VERSION" | awk -F. '{ printf "%s.%s", $1, ($2 == "" ? 0 : $2) }')"
echo "==> macOS $OS_VERSION detected, LSMinimumSystemVersion = $MIN_MACOS"

# 3. Compile (Apple Silicon only)
# Swift's build cache remembers the folder it was built in. If the project was moved,
# the old cache breaks the build ("was compiled with module cache path ..."), so start fresh.
if [ -d .build ] && [ "$(cat .build/.proof-path 2>/dev/null)" != "$PWD" ]; then
  echo "==> Project folder changed, clearing the old build cache"
  rm -rf .build
fi
mkdir -p .build && echo "$PWD" > .build/.proof-path

echo "==> Compiling ($CONFIG)..."
swift build -c "$CONFIG" --arch arm64
BIN_DIR="$(swift build -c "$CONFIG" --arch arm64 --show-bin-path)"

# 4. Assemble the .app bundle outside iCloud-synced folders (Desktop/Documents):
#    iCloud adds extended attributes that codesign rejects.
STAGE_DIR="${TMPDIR:-/tmp}/proof-build"
APP="$STAGE_DIR/$APP_NAME.app"
mkdir -p "$STAGE_DIR"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"
sed -e "s/__MIN_MACOS__/$MIN_MACOS/" -e "s/__BUILD_NUMBER__/$BUILD_NUMBER/" \
    Resources/Info.plist > "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null
xattr -cr "$APP"

# 5. Sign. A stable certificate keeps the Accessibility permission across rebuilds.
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$SIGN_IDENTITY\""; then
  echo "==> Signing with '$SIGN_IDENTITY' (permission survives rebuilds)"
  if ! codesign --force --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP"; then
    echo "    Signing with the certificate failed; using ad hoc this time."
    codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
    tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  fi
else
  echo "==> Signing ad hoc"
  codesign --force --sign - --identifier "$BUNDLE_ID" "$APP"
  echo "    Note: ad hoc signatures change on every build, so macOS forgets the"
  echo "    Accessibility permission. Clearing the stale entry so you can re-grant it."
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
fi
codesign --verify --verbose=1 "$APP"

# 6. Install and launch
pkill -x "$APP_NAME" 2>/dev/null || true
sleep 0.5
# Remove a copy left in ~/Applications by older versions of this script.
if [ "$INSTALL_DIR" = "/Applications" ] && [ -d "$HOME/Applications/$APP_NAME.app" ]; then
  rm -rf "$HOME/Applications/$APP_NAME.app"
fi
mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALL_DIR/$APP_NAME.app"
ditto "$APP" "$INSTALL_DIR/$APP_NAME.app"
echo "==> Installed to $INSTALL_DIR/$APP_NAME.app"
open "$INSTALL_DIR/$APP_NAME.app"
echo "==> Launched. Look for the Proof icon in the menu bar."
