#!/usr/bin/env bash
# herdr-status.sh — Claude Code hook: show the Agency agent identity in Herdr
#
# What Problem: Terminal integration was Ghostty-only (ghostty-status.sh), and
# Ghostty has no Windows build, so under WSL an agent's pane carried no Agency
# identity at all. Herdr (https://herdr.dev) is a terminal workspace manager
# for coding agents that runs on Linux/WSL/macOS and has an API for exactly
# this.
#
# How & Why: Herdr's own Claude integration already reports lifecycle state
# (idle / working / blocked) for every pane, so this hook does NOT report
# state — two reporters would fight. It adds the one thing Herdr cannot know:
# which Agency agent is in the pane. Display-only metadata, own source id
# ("agency"), so it never touches Herdr's agent detection.
#
#   SessionStart -> display agent = <agent>, title = <repo>/<principal>/<agent>
#   SessionEnd   -> cleared
#
# Tab label. Herdr draws agent state in its sidebar, not in the tab bar, so a
# row of agent tabs looks the same whether an agent is busy or waiting for
# you. Ghostty users had that at a glance from the tab icon. This hook gives
# the tab label the same three symbols, derived from Claude Code's own events:
#
#   ◑ working    UserPromptSubmit, PostToolUse
#   ○ your turn  SessionStart, Stop, idle Notification
#   ⚠ attention  Notification (permission prompt, elicitation)
#
# That is a label, not a second state report: nothing is sent to Herdr's
# lifecycle API. The tab's own label is kept ("○ api-work"); a default numeric
# label becomes the agent name ("○ captain"). SessionEnd puts the original
# label back. The last state is cached per pane, so a repeated event costs one
# file read and no Herdr call. Set AGENCY_HERDR_TAB_STATE=0 to turn it off.
#
# Reads the event from stdin JSON. Silent failure — never blocks Claude Code.
# No-op outside Herdr (HERDR_ENV != 1), so it is safe to register everywhere.
#
# Written: 2026-11-24 for the WSL/Ubuntu port.

trap 'exit 0' ERR

# --- Guards: only inside a Herdr-managed pane, with the CLI available ---
[[ "${HERDR_ENV:-}" == "1" ]] || exit 0
[[ -n "${HERDR_PANE_ID:-}" ]] || exit 0
HERDR_BIN="${HERDR_BIN_PATH:-herdr}"
command -v "$HERDR_BIN" > /dev/null 2>&1 || exit 0

input=$(cat)

if command -v jq > /dev/null 2>&1; then
    event=$(printf '%s' "$input" | jq -r '.hook_event_name // .event // ""' 2>/dev/null) || event=""
else
    event=$(printf '%s' "$input" | grep -o '"hook_event_name":"[^"]*"' | head -1 | cut -d'"' -f4) || event=""
fi

report() {
    # Bounded: a stuck Herdr server must not hold up the session.
    if command -v timeout > /dev/null 2>&1; then
        timeout 2 "$HERDR_BIN" pane report-metadata "$HERDR_PANE_ID" --source agency "$@" > /dev/null 2>&1 || true
    else
        "$HERDR_BIN" pane report-metadata "$HERDR_PANE_ID" --source agency "$@" > /dev/null 2>&1 || true
    fi
}

# --- Tab label with a state symbol -------------------------------------------

SYM_WORKING="◑" SYM_IDLE="○" SYM_ATTENTION="⚠"
# Per-user state only: the runtime dir, else ~/.cache — never a shared /tmp.
STATE_DIR="${XDG_RUNTIME_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}}/agency-herdr"
STATE_FILE="$STATE_DIR/$(printf '%s' "$HERDR_PANE_ID" | tr -c 'A-Za-z0-9_.-' '_').tab"

# The state directory must be a real directory we own, mode 700.
state_dir_ok() {
    [[ -d "$STATE_DIR" ]] || mkdir -p -m 700 "$STATE_DIR" 2> /dev/null || return 1
    [[ -d "$STATE_DIR" && ! -L "$STATE_DIR" && -O "$STATE_DIR" ]]
}

# write_state <state> <orig> <base>: atomic, and never through a symlink.
write_state() {
    state_dir_ok || return 1
    local tmp
    tmp=$(mktemp "$STATE_DIR/.tab.XXXXXX" 2> /dev/null) || return 1
    printf '%s\n%s\n%s\n' "$1" "$2" "$3" > "$tmp" 2> /dev/null || { rm -f "$tmp"; return 1; }
    mv -f "$tmp" "$STATE_FILE" 2> /dev/null || { rm -f "$tmp"; return 1; }
}

# A state file is only trusted if it is a regular file of ours.
state_file_ok() {
    [[ -f "$STATE_FILE" && ! -L "$STATE_FILE" && -O "$STATE_FILE" ]]
}

