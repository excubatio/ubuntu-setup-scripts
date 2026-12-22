#!/usr/bin/env bats
# Unit tests for src/scripts/config/server/reboot-window.sh: unit writes,
# SERVER_REBOOT_TIME sourcing/validation, idempotent re-runs, migration of
# the frozen pre-launcher guard, and the runtime launcher's defer matrix
# through the root-owned job snapshot (issues #113 and #138).
# shellcheck disable=SC2030,SC2031

setup() {
    load ../../helpers/setup
    common_setup
    REBOOT_SCRIPT="$REAL_SCRIPTS_DIR/config/server/reboot-window.sh"
    REAL_LIB="$REAL_SCRIPTS_DIR/lib/reboot-window.sh"
    FAKE_ROOT="$SANDBOX/fake-root"
    export SUDO_SANDBOX_ROOT="$FAKE_ROOT"
    GUARD="$FAKE_ROOT/usr/local/sbin/server-reboot-window"
    SERVICE="$FAKE_ROOT/etc/systemd/system/reboot-window.service"
    TIMER="$FAKE_ROOT/etc/systemd/system/reboot-window.timer"
    LOGIC_DIR="$FAKE_ROOT/usr/local/lib/ubuntu-setup-scripts"
    SNAPSHOT="$LOGIC_DIR/reboot-window.sh"
    EXTRAS="$HOME/.server-extras"
    mkdir -p "$FAKE_ROOT/usr/local/sbin" "$LOGIC_DIR" "$FAKE_ROOT/etc/systemd/system"
    # The root-owned launcher sources its snapshot through this knob (the
    # baked default is the host path, which must never be touched here).
    export SERVER_JOBS_LIB_DIR="$LOGIC_DIR"
}

teardown() {
    common_teardown
}

# systemctl stub for the runtime guard: is-active honors
# SYSTEMCTL_IS_ACTIVE_RC (default 1 = inactive); everything else succeeds.
make_systemctl_stub() {
    mkdir -p "$SANDBOX/bin"
    cat >"$SANDBOX/bin/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >>"${STUB_CALL_LOG:-/dev/null}"
if [[ "$1" == "is-active" ]]; then
    exit "${SYSTEMCTL_IS_ACTIVE_RC:-1}"
fi
exit 0
STUB
    chmod +x "$SANDBOX/bin/systemctl"
}

@test "reboot-window writes the launcher, snapshot, units, and enables the timer" {
    run bash "$REBOOT_SCRIPT"
    assert_success
    assert_file_exists "$GUARD"
    assert_file_exists "$SNAPSHOT"
    assert_file_exists "$SERVICE"
    assert_file_exists "$TIMER"
    # The snapshot is a faithful root-owned copy of the repo's job logic.
    run sudo cmp -s "$REAL_LIB" "$SNAPSHOT"
    assert_success
    run grep -F 'OnCalendar=*-*-* 04:30:00' "$TIMER"
    assert_success
    run grep -F 'Persistent=false' "$TIMER"
    assert_success
    run grep -F 'ExecStart=/usr/local/sbin/server-reboot-window' "$SERVICE"
    assert_success
    # The launcher is thin: it sources the root-owned snapshot (never a
    # user-writable repo path) and runs the job from it.
    # shellcheck disable=SC2016  # literal launcher content, not expansion
    run grep -F 'LIB_DIR="${SERVER_JOBS_LIB_DIR:-/usr/local/lib/ubuntu-setup-scripts}"' "$GUARD"
    assert_success
    # The launcher re-reads the provisioning user's extras file.
    run grep -F "SERVER_EXTRAS_FILE=\"$EXTRAS\"" "$GUARD"
    assert_success
    run grep -F 'reboot_window_check' "$GUARD"
    assert_success
    # The defer matrix lives in the sourced job logic, not the launcher.
    # shellcheck disable=SC2016  # literal job content, not expansion
    run grep -F 'SERVER_PROTECTED_UNITS="${SERVER_PROTECTED_UNITS:-}"' "$SNAPSHOT"
    assert_success
    # shellcheck disable=SC2016  # literal job content, not expansion
    run grep -F 'SERVER_BUSY_LOCKS="${SERVER_BUSY_LOCKS:-}"' "$SNAPSHOT"
    assert_success
    assert_stub_call '^sudo install -m 644 .* /usr/local/lib/ubuntu-setup-scripts/reboot-window\.sh$'
    assert_stub_call '^sudo install -m 755 .* /usr/local/sbin/server-reboot-window$'
    assert_stub_call '^sudo systemctl daemon-reload$'
    assert_stub_call '^sudo systemctl enable --now reboot-window\.timer$'
}

@test "reboot-window bakes SERVER_REBOOT_TIME from the extras file" {
    printf 'SERVER_REBOOT_TIME="05:15"\n' >"$EXTRAS"
    run bash "$REBOOT_SCRIPT"
    assert_success
    run grep -F 'OnCalendar=*-*-* 05:15:00' "$TIMER"
    assert_success
}

