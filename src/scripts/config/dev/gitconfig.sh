#!/bin/bash

# Machine-local Git config. The shared ~/.gitconfig is a symlink into the
# dotfiles clone (manifest entry `link config/git/gitconfig ~/.gitconfig`),
# whose last section includes ~/.gitconfig.local — a missing include file
# is silently ignored by git. Per-machine values (signing key, commit.gpgsign,
# credential helpers, core.hooksPath) are written here with
# `git config -f ~/.gitconfig.local` so `git config --global` writes never
# dirty the clone. Shared values (user.email/user.name, http.postBuffer,
# pack.window, pull.rebase, init.defaultBranch) live in the tracked config,
# which must stay machine-neutral — no signing key, no commit.gpgsign, no
# credential configuration — because anything machine-specific there changes
# behavior on every machine that pulls the clone (issue #141).

# The include must resolve even on a first run before anything is written.
touch "$HOME/.gitconfig.local"

# Generic keyring helper — desktop machines only. libsecret persists
# credentials in the GNOME login keyring; a headless machine has no
# persistent collection, so anything stored there dies with the session
# (issue #141). Headless machines reach GitHub through the gh CLI helper
# below instead.
# shellcheck source=../../lib/gnome-session.sh
source "$(dirname "$0")/../../lib/gnome-session.sh"
if gnome_session_active; then
    credential_helper="/usr/share/doc/git/contrib/credential/libsecret/git-credential-libsecret"
    if [[ -x "$credential_helper" ]]; then
        git config -f "$HOME/.gitconfig.local" credential.helper "$credential_helper"
    fi
fi

# Shared Git pre-commit hook (symlinked by config/dotfiles.sh). The write
# goes to the local file; the read follows the include chain (--includes —
# `git config --global` does not follow include.path on its own), so "only
# set if unset" stays true across re-runs.
if ! git config --global --includes core.hooksPath >/dev/null 2>&1; then
    git config -f "$HOME/.gitconfig.local" core.hooksPath "$HOME/.config/githooks"
fi

# Placeholder signing key: a fresh GPG key is created per machine, so the
# real key ID must be set here (or via `git config -f ~/.gitconfig.local
# user.signingkey`) after provisioning. commit.gpgsign is only enabled when
# a matching key exists, otherwise signed commits would fail until the key
# is configured. The placeholder is written only when no key is configured,
# so config re-runs never clobber a per-machine key that already signs
# (validation also expects a non-empty user.signingkey).
if [[ -z "$(git config --global --includes --get user.signingkey 2>/dev/null)" ]]; then
    git config -f "$HOME/.gitconfig.local" user.signingkey PLACEHOLDER_SIGNING_KEY
fi
if echo test | gpg --batch --yes --clearsign -u "$(git config --global --includes --get user.signingkey)" >/dev/null 2>&1; then
    git config -f "$HOME/.gitconfig.local" commit.gpgsign true
else
    git config -f "$HOME/.gitconfig.local" --unset-all commit.gpgsign || true
fi

# GitHub and Gist credentials: the gh CLI's token store (~/.config/gh, mode
# 0600) is the durable provider for github.com and gist.github.com wherever
# gh is authenticated — headless machines included, where the keyring helper
# above is skipped entirely. Mirror `gh auth login`'s own per-URL
# configuration in the machine-local file: the empty-string helper resets
# the generic helper list for those two URLs only, and useHttpPath keeps
# distinct GitHub accounts distinct. Without an authenticated gh the URLs
# stay with the generic keyring helper, and any override already present in
# the local file is left alone (issue #141).
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh_bin="$(command -v gh)"
    for url in https://github.com https://gist.github.com; do
        git config -f "$HOME/.gitconfig.local" --replace-all "credential.$url.helper" ''
        git config -f "$HOME/.gitconfig.local" --add "credential.$url.helper" "!$gh_bin auth git-credential"
        git config -f "$HOME/.gitconfig.local" --replace-all "credential.$url.useHttpPath" true
    done
fi
