#!/usr/bin/env bash
# ==============================================================================
# lib/telemetry.sh — System Telemetry, Process Table, Alerting & PCB Inspector
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Reads kernel telemetry from Linux procfs (/proc/stat, /proc/meminfo,
# /proc/loadavg, /proc/uptime, /proc/<pid>/*) and procps (ps).
# Never exports LC_ALL=C globally so UTF-8 UI rendering stays intact; instead
# scopes LC_ALL=C per command for locale-independent decimal math.
# ==============================================================================

# Prevent duplicate sourcing
[[ -n "${_PROC_MON_TELEMETRY_LOADED:-}" ]] && return 0
readonly _PROC_MON_TELEMETRY_LOADED=1

# Ensure UI helpers are available if telemetry.sh is sourced standalone
if [[ -z "${_PROC_MON_UI_LOADED:-}" ]]; then
    _TELEM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    # shellcheck source=lib/ui.sh
    source "${_TELEM_DIR}/ui.sh"
fi

# ------------------------------------------------------------------------------
# Telemetry State & Defaults
# ------------------------------------------------------------------------------
SYS_HOSTNAME="unknown"
SYS_KERNEL="unknown"
SYS_UPTIME="0m"
SYS_CPU_PCT="0.0"
SYS_MEM_TOTAL_MB=0
SYS_MEM_USED_MB=0
SYS_MEM_AVAIL_MB=0
SYS_MEM_PCT="0.0"
SYS_LOAD_AVG="0.00 0.00 0.00"
SYS_RUN_QUEUE="0/0"
SYS_PROC_TOTAL=0
SYS_PROC_ZOMBIE=0
SYS_ALERT_COUNT=0

# Previous /proc/stat jiffies snapshot for non-blocking inter-tick CPU delta
_PREV_CPU_TOTAL=0
_PREV_CPU_IDLE=0

# Collected process rows for the active view (delimited by ASCII 0x1F)
TELEM_ROWS=()
TELEM_SEARCH_ROWS=()

# Tracks currently active alerts ("pid:reason" -> 1) to avoid log spam per tick
declare -A _TELEM_SEEN_ALERTS

# ------------------------------------------------------------------------------
# Initialization & System Metric Samplers (/proc)
# ------------------------------------------------------------------------------
telemetry_init() {
    SYS_HOSTNAME="$(uname -n 2>/dev/null || printf 'linux')"
    SYS_KERNEL="$(uname -r 2>/dev/null || printf 'unknown')"
    _PREV_CPU_TOTAL=0
    _PREV_CPU_IDLE=0

    # Prime initial CPU baseline if procfs is present
    if [[ -r /proc/stat ]]; then
        local snap=""
        snap="$(_telemetry_read_proc_stat)"
        read -r _PREV_CPU_TOTAL _PREV_CPU_IDLE <<< "$snap"
    fi
}

# Read aggregate CPU jiffies (total, idle+iowait) from /proc/stat line 1
_telemetry_read_proc_stat() {
    LC_ALL=C awk '/^cpu[[:space:]]+/ {
        user = $2; nice = $3; sys = $4; idle = $5;
        iowait = ($6 != "" ? $6 : 0);
        irq = ($7 != "" ? $7 : 0);
        softirq = ($8 != "" ? $8 : 0);
        steal = ($9 != "" ? $9 : 0);
        idle_all = idle + iowait;
        total = user + nice + sys + idle_all + irq + softirq + steal;
        printf "%.0f %.0f\n", total, idle_all;
        exit;
    }' /proc/stat 2>/dev/null || printf '0 0\n'
}

