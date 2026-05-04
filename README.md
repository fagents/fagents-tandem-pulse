# fagents-tandem-pulse

Continuity layer for [fagents-tandem](https://github.com/fagents/fagents-tandem) projects. A single bash tool that:

- pokes the current state owner when they are idle (**reactive mode**)
- nudges the configured goal owner toward goal-aware reasoning when there is no active task (**goal mode**)
- skips wakes and fires a rate-limited stderr alert when the team is on a confirmed blocker (**blocked mode**, v2); also exposes block-lifecycle subcommands (`propose-block` / `confirm-block` / `deny-block` / `unblock` / `blockers`)

Read-only on tandem handoff state. Owns its own files at `.tandem/pulse.log`, `.tandem/pulse-blocker.json`, `.tandem/pulse-pending-block.json`. No daemon dependencies beyond bash, jq, and python3 (already required by `wake.sh`).

## Prerequisite

`fagents-tandem` already installed in your project (i.e. `.tandem/bin/handoff.sh` and friends exist). pulse is an add-on; it does not stand alone.

## Install

```bash
git clone <wherever-this-lives> path/to/fagents-tandem-pulse
cd your-project
bash path/to/fagents-tandem-pulse/install.sh
```

This adds `bin/pulse.sh` to your project's `.tandem/bin/` and installs the `tandem-pulse` skill into `~/.claude/skills/` and `${CODEX_HOME:-$HOME/.codex}/skills/` if those CLIs are present.

## Run

```bash
bash .tandem/bin/pulse.sh                 # daemon mode (loops)
bash .tandem/bin/pulse.sh --once          # one tick (cron / tests)
```

Auto-discovers the project from its own location. Pass an explicit path (`bash .tandem/bin/pulse.sh /path/to/project`) when invoking from cron / launchd / a different cwd.

Recommended: run pulse in a separate tmux/screen pane alongside the agent launchers so it survives terminal close.

## Modes

### Reactive mode (existing watchdog behavior)

State.json shows owner + idle past `PULSE_THRESHOLD_SECONDS` (default 1800 = 30 min). pulse validates the owner's TTY (5-step check including `os.isatty`), then sends a wake via the project's `wake.sh`. Wake success / failure distinguished via wake.sh exit code: 0 = `wake-sent`, non-zero = `wake-failed` (loud stderr alert + log entry with the captured stderr).

Repeated wakes for the same `(owner, updated)` are rate-limited with exponential backoff (factor 2, capped at `PULSE_MAX_BACKOFF_SECONDS` = 7200 = 2 h). State transitions reset the rate-limit window.

### Goal mode

State.json is **missing entirely** -- the operator ran `handoff.sh done`, or the project is fresh. pulse wakes the configured goal owner (default `claude`, override via `PULSE_GOAL_OWNER`) with a direction message:

```
[pulse]: no active task in <project>. Read PROJECT.md and OBJECTIVES.md;
act on unblocked Next items with bash .tandem/bin/feature "...", or
propose next features when the queue is empty.
```

Logged as `idle-prompt`. Rate-limited in two steps: an owner-level `PULSE_GOAL_MIN_INTERVAL_SECONDS` floor (default 1800 = 30 min) suppresses any goal-mode wake within the window regardless of HEAD churn; once that floor has elapsed, a per-`(goal_owner, current-HEAD-sha)` check still suppresses repeat wakes at the same HEAD. So fresh commits unblock goal mode only after the minimum interval has elapsed; the same HEAD stays suppressed indefinitely. Non-git projects (or freshly init'd repos with zero commits) fall back to a stable `no-git` key.

Goal mode does **not** fire on:

- Zero-byte state.json (transient race during handoff.sh writes)
- Malformed JSON (parse failure)
- Valid JSON with empty `owner` or `updated` fields

Those log `invalid-state` and no-op, preserving robustness during in-flight handoff writes.

### Blocked mode (v2)

When `.tandem/pulse-blocker.json` exists (set via `bash .tandem/bin/pulse.sh confirm-block` after both agents agree they have hit a real human-only blocker), the daemon tick:

- **Skips both reactive AND goal-mode wakes** -- the blocker check is the highest-precedence branch in `run_tick`. An absent state.json + present blocker file does NOT trigger goal mode.
- **Fires a loud stderr alert** every `PULSE_BLOCKER_ALERT_INTERVAL_SECONDS` (default 1800 = 30 min): `[pulse] BLOCKED: <project> -- <category> -- <reason>` (reason capped at 200 chars + `... (full reason in pulse-blocker.json)` if longer).
- **Logs `blocker-pending`** with `alert_fired=1` on alert-firing ticks (~48 events/day during a sustained block, not per-tick).

Note that the daemon stderr is the **operator** signal (one line in the pulse pane every 30 min). Agent delivery happens once at confirm-block time via direct TTY wake.

#### Block lifecycle

Two-key proposal flow with category gate, evidence requirement, and 30-min timeout. `propose-block`, `confirm-block`, and `deny-block` are all rejected when an active blocker exists (you must `unblock` first).

```bash
# Agent A proposes (must be claude or codex)
bash .tandem/bin/pulse.sh propose-block --from claude --category credential \
    --reason "TRIED: cf pages deploy --project-name <project>; ERROR: 401 unauthorized; NEEDS: cloudflare API token at \$HOME/.env"

# Agent B reviews (B != A; self-confirm forbidden)
bash .tandem/bin/pulse.sh confirm-block --from codex
# OR
bash .tandem/bin/pulse.sh deny-block --from codex --reason "you didn't try Y first; keep going"

# Human resolves and unblocks
bash .tandem/bin/pulse.sh unblock
bash .tandem/bin/pulse.sh unblock --note "added token to .env"

# Agent self-unblock (must include --note explaining how they unstuck themselves)
bash .tandem/bin/pulse.sh unblock --from claude --note "found token in $HOME/.env"

# Audit
bash .tandem/bin/pulse.sh blockers
```

**Categories**: `credential`, `external-access`, `decision`, `resource`. **Evidence regex**: reason must contain `TRIED:` AND `ERROR:` AND `NEEDS:` substrings.

**Tandem stays untouched**: the blocker mechanism does NOT modify `fagents-tandem/bin/handoff.sh`. The convention "do not advance state while blocked" is enforced by the agent skill, not by tandem code. After `confirm-block`, pulse wakes both agents with an explicit `STOP. Do not run handoff.sh next/accept/...` message; the agents follow the convention because they read the skill.

## Tunables (env vars)

| Var | Default | Effect |
|---|---|---|
| `PULSE_THRESHOLD_SECONDS` | 1800 | Reactive idle threshold |
| `PULSE_INTERVAL_SECONDS` | 300 | Daemon poll interval |
| `PULSE_BACKOFF_FACTOR` | 2 | Reactive backoff multiplier |
| `PULSE_MAX_BACKOFF_SECONDS` | 7200 | Cap on reactive backoff |
| `PULSE_GOAL_OWNER` | `claude` | Target for goal-mode wakes |
| `PULSE_GOAL_MIN_INTERVAL_SECONDS` | 1800 | Owner-level floor on goal-mode wakes (any HEAD); per-`(owner, HEAD-sha)` check applies after the floor elapses |
| `PULSE_BLOCKER_ALERT_INTERVAL_SECONDS` | 1800 | Rate-limit window for the loud `[pulse] BLOCKED` stderr alert; one alert + log entry per window per project |
| `PULSE_PENDING_BLOCK_TIMEOUT_SECONDS` | 1800 | Pending block proposal expiry (operator should not need to tune; lowered in tests) |
| `PULSE_VERBOSE` | (unset) | `1` = log `owner-active` happy-path events plus `blocker-pending-rate-limited` (silent rate-limit ticks) for diagnostics |
| `PULSE_ONCE` | (unset) | `1` same as `--once` |
| `PULSE_NOW_EPOCH` | (unset) | Test-only: override "now" |

## Audit log

`.tandem/pulse.log` (JSONL, append-only).

| Event kind | When |
|---|---|
| `wake-sent` | reactive wake delivered (wake.sh exit 0) |
| `wake-failed` | wake.sh exited non-zero; loud stderr alert |
| `dead-tty` | TTY validity check failed; carries `reason`; loud stderr alert |
| `rate-limited` | reactive wake suppressed by exponential backoff |
| `idle-prompt` | goal-mode wake delivered |
| `no-active-task` | saw missing state.json but suppressed by goal-mode rate-limit |
| `invalid-state` | state.json malformed / zero-byte / empty fields; no-op |
| `owner-active` | reactive happy path (only with `PULSE_VERBOSE=1`) |
| `blocker-proposed` | one agent proposed a block (carries `proposer`, `category`, `reason`, `expires_at`) |
| `block-proposal-rejected` | propose-block validation failed (carries `from`, `category`, `rejection_reason`) |
| `blocker-proposal-expired` | pending proposal aged out without partner confirm |
| `blocker-confirmed` | partner confirmed the block |
| `blocker-denied` | partner denied the block (carries `deny_reason`) |
| `blocker-set` | pulse-blocker.json written (carries `category`, `reason`, `blocked_by_proposer`, `blocked_by_confirmer`) |
| `blocker-cleared` | pulse-blocker.json removed by unblock (carries `unblocker`, `note`) |
| `blocker-pending` | daemon tick observed pulse-blocker.json present and rate-limited stderr alert fired (carries `alert_fired=1`) |
| `blocker-pending-rate-limited` | daemon tick observed blocker but within alert interval (only with `PULSE_VERBOSE=1`) |

## Tests

```bash
bash test/test_pulse.sh
shellcheck bin/pulse.sh test/test_pulse.sh install.sh
```

## What pulse is not

- Not a process supervisor -- it nudges idle owners but does not restart, kill, or supervise the agent CLIs
- Not a strategist -- the goal-mode wake delegates direction-thinking to the live agent session, leveraging its full project context; pulse does not run a fresh `claude -p` of its own
- Not a queue editor -- pulse never writes to `OBJECTIVES.md` or any handoff file; the agent reads goal context and decides

## License

MIT. See [LICENSE](LICENSE).
