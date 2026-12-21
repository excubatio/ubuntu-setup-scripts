#!/bin/bash

# Machine-local Git config. The shared ~/.gitconfig is a symlink into the
# dotfiles clone (manifest entry `link config/git/gitconfig ~/.gitconfig`),
# whose last section includes ~/.gitconfig.local — a missing include file
# is silently ignored by git. Per-machine values (signing key, commit.gpgsign,
# credential helpers, core.hooksPath) are written here with
# `git config -f ~/.gitconfig.local` so `git config --global` writes never
# dirty the clone. Shared values (user.email/user.name, http.postBuffer,
# pack.window, pull.rebase, init.defaultBranch) live in the tracked config.

# The include must resolve even on a first run before anything is written.
touch "$HOME/.gitconfig.local"

credential_helper="/usr/share/doc/git/contrib/credential/libsecret/git-credential-libsecret"
if [[ -x "$credential_helper" ]]; then
    git config -f "$HOME/.gitconfig.local" credential.helper "$credential_helper"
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

# GitHub credentials: the libsecret helper configured above also serves
# github.com and gist.github.com, so one keyring credential covers every
# repo. Remove any legacy gh CLI override (gh's `auth login` writes a
# helper reset + useHttpPath that would bypass libsecret and leave machines
# prompting for a password once gh logs out). Missing keys are not fatal.
git config -f "$HOME/.gitconfig.local" --unset-all credential.https://github.com.helper 2>/dev/null || true
git config -f "$HOME/.gitconfig.local" --unset-all credential.https://github.com.useHttpPath 2>/dev/null || true
git config -f "$HOME/.gitconfig.local" --unset-all credential.https://gist.github.com.helper 2>/dev/null || true
git config -f "$HOME/.gitconfig.local" --unset-all credential.https://gist.github.com.useHttpPath 2>/dev/null || true
