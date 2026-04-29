#!/bin/bash
# fagents-tandem-pulse: continuity layer for fagents-tandem projects.
#
# Two modes:
#
# Reactive mode (existing watchdog behavior, renamed):
#   state.json has owner + updated, owner has been idle past threshold
#   -> wake the owner via wake.sh, log wake-sent / wake-failed.
#
# Goal mode (new):
#   state.json is missing entirely (operator ran handoff.sh done, or fresh
#   project) -> wake the configured goal owner with a direction message
#   pointing at PROJECT.md and OBJECTIVES.md, log idle-prompt.
#
# Goal mode does NOT fire on transient / suspect state (zero-byte file,
# malformed JSON, valid JSON with empty owner / updated). Those log
# invalid-state and no-op, preserving robustness during in-flight handoff
# writes.
#
# Read-only on tandem state. Never writes to state.json, events.jsonl, or
# handoff/*.md. Pulse only writes to its own log at .tandem/pulse.log.
#
# Usage:
#   bash pulse.sh                          # daemon, project = .. of script
#   bash pulse.sh --once                   # one tick against auto-discovered project
#   bash pulse.sh <project-dir>            # daemon for an explicit project path
#   bash pulse.sh --once <project-dir>     # one tick against an explicit path
#   bash pulse.sh --help                   # print this help
#
# When invoked without <project-dir>, the script computes the project root
# from its own location: .tandem/bin/pulse.sh -> .. -> .. is the project.
# Pass an explicit path when invoking from cron / launchd / a different cwd.
#
# Env vars:
#   PULSE_THRESHOLD_SECONDS         reactive idle threshold (default 1800)
#   PULSE_INTERVAL_SECONDS          poll interval, daemon mode (default 300)
#   PULSE_BACKOFF_FACTOR            multiplier for repeated-poke backoff (default 2)
#   PULSE_MAX_BACKOFF_SECONDS       cap on reactive backoff window (default 7200 = 2h)
#   PULSE_GOAL_OWNER                target for goal-mode wakes (default "claude")
#   PULSE_GOAL_MIN_INTERVAL_SECONDS owner-level floor on goal-mode wakes regardless
#                                   of HEAD churn (default 1800 = 30 min); a per-
#                                   (goal_owner, HEAD-sha) check applies after the
#                                   floor elapses
#   PULSE_VERBOSE                   "1" to log owner-active happy-path events
#   PULSE_ONCE                      "1" same as --once
#   PULSE_NOW_EPOCH                 override "now" for tests (epoch seconds)

set -euo pipefail

ONCE="${PULSE_ONCE:-}"
PROJECT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --once)    ONCE=1; shift ;;
        --help|-h) sed -n '2,/^$/p' "$0" | sed -E 's/^# ?//'; exit 0 ;;
        *)         PROJECT="$1"; shift ;;
    esac
done

# Auto-discover project from script location when no explicit arg was given.
# Script lives at <project>/.tandem/bin/pulse.sh, so ../.. is the project.
if [ -z "$PROJECT" ]; then
    PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fi

[ -d "$PROJECT" ] || { echo "pulse: $PROJECT is not a directory" >&2; exit 1; }
[ -d "$PROJECT/.tandem" ] || { echo "pulse: $PROJECT/.tandem missing (pass an explicit project-dir if invoking from outside the project)" >&2; exit 1; }

THRESHOLD="${PULSE_THRESHOLD_SECONDS:-1800}"
INTERVAL="${PULSE_INTERVAL_SECONDS:-300}"
BACKOFF_FACTOR="${PULSE_BACKOFF_FACTOR:-2}"
MAX_BACKOFF="${PULSE_MAX_BACKOFF_SECONDS:-7200}"
GOAL_OWNER="${PULSE_GOAL_OWNER:-claude}"
GOAL_MIN_INTERVAL="${PULSE_GOAL_MIN_INTERVAL_SECONDS:-1800}"
VERBOSE="${PULSE_VERBOSE:-}"

STATE="$PROJECT/.tandem/handoff/state.json"
LOG="$PROJECT/.tandem/pulse.log"
WAKE="$PROJECT/.tandem/bin/wake.sh"
PROJECT_NAME="$(basename "$PROJECT")"

