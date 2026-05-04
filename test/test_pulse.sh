#!/usr/bin/env bash
# Tests for fagents-tandem-pulse/bin/pulse.sh.
#
# Each test creates a synthetic project under a temp dir with .tandem/handoff/
# and a mock wake.sh that records its invocations and obeys MOCK_WAKE_EXIT.
# Tests use --once mode and PULSE_NOW_EPOCH for deterministic timing.
#
# Live PTY tests use python pty.openpty() so the pulse isatty probe sees a
# real interactive terminal during the wake path.

set -euo pipefail

# Disable job-control monitor mode so background-process termination on exit
# doesn't print "Terminated:" lines after the test summary.
set +m

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TESTS_PASSED=0
TESTS_FAILED=0

assert() {
    local name="$1" expected="$2" actual="$3"
    if [ "$expected" = "$actual" ]; then
        echo "ok - $name"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo "not ok - $name (expected '$expected', got '$actual')"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# Run a command and assert it exits non-zero. Stdout/stderr suppressed.
assert_fails() {
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then
        echo "not ok - $name (expected failure, got success)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        echo "ok - $name"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi
}

# Per-test temp dir + cleanup chain
TMP_ROOT=$(mktemp -d)
PTY_PIDS=()
cleanup() {
    for pid in "${PTY_PIDS[@]:-}"; do
        [ -n "$pid" ] && { kill "$pid" 2>/dev/null && wait "$pid" 2>/dev/null; } || true
    done
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

new_project() {
    PROJECT_DIR=$(mktemp -d -p "$TMP_ROOT")
    mkdir -p "$PROJECT_DIR/.tandem/handoff" "$PROJECT_DIR/.tandem/bin"
    INVOCATIONS_FILE="$PROJECT_DIR/.wake-invocations"
    : > "$INVOCATIONS_FILE"
    cat > "$PROJECT_DIR/.tandem/bin/wake.sh" <<EOF
#!/usr/bin/env bash
# Mock wake.sh: records args, returns \${MOCK_WAKE_EXIT:-0}.
printf '%s\n' "\$*" >> "$INVOCATIONS_FILE"
exit "\${MOCK_WAKE_EXIT:-0}"
EOF
    chmod +x "$PROJECT_DIR/.tandem/bin/wake.sh"
}

# new_project_with_git: like new_project but also `git init` and a single commit.
new_project_with_git() {
    new_project
    (cd "$PROJECT_DIR" && git init -q && git config user.email "t@t" \
        && git config user.name "t" \
        && touch .gitkeep && git add .gitkeep && git commit -qm "init") >/dev/null
}

make_state() {
    local owner="$1" updated="$2"
    jq -nc \
        --arg task "test-task" \
        --arg state "PLAN" \
        --arg owner "$owner" \
        --arg repo "test" \
        --arg summary "test" \
        --arg prev_owner "" \
        --argjson rev 1 \
        --arg updated "$updated" \
        '{task:$task, state:$state, owner:$owner, repo:$repo, summary:$summary, prev_owner:$prev_owner, rev:$rev, updated:$updated}' \
        > "$PROJECT_DIR/.tandem/handoff/state.json"
}

iso_at() {
    local e="$1"
    date -u -r "$e" +%FT%TZ 2>/dev/null \
        || date -u -d "@$e" +%FT%TZ 2>/dev/null
}

make_pty_for_owner() {
    local owner="$1"
    local out_file
    out_file=$(mktemp -p "$TMP_ROOT")
    python3 -c '
import pty, os, sys, time
master, slave = pty.openpty()
sys.stdout.write(os.ttyname(slave) + "\n")
sys.stdout.flush()
while True:
    time.sleep(3600)
' > "$out_file" &
    local pid=$!
    PTY_PIDS+=("$pid")
    local tries=0
    while [ ! -s "$out_file" ] && [ "$tries" -lt 50 ]; do
        sleep 0.05
        tries=$((tries + 1))
    done
    local pty_path
    pty_path=$(tr -d '\n' < "$out_file")
    [ -n "$pty_path" ] || { echo "make_pty_for_owner: failed to get pty path" >&2; return 1; }
    printf '%s' "$pty_path" > "$PROJECT_DIR/.tandem/${owner}.tty"
}

run_pulse_once() {
    PULSE_NOW_EPOCH="$1" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
}

log_kind_count() {
    local kind="$1" out
    [ -f "$PROJECT_DIR/.tandem/pulse.log" ] || { echo 0; return; }
    out=$(grep -cF "\"kind\":\"$kind\"" "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null || true)
    echo "${out:-0}"
}

invocations_count() { wc -l < "$INVOCATIONS_FILE" | tr -d ' '; }

NOW=1777000000
PAST_RECENT=$((NOW - 100))
PAST_STALE=$((NOW - 3600))

# ============================================================================
# REACTIVE MODE (ported from watchdog suite)
# ============================================================================

# Idle below threshold (100s < 1800s default): no events, no wake.
new_project
make_state "claude" "$(iso_at "$PAST_RECENT")"
run_pulse_once "$NOW"
assert "idle below threshold: zero events"  "0" "$(log_kind_count wake-sent)"
assert "idle below threshold: zero invocations" "0" "$(invocations_count)"

# Idle above threshold, valid PTY, mocked wake exits 0 -> wake-sent.
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
assert "wake-sent emitted" "1" "$(log_kind_count wake-sent)"
assert "mock wake invoked once" "1" "$(invocations_count)"
INV=$(head -n 1 "$INVOCATIONS_FILE")
case "$INV" in
    *"claude"*"idle"*"3600s"*) echo "ok - mock wake message includes owner + idle"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - mock wake message includes owner + idle (got '$INV')"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Idle above threshold, valid PTY, mocked wake exits 3 -> wake-failed.
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
MOCK_WAKE_EXIT=3 run_pulse_once "$NOW"
assert "wake-failed emitted" "1" "$(log_kind_count wake-failed)"
assert "wake-sent NOT emitted on failure" "0" "$(log_kind_count wake-sent)"
assert "mock wake invoked once even on failure" "1" "$(invocations_count)"

# dead-tty (reactive): missing TTY file
new_project
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
assert "reactive dead-tty (missing) emitted" "1" "$(log_kind_count dead-tty)"
REASON=$(jq -r 'select(.kind == "dead-tty") | .reason' "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null)
assert "reactive dead-tty reason = missing" "missing" "$REASON"

# dead-tty (reactive): empty TTY file
new_project
: > "$PROJECT_DIR/.tandem/claude.tty"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
REASON=$(jq -r 'select(.kind == "dead-tty") | .reason' "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null)
assert "reactive dead-tty reason = empty" "empty" "$REASON"

# dead-tty (reactive): not-char-device
new_project
TMP_REGFILE=$(mktemp -p "$TMP_ROOT")
echo "$TMP_REGFILE" > "$PROJECT_DIR/.tandem/claude.tty"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
REASON=$(jq -r 'select(.kind == "dead-tty") | .reason' "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null)
assert "reactive dead-tty reason = not-char-device" "not-char-device" "$REASON"

# dead-tty (reactive): not-isatty (/dev/null)
new_project
echo "/dev/null" > "$PROJECT_DIR/.tandem/claude.tty"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
REASON=$(jq -r 'select(.kind == "dead-tty") | .reason' "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null)
assert "reactive dead-tty reason = not-isatty" "not-isatty" "$REASON"

# Reactive rate limit
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
run_pulse_once "$((NOW + 60))"
assert "reactive rate limit: still 1 wake-sent" "1" "$(log_kind_count wake-sent)"
assert "reactive rate limit: 1 rate-limited event" "1" "$(log_kind_count rate-limited)"

# Reactive backoff escalation: +1801s suppressed; +3601s allowed.
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
run_pulse_once "$((NOW + 1801))"
assert "reactive backoff: rate-limited at +1801s" "1" "$(log_kind_count wake-sent)"
run_pulse_once "$((NOW + 3601))"
assert "reactive backoff: allowed at +3601s" "2" "$(log_kind_count wake-sent)"
NOW2=$((NOW + 3601))
run_pulse_once "$((NOW2 + 7201))"
assert "reactive backoff step 2: allowed at +7201" "3" "$(log_kind_count wake-sent)"

# State transition resets reactive rate-limit
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
run_pulse_once "$NOW"
make_state "claude" "$(iso_at "$NOW")"
run_pulse_once "$((NOW + 1801))"
assert "transition: fresh wake on new (owner, updated)" "2" "$(log_kind_count wake-sent)"

# PULSE_VERBOSE=1: owner-active emitted
new_project
make_state "claude" "$(iso_at "$PAST_RECENT")"
PULSE_VERBOSE=1 run_pulse_once "$NOW"
assert "verbose: owner-active emitted" "1" "$(log_kind_count owner-active)"

# Default verbose off: zero owner-active
new_project
make_state "claude" "$(iso_at "$PAST_RECENT")"
run_pulse_once "$NOW"
assert "default: no owner-active events" "0" "$(log_kind_count owner-active)"

# Read-only invariant on handoff files
new_project
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
echo "plan body" > "$PROJECT_DIR/.tandem/handoff/plan.md"
echo "review body" > "$PROJECT_DIR/.tandem/handoff/review.md"
echo "impl notes" > "$PROJECT_DIR/.tandem/handoff/impl-notes.md"
HASH_BEFORE=$(shasum -a 256 \
    "$PROJECT_DIR/.tandem/handoff/state.json" \
    "$PROJECT_DIR/.tandem/handoff/plan.md" \
    "$PROJECT_DIR/.tandem/handoff/review.md" \
    "$PROJECT_DIR/.tandem/handoff/impl-notes.md" \
    | awk '{print $1}' | sort | tr '\n' ' ')
run_pulse_once "$NOW"
HASH_AFTER=$(shasum -a 256 \
    "$PROJECT_DIR/.tandem/handoff/state.json" \
    "$PROJECT_DIR/.tandem/handoff/plan.md" \
    "$PROJECT_DIR/.tandem/handoff/review.md" \
    "$PROJECT_DIR/.tandem/handoff/impl-notes.md" \
    | awk '{print $1}' | sort | tr '\n' ' ')
assert "read-only invariant: handoff files unchanged" "$HASH_BEFORE" "$HASH_AFTER"

# ============================================================================
# INVALID-STATE BRANCHES (codex P1 trigger correctness)
# ============================================================================

# Malformed state.json -> invalid-state (jq parse failure), no goal-mode wake.
new_project
make_pty_for_owner "claude"
echo "{not valid json" > "$PROJECT_DIR/.tandem/handoff/state.json"
EXIT=0
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null || EXIT=$?
assert "malformed state: pulse exits 0 (daemon survives)" "0" "$EXIT"
assert "malformed state: invalid-state emitted" "1" "$(log_kind_count invalid-state)"
INVALID_REASON=$(jq -r 'select(.kind == "invalid-state") | .reason' "$PROJECT_DIR/.tandem/pulse.log")
assert "malformed state: reason = jq-parse-failed" "jq-parse-failed" "$INVALID_REASON"
assert "malformed state: NO idle-prompt (goal-mode suppressed)" "0" "$(log_kind_count idle-prompt)"
assert "malformed state: no wake invoked" "0" "$(invocations_count)"

# Zero-byte state.json -> invalid-state (empty fields after jq parse), no goal-mode.
new_project
make_pty_for_owner "claude"
: > "$PROJECT_DIR/.tandem/handoff/state.json"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "zero-byte state: invalid-state emitted" "1" "$(log_kind_count invalid-state)"
INVALID_REASON=$(jq -r 'select(.kind == "invalid-state") | .reason' "$PROJECT_DIR/.tandem/pulse.log")
assert "zero-byte state: reason = empty-fields-in-valid-json" "empty-fields-in-valid-json" "$INVALID_REASON"
assert "zero-byte state: NO idle-prompt" "0" "$(log_kind_count idle-prompt)"
assert "zero-byte state: no wake invoked" "0" "$(invocations_count)"

# Valid JSON but empty owner -> invalid-state, not goal-mode.
new_project
make_pty_for_owner "claude"
make_state "" "$(iso_at "$PAST_STALE")"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "empty owner: invalid-state emitted" "1" "$(log_kind_count invalid-state)"
INVALID_REASON=$(jq -r 'select(.kind == "invalid-state") | .reason' "$PROJECT_DIR/.tandem/pulse.log")
assert "empty owner: reason = empty-fields-in-valid-json" "empty-fields-in-valid-json" "$INVALID_REASON"
assert "empty owner: NO idle-prompt" "0" "$(log_kind_count idle-prompt)"

# Valid JSON but empty updated -> invalid-state, not goal-mode.
new_project
make_pty_for_owner "claude"
make_state "claude" ""
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "empty updated: invalid-state emitted" "1" "$(log_kind_count invalid-state)"
assert "empty updated: NO idle-prompt" "0" "$(log_kind_count idle-prompt)"

# ============================================================================
# GOAL MODE
# ============================================================================

# Goal mode: state.json absent + valid claude PTY -> idle-prompt fires.
new_project_with_git
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode: idle-prompt emitted on state.json missing" "1" "$(log_kind_count idle-prompt)"
assert "goal mode: 1 wake invocation" "1" "$(invocations_count)"
INV=$(head -n 1 "$INVOCATIONS_FILE")
case "$INV" in
    *"PROJECT.md"*"OBJECTIVES.md"*) echo "ok - goal-mode wake mentions PROJECT.md and OBJECTIVES.md"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - goal-mode wake should mention PROJECT.md + OBJECTIVES.md (got '$INV')"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Goal mode: rate-limited within PULSE_GOAL_MIN_INTERVAL_SECONDS.
new_project_with_git
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
PULSE_NOW_EPOCH="$((NOW + 60))" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode rate limit: still 1 idle-prompt" "1" "$(log_kind_count idle-prompt)"
NO_ACTIVE=$(log_kind_count no-active-task)
case "$NO_ACTIVE" in
    [1-9]*) echo "ok - rate-limit no-active-task event present"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - rate-limit no-active-task event missing (got '$NO_ACTIVE')"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Goal mode: new commit within PULSE_GOAL_MIN_INTERVAL_SECONDS is STILL
# rate-limited by the owner-level minimum-interval floor (codex r2 P2).
# Default min interval is 1800s; +60s is well inside it.
new_project_with_git
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
(cd "$PROJECT_DIR" && touch other.txt && git add other.txt && git commit -qm "second")
PULSE_NOW_EPOCH="$((NOW + 60))" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode: new commit at +60s suppressed by min-interval floor" "1" "$(log_kind_count idle-prompt)"
RATE_REASON=$(jq -r 'select(.kind == "no-active-task" and (.reason // "") == "goal-rate-limited-by-min-interval") | .reason' \
    "$PROJECT_DIR/.tandem/pulse.log" | head -n 1)
assert "goal mode: rate-limit reason is min-interval floor" "goal-rate-limited-by-min-interval" "$RATE_REASON"

# Goal mode: new commit AFTER min interval is allowed (head_sha unblocks once
# the floor has elapsed).
new_project_with_git
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
(cd "$PROJECT_DIR" && touch later.txt && git add later.txt && git commit -qm "later")
# +1801s = past the default 1800s min-interval floor
PULSE_NOW_EPOCH="$((NOW + 1801))" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode: new commit after min-interval allowed" "2" "$(log_kind_count idle-prompt)"

# Goal mode: same head_sha AFTER min interval is still rate-limited (per-state
# rule kicks in once the floor passes).
new_project_with_git
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
PULSE_NOW_EPOCH="$((NOW + 1801))" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode: same head_sha after min-interval still suppressed" "1" "$(log_kind_count idle-prompt)"
HEAD_RATE_REASON=$(jq -r 'select(.kind == "no-active-task" and (.reason // "") == "goal-rate-limited-by-head-sha") | .reason' \
    "$PROJECT_DIR/.tandem/pulse.log" | head -n 1)
assert "goal mode: same head_sha rate-limit reason is head-sha" "goal-rate-limited-by-head-sha" "$HEAD_RATE_REASON"

# Goal mode: non-git project -> head_sha = "no-git", goal-mode still fires.
new_project   # no git init
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode (no-git): idle-prompt fires" "1" "$(log_kind_count idle-prompt)"
HEAD_SHA=$(jq -r 'select(.kind == "idle-prompt") | .head_sha' "$PROJECT_DIR/.tandem/pulse.log")
assert "goal mode (no-git): head_sha = no-git" "no-git" "$HEAD_SHA"

# Goal mode: freshly init-ed git repo with zero commits -> no-git fallback.
new_project
(cd "$PROJECT_DIR" && git init -q) >/dev/null
make_pty_for_owner "claude"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode (zero commits): idle-prompt fires" "1" "$(log_kind_count idle-prompt)"
HEAD_SHA=$(jq -r 'select(.kind == "idle-prompt") | .head_sha' "$PROJECT_DIR/.tandem/pulse.log")
assert "goal mode (zero commits): head_sha = no-git" "no-git" "$HEAD_SHA"

# Goal mode: dead-tty path (no PTY for goal_owner) -> dead-tty event, no wake.
new_project_with_git
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "goal mode dead-tty: dead-tty event emitted" "1" "$(log_kind_count dead-tty)"
DEAD_REASON=$(jq -r 'select(.kind == "dead-tty") | .reason' "$PROJECT_DIR/.tandem/pulse.log")
assert "goal mode dead-tty: reason = missing" "missing" "$DEAD_REASON"
assert "goal mode dead-tty: NO wake invoked" "0" "$(invocations_count)"
assert "goal mode dead-tty: NO idle-prompt" "0" "$(log_kind_count idle-prompt)"

# Goal mode: PULSE_GOAL_OWNER override targets a different owner.
new_project_with_git
make_pty_for_owner "rivet"
PULSE_GOAL_OWNER="rivet" PULSE_NOW_EPOCH="$NOW" \
    bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "PULSE_GOAL_OWNER override: idle-prompt fires" "1" "$(log_kind_count idle-prompt)"
OWNER=$(jq -r 'select(.kind == "idle-prompt") | .owner' "$PROJECT_DIR/.tandem/pulse.log")
assert "PULSE_GOAL_OWNER override: event owner = rivet" "rivet" "$OWNER"
assert "PULSE_GOAL_OWNER override: 1 wake invocation" "1" "$(invocations_count)"
INV=$(head -n 1 "$INVOCATIONS_FILE")
case "$INV" in
    *"rivet"*) echo "ok - wake message targets rivet"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - wake message should target rivet (got '$INV')"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Reactive vs goal-mode boundary: active task -> goal mode never fires.
new_project_with_git
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
PULSE_NOW_EPOCH="$NOW" bash "$ROOT/bin/pulse.sh" --once "$PROJECT_DIR" 2>/dev/null
assert "active task: wake-sent (reactive) emitted" "1" "$(log_kind_count wake-sent)"
assert "active task: NO idle-prompt (goal-mode never fires)" "0" "$(log_kind_count idle-prompt)"

# ============================================================================
# wake.sh contract still holds (canonical fagents-tandem wake.sh)
# ============================================================================

# Pulse-side smoke against fagents-tandem wake.sh: exercising the canonical
# wake's exit codes is fagents-tandem's job. Pulse only depends on the
# contract; we don't re-test wake.sh itself here.

# ============================================================================
# Auto-discover + --help
# ============================================================================

new_project_with_git
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
cp "$ROOT/bin/pulse.sh" "$PROJECT_DIR/.tandem/bin/pulse.sh"
chmod +x "$PROJECT_DIR/.tandem/bin/pulse.sh"
PULSE_NOW_EPOCH="$NOW" bash "$PROJECT_DIR/.tandem/bin/pulse.sh" --once 2>/dev/null
assert "auto-discover: wake-sent emitted with no <project-dir> arg" "1" "$(log_kind_count wake-sent)"

HELP_OUT=$(bash "$ROOT/bin/pulse.sh" --help 2>&1)
case "$HELP_OUT" in
    "fagents-tandem-pulse"*)
        echo "ok - --help prints stripped docstring"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        ;;
    *)
        echo "not ok - --help should not start with '#' (got '${HELP_OUT:0:40}...')"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        ;;
esac

# ============================================================================
# install.sh smoke
# ============================================================================

# For install.sh tests, override HOME to a temp dir so we don't pollute the
# real ~/.claude/skills/tandem-pulse/ on the dev machine. CODEX_HOME is set
# explicitly per test below.
FAKE_HOME=$(mktemp -d -p "$TMP_ROOT")

# Refuses without .tandem/bin/
INSTALL_TARGET=$(mktemp -d -p "$TMP_ROOT")
EXIT=0
HOME="$FAKE_HOME" bash "$ROOT/install.sh" "$INSTALL_TARGET" >/dev/null 2>&1 || EXIT=$?
case "$EXIT" in
    [1-9]*) echo "ok - install.sh refuses target without .tandem/bin/"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - install.sh should fail without .tandem/bin/ (got exit $EXIT)"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Installs into a synthetic project that has .tandem/bin/
