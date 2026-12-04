# Process Monitoring and Management Dashboard (Linux Terminal Edition)

**Course:** Operating Systems (MAKAUT 5th Sem — PCC-CS502 / PCC-CS592)  
**Group:** Group 4 (3D+IT) — Supratim Maiti, Bapinmoy Ghosh, Rochit Mukherjee, Animesh Mondal, Ritika Samanta  
**Target Environment:** GNU Bash 4.0+ on Linux (Ubuntu, Debian, Fedora, Arch, WSL2 Ubuntu) — **Zero third-party packages, 100% offline**

---

## 1. Problem Statement

A laboratory computer becomes slow because several applications consume excessive resources or stop responding. This project implements a sleek, dark-themed Terminal UI (TUI) task manager strictly in **GNU Bash** that reads live Linux kernel telemetry from `/proc` and standard POSIX/GNU tools, flags resource hogs and abnormal process states, inspects live Process Control Block (PCB) metadata, and allows an authenticated administrator (`labadmin`) to safely terminate processes with protected-PID guardrails and full audit logging.

---

## 2. Folder Structure

```text
proc-monitor-shell/
├── dashboard.sh          # Main TUI entry point, live refresh loop, menu & signal traps
├── stress_hog.sh         # Controlled CPU + RAM hog & --freeze (SIGSTOP) demo utility
├── telemetry_check.sh    # Stage 1 standalone procfs/RAM/ps environment verifier
├── config.conf           # Persisted thresholds & refresh interval (auto-created)
├── audit.log             # Pipe-structured termination audit trail (auto-created)
├── alerts.log            # Deduplicated anomaly & resource-hog alert log (auto-created)
├── README.md             # Setup, CRLF fix, offline guide, demo script & syllabus map
└── lib/
    ├── ui.sh             # Dark ANSI theme, UTF-8/ASCII boxes, progress bars, tput control
    ├── telemetry.sh      # /proc/stat CPU delta, RAM, ps table, alerts, /proc/<pid> PCB
    ├── auth.sh           # Guest (Read-Only) vs labadmin SHA-256 authentication & RBAC
    └── process_ctrl.sh   # Protected guardrails, SIGTERM/SIGKILL, audit viewer & CSV export
```

---

## 3. Setup & Quick Launch (Linux / WSL2)

```bash
cd proc-monitor-shell
chmod +x dashboard.sh stress_hog.sh telemetry_check.sh lib/*.sh
./telemetry_check.sh   # Optional environment check
./dashboard.sh
```

### Custom Admin Password (Optional)
Default demo credentials: Username `labadmin`, fallback password `labadmin123`.  
To override the admin password at launch without modifying code:
```bash
ADMIN_PASSWORD="YourLabPassword" ./dashboard.sh
```

### Root-Owned Process Termination (Optional)
Non-root users can inspect user processes, spawn/kill their own test hogs, and read public `/proc` metrics. To inspect restricted `/proc/<pid>/exe`/`fd` entries or terminate another user's/root process (avoiding `EPERM`):
```bash
sudo ./dashboard.sh
```

---

## 4. Fixing Windows CRLF Line Endings

If files were edited or downloaded on Windows and copied to Linux, `\r\n` endings cause `bash: ... /usr/bin/env: ‘bash\r’: No such file or directory`. Fix all scripts in one command before running:

```bash
sed -i 's/\r$//' dashboard.sh stress_hog.sh telemetry_check.sh config.conf lib/*.sh
```

---

## 5. Offline College Lab Pendrive Portability Guide

College lab PCs often lack internet access or package installation privileges (`sudo apt install` disabled). This project uses **zero third-party tools** (only `bash`, `ps`, `awk`, `grep`, `sed`, `free`, `uptime`, `kill`, `sha256sum`, `tput`, `date`, `head`, `tail`, `wc`, `mktemp`, `readlink`, and `/proc`).

1. **Copy to USB Pendrive:** Copy the entire `proc-monitor-shell/` folder onto your USB drive.
2. **Plug into Lab Linux PC & Copy Locally:** FAT32/exFAT pendrives mount with `noexec` on many Linux systems, so copy the folder to the lab PC's home directory:
   ```bash
   cp -r /media/$USER/*/proc-monitor-shell ~/proc-monitor-shell
   cd ~/proc-monitor-shell
   ```
3. **Normalize Permissions & Line Endings:**
   ```bash
   sed -i 's/\r$//' dashboard.sh stress_hog.sh telemetry_check.sh config.conf lib/*.sh
   chmod +x dashboard.sh stress_hog.sh telemetry_check.sh lib/*.sh
   ```
4. **Verify & Run Offline:**
   ```bash
   ./telemetry_check.sh
   ./dashboard.sh
   ```

---

## 6. Live Viva / Presentation Demo Script

