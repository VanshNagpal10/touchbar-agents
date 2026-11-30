#!/bin/sh
# Touchbar Codex hook: records what each Codex CLI / Desktop session is doing.
# Usage (from Codex hooks.json): codexbar-hook.sh idle|working|waiting|done|end [fallback_tool]
# Writes ~/.codex/codexbar/sessions/<session_id> as: state since workStart updated tool
# Writes ~/.codex/codexbar/meta/<session_id> as 7 lines: transcript cwd app chain project branch model
# Must stay silent on stdout (UserPromptSubmit / SessionStart stdout can be injected into context).

state="$1"
fallback_tool="${2:-}"
dir="$HOME/.codex/codexbar/sessions"
mkdir -p "$dir" 2>/dev/null

input=$(cat)
field() {
  out=$(printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null) || return 0
  case "$out" in
    "<stdin>:"*|*"Could not extract"*|*"cannot be extracted"*) return 0 ;;
  esac
  printf '%s' "$out"
}

sid=$(field session_id)
tool=$(field tool_name)
[ -z "$tool" ] && tool="$fallback_tool"
tool=$(printf '%s' "$tool" | tr -cd 'A-Za-z0-9_.-')
[ -z "$sid" ] && sid=default
sid=$(printf '%s' "$sid" | tr -cd 'A-Za-z0-9_-')
f="$dir/$sid"

meta="$HOME/.codex/codexbar/meta"
transcript=$(field transcript_path)
cwd=$(field cwd)
model=$(field model)

if [ "$state" = "end" ]; then
  rm -f "$f" "$meta/$sid"
  exit 0
fi

if [ -n "$cwd" ] || [ -n "$transcript" ] || [ -n "$model" ]; then
  mkdir -p "$meta" 2>/dev/null
  prev_transcript=""; prev_cwd=""; app=""; chain=""; project=""; branch=""; prev_model=""
  if [ -f "$meta/$sid" ]; then
    prev_transcript=$(sed -n 1p "$meta/$sid")
    prev_cwd=$(sed -n 2p "$meta/$sid")
    app=$(sed -n 3p "$meta/$sid")
    chain=$(sed -n 4p "$meta/$sid")
    project=$(sed -n 5p "$meta/$sid")
    branch=$(sed -n 6p "$meta/$sid")
    prev_model=$(sed -n 7p "$meta/$sid")
  fi
  [ -z "$transcript" ] && transcript="$prev_transcript"
  [ -z "$cwd" ] && cwd="$prev_cwd"
  [ -z "$model" ] && model="$prev_model"

  # Ancestor app + PIDs, captured once per session so tapping the bar focuses the right window.
  if [ -z "$chain" ]; then
    app=$(printf '%s' "${__CFBundleIdentifier:-}" | tr -cd 'A-Za-z0-9._-')
    p=$PPID; i=0
    while [ -n "$p" ] && [ "$p" -gt 1 ] 2>/dev/null && [ $i -lt 15 ]; do
      chain="$chain $p"
      p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
      i=$((i + 1))
    done
    chain=${chain# }
  fi

  # Resolve project + git branch inside the hook context (which already has folder access).
  if [ -n "$cwd" ]; then
    project=${cwd##*/}
    branch=""
    git_out=$(unset GIT_DIR GIT_WORK_TREE; git -C "$cwd" rev-parse --show-toplevel --git-common-dir --symbolic-full-name HEAD 2>/dev/null || true)
    if [ -n "$git_out" ]; then
      top=$(printf '%s\n' "$git_out" | sed -n 1p)
      common=$(printf '%s\n' "$git_out" | sed -n 2p)
      ref=$(printf '%s\n' "$git_out" | sed -n 3p)
      case "$top" in /*) project=${top##*/} ;; esac
      case "$common" in /*/.git) common=${common%/.git}; project=${common##*/} ;; esac
      case "$ref" in refs/heads/*) branch=${ref#refs/heads/} ;; esac
    fi
  fi

  printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n' \
    "$transcript" "$cwd" "$app" "$chain" "$project" "$branch" "$model" > "$meta/$sid.tmp" && mv -f "$meta/$sid.tmp" "$meta/$sid"
fi

now=$(date +%s)
pstate=""; psince=$now; pwork=$now
if [ -f "$f" ]; then
  read -r pstate psince pwork _rest < "$f"
fi

since=$now; work=$now
case "$state" in
  working)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "working" ] && since=$psince
    ;;
  waiting|done)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "$state" ] && since=$psince
    ;;
esac

printf '%s %s %s %s %s\n' "$state" "$since" "$work" "$now" "$tool" > "$f.tmp" && mv -f "$f.tmp" "$f"
exit 0
