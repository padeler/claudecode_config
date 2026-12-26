#!/bin/bash
input=$(cat)

MODEL=$(echo "$input" | jq -r '.model.display_name')
MODEL_ID=$(echo "$input" | jq -r '.model.id')
TRANSCRIPT=$(echo "$input" | jq -r '.transcript_path')
DIR=$(echo "$input" | jq -r '.workspace.current_dir')
COST=$(echo "$input" | jq -r '.cost.total_cost_usd // 0')
PCT=$(echo "$input" | jq -r '.context_window.used_percentage // 0' | cut -d. -f1)
CTX_SIZE=$(echo "$input" | jq -r '.context_window.context_window_size // 0')
CTX_K=$((CTX_SIZE / 1000))
# Tokens currently in context, counted as in claude_statusline_subagents.sh.
# current_usage is null until the first API response.
TOKENS=$(echo "$input" | jq -r '.context_window.current_usage
    | (.input_tokens // 0) + (.cache_read_input_tokens // 0)
    + (.cache_creation_input_tokens // 0) + (.output_tokens // 0)')
DURATION_MS=$(echo "$input" | jq -r '.cost.total_duration_ms // 0')

CYAN='\033[36m'; GREEN='\033[32m'; YELLOW='\033[33m'; RED='\033[31m'; RESET='\033[0m'

format_tokens() {
    local tokens=$1
    if [ "$tokens" -ge 1000000 ]; then
        printf '%d.%dM' $((tokens / 1000000)) $(((tokens % 1000000) / 100000))
    else
        printf '%dk' $((tokens / 1000))
    fi
}

# Pick bar color based on context usage
if [ "$PCT" -ge 90 ]; then BAR_COLOR="$RED"
elif [ "$PCT" -ge 70 ]; then BAR_COLOR="$YELLOW"
else BAR_COLOR="$GREEN"; fi

FILLED=$((PCT / 10)); EMPTY=$((10 - FILLED))
printf -v FILL "%${FILLED}s"; printf -v PAD "%${EMPTY}s"
BAR="${FILL// /█}${PAD// /░}"

MINS=$((DURATION_MS / 60000)); SECS=$(((DURATION_MS % 60000) / 1000))

BRANCH=""
git rev-parse --git-dir > /dev/null 2>&1 && BRANCH=" | 🌿 $(git branch --show-current 2>/dev/null)"

COST_FMT=$(printf '$%.2f' "$COST")

echo -e "${CYAN}[$MODEL | ${CTX_K}k]${RESET} 📁 ${DIR##*/}$BRANCH | ${BAR_COLOR}${BAR}${RESET} ${PCT}% $(format_tokens "$TOKENS") | ${YELLOW}${COST_FMT}${RESET} | ⏱️ ${MINS}m ${SECS}s"

# One extra line per subagent, showing its own context usage.
~/.claude/claude_statusline_subagents.sh "$TRANSCRIPT" "$MODEL_ID" "$CTX_SIZE"
