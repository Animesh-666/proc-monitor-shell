#!/usr/bin/env bash
# ==============================================================================
# telemetry_check.sh — Stage 1 Standalone Environment & Telemetry Verifier
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Verifies:
#   1. GNU Bash 4.0+ and zero-dependency Linux standard utilities
#   2. Dark ANSI theme, box drawing, and ASCII/UTF-8 progress bars (lib/ui.sh)
#   3. Real-time CPU % computed from two /proc/stat jiffies snapshots
#   4. RAM usage parsed from /proc/meminfo (cross-checked with free -m)
#   5. Top running processes formatted from ps
# ==============================================================================

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/config.conf"
UI_LIB="${SCRIPT_DIR}/lib/ui.sh"

# Default configuration fallback before loading config.conf
CPU_THRESHOLD=40.0
MEM_THRESHOLD=20.0
REFRESH_INTERVAL=2
PROCESS_LIMIT=18
DEFAULT_SORT="cpu"

# Safe key=value parser (never executes arbitrary code from config.conf)
load_config_safe() {
    local cfg="$1"
    [[ -r "$cfg" ]] || return 0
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
                    [[ "$val" =~ ^[0-9]+([.][0-9]+)?$ ]] && CPU_THRESHOLD="$val"
                    ;;
                MEM_THRESHOLD)
                    [[ "$val" =~ ^[0-9]+([.][0-9]+)?$ ]] && MEM_THRESHOLD="$val"
                    ;;
                REFRESH_INTERVAL)
                    [[ "$val" =~ ^[0-9]+$ ]] && REFRESH_INTERVAL="$val"
                    ;;
                PROCESS_LIMIT)
                    [[ "$val" =~ ^[0-9]+$ ]] && PROCESS_LIMIT="$val"
                    ;;
                DEFAULT_SORT)
                    [[ "$val" =~ ^(cpu|mem|pid)$ ]] && DEFAULT_SORT="$val"
                    ;;
            esac
        fi
    done < "$cfg"
}

if [[ ! -r "$UI_LIB" ]]; then
    printf 'ERROR: Missing UI library at %s\n' "$UI_LIB" >&2
    exit 1
fi

load_config_safe "$CONFIG_FILE"
# shellcheck source=lib/ui.sh
source "$UI_LIB"
ui_init

trap ui_restore_terminal EXIT INT TERM

# ------------------------------------------------------------------------------
# Helper: Read total and idle CPU jiffies from /proc/stat
# Kernel /proc/stat first line format:
#   cpu  user nice system idle iowait irq softirq steal [guest guest_nice]
# CPU busy % over interval = 100 * (delta_total - delta_idle) / delta_total
# ------------------------------------------------------------------------------
read_proc_stat_totals() {
    LC_ALL=C awk '/^cpu[[:space:]]+/ {
        user=$2; nice=$3; sys=$4; idle=$5;
        iowait=($6 != "" ? $6 : 0);
        irq=($7 != "" ? $7 : 0);
        softirq=($8 != "" ? $8 : 0);
        steal=($9 != "" ? $9 : 0);
        idle_all = idle + iowait;
        total = user + nice + sys + idle_all + irq + softirq + steal;
        printf "%.0f %.0f\n", total, idle_all;
        exit
    }' /proc/stat
}

