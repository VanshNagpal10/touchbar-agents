#!/bin/sh
# Captures Claude Code status line payloads (plan rate limits, context window size)
# so the Touch Bar Session Details view can display them cleanly.
dir="$HOME/.claude/claudebar/status"
mkdir -p "$dir" 2>/dev/null
input=$(cat)
sid=$(printf '%s' "$input" | plutil -extract session_id raw -o - - 2>/dev/null || true)
case "$sid" in *"Could not extract"*|"") sid=default ;; esac
sid=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-')
printf '%s' "$input" > "$dir/$sid.tmp" && mv -f "$dir/$sid.tmp" "$dir/$sid.json"
exit 0
