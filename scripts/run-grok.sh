#!/usr/bin/env bash
# run-grok.sh — launch a non-interactive Grok run with logging, real sandbox
# enforcement, and resume support.
#
# Usage:
#   run-grok.sh [-C dir] [-m model] [-e effort] [-s sandbox] [-l label]
#               [--resume <session-id>] [--max-turns N] [--best-of-n N]
#               [--check] [--no-sandbox] [--allow RULE] [--deny RULE]
#               <prompt | ->
#
# The prompt is a single argument, or "-" to read it from stdin (preferred for
# multi-line briefs). Prints RUN_DIR=<dir> on stdout; artifacts land there:
#   prompt.md  events.jsonl  last_message.txt  stderr.log  session_id  meta.json
#
# WHY THE PTY: grok applies its --sandbox via Landlock, which needs to open
# /dev/tty. Launched from an agent or CI there is no controlling terminal, so
# the profile fails to apply and grok CONTINUES UNSANDBOXED (logged to
# ~/.grok/sandbox-events.jsonl as ApplyFailed, but nothing fails loudly). We
# therefore run grok under a PTY so the sandbox is actually enforced, and we
# verify enforcement after the run rather than trusting it.
set -euo pipefail

MODEL="${GROK_ROUTER_MODEL:-}"
EFFORT="${GROK_ROUTER_EFFORT:-high}"
SANDBOX="${GROK_ROUTER_SANDBOX:-workspace}"
WORKDIR="$PWD"
LABEL="run"
RESUME=""
MAX_TURNS=""
BEST_OF=""
CHECK=0
USE_SANDBOX=1
USE_PTY=1
declare -a RULES=()

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }
die() { echo "run-grok.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    -C|--cd)       WORKDIR="$2"; shift 2 ;;
    -m|--model)    MODEL="$2"; shift 2 ;;
    -e|--effort)   EFFORT="$2"; shift 2 ;;
    -s|--sandbox)  SANDBOX="$2"; shift 2 ;;
    -l|--label)    LABEL="$2"; shift 2 ;;
    --resume)      RESUME="$2"; shift 2 ;;
    --max-turns)   MAX_TURNS="$2"; shift 2 ;;
    --best-of-n)   BEST_OF="$2"; shift 2 ;;
    --check)       CHECK=1; shift ;;
    --allow)       RULES+=(--allow "$2"); shift 2 ;;
    --deny)        RULES+=(--deny "$2"); shift 2 ;;
    --no-sandbox)  USE_SANDBOX=0; shift ;;
    --no-pty)      USE_PTY=0; shift ;;
    -h|--help)     usage; exit 0 ;;
    --)            shift; break ;;
    -)             break ;;
    -*)            echo "run-grok.sh: unknown flag: $1" >&2; usage >&2; exit 2 ;;
    *)             break ;;
  esac
done

