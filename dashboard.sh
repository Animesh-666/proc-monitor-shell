#!/usr/bin/env bash
# ==============================================================================
# dashboard.sh — Process Monitoring & Management Dashboard (Linux Terminal TUI)
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Main entry point orchestrating:
#   - Safe config persistence (config.conf) and audit/alert log setup
#   - Flicker-free live auto-refreshing monitor with single-key hotkeys
#   - Resource-hog & zombie/unresponsive alert detector
#   - Fixed-string process search, /proc/<pid> PCB inspector, RBAC auth,
#     protected process termination, demo hog spawner, and CSV exports
# ==============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIR="${SCRIPT_DIR}/lib"

CONFIG_FILE="${SCRIPT_DIR}/config.conf"
AUDIT_LOG="${SCRIPT_DIR}/audit.log"
ALERTS_LOG="${SCRIPT_DIR}/alerts.log"
STRESS_HOG_SCRIPT="${SCRIPT_DIR}/stress_hog.sh"

# Default configuration values (overridden safely from config.conf)
CPU_THRESHOLD=40.0
MEM_THRESHOLD=20.0
REFRESH_INTERVAL=2
PROCESS_LIMIT=18
DEFAULT_SORT="cpu"

# Temporary files created during session (cleaned on exit)
_TEMP_STATUS_FILES=()
_CLEANUP_DONE=0

# ------------------------------------------------------------------------------
# Safe Configuration Bootstrap & Loader
# ------------------------------------------------------------------------------
ensure_runtime_files() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        cat > "$CONFIG_FILE" <<'EOF'
# ==============================================================================
# Process Monitoring & Management Dashboard - Configuration
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
# Format: KEY=VALUE (loaded safely via strict key/value validation)
# ==============================================================================

CPU_THRESHOLD=40.0
MEM_THRESHOLD=20.0
REFRESH_INTERVAL=2
PROCESS_LIMIT=18
DEFAULT_SORT=cpu
EOF
    fi
    touch "$AUDIT_LOG" "$ALERTS_LOG" 2>/dev/null || true
}

