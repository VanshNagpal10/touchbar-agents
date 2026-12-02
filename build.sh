#!/bin/sh
# Builds build/TouchBar Agents.app
set -e
cd "$(dirname "$0")"
APP="build/TouchBar Agents.app"
rm -rf "$APP" "build/Touchbar Codex.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/pets"

# Extract official Codex pet spritesheets from the installed Codex/ChatGPT app if present.
ASAR_CANDIDATES="/Applications/ChatGPT.app/Contents/Resources/app.asar /Applications/Codex.app/Contents/Resources/app.asar"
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
    count = 0
    for name, node in sorted(assets.items()):
        if "-spritesheet-" in name and name.endswith(".webp") and "offset" in node and "size" in node:
            pet_id = name.split("-spritesheet-")[0]
            f.seek(base + int(node["offset"]))
            with open(os.path.join(out_dir, f"{pet_id}.webp"), "wb") as out:
                out.write(f.read(int(node["size"])))
            count += 1
    print(f"Bundled {count} Codex pet spritesheets from {asar_path}")
PY
    break
  fi
done

swiftc -O -module-cache-path /tmp/touchbar-agents-module-cache -o "$APP/Contents/MacOS/TouchBarAgents" Sources/*.swift -framework Cocoa -framework QuartzCore -framework ImageIO -framework UserNotifications -lsqlite3
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>TouchBar Agents</string>
  <key>CFBundleDisplayName</key><string>TouchBar Agents</string>
  <key>CFBundleIdentifier</key><string>com.touchbaragents.app</string>
  <key>CFBundleExecutable</key><string>TouchBarAgents</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>11.0</string>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