INSTALL_TARGET=$(mktemp -d -p "$TMP_ROOT")
mkdir -p "$INSTALL_TARGET/.tandem/bin"
HOME="$FAKE_HOME" bash "$ROOT/install.sh" "$INSTALL_TARGET" >/dev/null 2>&1
if [ -f "$INSTALL_TARGET/.tandem/bin/pulse.sh" ]; then PRESENT=yes; else PRESENT=no; fi
assert "install.sh installs pulse.sh" "yes" "$PRESENT"
if [ -x "$INSTALL_TARGET/.tandem/bin/pulse.sh" ]; then EXEC=yes; else EXEC=no; fi
assert "install.sh: pulse.sh executable" "yes" "$EXEC"

# Respects CODEX_HOME for the codex skill install (with mocked codex)
FAKE_CODEX_HOME=$(mktemp -d -p "$TMP_ROOT")
FAKE_BIN=$(mktemp -d -p "$TMP_ROOT")
cat > "$FAKE_BIN/codex" <<'EOF'
#!/bin/sh
exit 0
EOF
chmod +x "$FAKE_BIN/codex"
INSTALL_TARGET=$(mktemp -d -p "$TMP_ROOT")
mkdir -p "$INSTALL_TARGET/.tandem/bin"
HOME="$FAKE_HOME" PATH="$FAKE_BIN:$PATH" CODEX_HOME="$FAKE_CODEX_HOME" \
    bash "$ROOT/install.sh" "$INSTALL_TARGET" >/dev/null 2>&1
