#!/usr/bin/env bash
# ==============================================================================
# stress_hog.sh — Controlled CPU + RAM Demo Process Hog & Freeze Simulator
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Usage:
#   ./stress_hog.sh                     # Controlled ~70% 1-core CPU + ~24MB RAM
#   ./stress_hog.sh --freeze            # Enter kernel Stopped (T) state via SIGSTOP
#   ./stress_hog.sh --status-file PATH  # Write PID/PPID/status metadata to PATH
#
# Demonstrates:
#   - Process creation (fork/exec) with PPID = parent shell/dashboard PID
#   - Signal handling: traps SIGTERM (15) & SIGINT (2) for graceful cleanup
#   - Unresponsive process simulation: SIGSTOP puts process in kernel 'T' state
#     where SIGTERM is queued until resumed or killed with uncatchable SIGKILL (9)
# ==============================================================================

set -u

MODE="cpu"
STATUS_FILE=""
OWN_STATUS_FILE=0
RUNNING=1
SLEEP_PID=""

while (( $# > 0 )); do
    case "$1" in
        --freeze)
            MODE="freeze"
            shift
            ;;
        --status-file)
            if (( $# < 2 )); then
                printf 'ERROR: --status-file requires a path argument.\n' >&2
                exit 1
            fi
            STATUS_FILE="$2"
            shift 2
            ;;
        -h|--help)
            printf 'Usage: %s [--freeze] [--status-file PATH]\n' "$0"
            exit 0
            ;;
        *)
            printf 'Unknown option: %s\n' "$1" >&2
            exit 1
            ;;
    esac
done

if [[ -z "$STATUS_FILE" ]]; then
    STATUS_FILE="$(mktemp /tmp/stress_hog_XXXXXX.status 2>/dev/null || printf '/tmp/stress_hog_%s.status' "$$")"
    OWN_STATUS_FILE=1
fi

write_status() {
    local state_label="$1"
    local ts=""
    ts="$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf 'now')"
    {
        printf 'PID=%s\n' "$$"
        printf 'PPID=%s\n' "$PPID"
        printf 'MODE=%s\n' "$MODE"
        printf 'STATUS=%s\n' "$state_label"
        printf 'UPDATED=%s\n' "$ts"
    } > "$STATUS_FILE" 2>/dev/null || true
}

# Signal handler for graceful termination (SIGTERM 15 / SIGINT 2)
handle_graceful_exit() {
    local sig_name="${1:-SIGTERM}"
    RUNNING=0
    if [[ -n "$SLEEP_PID" ]]; then
        kill "$SLEEP_PID" 2>/dev/null || true
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    fi
    HOG_MEM_BUF=""
    write_status "GRACEFUL_EXIT_${sig_name}"
    if [[ -t 1 ]]; then
        printf '\n[stress_hog PID=%s PPID=%s] Caught %s — resources released, exiting cleanly.\n' \
            "$$" "$PPID" "$sig_name"
    fi
    if (( OWN_STATUS_FILE == 1 )); then
        rm -f "$STATUS_FILE" 2>/dev/null || true
    fi
    exit 0
}

trap 'handle_graceful_exit SIGTERM' TERM
trap 'handle_graceful_exit SIGINT' INT

# Allocate a lightweight ~16 MB resident memory buffer safely via string doubling
# (1024 bytes * 2^14 = 16 MB; fast O(log N) growth and safe on 1-2 GB VMs/WSL)
allocate_light_ram() {
    local block=""
    printf -v block '%*s' 1024 ''
    block="${block// /X}"
    local i=0
    for (( i = 0; i < 14; i++ )); do
        block+="$block"
    done
    HOG_MEM_BUF="$block"
}

HOG_MEM_BUF=""
write_status "INITIALIZING"
allocate_light_ram
write_status "RUNNING"

if [[ -t 1 ]]; then
    printf '[stress_hog] Started PID=%s PPID=%s Mode=%s StatusFile=%s\n' \
        "$$" "$PPID" "$MODE" "$STATUS_FILE"
fi

if [[ "$MODE" == "freeze" ]]; then
    write_status "FROZEN_SIGSTOP"
    if [[ -t 1 ]]; then
        printf '[stress_hog] Sending SIGSTOP to self (PID=%s). Process is now frozen (STAT=T); requires SIGKILL (-9).\n' "$$"
    fi
    # Kernel suspends execution immediately (STAT=T). SIGTERM cannot run until SIGCONT/SIGKILL.
    kill -STOP "$$"
    # If resumed later via SIGCONT, enter clean idle loop until terminated
    write_status "RESUMED_AFTER_SIGCONT"
    while (( RUNNING == 1 )); do
        sleep 1 &
        SLEEP_PID="$!"
        wait "$SLEEP_PID" 2>/dev/null || true
        SLEEP_PID=""
    done
    exit 0
fi

# Controlled ~65-75% single-core CPU duty cycle using Bash built-in $SECONDS:
# Run tight arithmetic loop until $SECONDS advances (~1s), then sleep 0.35s so
# the host/lab PC stays responsive while %CPU clearly spikes above 40%.
x=1234567
while (( RUNNING == 1 )); do
    SECONDS=0
    while (( RUNNING == 1 && SECONDS < 1 )); do
        x=$(( (x * 1664525 + 1013904223) & 0x7fffffff ))
    done
    (( RUNNING == 1 )) || break
    sleep 0.35 2>/dev/null &
    SLEEP_PID="$!"
    wait "$SLEEP_PID" 2>/dev/null || true
    SLEEP_PID=""
done