# Compute real-time CPU % since previous tick (first call samples a brief 0.25s)
telemetry_sample_cpu() {
    if [[ ! -r /proc/stat ]]; then
        SYS_CPU_PCT="0.0"
        return 1
    fi

    if (( _PREV_CPU_TOTAL == 0 )); then
        local first_snap=""
        first_snap="$(_telemetry_read_proc_stat)"
        read -r _PREV_CPU_TOTAL _PREV_CPU_IDLE <<< "$first_snap"
        sleep 0.25 2>/dev/null || sleep 1
    fi

    local cur_snap="" cur_total=0 cur_idle=0
    cur_snap="$(_telemetry_read_proc_stat)"
    read -r cur_total cur_idle <<< "$cur_snap"

    local d_total=$(( cur_total - _PREV_CPU_TOTAL ))
    local d_idle=$(( cur_idle - _PREV_CPU_IDLE ))

    if (( d_total > 0 )); then
        SYS_CPU_PCT="$(LC_ALL=C awk -v dt="$d_total" -v di="$d_idle" 'BEGIN {
            pct = 100.0 * (dt - di) / dt;
            if (pct < 0) pct = 0;
            if (pct > 100) pct = 100;
            printf "%.1f", pct;
        }')"
        _PREV_CPU_TOTAL="$cur_total"
        _PREV_CPU_IDLE="$cur_idle"
    fi
}

# Parse /proc/meminfo for physical RAM usage (in MB and %)
telemetry_sample_memory() {
    if [[ ! -r /proc/meminfo ]]; then
        return 1
    fi

    local mem_line=""
    mem_line="$(LC_ALL=C awk '
        /^MemTotal:/     { total = $2 }
        /^MemAvailable:/ { avail = $2; has_avail = 1 }
        /^MemFree:/      { mfree = $2 }
        /^Buffers:/      { buffers = $2 }
        /^Cached:/       { cached = $2 }
        END {
            if (!has_avail) avail = mfree + buffers + cached;
            used = total - avail;
            if (used < 0) used = 0;
            total_mb = int(total / 1024);
            used_mb  = int(used / 1024);
            avail_mb = int(avail / 1024);
            pct = (total > 0) ? (100.0 * used / total) : 0.0;
            printf "%d %d %d %.1f\n", total_mb, used_mb, avail_mb, pct;
        }
    ' /proc/meminfo)"

    read -r SYS_MEM_TOTAL_MB SYS_MEM_USED_MB SYS_MEM_AVAIL_MB SYS_MEM_PCT <<< "$mem_line"
}

# Format kernel uptime cleanly from /proc/uptime (seconds since boot)
telemetry_sample_uptime() {
    if [[ -r /proc/uptime ]]; then
        SYS_UPTIME="$(LC_ALL=C awk '{
            s = int($1);
            d = int(s / 86400);
            h = int((s % 86400) / 3600);
            m = int((s % 3600) / 60);
            if (d > 0)      printf "%dd %dh %dm", d, h, m;
            else if (h > 0) printf "%dh %dm", h, m;
            else            printf "%dm %ds", m, (s % 60);
        }' /proc/uptime)"
    else
        SYS_UPTIME="$(LC_ALL=C uptime -p 2>/dev/null | sed 's/^up //' || printf 'N/A')"
    fi
}

# Read 1m/5m/15m load averages and runnable/total kernel entities from /proc/loadavg
telemetry_sample_loadavg() {
    if [[ -r /proc/loadavg ]]; then
        local l1="" l5="" l15="" rq="" _rest=""
        read -r l1 l5 l15 rq _rest < /proc/loadavg
        SYS_LOAD_AVG="${l1} ${l5} ${l15}"
        SYS_RUN_QUEUE="${rq}"
    fi
}

telemetry_sample_system() {
    telemetry_sample_cpu
    telemetry_sample_memory
    telemetry_sample_uptime
    telemetry_sample_loadavg
}

# ------------------------------------------------------------------------------
# Process Table Collection, Anomaly Classification & Alert Logging
# ------------------------------------------------------------------------------

# Return next filter mode in cycle: ALL -> HIGH -> ABNORMAL -> ALL
telemetry_next_filter() {
    local current="${1:-ALL}"
    case "$current" in
        ALL)      printf 'HIGH' ;;
        HIGH)     printf 'ABNORMAL' ;;
        *)        printf 'ALL' ;;
    esac
}

# Human-readable label for filter state
telemetry_filter_label() {
    case "${1:-ALL}" in
        ALL)      printf 'ALL' ;;
        HIGH)     printf 'HIGH CPU/RAM' ;;
        ABNORMAL) printf 'ZOMBIE/UNRESPONSIVE' ;;
        ALERTS)   printf 'ALL ALERTS' ;;
        *)        printf 'ALL' ;;
    esac
}

