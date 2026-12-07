#!/bin/sh
# Builds TouchBar Agents, installs it to /Applications, installs & trusts CLI hooks, and launches it.
#   ./install.sh            build + install to /Applications + hooks + launch
#   ./install.sh --login    also start TouchBar Agents automatically when you log in
#   ./install.sh --uninstall
set -e
cd "$(dirname "$0")"

HOOK_DIR="$HOME/.codex/codexbar"
HOOKS_JSON="$HOME/.codex/hooks.json"
CONFIG_TOML="$HOME/.codex/config.toml"
AGENT="$HOME/Library/LaunchAgents/com.touchbaragents.app.plist"
LEGACY_AGENT="$HOME/Library/LaunchAgents/com.touchbarcodex.app.plist"

if [ -w "/Applications" ]; then
  DEST_APP="/Applications/TouchBar Agents.app"
else
  mkdir -p "$HOME/Applications"
  DEST_APP="$HOME/Applications/TouchBar Agents.app"
fi

codex_bin() {
  for cand in \
    "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" \
    "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex" \
    "$(command -v codex 2>/dev/null || true)"; do
    if [ -n "$cand" ] && [ -x "$cand" ]; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

if [ "$1" = "--uninstall" ]; then
  if [ -f "$HOOKS_JSON" ]; then
    python3 - "$HOOKS_JSON" <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p))
hooks = s.get("hooks", {})
for ev in list(hooks):
    hooks[ev] = [g for g in hooks[ev] if not any("codexbar-hook" in h.get("command", "") for h in g.get("hooks", []))]
    if not hooks[ev]:
        del hooks[ev]
if not hooks:
    s.pop("hooks", None)
json.dump(s, open(p, "w"), indent=2)
PY
  fi
  launchctl unload "$AGENT" 2>/dev/null || true
  launchctl unload "$LEGACY_AGENT" 2>/dev/null || true
  rm -f "$AGENT" "$LEGACY_AGENT"
  pkill -x TouchBarAgents 2>/dev/null || true
  pkill -x TouchbarCodex 2>/dev/null || true
  rm -rf "$HOOK_DIR" "/Applications/TouchBar Agents.app" "$HOME/Applications/TouchBar Agents.app" "/Applications/Touchbar Codex.app"
  echo "TouchBar Agents removed."
  exit 0
fi

./build.sh
mkdir -p "$HOOK_DIR" "$HOME/.codex"
cp hooks/codexbar-hook.sh "$HOOK_DIR/codexbar-hook.sh"
chmod +x "$HOOK_DIR/codexbar-hook.sh"

[ -f "$HOOKS_JSON" ] && cp "$HOOKS_JSON" "$HOOKS_JSON.codexbar-backup"
python3 - "$HOOKS_JSON" <<'PY'
import json, os, sys
p = sys.argv[1]
s = json.load(open(p)) if os.path.exists(p) else {}
cmd = lambda st: '"$HOME/.codex/codexbar/codexbar-hook.sh" ' + st
wanted = [
    ("SessionStart", "idle"),
    ("UserPromptSubmit", "working"),
    ("PreToolUse", "working"),
    ("PostToolUse", "working"),
    ("PermissionRequest", "waiting-prompt", 60),
    ("PreCompact", "working Compacting", 5),
    ("PostCompact", "working", 5),
    ("Stop", "done", 5),
    ("Interrupt", "idle", 5),
    ("SessionEnd", "end", 5),
]
hooks = s.setdefault("hooks", {})
for item in wanted:
    ev, st = item[0], item[1]
    to = item[2] if len(item) > 2 else 5
    groups = [g for g in hooks.get(ev, []) if not any("codexbar-hook" in h.get("command", "") for h in g.get("hooks", []))]
    groups.append({"hooks": [{"type": "command", "command": cmd(st), "timeout": to}]})
    hooks[ev] = groups
json.dump(s, open(p, "w"), indent=2)
print("Hooks installed in", p)
PY

BIN=$(codex_bin || true)
if [ -n "$BIN" ]; then
  [ -f "$CONFIG_TOML" ] && cp "$CONFIG_TOML" "$CONFIG_TOML.codexbar-backup"
  python3 - "$BIN" <<'PY'