load_config_safe() {
    [[ -r "$CONFIG_FILE" ]] || return 0
    local line="" key="" val=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        if [[ "$line" =~ ^([A-Z_]+)=([A-Za-z0-9._-]+)$ ]]; then
            key="${BASH_REMATCH[1]}"
            val="${BASH_REMATCH[2]}"
            case "$key" in
                CPU_THRESHOLD)
                    if [[ "$val" =~ ^[0-9]+([.][0-9]+)?$ ]] && LC_ALL=C awk -v v="$val" 'BEGIN { exit !(v > 0 && v <= 100) }'; then
                        CPU_THRESHOLD="$val"
                    fi
                    ;;
                MEM_THRESHOLD)
                    if [[ "$val" =~ ^[0-9]+([.][0-9]+)?$ ]] && LC_ALL=C awk -v v="$val" 'BEGIN { exit !(v > 0 && v <= 100) }'; then
                        MEM_THRESHOLD="$val"
                    fi
                    ;;
                REFRESH_INTERVAL)
                    if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 1 && 10#$val <= 60 )); then
                        REFRESH_INTERVAL=$(( 10#$val ))
                    fi
                    ;;
                PROCESS_LIMIT)
                    if [[ "$val" =~ ^[0-9]+$ ]] && (( 10#$val >= 5 && 10#$val <= 40 )); then
                        PROCESS_LIMIT=$(( 10#$val ))
                    fi
                    ;;
                DEFAULT_SORT)
                    [[ "$val" =~ ^(cpu|mem|pid)$ ]] && DEFAULT_SORT="$val"
                    ;;
            esac
        fi
    done < "$CONFIG_FILE"
}

# ------------------------------------------------------------------------------
# Load Library Modules
# ------------------------------------------------------------------------------
for _mod in ui.sh telemetry.sh auth.sh process_ctrl.sh; do
    if [[ ! -r "${LIB_DIR}/${_mod}" ]]; then
        printf 'FATAL: Missing required module %s\n' "${LIB_DIR}/${_mod}" >&2
        exit 1
    fi
    # shellcheck source=/dev/null
    source "${LIB_DIR}/${_mod}"
done

# ------------------------------------------------------------------------------
# Signal Cleanup Trap (Always Restores Terminal & Cleans Spawned Hogs)
# ------------------------------------------------------------------------------
cleanup() {
    (( _CLEANUP_DONE == 1 )) && return 0
    _CLEANUP_DONE=1

    ui_restore_terminal
    pctrl_cleanup_hogs 1

    local tf=""
    if (( ${#_TEMP_STATUS_FILES[@]} > 0 )); then
        for tf in "${_TEMP_STATUS_FILES[@]}"; do
            [[ -n "$tf" && -f "$tf" ]] && rm -f "$tf" 2>/dev/null || true
        done
    fi
    printf '\n'
}

on_signal_exit() {
    exit 130
}

trap cleanup EXIT
trap on_signal_exit INT TERM

# ------------------------------------------------------------------------------
# Live Auto-Refreshing Telemetry Monitor (Flicker-Free Loop)
# ------------------------------------------------------------------------------
_render_live_frame() {
    local sort_mode="$1"
    local filter_mode="$2"
    local refresh_sec="$3"
    local paused="$4"
    local row_limit="$5"
    local hog_csv="$6"

    local w=""
    w="$(ui_panel_width)"

    local refresh_badge=""
    if (( paused == 1 )); then
        refresh_badge="${C_BOLD}${C_AMBER}PAUSED${C_RESET}"
    else
        refresh_badge="${C_GREEN}${refresh_sec}s${C_RESET}"
    fi

    local sort_label="%CPU"
    case "$sort_mode" in
        mem) sort_label="%MEM" ;;
        pid) sort_label="PID" ;;
    esac

    local filter_label=""
    filter_label="$(telemetry_filter_label "$filter_mode")"

    local bar_w=20
    (( w < 90 )) && bar_w=14

    local cpu_bar="" cpu_col="" ram_bar="" ram_col="" auth_badge=""
    cpu_bar="$(ui_progress_bar "$SYS_CPU_PCT" "$bar_w" 50 80)"
    cpu_col="$(ui_color_for_pct "$SYS_CPU_PCT" 50 80)"
    ram_bar="$(ui_progress_bar "$SYS_MEM_PCT" "$bar_w" 65 85)"
    ram_col="$(ui_color_for_pct "$SYS_MEM_PCT" 65 85)"
    auth_badge="$(auth_status_badge)"

    local zomb_col="$C_GREEN"
    (( SYS_PROC_ZOMBIE > 0 )) && zomb_col="${C_BOLD}${C_RED}"
    local alert_col="$C_GREEN"
    (( SYS_ALERT_COUNT > 0 )) && alert_col="${C_BOLD}${C_AMBER}"

    ui_box_top "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_BOLD}${C_CYAN}LINUX PROCESS MONITOR — LIVE TELEMETRY${C_RESET}" \
        "${auth_badge}  ${C_GRAY}Refresh:${C_RESET} ${refresh_badge}" \
        "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_CYAN}Host:${C_RESET} ${SYS_HOSTNAME}  ${C_CYAN}Kernel:${C_RESET} ${SYS_KERNEL}  ${C_CYAN}Uptime:${C_RESET} ${SYS_UPTIME}" \
        "${C_CYAN}Load:${C_RESET} ${SYS_LOAD_AVG}" \
        "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_CYAN}CPU :${C_RESET} ${cpu_bar} ${cpu_col}${SYS_CPU_PCT}%${C_RESET}" \
        "${C_CYAN}Tasks:${C_RESET} ${SYS_PROC_TOTAL}  ${C_CYAN}Zombie:${C_RESET} ${zomb_col}${SYS_PROC_ZOMBIE}${C_RESET}  ${C_CYAN}Alerts:${C_RESET} ${alert_col}${SYS_ALERT_COUNT}${C_RESET}" \
        "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_CYAN}RAM :${C_RESET} ${ram_bar} ${ram_col}${SYS_MEM_PCT}%${C_RESET} (${SYS_MEM_USED_MB}/${SYS_MEM_TOTAL_MB} MB)" \
        "${C_CYAN}Sort:${C_RESET} ${sort_label}  ${C_CYAN}Filter:${C_RESET} ${filter_label}" \
        "$w" "$C_GREEN"
    ui_box_divider "$w" "$C_GREEN"

    telemetry_format_process_rows "$w" "$C_GREEN" "rows"

    ui_box_divider "$w" "$C_GREEN"
    ui_box_row \
        "${C_CYAN}Keys:${C_RESET} [c]CPU  [m]MEM  [p]PID  [f]Filter  [2]2s  [5]5s  [Space]Pause  [q]Menu" \
        "$w" "$C_GREEN"
    ui_box_bottom "$w" "$C_GREEN"
}

run_live_monitor() {
    local sort_mode="${DEFAULT_SORT:-cpu}"
    local filter_mode="ALL"
    local refresh_sec="${REFRESH_INTERVAL:-2}"
    local paused=0

    ui_clear_screen
    ui_hide_cursor

    while true; do
        ui_refresh_size

        # Cap visible process rows so chrome + table stay within terminal height
        local max_fit=$(( UI_ROWS - 12 ))
        (( max_fit < 5 )) && max_fit=5
        local row_limit="${PROCESS_LIMIT:-18}"
        (( row_limit > max_fit )) && row_limit="$max_fit"

        local hog_csv=""
        hog_csv="$(pctrl_get_live_hog_csv)"

        telemetry_sample_system
        telemetry_collect_processes "$sort_mode" "$filter_mode" "$row_limit" "$hog_csv" 1

        # Render full frame into memory buffer first, then paint from (0,0) for zero flicker
        local frame=""
        frame="$(_render_live_frame "$sort_mode" "$filter_mode" "$refresh_sec" "$paused" "$row_limit" "$hog_csv")"

        ui_cursor_home
        printf '%s' "$frame"
        ui_clear_to_end

        local key=""
        local read_rc=0
        if (( paused == 1 )); then
            IFS= read -rsn1 key || read_rc=$?
        else
            IFS= read -rsn1 -t "$refresh_sec" key || read_rc=$?
        fi

        # Consume trailing bytes if an arrow/function escape sequence was pressed
        if [[ "$key" == $'\033' ]]; then
            local _esc_rest=""
            IFS= read -rsn2 -t 0.01 _esc_rest || true
            continue
        fi

        # Timeout on read -t returns exit code > 128; proceed to next refresh tick
        if (( read_rc != 0 )) && [[ -z "$key" ]]; then
            continue
        fi

        case "$key" in
            c|C)
                sort_mode="cpu"
                ;;
            m|M)
                sort_mode="mem"
                ;;
            p|P)
                sort_mode="pid"
                ;;
            f|F)
                filter_mode="$(telemetry_next_filter "$filter_mode")"
                ;;
            2)
                refresh_sec=2
                paused=0
                ;;
            5)
                refresh_sec=5
                paused=0
                ;;
            ' ')
                if (( paused == 1 )); then
                    paused=0
                else
                    paused=1
                fi
                ;;
            q|Q)
                break
                ;;
        esac
    done

    ui_show_cursor
    ui_clear_screen
}

