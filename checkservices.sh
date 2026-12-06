#!/usr/bin/env bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$HOME/bin"
# Multi-script monitor: ensures scripts in SCRIPTS array are running,
# kills extras, and notifies if missing.

set -o pipefail
set -u

# --- Secure lock ---
source "$HOME/.local/lib/linux-automation/lock.sh" || { echo "checkservices: cannot load lock.sh" >&2; exit 2; }
require_lock "checkservices"

# --- Runtime state for process-ownership records ---
# Records live in a private per-user directory. lock_dir() (from lock.sh)
# applies the same ownership/permission checks used for lock files.
_state_base=$(lock_dir) || { echo "checkservices: no safe state directory" >&2; exit 2; }
STATE_DIR="$_state_base/checkservices-records"
# Directory creation is deferred to write_record so startup is side-effect-free.

LOG_FILE="$HOME/scriptlogs/checkservices.log"

log_msg() {
    mkdir -p -- "$(dirname "$LOG_FILE")" 2>/dev/null || true
    printf '%s %s\n' "$(date -Is)" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

# proc_starttime PID -> field 22 of /proc/PID/stat (clock ticks since boot).
# /proc/PID/stat field 2 (comm) is parenthesised and may contain spaces or
# ')', so strip through the LAST ')' before parsing. Field 22 overall is
# field 20 after that strip (state=1, ppid=2, ..., starttime=20).
proc_starttime() {
    local pid=$1 stat rest
    local -a fields
    [[ $pid =~ ^[0-9]+$ ]]       || return 1
    [[ -r /proc/$pid/stat ]]     || return 1
    IFS= read -r stat < /proc/$pid/stat || return 1
    rest=${stat##*)}
    read -r -a fields <<< "$rest"
    (( ${#fields[@]} >= 20 ))          || return 1
    [[ ${fields[19]} =~ ^[0-9]+$ ]]    || return 1
    printf '%s\n' "${fields[19]}"
}

# proc_comm PID -> /proc/PID/comm, truncated to the kernel's 15-char limit.
# For a bash script started as `bash /path/script.sh`, this is "bash",
# not the script name. comm is a weak sanity check, not an identity field.
proc_comm() {
    local pid=$1 comm
    [[ $pid =~ ^[0-9]+$ ]]           || return 1
    IFS= read -r comm < "/proc/$pid/comm" || return 1
    printf '%s\n' "${comm:0:15}"
}

# current_boot_id -> /proc/sys/kernel/random/boot_id (stable per boot).
current_boot_id() {
    local b
    IFS= read -r b < /proc/sys/kernel/random/boot_id || return 1
    printf '%s\n' "$b"
}

# write_record NAME PID PGID
# Atomically publish a six-field ownership record. tmp-then-rename so a
# concurrent reader never sees a partial file. mkdir here (not at startup)
# keeps this edit behaviour-neutral until the first spawn actually happens.
write_record() {
    local name=$1 pid=$2 pgid=$3
    local tmp starttime comm bid
    tmp="$STATE_DIR/${name}.record.tmp.$$"

    starttime=$(proc_starttime "$pid") || { log_msg "write_record: no starttime for pid $pid"; return 1; }
    comm=$(proc_comm "$pid")           || { log_msg "write_record: no comm for pid $pid";      return 1; }
    bid=$(current_boot_id)             || { log_msg "write_record: no boot_id";               return 1; }

    mkdir -p -- "$STATE_DIR" 2>/dev/null \
        && chmod 700 -- "$STATE_DIR" 2>/dev/null \
        || { log_msg "write_record: cannot create/enforce mode on $STATE_DIR"; return 1; }

    {
        printf 'script=%s\npid=%s\npgid=%s\nstarttime=%s\nboot_id=%s\ncomm=%s\n' \
            "$name" "$pid" "$pgid" "$starttime" "$bid" "$comm"
    } > "$tmp" \
        || { rm -f -- "$tmp"; log_msg "write_record: cannot write $tmp"; return 1; }

    chmod 600 -- "$tmp" \
        || { rm -f -- "$tmp"; log_msg "write_record: cannot chmod $tmp"; return 1; }

    mv -f -- "$tmp" "$STATE_DIR/${name}.record" \
        || { rm -f -- "$tmp"; log_msg "write_record: cannot rename $tmp"; return 1; }
}

# validate_record NAME
# Print "pid pgid" if the record still describes a live, owned group leader;
# return 1 if any identity component disagrees, or the leader is gone.
#
# Known limitation: a zombie leader has a readable /proc/PID/stat, so this
# accepts zombies. Tree-killing a zombie group is a no-op, so accepting is
# correct for the kill path — but callers must not assume success implies
# the workload is running.
validate_record() {
    local name=$1 file pid="" pgid="" starttime="" bid="" comm="" k v cur_pgid
    file="$STATE_DIR/${name}.record"
    [[ -r $file ]] || return 1
    while IFS='=' read -r k v; do
        case $k in
            pid)       pid=$v ;;
            pgid)      pgid=$v ;;
            starttime) starttime=$v ;;
            boot_id)   bid=$v ;;
            comm)      comm=$v ;;
        esac
    done < "$file"
    [[ -n $pid && -n $pgid && -n $starttime && -n $bid && -n $comm ]] || return 1
    [[ $pgid == "$pid" ]]                                     || return 1
    [[ "$(current_boot_id)" == "$bid" ]]                      || return 1
    [[ -d /proc/$pid ]]                                       || return 1
    [[ "$(proc_starttime "$pid")" == "$starttime" ]]          || return 1
    [[ "$(proc_comm "$pid")" == "$comm" ]]                    || return 1
    cur_pgid=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
    [[ $cur_pgid == "$pgid" ]]                                || return 1
    printf '%s %s\n' "$pid" "$pgid"
}

