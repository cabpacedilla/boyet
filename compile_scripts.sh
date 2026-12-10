#!/usr/bin/env bash

SCRIPT_DIR="$HOME/Documents/bin"
OUTPUT="$HOME/Documents/compiled_scripts.txt"

SCRIPTS=(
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
    "random-wallpaper4"
    "lid-wake-wallpaper.sh"

    # Additional scripts from the screenshot
    "auto_system_update_nobara.sh"
    "jobstreet.sh"
    "monfailures.sh"
    "visa_sponsorship_search.sh"
)

: > "$OUTPUT"

for script in "${SCRIPTS[@]}"; do

    if [[ -f "$SCRIPT_DIR/$script" ]]; then
        FILE="$SCRIPT_DIR/$script"
    elif [[ -f "$SCRIPT_DIR/$script.sh" ]]; then
        FILE="$SCRIPT_DIR/$script.sh"
    else
        printf 'WARNING: Missing script: %s\n' "$script" >&2
        continue
    fi

    {
        printf '\n\n'
        printf '%s\n' '================================================================'
        printf 'SCRIPT: %s\n' "$(basename "$FILE")"
        printf '%s\n' '================================================================'
        printf '\n'

        cat -- "$FILE"

    } >> "$OUTPUT"

    printf 'Added: %s\n' "$(basename "$FILE")"

done

printf '\nCompilation complete: %s\n' "$OUTPUT"