if [ -f "$FAKE_CODEX_HOME/skills/tandem-pulse/SKILL.md" ]; then SKILL_PRESENT=yes; else SKILL_PRESENT=no; fi
assert "install.sh: skill landed at CODEX_HOME" "yes" "$SKILL_PRESENT"

# ============================================================================
# Blocker mechanism (v2): subcommands + run_tick gate
# ============================================================================

# Helper: extract field from latest event of given kind in pulse.log.
log_field() {
    local kind="$1" field="$2"
    [ -f "$PROJECT_DIR/.tandem/pulse.log" ] || { echo ""; return; }
    grep -F "\"kind\":\"$kind\"" "$PROJECT_DIR/.tandem/pulse.log" 2>/dev/null \
        | jq -r ".$field // \"\"" 2>/dev/null | tail -n 1
}

PULSE="$ROOT/bin/pulse.sh"

# ---- Validation tests ----

# 1. Invalid category rejected.
new_project_with_git
assert_fails "propose-block: invalid category rejected" \
    bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category bogus \
    --reason "TRIED: x; ERROR: y; NEEDS: z"
assert "propose-block: no pending file on category-reject" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-pending-block.json" ] && echo yes || echo no)"

# 2. Reason missing markers rejected.
new_project_with_git
assert_fails "propose-block: reason missing TRIED/ERROR/NEEDS rejected" \
    bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "no markers here"