# Delete records whose pid is gone or whose boot_id differs from this boot.
sweep_stale_records() {
    local rec pid bid cur_bid
    [[ -d $STATE_DIR ]] || return 0
    cur_bid=$(current_boot_id) || return 1
    for rec in "$STATE_DIR"/*.record; do
        [[ -f $rec ]] || continue
        pid=$(awk -F= '/^pid=/     {print $2; exit}' "$rec")
        bid=$(awk -F= '/^boot_id=/ {print $2; exit}' "$rec")
        if [[ -z $pid ]] || [[ ! -d /proc/$pid ]] || [[ $bid != "$cur_bid" ]]; then
            rm -f -- "$rec"
            log_msg "swept stale record: $(basename "$rec" .record)"
        fi
    done
}

# is_ancestor_of_self PID — true if PID is an ancestor of this process.
is_ancestor_of_self() {
    local check=$1 pid=$$
    while [[ -n $pid && $pid -gt 1 ]]; do
        [[ $pid == "$check" ]] && return 0
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    done
    return 1
}

# is_ancestor_in_group PGID — true if any ancestor of this process is in PGID.
# Prevents group-killing a supervisor whose group contains this process.
is_ancestor_in_group() {
    local group=$1 pid=$$ g
    while [[ -n $pid && $pid -gt 1 ]]; do
        g=$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')
        [[ $g == "$group" ]] && return 0
        pid=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    done
    return 1
}

# Base scripts that do NOT require internet (always run)
readonly -a SCRIPTS=(
    "autosync"
    "autobrightness"
    "backlisten"
    "batteryAlertBashScript"
    "btrfs_balance_quarterly"
    "btrfs_scrub_monthly"
    "fortune4you"
    "keyLocked"
    "laptopLid_close"
    "login_monitor"
    "low_disk_space"
    "lowMemAlert"
    "power_usage"
    "run-screensaver"
    "security_check"
)

# Scripts that require an internet connection
readonly -a INTERNET_REQUIRED=(
    "weather_alarm"
    "job_rotate"
)

COOLDOWN=30   # seconds between checks
MIN_INSTANCES=1

# --- Function to check Internet connectivity ---
# ============================================================
# INTERNET CHECK (OPTIMIZED)
# ============================================================
# Caches the result for INTERNET_CACHE_TTL seconds to avoid
# hammering the network every loop iteration.
# ============================================================
INTERNET_CACHE_TTL=30          # Seconds to trust a positive result
INTERNET_CHECK_TIMEOUT=4       # Per-endpoint timeout (was 10)
INTERNET_DNS_TIMEOUT=2         # DNS resolution timeout

_internet_last_check=0
_internet_last_result=1        # 1 = offline, 0 = online (start pessimistic)

check_internet() {
    local now
    now=$(date +%s)

    # --- Cache: if we checked recently and were online, trust it ---
    if [ "$_internet_last_result" -eq 0 ]; then
        local age=$((now - _internet_last_check))
        if [ "$age" -lt "$INTERNET_CACHE_TTL" ]; then
            return 0
        fi
    fi

    # --- Fast DNS check first (cheap, catches most failures) ---
    if ! timeout "$INTERNET_DNS_TIMEOUT" getent hosts one.one.one.one >/dev/null 2>&1; then
        # DNS failed — but try a hardcoded IP to distinguish DNS vs. no route
        if ! timeout "$INTERNET_DNS_TIMEOUT" curl -fsI \
                --connect-timeout 2 --max-time 3 \
                "https://1.1.1.1" >/dev/null 2>&1; then
            _internet_last_check=$now
            _internet_last_result=1
            return 1
        fi
    fi

    # --- Parallel endpoint checks ---
    local endpoints=(
        "https://1.1.1.1"                    # Cloudflare DNS (IP, no DNS needed)
        "https://www.google.com/generate_204" # Google 204 (tiny response)
        "https://www.cloudflare.com/cdn-cgi/trace"
    )

    local pids=()
    local tmpdir
    tmpdir=$(mktemp -d) || { _internet_last_check=$now; _internet_last_result=1; return 1; }

    local i=0
    for endpoint in "${endpoints[@]}"; do
        (
            exec {LOCK_FD}>&-
            if curl -fsI \
                --connect-timeout 2 \
                --max-time "$INTERNET_CHECK_TIMEOUT" \
                --no-keepalive \
                -H "User-Agent: Mozilla/5.0" \
                "$endpoint" >/dev/null 2>&1; then
                echo "ok" > "$tmpdir/result_$i"
            fi
        ) &
        pids+=($!)
        i=$((i + 1))
    done

    # Wait for any to succeed
    local success=1
    for _ in $(seq 1 $(( INTERNET_CHECK_TIMEOUT * 2 ))); do
        for f in "$tmpdir"/result_*; do
            if [ -f "$f" ] && [ "$(cat "$f")" = "ok" ]; then
                success=0
                break 2
            fi
        done
        sleep 0.5
    done

    # Clean up — guard empties and the tmpdir.
    if (( ${#pids[@]} )); then
        kill "${pids[@]}" 2>/dev/null || true
        wait "${pids[@]}" 2>/dev/null || true
    fi
    [[ -n $tmpdir && -d $tmpdir ]] && rm -rf -- "$tmpdir"

    _internet_last_check=$now
    _internet_last_result=$success
    return $success
}

find_script_pids() {
    local script_path=$1
    local raw_pid ppid
    local -a raw_pids filtered=()
    local -A matched=()

    mapfile -t raw_pids < <(pgrep -f "bash $script_path" 2>/dev/null || true)
    for raw_pid in "${raw_pids[@]}"; do
        [[ $raw_pid =~ ^[0-9]+$ ]] || continue
        [[ $raw_pid == "$$" || $raw_pid == "${BASHPID:-}" ]] && continue
        matched[$raw_pid]=1
    done

    # A forked subshell (background job, pipeline stage) keeps its parent's command
    # line, so pgrep -f matches it too. An instance is a match whose parent is not
    # itself a match; otherwise every script with a subshell looks like two copies.
    for raw_pid in "${!matched[@]}"; do
        ppid=$(ps -o ppid= -p "$raw_pid" 2>/dev/null | tr -d ' ')
        [[ -n $ppid && -n ${matched[$ppid]:-} ]] && continue
        filtered+=("$raw_pid")
    done

    if (( ${#filtered[@]} )); then
        printf '%s\n' "${filtered[@]}"
    fi
}

# Terminates running instances of offline-only scripts.
# Sends SIGTERM, escalating to SIGKILL only if the target survives the grace window.
kill_internet_scripts() {
    local script script_path pid i rec rec_pid rec_pgid target
    local -a pids

    for script in "${INTERNET_REQUIRED[@]}"; do
        script_path="$HOME/Documents/bin/${script}.sh"
        mapfile -t pids < <(find_script_pids "$script_path")
        (( ${#pids[@]} )) || continue

        for pid in "${pids[@]}"; do
            target="$pid"
            if rec=$(validate_record "$script"); then
                read -r rec_pid rec_pgid <<< "$rec"
                [[ $rec_pid == "$pid" ]] && target="-$rec_pgid"
            fi

            if is_ancestor_of_self "$pid" \
               || { [[ $target == -* ]] && is_ancestor_in_group "${target#-}"; }; then
                log_msg "refusing to signal $pid ($script target=$target): ancestor"
                continue
            fi

            log_msg "stopping ${script}.sh (target=$target): no internet connection"
            kill -TERM -- "$target" 2>/dev/null || continue
            for i in {1..8}; do
                kill -0 "$pid" 2>/dev/null || break
                sleep 0.25
            done
            if kill -0 "$pid" 2>/dev/null; then
                log_msg "escalating to SIGKILL for $pid (${script}.sh target=$target)"
                kill -KILL -- "$target" 2>/dev/null || true
            fi

            notify-send -t 5000 -u critical --app-name "💀 CheckServices" \
                "${script}.sh termination requested: No internet connection." \
                {LOCK_FD}>&- &
        done
    done
}

# --- Initial cleanup ---
sweep_stale_records || true

# --- Main loop ---
while true; do
    sweep_stale_records || true

    # 1. Build active script list based on connectivity
    ACTIVE_SCRIPTS=("${SCRIPTS[@]}")

    if check_internet; then
        ACTIVE_SCRIPTS+=("${INTERNET_REQUIRED[@]}")
    else
        kill_internet_scripts
    fi

    # 2. Process Management Loop
    for SCRIPT_BASENAME in "${ACTIVE_SCRIPTS[@]}"; do
        [[ -n "$SCRIPT_BASENAME" ]] || continue

        SCRIPT_NAME="${SCRIPT_BASENAME}.sh"
        SCRIPT_PATH="$HOME/Documents/bin/$SCRIPT_NAME"

        # Check for existence and executability
        if [ ! -x "$SCRIPT_PATH" ]; then
            log_msg "$SCRIPT_NAME missing or not executable at $SCRIPT_PATH"
            notify-send --app-name "CheckServices" "$SCRIPT_NAME not found or not executable!" \
                {LOCK_FD}>&- &
            continue
        fi

        # Process control – match by script path and exclude self / child subshells
        mapfile -t PROCS < <(find_script_pids "$SCRIPT_PATH")
        NUM_RUNNING=${#PROCS[@]}

        if [ "$NUM_RUNNING" -gt "$MIN_INSTANCES" ]; then
            # Keep newest instance(s), kill oldest to ensure freshness.
            kill_count=$((NUM_RUNNING - MIN_INSTANCES))
            PIDS_TO_KILL=$(ps -o pid= --sort=start_time -p "${PROCS[@]}" | head -n "$kill_count")
            mapfile -t kill_pids <<< "$PIDS_TO_KILL"

            for pid in "${kill_pids[@]}"; do
                [[ -n "$pid" ]] || continue
                target="$pid"
                if rec=$(validate_record "$SCRIPT_BASENAME"); then
                    read -r rec_pid rec_pgid <<< "$rec"
                    [[ $rec_pid == "$pid" ]] && target="-$rec_pgid"
                fi

                if is_ancestor_of_self "$pid" \
                   || { [[ $target == -* ]] && is_ancestor_in_group "${target#-}"; }; then
                    log_msg "refusing to kill $pid ($SCRIPT_NAME target=$target): ancestor"
                    continue
                fi

                log_msg "killing extra $SCRIPT_NAME: PID $pid (target=$target)"
                kill -TERM -- "$target" 2>/dev/null || continue
                notify-send -t 5000 --app-name "💀 CheckServices" \
                    "Extra $SCRIPT_NAME killed: PID $pid" \
                    {LOCK_FD}>&- &
            done
        elif [ "$NUM_RUNNING" -lt "$MIN_INSTANCES" ]; then
            # Respawn under spawn_bg: child becomes a process-group leader
            # (pgid == pid) and inherits no fds above 2. pgid == pid is what
            # validate_record enforces, so both args below are $SPAWN_PID.
            spawn_bg bash "$SCRIPT_PATH" >/dev/null 2>&1
            if [[ -n ${SPAWN_PID:-} && ${SPAWN_PID} =~ ^[0-9]+$ ]] && kill -0 "$SPAWN_PID" 2>/dev/null; then
                write_record "$SCRIPT_BASENAME" "$SPAWN_PID" "$SPAWN_PID" \
                    || log_msg "record write failed for $SCRIPT_BASENAME (pid $SPAWN_PID)"
                log_msg "started $SCRIPT_NAME with PID $SPAWN_PID"
                notify-send -t 5000 --app-name "✅ CheckServices" "$SCRIPT_NAME started." \
                    {LOCK_FD}>&- &
            else
                log_msg "spawn_bg did not start $SCRIPT_NAME"
            fi
            lock_sleep 2
        fi
    done

    lock_sleep "$COOLDOWN"
done
