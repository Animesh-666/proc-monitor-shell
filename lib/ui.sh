#!/usr/bin/env bash
# ==============================================================================
# lib/ui.sh — Terminal UI, Dark ANSI Theme, Box Drawing & Cursor Control
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Handles terminal capability detection (256-color vs 16-color, UTF-8 vs ASCII),
# flicker-free cursor primitives (tput), ASCII/UTF-8 progress bars, and aligned
# box rendering without subshell-heavy formatting overhead.
# ==============================================================================

# Prevent duplicate sourcing when multiple library modules load ui.sh
[[ -n "${_PROC_MON_UI_LOADED:-}" ]] && return 0
readonly _PROC_MON_UI_LOADED=1

# ------------------------------------------------------------------------------
# Global UI State & Theme Variables
# ------------------------------------------------------------------------------
UI_IS_TTY=0
UI_HAS_COLOR=0
UI_CHARSET="ascii"
UI_COLS=100
UI_ROWS=30
UI_CURSOR_HIDDEN=0

# ANSI color tokens (populated by ui_init)
C_RESET=""
C_BOLD=""
C_DIM=""
C_GREEN=""
C_CYAN=""
C_AMBER=""
C_RED=""
C_GRAY=""
C_WHITE=""
C_BG_HEADER=""

# Box-drawing & symbol tokens (populated by ui_init)
BOX_TL="+"
BOX_TR="+"
BOX_BL="+"
BOX_BR="+"
BOX_H="-"
BOX_V="|"
BOX_LT="+"
BOX_RT="+"
BOX_TT="+"
BOX_BT="+"
BOX_CROSS="+"
BAR_FILL="#"
BAR_EMPTY="-"
SYM_BULLET="*"
SYM_ARROW=">"
SYM_WARN="!"
SYM_LOCK="[LOCK]"
SYM_OK="[OK]"

# ------------------------------------------------------------------------------
# ui_init — Detect TTY, color depth, UTF-8 locale support, and terminal size
# Note: Must inspect LANG/LC_CTYPE BEFORE any numeric LC_ALL=C command overrides,
# so UTF-8 box drawing is not accidentally forced into ASCII fallback.
# ------------------------------------------------------------------------------
ui_init() {
    if [[ -t 1 ]]; then
        UI_IS_TTY=1
    else
        UI_IS_TTY=0
    fi

    # Detect UTF-8 terminal encoding from standard POSIX locale precedence
    local locale_str="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    local locale_lower="${locale_str,,}"
    if [[ "$locale_lower" == *"utf-8"* || "$locale_lower" == *"utf8"* ]]; then
        UI_CHARSET="utf8"
    else
        UI_CHARSET="ascii"
    fi

    # Configure box-drawing characters with automatic ASCII fallback
    if [[ "$UI_CHARSET" == "utf8" ]]; then
        BOX_TL="┌"
        BOX_TR="┐"
        BOX_BL="└"
        BOX_BR="┘"
        BOX_H="─"
        BOX_V="│"
        BOX_LT="├"
        BOX_RT="┤"
        BOX_TT="┬"
        BOX_BT="┴"
        BOX_CROSS="┼"
        BAR_FILL="█"
        BAR_EMPTY="░"
        SYM_BULLET="•"
        SYM_ARROW="▸"
        SYM_WARN="▲"
        SYM_LOCK="LOCK"
        SYM_OK="OK"
    else
        BOX_TL="+"
        BOX_TR="+"
        BOX_BL="+"
        BOX_BR="+"
        BOX_H="-"
        BOX_V="|"
        BOX_LT="+"
        BOX_RT="+"
        BOX_TT="+"
        BOX_BT="+"
        BOX_CROSS="+"
        BAR_FILL="#"
        BAR_EMPTY="-"
        SYM_BULLET="*"
        SYM_ARROW=">"
        SYM_WARN="!"
        SYM_LOCK="LOCK"
        SYM_OK="OK"
    fi

    # Enable ANSI colors on interactive TTYs (respecting NO_COLOR / FORCE_COLOR)
    UI_HAS_COLOR=0
    if [[ -z "${NO_COLOR:-}" ]] && [[ "$UI_IS_TTY" -eq 1 || "${FORCE_COLOR:-0}" == "1" ]]; then
        UI_HAS_COLOR=1
    fi

    if [[ "$UI_HAS_COLOR" -eq 1 ]]; then
        local color_count=0
        if command -v tput >/dev/null 2>&1; then
            color_count="$(tput colors 2>/dev/null || printf '0')"
        fi
        [[ "$color_count" =~ ^-?[0-9]+$ ]] || color_count=0

        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'

        # Prefer 256-color dark-console neon palette (#00FF88-style bright green)
        if (( color_count >= 256 )) || [[ "${TERM:-}" == *"256color"* ]] || [[ "${COLORTERM:-}" == *"truecolor"* ]] || [[ "${COLORTERM:-}" == *"24bit"* ]]; then
            C_GREEN=$'\033[38;5;48m'
            C_CYAN=$'\033[38;5;51m'
            C_AMBER=$'\033[38;5;214m'
            C_RED=$'\033[38;5;196m'
            C_GRAY=$'\033[38;5;244m'
            C_WHITE=$'\033[38;5;255m'
            C_BG_HEADER=$'\033[48;5;236m'
        else
            # Fallback to standard 8/16-color bright ANSI escapes (e.g., Linux tty1)
            C_GREEN=$'\033[1;32m'
            C_CYAN=$'\033[1;36m'
            C_AMBER=$'\033[1;33m'
            C_RED=$'\033[1;31m'
            if (( color_count >= 16 )); then
                C_GRAY=$'\033[0;90m'
            else
                C_GRAY=$'\033[0;37m'
            fi
            C_WHITE=$'\033[1;37m'
            C_BG_HEADER=$'\033[40m'
        fi
    else
        C_RESET=""
        C_BOLD=""
        C_DIM=""
        C_GREEN=""
        C_CYAN=""
        C_AMBER=""
        C_RED=""
        C_GRAY=""
        C_WHITE=""
        C_BG_HEADER=""
    fi

    ui_refresh_size
}

