#!/usr/bin/env bats
# Unit tests for src/scripts/config/server/backup-crons.sh: the thin
# launcher over the repo's mount job (issue #138), the sudoers rule, cron
# convergence, and idempotent re-runs.
# SC2016: assertions grep generated scripts for literal unexpanded strings.
# shellcheck disable=SC2030,SC2031,SC2016

setup() {
    load ../../helpers/setup
    common_setup
    CRON_SCRIPT="$REAL_SCRIPTS_DIR/config/server/backup-crons.sh"
    REAL_LIB="$REAL_SCRIPTS_DIR/lib/backup-mount.sh"
    ENSURE_SCRIPT="$HOME/.local/bin/ensure-t7-shield-mounted.sh"
    export CRONTAB_STUB_STATE="$SANDBOX/crontab"
    FAKE_ROOT="$SANDBOX/fake-root"
    export SUDO_SANDBOX_ROOT="$FAKE_ROOT"
    SUDOERS="$FAKE_ROOT/etc/sudoers.d/opencode-backup-mount"
    mkdir -p "$FAKE_ROOT/etc/sudoers.d"
    mkdir -p "$SANDBOX/setup-root/src/scripts/lib"
    cp "$REAL_LIB" "$SANDBOX/setup-root/src/scripts/lib/"
}

teardown() {
    common_teardown
}

@test "backup-crons writes the mount launcher, sudoers rule, and both cron entries" {
    run bash "$CRON_SCRIPT"
    assert_success
    assert_file_exists "$ENSURE_SCRIPT"
    assert_file_executable "$ENSURE_SCRIPT"
    # The launcher only locates the provisioning repo and runs the mount
    # job; the logic lives in src/scripts/lib/ so fixes flow with the
    # repo instead of freezing at provisioning time (issue #138).
    run grep -F 'SETUP_ROOT=' "$ENSURE_SCRIPT"
    assert_success
    run grep -F '"$SETUP_ROOT/src/scripts/lib/backup-mount.sh"' "$ENSURE_SCRIPT"
    assert_success
    run grep -F '$HOME/Projects/ubuntu-setup-scripts' "$ENSURE_SCRIPT"
    assert_success
    run grep -F 'backup_mount_ensure' "$ENSURE_SCRIPT"
    assert_success
    run grep -F 'set -euo pipefail' "$ENSURE_SCRIPT"
    assert_success
    # The mount logic itself lives in the sourced job file: label-based
    # mount that no-ops when already mounted.
    run grep -F 'findmnt -rn -o TARGET' "$REAL_LIB"
    assert_success
    run grep -F '/dev/disk/by-label' "$REAL_LIB"
    assert_success
    run grep -F 'sudo -n mount -t exfat' "$REAL_LIB"
    assert_success
    assert_file_exists "$SUDOERS"
    run grep -F 'NOPASSWD: /usr/bin/mount' "$SUDOERS"
    assert_success
    run grep -cF 'NOPASSWD' "$SUDOERS"
    assert_output 3
    run grep -F '45 17 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
    run grep -F '0 18 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
    run grep -F 'ensure-t7-shield-mounted.sh' "$CRONTAB_STUB_STATE"
    assert_success
    run grep -F 'run-all.sh --upload-proton' "$CRONTAB_STUB_STATE"
    assert_success
    # Debian cron does not set USER and backup-manager probes /media/$USER.
    run grep -Eq '^USER[[:space:]]*=' "$CRONTAB_STUB_STATE"
    assert_success
}

@test "mount launcher runs the repo job and no-ops when already mounted" {
    SETUP_REPO_ROOT="$SANDBOX/setup-root" run bash "$CRON_SCRIPT"
    assert_success
    mkdir -p "$SANDBOX/bin"
    cat >"$SANDBOX/bin/findmnt" <<'STUB'
#!/bin/bash
echo "findmnt $*" >>"${STUB_CALL_LOG:-/dev/null}"
exit 0
STUB
    chmod +x "$SANDBOX/bin/findmnt"
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" bash "$ENSURE_SCRIPT"
    assert_success
    assert_stub_call '^findmnt -rn -o TARGET /media/[a-z0-9_-]+/T7 Shield$'
    refute_stub_call '^sudo -n mount'
    run grep -F 'already mounted; nothing to do' "$HOME/.local/state/backup-mount.log"
    assert_success
}

