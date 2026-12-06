#!/usr/bin/env bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$HOME/bin"
# ============================================================================
# Security & System Audit Monitor
# ============================================================================

source "$HOME/.local/lib/linux-automation/lock.sh"
require_lock "security_check"

cleanup() {
    :
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT

LOG_DIR="$HOME/scriptlogs"
LOG_FILE="$LOG_DIR/security_check.log"
MAX_LOG_SIZE=$((50 * 1024 * 1024))   # 50 MB
MAX_OLD_LOGS=5
INTERVAL=3600                        # 1 hour

mkdir -p "$LOG_DIR"

rotate_log() {
    if [[ -f "$LOG_FILE" ]] && [[ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt "$MAX_LOG_SIZE" ]]; then
        local ts
        ts=$(date '+%Y%m%d_%H%M%S')
        mv "$LOG_FILE" "${LOG_FILE}.${ts}.old" 2>/dev/null || return
        touch "$LOG_FILE"
        find "$LOG_DIR" -maxdepth 1 -name "$(basename "$LOG_FILE").*.old" \
            -type f -printf "%T@ %p\n" 2>/dev/null | sort -nr | \
            awk "NR>$MAX_OLD_LOGS {print \$2}" | xargs -r rm -f --
    fi
}

log_msg() {
    echo "[$(date '+%F %T')] $1" >> "$LOG_FILE"
}

run_security_checks() {
    rotate_log
    log_msg "=== Starting security check pass ==="

    # Failed SSH / auth attempts in last interval
    local failed_auth
    failed_auth=$(journalctl --since "-${INTERVAL}s" 2>/dev/null | grep -iE "failed password|authentication failure|invalid user" | wc -l)
    log_msg "Auth failure entries (last ${INTERVAL}s): ${failed_auth}"

    # Listening network sockets summary
    if command -v ss &>/dev/null; then
        local listeners
        listeners=$(ss -tulnp 2>/dev/null | tail -n +2 | wc -l)
        log_msg "Active listening sockets: ${listeners}"
    fi

    # SUID / SGID binaries check (quick scan under /usr/bin and /usr/local/bin)
    local suid_count
    suid_count=$(find /usr/bin /usr/local/bin -maxdepth 2 \( -perm -4000 -o -perm -2000 \) 2>/dev/null | wc -l)
    log_msg "SUID/SGID binaries in bin dirs: ${suid_count}"

    if [[ "$failed_auth" -ge 10 ]] && command -v notify-send &>/dev/null; then
        notify-send -u normal --app-name "Security Check" \
            "Detected ${failed_auth} auth failure log entries in the last hour." 2>/dev/null {LOCK_FD}>&- &
    fi

    log_msg "=== Completed security check pass ==="
}

while true; do
    run_security_checks
    sleep "$INTERVAL" {LOCK_FD}>&-
done
