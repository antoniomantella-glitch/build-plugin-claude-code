#!/bin/bash
# run-codex.sh: launch one codex run with the trust pre-flight and watchdog built in; exit once.
#
# Usage:
#   run-codex.sh --tag <tag> --brief </abs/brief.md> --model <slug> --effort <effort> [--readonly]
#                [--read </abs/file>]... [--prompt "<text>"] [--dir </abs/project>]
#                [--backstop 7200] [--freeze-limit 1200] [--wait-limit 5400]
#   run-codex.sh --attach <tag> [--dir </abs/project>]     # watch a run whose launcher was killed
#
# Writes <dir>/.build/runs/<tag>.jsonl (event log), <tag>.last.md (final message), <tag>.pid, and
# <tag>.exit (the engine's wait status, written by its supervisor when it exits).
# Exit codes: 0 final message present, 2 finished with no final message (salvage printed),
# 4 frozen and killed (salvage printed), 5 launch failed, 6 engine killed by SIGKILL (usually
# macOS memory pressure), 7 quota or rate limit, 8 still running at the wait limit (the engine
# keeps working: relaunch with --attach <tag>).
#
# Recipe notes, all load-bearing:
# - An untrusted project dir makes codex hang silently on a trust prompt; trust is per exact
#   path and not inherited, so ensure_codex_trust runs every time (no-op when already trusted).
# - -m and model_reasoning_effort are always explicit; otherwise codex inherits the global
#   config default, which is pinned for interactive use.
# - --json streams one event per step: the heartbeat the watchdog reads and a salvage trail.
# - -o writes the final message to a file for verbatim relay.
# - The engine runs fully detached under detach.pl (double fork, adopted by init). A harness that
#   stops this script kills its whole process tree, setsid children included (Claude Code does so
#   at a fixed 2h for any background command), so a plain setsid child died with it.
# - This script stops waiting on its own at --wait-limit (default 5400s, well under that 2h), exiting 8
#   with the engine still running, so the orchestrator re-attaches instead of being cut off.
# - The perl alarm is the oversized backstop for when this script itself dies. Never size it down.
# - Liveness and kills go by the captured PID, never by a process-table pattern.

set -u
TAG=""; BRIEF=""; MODEL=""; EFFORT=""; RO=0; PROMPT=""; DIR="$PWD"; BACKSTOP=7200; FREEZE_LIMIT=1200; WAIT_LIMIT=5400; ATTACH=""; SCRIPT_START=$(date +%s)
READS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) TAG="$2"; shift 2;;
    --brief) BRIEF="$2"; shift 2;;
    --model) MODEL="$2"; shift 2;;
    --effort) EFFORT="$2"; shift 2;;
    --readonly) RO=1; shift;;
    --read) READS+=("$2"); shift 2;;
    --prompt) PROMPT="$2"; shift 2;;
    --dir) DIR="$2"; shift 2;;
    --backstop) BACKSTOP="$2"; shift 2;;
    --wait-limit) WAIT_LIMIT="$2"; shift 2;;
    --freeze-limit) FREEZE_LIMIT="$2"; shift 2;;
    --attach) ATTACH="$2"; TAG="$2"; shift 2;;
    *) echo "unknown arg: $1" >&2; exit 5;;
  esac
done
cd "$DIR" || { echo "cannot cd to $DIR" >&2; exit 5; }
mkdir -p .build/runs
HERE="$(cd "$(dirname "$0")" && pwd)"
LOG=".build/runs/$TAG.jsonl"; PIDF=".build/runs/$TAG.pid"; LAST=".build/runs/$TAG.last.md"; EXITF=".build/runs/$TAG.exit"
# Liveness: the supervisor's private status file marks the engine as gone even if its pid is reused.
alive() { [ -n "${1:-}" ] && [ ! -e "$EXITF.$1" ] && kill -0 "$1" 2>/dev/null; }
past_deadline() { [ $(( $(date +%s) - SCRIPT_START )) -ge "$WAIT_LIMIT" ]; }
collect() {  # $1 = engine pid: publish its supervisor-written wait status as <tag>.exit
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do [ -s "$EXITF.$1" ] && break; sleep 1; done
  if [ -s "$EXITF.$1" ]; then cp "$EXITF.$1" "$EXITF"; else echo "unknown" > "$EXITF"; fi
}
OWN_PID=""   # the engine this script launched or attached to; only it may have its pid file removed
rm -f .build/stop-guard.count
CODEX_PID=""

