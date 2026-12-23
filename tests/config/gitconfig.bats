#!/usr/bin/env bats
# Unit tests for src/scripts/config/dev/gitconfig.sh: the machine-local
# gitconfig split — the GNOME-gated libsecret helper, the gh per-URL
# GitHub/Gist credentials (issue #141), the signing-key placeholder with
# enable-if-signs semantics, and the hooks-path default.
# shellcheck disable=SC2030,SC2031

setup() {
    load ../helpers/setup
    common_setup
    GITCONFIG_SCRIPT="$REAL_SCRIPTS_DIR/config/dev/gitconfig.sh"
    LOCAL_CONFIG="$HOME/.gitconfig.local"
    # Mirror the deployed shape: the shared ~/.gitconfig (a symlink into
    # the dotfiles clone in production) includes the machine-local file,
    # so `git config --global --includes` reads resolve through the same
    # chain. GIT_CONFIG_GLOBAL would replace ~/.gitconfig and break the
    # include chain, so it is unset for these tests.
    printf '[include]\n\tpath = ~/.gitconfig.local\n' >"$HOME/.gitconfig"
    unset GIT_CONFIG_GLOBAL
    mkdir -p "$SANDBOX/bin"
    # loginctl stub that lists no sessions: gnome_session_active then
    # depends only on the session env vars each test controls.
    printf '#!/bin/bash\nexit 0\n' >"$SANDBOX/bin/loginctl"
    chmod +x "$SANDBOX/bin/loginctl"
}

teardown() {
    common_teardown
}

# A gh stub whose `auth status` exits with $1 (0 = authenticated). An
# unauthenticated stub covers the "gh absent" branch too: the script only
# branches on `command -v gh && gh auth status`.
make_gh() {
    printf '#!/bin/bash\nexit %s\n' "$1" >"$SANDBOX/bin/gh"
    chmod +x "$SANDBOX/bin/gh"
}

# A gpg stub whose clearsign exits with $1 (2 = no such secret key, 0 =
# signs fine). The shared tests/stubs gpg always succeeds, so tests that
# exercise the enable-if-signs branch must set this explicitly.
make_gpg() {
    printf '#!/bin/bash\nexit %s\n' "$1" >"$SANDBOX/bin/gpg"
    chmod +x "$SANDBOX/bin/gpg"
}

# Run the script with the sandbox stubs shadowing the real PATH.
run_gitconfig() {
    run env PATH="$SANDBOX/bin:$PATH" bash "$GITCONFIG_SCRIPT"
}

# Session signals hidden: gnome_session_active must report false.
hide_session() {
    unset XDG_CURRENT_DESKTOP DESKTOP_SESSION GNOME_SHELL_SESSION_MODE
}

# Env-var signal is enough for gnome_session_active.
fake_gnome_session() {
    export XDG_CURRENT_DESKTOP='ubuntu:GNOME'
    unset DESKTOP_SESSION GNOME_SHELL_SESSION_MODE
}

@test "gitconfig seeds a fresh machine-local file with hooks and placeholder signing" {
    hide_session
    make_gh 1
    make_gpg 2
    run_gitconfig
    assert_success
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get core.hooksPath)" "$HOME/.config/githooks"
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get user.signingkey)" "PLACEHOLDER_SIGNING_KEY"
    # No working signing key, so signing must stay off.
    run git config -f "$LOCAL_CONFIG" --get commit.gpgsign
    assert_failure
}

@test "gitconfig leaves every credential URL untouched when headless without gh auth" {
    hide_session
    make_gh 1
    run_gitconfig
    assert_success
    run git config -f "$LOCAL_CONFIG" --get-regexp '^credential\.'
    assert_failure
}

@test "gitconfig writes the keyring helper only with a GNOME session" {
    hide_session
    make_gh 1
    run_gitconfig
    assert_success
    run git config -f "$LOCAL_CONFIG" --get credential.helper
    assert_failure

    fake_gnome_session
    # libsecret lives in the git package; skip where the host lacks it.
    helper="/usr/share/doc/git/contrib/credential/libsecret/git-credential-libsecret"
    if [[ ! -x "$helper" ]]; then
        skip 'libsecret helper not present on this host'
    fi
    run_gitconfig
    assert_success
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get credential.helper)" "$helper"
}

@test "gitconfig serves github.com and gist.github.com through gh when authenticated" {
    hide_session
    make_gh 0
    run_gitconfig
    assert_success
    for url in https://github.com https://gist.github.com; do
        run git config -f "$LOCAL_CONFIG" --get-all "credential.$url.helper"
        assert_success
        assert_output "$(printf '\n!%s auth git-credential' "$SANDBOX/bin/gh")"
        assert_equal "$(git config -f "$LOCAL_CONFIG" --get "credential.$url.useHttpPath")" "true"
    done
}

@test "gitconfig keeps the keyring helper and gh override side by side on a desktop" {
    helper="/usr/share/doc/git/contrib/credential/libsecret/git-credential-libsecret"
    if [[ ! -x "$helper" ]]; then
        skip 'libsecret helper not present on this host'
    fi
    fake_gnome_session
    make_gh 0
    run_gitconfig
    assert_success
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get credential.helper)" "$helper"
    run git config -f "$LOCAL_CONFIG" --get-all credential.https://github.com.helper
    assert_output --partial 'gh auth git-credential'
}

@test "gitconfig keeps an existing gh override when gh is not authenticated" {
    hide_session
    printf '[credential "https://github.com"]\n\thelper = \n\thelper = !/usr/bin/gh auth git-credential\n' \
        >"$LOCAL_CONFIG"
    make_gh 1
    run_gitconfig
    assert_success
    run git config -f "$LOCAL_CONFIG" --get-all credential.https://github.com.helper
    assert_success
    assert_output --partial 'gh auth git-credential'
}

@test "gitconfig preserves a configured signing key across re-runs" {
    hide_session
    printf '[user]\n\tsigningkey = ABCD1234\n[commit]\n\tgpgsign = true\n' >"$LOCAL_CONFIG"
    make_gh 1
    make_gpg 2
    run_gitconfig
    assert_success
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get user.signingkey)" "ABCD1234"
    # The key cannot sign (no such key), so signing must end up disabled.
    run git config -f "$LOCAL_CONFIG" --get commit.gpgsign
    assert_failure
}

@test "gitconfig enables signing when the configured key can sign" {
    hide_session
    printf '[user]\n\tsigningkey = ABCD1234\n' >"$LOCAL_CONFIG"
    make_gh 1
    make_gpg 0
    run_gitconfig
    assert_success
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get commit.gpgsign)" "true"
}

@test "gitconfig is idempotent across re-runs" {
    hide_session
    make_gh 0
    git config -f "$LOCAL_CONFIG" core.hooksPath "$SANDBOX/custom-hooks"
    run_gitconfig
    assert_success
    run_gitconfig
    assert_success
    # "Only set if unset": a configured hooks path is never clobbered.
    assert_equal "$(git config -f "$LOCAL_CONFIG" --get core.hooksPath)" "$SANDBOX/custom-hooks"
    # The helper reset + gh pair converges to exactly two values per URL:
    # an empty reset line, then the gh helper.
    run git config -f "$LOCAL_CONFIG" --get-all credential.https://github.com.helper
    assert_output "$(printf '\n!%s auth git-credential' "$SANDBOX/bin/gh")"
    run git config -f "$LOCAL_CONFIG" --get-all credential.https://gist.github.com.helper
    assert_output "$(printf '\n!%s auth git-credential' "$SANDBOX/bin/gh")"
}
