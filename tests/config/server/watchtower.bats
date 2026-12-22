#!/usr/bin/env bats
# Unit tests for src/scripts/config/server/watchtower.sh against a
# stateful docker stub (issue #113): the persistent container from before
# the launcher pattern is retired, and the update runs as a systemd user
# timer over a thin launcher (issue #138).
# shellcheck disable=SC2030,SC2031

setup() {
    load ../../helpers/setup
    common_setup
    # Point XDG paths into the sandbox so the leaf never touches the real
    # ~/.config (the parent shell may export an absolute XDG_CONFIG_HOME).
    export XDG_CONFIG_HOME="$HOME/.config"
    WATCH_SCRIPT="$REAL_SCRIPTS_DIR/config/server/watchtower.sh"
    REAL_LIB="$REAL_SCRIPTS_DIR/lib/watchtower.sh"
    UNITS_DIR="$HOME/.config/systemd/user"
    SERVICE="$UNITS_DIR/watchtower.service"
    TIMER="$UNITS_DIR/watchtower.timer"
    LAUNCHER="$HOME/.local/bin/watchtower-run"
    CONTAINERS="$SANDBOX/containers"
    export DOCKER_STUB_CONTAINERS="$CONTAINERS"
    make_docker_stub
    mkdir -p "$SANDBOX/setup-root/src/scripts/lib"
    cp "$REAL_LIB" "$SANDBOX/setup-root/src/scripts/lib/"
}

teardown() {
    common_teardown
}

# Stateful docker stub: `info` honors DOCKER_STUB_INFO_RC, `ps -a` lists
# the containers file, and `rm -f X` removes X from it so the container
# retirement is observable without a daemon.
make_docker_stub() {
    mkdir -p "$SANDBOX/bin"
    cat >"$SANDBOX/bin/docker" <<'STUB'
#!/bin/bash
echo "docker $*" >>"${STUB_CALL_LOG:-/dev/null}"
containers_file="${DOCKER_STUB_CONTAINERS:-/dev/null}"
if [[ "$1" == "info" ]]; then
    exit "${DOCKER_STUB_INFO_RC:-0}"
fi
if [[ "$1 $2 $3" == "ps -a --format" ]]; then
    cat "$containers_file" 2>/dev/null
    exit 0
fi
if [[ "$1 $2" == "rm -f" ]]; then
    grep -vx "$3" "$containers_file" >"$containers_file.tmp" 2>/dev/null
    mv "$containers_file.tmp" "$containers_file" 2>/dev/null
    exit 0
fi
exit 0
STUB
    chmod +x "$SANDBOX/bin/docker"
}

@test "watchtower skips cleanly when docker is not on PATH" {
    local toolbox="$SANDBOX/toolbox"
    mkdir -p "$toolbox"
    ln -s "$(command -v bash)" "$toolbox/bash"
    run env PATH="$toolbox" bash "$WATCH_SCRIPT"
    assert_success
    refute_stub_call 'docker '
    assert_file_not_exists "$SERVICE"
}

@test "watchtower skips cleanly when the docker daemon is unreachable" {
    export DOCKER_STUB_INFO_RC=1
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" bash "$WATCH_SCRIPT"
    assert_success
    assert_stub_call '^docker info$'
    refute_stub_call '^docker rm -f'
    assert_file_not_exists "$SERVICE"
}

@test "watchtower retires the pre-launcher persistent container" {
    printf 'watchtower\napp\n' >"$CONTAINERS"
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    assert_stub_call '^docker rm -f watchtower$'
    run grep -qx watchtower "$CONTAINERS"
    assert_failure
    run grep -qx app "$CONTAINERS"
    assert_success
    refute_stub_call '^docker run'
}

