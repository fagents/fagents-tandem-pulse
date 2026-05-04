#!/usr/bin/env bash
# fagents-tandem-pulse install -- adds bin/pulse.sh to a project's
# .tandem/bin/, plus the tandem-pulse skill for Claude Code / Codex CLI
# if those are present.
#
# Prerequisite: fagents-tandem already installed in the target project
# (.tandem/bin/ must exist).
#
# Usage:
#   bash install.sh                  # install into PWD
#   bash install.sh /path/to/project # install into an explicit project
#   bash install.sh --update [path]  # refresh installed pulse.sh + skill
#                                    # (use this on existing v1 deployments
#                                    # to pick up blocker-aware behavior)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
UPDATE=""
PROJECT_DIR="$PWD"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --update)  UPDATE=1; shift ;;
        --help|-h)
            sed -n '2,/^$/p' "$0" | sed -E 's/^# ?//'
            exit 0
            ;;
        *)
            PROJECT_DIR="$1"
            shift
            ;;
    esac
done

PROJECT_DIR="$(cd "$PROJECT_DIR" && pwd)"
TANDEM_DIR="$PROJECT_DIR/.tandem"

[[ -d "$TANDEM_DIR" ]] || { echo "install.sh: $TANDEM_DIR missing." >&2; \
    echo "  Run fagents-tandem setup.sh first to set up the tandem protocol layer." >&2; exit 1; }
[[ -d "$TANDEM_DIR/bin" ]] || { echo "install.sh: $TANDEM_DIR/bin missing." >&2; \
    echo "  Run fagents-tandem setup.sh first." >&2; exit 1; }

echo "=== fagents-tandem-pulse install ==="
echo ""
echo "Target project: $PROJECT_DIR"
echo ""

# Copy pulse.sh (always refresh)
cp "$SCRIPT_DIR/bin/pulse.sh" "$TANDEM_DIR/bin/pulse.sh"
chmod +x "$TANDEM_DIR/bin/pulse.sh"
echo "  Installed .tandem/bin/pulse.sh"

# Install skill for Claude
if command -v claude &>/dev/null; then
    CLAUDE_SKILL_DIR="$HOME/.claude/skills/tandem-pulse"
    mkdir -p "$CLAUDE_SKILL_DIR"
    cp "$SCRIPT_DIR/skill/SKILL.md" "$CLAUDE_SKILL_DIR/SKILL.md"
    echo "  Installed Claude skill: ~/.claude/skills/tandem-pulse/"
fi

# Install skill for Codex (respect CODEX_HOME, mirroring fagents-tandem/setup.sh)
if command -v codex &>/dev/null; then
    CODEX_SKILL_DIR="${CODEX_HOME:-$HOME/.codex}/skills/tandem-pulse"
    mkdir -p "$CODEX_SKILL_DIR"
    cp "$SCRIPT_DIR/skill/SKILL.md" "$CODEX_SKILL_DIR/SKILL.md"
    echo "  Installed Codex skill: ${CODEX_HOME:-~/.codex}/skills/tandem-pulse/"
fi

echo ""
echo "=== Install complete ==="
echo ""
echo "Run pulse from inside the project:"
echo "  bash .tandem/bin/pulse.sh                 # daemon mode"
echo "  bash .tandem/bin/pulse.sh --once          # one tick (test/cron)"
echo ""
if [[ -z "$UPDATE" ]]; then
    echo "Recommended: run pulse in a separate tmux/screen pane alongside"
    echo "the launchers so it survives terminal close."
fi
