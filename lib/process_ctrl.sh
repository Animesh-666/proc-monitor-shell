#!/usr/bin/env bash
# ==============================================================================
# lib/process_ctrl.sh — Process Signals, Guardrails, Audit Log & CSV Export
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Implements:
#   - Protected system process guardrail (PID <= 1, $$, $PPID, critical daemons)
#   - Dual-mode signal dispatch: SIGTERM (15) graceful vs SIGKILL (9) forced
#   - Zombie reaping for child test hogs & graceful EPERM handling
#   - Pipe-structured audit logging, audit table viewer & RFC-4180 CSV export
# ==============================================================================

# Prevent duplicate sourcing
[[ -n "${_PROC_MON_PCTRL_LOADED:-}" ]] && return 0
readonly _PROC_MON_PCTRL_LOADED=1

# Ensure dependent libraries are loaded
_PCTRL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${_PROC_MON_UI_LOADED:-}" ]]; then
    # shellcheck source=lib/ui.sh
    source "${_PCTRL_DIR}/ui.sh"
fi
if [[ -z "${_PROC_MON_TELEMETRY_LOADED:-}" ]]; then
    # shellcheck source=lib/telemetry.sh
    source "${_PCTRL_DIR}/telemetry.sh"
fi
if [[ -z "${_PROC_MON_AUTH_LOADED:-}" ]]; then
    # shellcheck source=lib/auth.sh
    source "${_PCTRL_DIR}/auth.sh"
fi

# ------------------------------------------------------------------------------
# Guardrail & Tracked Demo Hog State
# ------------------------------------------------------------------------------
# Note: Linux kernel truncates /proc/<pid>/comm to 15 chars (TASK_COMM_LEN - 1),
# so "systemd-journald" appears as "systemd-journal" in comm. Both are guarded.
readonly -a PROTECTED_PROCESS_NAMES=(
    "systemd"
    "init"
    "kthreadd"
    "sshd"
    "sshd-session"
    "login"
    "gdm"
    "gdm3"
    "Xorg"
    "Xwayland"
    "dbus-daemon"
    "systemd-journald"
    "systemd-journal"
)

TRACKED_HOG_PIDS=()

# ------------------------------------------------------------------------------
# Test Hog PID Registry Helpers
# ------------------------------------------------------------------------------
pctrl_register_hog_pid() {
    local pid="$1"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    local existing=""
    for existing in "${TRACKED_HOG_PIDS[@]}"; do
        [[ "$existing" == "$pid" ]] && return 0
    done
    TRACKED_HOG_PIDS+=("$pid")
}

# Reap any exited child hogs if needed and return comma-wrapped live hog PIDs: ",123,456,"
pctrl_get_live_hog_csv() {
    local alive=()
    local csv=""
    local pid="" st=""

    for pid in "${TRACKED_HOG_PIDS[@]}"; do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        if [[ -d "/proc/${pid}" ]]; then
            # Check if child already exited into Zombie state; reap cleanly if ours
            st="$(LC_ALL=C awk '/^State:/ { print $2; exit }' "/proc/${pid}/status" 2>/dev/null || true)"
            if [[ "$st" == "Z" ]]; then
                wait "$pid" 2>/dev/null || true
                [[ -d "/proc/${pid}" ]] || continue
            fi
            alive+=("$pid")
            csv+=",${pid}"
        fi
    done

    TRACKED_HOG_PIDS=("${alive[@]}")
    if [[ -n "$csv" ]]; then
        csv+=","
    fi
    printf '%s' "$csv"
}