1. **Guest Mode & RBAC Proof:** Launch `./dashboard.sh`. Note `[GUEST: READ-ONLY]` badge. Try Option `5` (Terminate Process) or `6` (Spawn Test Hog) -> blocked cleanly.
2. **Admin Login:** Select `A` (`Admin Login`), enter `labadmin` + password (masked with `read -rsp`, verified via `sha256sum`) -> badge turns `[ADMIN: labadmin]`.
3. **Spawn CPU + RAM Hog (`fork`/`exec`):** Select `6` -> `1) CPU + RAM Hog`. Point out `Child PID` and `Parent PPID == Dashboard PID`.
4. **Live Monitor & Hotkeys:** Select `1` (Live Telemetry). Show `[TEST HOG]` near the top; press `m` (sort Mem), `p` (sort PID), `c` (sort CPU), `f` (filter `HIGH CPU/RAM`), `Space` (Pause/Resume), `5`/`2` (Refresh rate), and `q` (Menu).
5. **Live PCB Inspector:** Select `4`, enter the Test Hog PID -> inspect kernel `State`, `PPid`, `Threads`, `VmSize`, `VmRSS`, `voluntary_ctxt_switches`, `Priority/Nice`, `/proc/<pid>/fd`, and `/proc/<pid>/exe`. Also inspect PID `1` to show `<restricted>` privilege safety.
6. **Graceful Termination (`SIGTERM 15`):** Select `5`, enter Test Hog PID -> choose `1) SIGTERM (15)`. Verify clean exit and `SUCCESS` entry in Option `7` (Audit Log).
7. **Unresponsive Frozen Process (`SIGSTOP` -> `SIGKILL 9`):** Select `6` -> `2) Frozen Hog`. In Option `1` or `2` (Alerts), observe state `T` (`UNRESPONSIVE`). Try Option `5` with `SIGKILL (9)` to terminate immediately.
8. **Protected Guardrail Test:** Select `5` and enter PID `1` (or `$$` or `sshd`) -> refused cleanly (`BLOCKED` logged in `audit.log`).
9. **CSV Export:** Select `8` -> export `processes_YYYYMMDD_HHMMSS.csv` and `audit_YYYYMMDD_HHMMSS.csv`.

---

## 7. Acceptance Test Checklist

| # | Test Case | Expected Behavior | Status |
|---|-----------|-------------------|--------|
| 1 | Clean offline launch (`./dashboard.sh`) | Starts on Linux/WSL with zero external packages | [ ] |
| 2 | Flicker-free live monitor & hotkeys | Updates smoothly; `c`/`m`/`p`/`f`/`2`/`5`/`Space`/`q` work immediately | [ ] |
| 3 | PCB Inspector (`/proc/<pid>`) | Displays real kernel metadata; shows `<restricted>` safely on root PIDs | [ ] |
| 4 | Guest (Read-Only) RBAC enforcement | Blocks kill, hog spawn, threshold edits, and audit viewer/export | [ ] |
| 5 | `labadmin` SHA-256 authentication | Valid login unlocks Admin; wrong password fails with masked input | [ ] |
| 6 | Test Hog spawn & `SIGTERM`/`SIGKILL` | Shows `PPID == $$`, `[TEST HOG]`, logs `SUCCESS` in `audit.log` | [ ] |
| 7 | Protected PID guardrail | Blocks `1`, `$$`, `$PPID`, `systemd`, `sshd`, etc.; logs `BLOCKED` | [ ] |
| 8 | Non-existent PID handling (`999999`) | Prints clean error without crashing | [ ] |
| 9 | CSV snapshot & audit export | Writes valid RFC-4180 `.csv` files in project directory | [ ] |

---

## 8. MAKAUT PCC-CS502 / PCC-CS592 Syllabus Mapping

| OS Syllabus Unit / Lab Topic | Implementation in Project |
|---|---|
| **Linux Shell Programming & Utilities** | Modular Bash 4.0+ architecture (`dashboard.sh`, `lib/*.sh`), `awk`, `ps`, `grep -Fi`, `trap`, `tput` |
| **Process Concept & PCB (Process Control Block)** | Live `/proc/<pid>/status`, `stat`, `cmdline`, `exe`, `fd` parser in `telemetry_inspect_pcb()` |
| **Process States & Scheduling** | Real-time detection of `R`, `S`, `D` (Uninterruptible), `Z` (Zombie), `T` (Stopped); Priority, Nice & Context Switches |
| **Process Creation (`fork()` / `exec()` / `wait()`)** | `dashboard.sh` spawns `stress_hog.sh` child (`PPID == $$`) and reaps exited children via `wait` |
| **Inter-Process Signals (`kill`)** | `SIGTERM (15)` graceful trap vs uncatchable `SIGKILL (9)` and `SIGSTOP` freeze simulation |
| **Memory Management** | Physical RAM telemetry from `/proc/meminfo` + per-process `VmSize` (virtual) vs `VmRSS` (resident frames) |
| **Security, Privileges & I/O** | SHA-256 RBAC (`labadmin`), `EPERM` handling, `<restricted>` `/proc` access, open FD table count |