finish() {  # print the final message or the salvage, and exit with the code the ladder reads
  python3 "$HERE/codex-report.py" "$LOG" "$LAST"
  [ -s "$LAST" ] && exit 0
  if [ "$(cat "$EXITF" 2>/dev/null)" = "137" ]; then echo "ENGINE KILLED (SIGKILL, status 137): usually macOS memory pressure"; exit 6; fi
  if python3 "$HERE/codex-report.py" --quota "$LOG" >/dev/null 2>&1; then echo "QUOTA OR RATE LIMIT: back off per the unattended contract"; exit 7; fi
  exit "${1:-2}"
}
# On any exit, remove the pid file only when it is ours and our engine is gone. A kill of this
# script, or a refused second launch, leaves a live engine and its pid file in place.
cleanup() { [ -n "$OWN_PID" ] && ! alive "$OWN_PID" && [ "$(cat "$PIDF" 2>/dev/null)" = "$OWN_PID" ] && rm -f "$PIDF"; }
trap cleanup EXIT
trap 'exit 130' INT TERM

if [ -n "$ATTACH" ]; then
  [ -f "$PIDF" ] || { echo "no pid file for $TAG"; [ -f "$LOG" ] && finish; exit 5; }
  CODEX_PID="$(cat "$PIDF")"; OWN_PID="$CODEX_PID"
  alive "$CODEX_PID" || { echo "engine for $TAG already exited"; collect "$CODEX_PID"; CODEX_PID=""; finish; }
  echo "attached to codex pid=$CODEX_PID log=$LOG"
else
  [ -n "$TAG" ] && [ -n "$BRIEF" ] && [ -n "$MODEL" ] && [ -n "$EFFORT" ] || { echo "need --tag, --brief, --model, --effort" >&2; exit 5; }
  [ -f "$BRIEF" ] || { echo "brief not found: $BRIEF" >&2; exit 5; }
  if [ -f "$PIDF" ] && alive "$(cat "$PIDF")"; then
    echo "engine for $TAG is still alive (pid $(cat "$PIDF")); use --attach $TAG, never a second launch" >&2; exit 5
  fi
  rm -f "$LAST" "$EXITF"

  ensure_codex_trust() {
    local dir="$1" cfg="$HOME/.codex/config.toml"
    local hdr="[projects.\"$dir\"]"
    [ -f "$cfg" ] || { printf '[projects."%s"]\ntrust_level = "trusted"\n' "$dir" > "$cfg"; echo "trust: new config"; return; }
    if awk -v h="$hdr" '$0==h{b=1;next} b&&/^\[/{b=0} b&&/trust_level[[:space:]]*=[[:space:]]*"trusted"/{f=1;exit} END{exit !f}' "$cfg"; then
      echo "trust: already trusted"; return
    fi
    if grep -qxF "$hdr" "$cfg"; then
      awk -v h="$hdr" '$0==h{b=1;print;next} b&&/^trust_level[[:space:]]*=/{print "trust_level = \"trusted\"";b=0;next} b&&/^\[/{b=0} {print}' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
      echo "trust: flipped to trusted"
    else
      printf '\n[projects."%s"]\ntrust_level = "trusted"\n' "$dir" >> "$cfg"
      echo "trust: appended"
    fi
  }
  ensure_codex_trust "$(pwd -P)"

  # Every --read file (a contract from the plugin) is copied INTO the project so the engine never
  # reads outside its workspace, and the copy pins the exact contract text this run used.
  mkdir -p .build/contracts
  LOCAL_READS=()
  for r in ${READS[@]+"${READS[@]}"}; do
    [ -f "$r" ] || { echo "read file not found: $r" >&2; exit 5; }
    cp "$r" ".build/contracts/$(basename "$r")"
    LOCAL_READS+=("$(pwd -P)/.build/contracts/$(basename "$r")")
  done
  if [ -z "$PROMPT" ]; then
    PROMPT="Read, in this order:"
    for r in ${LOCAL_READS[@]+"${LOCAL_READS[@]}"}; do PROMPT="$PROMPT $r, then"; done
    PROMPT="$PROMPT $BRIEF. Then carry out the task the brief describes and produce the report it asks for."
  fi
  SANDBOX="workspace-write"; [ "$RO" -eq 1 ] && SANDBOX="read-only"
  # On Linux codex sandboxes commands with bubblewrap, which needs unprivileged user namespaces. A
  # container (Docker's default seccomp profile) denies them, so every command fails with "bwrap: No
  # permissions to create a new namespace". There the container is the sandbox: run codex without its
  # own, and keep read-only as the contract's report-only rule.
  SANDBOX_ARGS=(-s "$SANDBOX")
  if [ "$(uname -s)" = Linux ] && command -v unshare >/dev/null 2>&1 && ! unshare -U true 2>/dev/null; then
    SANDBOX_ARGS=(--dangerously-bypass-approvals-and-sandbox); SANDBOX="none (no user namespaces; $SANDBOX by contract)"
  fi
  GITCHK=(); git rev-parse --is-inside-work-tree >/dev/null 2>&1 || GITCHK=(--skip-git-repo-check)

  : > "$LOG"
  printf '%s\n' "$PROMPT" > ".build/runs/$TAG.prompt"
  perl "$HERE/detach.pl" "$PIDF" "$EXITF" "$BACKSTOP" \
    codex exec --json --color never "${SANDBOX_ARGS[@]}" ${GITCHK[@]+"${GITCHK[@]}"} \
    -m "$MODEL" -c model_reasoning_effort="$EFFORT" -o "$LAST" - < ".build/runs/$TAG.prompt" > "$LOG" 2>&1 \
    || { echo "launch failed" >&2; exit 5; }
  CODEX_PID="$(cat "$PIDF")"; OWN_PID="$CODEX_PID"
  echo "launched codex pid=$CODEX_PID log=$LOG model=$MODEL effort=$EFFORT sandbox=$SANDBOX"
