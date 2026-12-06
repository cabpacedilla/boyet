#!/usr/bin/env bash
export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$HOME/bin"

source "$HOME/.local/lib/linux-automation/lock.sh"
require_lock "fortune4you"

cleanup() {
    :
}

trap 'exit 130' INT
trap 'exit 143' TERM
trap cleanup EXIT

while true; do

# Alert the random quote
# notify-send -u critical --app-name "Fortune:" "$(fortune)"
kdialog --title "Fortune" --msgbox "$(fortune)" &
# kdialog --passivepopup "$(fortune)" --title "Fortune" &

# Sleep in random time
sleep "$(shuf -i1200-1500 -n1)" {LOCK_FD}>&-

done