[[ $# -ge 1 ]] || die "missing prompt (use '-' for stdin)"
command -v grok >/dev/null || die "grok CLI not found — see https://grok.com/cli"
[[ -d "$WORKDIR" ]] || die "working directory does not exist: $WORKDIR"

RUNS_ROOT="${GROK_ROUTER_RUNS:-${TMPDIR:-/tmp}/grok-router}"
RUN_DIR="$RUNS_ROOT/$(date +%Y%m%d-%H%M%S)-${LABEL}-$$"
mkdir -p "$RUN_DIR"

if [[ "$1" == "-" ]]; then cat > "$RUN_DIR/prompt.md"; else printf '%s\n' "$1" > "$RUN_DIR/prompt.md"; fi
[[ -s "$RUN_DIR/prompt.md" ]] || die "empty prompt"

# Pre-generate the session id so the caller can resume without parsing events.
# -s creates a NEW session and errors if the id exists; --resume continues one.
if [[ -n "$RESUME" ]]; then
  SESSION_ID="$RESUME"
  session_args=(--resume "$SESSION_ID")
else
  if [[ -r /proc/sys/kernel/random/uuid ]]; then SESSION_ID="$(cat /proc/sys/kernel/random/uuid)"
  elif command -v uuidgen >/dev/null; then SESSION_ID="$(uuidgen | tr '[:upper:]' '[:lower:]')"
  else die "cannot generate a UUID (need uuidgen or /proc/sys/kernel/random/uuid)"; fi
  session_args=(-s "$SESSION_ID")
fi
printf '%s\n' "$SESSION_ID" > "$RUN_DIR/session_id"

args=(grok
  --prompt-file "$RUN_DIR/prompt.md"
  --output-format streaming-json
  --cwd "$WORKDIR"
  --permission-mode bypassPermissions
  --effort "$EFFORT"
  "${session_args[@]}"
)
[[ -n "$MODEL" ]]     && args+=(-m "$MODEL")
[[ -n "$MAX_TURNS" ]] && args+=(--max-turns "$MAX_TURNS")
[[ -n "$BEST_OF" ]]   && args+=(--best-of-n "$BEST_OF")
[[ $CHECK -eq 1 ]]    && args+=(--check)
[[ $USE_SANDBOX -eq 1 ]] && args+=(--sandbox "$SANDBOX")
[[ ${#RULES[@]} -gt 0 ]] && args+=("${RULES[@]}")

echo "RUN_DIR=$RUN_DIR"
echo "model=${MODEL:-<grok default>} effort=$EFFORT sandbox=$([[ $USE_SANDBOX -eq 1 ]] && echo "$SANDBOX" || echo off) workdir=$WORKDIR${RESUME:+ resume=$RESUME}"

SB_LOG="${HOME}/.grok/sandbox-events.jsonl"
sb_before=0
[[ -f "$SB_LOG" ]] && sb_before=$(wc -l < "$SB_LOG")

# Run under a PTY so Landlock can apply (see WHY THE PTY above). stderr is
# redirected inside the PTY command so it never contaminates the JSON stream.
cmd_str="$(printf '%q ' "${args[@]}")2> $(printf '%q' "$RUN_DIR/stderr.log")"
set +e
if [[ $USE_PTY -eq 1 ]] && command -v script >/dev/null; then
  if script --version 2>/dev/null | grep -q util-linux; then
    script -qec "$cmd_str" /dev/null > "$RUN_DIR/raw.log"     # util-linux
  else
    script -q /dev/null /bin/bash -c "$cmd_str" > "$RUN_DIR/raw.log"  # BSD/macOS
  fi
else
  /bin/bash -c "$cmd_str" > "$RUN_DIR/raw.log"
fi
status=$?
set -e

# A PTY turns \n into \r\n; strip CR and keep only JSON lines.
tr -d '\r' < "$RUN_DIR/raw.log" | grep '^{' > "$RUN_DIR/events.jsonl" || true

# Reconstruct the final assistant message from the streamed text chunks.
if command -v jq >/dev/null; then
  jq -j 'select(.type=="text") | .data' "$RUN_DIR/events.jsonl" > "$RUN_DIR/last_message.txt" 2>/dev/null || true
  jq -c 'select(.type=="end")' "$RUN_DIR/events.jsonl" 2>/dev/null | tail -1 > "$RUN_DIR/meta.json" || true
fi

# Verify the sandbox actually engaged instead of assuming it did.
sandbox_state="off"
if [[ $USE_SANDBOX -eq 1 ]]; then
  sandbox_state="unknown"
  if [[ -f "$SB_LOG" ]]; then
    new_events=$(tail -n +$((sb_before + 1)) "$SB_LOG" 2>/dev/null || true)
    if grep -q '"event_type":"ApplyFailed"' <<< "$new_events"; then sandbox_state="NOT ENFORCED"
    elif grep -q '"event_type":"ProfileApplied"' <<< "$new_events"; then sandbox_state="enforced"; fi
  fi
fi

echo "exit_code=$status"
echo "session_id=$SESSION_ID"
echo "sandbox=$sandbox_state"
[[ "$sandbox_state" == "NOT ENFORCED" ]] && \
  echo "WARNING: grok ran WITHOUT sandbox enforcement — its writes were not confined to $WORKDIR" >&2
if [[ -s "$RUN_DIR/last_message.txt" ]]; then
  echo "--- last message ---"
  cat "$RUN_DIR/last_message.txt"
else
  echo "--- no final message; stderr tail ---"
  tail -20 "$RUN_DIR/stderr.log" 2>/dev/null || true
fi
exit "$status"
