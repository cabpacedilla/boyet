#!/usr/bin/env bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$HOME/bin"

source "$HOME/.local/lib/linux-automation/lock.sh"
require_lock "autosync"

while inotifywait -r -e modify,create /home/claiveapa/Documents/ {LOCK_FD}>&-; do
	BACKUP_TIME=$(date +"%I:%M %p")
	rsync -a --protect-args --delete \
      --backup --backup-dir="/run/media/claiveapa/Data/claive/Documents/nobara/kde42/backups/$(date +%F)" \
      --exclude='*.swp' --exclude='*.swo' --exclude='*.swx' --exclude='*~' \
      --exclude='*.tmp' --exclude='*.bak' --exclude='*.autosave' --exclude='*.part' --exclude='*.crdownload' \
       "/home/claiveapa/Documents/" "/run/media/claiveapa/Data/claive/Documents/nobara/kde42/main/" \
      {LOCK_FD}>&-
    STATUS=$?

    if [[ $STATUS -eq 0 || $STATUS -eq 24 || $STATUS -eq 23 ]]; then
        notify-send --app-name "✅ Auto-backup: $BACKUP_TIME" "Backup sync was successful (code $STATUS)."
    else
        notify-send --app-name "⚠️ Auto-backup: $BACKUP_TIME" "Backup sync encountered errors (code $STATUS)."
    fi
done