assert "propose-block: rejection logged" "1" "$(log_kind_count block-proposal-rejected)"

# 3. Reason missing NEEDS rejected.
new_project_with_git
assert_fails "propose-block: NEEDS missing rejected" \
    bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x ERROR: y"

# ---- Valid propose-block + partner wake ----

# 4. Valid propose-block writes pending file + logs blocker-proposed + wakes partner.
new_project_with_git
make_pty_for_owner "codex"   # so partner wake doesn't dead-tty (not asserted but realistic)
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: cf pages; ERROR: 401; NEEDS: token" >/dev/null 2>&1
assert "propose-block: pending file created" "yes" "$([ -f "$PROJECT_DIR/.tandem/pulse-pending-block.json" ] && echo yes || echo no)"
assert "propose-block: blocker-proposed logged" "1" "$(log_kind_count blocker-proposed)"
PROPOSER=$(jq -r .proposer "$PROJECT_DIR/.tandem/pulse-pending-block.json")
assert "propose-block: proposer=claude" "claude" "$PROPOSER"
WAKE_GREP=$(grep -c "codex.*proposed BLOCK" "$INVOCATIONS_FILE" 2>/dev/null || echo 0)
assert "propose-block: partner (codex) woken" "1" "$WAKE_GREP"

# ---- Single-pending-at-a-time + expiry ----