# Clean up any still-running spawned stress_hog.sh child processes on dashboard exit
pctrl_cleanup_hogs() {
    local interactive="${1:-1}"
    local live_hogs=()
    local pid=""

    for pid in "${TRACKED_HOG_PIDS[@]}"; do
        if [[ -d "/proc/${pid}" ]]; then
            live_hogs+=("$pid")
        fi
    done

    (( ${#live_hogs[@]} == 0 )) && return 0

    local do_kill="y"
    if [[ "$interactive" -eq 1 && -t 0 ]]; then
        printf '\n'
        ui_msg_warn "Active spawned test hog PID(s) still running: ${live_hogs[*]}"
        printf '%sTerminate active test hog(s) before exit? [Y/n]: %s' "$C_AMBER" "$C_RESET"
        local ans=""
        IFS= read -r ans || ans="y"
        [[ "${ans,,}" == "n" || "${ans,,}" == "no" ]] && do_kill="n"
    fi

    if [[ "$do_kill" == "y" ]]; then
        for pid in "${live_hogs[@]}"; do
            kill -15 "$pid" 2>/dev/null || true
        done
        sleep 0.2 2>/dev/null || sleep 1
        for pid in "${live_hogs[@]}"; do
            if [[ -d "/proc/${pid}" ]]; then
                # SIGKILL handles --freeze (SIGSTOP) hogs that cannot react to SIGTERM
                kill -9 "$pid" 2>/dev/null || true
            fi
            wait "$pid" 2>/dev/null || true
        done
        TRACKED_HOG_PIDS=()
        if [[ "$interactive" -eq 1 ]]; then
            ui_msg_success "Cleaned up spawned test hog process(es)."
        fi
    fi
}

# ------------------------------------------------------------------------------
# Audit Logging (TIMESTAMP|ADMIN|PID|NAME|SIGNAL|RESULT|DETAIL)
# ------------------------------------------------------------------------------
pctrl_audit_log() {
    local pid="$1"
    local proc_name="$2"
    local signal_label="$3"
    local result="$4"
    local detail="$5"

    local audit_file="${AUDIT_LOG:-audit.log}"
    local ts=""
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local actor="${AUTH_USER:-unknown}"

    # Replace pipe delimiters inside free-text fields so log columns stay intact
    local safe_name="${proc_name//|//}"
    local safe_detail="${detail//|//}"

    printf '%s|%s|%s|%s|%s|%s|%s\n' \
        "$ts" "$actor" "$pid" "$safe_name" "$signal_label" "$result" "$safe_detail" \
        >> "$audit_file" 2>/dev/null || true
}

# ------------------------------------------------------------------------------
# Target Inspection & Protected Process Guardrail
# ------------------------------------------------------------------------------

# Extract reliable process name (comm + cmdline argv[0] basename) for guardrail checks
_pctrl_get_proc_names() {
    local pid="$1"
    local comm="" argv0_base=""

    if [[ -r "/proc/${pid}/comm" ]]; then
        IFS= read -r comm < "/proc/${pid}/comm" 2>/dev/null || true
    fi
    if [[ -z "$comm" ]]; then
        comm="$(LC_ALL=C ps -p "$pid" -o comm= 2>/dev/null | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
    fi

    if [[ -r "/proc/${pid}/cmdline" ]]; then
        local argv0=""
        IFS= read -r -d '' argv0 < "/proc/${pid}/cmdline" 2>/dev/null || true
        if [[ -n "$argv0" ]]; then
            argv0="${argv0%% *}"
            argv0_base="${argv0##*/}"
        fi
    fi

    printf '%s\x1f%s' "${comm:-unknown}" "${argv0_base}"
}

# Enforce Protected System Process Guardrail. Returns 0 if protected (must block), 1 if safe.
_pctrl_check_guardrail() {
    local pid="$1"
    local comm="$2"
    local argv0_base="$3"

    if (( 10#$pid <= 1 )); then
        _PCTRL_BLOCK_REASON="Protected kernel/init PID (${pid} <= 1)"
        return 0
    fi
    if (( 10#$pid == $$ )); then
        _PCTRL_BLOCK_REASON="Protected active dashboard process (PID $$)"
        return 0
    fi
    if (( 10#$pid == PPID )); then
        _PCTRL_BLOCK_REASON="Protected parent terminal shell (PPID $PPID)"
        return 0
    fi

    local prot=""
    for prot in "${PROTECTED_PROCESS_NAMES[@]}"; do
        if [[ "$comm" == "$prot" || ( -n "$argv0_base" && "$argv0_base" == "$prot" ) ]]; then
            _PCTRL_BLOCK_REASON="Protected critical system daemon (${prot})"
            return 0
        fi
    done

    _PCTRL_BLOCK_REASON=""
    return 1
}

# ------------------------------------------------------------------------------
# Authorized Dual-Mode Process Termination Workflow
# ------------------------------------------------------------------------------
pctrl_terminate_process() {
    local target_pid="${1:-}"
    local width="${2:-$(ui_panel_width)}"

    # Step 1: RBAC Authorization Check
    auth_require_admin "Process Termination" || return 1

    # Prompt if PID wasn't supplied by caller
    if [[ -z "$target_pid" ]]; then
        printf '%sEnter Target PID to terminate (or blank to cancel): %s' "$C_CYAN" "$C_RESET"
        IFS= read -r target_pid || return 1
        target_pid="${target_pid#"${target_pid%%[![:space:]]*}"}"
        target_pid="${target_pid%"${target_pid##*[![:space:]]}"}"
        [[ -z "$target_pid" ]] && { ui_msg_info "Termination cancelled."; return 0; }
    fi

    # Step 2: Strict numeric PID validation
    if [[ ! "$target_pid" =~ ^[0-9]+$ ]]; then
        ui_msg_error "Invalid PID '${target_pid}'. Only positive numeric PIDs are allowed."
        return 1
    fi

    # Normalize leading zeros if any (e.g., 001 -> 1) safely in base-10
    target_pid=$(( 10#$target_pid ))

    # Step 3: Verify process existence via /proc/<pid> before attempting signals
    if (( target_pid > 0 )) && [[ ! -d "/proc/${target_pid}" ]]; then
        ui_msg_error "Process PID ${target_pid} does not exist (no entry at /proc/${target_pid})."
        return 1
    fi

    # Extract process names for guardrail & audit trail
    local names_pair="" proc_comm="unknown" proc_argv0=""
    if (( target_pid == 0 )); then
        proc_comm="kernel_idle"
    else
        names_pair="$(_pctrl_get_proc_names "$target_pid")"
        IFS=$'\x1f' read -r proc_comm proc_argv0 <<< "$names_pair"
    fi

    # Step 4: Enforce Protected System Process Guardrail
    if _pctrl_check_guardrail "$target_pid" "$proc_comm" "$proc_argv0"; then
        ui_msg_error "BLOCKED by Guardrail: ${_PCTRL_BLOCK_REASON}."
        pctrl_audit_log "$target_pid" "$proc_comm" "NONE" "BLOCKED" "$_PCTRL_BLOCK_REASON"
        return 1
    fi

    # Step 5: Display target process summary and prompt for termination signal
    local ps_summary=""
    ps_summary="$(LC_ALL=C ps -p "$target_pid" -o pid=,ppid=,user:16=,stat=,%cpu=,%mem=,args= 2>/dev/null || true)"
    if [[ -z "$ps_summary" ]]; then
        ui_msg_error "Process PID ${target_pid} exited before inspection."
        return 1
    fi

    local t_pid="" t_ppid="" t_user="" t_stat="" t_cpu="" t_mem="" t_cmd=""
    read -r t_pid t_ppid t_user t_stat t_cpu t_mem t_cmd <<< "$ps_summary"

    printf '\n'
    ui_box_top "$width" "$C_AMBER"
    ui_box_row "${C_BOLD}${C_AMBER}PROCESS TERMINATION TARGET SUMMARY${C_RESET}" "$width" "$C_AMBER"
    ui_box_divider "$width" "$C_AMBER"
    ui_box_row "${C_CYAN}PID / PPID :${C_RESET} ${t_pid} / ${t_ppid}   ${C_CYAN}Owner:${C_RESET} ${t_user}   ${C_CYAN}State:${C_RESET} ${t_stat}" "$width" "$C_AMBER"
    ui_box_row "${C_CYAN}Resource   :${C_RESET} %CPU=${t_cpu}%   %MEM=${t_mem}%" "$width" "$C_AMBER"
    ui_box_row "${C_CYAN}Command    :${C_RESET} ${t_cmd:-$proc_comm}" "$width" "$C_AMBER"
    ui_box_divider "$width" "$C_AMBER"
    ui_box_row "${C_AMBER}1) Graceful Terminate — SIGTERM (15)${C_RESET}  (allows signal trap & cleanup)" "$width" "$C_AMBER"
    ui_box_row "${C_RED}2) Force Kill         — SIGKILL (9)${C_RESET}   (immediate kernel termination)" "$width" "$C_AMBER"
    ui_box_row "${C_GRAY}3) Cancel${C_RESET}" "$width" "$C_AMBER"
    ui_box_bottom "$width" "$C_AMBER"

    local sig_choice=""
    printf '\n%sSelect action [1-3]: %s' "$C_CYAN" "$C_RESET"
    IFS= read -r sig_choice || return 1

    local sig_num="" sig_label=""
    case "$sig_choice" in
        1) sig_num="15"; sig_label="SIGTERM(15)" ;;
        2) sig_num="9";  sig_label="SIGKILL(9)" ;;
        3|"")
            ui_msg_info "Termination cancelled by ${AUTH_USER}."
            pctrl_audit_log "$target_pid" "$proc_comm" "NONE" "CANCELLED" "Admin cancelled operation"
            return 0
            ;;
        *)
            ui_msg_error "Invalid option '${sig_choice}'. Operation aborted."
            return 1
            ;;
    esac

    # Step 6: Execute kill -15 / kill -9 and verify kernel exit status
    local kill_err=""
    if ! kill_err="$(kill -"$sig_num" "$target_pid" 2>&1)"; then
        if [[ "${kill_err,,}" == *"operation not permitted"* || "${kill_err,,}" == *"permission"* ]]; then
            ui_msg_error "Permission denied (EPERM) terminating PID ${target_pid} (owner: ${t_user})."
            ui_msg_info "Tip: Root/other-user processes require elevated privileges (run: sudo ./dashboard.sh)."
            pctrl_audit_log "$target_pid" "$proc_comm" "$sig_label" "FAILED" "EPERM: Permission denied (owner=${t_user})"
        else
            ui_msg_error "Failed to signal PID ${target_pid}: ${kill_err}"
            pctrl_audit_log "$target_pid" "$proc_comm" "$sig_label" "FAILED" "${kill_err:-kill error}"
        fi
        return 1
    fi

    sleep 0.3 2>/dev/null || sleep 1

    # If target is our own background child (e.g. stress_hog.sh) and entered Zombie (Z),
    # reap it via wait so /proc/<pid> clears cleanly without hanging on live/stopped tasks.
    if [[ -d "/proc/${target_pid}" ]] && (( t_ppid == $$ )); then
        local cur_state=""
        cur_state="$(LC_ALL=C awk '/^State:/ { print $2; exit }' "/proc/${target_pid}/status" 2>/dev/null || true)"
        if [[ "$cur_state" == "Z" ]]; then
            wait "$target_pid" 2>/dev/null || true
        fi
    fi

    if [[ ! -d "/proc/${target_pid}" ]]; then
        ui_msg_success "Process PID ${target_pid} (${proc_comm}) terminated via ${sig_label}."
        pctrl_audit_log "$target_pid" "$proc_comm" "$sig_label" "SUCCESS" "Process exited cleanly"
        return 0
    fi

    local post_state=""
    post_state="$(LC_ALL=C awk '/^State:/ { print $2; exit }' "/proc/${target_pid}/status" 2>/dev/null || printf '?')"
    if [[ "$post_state" == "Z" ]]; then
        ui_msg_warn "PID ${target_pid} (${proc_comm}) exited into Zombie (Z) awaiting parent PPID ${t_ppid} wait()."
        pctrl_audit_log "$target_pid" "$proc_comm" "$sig_label" "ZOMBIE_WAIT" "Exited; parent PPID ${t_ppid} has not reaped"
        return 0
    fi

    ui_msg_warn "PID ${target_pid} (${proc_comm}) is still active (state=${post_state}) after ${sig_label}."
    if [[ "$sig_num" == "15" ]]; then
        ui_msg_info "Process may be frozen (SIGSTOP/T) or ignoring SIGTERM; retry with SIGKILL (9)."
    fi
    pctrl_audit_log "$target_pid" "$proc_comm" "$sig_label" "STILL_ALIVE" "Process remained in state=${post_state}"
    return 1
}

# ------------------------------------------------------------------------------
# Audit Log Viewer (Latest 20 Entries — Admin Only)
# ------------------------------------------------------------------------------
pctrl_view_audit_log() {
    local width="${1:-$(ui_panel_width)}"
    auth_require_admin "Audit Log Viewer" || return 1

    local audit_file="${AUDIT_LOG:-audit.log}"

    ui_box_top "$width" "$C_CYAN"
    ui_box_split_row \
        "${C_BOLD}${C_CYAN}PROCESS TERMINATION AUDIT LOG (LATEST 20)${C_RESET}" \
        "${C_GRAY}File: ${audit_file}${C_RESET}" \
        "$width" "$C_CYAN"
    ui_box_divider "$width" "$C_CYAN"

    if [[ ! -s "$audit_file" ]]; then
        ui_box_row "${C_GRAY}Audit log is currently empty. Termination actions will appear here.${C_RESET}" "$width" "$C_CYAN"
        ui_box_bottom "$width" "$C_CYAN"
        return 0
    fi

    local inner=$(( width - 4 ))
    (( inner < 66 )) && inner=66

    local w_ts=19 w_adm=8 w_pid=6 w_name=12 w_sig=11 w_res=9 ts_off=0
    if (( inner < 92 )); then
        w_ts=14 w_adm=8 w_pid=6 w_name=10 w_sig=10 w_res=8 ts_off=5
    fi
    local fixed_w=$(( w_ts + 1 + w_adm + 1 + w_pid + 1 + w_name + 1 + w_sig + 1 + w_res + 1 ))
    local detail_w=$(( inner - fixed_w ))
    (( detail_w < 6 )) && detail_w=6

    local hdr=""
    printf -v hdr "%-${w_ts}s %-${w_adm}s %-${w_pid}s %-${w_name}s %-${w_sig}s %-${w_res}s %-${detail_w}s" \
        "TIMESTAMP" "ADMIN" "PID" "PROCESS" "SIGNAL" "RESULT" "DETAIL"
    ui_box_row "${C_BOLD}${C_BG_HEADER}${C_CYAN}${hdr}${C_RESET}" "$width" "$C_CYAN"

    local line="" ts="" admin="" pid="" name="" sig="" res="" detail=""
    while IFS='|' read -r ts admin pid name sig res detail; do
        [[ -z "$ts" ]] && continue
        local res_col="$C_WHITE"
        case "$res" in
            SUCCESS)            res_col="${C_BOLD}${C_GREEN}" ;;
            BLOCKED)            res_col="${C_BOLD}${C_RED}" ;;
            FAILED|STILL_ALIVE) res_col="${C_BOLD}${C_AMBER}" ;;
            *)                  res_col="$C_GRAY" ;;
        esac

        local ts_disp="${ts:ts_off}"
        local row_left="" row_res="" row_detail=""
        printf -v row_left "%-${w_ts}s %-${w_adm}s %-${w_pid}s %-${w_name}s %-${w_sig}s " \
            "$(ui_truncate "$ts_disp" "$w_ts")" \
            "$(ui_truncate "$admin" "$w_adm")" \
            "$(ui_truncate "$pid" "$w_pid")" \
            "$(ui_truncate "$name" "$w_name")" \
            "$(ui_truncate "$sig" "$w_sig")"
        printf -v row_res "%s%-${w_res}s%s " "$res_col" "$(ui_truncate "$res" "$w_res")" "$C_RESET"
        row_detail="$(ui_truncate "${detail:-}" "$detail_w")"

        ui_box_row "${C_WHITE}${row_left}${C_RESET}${row_res}${C_GRAY}${row_detail}${C_RESET}" "$width" "$C_CYAN"
    done < <(tail -n 20 "$audit_file")

    ui_box_bottom "$width" "$C_CYAN"
}

# ------------------------------------------------------------------------------
# Safe RFC-4180 CSV Quoting & Exporters
# ------------------------------------------------------------------------------
_pctrl_csv_quote() {
    local field="$1"
    field="${field//\"/\"\"}"
    printf '"%s"' "$field"
}

# Export full live process snapshot (Guest + Admin allowed)
pctrl_export_processes_csv() {
    local out_dir="${1:-.}"
    local ts=""
    ts="$(date '+%Y%m%d_%H%M%S')"
    local out_file="${out_dir}/processes_${ts}.csv"

    local hog_csv=""
    hog_csv="$(pctrl_get_live_hog_csv)"
    telemetry_collect_processes "cpu" "ALL" 0 "$hog_csv" 0 || {
        ui_msg_error "Unable to read process snapshot from ps."
        return 1
    }

    {
        printf 'PID,PPID,USER,STAT,CPU_PCT,MEM_PCT,RSS_MB,COMMAND,STATUS\n'
        local sep=$'\x1f'
        local entry="" pid="" ppid="" user="" stat="" cpu="" mem="" rss="" cmd="" reason="" level="" is_hog=""
        for entry in "${TELEM_ROWS[@]}"; do
            IFS="$sep" read -r pid ppid user stat cpu mem rss cmd reason level is_hog <<< "$entry"
            local status_tag="$reason"
            if [[ "$is_hog" == "1" ]]; then
                status_tag="TEST HOG:${reason}"
            fi
            printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
                "$(_pctrl_csv_quote "$pid")" \
                "$(_pctrl_csv_quote "$ppid")" \
                "$(_pctrl_csv_quote "$user")" \
                "$(_pctrl_csv_quote "$stat")" \
                "$(_pctrl_csv_quote "$cpu")" \
                "$(_pctrl_csv_quote "$mem")" \
                "$(_pctrl_csv_quote "$rss")" \
                "$(_pctrl_csv_quote "$cmd")" \
                "$(_pctrl_csv_quote "$status_tag")"
        done
    } > "$out_file" || {
        ui_msg_error "Failed to write CSV file: ${out_file}"
        return 1
    }

    ui_msg_success "Exported ${#TELEM_ROWS[@]} process records to ${out_file}"
}

# Export audit log to CSV (Admin only)
pctrl_export_audit_csv() {
    local out_dir="${1:-.}"
    auth_require_admin "Audit Log CSV Export" || return 1

    local audit_file="${AUDIT_LOG:-audit.log}"
    if [[ ! -s "$audit_file" ]]; then
        ui_msg_warn "Audit log (${audit_file}) is empty; nothing to export."
        return 1
    fi

    local ts=""
    ts="$(date '+%Y%m%d_%H%M%S')"
    local out_file="${out_dir}/audit_${ts}.csv"
    local count=0

    {
        printf 'TIMESTAMP,ADMIN,PID,PROCESS,SIGNAL,RESULT,DETAIL\n'
        local f_ts="" f_adm="" f_pid="" f_proc="" f_sig="" f_res="" f_det=""
        while IFS='|' read -r f_ts f_adm f_pid f_proc f_sig f_res f_det; do
            [[ -z "$f_ts" ]] && continue
            printf '%s,%s,%s,%s,%s,%s,%s\n' \
                "$(_pctrl_csv_quote "$f_ts")" \
                "$(_pctrl_csv_quote "$f_adm")" \
                "$(_pctrl_csv_quote "$f_pid")" \
                "$(_pctrl_csv_quote "$f_proc")" \
                "$(_pctrl_csv_quote "$f_sig")" \
                "$(_pctrl_csv_quote "$f_res")" \
                "$(_pctrl_csv_quote "$f_det")"
            (( count += 1 ))
        done < "$audit_file"
    } > "$out_file" || {
        ui_msg_error "Failed to write CSV file: ${out_file}"
        return 1
    }

    ui_msg_success "Exported ${count} audit entries to ${out_file}"
}

# ------------------------------------------------------------------------------
# Threshold & Refresh Settings Editor (Admin Only -> Persists to config.conf)
# ------------------------------------------------------------------------------
pctrl_configure_settings() {
    local width="${1:-$(ui_panel_width)}"
    local cfg_file="${CONFIG_FILE:-config.conf}"

    auth_require_admin "Threshold & Config Settings" || return 1

    ui_box_top "$width" "$C_GREEN"
    ui_box_row "${C_BOLD}${C_GREEN}THRESHOLD & REFRESH CONFIGURATION${C_RESET}" "$width" "$C_GREEN"
    ui_box_divider "$width" "$C_GREEN"
    ui_box_row "${C_CYAN}Current CPU_THRESHOLD    :${C_RESET} ${CPU_THRESHOLD:-40.0}%" "$width" "$C_GREEN"
    ui_box_row "${C_CYAN}Current MEM_THRESHOLD    :${C_RESET} ${MEM_THRESHOLD:-20.0}%" "$width" "$C_GREEN"
    ui_box_row "${C_CYAN}Current REFRESH_INTERVAL :${C_RESET} ${REFRESH_INTERVAL:-2}s" "$width" "$C_GREEN"
    ui_box_row "${C_GRAY}Press Enter on any prompt to keep the current value.${C_RESET}" "$width" "$C_GREEN"
    ui_box_bottom "$width" "$C_GREEN"
    printf '\n'

    local new_cpu="${CPU_THRESHOLD:-40.0}"
    local new_mem="${MEM_THRESHOLD:-20.0}"
    local new_ref="${REFRESH_INTERVAL:-2}"
    local in_val=""

    printf '%sNew CPU Threshold %% [current %s]: %s' "$C_CYAN" "$new_cpu" "$C_RESET"
    IFS= read -r in_val || return 1
    if [[ -n "$in_val" ]]; then
        if [[ "$in_val" =~ ^[0-9]+([.][0-9]+)?$ ]] && LC_ALL=C awk -v v="$in_val" 'BEGIN { exit !(v > 0 && v <= 100) }'; then
            new_cpu="$in_val"
        else
            ui_msg_error "Invalid CPU threshold '${in_val}'. Must be between 0.1 and 100.0."
            return 1
        fi
    fi

    printf '%sNew MEM Threshold %% [current %s]: %s' "$C_CYAN" "$new_mem" "$C_RESET"
    IFS= read -r in_val || return 1
    if [[ -n "$in_val" ]]; then
        if [[ "$in_val" =~ ^[0-9]+([.][0-9]+)?$ ]] && LC_ALL=C awk -v v="$in_val" 'BEGIN { exit !(v > 0 && v <= 100) }'; then
            new_mem="$in_val"
        else
            ui_msg_error "Invalid MEM threshold '${in_val}'. Must be between 0.1 and 100.0."
            return 1
        fi
    fi

    printf '%sNew Refresh Interval in seconds (2 or 5, range 1-60) [current %s]: %s' "$C_CYAN" "$new_ref" "$C_RESET"
    IFS= read -r in_val || return 1
    if [[ -n "$in_val" ]]; then
        if [[ "$in_val" =~ ^[0-9]+$ ]] && (( 10#$in_val >= 1 && 10#$in_val <= 60 )); then
            new_ref=$(( 10#$in_val ))
        else
            ui_msg_error "Invalid refresh interval '${in_val}'. Must be an integer from 1 to 60."
            return 1
        fi
    fi

    local tmp_cfg=""
    tmp_cfg="$(mktemp "${cfg_file}.tmp.XXXXXX" 2>/dev/null || mktemp)"
    cat > "$tmp_cfg" <<EOF
# ==============================================================================
# Process Monitoring & Management Dashboard - Configuration
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
# Format: KEY=VALUE (loaded safely via strict key/value validation)
# ==============================================================================

# CPU usage percentage threshold (%) to flag a process as HIGH CPU
CPU_THRESHOLD=${new_cpu}

# Memory usage percentage threshold (%) to flag a process as HIGH RAM
MEM_THRESHOLD=${new_mem}

# Live telemetry auto-refresh interval in seconds (supported: 2 or 5)
REFRESH_INTERVAL=${new_ref}

# Maximum process rows rendered in the live monitor table (15-20)
PROCESS_LIMIT=${PROCESS_LIMIT:-18}

# Default live monitor sort order: cpu | mem | pid
DEFAULT_SORT=${DEFAULT_SORT:-cpu}
EOF

    chmod 0644 "$tmp_cfg" 2>/dev/null || true
    if mv -f "$tmp_cfg" "$cfg_file"; then
        CPU_THRESHOLD="$new_cpu"
        MEM_THRESHOLD="$new_mem"
        REFRESH_INTERVAL="$new_ref"
        ui_msg_success "Saved settings to ${cfg_file} (CPU>=${CPU_THRESHOLD}%, MEM>=${MEM_THRESHOLD}%, Refresh=${REFRESH_INTERVAL}s)."
    else
        rm -f "$tmp_cfg" 2>/dev/null || true
        ui_msg_error "Failed to update ${cfg_file}."
        return 1
    fi
}
