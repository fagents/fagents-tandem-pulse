---
name: tandem-pulse
description: Continuity layer for fagents-tandem projects -- in-session liveness nudge plus goal-mode direction prompts.
allowed-tools: Bash(bash .tandem/bin/pulse*)
---
# Tandem-pulse -- continuity layer

This skill applies only when the current project contains `.tandem/bin/pulse.sh`.
If pulse is not installed in the project, ignore these instructions.

## What pulse does

Pulse is a single bash tool with two modes that both keep the tandem loop moving:

**Reactive mode**: when the current state owner has been idle past a threshold (default 30 min), pulse pokes them via wake.sh. This is the original watchdog behavior.

**Goal mode**: when there is no active task at all (state.json missing because the previous task is done, or the project is fresh), pulse pokes the configured goal owner with a message pointing at PROJECT.md and OBJECTIVES.md, prompting goal-aware next-feature reasoning.

Pulse is read-only on tandem state. It only writes to `.tandem/pulse.log`.

## How an agent should respond to a pulse-mode wake

If you are the goal owner (typically `claude`) and you receive a wake message that starts with `[pulse]:` and mentions "no active task":

1. Read `PROJECT.md` (the project's mission / goal section).
2. Read `OBJECTIVES.md`. If `Now` is empty and `Next` has unblocked items, pick the highest-priority item and run `bash .tandem/bin/feature "..."` to start it.
3. If `Next` is empty (or all items are blocked), read recent `LEARNINGS.md` entries, retros under `retro/`, and any goal-relevant signals (observatory data, comms inbox, ledger entries). Propose 1-3 concrete next features that would advance the goal, with a one-line rationale each. Either start one with `bash .tandem/bin/feature "..."` or write the proposals to `.tandem/proposals/<date>.md` for operator review.

If the wake message is the standard reactive-mode form (`[pulse]: <owner> idle <N>s ...`), follow the existing tandem-protocol guidance: run `bash .tandem/bin/handoff.sh status` and pick up where you left off.

## How to launch pulse

From inside a project that has had `bash path/to/fagents-tandem-pulse/install.sh` run:

```bash
bash .tandem/bin/pulse.sh                 # daemon, polls every 5 min
bash .tandem/bin/pulse.sh --once          # one tick (cron / tests)
```

Auto-discovery is on by default: pulse computes the project root from its own location at `<project>/.tandem/bin/pulse.sh`. Pass an explicit path when invoking from cron / launchd / a different cwd.

## Env vars

- `PULSE_THRESHOLD_SECONDS` -- reactive idle threshold (default 1800)
- `PULSE_INTERVAL_SECONDS` -- daemon poll interval (default 300)
- `PULSE_BACKOFF_FACTOR` -- multiplier for repeated-poke backoff (default 2)
- `PULSE_MAX_BACKOFF_SECONDS` -- cap on reactive backoff (default 7200 = 2h)
- `PULSE_GOAL_OWNER` -- target for goal-mode wakes (default `claude`)
- `PULSE_GOAL_MIN_INTERVAL_SECONDS` -- owner-level floor on goal-mode wakes regardless of HEAD churn (default 1800 = 30 min); a per-`(goal_owner, HEAD-sha)` check applies once the floor has elapsed
- `PULSE_VERBOSE` -- "1" logs owner-active happy-path events
- `PULSE_ONCE` -- "1" same as `--once`
- `PULSE_NOW_EPOCH` -- override "now" for tests (epoch seconds)

## Audit log

`.tandem/pulse.log` (JSONL, append-only). Event kinds:

- `wake-sent` -- reactive wake delivered (wake.sh exit 0)
- `wake-failed` -- wake.sh exited non-zero (carries `wake_exit_code`, `wake_stderr`); loud stderr alert
- `dead-tty` -- TTY validity check failed (carries `reason`: `missing` | `empty` | `not-char-device` | `not-writable` | `not-isatty`); loud stderr alert
- `rate-limited` -- reactive wake suppressed by exponential backoff
- `idle-prompt` -- goal-mode wake delivered
- `no-active-task` -- saw missing state.json but suppressed by goal-mode rate-limit
- `invalid-state` -- state.json is malformed, zero-byte, or has empty owner/updated; no-op
- `owner-active` -- reactive happy path (only emitted when `PULSE_VERBOSE=1`)

## Goal-owner TTY requirement

Goal mode only does work when the configured `PULSE_GOAL_OWNER` has a valid TTY registered (`.tandem/<goal_owner>.tty` points at a writable interactive terminal). If that TTY is missing or invalid, pulse emits a `dead-tty` event and a loud stderr alert -- the operator restarts the agent's CLI (typically via the launcher script) to register a fresh TTY.