# 5. Second propose-block while pending exists rejected.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
assert_fails "propose-block: second proposal while pending rejected" \
    bash "$PULSE" "$PROJECT_DIR" propose-block --from codex --category decision \
    --reason "TRIED: a; ERROR: b; NEEDS: c"

# 6. Expired pending swept by next propose-block invocation (no daemon tick needed).
new_project_with_git
PULSE_PENDING_BLOCK_TIMEOUT_SECONDS=1 bash "$PULSE" "$PROJECT_DIR" propose-block \
    --from claude --category credential --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
sleep 2
bash "$PULSE" "$PROJECT_DIR" propose-block --from codex --category decision \
    --reason "TRIED: a; ERROR: b; NEEDS: c" >/dev/null 2>&1
assert "expired pending swept by next propose" "1" "$(log_kind_count blocker-proposal-expired)"
NEW_PROPOSER=$(jq -r .proposer "$PROJECT_DIR/.tandem/pulse-pending-block.json")
assert "second proposal accepted after expiry" "codex" "$NEW_PROPOSER"

# ---- confirm-block ----

# 7. Self-confirm by proposer rejected.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
assert_fails "confirm-block: self-confirm rejected" \
    bash "$PULSE" "$PROJECT_DIR" confirm-block --from claude
assert "confirm-block: pending file preserved on self-confirm" "yes" "$([ -f "$PROJECT_DIR/.tandem/pulse-pending-block.json" ] && echo yes || echo no)"