hcall() {
    if command -v timeout > /dev/null 2>&1; then
        timeout 2 "$HERDR_BIN" "$@" 2> /dev/null
    else
        "$HERDR_BIN" "$@" 2> /dev/null
    fi
}

tab_enabled() {
    [[ "${AGENCY_HERDR_TAB_STATE:-1}" != "0" && -n "${HERDR_TAB_ID:-}" ]]
}

# tab_begin <agent>: remember the tab's own label, then show "your turn".
tab_begin() {
    tab_enabled || return 0
    command -v jq > /dev/null 2>&1 || return 0
    local agent="$1" orig base
    orig=$(hcall tab get "$HERDR_TAB_ID" | jq -r '.result.tab.label // ""' 2> /dev/null) || orig=""
    # A label we wrote earlier (session restarted in the same tab): unwrap it.
    if state_file_ok; then
        local prev_orig prev_base
        prev_orig=$(sed -n 2p "$STATE_FILE" 2> /dev/null) || prev_orig=""
        prev_base=$(sed -n 3p "$STATE_FILE" 2> /dev/null) || prev_base=""
        case "$orig" in
            "$SYM_WORKING $prev_base"|"$SYM_IDLE $prev_base"|"$SYM_ATTENTION $prev_base") orig="$prev_orig" ;;
        esac
    fi
    base="$orig"
    [[ -z "$base" || "$base" =~ ^[0-9]+$ ]] && base="$agent"
    [[ -n "$base" ]] || return 0
    write_state "idle" "$orig" "$base" || return 0
    hcall tab rename "$HERDR_TAB_ID" "$SYM_IDLE $base" > /dev/null || true
}

# tab_state <working|idle|attention>: relabel only when the state changes.
tab_state() {
    tab_enabled || return 0
    # No SessionStart seen (session resumed, or the hook was registered while
    # it ran): pick the tab up now, naming it from the environment if needed.
    if ! state_file_ok; then
        tab_begin "${CLAUDE_AGENT_NAME:-${CLAUDE_SESSION_NAME:-${AGENTNAME:-}}}"
        state_file_ok || return 0
    fi
    local new="$1" cur orig base sym
    { IFS= read -r cur; IFS= read -r orig; IFS= read -r base; } < "$STATE_FILE" || true
    [[ "$cur" == "$new" || -z "$base" ]] && return 0
    case "$new" in
        working)   sym="$SYM_WORKING" ;;
        attention) sym="$SYM_ATTENTION" ;;
        *)         sym="$SYM_IDLE" ;;
    esac
    write_state "$new" "$orig" "$base" || return 0
    hcall tab rename "$HERDR_TAB_ID" "$sym $base" > /dev/null || true
}

# tab_end: give the tab its own label back.
tab_end() {
    state_file_ok || return 0
    local cur orig base
    { IFS= read -r cur; IFS= read -r orig; IFS= read -r base; } < "$STATE_FILE" || true
    rm -f "$STATE_FILE" 2> /dev/null || true
    tab_enabled || return 0
    [[ -n "$orig" ]] || orig="$base"
    [[ -n "$orig" ]] && hcall tab rename "$HERDR_TAB_ID" "$orig" > /dev/null || true
}

case "${event:-}" in
    SessionStart)
        HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        IDENTITY_TOOL="$HOOK_DIR/../tools/agent-identity"
        address="" agent=""
        if [[ -x "$IDENTITY_TOOL" ]]; then
            address=$("$IDENTITY_TOOL" 2>/dev/null) || address=""
            agent=$("$IDENTITY_TOOL" --agent 2>/dev/null) || agent=""
        fi
        # Fallbacks mirror ghostty-status.sh: explicit names, then the branch.
        [[ -n "$agent" ]] || agent="${CLAUDE_AGENT_NAME:-${CLAUDE_SESSION_NAME:-${AGENTNAME:-}}}"
        if [[ -z "$agent" ]] && command -v git > /dev/null 2>&1; then
            agent=$(git branch --show-current 2>/dev/null) || agent=""
        fi
        [[ -n "$agent" ]] || exit 0
        # Single line, no control characters, bounded length.
        agent=$(printf '%s' "$agent" | tr -d '\000-\037' | cut -c1-48)
        address=$(printf '%s' "${address:-$agent}" | tr -d '\000-\037' | cut -c1-96)
        report --display-agent "$agent" --title "$address"
        tab_begin "$agent"
        ;;
    SessionEnd)
        report --clear-display-agent --clear-title
        tab_end
        ;;
    UserPromptSubmit|PostToolUse)
        tab_state working
        ;;
    Stop)
        tab_state idle
        ;;
    Notification)
        ntype=""
        if command -v jq > /dev/null 2>&1; then
            ntype=$(printf '%s' "$input" | jq -r '.notification_type // ""' 2> /dev/null) || ntype=""
        fi
        case "$ntype" in
            idle_prompt) tab_state idle ;;
            *)           tab_state attention ;;
        esac
        ;;
esac

exit 0
