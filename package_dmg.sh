#!/bin/sh
# Packages a distributable Universal macOS disk image (.dmg) in dist/.
# Usage: ./package_dmg.sh [version]
set -e
cd "$(dirname "$0")"

VERSION="${1:-${APP_VERSION:-1.1.0}}"
./build.sh --release --version "$VERSION"

STAGE="/tmp/touchbar-agents-dmg-stage-$$"
trap 'rm -rf "$STAGE"' EXIT
rm -rf "$STAGE"
mkdir -p "$STAGE" dist

ditto "build/TouchBar Agents.app" "$STAGE/TouchBar Agents.app"
ln -s /Applications "$STAGE/Applications"

cat > "$STAGE/First Launch.txt" <<'TXT'
TouchBar Agents — Quick Install
===============================

1. Drag "TouchBar Agents.app" onto the "Applications" folder.
2. Launch TouchBar Agents from Applications or Spotlight (Cmd+Space).
   - It automatically configures Codex CLI and Claude Code hooks on first run.
   - Antigravity works automatically with no hook setup needed.
   - Toggle "Start at Login" directly from the TouchBar Agents menu bar icon.

Note about macOS Gatekeeper (unsigned open-source build):
Because this open-source build is distributed without a paid Apple Developer ID
certificate, macOS may block opening it after downloading from a browser.
To allow it once:
  Option A: Open System Settings -> Privacy & Security -> click "Open Anyway"
  Option B: Run in Terminal:
            xattr -d com.apple.quarantine "/Applications/TouchBar Agents.app"
TXT

DMG="dist/TouchBar-Agents-${VERSION}-universal.dmg"
rm -f "$DMG"
hdiutil create \
  -volname "TouchBar Agents" \
  -srcfolder "$STAGE" \
  -ov \
  -format UDZO \
  "$DMG"

echo ""
echo "Packaged: $DMG"
shasum -a 256 "$DMG"
