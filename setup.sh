#!/bin/bash
# One-time setup for LUFSpot.
#
# Installs ffmpeg and mp3rgain for the backend, and librsvg for app icons.
# This is NOT run automatically by the app — run it
# once from Terminal after cloning/downloading the project.
#
#   ./setup.sh
#
set -euo pipefail

echo "==> LUFSpot setup"

# The backend intentionally uses Python 3.10 language/runtime features.  Check
# this before installing anything so older stock developer-tool Pythons fail
# with an actionable message instead of an import traceback on first launch.
if ! python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)' 2>/dev/null; then
  detected="$(python3 -c 'import sys; print(".".join(map(str, sys.version_info[:3])))' 2>/dev/null || echo "not found")"
  echo "Error: LUFSpot requires Python 3.10 or newer (found: $detected)." >&2
  echo "Install a current Python 3 with Homebrew, then re-run this script." >&2
  exit 1
fi

# Fail before dependency installation when the native build tools are absent.
if ! xcrun --find clang >/dev/null 2>&1 || ! xcrun --show-sdk-path >/dev/null 2>&1; then
  echo "Error: Xcode Command Line Tools are required. Run xcode-select --install, then re-run setup." >&2
  exit 1
fi

# 1. Homebrew must be present.
if ! command -v brew >/dev/null 2>&1; then
  echo "Error: Homebrew is not installed." >&2
  echo "Install it from https://brew.sh and re-run this script." >&2
  exit 1
fi
echo "    Homebrew: $(brew --prefix)"

# 2. Install any missing dependencies.
for pkg in ffmpeg M-Igashi/tap/mp3rgain librsvg; do
  binary="${pkg##*/}"
  if [ "$pkg" = "librsvg" ]; then binary="rsvg-convert"; fi
  if command -v "$binary" >/dev/null 2>&1; then
    echo "    $pkg: already installed ($(command -v "$binary"))"
  else
    echo "    Installing $pkg ..."
    brew install "$pkg"
  fi
done

# 3. Verify each tool works.
echo "==> Verifying tools"
ffmpeg -hide_banner -version >/dev/null 2>&1 || { echo "Error: ffmpeg failed to run" >&2; exit 1; }
ffprobe -hide_banner -version >/dev/null 2>&1 || { echo "Error: ffprobe failed to run" >&2; exit 1; }
mp3rgain --version >/dev/null 2>&1 || { echo "Error: mp3rgain failed to run" >&2; exit 1; }
rsvg-convert --version >/dev/null 2>&1 || { echo "Error: rsvg-convert failed to run" >&2; exit 1; }

echo "    ffmpeg  : $(ffmpeg -version 2>&1 | sed -n '1p')"
echo "    mp3rgain: $(mp3rgain --version 2>&1 | sed -n '1p')"
echo "    librsvg : $(rsvg-convert --version 2>&1 | sed -n '1p')"
python3 -m pip --version >/dev/null 2>&1 || {
  echo "Error: Python 3 with pip is required to bundle the metadata verifier." >&2
  exit 1
}

# 4. Build the .app droplet (if the source layout is present).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
if [ -f "$SCRIPT_DIR/app/build_app.sh" ]; then
  echo "==> Building LUFSpot.app"
  bash "$SCRIPT_DIR/app/build_app.sh"
fi

echo
echo "Setup complete. Open LUFSpot.app and add MP3 files or folders."
