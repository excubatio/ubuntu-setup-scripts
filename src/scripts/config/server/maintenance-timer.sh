#!/bin/bash

# Weekly maintenance for an always-on server (issue #113): apt cleanup and
# a conservative docker prune. The installed /usr/local/sbin/
# server-maintenance is a thin launcher over a root-owned snapshot of the
# repo's job logic (issue #138): the unit runs the launcher as root, so a
# user-writable file is never executed as root — the snapshot is an
# artifact this repository owns and is refreshed on every provisioning
# run, while the launcher and the unit files keep write-if-missing. Every
# step is best-effort — one failure never blocks the rest, and a missing
# docker socket just logs and moves on. The prune intentionally omits
# --volumes so named data volumes are never touched. The calendar bakes
# in at provisioning time from SERVER_MAINTENANCE_CALENDAR.

command -v systemctl >/dev/null 2>&1 || exit 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SERVER_MAINTENANCE_CALENDAR="${SERVER_MAINTENANCE_CALENDAR:-Sun 05:00}"
server_extras="$HOME/.server-extras"
if [[ -f "$server_extras" ]]; then
    # shellcheck source=/dev/null
    . "$server_extras"
fi

launcher="/usr/local/sbin/server-maintenance"
service="/etc/systemd/system/server-maintenance.service"
timer="/etc/systemd/system/server-maintenance.timer"
# Root-owned snapshot of the job logic: the launcher sources this and
# nothing else. It is copied (never linked) so the live repo file staying
# user-writable cannot reach the root-run launcher.
snapshot_dir="/usr/local/lib/ubuntu-setup-scripts"
snapshot="$snapshot_dir/server-maintenance.sh"
sudo mkdir -p "$snapshot_dir"
sudo install -m 644 "$DIR/../../lib/server-maintenance.sh" "$snapshot"

# Write-if-missing so admin edits survive re-provisioning (same policy as
# the other launchers and units).
if ! sudo test -f "$launcher"; then
    tmp="$(mktemp "${TEMP_DIR:-/tmp}/server-maintenance-launcher.XXXXXX")"
    # shellcheck disable=SC2016  # the runtime launcher keeps its own quoting
    cat >"$tmp" <<'EOF'
#!/bin/bash
# Managed by ubuntu-setup-scripts (config/server/maintenance-timer.sh,
# issue #138). Runs as root via the systemd unit, so it sources the
# root-owned snapshot of the repo's job logic (refreshed by provisioning)
# and never a user-writable file.

LIB_DIR="${SERVER_JOBS_LIB_DIR:-/usr/local/lib/ubuntu-setup-scripts}"

# shellcheck source=/dev/null
if ! . "$LIB_DIR/server-maintenance.sh"; then
    echo "server-maintenance: cannot source $LIB_DIR/server-maintenance.sh" >&2
    exit 1
fi

server_maintenance
EOF
    sudo install -m 755 "$tmp" "$launcher"
    rm -f "$tmp"
fi

# sudo test -f keeps the read path identical to the (sudo) write path,
# for root-owned targets and for sandboxed tests. The pre-launcher unit
# (inline ExecStart steps, issue #138) is content this repository owned:
# it is migrated once to the launcher, while units that match neither
# version are left alone as admin edits.
if ! sudo test -f "$service" ||
    sudo grep -qF 'ExecStart=-/usr/bin/apt-get autoremove' "$service"; then
    sudo tee "$service" >/dev/null <<EOF
[Unit]
Description=Weekly server maintenance: apt cleanup and docker prune (issue #113)

[Service]
Type=oneshot
ExecStart=$launcher
EOF
fi

if ! sudo test -f "$timer"; then
    sudo tee "$timer" >/dev/null <<EOF
[Unit]
Description=Weekly server maintenance (issue #113)

[Timer]
OnCalendar=$SERVER_MAINTENANCE_CALENDAR
Persistent=true

[Install]
WantedBy=timers.target
EOF
fi

sudo systemctl daemon-reload || true
sudo systemctl enable --now server-maintenance.timer || true