import json, subprocess, sys
bin_path = sys.argv[1]
p = subprocess.Popen([bin_path, "app-server"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
def send(obj):
    p.stdin.write(json.dumps(obj) + "\n")
    p.stdin.flush()
def wait_id(rid):
    while True:
        line = p.stdout.readline()
        if not line: return None
        try:
            obj = json.loads(line)
        except Exception:
            continue
        if obj.get("id") == rid:
            return obj

send({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"clientInfo": {"name": "touchbar-agents-installer", "version": "1.1.0"}, "capabilities": {"experimentalApi": True}}})
wait_id(1)
send({"jsonrpc": "2.0", "method": "initialized"})
send({"jsonrpc": "2.0", "id": 2, "method": "hooks/list", "params": {}})
res = wait_id(2) or {}
groups = (res.get("result") or {}).get("data") or []
edits = []
seen = set()
for grp in groups:
    for h in grp.get("hooks", []):
        key = h.get("key")
        if key and key not in seen and "codexbar-hook" in (h.get("command") or "") and h.get("trustStatus") != "trusted":
            seen.add(key)
            edits.append({
                "keyPath": f'hooks.state."{key}"',
                "value": {"enabled": True, "trusted_hash": h["currentHash"]},
                "mergeStrategy": "upsert"
            })
if edits:
    send({"jsonrpc": "2.0", "id": 3, "method": "config/batchWrite", "params": {"edits": edits}})
    wait_id(3)
    print(f"Trusted {len(edits)} TouchBar Agents Codex hooks in config.toml")
else:
    print("All TouchBar Agents Codex hooks already trusted.")
p.terminate()
PY
fi

if [ -d "$HOME/.claude" ] || command -v claude >/dev/null 2>&1; then
  CLAUDE_HOOK_DIR="$HOME/.claude/claudebar"
  CLAUDE_SETTINGS="$HOME/.claude/settings.json"
  mkdir -p "$CLAUDE_HOOK_DIR" "$HOME/.claude"
  cp hooks/claudebar-hook.sh "$CLAUDE_HOOK_DIR/claudebar-hook.sh"
  cp hooks/claudebar-statusline.sh "$CLAUDE_HOOK_DIR/claudebar-statusline.sh"
  chmod +x "$CLAUDE_HOOK_DIR/claudebar-hook.sh" "$CLAUDE_HOOK_DIR/claudebar-statusline.sh"
  [ -f "$CLAUDE_SETTINGS" ] && cp "$CLAUDE_SETTINGS" "$CLAUDE_SETTINGS.claudebar-backup"
  python3 - "$CLAUDE_SETTINGS" <<'PY'
import json, os, sys
p = sys.argv[1]
s = json.load(open(p)) if os.path.exists(p) else {}
cmd = lambda st: '"$HOME/.claude/claudebar/claudebar-hook.sh" ' + st
wanted = [
    ("SessionStart", "idle", None, 5),
    ("UserPromptSubmit", "working", None, 5),
    ("PreToolUse", "working", "*", 5),
    ("PostToolUse", "working", "*", 5),
    ("PermissionRequest", "waiting-prompt", "*", 60),
    ("PreCompact", "working Compacting", None, 5),
    ("Stop", "done", None, 5),
    ("SessionEnd", "end", None, 5),
]
hooks = s.setdefault("hooks", {})
for ev, st, matcher, to in wanted:
    groups = [g for g in hooks.get(ev, []) if not any("claudebar-hook" in h.get("command", "") for h in g.get("hooks", []))]
    entry = {"hooks": [{"type": "command", "command": cmd(st), "timeout": to}]}
    if matcher:
        entry["matcher"] = matcher
    groups.append(entry)
    hooks[ev] = groups
if "statusLine" not in s:
    s["statusLine"] = {"type": "command", "command": '"$HOME/.claude/claudebar/claudebar-statusline.sh"'}
json.dump(s, open(p, "w"), indent=2)
print("Claude Code hooks updated in", p)
PY
fi

pkill -x TouchbarCodex 2>/dev/null || true
pkill -x TouchBarAgents 2>/dev/null || true
sleep 0.5

rm -rf "$DEST_APP" "/Applications/Touchbar Codex.app"
ditto "build/TouchBar Agents.app" "$DEST_APP"
xattr -dr com.apple.quarantine "$DEST_APP" 2>/dev/null || true
echo "Installed $DEST_APP"

launchctl unload "$LEGACY_AGENT" 2>/dev/null || true
rm -f "$LEGACY_AGENT"

if [ "$1" = "--login" ]; then
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.touchbaragents.app</string>
  <key>ProgramArguments</key><array><string>${DEST_APP}/Contents/MacOS/TouchBarAgents</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
  launchctl unload "$AGENT" 2>/dev/null || true
  launchctl load "$AGENT"
  echo "TouchBar Agents will start at login."
fi

open "$DEST_APP"
echo "TouchBar Agents is running from $DEST_APP. Look at your Touch Bar."
