#!/bin/bash

# Watchtower update job logic (sourced; run from ~/.local/bin/watchtower-
# run, a thin launcher provisioned by config/server/watchtower.sh — the
# logic lives here so fixes flow with the repo instead of freezing inside
# a long-lived container; issues #113 and #138). One run-once pass per
# timer fire: updates running containers to their tags' current state and
# removes the replaced images (--cleanup). The image is re-pulled on
# every run on purpose: its job is following moving tags. The default
# image is the maintained nicholas-fedor fork — containrrr/watchtower is
# abandoned (1.7.1, 2023) and crashes against modern Docker daemons that
# dropped API < 1.40 (observed on the home server, Docker 29). Opt a
# container out with the com.centurylinklabs.watchtower.enable=false
# label. Standalone: the launcher sources this file and nothing else, so
# it must not source other repo files.

watchtower_run_once() {
    if ! docker info >/dev/null 2>&1; then
        echo "watchtower: docker daemon unreachable; skipping" >&2
        return 0
    fi
    local image="${SERVER_WATCHTOWER_IMAGE:-ghcr.io/nicholas-fedor/watchtower:latest}"
    docker run --rm --pull always \
        -v /var/run/docker.sock:/var/run/docker.sock \
        "$image" \
        --cleanup --run-once
}