# Collect processes from ps, classify anomalies, update counts, and optionally log alerts.
# Usage: telemetry_collect_processes <sort_mode> <filter_mode> [limit=18] [hog_csv=""] [log_alerts=0]
# Populates: TELEM_ROWS, SYS_PROC_TOTAL, SYS_PROC_ZOMBIE, SYS_ALERT_COUNT
telemetry_collect_processes() {
    local sort_mode="${1:-cpu}"
    local filter_mode="${2:-ALL}"
    local limit="${3:-${PROCESS_LIMIT:-18}}"
    local hog_csv="${4:-}"
    local log_alerts="${5:-0}"

    local cpu_thresh="${CPU_THRESHOLD:-40.0}"
    local mem_thresh="${MEM_THRESHOLD:-20.0}"
    local alerts_file="${ALERTS_LOG:-alerts.log}"

    local sort_flag="--sort=-%cpu"
    case "$sort_mode" in
        mem) sort_flag="--sort=-%mem" ;;
        pid) sort_flag="--sort=+pid" ;;
        *)   sort_flag="--sort=-%cpu" ;;
    esac

    TELEM_ROWS=()
    SYS_PROC_TOTAL=0
    SYS_PROC_ZOMBIE=0
    SYS_ALERT_COUNT=0

    local raw_ps=""
    raw_ps="$(LC_ALL=C ps -eo pid=,ppid=,user:12=,stat=,%cpu=,%mem=,rss=,comm= "$sort_flag" 2>/dev/null)" || return 1

    # Single-pass awk classifies all processes, tallies totals/zombies, and applies filters.
    # Record separator inside stdout is ASCII 0x1F (\037) to survive spaces in command names.
    local awk_out=""
    awk_out="$(LC_ALL=C awk \
        -v cpu_t="$cpu_thresh" \
        -v mem_t="$mem_thresh" \
        -v fmode="$filter_mode" \
        -v lim="$limit" \
        -v hogs="$hog_csv" '
        BEGIN {
            sep = "\037";
            total = 0;
            zombies = 0;
            alerts = 0;
            emitted = 0;
        }
        {
            if (NF < 8) next;
            pid  = $1;
            ppid = $2;
            user = $3;
            stat = $4;
            cpu  = $5 + 0.0;
            mem  = $6 + 0.0;
            rss  = $7 + 0.0;

            cmd = $8;
            for (i = 9; i <= NF; i++) cmd = cmd " " $i;
            gsub(/\037/, " ", cmd);

            total++;
            st1 = substr(stat, 1, 1);
            if (st1 == "Z") zombies++;

            is_hog = (hogs != "" && index(hogs, "," pid ",") > 0) ? 1 : 0;
            is_high_cpu = (cpu >= cpu_t + 0.0) ? 1 : 0;
            is_high_mem = (mem >= mem_t + 0.0) ? 1 : 0;
            is_zombie = (st1 == "Z") ? 1 : 0;
            # D = Uninterruptible sleep (hung I/O), T/t = Stopped/Frozen
            is_unresp = (st1 == "D" || st1 == "T" || st1 == "t") ? 1 : 0;

            reason = "";
            level  = "OK";

            if (is_zombie) {
                reason = "ZOMBIE";
                level = "CRIT";
            } else if (is_unresp) {
                reason = "UNRESPONSIVE";
                level = "CRIT";
            }

            if (is_high_cpu && is_high_mem) {
                reason = (reason != "" ? reason "+CPU+RAM" : "HIGH CPU+RAM");
                level = "CRIT";
            } else if (is_high_cpu) {
                reason = (reason != "" ? reason "+HIGH CPU" : "HIGH CPU");
                level = "CRIT";
            } else if (is_high_mem) {
                reason = (reason != "" ? reason "+HIGH RAM" : "HIGH RAM");
                if (level == "OK") level = "WARN";
            }

            if (reason != "") alerts++;

            include = 0;
            if (fmode == "ALL") {
                include = 1;
            } else if (fmode == "HIGH") {
                if (is_high_cpu || is_high_mem || is_hog) include = 1;
            } else if (fmode == "ABNORMAL") {
                if (is_zombie || is_unresp) include = 1;
            } else if (fmode == "ALERTS") {
                if (reason != "" || is_hog) include = 1;
            }

            rss_mb = rss / 1024.0;
            if (reason == "") reason = "OK";

            # Emit unseen/active alerts on a tagged channel so alerts.log stays deduplicated
            if (reason != "OK") {
                printf "ALERT%s%s%s%s%s%s%s%.1f%s%.1f%s%s%s%s\n",
                    sep, pid, sep, user, sep, stat, sep, cpu, sep, mem, sep, cmd, sep, reason;
            }

            if (include && (lim <= 0 || emitted < lim)) {
                emitted++;
                printf "ROW%s%s%s%s%s%s%s%s%s%.1f%s%.1f%s%.1f%s%s%s%s%s%s%s%d\n",
                    sep, pid, sep, ppid, sep, user, sep, stat, sep, cpu, sep, mem, sep, rss_mb, sep, cmd, sep, reason, sep, level, sep, is_hog;
            }
        }
        END {
            printf "META%s%d%s%d%s%d\n", sep, total, sep, zombies, sep, alerts;
        }
    ' <<< "$raw_ps")"

    declare -A active_alert_keys=()
    local now_ts=""
    if [[ "$log_alerts" -eq 1 ]]; then
        now_ts="$(date '+%Y-%m-%d %H:%M:%S')"
    fi

    local sep=$'\x1f'
    local line="" tag=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        tag="${line%%"${sep}"*}"
        case "$tag" in
            ROW)
                TELEM_ROWS+=("${line#ROW"${sep}"}")
                ;;
            META)
                local _m="" _t=0 _z=0 _a=0
                IFS="$sep" read -r _m _t _z _a <<< "$line"
                SYS_PROC_TOTAL="${_t:-0}"
                SYS_PROC_ZOMBIE="${_z:-0}"
                SYS_ALERT_COUNT="${_a:-0}"
                ;;
            ALERT)
                if [[ "$log_alerts" -eq 1 ]]; then
                    local _tag="" a_pid="" a_user="" a_stat="" a_cpu="" a_mem="" a_cmd="" a_reason=""
                    IFS="$sep" read -r _tag a_pid a_user a_stat a_cpu a_mem a_cmd a_reason <<< "$line"
                    local alert_key="${a_pid}:${a_reason}"
                    active_alert_keys["$alert_key"]=1
                    if [[ -z "${_TELEM_SEEN_ALERTS[$alert_key]:-}" ]]; then
                        _TELEM_SEEN_ALERTS["$alert_key"]=1
                        local safe_cmd="${a_cmd//|//}"
                        printf '%s|%s|%s|%s|%s%%|%s%%|%s|%s\n' \
                            "$now_ts" "$a_pid" "$a_user" "$a_stat" "$a_cpu" "$a_mem" "$safe_cmd" "$a_reason" \
                            >> "$alerts_file" 2>/dev/null || true
                    fi
                fi
                ;;
        esac
    done <<< "$awk_out"

    # Prune resolved alerts so re-occurring anomalies get logged again cleanly
    if [[ "$log_alerts" -eq 1 ]]; then
        local existing_key=""
        for existing_key in "${!_TELEM_SEEN_ALERTS[@]}"; do
            if [[ -z "${active_alert_keys[$existing_key]:-}" ]]; then
                unset "_TELEM_SEEN_ALERTS[$existing_key]"
            fi
        done
    fi
}

