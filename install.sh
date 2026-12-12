#!/bin/bash
# SpeakAI installer. Run it again at any time to update.
#   curl -fsSL https://raw.githubusercontent.com/JulienElkaim/speakai/main/install.sh | bash
# Options (after "bash -s --"):  --voice   also install the cloned-voice engine (Voice Lab)
# Environment:  SPEAKAI_DIR   where the project lives (default: ~/SpeakAI)
set -euo pipefail

REPO="${SPEAKAI_REPO:-https://github.com/JulienElkaim/speakai.git}"
DIR="${SPEAKAI_DIR:-$HOME/SpeakAI}"
APP="$HOME/Applications/SpeakAI.app"

step() { printf '\n\033[1;35m▸ %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

main() {   # everything is in a function, so a partial download never runs half a script
  local voice=0
  for a in "$@"; do
    case "$a" in --voice) voice=1 ;; *) die "Unknown option: $a" ;; esac
  done

  step "Checking your Mac"
  [ "$(uname -s)" = Darwin ] || die "SpeakAI only runs on macOS."
  [ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" = 1 ] || die "SpeakAI needs a Mac with Apple Silicon (M1 or later)."
  [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ] || die "SpeakAI needs macOS 14 or later."
  if ! xcode-select -p >/dev/null 2>&1; then
    xcode-select --install >/dev/null 2>&1 || true
    die "Apple's Command Line Tools are needed. Click Install in the window that just opened, then run this command again when it's done."
  fi
  xcrun swift --version >/dev/null 2>&1 || die "The Swift compiler doesn't work. If you have Xcode, open it once to finish its setup, then run this command again."

  export PATH="$HOME/.local/bin:/opt/homebrew/bin:$PATH"
  if ! command -v uv >/dev/null; then
    step "Installing uv (it manages Python)"
    curl -LsSf https://astral.sh/uv/install.sh | sh
    command -v uv >/dev/null || die "uv was not installed correctly. See https://docs.astral.sh/uv/"
  fi

  if [ -d "$DIR/.git" ]; then
    step "Updating SpeakAI in $DIR"
    git -C "$DIR" pull --ff-only || die "Could not update $DIR. If you changed files there, commit or undo your changes first."
  elif [ -e "$DIR" ]; then
    die "$DIR already exists and isn't SpeakAI. Choose another place with SPEAKAI_DIR=/some/folder."
  else
    step "Downloading SpeakAI to $DIR"
    git clone --depth 1 "$REPO" "$DIR"
  fi
  cd "$DIR"

  step "Installing the Python packages"
  [ -x .venv/bin/python ] || uv venv --python 3.13 .venv
  uv pip install --python .venv/bin/python -r requirements.txt
  if [ "$voice" = 1 ]; then
    [ -x .venv-tts/bin/python ] || uv venv --python 3.13 .venv-tts
    uv pip install --python .venv-tts/bin/python -r requirements-tts.txt
    command -v ffmpeg >/dev/null || echo "Voice Lab also needs ffmpeg: brew install ffmpeg"
  fi

  step "Downloading the AI models (about 2.6 GB the first time)"
  .venv/bin/python scripts/download_models.py

  # Rebuild only when something changed: without a certificate, each new build has to be allowed again in System Settings.
  local rev; rev="$(git rev-parse HEAD)"
  if [ -d "$APP" ] && [ "$(cat build/.installed 2>/dev/null)" = "$rev" ]; then
    step "The app is already up to date"
  else
    step "Building the app"
    local updating=0; [ -d "$APP" ] && updating=1
    scripts/build_app.sh
    echo "$rev" > build/.installed
    if [ "$updating" = 1 ] && codesign -dv "$APP" 2>&1 | grep -q "Signature=adhoc"; then
      # macOS ties the permission to the old build: clear it so that it can be granted again
      tccutil reset Accessibility "$(defaults read "$APP/Contents/Info" CFBundleIdentifier)" >/dev/null 2>&1 || true
    fi
  fi
  open "$APP"

  cat <<'DONE'

✅ SpeakAI is installed. Look for its icon in the menu bar.

  1. Turn SpeakAI on in System Settings › Privacy & Security › Accessibility.
  2. Click in a text field, press F18, speak in English, press F18 again.
     F19 dictates in French, F17 reads the selected text aloud.

  On a MacBook, there are no F17-F19 keys: choose your own in the menu-bar icon › Settings.
DONE
}

main "$@"