@test "reboot-window falls back to 04:30 on an invalid SERVER_REBOOT_TIME" {
    export SERVER_REBOOT_TIME="25:99"
    run bash "$REBOOT_SCRIPT"
    assert_success
    assert_output --partial 'WARN: invalid SERVER_REBOOT_TIME'
    run grep -F 'OnCalendar=*-*-* 04:30:00' "$TIMER"
    assert_success
}

@test "reboot-window re-run keeps the launcher and units but refreshes the snapshot" {
    run bash "$REBOOT_SCRIPT"
    assert_success
    run bash "$REBOOT_SCRIPT"
    assert_success
    if [[ "$(grep -c '^sudo install -m 755 ' "$STUB_CALL_LOG")" != 1 ]]; then
        fail "the launcher was written more than once"
    fi
    if [[ "$(grep -c '^sudo tee /etc/systemd/system/reboot-window' "$STUB_CALL_LOG")" != 2 ]]; then
        fail "unit files were rewritten on the second run"
    fi
    # The snapshot is an owned artifact: refreshed on every run so repo
    # fixes land at provisioning time.
    if [[ "$(grep -c '^sudo install -m 644 ' "$STUB_CALL_LOG")" != 2 ]]; then
        fail "the job snapshot was not refreshed on the second run"
    fi
}

@test "reboot-window migrates the frozen pre-launcher guard" {
    cat >"$SANDBOX/frozen-guard" <<'EOF'
#!/bin/bash
# Managed by ubuntu-setup-scripts (config/server/reboot-window.sh).
# Reboots only when an upgrade required it (issue #113): never unless
# /run/reboot-required exists, no SERVER_PROTECTED_UNITS unit is active,
# and no SERVER_BUSY_LOCKS path is flock-held.
SERVER_PROTECTED_UNITS="${SERVER_PROTECTED_UNITS:-}"
SERVER_BUSY_LOCKS="${SERVER_BUSY_LOCKS:-}"
EOF
    sudo cp "$SANDBOX/frozen-guard" "$GUARD"

    run bash "$REBOOT_SCRIPT"
    assert_success
    run grep -F 'reboot_window_check' "$GUARD"
    assert_success
}

@test "reboot-window leaves an admin-edited launcher alone" {
    run bash "$REBOOT_SCRIPT"
    assert_success
    printf '# admin edit\n' >>"$GUARD"

    run bash "$REBOOT_SCRIPT"
    assert_success
    assert_file_contains "$GUARD" '# admin edit'
}

@test "guard reboots when a reboot is required and nothing is protected" {
    make_systemctl_stub
    run bash "$REBOOT_SCRIPT"
    assert_success
    flag="$SANDBOX/reboot-required"
    printf 'reboot required\n' >"$flag"
    run env \
        PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_REBOOT_REQUIRED_FILE="$flag" \
        bash "$GUARD"
    assert_success
    assert_stub_call '^systemctl reboot$'
}

@test "guard does nothing without a reboot-required flag" {
    make_systemctl_stub
    run bash "$REBOOT_SCRIPT"
    assert_success
    # Sandbox the flag check: the host may genuinely have
    # /run/reboot-required, and the guard must consult only the test file.
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_REBOOT_REQUIRED_FILE="$SANDBOX/no-such-flag" bash "$GUARD"
    assert_success
    refute_stub_call '^systemctl reboot$'
}

@test "guard defers while a protected unit is active" {
    make_systemctl_stub
    run bash "$REBOOT_SCRIPT"
    assert_success
    flag="$SANDBOX/reboot-required"
    printf 'reboot required\n' >"$flag"
    run env \
        PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_REBOOT_REQUIRED_FILE="$flag" \
        SERVER_PROTECTED_UNITS="backup-manager.service" \
        SYSTEMCTL_IS_ACTIVE_RC=0 \
        bash "$GUARD"
    assert_success
    assert_output --partial 'protected unit active: backup-manager.service'
    refute_stub_call '^systemctl reboot$'
}

@test "guard defers while a busy lock is held" {
    make_systemctl_stub
    run bash "$REBOOT_SCRIPT"
    assert_success
    flag="$SANDBOX/reboot-required"
    printf 'reboot required\n' >"$flag"
    lock="$SANDBOX/busy.lock"
    printf 'lock\n' >"$lock"
    flock "$lock" sleep 5 &
    holder=$!
    run env \
        PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_REBOOT_REQUIRED_FILE="$flag" \
        SERVER_BUSY_LOCKS="$lock" \
        bash "$GUARD"
    assert_success
    assert_output --partial "busy lock held: $lock"
    refute_stub_call '^systemctl reboot$'
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
}

@test "guard fails loudly when the job snapshot is unavailable" {
    make_systemctl_stub
    run bash "$REBOOT_SCRIPT"
    assert_success
    run env \
        PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_REBOOT_REQUIRED_FILE="$SANDBOX/reboot-required" \
        SERVER_JOBS_LIB_DIR="$SANDBOX/no-such-lib" \
        bash "$GUARD"
    assert_failure
    assert_output --partial 'cannot source'
    refute_stub_call '^systemctl reboot$'
}
