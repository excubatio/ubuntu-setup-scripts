#!/usr/bin/env bats
# Unit tests for src/scripts/config/server/maintenance-timer.sh: unit and
# launcher writes, the root-owned job snapshot, SERVER_MAINTENANCE_CALENDAR
# sourcing, idempotent re-runs, migration of the pre-launcher unit, and the
# launcher's best-effort steps (issues #113 and #138).
# shellcheck disable=SC2030,SC2031

setup() {
    load ../../helpers/setup
    common_setup
    MAINT_SCRIPT="$REAL_SCRIPTS_DIR/config/server/maintenance-timer.sh"
    REAL_LIB="$REAL_SCRIPTS_DIR/lib/server-maintenance.sh"
    FAKE_ROOT="$SANDBOX/fake-root"
    export SUDO_SANDBOX_ROOT="$FAKE_ROOT"
    LAUNCHER="$FAKE_ROOT/usr/local/sbin/server-maintenance"
    SERVICE="$FAKE_ROOT/etc/systemd/system/server-maintenance.service"
    TIMER="$FAKE_ROOT/etc/systemd/system/server-maintenance.timer"
    LOGIC_DIR="$FAKE_ROOT/usr/local/lib/ubuntu-setup-scripts"
    SNAPSHOT="$LOGIC_DIR/server-maintenance.sh"
    EXTRAS="$HOME/.server-extras"
    mkdir -p "$FAKE_ROOT/usr/local/sbin" "$LOGIC_DIR" "$FAKE_ROOT/etc/systemd/system"
    # The root-owned launcher sources its snapshot through this knob (the
    # baked default is the host path, which must never be touched here).
    export SERVER_JOBS_LIB_DIR="$LOGIC_DIR"
}

teardown() {
    common_teardown
}

# docker stub so the launcher's prune step is observable without a daemon.
make_docker_stub() {
    mkdir -p "$SANDBOX/bin"
    cat >"$SANDBOX/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >>"${STUB_CALL_LOG:-/dev/null}"
exit 0
STUB
    chmod +x "$SANDBOX/bin/docker"
}

@test "maintenance-timer writes the launcher, snapshot, units, and enables the timer" {
    run bash "$MAINT_SCRIPT"
    assert_success
    assert_file_exists "$LAUNCHER"
    assert_file_exists "$SNAPSHOT"
    assert_file_exists "$SERVICE"
    assert_file_exists "$TIMER"
    # The snapshot is a faithful root-owned copy of the repo's job logic.
    run sudo cmp -s "$REAL_LIB" "$SNAPSHOT"
    assert_success
    run grep -F 'ExecStart=/usr/local/sbin/server-maintenance' "$SERVICE"
    assert_success
    # The steps live in the sourced job logic now; no inline ExecStarts.
    run grep -F 'ExecStart=-' "$SERVICE"
    assert_failure
    # The prune must never touch named data volumes (in the job logic).
    run grep -F -- '--volumes' "$SERVICE"
    assert_failure
    run grep -F 'docker system prune -f' "$SNAPSHOT"
    assert_success
    run grep -F 'system prune --volumes' "$SNAPSHOT"
    assert_failure
    run grep -F 'server_maintenance' "$LAUNCHER"
    assert_success
    run grep -F 'OnCalendar=Sun 05:00' "$TIMER"
    assert_success
    run grep -F 'Persistent=true' "$TIMER"
    assert_success
    assert_stub_call '^sudo install -m 644 .* /usr/local/lib/ubuntu-setup-scripts/server-maintenance\.sh$'
    assert_stub_call '^sudo install -m 755 .* /usr/local/sbin/server-maintenance$'
    assert_stub_call '^sudo systemctl daemon-reload$'
    assert_stub_call '^sudo systemctl enable --now server-maintenance\.timer$'
}

@test "maintenance-timer bakes SERVER_MAINTENANCE_CALENDAR from the extras file" {
    printf 'SERVER_MAINTENANCE_CALENDAR="Mon 03:00"\n' >"$EXTRAS"
    run bash "$MAINT_SCRIPT"
    assert_success
    run grep -F 'OnCalendar=Mon 03:00' "$TIMER"
    assert_success
}

@test "maintenance-timer re-run keeps the launcher and units but refreshes the snapshot" {
    run bash "$MAINT_SCRIPT"
    assert_success
    run bash "$MAINT_SCRIPT"
    assert_success
    if [[ "$(grep -c '^sudo install -m 755 ' "$STUB_CALL_LOG")" != 1 ]]; then
        fail "the launcher was written more than once"
    fi
    if [[ "$(grep -c '^sudo tee /etc/systemd/system/server-maintenance' "$STUB_CALL_LOG")" != 2 ]]; then
        fail "unit files were rewritten on the second run"
    fi
    # The snapshot is an owned artifact: refreshed on every run so repo
    # fixes land at provisioning time.
    if [[ "$(grep -c '^sudo install -m 644 ' "$STUB_CALL_LOG")" != 2 ]]; then
        fail "the job snapshot was not refreshed on the second run"
    fi
}

@test "maintenance-timer migrates the pre-launcher unit with inline ExecStarts" {
    sudo tee "$SERVICE" >/dev/null <<'EOF'
[Unit]
Description=Weekly server maintenance: apt cleanup and docker prune (issue #113)

[Service]
Type=oneshot
ExecStart=-/usr/bin/apt-get autoremove --purge -y
ExecStart=-/usr/bin/apt-get autoclean
ExecStart=-/usr/bin/docker system prune -f
EOF

    run bash "$MAINT_SCRIPT"
    assert_success
    run grep -F 'ExecStart=/usr/local/sbin/server-maintenance' "$SERVICE"
    assert_success
    run grep -F 'ExecStart=-' "$SERVICE"
    assert_failure
}

@test "maintenance-timer leaves an admin-edited service alone" {
    run bash "$MAINT_SCRIPT"
    assert_success
    printf '# admin edit\n' >>"$SERVICE"

    run bash "$MAINT_SCRIPT"
    assert_success
    assert_file_contains "$SERVICE" '# admin edit'
}

@test "launcher runs the best-effort steps from the snapshot" {
    make_docker_stub
    run bash "$MAINT_SCRIPT"
    assert_success
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_JOBS_LIB_DIR="$LOGIC_DIR" bash "$LAUNCHER"
    assert_success
    assert_stub_call '^apt-get autoremove --purge -y$'
    assert_stub_call '^apt-get autoclean$'
    assert_stub_call '^docker system prune -f$'
}

@test "launcher keeps going when a step fails" {
    make_docker_stub
    run bash "$MAINT_SCRIPT"
    assert_success
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        SERVER_JOBS_LIB_DIR="$LOGIC_DIR" APT_GET_FAIL=1 bash "$LAUNCHER"
    assert_success
    assert_stub_call '^apt-get autoclean$'
    assert_stub_call '^docker system prune -f$'
}