fi

started=$(date +%s); sleep 10 & wait $!; frozen=0
while alive "$CODEX_PID"; do
  now=$(date +%s)
  if past_deadline; then
    echo "STILL RUNNING after ${WAIT_LIMIT}s: codex pid=$CODEX_PID keeps working; relaunch with --attach $TAG"; exit 8
  fi
  mt=$(stat -c %Y "$LOG" 2>/dev/null || stat -f %m "$LOG" 2>/dev/null || echo "$now")   # GNU first: GNU `stat -f` prints filesystem info
  [ -s "$LOG" ] || mt=$started
  # all live children (codex keeps MCP servers alive too, so never judge by the first child only)
  childcmd=""
  for c in $(pgrep -P "$CODEX_PID" 2>/dev/null); do childcmd="$childcmd"$'\n'"$(ps -o command= -p "$c" 2>/dev/null)"; done
  # a pager or credential prompt child is the classic wedge: kill now, never wait the window.
  # (git itself is NOT in this list: a healthy review runs git diff and git log constantly.)
  if echo "$childcmd" | grep -qE '(^|/| )(less|more|ssh|security)( |$)|gh auth'; then
    echo "WEDGE: pager or credential child ($childcmd); killing"
    kill "$CODEX_PID" 2>/dev/null; sleep 3; collect "$CODEX_PID"; CODEX_PID=""
    finish 4
  fi
  if [ $((now - mt)) -gt "$FREEZE_LIMIT" ]; then
    # a long test or build inside one tool call is silent; give a live test/build child more time once
    if [ "$frozen" -eq 0 ] && echo "$childcmd" | grep -qE 'vitest|jest|npm|pnpm|bun|tsc|next|python|pytest|cargo|go '; then
      frozen=1; echo "quiet ${FREEZE_LIMIT}s but a build/test child is live; allowing one more window"
      grace=$((WAIT_LIMIT - (now - SCRIPT_START))); [ "$grace" -gt "$FREEZE_LIMIT" ] && grace=$FREEZE_LIMIT
      [ "$grace" -gt 0 ] && { sleep "$grace" & wait $!; }   # never past the wait limit, checked at the loop top
      continue
    fi
    echo "FROZEN: no events for ${FREEZE_LIMIT}s and no live work child; killing"
    kill "$CODEX_PID" 2>/dev/null; sleep 3; collect "$CODEX_PID"; CODEX_PID=""
    finish 4
  fi
  sleep 30 & wait $!
done
collect "$CODEX_PID"; CODEX_PID=""
finish 2
