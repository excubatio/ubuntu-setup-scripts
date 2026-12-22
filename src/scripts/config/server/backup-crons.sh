#!/bin/bash

# Weekly backup-manager run for the home server: mount the labeled external
# drive 15 minutes ahead, then run all enabled services and upload export
# archives to Proton Drive. Cron strings bake in from .server-extras
# (BACKUP_CRON_UTC, BACKUP_MOUNT_CRON_UTC). backup-manager itself is cloned
# into ~/Projects by dev/projects.sh before config/server runs. The crontab
# sets USER because Debian cron only guarantees LOGNAME/HOME/SHELL, and
# backup-manager probes /media/$USER/<label> to find the mounted drive.
# The mount pre-step is a thin launcher sourcing src/scripts/lib/
# backup-mount.sh, so fixes flow with the repo (issue #138).

command -v crontab >/dev/null 2>&1 || exit 0

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/env.sh
source "$DIR/../../lib/env.sh"

# Overrides are for tests: SETUP_REPO_ROOT bakes a sandbox path into the
# launcher, the way projects-sync.sh does.
SETUP_REPO_ROOT="${SETUP_REPO_ROOT:-$PROJECT_ROOT}"

BACKUP_CRON_UTC="${BACKUP_CRON_UTC:-0 18 * * 0}"
BACKUP_MOUNT_CRON_UTC="${BACKUP_MOUNT_CRON_UTC:-45 17 * * 0}"
if [[ -f "$HOME/.server-extras" ]]; then
    # shellcheck source=/dev/null
    . "$HOME/.server-extras"
fi

# The cron pre-step is a thin launcher: it only locates the provisioning
# repo and runs the mount job; the logic lives in src/scripts/lib/ so
# fixes flow with the repo instead of freezing at provisioning time
# (issue #138). Write-if-missing so admin edits to the launcher survive
# re-provisioning — except for the frozen copy this repository itself
# wrote before the launcher pattern (it lacks the sourcing marker), which
# is migrated once to the launcher.
ensure_script="$HOME/.local/bin/ensure-t7-shield-mounted.sh"
if [[ ! -f "$ensure_script" ]] || ! grep -qF 'backup_mount_ensure' "$ensure_script"; then
    mkdir -p "$HOME/.local/bin"
    tmp="$(mktemp "${TEMP_DIR:-/tmp}/backup-mount-launcher.XXXXXX")"
    # shellcheck disable=SC2016  # the runtime launcher keeps its own quoting
    cat >"$tmp" <<'EOF'
#!/bin/bash
# Managed by ubuntu-setup-scripts (config/server/backup-crons.sh, issue
# #138). Cron pre-step: ensure the T7 Shield backup drive is mounted. The
# logic lives in the provisioning repo (src/scripts/lib/backup-mount.sh)
# so fixes flow with the repo instead of freezing at provisioning time.
set -euo pipefail

SETUP_ROOT="__SETUP_REPO_ROOT__"
if [ ! -f "$SETUP_ROOT/src/scripts/lib/backup-mount.sh" ]; then
    SETUP_ROOT="$HOME/Projects/ubuntu-setup-scripts"
fi

# shellcheck source=/dev/null
. "$SETUP_ROOT/src/scripts/lib/backup-mount.sh"

backup_mount_ensure
EOF
    sed -i "s|__SETUP_REPO_ROOT__|$SETUP_REPO_ROOT|g" "$tmp"
    install -m 755 "$tmp" "$ensure_script"
    rm -f "$tmp"
fi

# Passwordless mkdir/mount/umount so the cron-driven mount step works
# without a tty. Scoped to three harmless commands. Best-effort like the
# other server extras: validate a temp copy with visudo BEFORE installing,
# never touch an already-installed rule, and only warn (never abort) when
# sudo is unavailable — the crontab steps below need no sudo.
sudoers="/etc/sudoers.d/opencode-backup-mount"
sudoer_user="$(id -un)"
sudoers_tmp="$(mktemp)"
trap 'rm -f "$sudoers_tmp"' EXIT
cat >"$sudoers_tmp" <<EOF
# Passwordless mount/umount for the T7 Shield backup drive, cron-driven
# (see config/server/backup-crons.sh in ubuntu-setup-scripts).
$sudoer_user ALL=(root) NOPASSWD: /usr/bin/mkdir
$sudoer_user ALL=(root) NOPASSWD: /usr/bin/mount
$sudoer_user ALL=(root) NOPASSWD: /usr/bin/umount
EOF
if sudo test -f "$sudoers" 2>/dev/null; then
    : # already installed by a previous run
elif command -v visudo >/dev/null 2>&1 && ! sudo visudo -cf "$sudoers_tmp"; then
    echo "sudoers validation failed; refusing to install $sudoers" >&2
else
    sudo cp "$sudoers_tmp" "$sudoers"
    sudo chmod 0440 "$sudoers"
fi

# Append only missing entries: per-entry checks converge servers that
# were configured by hand (e.g. before this script existed) without
# duplicating either job.
current="$(crontab -l 2>/dev/null || true)"
block=""
if ! grep -qF 'ensure-t7-shield-mounted.sh' <<<"$current"; then
    block+="$(printf '%s\n' \
        '' \
        '# Mount the T7 Shield backup drive 15 min before the weekly backup' \
        '# (ubuntu-setup-scripts config/server/backup-crons.sh); idempotent.' \
        "$BACKUP_MOUNT_CRON_UTC $HOME/.local/bin/ensure-t7-shield-mounted.sh >> $HOME/.local/state/backup-mount.log 2>&1")"
fi
if ! grep -qF 'run-all.sh --upload-proton' <<<"$current"; then
    block+="$(printf '%s\n' \
        '' \
        '# Weekly backup-manager run: all enabled services from backups.json,' \
        '# then upload export archives to Proton Drive (config-driven).' \
        "$BACKUP_CRON_UTC cd $HOME/Projects/backup-manager && mkdir -p logs && ./run-all.sh --upload-proton >> logs/cron.log 2>&1")"
fi
if [[ -n "$block" ]]; then
    printf '%s\n%s\n' "$current" "$block" | crontab -
fi

# backup-manager probes /media/$USER/<label>; cron sets only LOGNAME.
if ! grep -Eq '^USER[[:space:]]*=' <<<"$current"; then
    current="$(crontab -l)"
    printf '%s\n%s\n' "USER = $sudoer_user" "$current" | crontab -
fi