# ------------------------------------------------------------------------------
# Process Table Formatter (Shared by Live Monitor, Alert View & Search)
# ------------------------------------------------------------------------------
telemetry_format_process_rows() {
    local width="${1:-$(ui_panel_width)}"
    local border_color="${2:-$C_GREEN}"
    local mode="${3:-rows}" # "rows" uses TELEM_ROWS; "search" uses TELEM_SEARCH_ROWS

    local inner=$(( width - 4 ))
    (( inner < 66 )) && inner=66

    local w_pid=7 w_ppid=7 w_user=10 w_stat=5 w_cpu=6 w_mem=6 w_rss=8 fixed_w=57 status_w=19
    if (( inner < 88 )); then
        w_pid=6 w_ppid=6 w_user=9 w_stat=4 w_cpu=5 w_mem=5 w_rss=7 fixed_w=50 status_w=12
    elif (( inner >= 100 )); then
        status_w=20
    fi

    local cmd_w=$(( inner - fixed_w - status_w ))
    (( cmd_w < 8 )) && cmd_w=8

    local hdr=""
    printf -v hdr "%-${w_pid}s %-${w_ppid}s %-${w_user}s %-${w_stat}s %${w_cpu}s %${w_mem}s %${w_rss}s %-${cmd_w}s %-${status_w}s" \
        "PID" "PPID" "USER" "STAT" "%CPU" "%MEM" "RSS(MB)" "COMMAND" "STATUS/ALERT"
    ui_box_row "${C_BOLD}${C_BG_HEADER}${C_CYAN}${hdr}${C_RESET}" "$width" "$border_color"

    local list_len=0
    if [[ "$mode" == "search" ]]; then
        list_len="${#TELEM_SEARCH_ROWS[@]}"
    else
        list_len="${#TELEM_ROWS[@]}"
    fi

    if (( list_len == 0 )); then
        ui_box_row "${C_GRAY}No processes match the current view/filter criteria.${C_RESET}" "$width" "$border_color"
        return 0
    fi

    local sep=$'\x1f'
    local entry="" pid="" ppid="" user="" stat="" cpu="" mem="" rss_mb="" cmd="" reason="" level="" is_hog=""
    local idx=0
    for (( idx = 0; idx < list_len; idx++ )); do
        if [[ "$mode" == "search" ]]; then
            entry="${TELEM_SEARCH_ROWS[$idx]}"
        else
            entry="${TELEM_ROWS[$idx]}"
        fi

        IFS="$sep" read -r pid ppid user stat cpu mem rss_mb cmd reason level is_hog <<< "$entry"

        local user_disp="" stat_disp="" cmd_disp=""
        user_disp="$(ui_truncate "$user" "$w_user")"
        stat_disp="$(ui_truncate "$stat" "$w_stat")"
        cmd_disp="$(ui_truncate "$cmd" "$cmd_w")"

        # Highlight status label & row color by OS anomaly / hog tracking
        local status_raw="" status_col="$C_GREEN" row_col="$C_WHITE"
        if [[ "$is_hog" == "1" ]]; then
            if [[ "$reason" != "OK" ]] && (( status_w >= ${#reason} + 12 )); then
                status_raw="[TEST HOG:${reason}]"
            else
                status_raw="[TEST HOG]"
            fi
            status_col="${C_BOLD}${C_RED}"
            row_col="$C_RED"
        elif [[ "$level" == "CRIT" ]]; then
            status_raw="[${reason}]"
            status_col="${C_BOLD}${C_RED}"
            row_col="$C_RED"
        elif [[ "$level" == "WARN" ]]; then
            status_raw="[${reason}]"
            status_col="${C_BOLD}${C_AMBER}"
            row_col="$C_AMBER"
        else
            status_raw="[OK]"
            status_col="$C_GREEN"
            row_col="$C_WHITE"
        fi

        local status_disp=""
        status_disp="$(ui_truncate "$status_raw" "$status_w")"

        local left_cols=""
        printf -v left_cols "%-${w_pid}s %-${w_ppid}s %-${w_user}s %-${w_stat}s %${w_cpu}s %${w_mem}s %${w_rss}s %-${cmd_w}s " \
            "$pid" "$ppid" "$user_disp" "$stat_disp" "$cpu" "$mem" "$rss_mb" "$cmd_disp"

        local styled_status=""
        printf -v styled_status '%s%-*s%s' "$status_col" "$status_w" "$status_disp" "$C_RESET"

        ui_box_row "${row_col}${left_cols}${C_RESET}${styled_status}" "$width" "$border_color"
    done
}

# ------------------------------------------------------------------------------
# Interactive Process Search (Fixed-String Case-Insensitive grep -Fi)
# ------------------------------------------------------------------------------
telemetry_search_processes() {
    local query="$1"
    local hog_csv="${2:-}"
    local cpu_thresh="${CPU_THRESHOLD:-40.0}"
    local mem_thresh="${MEM_THRESHOLD:-20.0}"

    TELEM_SEARCH_ROWS=()
    [[ -z "$query" ]] && return 1

    local raw_ps="" matched=""
    raw_ps="$(LC_ALL=C ps -eo pid=,ppid=,user:12=,stat=,%cpu=,%mem=,rss=,args= --sort=-%cpu 2>/dev/null)" || return 1

    # Always pass `--` before $query so leading dashes never act as grep options
    matched="$(LC_ALL=C grep -Fi -- "$query" <<< "$raw_ps" || true)"
    [[ -z "$matched" ]] && return 0

    local awk_out=""
    awk_out="$(LC_ALL=C awk \
        -v cpu_t="$cpu_thresh" \
        -v mem_t="$mem_thresh" \
        -v hogs="$hog_csv" '
        BEGIN { sep = "\037"; }
        {
            if (NF < 8) next;
            pid  = $1;
            ppid = $2;
            user = $3;
            stat = $4;
            cpu  = $5 + 0.0;
            mem  = $6 + 0.0;
            rss  = $7 + 0.0;

            cmd = $8;
            for (i = 9; i <= NF; i++) cmd = cmd " " $i;
            gsub(/\037/, " ", cmd);

            st1 = substr(stat, 1, 1);
            is_hog = (hogs != "" && index(hogs, "," pid ",") > 0) ? 1 : 0;
            is_high_cpu = (cpu >= cpu_t + 0.0) ? 1 : 0;
            is_high_mem = (mem >= mem_t + 0.0) ? 1 : 0;
            is_zombie = (st1 == "Z") ? 1 : 0;
            is_unresp = (st1 == "D" || st1 == "T" || st1 == "t") ? 1 : 0;

            reason = "";
            level  = "OK";
            if (is_zombie)      { reason = "ZOMBIE"; level = "CRIT"; }
            else if (is_unresp) { reason = "UNRESPONSIVE"; level = "CRIT"; }

            if (is_high_cpu && is_high_mem) {
                reason = (reason != "" ? reason "+CPU+RAM" : "HIGH CPU+RAM");
                level = "CRIT";
            } else if (is_high_cpu) {
                reason = (reason != "" ? reason "+HIGH CPU" : "HIGH CPU");
                level = "CRIT";
            } else if (is_high_mem) {
                reason = (reason != "" ? reason "+HIGH RAM" : "HIGH RAM");
                if (level == "OK") level = "WARN";
            }
            if (reason == "") reason = "OK";

            printf "%s%s%s%s%s%s%s%s%.1f%s%.1f%s%.1f%s%s%s%s%s%s%s%d\n",
                pid, sep, ppid, sep, user, sep, stat, sep, cpu, sep, mem, sep, (rss / 1024.0), sep, cmd, sep, reason, sep, level, sep, is_hog;
        }
    ' <<< "$matched")"

    local line=""
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        TELEM_SEARCH_ROWS+=("$line")
    done <<< "$awk_out"
}

# ------------------------------------------------------------------------------
# Dedicated Alert & Anomaly View
# ------------------------------------------------------------------------------
telemetry_render_alerts_view() {
    local hog_csv="${1:-}"
    local width="${2:-$(ui_panel_width)}"

    telemetry_collect_processes "cpu" "ALERTS" 30 "$hog_csv" 1

    ui_box_top "$width" "$C_AMBER"
    ui_box_split_row \
        "${C_BOLD}${C_AMBER}RESOURCE HOG & ANOMALY ALERT DETECTOR${C_RESET}" \
        "${C_GRAY}Thresholds: CPU>=${CPU_THRESHOLD:-40.0}% | MEM>=${MEM_THRESHOLD:-20.0}%${C_RESET}" \
        "$width" "$C_AMBER"
    ui_box_row \
        "${C_GRAY}Flags HIGH CPU/RAM, Zombie (Z), Frozen/Hung (D/T) -> Log: ${ALERTS_LOG:-alerts.log}${C_RESET}" \
        "$width" "$C_AMBER"
    ui_box_divider "$width" "$C_AMBER"

    if (( ${#TELEM_ROWS[@]} == 0 )); then
        ui_box_row "$(ui_badge OK CLEAN) All ${SYS_PROC_TOTAL} active processes are within healthy thresholds." "$width" "$C_AMBER"
    else
        telemetry_format_process_rows "$width" "$C_AMBER" "rows"
    fi

    ui_box_divider "$width" "$C_AMBER"
    ui_box_row "${C_CYAN}Summary:${C_RESET} Flagged=${SYS_ALERT_COUNT}  Zombies=${SYS_PROC_ZOMBIE}  Total Processes=${SYS_PROC_TOTAL}" "$width" "$C_AMBER"
    ui_box_bottom "$width" "$C_AMBER"
}

# ------------------------------------------------------------------------------
# Live PCB (Process Control Block) Inspector (/proc/<pid>)
# ------------------------------------------------------------------------------
telemetry_inspect_pcb() {
    local pid="$1"
    local width="${2:-$(ui_panel_width)}"

    if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
        ui_msg_error "Invalid PID '$pid'. Please enter a positive numeric PID."
        return 1
    fi

    local proc_dir="/proc/${pid}"
    if [[ ! -d "$proc_dir" ]]; then
        ui_msg_error "Process PID ${pid} does not exist (no entry at ${proc_dir})."
        return 1
    fi

    local pcb_name="<unavailable>"
    local pcb_state="<unavailable>"
    local pcb_pid="$pid"
    local pcb_ppid="?"
    local pcb_uid="?"
    local pcb_owner="?"
    local pcb_threads="?"
    local pcb_vmsize="N/A (kernel thread)"
    local pcb_vmrss="N/A (kernel thread)"
    local pcb_vol_ctxt="?"
    local pcb_nonvol_ctxt="?"

    # 1. Read /proc/<pid>/status (usually 0444; parses PCB state, UID, memory, context switches)
    if [[ -r "${proc_dir}/status" ]]; then
        local status_parsed=""
        status_parsed="$(LC_ALL=C awk -F':' '
            function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s; }
            /^Name:/                      { name = trim($2) }
            /^State:/                     { state = trim($2) }
            /^Pid:/                       { p = trim($2) }
            /^PPid:/                      { pp = trim($2) }
            /^Uid:/                       { split(trim($2), u, /[ \t]+/); uid = u[1] }
            /^Threads:/                   { thr = trim($2) }
            /^VmSize:/                    { vms = trim($2) }
            /^VmRSS:/                     { vmr = trim($2) }
            /^voluntary_ctxt_switches:/   { vctx = trim($2) }
            /^nonvoluntary_ctxt_switches:/{ nvctx = trim($2) }
            END {
                sep = "\037";
                if (vms == "") vms = "0 kB (kernel thread)";
                if (vmr == "") vmr = "0 kB (kernel thread)";
                printf "%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s%s\n",
                    name, sep, state, sep, p, sep, pp, sep, uid, sep, thr, sep, vms, sep, vmr, sep, vctx, sep, nvctx;
            }
        ' "${proc_dir}/status" 2>/dev/null || true)"

        if [[ -n "$status_parsed" ]]; then
            local sep=$'\x1f'
            IFS="$sep" read -r \
                pcb_name pcb_state pcb_pid pcb_ppid pcb_uid pcb_threads \
                pcb_vmsize pcb_vmrss pcb_vol_ctxt pcb_nonvol_ctxt <<< "$status_parsed"
        fi
    else
        pcb_name="<restricted>"
        pcb_state="<restricted>"
    fi

    # Resolve real UID to username safely via id or /etc/passwd
    if [[ "$pcb_uid" =~ ^[0-9]+$ ]]; then
        pcb_owner="$(id -nu "$pcb_uid" 2>/dev/null || LC_ALL=C awk -F: -v uid="$pcb_uid" '$3 == uid { print $1; exit }' /etc/passwd 2>/dev/null || printf '%s' "$pcb_uid")"
    fi

    # 2. Read Priority and Nice from /proc/<pid>/stat
    # Note: Field 2 (comm) is inside (...) and may contain spaces or ')'.
    # Stripping through the LAST ')' ensures priority ($18 -> $16) and nice ($19 -> $17) never shift.
    local pcb_prio="?" pcb_nice="?"
    if [[ -r "${proc_dir}/stat" ]]; then
        local stat_line=""
        stat_line="$(LC_ALL=C awk '{
            if (sub(/^.*\)[[:space:]]+/, "")) {
                printf "%s %s\n", $16, $17;
            }
        }' "${proc_dir}/stat" 2>/dev/null || true)"
        if [[ -n "$stat_line" ]]; then
            read -r pcb_prio pcb_nice <<< "$stat_line"
        fi
    fi

    # 3. Read NUL-delimited /proc/<pid>/cmdline safely in pure Bash
    local pcb_cmdline=""
    if [[ -r "${proc_dir}/cmdline" ]]; then
        local arg=""
        while IFS= read -r -d '' arg || [[ -n "$arg" ]]; do
            pcb_cmdline+="${pcb_cmdline:+ }${arg}"
        done < "${proc_dir}/cmdline" 2>/dev/null || true
        if [[ -z "$pcb_cmdline" ]]; then
            pcb_cmdline="[${pcb_name}] (kernel thread or zombie — empty user cmdline)"
        fi
    else
        pcb_cmdline="<restricted>"
    fi

    # 4. Read /proc/<pid>/exe symlink (protected by ptrace permissions for root processes)
    local pcb_exe="<restricted>"
    if [[ -L "${proc_dir}/exe" ]]; then
        local exe_target=""
        if exe_target="$(readlink "${proc_dir}/exe" 2>/dev/null)" && [[ -n "$exe_target" ]]; then
            pcb_exe="$exe_target"
        fi
    fi

    # 5. Count open File Descriptors in /proc/<pid>/fd safely without crashing on EACCES
    local pcb_fds="<restricted>"
    if [[ -r "${proc_dir}/fd" && -x "${proc_dir}/fd" ]]; then
        local fd_count=""
        fd_count="$( (
            shopt -s nullglob
            local entries=( "${proc_dir}/fd"/* )
            printf '%d' "${#entries[@]}"
        ) 2>/dev/null || true )"
        if [[ "$fd_count" =~ ^[0-9]+$ ]]; then
            pcb_fds="${fd_count} open descriptor(s)"
        fi
    fi

    # 6. Render Formatted Kernel PCB Panel + 3-Line OS Theory Footer
    ui_box_top "$width" "$C_CYAN"
    ui_box_split_row \
        "${C_BOLD}${C_CYAN}LIVE PROCESS CONTROL BLOCK (PCB) INSPECTOR${C_RESET}" \
        "${C_GREEN}Source: /proc/${pcb_pid}/*${C_RESET}" \
        "$width" "$C_CYAN"
    ui_box_divider "$width" "$C_CYAN"

    ui_box_row "$(printf '%s%-25s%s %s (Name: %s)' "$C_CYAN" "PID / PPID:" "$C_RESET" "${pcb_pid} / ${pcb_ppid}" "$pcb_name")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Kernel State:" "$C_RESET" "$pcb_state")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s (UID: %s)' "$C_CYAN" "Owner / UID:" "$C_RESET" "$pcb_owner" "$pcb_uid")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Thread Count:" "$C_RESET" "$pcb_threads")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s Priority=%s  Nice=%s' "$C_CYAN" "Scheduling:" "$C_RESET" "$pcb_prio" "$pcb_nice")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Virtual Memory (VmSize):" "$C_RESET" "$pcb_vmsize")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Resident RAM (VmRSS):" "$C_RESET" "$pcb_vmrss")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s Voluntary=%s  Involuntary=%s' "$C_CYAN" "Context Switches:" "$C_RESET" "$pcb_vol_ctxt" "$pcb_nonvol_ctxt")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Open FDs (/proc/fd):" "$C_RESET" "$pcb_fds")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Executable (/proc/exe):" "$C_RESET" "$pcb_exe")" "$width" "$C_CYAN"
    ui_box_row "$(printf '%s%-25s%s %s' "$C_CYAN" "Command Line:" "$C_RESET" "$pcb_cmdline")" "$width" "$C_CYAN"

    ui_box_divider "$width" "$C_CYAN"
    ui_box_row "${C_GRAY}OS PCB [1/3]: PID/PPID/UID=identity; State(R/S/D/Z/T)=scheduler status.${C_RESET}" "$width" "$C_CYAN"
    ui_box_row "${C_GRAY}OS PCB [2/3]: Prio/Nice=CPU scheduling; CtxtSwitches=yields/preemptions.${C_RESET}" "$width" "$C_CYAN"
    ui_box_row "${C_GRAY}OS PCB [3/3]: VmSize/VmRSS=virtual/RAM pages; /proc/fd=open file table.${C_RESET}" "$width" "$C_CYAN"
    ui_box_bottom "$width" "$C_CYAN"
}