# 8. Valid confirm-block deletes pending + writes blocker file + emits both events.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex >/dev/null 2>&1
assert "confirm-block: pending deleted" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-pending-block.json" ] && echo yes || echo no)"
assert "confirm-block: blocker file written" "yes" "$([ -f "$PROJECT_DIR/.tandem/pulse-blocker.json" ] && echo yes || echo no)"
assert "confirm-block: category in blocker file" "credential" "$(jq -r .category "$PROJECT_DIR/.tandem/pulse-blocker.json")"
assert "confirm-block: blocker-confirmed logged" "1" "$(log_kind_count blocker-confirmed)"
assert "confirm-block: blocker-set logged" "1" "$(log_kind_count blocker-set)"

# 9. Valid confirm-block wakes BOTH agents with explicit STOP message.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
: > "$INVOCATIONS_FILE"  # reset wake counter
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex >/dev/null 2>&1
WAKE_CLAUDE=$(grep -c "^claude .*STOP" "$INVOCATIONS_FILE" 2>/dev/null || echo 0)
WAKE_CODEX=$(grep -c "^codex .*STOP" "$INVOCATIONS_FILE" 2>/dev/null || echo 0)
assert "confirm-block: claude woken with STOP" "1" "$WAKE_CLAUDE"
assert "confirm-block: codex woken with STOP" "1" "$WAKE_CODEX"

# ---- deny-block ----

# 10. Deny-block deletes pending + blocker file stays absent.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" deny-block --from codex --reason "try X first" >/dev/null 2>&1
assert "deny-block: pending deleted" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-pending-block.json" ] && echo yes || echo no)"
assert "deny-block: blocker file stays absent" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-blocker.json" ] && echo yes || echo no)"
assert "deny-block: blocker-denied logged" "1" "$(log_kind_count blocker-denied)"

# ---- Active-block guard (codex r2 P1) ----

# 10a. propose-block rejected when blocker active.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex >/dev/null 2>&1
assert_fails "active-block guard: propose-block rejected" \
    bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category decision \
    --reason "TRIED: a; ERROR: b; NEEDS: c"

# 10b. confirm-block rejected when blocker active.
assert_fails "active-block guard: confirm-block rejected" \
    bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex

# 10c. deny-block rejected when blocker active.
assert_fails "active-block guard: deny-block rejected" \
    bash "$PULSE" "$PROJECT_DIR" deny-block --from codex --reason "x"

# 10d. unblock + blockers still work while blocker active.
bash "$PULSE" "$PROJECT_DIR" blockers >/dev/null 2>&1 && OUT=ok || OUT=fail
assert "active-block guard: blockers still allowed" "ok" "$OUT"
bash "$PULSE" "$PROJECT_DIR" unblock >/dev/null 2>&1 && OUT=ok || OUT=fail
assert "active-block guard: unblock still allowed" "ok" "$OUT"
assert "after unblock: blocker file gone" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-blocker.json" ] && echo yes || echo no)"

# ---- run_tick gate ----

# 11. With state.json present + blocker present, run_tick skips reactive wake.
new_project_with_git
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
# Manually create blocker file (bypassing the propose/confirm two-key for test isolation)
jq -n '{category:"credential", reason:"TRIED: x; ERROR: y; NEEDS: z", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
STDERR_FILE=$(mktemp -p "$TMP_ROOT")
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>"$STDERR_FILE" || true
assert "blocked + state present: no wake-sent" "0" "$(log_kind_count wake-sent)"
assert "blocked + state present: blocker-pending fired" "1" "$(log_kind_count blocker-pending)"
ALERT_FIRED=$(jq -r 'select(.kind == "blocker-pending") | .alert_fired' "$PROJECT_DIR/.tandem/pulse.log" | head -n 1)
assert "blocked: alert_fired=1" "1" "$ALERT_FIRED"
case "$(cat "$STDERR_FILE")" in
    *"[pulse] BLOCKED:"*"credential"*) echo "ok - blocked: loud stderr alert"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - blocked: loud stderr alert (got: $(cat "$STDERR_FILE"))"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# 12. With state.json MISSING + blocker present, run_tick skips goal mode.
