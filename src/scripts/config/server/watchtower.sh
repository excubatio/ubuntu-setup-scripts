#!/bin/bash

# Watchtower auto-updates running containers (issue #113). A systemd user
# timer fires ~/.local/bin/watchtower-run, a thin launcher sourcing the
# repo's job logic, which runs one containrrr/watchtower --run-once pass
# per fire (issue #138): fixes to how the update runs flow with the repo
# instead of freezing inside a long-lived container, and the schedule
# bakes into the timer calendar from SERVER_WATCHTOWER_CALENDAR at
# provisioning time (systemd OnCalendar; the old cron-format
# SERVER_WATCHTOWER_SCHEDULE is no longer read). The image tracks latest
# on purpose: its job is following moving tags. Opt a container out with
# the com.centurylinklabs.watchtower.enable=false label.

command -v systemctl >/dev/null 2>&1 || exit 0
command -v docker >/dev/null 2>&1 || exit 0
docker info >/dev/null 2>&1 || exit 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/env.sh
source "$DIR/../../lib/env.sh"

SERVER_WATCHTOWER_CALENDAR="${SERVER_WATCHTOWER_CALENDAR:-Sun 03:15}"
server_extras="$HOME/.server-extras"
if [[ -f "$server_extras" ]]; then
    # shellcheck source=/dev/null
    . "$server_extras"
fi

# The cron-format schedule was replaced by a systemd OnCalendar value
# (issue #138). A stale knob in ~/.server-extras is honored no longer —
# warn instead of silently switching a custom schedule to the default.
if [[ -n "${SERVER_WATCHTOWER_SCHEDULE:-}" ]]; then
    echo "WARN: SERVER_WATCHTOWER_SCHEDULE is no longer used; set SERVER_WATCHTOWER_CALENDAR (systemd OnCalendar, e.g. 'Sun 03:15') in ~/.server-extras" >&2
fi

# Retire the pre-launcher persistent container (issue #138): an artifact
# this repository owned, so it goes away regardless of write-if-missing
# (that protects admin edits, not our renames) — like the retired
# dotfiles-sync timer. The timer below takes over its schedule.
if docker ps -a --format '{{.Names}}' | grep -qx watchtower; then
    docker rm -f watchtower || true
fi

# Overrides are for tests: SETUP_REPO_ROOT bakes a sandbox path into the
# launcher, the way projects-sync.sh does.
SETUP_REPO_ROOT="${SETUP_REPO_ROOT:-$PROJECT_ROOT}"

xdg="${XDG_CONFIG_HOME:-$HOME/.config}"
units_dir="$xdg/systemd/user"
mkdir -p "$units_dir" "$HOME/.local/bin"

service="$units_dir/watchtower.service"
timer="$units_dir/watchtower.timer"
launcher="$HOME/.local/bin/watchtower-run"

# Write-if-missing everywhere so admin edits to the units or the
# launcher survive re-provisioning (same policy as the other timers).
if [[ ! -f "$service" ]]; then
    cat >"$service" <<'EOF'
[Unit]
Description=Weekly Watchtower container updates (issue #113)

[Service]
Type=oneshot
ExecStart=%h/.local/bin/watchtower-run
EOF
fi

if [[ ! -f "$timer" ]]; then
    cat >"$timer" <<EOF
[Unit]
Description=Weekly Watchtower container updates (issue #113)

[Timer]
OnCalendar=$SERVER_WATCHTOWER_CALENDAR
# Missed runs (machine powered off) catch up on boot, like the other
# weekly timers.
Persistent=true

[Install]
WantedBy=timers.target
EOF
fi

# The launcher only locates the provisioning repo and runs one update
# pass; the logic lives in src/scripts/lib/ so fixes flow with the repo
# instead of freezing at provisioning time. Write-if-missing so admin
# edits survive re-provisioning — except for a stale owned copy that
# lacks the extras-source marker (added when SERVER_WATCHTOWER_IMAGE
# became a runtime knob), which is migrated once.
# shellcheck disable=SC2016  # literal marker content, not expansion
if [[ ! -x "$launcher" ]] || ! grep -qF '"$HOME/.server-extras"' "$launcher"; then
    tmp="$(mktemp "${TEMP_DIR:-/tmp}/watchtower-launcher.XXXXXX")"
    # shellcheck disable=SC2016  # the runtime launcher keeps its own quoting
    cat >"$tmp" <<'EOF'
#!/bin/bash
# Managed by ubuntu-setup-scripts (config/server/watchtower.sh, issue
# #138). One Watchtower run-once pass per timer fire: update running
# containers to their tags' current state and clean up replaced images.

# Runtime knobs (SERVER_WATCHTOWER_IMAGE, ...) re-read here so
# ~/.server-extras edits apply without re-provisioning.
if [ -f "$HOME/.server-extras" ]; then
    # shellcheck source=/dev/null
    . "$HOME/.server-extras"
fi

SETUP_ROOT="__SETUP_REPO_ROOT__"
if [ ! -f "$SETUP_ROOT/src/scripts/lib/watchtower.sh" ]; then
    SETUP_ROOT="$HOME/Projects/ubuntu-setup-scripts"
fi

# shellcheck source=/dev/null
. "$SETUP_ROOT/src/scripts/lib/watchtower.sh"

watchtower_run_once "$@"
EOF
    sed -i "s|__SETUP_REPO_ROOT__|$SETUP_REPO_ROOT|g" "$tmp"
    install -m 755 "$tmp" "$launcher"
    rm -f "$tmp"
fi

systemctl --user daemon-reload || true
systemctl --user enable --now watchtower.timer || true
