#!/usr/bin/env bash
# ==============================================================================
# lib/auth.sh — Role-Based Access Control (Guest Read-Only vs labadmin SHA-256)
# Course: Operating Systems (MAKAUT PCC-CS502 / PCC-CS592) - Group 4
#
# Implements least-privilege access control: sessions begin as GUEST (read-only)
# and escalate to ADMIN (labadmin) only after verifying the SHA-256 digest of
# the masked password input via sha256sum.
# ==============================================================================

# Prevent duplicate sourcing
[[ -n "${_PROC_MON_AUTH_LOADED:-}" ]] && return 0
readonly _PROC_MON_AUTH_LOADED=1

# Ensure UI helpers are loaded
if [[ -z "${_PROC_MON_UI_LOADED:-}" ]]; then
    _AUTH_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    # shellcheck source=lib/ui.sh
    source "${_AUTH_DIR}/ui.sh"
fi

# ------------------------------------------------------------------------------
# Session & Credential State
# ------------------------------------------------------------------------------
readonly ADMIN_USERNAME="labadmin"
readonly _DEFAULT_ADMIN_PASS="labadmin123"

IS_AUTHORIZED="false"
AUTH_USER="guest"
AUTH_ROLE="GUEST"
AUTH_USING_DEFAULT=1
_ADMIN_PASS_HASH=""

# Compute lowercase hex SHA-256 digest of input without appending a newline
_auth_sha256() {
    printf '%s' "$1" | sha256sum | LC_ALL=C awk '{print $1}'
}

# Initialize authentication state from ADMIN_PASSWORD env var or lab default
auth_init() {
    IS_AUTHORIZED="false"
    AUTH_USER="guest"
    AUTH_ROLE="GUEST"

    if [[ -n "${ADMIN_PASSWORD:-}" ]]; then
        _ADMIN_PASS_HASH="$(_auth_sha256 "$ADMIN_PASSWORD")"
        AUTH_USING_DEFAULT=0
    else
        _ADMIN_PASS_HASH="$(_auth_sha256 "$_DEFAULT_ADMIN_PASS")"
        AUTH_USING_DEFAULT=1
    fi
}

# Return 0 if authenticated as labadmin, 1 if Guest
auth_is_admin() {
    [[ "$IS_AUTHORIZED" == "true" ]]
}

# Return formatted access badge for headers and status bars
auth_status_badge() {
    if auth_is_admin; then
        ui_badge ADMIN "ADMIN: ${AUTH_USER}"
    else
        ui_badge GUEST "GUEST: READ-ONLY"
    fi
}

# Subtle startup notice when running with the fallback lab password
auth_startup_notice() {
    if (( AUTH_USING_DEFAULT == 1 )); then
        printf '%s[Note] Default admin credentials active (user: %s). Set ADMIN_PASSWORD env var to override.%s\n' \
            "$C_GRAY" "$ADMIN_USERNAME" "$C_RESET"
    fi
}

# RBAC enforcement helper for privileged operations
auth_require_admin() {
    local action_name="${1:-this operation}"
    if auth_is_admin; then
        return 0
    fi

    ui_msg_warn "Access Denied: '${action_name}' requires ADMIN (${ADMIN_USERNAME}) privileges."
    ui_msg_info "Current mode is GUEST (Read-Only). Select 'Admin Login' from the main menu."
    return 1
}

# Prompt for username and masked password (no echo), verifying via SHA-256 hash
auth_login() {
    local width="${1:-$(ui_panel_width)}"

    if auth_is_admin; then
        ui_msg_info "Already authenticated as ADMIN (${AUTH_USER})."
        return 0
    fi

    ui_box_top "$width" "$C_CYAN"
    ui_box_row "${C_BOLD}${C_CYAN}ADMINISTRATOR AUTHENTICATION (RBAC ESCALATION)${C_RESET}" "$width" "$C_CYAN"
    ui_box_row "${C_GRAY}Authorized admin account: ${ADMIN_USERNAME} | Password input is masked (SHA-256 verified)${C_RESET}" "$width" "$C_CYAN"
    ui_box_bottom "$width" "$C_CYAN"
    printf '\n'

    local input_user="" input_pass=""
    printf '%sUsername [%s]: %s' "$C_CYAN" "$ADMIN_USERNAME" "$C_RESET"
    IFS= read -r input_user || return 1
    [[ -z "$input_user" ]] && input_user="$ADMIN_USERNAME"

    # -s suppresses terminal echo so typed characters are never exposed on screen
    printf '%sPassword: %s' "$C_CYAN" "$C_RESET"
    IFS= read -rsp "" input_pass || { printf '\n'; return 1; }
    printf '\n'

    local input_hash=""
    input_hash="$(_auth_sha256 "$input_pass")"
    # Clear plaintext password variable immediately after hashing
    input_pass=""

    if [[ "$input_user" == "$ADMIN_USERNAME" && "$input_hash" == "$_ADMIN_PASS_HASH" ]]; then
        IS_AUTHORIZED="true"
        AUTH_USER="$ADMIN_USERNAME"
        AUTH_ROLE="ADMIN"
        ui_msg_success "Authentication successful. Privilege escalated to ADMIN (${AUTH_USER})."
        return 0
    fi

    ui_msg_error "Authentication failed: invalid username or password. Remaining in GUEST (Read-Only) mode."
    return 1
}

# Drop privileges back to Guest (Read-Only)
auth_logout() {
    if ! auth_is_admin; then
        ui_msg_info "Session is already in GUEST (Read-Only) mode."
        return 0
    fi

    IS_AUTHORIZED="false"
    AUTH_USER="guest"
    AUTH_ROLE="GUEST"
    ui_msg_success "Logged out. Session returned to GUEST (Read-Only) mode."
}