new_project_with_git
make_pty_for_owner "claude"
# Deliberately no make_state call -> state.json absent
jq -n '{category:"decision", reason:"TRIED: x; ERROR: y; NEEDS: z", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
assert "blocked + no state: no idle-prompt (goal mode suppressed)" "0" "$(log_kind_count idle-prompt)"
assert "blocked + no state: blocker-pending fired" "1" "$(log_kind_count blocker-pending)"

# 13. Rate-limit: second tick within window is silent; past window fires again.
new_project_with_git
jq -n '{category:"credential", reason:"r", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
PULSE_NOW_EPOCH="$((NOW + 60))" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
assert "rate-limit: still 1 blocker-pending after +60s tick" "1" "$(log_kind_count blocker-pending)"
assert "rate-limit: no rate-limited event by default" "0" "$(log_kind_count blocker-pending-rate-limited)"
PULSE_NOW_EPOCH="$((NOW + 1801))" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
assert "rate-limit: blocker-pending fires past interval" "2" "$(log_kind_count blocker-pending)"

# 14. PULSE_VERBOSE=1 emits blocker-pending-rate-limited.
new_project_with_git
jq -n '{category:"credential", reason:"r", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
PULSE_VERBOSE=1 PULSE_NOW_EPOCH="$((NOW + 60))" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null || true
assert "PULSE_VERBOSE=1: rate-limited event emitted" "1" "$(log_kind_count blocker-pending-rate-limited)"

# ---- unblock ----

# 15. unblock --from human deletes blocker file + wakes both agents.
new_project_with_git
jq -n '{category:"credential", reason:"r", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
: > "$INVOCATIONS_FILE"
bash "$PULSE" "$PROJECT_DIR" unblock >/dev/null 2>&1
assert "unblock: blocker file deleted" "no" "$([ -f "$PROJECT_DIR/.tandem/pulse-blocker.json" ] && echo yes || echo no)"
assert "unblock: blocker-cleared logged" "1" "$(log_kind_count blocker-cleared)"
WAKE_BOTH=$(grep -cE "^(claude|codex) .*BLOCKER CLEARED" "$INVOCATIONS_FILE" 2>/dev/null || echo 0)
assert "unblock: both agents woken" "2" "$WAKE_BOTH"

# 16. Agent unblock without --note rejected; with --note accepted.
new_project_with_git
jq -n '{category:"credential", reason:"r", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
assert_fails "unblock: agent without --note rejected" \
    bash "$PULSE" "$PROJECT_DIR" unblock --from claude
bash "$PULSE" "$PROJECT_DIR" unblock --from claude --note "found token" >/dev/null 2>&1 && OUT=ok || OUT=fail
assert "unblock: agent with --note accepted" "ok" "$OUT"

# ---- blockers query ----

# 17. blockers query returns recent lifecycle events.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" deny-block --from codex --reason "try X first" >/dev/null 2>&1
OUT=$(bash "$PULSE" "$PROJECT_DIR" blockers 2>/dev/null)
case "$OUT" in
    *blocker-proposed*blocker-denied*) echo "ok - blockers query lists proposed+denied"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *blocker-denied*blocker-proposed*) echo "ok - blockers query lists proposed+denied"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - blockers query lists proposed+denied (got: $OUT)"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# 17a. blockers query attributes events to the correct actor (codex r3 P3).
# blocker-proposed -> proposer; blocker-denied -> denier (NOT proposer).
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" deny-block --from codex --reason "try X first" >/dev/null 2>&1
OUT=$(bash "$PULSE" "$PROJECT_DIR" blockers 2>/dev/null)
# Output columns (whitespace-separated): ts kind category by text-first-token
PROPOSED_BY=$(echo "$OUT" | grep blocker-proposed | awk '{print $4}')
DENIED_BY=$(echo "$OUT" | grep blocker-denied | awk '{print $4}')
assert "blockers attribution: proposed -> claude" "claude" "$PROPOSED_BY"
assert "blockers attribution: denied -> codex (NOT claude)" "codex" "$DENIED_BY"

# Confirmed and cleared also attribute correctly.
new_project_with_git
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" unblock --note "human resolved" >/dev/null 2>&1
OUT=$(bash "$PULSE" "$PROJECT_DIR" blockers 2>/dev/null)
CONFIRMED_BY=$(echo "$OUT" | grep blocker-confirmed | awk '{print $4}')
CLEARED_BY=$(echo "$OUT" | grep blocker-cleared | awk '{print $4}')
assert "blockers attribution: confirmed -> codex" "codex" "$CONFIRMED_BY"
assert "blockers attribution: cleared -> human" "human" "$CLEARED_BY"

