#!/bin/bash

# Backup-mount job logic (sourced; run from ~/.local/bin/ensure-t7-shield-
# mounted.sh, a thin launcher provisioned by config/server/backup-crons.sh
# — the logic lives here so fixes flow with the repo instead of freezing
# at provisioning time; issue #138). Ensures the T7 Shield backup drive is
# mounted: idempotent — no-ops when already mounted, fails loudly (with a
# log entry) when the labeled device is not attached. Runs headlessly via
# the passwordless sudo mount/umount rule installed by ubuntu-setup-scripts
# (config/server/backup-crons.sh); scheduled by cron 15 minutes before the
# weekly backup. Standalone: the launcher sources this file and nothing
# else, so it must not source other repo files.

backup_mount_log() {
    local log="$HOME/.local/state/backup-mount.log"
    mkdir -p "$(dirname "$log")"
    printf '[%s] %s\n' "$(date '+%F %T %z')" "$*" >>"$log"
}

# Idempotent mount check: no-ops when the drive is already mounted, fails
# when the labeled device is not attached.
backup_mount_ensure() {
    local mountpoint
    local label="T7 Shield"
    mountpoint="/media/$(id -un)/T7 Shield"

    if findmnt -rn -o TARGET "$mountpoint" >/dev/null 2>&1; then
        backup_mount_log "$mountpoint already mounted; nothing to do"
        return 0
    fi

    if [ ! -e "/dev/disk/by-label/${label// /\\x20}" ]; then
        backup_mount_log "Device with label \"$label\" not attached; cannot mount"
        return 1
    fi

    sudo -n mkdir -p "$mountpoint"
    sudo -n mount -t exfat -o "uid=$(id -u),gid=$(id -g)" "LABEL=$label" "$mountpoint"
    backup_mount_log "Mounted $label at $mountpoint"
}