@test "backup-crons migrates the frozen pre-launcher mount helper" {
    mkdir -p "$HOME/.local/bin"
    cat >"$ENSURE_SCRIPT" <<'EOF'
#!/usr/bin/env bash
# Ensure the T7 Shield backup drive is mounted. Idempotent: exits 0 without
# action when already mounted.
set -euo pipefail
MOUNTPOINT="/media/$(id -un)/T7 Shield"
EOF
    chmod +x "$ENSURE_SCRIPT"

    run bash "$CRON_SCRIPT"
    assert_success
    run grep -F 'backup_mount_ensure' "$ENSURE_SCRIPT"
    assert_success
}

@test "backup-crons leaves an admin-edited launcher alone" {
    run bash "$CRON_SCRIPT"
    assert_success
    printf '# admin edit\n' >>"$ENSURE_SCRIPT"

    run bash "$CRON_SCRIPT"
    assert_success
    assert_file_contains "$ENSURE_SCRIPT" '# admin edit'
}

@test "backup-crons bakes BACKUP_CRON_UTC and BACKUP_MOUNT_CRON_UTC from .server-extras" {
    printf 'BACKUP_CRON_UTC="30 16 * * 0"\nBACKUP_MOUNT_CRON_UTC="15 16 * * 0"\n' \
        >"$HOME/.server-extras"
    run bash "$CRON_SCRIPT"
    assert_success
    run grep -F '30 16 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
    run grep -F '15 16 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
    run grep -F '0 18 * * 0' "$CRONTAB_STUB_STATE"
    assert_failure
}

@test "backup-crons re-run never duplicates entries or rewrites the sudoers rule" {
    run bash "$CRON_SCRIPT"
    assert_success
    cp "$CRONTAB_STUB_STATE" "$SANDBOX/crontab-first"
    cp "$ENSURE_SCRIPT" "$SANDBOX/launcher-first"
    run bash "$CRON_SCRIPT"
    assert_success
    run diff "$SANDBOX/crontab-first" "$CRONTAB_STUB_STATE"
    assert_success
    run diff "$SANDBOX/launcher-first" "$ENSURE_SCRIPT"
    assert_success
    if [[ "$(grep -Ec '^sudo cp [^ ]+ /etc/sudoers\.d/opencode-backup-mount$' "$STUB_CALL_LOG")" != 1 ]]; then
        fail "sudoers rule was rewritten on the second run"
    fi
}

@test "backup-crons converges a hand-configured crontab without duplicating" {
    printf '0 18 * * 0 cd /home/someone/Projects/backup-manager && ./run-all.sh --upload-proton >> logs/cron.log 2>&1\n' \
        >"$CRONTAB_STUB_STATE"
    run bash "$CRON_SCRIPT"
    assert_success
    run grep -cF 'run-all.sh --upload-proton' "$CRONTAB_STUB_STATE"
    assert_output 1
    run grep -cF 'ensure-t7-shield-mounted.sh' "$CRONTAB_STUB_STATE"
    assert_output 1
    run grep -F '45 17 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
}

@test "backup-crons skips cleanly when crontab is unavailable" {
    # hide_binary overrides `command` in this process only, so source the
    # script here instead of running it as a child.
    run bash -c '
        command() {
            if [[ "$1" == "-v" && "$2" == "crontab" ]]; then
                return 1
            fi
            builtin command "$@"
        }
        source "$1"
    ' _ "$CRON_SCRIPT"
    assert_success
    assert_file_not_exists "$ENSURE_SCRIPT"
    assert_file_not_exists "$SUDOERS"
}

@test "backup-crons refuses to install the sudoers rule when visudo rejects it" {
    mkdir -p "$SANDBOX/bin"
    printf '#!/bin/bash\n# Failing visudo: the rule must not be installed.\necho "visudo: rejecting (test stub)" >&2\nexit 1\n' \
        >"$SANDBOX/bin/visudo"
    chmod +x "$SANDBOX/bin/visudo"
    export PATH="$SANDBOX/bin:$PATH"
    run bash "$CRON_SCRIPT"
    assert_success
    assert_file_not_exists "$SUDOERS"
    assert_output --partial 'refusing to install'
    # Crontab convergence is independent of the sudoers rule.
    run grep -F '45 17 * * 0' "$CRONTAB_STUB_STATE"
    assert_success
}
