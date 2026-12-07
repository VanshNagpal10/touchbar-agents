#!/bin/sh
# Builds build/TouchBar Agents.app
# Usage:
#   ./build.sh                 Universal binary (arm64 + x86_64)
#   ./build.sh --host-only     Faster build for current CPU only
#   ./build.sh --release       Skip bundling third-party ChatGPT/Codex spritesheets
#   ./build.sh --version X.Y.Z Override CFBundleShortVersionString
set -e
cd "$(dirname "$0")"

HOST_ONLY=0
RELEASE_MODE=0
VERSION="${APP_VERSION:-1.1.0}"
BUILD_NUM="${APP_BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --host-only) HOST_ONLY=1 ;;
    --release) RELEASE_MODE=1 ;;
    --version)
      shift
      VERSION="${1:-$VERSION}"
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
  shift
done

APP="build/TouchBar Agents.app"
rm -rf "$APP" "build/Touchbar Codex.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/hooks" "$APP/Contents/Resources/pets"

# Bundle CLI hook scripts inside the app so first launch sets up Codex/Claude automatically.
cp hooks/codexbar-hook.sh hooks/claudebar-hook.sh hooks/claudebar-statusline.sh "$APP/Contents/Resources/hooks/"
chmod 755 "$APP/Contents/Resources/hooks/"*.sh

if [ -f "assets/AppIcon.icns" ]; then
  cp "assets/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

# For local installs, optionally mirror Codex pet spritesheets; release DMGs stay self-contained
# and extract locally from installed ChatGPT.app / Codex.app on the user's Mac at runtime.
if [ "$RELEASE_MODE" -eq 0 ]; then
  ASAR_CANDIDATES="
/Applications/ChatGPT.app/Contents/Resources/webview.asar
/Applications/ChatGPT.app/Contents/Resources/app.asar
/Applications/Codex.app/Contents/Resources/webview.asar
/Applications/Codex.app/Contents/Resources/app.asar
"
  for asar in $ASAR_CANDIDATES; do
    if [ -f "$asar" ]; then
      python3 - "$asar" "$APP/Contents/Resources/pets" <<'PY'
import json, os, struct, sys
asar_path, out_dir = sys.argv[1], sys.argv[2]
with open(asar_path, "rb") as f:
    f.seek(4)
    header_size = struct.unpack("<I", f.read(4))[0]
    base = 8 + header_size
    f.seek(12)
    json_len = struct.unpack("<I", f.read(4))[0]
    hdr = json.loads(f.read(json_len).decode("utf-8", "ignore"))
    assets = hdr.get("files", {}).get("webview", {}).get("files", {}).get("assets", {}).get("files", {})
    best = {}
    for name, node in assets.items():
        if "-spritesheet-" in name and name.endswith(".webp") and "offset" in node and "size" in node:
            pet_id = name.split("-spritesheet-")[0]
            sz = int(node["size"])
            if pet_id not in best or sz > best[pet_id][0]:
                best[pet_id] = (sz, int(node["offset"]))
    for pet_id, (sz, off) in sorted(best.items()):
        f.seek(base + off)
        with open(os.path.join(out_dir, f"{pet_id}.webp"), "wb") as out:
            out.write(f.read(sz))
    print(f"Bundled {len(best)} Codex pet spritesheets from {asar_path}")
PY
      break
    fi
  done
fi

FRAMEWORKS="-framework Cocoa -framework QuartzCore -framework ImageIO -framework UserNotifications -framework ServiceManagement -lsqlite3"
MOD_CACHE="/tmp/touchbar-agents-module-cache"
OUT_BIN="$APP/Contents/MacOS/TouchBarAgents"

if [ "$HOST_ONLY" -eq 1 ]; then
  HOST_ARCH="$(uname -m)"
  swiftc -O -target "${HOST_ARCH}-apple-macosx11.0" -module-cache-path "$MOD_CACHE" -o "$OUT_BIN" Sources/*.swift $FRAMEWORKS
else
  BIN_ARM="/tmp/TouchBarAgents-arm64-$$"
  BIN_X64="/tmp/TouchBarAgents-x86_64-$$"
  trap 'rm -f "$BIN_ARM" "$BIN_X64"' EXIT
  swiftc -O -target arm64-apple-macosx11.0 -module-cache-path "$MOD_CACHE" -o "$BIN_ARM" Sources/*.swift $FRAMEWORKS
  swiftc -O -target x86_64-apple-macosx11.0 -module-cache-path "$MOD_CACHE" -o "$BIN_X64" Sources/*.swift $FRAMEWORKS
  lipo -create -output "$OUT_BIN" "$BIN_ARM" "$BIN_X64"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TouchBar Agents</string>
  <key>CFBundleDisplayName</key><string>TouchBar Agents</string>
  <key>CFBundleIdentifier</key><string>com.touchbaragents.app</string>
  <key>CFBundleExecutable</key><string>TouchBarAgents</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundleVersion</key><string>${BUILD_NUM}</string>
  <key>NSHumanReadableCopyright</key><string>MIT License</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
</dict></plist>
PLIST

xattr -cr "$APP" 2>/dev/null || true
SIGN_ID="${CODESIGN_IDENTITY:--}"
if [ "$SIGN_ID" = "-" ]; then
  codesign --force --deep --sign - "$APP"
else
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$APP"
fi

echo "Built $APP (v${VERSION}, build ${BUILD_NUM})"
