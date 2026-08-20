#!/bin/bash
# One-time setup for LUFSpot.
#
# Installs the Homebrew dependencies (ffmpeg, mp3rgain) required by the
# normalization backend. This is NOT run automatically by the app — run it
# once from Terminal after cloning/downloading the project.
#
#   ./setup.sh
#
set -euo pipefail

echo "==> LUFSpot setup"

# 1. Homebrew must be present.
if ! command -v brew >/dev/null 2>&1; then
  echo "ERROR: Homebrew is not installed." >&2
  echo "Install it from https://brew.sh and re-run this script." >&2
  exit 1
fi
echo "    Homebrew: $(brew --prefix)"

# 2. Install any missing dependencies.
for pkg in ffmpeg mp3rgain librsvg; do
  if command -v "$pkg" >/dev/null 2>&1; then
    echo "    $pkg: already installed ($(command -v $pkg))"
  else
    echo "    Installing $pkg ..."
    brew install "$pkg"
  fi
done

# 3. Verify each tool works.
echo "==> Verifying tools"
ffmpeg -hide_banner -version >/dev/null 2>&1 || { echo "ERROR: ffmpeg failed to run" >&2; exit 1; }
ffprobe -hide_banner -version >/dev/null 2>&1 || { echo "ERROR: ffprobe failed to run" >&2; exit 1; }
mp3rgain --version >/dev/null 2>&1 || { echo "ERROR: mp3rgain failed to run" >&2; exit 1; }
rsvg-convert --version >/dev/null 2>&1 || { echo "ERROR: rsvg-convert failed to run" >&2; exit 1; }

echo "    ffmpeg  : $(ffmpeg -version 2>&1 | head -1)"
echo "    mp3rgain: $(mp3rgain --version 2>&1 | head -1)"
echo "    librsvg : $(rsvg-convert --version 2>&1 | head -1)"
python3 -m pip --version >/dev/null 2>&1 || {
  echo "ERROR: Python 3 with pip is required to bundle the metadata verifier." >&2
  exit 1
}

# 4. Build the .app droplet (if the source layout is present).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
if [ -f "$SCRIPT_DIR/app/build_app.sh" ]; then
  echo "==> Building LUFSpot.app"
  bash "$SCRIPT_DIR/app/build_app.sh"
fi

echo
echo "Setup complete. Drag MP3 files or folders onto LUFSpot.app."