# ------------------------------------------------------------------------------
# Menu Views: Alerts, Search, PCB Inspector, Spawn Hog, CSV Export
# ------------------------------------------------------------------------------
menu_alerts_view() {
    ui_clear_screen
    local hog_csv=""
    hog_csv="$(pctrl_get_live_hog_csv)"
    telemetry_render_alerts_view "$hog_csv" "$(ui_panel_width)"
    ui_pause
}

menu_search_view() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"

    ui_box_top "$w" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_CYAN}INTERACTIVE PROCESS SEARCH (Fixed-String grep -Fi)${C_RESET}" "$w" "$C_CYAN"
    ui_box_row "${C_GRAY}Search safely by PID, username, or partial command name (regex chars ignored).${C_RESET}" "$w" "$C_CYAN"
    ui_box_bottom "$w" "$C_CYAN"
    printf '\n'

    local query=""
    printf '%sEnter search text (or blank to cancel): %s' "$C_CYAN" "$C_RESET"
    IFS= read -r query || return 0
    [[ -z "$query" ]] && return 0

    local hog_csv=""
    hog_csv="$(pctrl_get_live_hog_csv)"
    telemetry_search_processes "$query" "$hog_csv"

    printf '\n'
    ui_box_top "$w" "$C_CYAN"
    ui_box_split_row \
        "${C_BOLD}${C_CYAN}SEARCH RESULTS FOR: '${query}'${C_RESET}" \
        "${C_GREEN}Matches: ${#TELEM_SEARCH_ROWS[@]}${C_RESET}" \
        "$w" "$C_CYAN"
    ui_box_divider "$w" "$C_CYAN"
    telemetry_format_process_rows "$w" "$C_CYAN" "search"
    ui_box_bottom "$w" "$C_CYAN"
    ui_pause
}