@test "watchtower writes the launcher, user units, and enables the timer" {
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    assert_file_exists "$SERVICE"
    assert_file_exists "$TIMER"
    assert_file_exists "$LAUNCHER"
    run test -x "$LAUNCHER"
    assert_success
    run grep -F 'Type=oneshot' "$SERVICE"
    assert_success
    run grep -F 'ExecStart=%h/.local/bin/watchtower-run' "$SERVICE"
    assert_success
    run grep -F 'OnCalendar=Sun 03:15' "$TIMER"
    assert_success
    run grep -F 'Persistent=true' "$TIMER"
    assert_success
    run grep -F 'WantedBy=timers.target' "$TIMER"
    assert_success
    # The launcher runs the repo's update pass with the baked repo root.
    # The needle strings stay literal ($SETUP_ROOT expands at runtime).
    run grep -F "SETUP_ROOT=\"$SANDBOX/setup-root\"" "$LAUNCHER"
    assert_success
    # shellcheck disable=SC2016  # literal launcher content, not expansion
    run grep -F '"$SETUP_ROOT/src/scripts/lib/watchtower.sh"' "$LAUNCHER"
    assert_success
    # shellcheck disable=SC2016  # literal launcher content, not expansion
    run grep -F 'watchtower_run_once "$@"' "$LAUNCHER"
    assert_success
    # The fallback path survives a moved or re-cloned provisioning repo.
    # shellcheck disable=SC2016  # literal launcher content, not expansion
    run grep -F '$HOME/Projects/ubuntu-setup-scripts' "$LAUNCHER"
    assert_success
    assert_stub_call '^systemctl --user daemon-reload$'
    assert_stub_call '^systemctl --user enable --now watchtower\.timer$'
    refute_stub_call '^docker run'
}

@test "watchtower honors SERVER_WATCHTOWER_CALENDAR from the extras file" {
    printf 'SERVER_WATCHTOWER_CALENDAR="Sat 09:00"\n' >"$HOME/.server-extras"
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    run grep -F 'OnCalendar=Sat 09:00' "$TIMER"
    assert_success
}

@test "watchtower warns on the retired cron-format schedule knob" {
    printf 'SERVER_WATCHTOWER_SCHEDULE="0 15 3 * * 0"\n' >"$HOME/.server-extras"
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    assert_output --partial 'SERVER_WATCHTOWER_SCHEDULE is no longer used'
    # Provisioning still converges, on the default calendar.
    run grep -F 'OnCalendar=Sun 03:15' "$TIMER"
    assert_success
}

@test "watchtower migrates a stale pre-knob launcher" {
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    # A launcher written before SERVER_WATCHTOWER_IMAGE was a runtime knob
    # lacks the extras-source marker: it is migrated once.
    # shellcheck disable=SC2016  # literal marker content, not expansion
    grep -vF '"$HOME/.server-extras"' "$LAUNCHER" >"$LAUNCHER.stale"
    mv "$LAUNCHER.stale" "$LAUNCHER"

    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    # shellcheck disable=SC2016  # literal marker content, not expansion
    run grep -F '"$HOME/.server-extras"' "$LAUNCHER"
    assert_success
    assert_file_contains "$LAUNCHER" "watchtower_run_once"
}

@test "watchtower re-run never rewrites existing files" {
    printf 'watchtower\n' >"$CONTAINERS"
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    printf '# admin edit\n' >>"$SERVICE"
    printf '# admin edit\n' >>"$TIMER"
    printf '# admin edit\n' >>"$LAUNCHER"

    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    assert_file_contains "$SERVICE" '# admin edit'
    assert_file_contains "$TIMER" '# admin edit'
    assert_file_contains "$LAUNCHER" '# admin edit'
    # The container retirement only has something to retire on the first run.
    if [[ "$(grep -c '^docker rm -f' "$STUB_CALL_LOG")" != 1 ]]; then
        fail "the container retirement ran more than once"
    fi
}

@test "launcher runs one watchtower pass from the repo" {
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$LAUNCHER"
    assert_success
    assert_stub_call '^docker run --rm --pull always -v /var/run/docker\.sock:/var/run/docker\.sock ghcr\.io/nicholas-fedor/watchtower:latest --cleanup --run-once$'
}

@test "launcher honors SERVER_WATCHTOWER_IMAGE from the extras file" {
    printf 'SERVER_WATCHTOWER_IMAGE="ghcr.io/nicholas-fedor/watchtower:1.25.1"\n' >"$HOME/.server-extras"
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$LAUNCHER"
    assert_success
    assert_stub_call '^docker run --rm --pull always -v /var/run/docker\.sock:/var/run/docker\.sock ghcr\.io/nicholas-fedor/watchtower:1\.25\.1 --cleanup --run-once$'
}

@test "launcher skips cleanly when the docker daemon is unreachable" {
    SETUP_REPO_ROOT="$SANDBOX/setup-root" \
        run env PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$WATCH_SCRIPT"
    assert_success
    DOCKER_STUB_INFO_RC=1 run env \
        PATH="$SANDBOX/bin:$TESTS_DIR/stubs:/usr/bin:/bin" \
        bash "$LAUNCHER"
    assert_success
    assert_output --partial 'docker daemon unreachable'
    refute_stub_call '^docker run'
}
