#!/bin/bash
# Builds the local LUFSpot.app development bundle.
#
# The app executable is a small Objective-C / AppKit program (app/main.m)
# that shows a "drop here" window when opened directly, accepts file/folder
# drops on the app icon or inside the window, and runs the bundled Python
# backend.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
APP="$ROOT/LUFSpot.app"
RELEASE=0
MACOS_MIN=14.0
COMPILE_FLAGS=()
if [ "$#" -gt 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != "--release-stage" ] || \
      [[ "$2" != /*/LUFSpot.app ]] || [ "$2" = "$APP" ]; then
    echo "Usage: bash app/build_app.sh [--release-stage /absolute/staging/LUFSpot.app]" >&2
    exit 1
  fi
  APP="$2"
  RELEASE=1
  MACOS_MIN=14.0
  COMPILE_FLAGS=(-DLUFSPOT_BUNDLED_RUNTIME=1)
fi
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RES="$CONTENTS/Resources/lufspot"
VENDOR="$RES/vendor"

for tool in clang xcrun; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Error: Required build tool is missing: $tool. See README.md." >&2
    exit 1
  fi
done
if ! xcrun --show-sdk-path >/dev/null 2>&1; then
  echo "Error: Select Xcode 26 or newer with xcode-select. See README.md." >&2
  exit 1
fi
if ! xcrun --find actool >/dev/null 2>&1; then
  echo "Error: Xcode 26 or newer with Icon Composer support is required. See README.md." >&2
  exit 1
fi

rm -rf "$APP"
mkdir -p "$MACOS" "$RES"

# Copy backend into the bundle (single source of truth lives in backend/).
cp "$ROOT/backend/lufspot_core.py" "$RES/lufspot_core.py"
cp "$ROOT/backend/lufspot_worker.py" "$RES/lufspot_worker.py"

VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$ROOT/pyproject.toml" | head -1)"
test -n "$VERSION"

# Bundle the small Python runtime dependency so metadata verification never
# silently degrades based on whichever Python happens to launch the app.
if [ "$RELEASE" -eq 0 ]; then
  python3 -m pip install --disable-pip-version-check --no-compile \
    --requirement "$ROOT/requirements-runtime.txt" --target "$VENDOR"
  rm -rf "$VENDOR/bin" "$VENDOR/share"
  find "$VENDOR" -type d -name __pycache__ -prune -exec rm -rf {} +
  test -d "$VENDOR/mutagen"
  test ! -d "$VENDOR/bin"
  test ! -d "$VENDOR/share"
  PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$VENDOR" python3 -c 'import mutagen'
fi

# Compile the native icon and its legacy fallback from one Icon Composer source.
xcrun actool --compile "$CONTENTS/Resources" \
  --platform macosx --minimum-deployment-target "$MACOS_MIN" \
  --app-icon AppIcon --output-partial-info-plist "$CONTENTS/icon-partial.plist" \
  "$SCRIPT_DIR/AppIcon.icon"
test -s "$CONTENTS/Resources/Assets.car"
test -s "$CONTENTS/Resources/AppIcon.icns"
rm "$CONTENTS/icon-partial.plist"

# Compile the native drop-target executable.
echo "==> Compiling native app executable"
clang -framework AppKit -framework AVFoundation -framework Foundation -framework UniformTypeIdentifiers -framework UserNotifications -framework QuartzCore \
      -mmacosx-version-min="$MACOS_MIN" ${COMPILE_FLAGS[@]+"${COMPILE_FLAGS[@]}"} \
      -fobjc-arc -Wall -Wextra -Werror -O2 -o "$MACOS/LUFSpot" "$SCRIPT_DIR/main.m"

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>LUFSpot</string>
    <key>CFBundleDisplayName</key>
    <string>LUFSpot</string>
    <key>CFBundleIdentifier</key>
    <string>com.lufspot.app</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 dreadloop.</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleExecutable</key>
    <string>LUFSpot</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIconName</key>
    <string>AppIcon</string>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>MP3 audio</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.mp3</string>
            </array>
        </dict>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Folder</string>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
            <key>LSHandlerRank</key>
            <string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.directory</string>
                <string>public.folder</string>
            </array>
        </dict>
    </array>
</dict>
</plist>
PLIST

plutil -replace CFBundleVersion -string "$VERSION" "$CONTENTS/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$CONTENTS/Info.plist"
plutil -replace LSMinimumSystemVersion -string "$MACOS_MIN" "$CONTENTS/Info.plist"
if [ "$RELEASE" -eq 1 ]; then
  plutil -insert LUFSpotSelfContained -bool YES "$CONTENTS/Info.plist"
fi
test -s "$CONTENTS/Resources/AppIcon.icns"
test -s "$CONTENTS/Resources/Assets.car"
if [ "$RELEASE" -eq 0 ]; then
  test -d "$VENDOR/mutagen"

  # Ad-hoc sign and verify the local development bundle. This does not provide
  # Developer ID verification, notarization, or remove download quarantine.
  if command -v codesign >/dev/null 2>&1; then
    echo "==> Ad-hoc signing"
    find "$APP" -type d -name __pycache__ -prune -exec rm -rf {} +
    find "$APP" -type f -name '*.pyc' -delete
    codesign --force --deep --sign - "$APP"
    codesign --verify --deep --strict "$APP"
  else
    echo "Error: codesign is required to build LUFSpot.app on macOS." >&2
    exit 1
  fi
fi

echo "Built $APP"