# 17b. wake delivery failure surfaces wake-failed event + warning (codex r3 P1).
# Override the mock wake.sh in this project to exit 3 (TIOCSTI failure).
new_project_with_git
cat > "$PROJECT_DIR/.tandem/bin/wake.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$INVOCATIONS_FILE"
exit 3
EOF
chmod +x "$PROJECT_DIR/.tandem/bin/wake.sh"
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
# propose-block partner-wake also fails -> 1 wake-failed before confirm-block.
STDERR_FILE=$(mktemp -p "$TMP_ROOT")
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex 2>"$STDERR_FILE" >/dev/null
# 1 (propose partner-wake) + 2 (confirm both-wake) = 3 wake-failed total.
WAKE_FAILED_COUNT=$(log_kind_count wake-failed)
assert "wake failure logged: 3 wake-failed events (1 propose + 2 confirm)" "3" "$WAKE_FAILED_COUNT"
case "$(cat "$STDERR_FILE")" in
    *"WARNING: 2 of 2 BLOCKED notifications failed to deliver"*) echo "ok - confirm-block surfaces delivery-failure warning"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - confirm-block surfaces delivery-failure warning (got: $(cat "$STDERR_FILE"))"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# Same check for unblock: cumulative 3 + 2 = 5.
STDERR_FILE2=$(mktemp -p "$TMP_ROOT")
bash "$PULSE" "$PROJECT_DIR" unblock --note "test" 2>"$STDERR_FILE2" >/dev/null
WAKE_FAILED_AFTER_UNBLOCK=$(log_kind_count wake-failed)
assert "wake failure logged: +2 wake-failed events on unblock (5 cumulative)" "5" "$WAKE_FAILED_AFTER_UNBLOCK"
case "$(cat "$STDERR_FILE2")" in
    *"WARNING: 2 of 2 unblock notifications failed to deliver"*) echo "ok - unblock surfaces delivery-failure warning"; TESTS_PASSED=$((TESTS_PASSED + 1)) ;;
    *) echo "not ok - unblock surfaces delivery-failure warning (got: $(cat "$STDERR_FILE2"))"; TESTS_FAILED=$((TESTS_FAILED + 1)) ;;
esac

# 17c. wake_with_tracking still returns 0 path: confirm-block succeeds end-to-end
# when wake works (mock returns 0); blocker file exists; no wake-failed events.
new_project_with_git
# Default mock wake.sh returns 0
bash "$PULSE" "$PROJECT_DIR" propose-block --from claude --category credential \
    --reason "TRIED: x; ERROR: y; NEEDS: z" >/dev/null 2>&1
bash "$PULSE" "$PROJECT_DIR" confirm-block --from codex >/dev/null 2>&1
assert "wake success path: blocker file written" "yes" "$([ -f "$PROJECT_DIR/.tandem/pulse-blocker.json" ] && echo yes || echo no)"
assert "wake success path: 0 wake-failed events" "0" "$(log_kind_count wake-failed)"

# ---- Regression: existing modes still work when no blocker file ----

new_project_with_git
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null
assert "regression: reactive mode still emits wake-sent (no blocker)" "1" "$(log_kind_count wake-sent)"

new_project_with_git
make_pty_for_owner "claude"
# No state.json, no blocker -> goal mode fires
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null
assert "regression: goal mode still fires (no blocker, no state)" "1" "$(log_kind_count idle-prompt)"

# ============================================================================
# Pulse remains read-only on .tandem/handoff/* in blocked mode
# ============================================================================

new_project_with_git
make_pty_for_owner "claude"
make_state "claude" "$(iso_at "$PAST_STALE")"
jq -n '{category:"credential", reason:"r", blocked_at:1, blocked_by:["claude","codex"]}' \
    > "$PROJECT_DIR/.tandem/pulse-blocker.json"
BEFORE_HASH=$(find "$PROJECT_DIR/.tandem/handoff" -type f -exec stat -f %m {} \; 2>/dev/null \
    || find "$PROJECT_DIR/.tandem/handoff" -type f -exec stat -c %Y {} \; 2>/dev/null \
    | sort | shasum | awk '{print $1}')
PULSE_NOW_EPOCH="$NOW" bash "$PULSE" --once "$PROJECT_DIR" 2>/dev/null
AFTER_HASH=$(find "$PROJECT_DIR/.tandem/handoff" -type f -exec stat -f %m {} \; 2>/dev/null \
    || find "$PROJECT_DIR/.tandem/handoff" -type f -exec stat -c %Y {} \; 2>/dev/null \
    | sort | shasum | awk '{print $1}')
assert "pulse read-only on handoff/* in blocked mode" "$BEFORE_HASH" "$AFTER_HASH"

# ============================================================================
# Lint check on the package's bash files
# ============================================================================

if command -v shellcheck >/dev/null 2>&1; then
    if shellcheck "$ROOT/bin/pulse.sh" "$ROOT/install.sh" >/dev/null 2>&1; then
        echo "ok - shellcheck on bin/pulse.sh and install.sh"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo "not ok - shellcheck on bin/pulse.sh and install.sh"
        shellcheck "$ROOT/bin/pulse.sh" "$ROOT/install.sh" || true
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
fi

echo
echo "$TESTS_PASSED passed, $TESTS_FAILED failed"
[ "$TESTS_FAILED" -eq 0 ]
