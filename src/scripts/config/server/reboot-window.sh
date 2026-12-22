#!/bin/bash

# Guarded reboot window (issue #113): unattended-upgrades never reboots on
# its own (Automatic-Reboot keeps its "false" default). Instead a daily
# oneshot reboots at the quiet-window time only when an upgrade required
# it and no protected service is running. The installed
# /usr/local/sbin/server-reboot-window is a thin launcher over a
# root-owned snapshot of the repo's job logic (issue #138): the unit runs
# the launcher as root, so a user-writable file is never executed as
# root — the snapshot is an artifact this repository owns and is
# refreshed on every provisioning run, while the launcher and the unit
# files keep write-if-missing. The runtime guard re-reads
# ~/.server-extras on every run, so SERVER_PROTECTED_UNITS and
# SERVER_BUSY_LOCKS edits apply without re-provisioning; the timer
# calendar bakes SERVER_REBOOT_TIME in at provisioning time.

command -v systemctl >/dev/null 2>&1 || exit 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SERVER_REBOOT_TIME="${SERVER_REBOOT_TIME:-04:30}"
server_extras="$HOME/.server-extras"
if [[ -f "$server_extras" ]]; then
    # shellcheck source=/dev/null
    . "$server_extras"
fi

if [[ ! "$SERVER_REBOOT_TIME" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]; then
    echo "WARN: invalid SERVER_REBOOT_TIME '$SERVER_REBOOT_TIME'; using 04:30" >&2
    SERVER_REBOOT_TIME="04:30"
fi

guard="/usr/local/sbin/server-reboot-window"
service="/etc/systemd/system/reboot-window.service"
timer="/etc/systemd/system/reboot-window.timer"
# Root-owned snapshot of the job logic: the launcher sources this and
# nothing else. It is copied (never linked) so the live repo file staying
# user-writable cannot reach the root-run launcher.
snapshot_dir="/usr/local/lib/ubuntu-setup-scripts"
snapshot="$snapshot_dir/reboot-window.sh"
sudo mkdir -p "$snapshot_dir"
sudo install -m 644 "$DIR/../../lib/reboot-window.sh" "$snapshot"

# Write-if-missing so admin edits to the launcher or the units survive
# re-provisioning — except for the frozen guard this repository itself
# wrote before the launcher pattern (it lacks the job-function marker),
# which is migrated once to the launcher (issue #138). sudo test -f /
# sudo grep keep the read path identical to the write path: root can read
# targets the invoking user cannot, and sandboxed tests rewrite both
# through the same sudo root.
if ! sudo test -f "$guard" || ! sudo grep -qF 'reboot_window_check' "$guard"; then
    tmp="$(mktemp "${TEMP_DIR:-/tmp}/reboot-window-launcher.XXXXXX")"
    # shellcheck disable=SC2016  # the runtime launcher keeps its own quoting
    cat >"$tmp" <<'EOF'
#!/bin/bash
# Managed by ubuntu-setup-scripts (config/server/reboot-window.sh, issue
# #138). Reboots only when an upgrade required it (issue #113). Runs as
# root via the systemd unit, so it sources the root-owned snapshot of the
# repo's job logic (refreshed by provisioning) and never a user-writable
# file. The snapshot's job re-reads SERVER_PROTECTED_UNITS and
# SERVER_BUSY_LOCKS from the provisioning user's extras file on every run.

LIB_DIR="${SERVER_JOBS_LIB_DIR:-/usr/local/lib/ubuntu-setup-scripts}"
SERVER_EXTRAS_FILE="__SERVER_EXTRAS_FILE__"

# shellcheck source=/dev/null
if ! . "$LIB_DIR/reboot-window.sh"; then
    echo "server-reboot-window: cannot source $LIB_DIR/reboot-window.sh" >&2
    exit 1
fi

reboot_window_check
EOF
    sed -i "s|__SERVER_EXTRAS_FILE__|$server_extras|g" "$tmp"
    sudo install -m 755 "$tmp" "$guard"
    rm -f "$tmp"
fi

# sudo test -f (not [[ -f ]]) keeps the read path identical to the write
# path: root can read targets the invoking user cannot, and sandboxed
# tests rewrite both through the same sudo root.
if ! sudo test -f "$service"; then
    sudo tee "$service" >/dev/null <<EOF
[Unit]
Description=Guarded reboot window for unattended-upgrades (issue #113)

[Service]
Type=oneshot
ExecStart=$guard
EOF
fi

if ! sudo test -f "$timer"; then
    sudo tee "$timer" >/dev/null <<EOF
[Unit]
Description=Daily guarded reboot window (issue #113)

[Timer]
OnCalendar=*-*-* $SERVER_REBOOT_TIME:00
# Intentionally not Persistent: a reboot check must never fire right
# after boot.
Persistent=false

[Install]
WantedBy=timers.target
EOF
fi

sudo systemctl daemon-reload || true
sudo systemctl enable --now reboot-window.timer || true
