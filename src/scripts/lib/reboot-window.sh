#!/bin/bash

# Guarded reboot window job logic (sourced; run from the root-owned
# /usr/local/sbin/server-reboot-window launcher, provisioned by
# config/server/reboot-window.sh as a thin launcher over a root-owned
# snapshot of this file — never from a user-writable path, because the
# systemd unit runs the launcher as root; issues #113 and #138). Reboots
# only when an upgrade required it: never unless /run/reboot-required
# exists, no SERVER_PROTECTED_UNITS unit is active, and no
# SERVER_BUSY_LOCKS path is flock-held. Otherwise the reboot defers to
# the next window. Both lists are space-separated and re-read from the
# user extras file on every run, so edits apply without re-provisioning.
# Standalone: the root-owned snapshot is copied alone, so this file must
# not source other repo files.

reboot_window_check() {
    SERVER_PROTECTED_UNITS="${SERVER_PROTECTED_UNITS:-}"
    SERVER_BUSY_LOCKS="${SERVER_BUSY_LOCKS:-}"

    # The root-owned launcher bakes the provisioning user's extras path
    # (root's $HOME is /root); $HOME/.server-extras covers a manual run.
    local extras="${SERVER_EXTRAS_FILE:-$HOME/.server-extras}"
    if [ -f "$extras" ]; then
        # shellcheck source=/dev/null
        . "$extras"
    fi

    local reboot_flag="${SERVER_REBOOT_REQUIRED_FILE:-/run/reboot-required}"
    if [ ! -f "$reboot_flag" ]; then
        return 0
    fi

    local unit
    # shellcheck disable=SC2086  # space-separated list, like the other extras
    for unit in $SERVER_PROTECTED_UNITS; do
        if systemctl is-active --quiet "$unit"; then
            echo "reboot-window: deferring reboot, protected unit active: $unit" >&2
            return 0
        fi
    done

    local lock
    # shellcheck disable=SC2086  # space-separated list, like the other extras
    for lock in $SERVER_BUSY_LOCKS; do
        if [ -e "$lock" ] && ! flock -n "$lock" true 2>/dev/null; then
            echo "reboot-window: deferring reboot, busy lock held: $lock" >&2
            return 0
        fi
    done

    systemctl reboot
}
