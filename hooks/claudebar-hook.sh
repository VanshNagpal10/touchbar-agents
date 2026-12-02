#!/bin/sh
# Touchbar Claude/Codex unified hook: records what each Claude Code session is doing.
# Usage (from Claude Code hooks): claudebar-hook.sh idle|working|waiting|waiting-prompt|done|end [fallback_tool]
# Writes ~/.claude/claudebar/sessions/<session_id> line 1: state since workStart updated tool
# Writes ~/.claude/claudebar/sessions/<session_id> line 2: optional human tool detail
# Must stay silent on stdout unless returning structured PermissionRequest JSON.

state="$1"
fallback_tool="${2:-}"
base_dir="$HOME/.claude/claudebar"
dir="$base_dir/sessions"
pending_dir="$base_dir/pending"
decision_dir="$base_dir/decisions"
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

tool_detail=""
if [ -n "$tool" ]; then
  f_path=$(field tool_input.file_path)
  [ -z "$f_path" ] && f_path=$(field tool_input.path)
  f_cmd=$(field tool_input.command)
  f_pat=$(field tool_input.pattern)

  case "$tool" in
    Edit|MultiEdit|Write|NotebookEdit)
      [ -n "$f_path" ] && tool_detail="Editing ${f_path##*/}"
      ;;
    Read)
      [ -n "$f_path" ] && tool_detail="Reading ${f_path##*/}"
      ;;
    Bash)
      if [ -n "$f_cmd" ]; then
        set -- $f_cmd
        if [ "$1" = "cd" ] && [ "$3" = "&&" ]; then shift 3; fi
        b="${1##*/}"
        a="$2"
        case "$a" in -*|"&&"|"||"|"|"|";"|"") tool_detail="Running $b" ;; *) tool_detail="Running $b ${a##*/}" ;; esac
      fi
      ;;
    Grep|Glob)
      [ -n "$f_pat" ] && tool_detail="Searching $f_pat"
      ;;
  esac
  tool_detail=$(printf '%s' "$tool_detail" | tr -d '\r\n' | cut -c 1-42)
fi

meta="$base_dir/meta"
transcript=$(field transcript_path)
cwd=$(field cwd)

if [ "$state" = "end" ]; then
  rm -f "$f" "$meta/$sid" "$pending_dir/$sid" "$decision_dir/$sid"
  exit 0
fi

if [ -n "$transcript" ]; then
  mkdir -p "$meta" 2>/dev/null
  app=""; chain=""
  if [ -f "$meta/$sid" ]; then
    app=$(sed -n 3p "$meta/$sid")
    chain=$(sed -n 4p "$meta/$sid")
  fi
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
  project=${cwd##*/}; branch=""
  if [ -n "$cwd" ]; then
    { read -r top; read -r common; read -r ref; } <<GIT
$(unset GIT_DIR GIT_WORK_TREE; git -C "$cwd" rev-parse --show-toplevel --git-common-dir --symbolic-full-name HEAD 2>/dev/null)
GIT
    case "$top" in /*) project=${top##*/} ;; esac
    case "$common" in /*/.git) common=${common%/.git}; project=${common##*/} ;; esac
    case "$ref" in refs/heads/*) branch=${ref#refs/heads/} ;; esac
  fi
  printf '%s\n%s\n%s\n%s\n%s\n%s\n' "$transcript" "$cwd" "$app" "$chain" "$project" "$branch" > "$meta/$sid.tmp" && mv -f "$meta/$sid.tmp" "$meta/$sid"
fi

norm_state="$state"
interactive_wait=0
if [ "$state" = "waiting-prompt" ]; then
  norm_state="waiting"
  interactive_wait=1
fi

now=$(date +%s)
pstate=""; psince=$now; pwork=$now
if [ -f "$f" ]; then
  read -r pstate psince pwork _rest < "$f"
fi

since=$now; work=$now
case "$norm_state" in
  working)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "working" ] && since=$psince
    rm -f "$pending_dir/$sid" "$decision_dir/$sid"
    ;;
  waiting|done)
    if [ "$pstate" = "working" ] || [ "$pstate" = "waiting" ]; then work=$pwork; fi
    [ "$pstate" = "$norm_state" ] && since=$psince
    [ "$norm_state" = "done" ] && rm -f "$pending_dir/$sid" "$decision_dir/$sid"
    ;;
  idle)
    rm -f "$pending_dir/$sid" "$decision_dir/$sid"
    ;;
esac

printf '%s %s %s %s %s\n%s\n' "$norm_state" "$since" "$work" "$now" "$tool" "$tool_detail" > "$f.tmp" && mv -f "$f.tmp" "$f"

if [ "$norm_state" = "waiting" ]; then
  mkdir -p "$pending_dir" "$decision_dir" 2>/dev/null
  rm -f "$decision_dir/$sid"
  printf '%s\n%s\n%s\n' "$$" "$tool" "$tool_detail" > "$pending_dir/$sid.tmp" && mv -f "$pending_dir/$sid.tmp" "$pending_dir/$sid"

  if [ "$interactive_wait" -eq 1 ]; then
    waited=0
    while [ "$waited" -lt 360 ]; do
      if [ -f "$decision_dir/$sid" ]; then
        dec=$(tr -d ' \r\n' < "$decision_dir/$sid" 2>/dev/null)
        rm -f "$pending_dir/$sid" "$decision_dir/$sid"
        if [ "$dec" = "allow" ]; then
          now2=$(date +%s)
          printf 'working %s %s %s %s\n%s\n' "$now2" "$work" "$now2" "$tool" "$tool_detail" > "$f.tmp" && mv -f "$f.tmp" "$f"
          printf '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}\n'
          exit 0
        elif [ "$dec" = "deny" ]; then
          now2=$(date +%s)
          printf 'idle %s %s %s\n' "$now2" "$now2" "$now2" > "$f.tmp" && mv -f "$f.tmp" "$f"
          printf '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied from Touch Bar"}}}\n'
          exit 0
        elif [ "$dec" = "open" ]; then
          exit 0
        fi
      fi
      if [ ! -f "$pending_dir/$sid" ]; then
        exit 0
      fi
      sleep 0.15
      waited=$((waited + 1))
    done
    rm -f "$pending_dir/$sid"
  fi
fi

exit 0