menu_pcb_inspector() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"

    ui_box_top "$w" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_CYAN}KERNEL PCB INSPECTOR (/proc/<pid>)${C_RESET}" "$w" "$C_CYAN"
    ui_box_row "${C_GRAY}Inspect live Process Control Block fields (current dashboard PID: $$).${C_RESET}" "$w" "$C_CYAN"
    ui_box_bottom "$w" "$C_CYAN"
    printf '\n'

    local pid=""
    printf '%sEnter PID to inspect [default $$=%s]: %s' "$C_CYAN" "$$" "$C_RESET"
    IFS= read -r pid || return 0
    pid="${pid#"${pid%%[![:space:]]*}"}"
    pid="${pid%"${pid##*[![:space:]]}"}"
    [[ -z "$pid" ]] && pid="$$"

    printf '\n'
    telemetry_inspect_pcb "$pid" "$w" || true
    ui_pause
}

menu_terminate_process() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"
    pctrl_terminate_process "" "$w" || true
    ui_pause
}

menu_spawn_hog() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"

    auth_require_admin "Spawn Test Hog" || { ui_pause; return 1; }

    if [[ ! -x "$STRESS_HOG_SCRIPT" ]]; then
        if [[ -r "$STRESS_HOG_SCRIPT" ]]; then
            chmod +x "$STRESS_HOG_SCRIPT" 2>/dev/null || true
        else
            ui_msg_error "Missing ${STRESS_HOG_SCRIPT}."
            ui_pause
            return 1
        fi
    fi

    ui_box_top "$w" "$C_AMBER"
    ui_box_row "${C_BOLD}${C_AMBER}SPAWN TEST RESOURCE HOG (DEMO UTILITY)${C_RESET}" "$w" "$C_AMBER"
    ui_box_divider "$w" "$C_AMBER"
    ui_box_row "${C_GREEN}1) CPU + RAM Hog${C_RESET}   (~65-75% single-core load + ~16MB RAM; catches SIGTERM 15)" "$w" "$C_AMBER"
    ui_box_row "${C_RED}2) Frozen Hog${C_RESET}      (--freeze via SIGSTOP; enters state 'T', requires SIGKILL 9)" "$w" "$C_AMBER"
    ui_box_row "${C_GRAY}3) Cancel${C_RESET}" "$w" "$C_AMBER"
    ui_box_bottom "$w" "$C_AMBER"
    printf '\n'

    local choice=""
    printf '%sSelect test hog mode [1-3]: %s' "$C_CYAN" "$C_RESET"
    IFS= read -r choice || return 0

    local hog_args=() mode_label=""
    case "$choice" in
        1) mode_label="CPU + RAM (Graceful SIGTERM-capable)" ;;
        2) hog_args=(--freeze); mode_label="FROZEN (SIGSTOP -> STAT=T, requires SIGKILL 9)" ;;
        3|"") ui_msg_info "Cancelled."; ui_pause; return 0 ;;
        *) ui_msg_error "Invalid option '${choice}'."; ui_pause; return 1 ;;
    esac

    local status_file=""
    status_file="$(mktemp /tmp/stress_hog_XXXXXX.status 2>/dev/null || printf '/tmp/stress_hog_%s_%s.status' "$$" "$RANDOM")"
    _TEMP_STATUS_FILES+=("$status_file")

    # Fork child process in background so PPID equals dashboard PID ($$)
    if (( ${#hog_args[@]} > 0 )); then
        "$STRESS_HOG_SCRIPT" "${hog_args[@]}" --status-file "$status_file" >/dev/null 2>&1 &
    else
        "$STRESS_HOG_SCRIPT" --status-file "$status_file" >/dev/null 2>&1 &
    fi
    local hog_pid="$!"
    sleep 0.25 2>/dev/null || sleep 1

    if [[ ! -d "/proc/${hog_pid}" ]]; then
        ui_msg_error "Failed to keep test hog alive (PID ${hog_pid} exited prematurely)."
        ui_pause
        return 1
    fi

    pctrl_register_hog_pid "$hog_pid"

    printf '\n'
    ui_box_top "$w" "$C_RED"
    ui_box_row "${C_BOLD}${C_RED}[TEST HOG] SPAWNED SUCCESSFULLY${C_RESET}" "$w" "$C_RED"
    ui_box_divider "$w" "$C_RED"
    ui_box_row "${C_CYAN}Child PID   :${C_RESET} ${hog_pid}" "$w" "$C_RED"
    ui_box_row "${C_CYAN}Parent PPID :${C_RESET} $$ (matches active dashboard PID — fork/exec demo)" "$w" "$C_RED"
    ui_box_row "${C_CYAN}Mode        :${C_RESET} ${mode_label}" "$w" "$C_RED"
    ui_box_row "${C_CYAN}Status File :${C_RESET} ${status_file}" "$w" "$C_RED"
    ui_box_row "${C_GRAY}Tip: Open Live Monitor (Option 1) to observe [TEST HOG], then kill via Option 5.${C_RESET}" "$w" "$C_RED"
    ui_box_bottom "$w" "$C_RED"
    ui_pause
}

menu_audit_log() {
    ui_clear_screen
    pctrl_view_audit_log "$(ui_panel_width)" || true
    ui_pause
}

menu_export_csv() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"

    ui_box_top "$w" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_CYAN}CSV SNAPSHOT & AUDIT EXPORTER${C_RESET}" "$w" "$C_CYAN"
    ui_box_divider "$w" "$C_CYAN"
    ui_box_row "${C_GREEN}1) Export Current Process Snapshot${C_RESET}  (processes_YYYYMMDD_HHMMSS.csv)" "$w" "$C_CYAN"
    ui_box_row "${C_AMBER}2) Export Admin Audit Log${C_RESET}          (audit_YYYYMMDD_HHMMSS.csv — Admin Only)" "$w" "$C_CYAN"
    ui_box_row "${C_GRAY}3) Back to Main Menu${C_RESET}" "$w" "$C_CYAN"
    ui_box_bottom "$w" "$C_CYAN"
    printf '\n'

    local choice=""
    printf '%sSelect export option [1-3]: %s' "$C_CYAN" "$C_RESET"
    IFS= read -r choice || return 0
    printf '\n'

    case "$choice" in
        1) pctrl_export_processes_csv "$SCRIPT_DIR" || true ;;
        2) pctrl_export_audit_csv "$SCRIPT_DIR" || true ;;
        3|"") return 0 ;;
        *) ui_msg_error "Invalid option '${choice}'." ;;
    esac
    ui_pause
}