# Convert ISO 8601 timestamp to Unix epoch (seconds). GNU date first, then
# BSD date with Z form, then BSD date with offset form (sed-stripped colon
# because BSD %z does not accept HH:MM offsets).
to_epoch() {
    local ts="$1" out stripped
    out=$(date -d "$ts" +%s 2>/dev/null) && [ -n "$out" ] && { echo "$out"; return 0; }
    out=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null) && [ -n "$out" ] && { echo "$out"; return 0; }
    stripped=$(printf '%s' "$ts" | sed -E 's/([+-][0-9]{2}):([0-9]{2})$/\1\2/')
    out=$(date -j -f '%Y-%m-%dT%H:%M:%S%z' "$stripped" +%s 2>/dev/null) && [ -n "$out" ] && { echo "$out"; return 0; }
    echo "0"
    return 1
}

now_epoch() {
    if [ -n "${PULSE_NOW_EPOCH:-}" ]; then
        echo "$PULSE_NOW_EPOCH"
    else
        date +%s
    fi
}

now_ts() {
    if [ -n "${PULSE_NOW_EPOCH:-}" ]; then
        date -u -r "$PULSE_NOW_EPOCH" +%FT%TZ 2>/dev/null \
            || date -u -d "@$PULSE_NOW_EPOCH" +%FT%TZ 2>/dev/null \
            || date -u +%FT%TZ
    else
        date -u +%FT%TZ
    fi
}