# ------------------------------------------------------------------------------
# Main Verification Flow
# ------------------------------------------------------------------------------
main() {
    local w=""
    w="$(ui_panel_width)"
    local failures=0

    ui_banner \
        "STAGE 1 VERIFICATION — LINUX TELEMETRY & UI CHECK" \
        "OS Mini Project (PCC-CS592) | Charset: ${UI_CHARSET} | Width: ${w} cols" \
        "$w" "$C_GREEN"
    printf '\n'

    # 1. Bash version & Linux /proc checks
    ui_box_top "$w" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_WHITE}1. Environment & Dependency Audit${C_RESET}" "$w" "$C_CYAN"
    ui_box_divider "$w" "$C_CYAN"

    local bash_major="${BASH_VERSINFO[0]:-0}"
    if (( bash_major >= 4 )); then
        ui_box_row "$(ui_badge OK PASS) GNU Bash ${BASH_VERSION}" "$w" "$C_CYAN"
    else
        ui_box_row "$(ui_badge CRIT FAIL) GNU Bash 4.0+ required (found ${BASH_VERSION:-unknown})" "$w" "$C_CYAN"
        (( failures += 1 ))
    fi

    local req_tools=(ps awk grep sed free uptime kill sha256sum tput date head tail wc mktemp readlink)
    local missing_tools=()
    local tool=""
    for tool in "${req_tools[@]}"; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            missing_tools+=("$tool")
        fi
    done

    if (( ${#missing_tools[@]} == 0 )); then
        ui_box_row "$(ui_badge OK PASS) All ${#req_tools[@]} POSIX/GNU utilities present (zero third-party deps)" "$w" "$C_CYAN"
    else
        ui_box_row "$(ui_badge CRIT FAIL) Missing utilities: ${missing_tools[*]}" "$w" "$C_CYAN"
        (( failures += 1 ))
    fi

    if [[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]]; then
        ui_box_row "$(ui_badge OK PASS) Kernel procfs readable (/proc/stat, /proc/meminfo, /proc/loadavg)" "$w" "$C_CYAN"
    else
        ui_box_row "$(ui_badge CRIT FAIL) Linux /proc virtual filesystem unavailable on this OS" "$w" "$C_CYAN"
        ui_box_bottom "$w" "$C_CYAN"
        exit 1
    fi

    ui_box_row "$(ui_badge INFO CONF) Thresholds: CPU>=${CPU_THRESHOLD}%  MEM>=${MEM_THRESHOLD}%  Refresh=${REFRESH_INTERVAL}s  Rows=${PROCESS_LIMIT}" "$w" "$C_CYAN"
    ui_box_bottom "$w" "$C_CYAN"
    printf '\n'

    # 2. CPU Delta Test (/proc/stat)
    ui_box_top "$w" "$C_GREEN"
    ui_box_row "${C_BOLD}${C_WHITE}2. Real-Time CPU Utilization (/proc/stat 1s Jiffies Delta)${C_RESET}" "$w" "$C_GREEN"
    ui_box_divider "$w" "$C_GREEN"

    local t1="" t2="" total1=0 idle1=0 total2=0 idle2=0
    t1="$(read_proc_stat_totals)"
    sleep 1
    t2="$(read_proc_stat_totals)"

    read -r total1 idle1 <<< "$t1"
    read -r total2 idle2 <<< "$t2"

    local cpu_pct="0.0"
    local d_total=$(( total2 - total1 ))
    local d_idle=$(( idle2 - idle1 ))
    if (( d_total > 0 )); then
        cpu_pct="$(LC_ALL=C awk -v dt="$d_total" -v di="$d_idle" 'BEGIN {
            pct = 100.0 * (dt - di) / dt;
            if (pct < 0) pct = 0;
            if (pct > 100) pct = 100;
            printf "%.1f", pct;
        }')"
    else
        (( failures += 1 ))
    fi

    local cpu_bar="" cpu_col="" load_avg="" host_kernel=""
    cpu_bar="$(ui_progress_bar "$cpu_pct" 26 50 80)"
    cpu_col="$(ui_color_for_pct "$cpu_pct" 50 80)"
    read -r load_avg < /proc/loadavg
    load_avg="$(LC_ALL=C awk '{print $1, $2, $3}' <<< "$load_avg")"
    host_kernel="$(uname -n) | Kernel $(uname -r)"

    ui_box_row "${C_CYAN}Host/Kernel :${C_RESET} ${host_kernel}" "$w" "$C_GREEN"
    ui_box_row "${C_CYAN}Jiffies Delta:${C_RESET} total=${d_total}  idle=${d_idle}  (active=$(( d_total - d_idle )))" "$w" "$C_GREEN"
    ui_box_row "${C_CYAN}CPU Usage   :${C_RESET} ${cpu_bar} ${cpu_col}${cpu_pct}%${C_RESET}   ${C_CYAN}Load Avg:${C_RESET} ${load_avg}" "$w" "$C_GREEN"
    ui_box_bottom "$w" "$C_GREEN"
    printf '\n'

    # 3. RAM Parsing Test (/proc/meminfo + free -m cross-check)
    ui_box_top "$w" "$C_GREEN"
    ui_box_row "${C_BOLD}${C_WHITE}3. Physical Memory Telemetry (/proc/meminfo & free -m)${C_RESET}" "$w" "$C_GREEN"
    ui_box_divider "$w" "$C_GREEN"

    local mem_line="" mem_total_mb=0 mem_used_mb=0 mem_avail_mb=0 mem_pct="0.0"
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
    read -r mem_total_mb mem_used_mb mem_avail_mb mem_pct <<< "$mem_line"

    local free_check=""
    free_check="$(LC_ALL=C free -m | awk '/^Mem:/ { printf "Total=%sMB Used=%sMB Free=%sMB Avail=%sMB", $2, $3, $4, ($7 != "" ? $7 : $4) }')"

    local ram_bar="" ram_col=""
    ram_bar="$(ui_progress_bar "$mem_pct" 26 65 85)"
    ram_col="$(ui_color_for_pct "$mem_pct" 65 85)"

    ui_box_row "${C_CYAN}RAM (/proc) :${C_RESET} ${ram_bar} ${ram_col}${mem_pct}%${C_RESET} (${mem_used_mb}/${mem_total_mb} MB used, ${mem_avail_mb} MB avail)" "$w" "$C_GREEN"
    ui_box_row "${C_CYAN}free -m     :${C_RESET} ${free_check}" "$w" "$C_GREEN"
    ui_box_bottom "$w" "$C_GREEN"
    printf '\n'

    # 4. ps Process Table Output Test (Top 8 by CPU)
    ui_box_top "$w" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_WHITE}4. Sample Process Table (ps sorted by -%cpu, top 8)${C_RESET}" "$w" "$C_CYAN"
    ui_box_divider "$w" "$C_CYAN"

    local hdr=""
    printf -v hdr '%-7s %-7s %-12s %-5s %6s %6s %8s  %-22s' \
        "PID" "PPID" "USER" "STAT" "%CPU" "%MEM" "RSS(MB)" "COMMAND"
    ui_box_row "${C_BOLD}${C_CYAN}${hdr}${C_RESET}" "$w" "$C_CYAN"

    local ps_rows=""
    if ps_rows="$(LC_ALL=C ps -eo pid=,ppid=,user:12=,stat=,%cpu=,%mem=,rss=,comm= --sort=-%cpu 2>/dev/null | head -n 8)"; then
        local formatted_row=""
        while IFS= read -r formatted_row; do
            [[ -z "$formatted_row" ]] && continue
            ui_box_row "$formatted_row" "$w" "$C_CYAN"
        done <<< "$(LC_ALL=C awk '{
            rss_mb = $7 / 1024.0;
            cmd = $8;
            for (i = 9; i <= NF; i++) cmd = cmd " " $i;
            if (length(cmd) > 22) cmd = substr(cmd, 1, 19) "...";
            printf "%-7s %-7s %-12s %-5s %6s %6s %8.1f  %-22s\n", $1, $2, $3, $4, $5, $6, rss_mb, cmd;
        }' <<< "$ps_rows")"
    else
        ui_box_row "$(ui_badge CRIT FAIL) ps execution failed" "$w" "$C_CYAN"
        (( failures += 1 ))
    fi

    ui_box_bottom "$w" "$C_CYAN"
    printf '\n'

    if (( failures == 0 )); then
        ui_msg_success "Stage 1 verification passed! Ready to proceed to Stage 2."
    else
        ui_msg_error "Stage 1 verification found ${failures} issue(s)."
        exit 1
    fi
}

main "$@"