menu_settings() {
    ui_clear_screen
    pctrl_configure_settings "$(ui_panel_width)" || true
    ui_pause
}

menu_auth_toggle() {
    ui_clear_screen
    local w=""
    w="$(ui_panel_width)"
    if auth_is_admin; then
        auth_logout
    else
        auth_login "$w" || true
    fi
    ui_pause
}

# ------------------------------------------------------------------------------
# Main Interactive Dashboard Screen & Event Loop
# ------------------------------------------------------------------------------
render_main_menu() {
    ui_refresh_size
    local w=""
    w="$(ui_panel_width)"

    local hog_csv=""
    hog_csv="$(pctrl_get_live_hog_csv)"
    local active_hogs="${#TRACKED_HOG_PIDS[@]}"

    telemetry_sample_system
    telemetry_collect_processes "${DEFAULT_SORT:-cpu}" "ALL" 1 "$hog_csv" 0

    local bar_w=18
    (( w < 90 )) && bar_w=12

    local cpu_bar="" cpu_col="" ram_bar="" ram_col="" auth_badge=""
    cpu_bar="$(ui_progress_bar "$SYS_CPU_PCT" "$bar_w" 50 80)"
    cpu_col="$(ui_color_for_pct "$SYS_CPU_PCT" 50 80)"
    ram_bar="$(ui_progress_bar "$SYS_MEM_PCT" "$bar_w" 65 85)"
    ram_col="$(ui_color_for_pct "$SYS_MEM_PCT" 65 85)"
    auth_badge="$(auth_status_badge)"

    local lock_tag=""
    if auth_is_admin; then
        lock_tag="${C_GREEN}[ADMIN OK]${C_RESET}"
    else
        lock_tag="${C_AMBER}[ADMIN LOCKED]${C_RESET}"
    fi

    local auth_action="Admin Login (labadmin)"
    if auth_is_admin; then
        auth_action="Logout to Guest (Read-Only)"
    fi

    ui_box_top "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_BOLD}${C_CYAN}PROCESS MONITORING & MANAGEMENT DASHBOARD${C_RESET}" \
        "${auth_badge}" \
        "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_GRAY}Operating Systems (MAKAUT PCC-CS502/592) | Group 4 (3D+IT)${C_RESET}" \
        "${C_GRAY}Dashboard PID: $$${C_RESET}" \
        "$w" "$C_GREEN"
    ui_box_divider "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_CYAN}Host:${C_RESET} ${SYS_HOSTNAME} (${SYS_KERNEL})  ${C_CYAN}Uptime:${C_RESET} ${SYS_UPTIME}" \
        "${C_CYAN}Load:${C_RESET} ${SYS_LOAD_AVG}" \
        "$w" "$C_GREEN"
    ui_box_split_row \
        "${C_CYAN}CPU :${C_RESET} ${cpu_bar} ${cpu_col}${SYS_CPU_PCT}%${C_RESET}   ${C_CYAN}RAM:${C_RESET} ${ram_bar} ${ram_col}${SYS_MEM_PCT}%${C_RESET}" \
        "${C_CYAN}Procs:${C_RESET} ${SYS_PROC_TOTAL}  ${C_CYAN}Alerts:${C_RESET} ${SYS_ALERT_COUNT}  ${C_CYAN}Hogs:${C_RESET} ${active_hogs}" \
        "$w" "$C_GREEN"
    ui_box_divider "$w" "$C_GREEN"

    ui_box_row "${C_BOLD}${C_WHITE}MAIN MENU${C_RESET}" "$w" "$C_GREEN"
    ui_box_row "  ${C_GREEN}1)${C_RESET} Live Auto-Refreshing Telemetry Monitor  ${C_GRAY}(c/m/p sort, f filter, 2/5/Space)${C_RESET}" "$w" "$C_GREEN"
    ui_box_row "  ${C_GREEN}2)${C_RESET} Resource-Hog & Anomaly Alerts View      ${C_GRAY}(CPU>=${CPU_THRESHOLD}%, MEM>=${MEM_THRESHOLD}%, Z/D/T)${C_RESET}" "$w" "$C_GREEN"
    ui_box_row "  ${C_GREEN}3)${C_RESET} Interactive Process Search              ${C_GRAY}(safe fixed-string grep -Fi)${C_RESET}" "$w" "$C_GREEN"
    ui_box_row "  ${C_GREEN}4)${C_RESET} Live Kernel PCB Inspector               ${C_GRAY}(/proc/<pid> status, stat, fd, exe)${C_RESET}" "$w" "$C_GREEN"
    ui_box_split_row "  ${C_AMBER}5)${C_RESET} Terminate Process (SIGTERM / SIGKILL)   ${C_GRAY}(Protected PID guardrail + audit)${C_RESET}" "$lock_tag" "$w" "$C_GREEN"
    ui_box_split_row "  ${C_AMBER}6)${C_RESET} Spawn Demo Test Hog (stress_hog.sh)     ${C_GRAY}(CPU+RAM or --freeze SIGSTOP)${C_RESET}" "$lock_tag" "$w" "$C_GREEN"
    ui_box_split_row "  ${C_AMBER}7)${C_RESET} View Termination Audit Log              ${C_GRAY}(Latest 20 entries from audit.log)${C_RESET}" "$lock_tag" "$w" "$C_GREEN"
    ui_box_row "  ${C_GREEN}8)${C_RESET} Export CSV Snapshot                     ${C_GRAY}(Processes [All] / Audit [Admin])${C_RESET}" "$w" "$C_GREEN"
    ui_box_split_row "  ${C_AMBER}9)${C_RESET} Threshold & Refresh Settings            ${C_GRAY}(Persist CPU/MEM/Refresh -> config.conf)${C_RESET}" "$lock_tag" "$w" "$C_GREEN"
    ui_box_row "  ${C_CYAN}A)${C_RESET} ${auth_action}" "$w" "$C_GREEN"
    ui_box_row "  ${C_RED}0)${C_RESET} Exit Dashboard" "$w" "$C_GREEN"

    ui_box_bottom "$w" "$C_GREEN"
}

main() {
    if [[ ! -d /proc ]]; then
        printf 'ERROR: Linux /proc virtual filesystem not found. Run on Linux or WSL2 Ubuntu.\n' >&2
        exit 1
    fi

    ensure_runtime_files
    load_config_safe "$CONFIG_FILE"
    ui_init
    telemetry_init
    auth_init

    while true; do
        ui_clear_screen
        render_main_menu
        auth_startup_notice

        local choice=""
        printf '\n%sSelect option [0-9, A]: %s' "$C_CYAN" "$C_RESET"
        IFS= read -r choice || break

        case "$choice" in
            1) run_live_monitor ;;
            2) menu_alerts_view ;;
            3) menu_search_view ;;
            4) menu_pcb_inspector ;;
            5) menu_terminate_process ;;
            6) menu_spawn_hog ;;
            7) menu_audit_log ;;
            8) menu_export_csv ;;
            9) menu_settings ;;
            a|A) menu_auth_toggle ;;
            0|q|Q) break ;;
            *)
                ui_msg_warn "Invalid selection '${choice}'. Choose 0-9 or A."
                sleep 1
                ;;
        esac
    done
}

main "$@"