# log_event <kind> <k=v> [<k=v> ...]
# Strict integer literals (no leading zeros, optional minus) become JSON
# numbers; everything else becomes JSON strings.
log_event() {
    local kind="$1"; shift
    local now_e now_t
    now_e=$(now_epoch)
    now_t=$(now_ts)
    local args=(--arg ts "$now_t" --argjson epoch "$now_e" --arg kind "$kind")
    local pairs=()
    while [ $# -gt 0 ]; do
        local k="${1%%=*}"
        local v="${1#*=}"
        if [[ "$v" =~ ^-?(0|[1-9][0-9]*)$ ]]; then
            args+=(--argjson "$k" "$v")
        else
            args+=(--arg "$k" "$v")
        fi
        pairs+=("\"$k\": \$$k")
        shift
    done
    local pairs_str
    pairs_str=$(printf ',%s' "${pairs[@]}")
    pairs_str=${pairs_str:1}
    jq -nc "${args[@]}" "{ts:\$ts, epoch:\$epoch, kind:\$kind, $pairs_str}" >> "$LOG"
}

# tty_valid <owner>: echoes reason and returns 1 on failure; returns 0 on success.
tty_valid() {
    local owner="$1"
    local tty_file="$PROJECT/.tandem/${owner}.tty"
    [ -f "$tty_file" ] || { echo "missing"; return 1; }
    local dev
    dev=$(tr -d '[:space:]' < "$tty_file" 2>/dev/null)
    [ -n "$dev" ] || { echo "empty"; return 1; }
    [ -c "$dev" ] || { echo "not-char-device"; return 1; }
    [ -w "$dev" ] || { echo "not-writable"; return 1; }
    python3 -c '
import os, sys
try:
    fd = os.open(sys.argv[1], os.O_RDWR)
    ok = os.isatty(fd)
    os.close(fd)
    sys.exit(0 if ok else 1)
except OSError:
    sys.exit(1)
' "$dev" 2>/dev/null || { echo "not-isatty"; return 1; }
    return 0
}

# Most recent wake-sent event for current (owner, updated). Tab-separated
# epoch and backoff_step on stdout; empty output if none.
last_wake_for_state() {
    local owner="$1" updated="$2"
    [ -f "$LOG" ] || return 0
    grep -F "\"kind\":\"wake-sent\"" "$LOG" 2>/dev/null \
        | jq -r --arg owner "$owner" --arg updated "$updated" \
            'select(.owner == $owner and .updated == $updated) | "\(.epoch)\t\(.backoff_step // 1)"' \
            2>/dev/null \
        | tail -n 1
}

# Most recent dead-tty event for (owner, tty_file_mtime).
last_dead_tty_for_owner() {
    local owner="$1" mtime="$2"
    [ -f "$LOG" ] || return 0
    grep -F "\"kind\":\"dead-tty\"" "$LOG" 2>/dev/null \
        | jq -r --arg owner "$owner" --arg mtime "$mtime" \
            'select(.owner == $owner and (.tty_mtime // "") == $mtime) | .epoch' \
            2>/dev/null \
        | tail -n 1
}

# Most recent idle-prompt event for (owner, head_sha). Stdout: epoch (or empty).
last_idle_prompt_for_state() {
    local owner="$1" head_sha="$2"
    [ -f "$LOG" ] || return 0
    grep -F "\"kind\":\"idle-prompt\"" "$LOG" 2>/dev/null \
        | jq -r --arg owner "$owner" --arg sha "$head_sha" \
            'select(.owner == $owner and (.head_sha // "no-git") == $sha) | .epoch' \
            2>/dev/null \
        | tail -n 1
}

# Most recent idle-prompt event for owner (any head_sha). Used for the
# owner-level minimum-interval floor that prevents a flurry of commits from
# triggering a flurry of goal-mode wakes.
last_idle_prompt_for_owner() {
    local owner="$1"
    [ -f "$LOG" ] || return 0
    grep -F "\"kind\":\"idle-prompt\"" "$LOG" 2>/dev/null \
        | jq -r --arg owner "$owner" \
            'select(.owner == $owner) | .epoch' \
            2>/dev/null \
        | tail -n 1
}

# tty_file_mtime <owner>: prints mtime as epoch seconds, empty if absent.
tty_file_mtime() {
    local owner="$1"
    local tty_file="$PROJECT/.tandem/${owner}.tty"
    [ -f "$tty_file" ] || { echo ""; return 0; }
    stat -f %m "$tty_file" 2>/dev/null \
        || stat -c %Y "$tty_file" 2>/dev/null \
        || echo ""
}

# Resolve current HEAD sha or "no-git" fallback for non-repo / zero-commits.
project_head_sha() {
    local sha
    sha=$(git -C "$PROJECT" rev-parse HEAD 2>/dev/null) || { echo "no-git"; return 0; }
    [ -n "$sha" ] || { echo "no-git"; return 0; }
    echo "$sha"
}

# Goal-mode wake: fires only when state.json is missing.
try_goal_mode_wake() {
    local now head_sha last_idle_owner last_idle_state since_owner
    now=$(now_epoch)
    head_sha=$(project_head_sha)

    # Owner-level minimum-interval floor: suppress all goal-mode wakes within
    # PULSE_GOAL_MIN_INTERVAL_SECONDS regardless of head_sha. Prevents a flurry
    # of commits from triggering a flurry of wakes for the same owner.
    last_idle_owner=$(last_idle_prompt_for_owner "$GOAL_OWNER")
    if [ -n "$last_idle_owner" ]; then
        since_owner=$((now - last_idle_owner))
        if [ "$since_owner" -lt "$GOAL_MIN_INTERVAL" ]; then
            log_event "no-active-task" "owner=$GOAL_OWNER" "head_sha=$head_sha" \
                "since_last_idle_prompt=$since_owner" \
                "min_interval_seconds=$GOAL_MIN_INTERVAL" \
                "reason=goal-rate-limited-by-min-interval"
            return 0
        fi
    fi

    # Per-(goal_owner, head_sha): only one wake per state-revision. After the
    # owner-level minimum interval has elapsed, a fresh commit unblocks goal
    # mode again because head_sha changes; same head_sha stays suppressed.
    last_idle_state=$(last_idle_prompt_for_state "$GOAL_OWNER" "$head_sha")
    if [ -n "$last_idle_state" ]; then
        log_event "no-active-task" "owner=$GOAL_OWNER" "head_sha=$head_sha" \
            "reason=goal-rate-limited-by-head-sha"
        return 0
    fi

    local mtime reason
    mtime=$(tty_file_mtime "$GOAL_OWNER")
    if ! reason=$(tty_valid "$GOAL_OWNER"); then
        local last_dead
        last_dead=$(last_dead_tty_for_owner "$GOAL_OWNER" "$mtime")
        if [ -z "$last_dead" ]; then
            log_event "dead-tty" "owner=$GOAL_OWNER" "head_sha=$head_sha" \
                "reason=$reason" "tty_mtime=$mtime" \
                "tty_path=$PROJECT/.tandem/${GOAL_OWNER}.tty"
            echo "[pulse] DEAD-TTY: $PROJECT_NAME owner=$GOAL_OWNER reason=$reason" >&2
        fi
        return 0
    fi

    local wake_msg wake_stderr wake_exit=0
    wake_msg="[pulse]: no active task in ${PROJECT_NAME}. Read PROJECT.md and OBJECTIVES.md; act on unblocked Next items with bash .tandem/bin/feature \"...\", or propose next features when the queue is empty."
    wake_stderr=$(bash "$WAKE" "$GOAL_OWNER" "$wake_msg" 2>&1) || wake_exit=$?

    if [ "$wake_exit" -eq 0 ]; then
        log_event "idle-prompt" "owner=$GOAL_OWNER" "head_sha=$head_sha"
    else
        log_event "wake-failed" "owner=$GOAL_OWNER" "head_sha=$head_sha" \
            "wake_exit_code=$wake_exit" "wake_stderr=$wake_stderr"
        echo "[pulse] WAKE-FAILED: $PROJECT_NAME owner=$GOAL_OWNER exit=$wake_exit" >&2
    fi
}

run_tick() {
    local now
    now=$(now_epoch)

    # Goal mode: state.json missing is the only authoritative no-active-task
    # signal. All other suspect states (zero-byte, parse failure, valid JSON
    # with empty fields) log invalid-state and no-op.
    if [ ! -f "$STATE" ]; then
        try_goal_mode_wake
        return 0
    fi

    # Tolerate malformed / partial state.json: jq exit non-zero -> log
    # invalid-state and return 0 for this tick. Daemon survives transient
    # races where handoff.sh writes state.json with normal redirection.
    local state_tsv
    if ! state_tsv=$(jq -r '"\(.owner // "")\t\(.updated // "")"' "$STATE" 2>/dev/null); then
        log_event "invalid-state" "reason=jq-parse-failed"
        return 0
    fi
    local owner updated
    IFS=$'\t' read -r owner updated <<<"$state_tsv"

    # Valid JSON but empty owner / updated is suspect (not a documented
    # handoff.sh output shape). Treat as invalid-state, separate reason.
    if [ -z "$owner" ] || [ -z "$updated" ]; then
        log_event "invalid-state" "reason=empty-fields-in-valid-json"
        return 0
    fi

    # Reactive mode: state has populated owner + updated.
    local updated_epoch idle
    updated_epoch=$(to_epoch "$updated")
    idle=$((now - updated_epoch))

    if [ "$idle" -lt "$THRESHOLD" ]; then
        if [ "$VERBOSE" = "1" ]; then
            log_event "owner-active" "owner=$owner" "updated=$updated" "idle_seconds=$idle"
        fi
        return 0
    fi

    local mtime reason
    mtime=$(tty_file_mtime "$owner")
    if ! reason=$(tty_valid "$owner"); then
        local last_dead
        last_dead=$(last_dead_tty_for_owner "$owner" "$mtime")
        if [ -z "$last_dead" ]; then
            log_event "dead-tty" "owner=$owner" "updated=$updated" "idle_seconds=$idle" \
                "reason=$reason" "tty_mtime=$mtime" "tty_path=$PROJECT/.tandem/${owner}.tty"
            echo "[pulse] DEAD-TTY: $PROJECT_NAME owner=$owner reason=$reason" >&2
        fi
        return 0
    fi

    # Rate-limit reactive wakes via exponential backoff per (owner, updated).
    local last last_epoch=0 last_step=0 next_step=1
    last=$(last_wake_for_state "$owner" "$updated" || true)
    if [ -n "$last" ]; then
        last_epoch=$(printf '%s' "$last" | cut -f1)
        last_step=$(printf '%s' "$last" | cut -f2)
        next_step=$((last_step + 1))
        # Wake N+1 must wait `THRESHOLD * BACKOFF_FACTOR^N` since wake N. With
        # last_step=1 this yields THRESHOLD * FACTOR (3600s at defaults), not
        # THRESHOLD itself.
        local backoff=$THRESHOLD
        local k=$last_step
        while [ "$k" -gt 0 ]; do
            backoff=$((backoff * BACKOFF_FACTOR))
            k=$((k - 1))
        done
        [ "$backoff" -gt "$MAX_BACKOFF" ] && backoff=$MAX_BACKOFF
        local since_last=$((now - last_epoch))
        if [ "$since_last" -lt "$backoff" ]; then
            log_event "rate-limited" "owner=$owner" "updated=$updated" "idle_seconds=$idle" \
                "since_last_wake=$since_last" "backoff_seconds=$backoff" "backoff_step=$last_step"
            return 0
        fi
    fi

    local wake_msg wake_stderr wake_exit=0
    wake_msg="[pulse]: ${owner} idle ${idle}s in ${PROJECT_NAME}. Run: bash .tandem/bin/handoff.sh status"
    wake_stderr=$(bash "$WAKE" "$owner" "$wake_msg" 2>&1) || wake_exit=$?

    if [ "$wake_exit" -eq 0 ]; then
        log_event "wake-sent" "owner=$owner" "updated=$updated" "idle_seconds=$idle" \
            "backoff_step=$next_step"
    else
        log_event "wake-failed" "owner=$owner" "updated=$updated" "idle_seconds=$idle" \
            "wake_exit_code=$wake_exit" "wake_stderr=$wake_stderr"
        echo "[pulse] WAKE-FAILED: $PROJECT_NAME owner=$owner exit=$wake_exit" >&2
    fi
}

if [ "$ONCE" = "1" ]; then
    run_tick
else
    while true; do
        run_tick
        sleep "$INTERVAL"
    done
fi