# ------------------------------------------------------------------------------
# ui_refresh_size — Query current terminal dimensions safely (handles resizes)
# ------------------------------------------------------------------------------
ui_refresh_size() {
    local cols="" rows=""

    if [[ "$UI_IS_TTY" -eq 1 ]] && command -v tput >/dev/null 2>&1; then
        cols="$(tput cols 2>/dev/null || true)"
        rows="$(tput lines 2>/dev/null || true)"
    fi

    if [[ ! "$cols" =~ ^[0-9]+$ || ! "$rows" =~ ^[0-9]+$ ]]; then
        if [[ "$UI_IS_TTY" -eq 1 ]] && command -v stty >/dev/null 2>&1; then
            local stty_out=""
            stty_out="$(stty size 2>/dev/null || true)"
            if [[ "$stty_out" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
                rows="${BASH_REMATCH[1]}"
                cols="${BASH_REMATCH[2]}"
            fi
        fi
    fi

    [[ "$cols" =~ ^[0-9]+$ ]] || cols="${COLUMNS:-100}"
    [[ "$rows" =~ ^[0-9]+$ ]] || rows="${LINES:-30}"
    [[ "$cols" =~ ^[0-9]+$ ]] || cols=100
    [[ "$rows" =~ ^[0-9]+$ ]] || rows=30

    (( cols < 40 )) && cols=40
    (( rows < 12 )) && rows=12

    UI_COLS="$cols"
    UI_ROWS="$rows"
}

# Compute balanced panel width that fits both 80-col lab terminals and wide monitors
ui_panel_width() {
    local w="$UI_COLS"
    (( w > 118 )) && w=118
    (( w < 76 )) && w=76
    printf '%d' "$w"
}

# ------------------------------------------------------------------------------
# Terminal & Cursor Primitives (Flicker-Free TUI Lifecycle)
# ------------------------------------------------------------------------------
ui_hide_cursor() {
    if [[ "$UI_IS_TTY" -eq 1 ]] && command -v tput >/dev/null 2>&1; then
        tput civis 2>/dev/null || true
        UI_CURSOR_HIDDEN=1
    fi
}

ui_show_cursor() {
    if [[ "$UI_IS_TTY" -eq 1 ]] && command -v tput >/dev/null 2>&1; then
        tput cnorm 2>/dev/null || true
        UI_CURSOR_HIDDEN=0
    fi
}

ui_clear_screen() {
    if [[ "$UI_IS_TTY" -eq 1 ]]; then
        if command -v tput >/dev/null 2>&1; then
            tput clear 2>/dev/null || printf '\033[2J\033[H'
        else
            printf '\033[2J\033[H'
        fi
    fi
}

ui_cursor_home() {
    if [[ "$UI_IS_TTY" -eq 1 ]]; then
        if command -v tput >/dev/null 2>&1; then
            tput cup 0 0 2>/dev/null || printf '\033[H'
        else
            printf '\033[H'
        fi
    fi
}

ui_clear_to_end() {
    if [[ "$UI_IS_TTY" -eq 1 ]]; then
        if command -v tput >/dev/null 2>&1; then
            tput ed 2>/dev/null || printf '\033[J'
        else
            printf '\033[J'
        fi
    fi
}

ui_clear_line() {
    if [[ "$UI_IS_TTY" -eq 1 ]]; then
        if command -v tput >/dev/null 2>&1; then
            tput el 2>/dev/null || printf '\033[K'
        else
            printf '\033[K'
        fi
    fi
}

# Safe cleanup helper intended for `trap cleanup EXIT INT TERM`
ui_restore_terminal() {
    if [[ -t 0 ]] && command -v stty >/dev/null 2>&1; then
        # Restore echo in case an interrupt occurred during masked password input
        stty echo 2>/dev/null || true
    fi
    ui_show_cursor
    printf '%s' "${C_RESET}"
}

# ------------------------------------------------------------------------------
# String & ANSI Measurement Utilities (Pure Bash, Zero Subshells Where Needed)
# ------------------------------------------------------------------------------

# Repeat a single character N times without spawning external processes
ui_repeat_char() {
    local ch="$1"
    local count="$2"
    local buf=""

    (( count <= 0 )) && return 0
    printf -v buf '%*s' "$count" ''
    buf="${buf// /$ch}"
    printf '%s' "$buf"
}

# Strip ANSI CSI escape sequences so column widths align accurately
ui_strip_ansi() {
    local s="$1"
    local esc=$'\033'
    local re="^([^${esc}]*)${esc}\[[0-9;?]*[a-zA-Z](.*)$"
    while [[ "$s" =~ $re ]]; do
        s="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    done
    printf '%s' "$s"
}

# Compute visible character count into global _UI_VIS_LEN without spawning a subshell
_ui_measure_visible() {
    local s="$1"
    local esc=$'\033'
    local re="^([^${esc}]*)${esc}\[[0-9;?]*[a-zA-Z](.*)$"
    while [[ "$s" =~ $re ]]; do
        s="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    done
    _UI_VIS_LEN="${#s}"
}

# Truncate plain or ANSI-colored text to max visible columns into _UI_FIT_OUT
_ui_fit_ansi() {
    local input="$1"
    local max_vis="$2"
    local esc=$'\033'

    _ui_measure_visible "$input"
    if (( _UI_VIS_LEN <= max_vis )); then
        _UI_FIT_OUT="$input"
        _UI_FIT_LEN="$_UI_VIS_LEN"
        return 0
    fi

    if (( max_vis <= 0 )); then
        _UI_FIT_OUT=""
        _UI_FIT_LEN=0
        return 0
    fi

    local target_vis="$max_vis"
    local add_ellipsis=0
    if (( max_vis > 3 )); then
        target_vis=$(( max_vis - 3 ))
        add_ellipsis=1
    fi

    local out=""
    local vis=0
    local i=0
    local len="${#input}"
    local ch="" rest=""
    local re_csi="^(${esc}\[[0-9;?]*[a-zA-Z])"

    while (( i < len )); do
        ch="${input:i:1}"
        if [[ "$ch" == "$esc" ]]; then
            rest="${input:i}"
            if [[ "$rest" =~ $re_csi ]]; then
                out+="${BASH_REMATCH[1]}"
                (( i += ${#BASH_REMATCH[1]} ))
                continue
            fi
        fi

        if (( vis >= target_vis )); then
            break
        fi
        out+="$ch"
        (( vis += 1 ))
        (( i += 1 ))
    done

    if (( add_ellipsis == 1 )); then
        out+="..."
        (( vis += 3 ))
    fi

    out+="${C_RESET}"
    _UI_FIT_OUT="$out"
    _UI_FIT_LEN="$vis"
}

# Truncate a plain text string cleanly to max length
ui_truncate() {
    local text="$1"
    local max_len="$2"
    if (( max_len <= 0 )); then
        printf ''
    elif (( ${#text} <= max_len )); then
        printf '%s' "$text"
    elif (( max_len <= 3 )); then
        printf '%s' "${text:0:max_len}"
    else
        printf '%s...' "${text:0:max_len-3}"
    fi
}

# ------------------------------------------------------------------------------
# Box-Drawing Primitives
# ------------------------------------------------------------------------------
ui_box_top() {
    local width="${1:-$(ui_panel_width)}"
    local border_color="${2:-$C_GREEN}"
    local inner=$(( width - 2 ))
    (( inner < 2 )) && inner=2
    local line=""
    line="$(ui_repeat_char "$BOX_H" "$inner")"
    printf '%s%s%s%s%s\n' "$border_color" "$BOX_TL" "$line" "$BOX_TR" "$C_RESET"
}

ui_box_bottom() {
    local width="${1:-$(ui_panel_width)}"
    local border_color="${2:-$C_GREEN}"
    local inner=$(( width - 2 ))
    (( inner < 2 )) && inner=2
    local line=""
    line="$(ui_repeat_char "$BOX_H" "$inner")"
    printf '%s%s%s%s%s\n' "$border_color" "$BOX_BL" "$line" "$BOX_BR" "$C_RESET"
}

ui_box_divider() {
    local width="${1:-$(ui_panel_width)}"
    local border_color="${2:-$C_GREEN}"
    local inner=$(( width - 2 ))
    (( inner < 2 )) && inner=2
    local line=""
    line="$(ui_repeat_char "$BOX_H" "$inner")"
    printf '%s%s%s%s%s\n' "$border_color" "$BOX_LT" "$line" "$BOX_RT" "$C_RESET"
}

ui_box_row() {
    local content="$1"
    local width="${2:-$(ui_panel_width)}"
    local border_color="${3:-$C_GREEN}"
    local inner=$(( width - 4 ))
    (( inner < 1 )) && inner=1

    _ui_fit_ansi "$content" "$inner"
    local pad=$(( inner - _UI_FIT_LEN ))
    local spaces=""
    if (( pad > 0 )); then
        printf -v spaces '%*s' "$pad" ''
    fi

    printf '%s%s%s %s%s%s %s%s%s\n' \
        "$border_color" "$BOX_V" "$C_RESET" \
        "$_UI_FIT_OUT" "$C_RESET" "$spaces" \
        "$border_color" "$BOX_V" "$C_RESET"
}

# Render one bordered row with left-aligned text and right-aligned text
ui_box_split_row() {
    local left_text="$1"
    local right_text="$2"
    local width="${3:-$(ui_panel_width)}"
    local border_color="${4:-$C_GREEN}"
    local inner=$(( width - 4 ))
    (( inner < 4 )) && inner=4

    _ui_measure_visible "$right_text"
    local right_len="$_UI_VIS_LEN"
    local max_left=$(( inner - right_len - 1 ))

    if (( max_left < 4 )); then
        ui_box_row "${left_text} ${right_text}" "$width" "$border_color"
        return 0
    fi

    _ui_fit_ansi "$left_text" "$max_left"
    local gap=$(( inner - _UI_FIT_LEN - right_len ))
    local spaces=""
    if (( gap > 0 )); then
        printf -v spaces '%*s' "$gap" ''
    fi

    printf '%s%s%s %s%s%s%s%s %s%s%s\n' \
        "$border_color" "$BOX_V" "$C_RESET" \
        "$_UI_FIT_OUT" "$C_RESET" "$spaces" "$right_text" "$C_RESET" \
        "$border_color" "$BOX_V" "$C_RESET"
}

ui_draw_rule() {
    local width="${1:-$(ui_panel_width)}"
    local color="${2:-$C_GRAY}"
    local ch="${3:-$BOX_H}"
    local line=""
    line="$(ui_repeat_char "$ch" "$width")"
    printf '%s%s%s\n' "$color" "$line" "$C_RESET"
}

ui_banner() {
    local title="$1"
    local subtitle="${2:-}"
    local width="${3:-$(ui_panel_width)}"
    local border_color="${4:-$C_GREEN}"

    ui_box_top "$width" "$border_color"
    ui_box_row "${C_BOLD}${C_CYAN}${title}${C_RESET}" "$width" "$border_color"
    if [[ -n "$subtitle" ]]; then
        ui_box_row "${C_GRAY}${subtitle}${C_RESET}" "$width" "$border_color"
    fi
    ui_box_bottom "$width" "$border_color"
}

# ------------------------------------------------------------------------------
# Metric Visualization: Progress Bars, Threshold Colors & Status Badges
# ------------------------------------------------------------------------------

# Convert numeric string (float or integer) to clamped integer 0..100 in _UI_PCT_INT
_ui_pct_to_int() {
    local raw="${1:-0}"
    raw="${raw//%/}"
    raw="${raw// /}"

    if [[ ! "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        _UI_PCT_INT=0
        return 0
    fi

    local int_part="${raw%%.*}"
    local dec_digit=0
    if [[ "$raw" == *.* ]]; then
        local dec_str="${raw#*.}"
        dec_digit="${dec_str:0:1}"
        [[ "$dec_digit" =~ ^[0-9]$ ]] || dec_digit=0
    fi

    # Force base-10 parsing (10#) so values like "08" never trigger Bash octal errors
    local val=$(( 10#$int_part + (dec_digit >= 5 ? 1 : 0) ))
    (( val < 0 )) && val=0
    (( val > 100 )) && val=100
    _UI_PCT_INT="$val"
}

# Echo the appropriate ANSI color token for a given percentage and thresholds
ui_color_for_pct() {
    local pct="${1:-0}"
    local warn_thresh="${2:-60}"
    local crit_thresh="${3:-85}"

    _ui_pct_to_int "$pct"
    local v="$_UI_PCT_INT"
    _ui_pct_to_int "$warn_thresh"
    local w="$_UI_PCT_INT"
    _ui_pct_to_int "$crit_thresh"
    local c="$_UI_PCT_INT"

    if (( v >= c )); then
        printf '%s' "$C_RED"
    elif (( v >= w )); then
        printf '%s' "$C_AMBER"
    else
        printf '%s' "$C_GREEN"
    fi
}

# Render a colored progress bar: [████████░░░░░░░░░░░░]
# Usage: ui_progress_bar <percent> [bar_width=20] [warn_thresh=60] [crit_thresh=85]
ui_progress_bar() {
    local pct="${1:-0}"
    local bar_width="${2:-20}"
    local warn_thresh="${3:-60}"
    local crit_thresh="${4:-85}"

    (( bar_width < 4 )) && bar_width=4
    _ui_pct_to_int "$pct"
    local v="$_UI_PCT_INT"

    local bar_color=""
    bar_color="$(ui_color_for_pct "$pct" "$warn_thresh" "$crit_thresh")"

    local filled=$(( (v * bar_width + 50) / 100 ))
    (( filled > bar_width )) && filled="$bar_width"
    (( filled < 0 )) && filled=0
    local empty=$(( bar_width - filled ))

    local fill_str="" empty_str=""
    fill_str="$(ui_repeat_char "$BAR_FILL" "$filled")"
    empty_str="$(ui_repeat_char "$BAR_EMPTY" "$empty")"

    printf '%s[%s%s%s%s]%s' \
        "$bar_color" "$fill_str" "$C_GRAY" "$empty_str" "$bar_color" "$C_RESET"
}

# Consistent semantic badges for TUI status & process alert columns
ui_badge() {
    local kind="$1"
    local label="${2:-$kind}"
    case "$kind" in
        OK|ADMIN)
            printf '%s%s[%s]%s' "$C_BOLD" "$C_GREEN" "$label" "$C_RESET"
            ;;
        INFO)
            printf '%s%s[%s]%s' "$C_BOLD" "$C_CYAN" "$label" "$C_RESET"
            ;;
        WARN|GUEST|SIGTERM)
            printf '%s%s[%s]%s' "$C_BOLD" "$C_AMBER" "$label" "$C_RESET"
            ;;
        CRIT|HOG|ZOMBIE|SIGKILL|BLOCKED)
            printf '%s%s[%s]%s' "$C_BOLD" "$C_RED" "$label" "$C_RESET"
            ;;
        *)
            printf '%s[%s]%s' "$C_GRAY" "$label" "$C_RESET"
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Standardized Interactive Feedback Helpers
# ------------------------------------------------------------------------------
ui_msg_info() {
    printf '%s%s %s%s\n' "$C_CYAN" "$SYM_ARROW" "$1" "$C_RESET"
}

ui_msg_success() {
    printf '%s%s %s%s\n' "$C_GREEN" "[$SYM_OK]" "$1" "$C_RESET"
}

ui_msg_warn() {
    printf '%s[%s] %s%s\n' "$C_AMBER" "$SYM_WARN" "$1" "$C_RESET"
}

ui_msg_error() {
    printf '%s[ERR] %s%s\n' "$C_RED" "$1" "$C_RESET" >&2
}

ui_pause() {
    local prompt="${1:-Press any key to continue...}"
    printf '\n%s%s%s ' "$C_GRAY" "$prompt" "$C_RESET"
    local _key=""
    read -rsn1 _key || true
    printf '\n'
}
