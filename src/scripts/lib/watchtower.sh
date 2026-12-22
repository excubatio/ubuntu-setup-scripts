#!/bin/bash

# Watchtower update job logic (sourced; run from ~/.local/bin/watchtower-
# run, a thin launcher provisioned by config/server/watchtower.sh — the
# logic lives here so fixes flow with the repo instead of freezing inside
# a long-lived container; issues #113 and #138). One run-once pass per
# timer fire: updates running containers to their tags' current state and
# removes the replaced images (--cleanup). The image is re-pulled on
# every run on purpose: its job is following moving tags. Opt a container
# out with the com.centurylinklabs.watchtower.enable=false label.
# Standalone: the launcher sources this file and nothing else, so it must
# not source other repo files.

watchtower_run_once() {
    if ! docker info >/dev/null 2>&1; then
        echo "watchtower: docker daemon unreachable; skipping" >&2
        return 0
    fi
    docker run --rm --pull always \
        -v /var/run/docker.sock:/var/run/docker.sock \
        containrrr/watchtower:latest \
        --cleanup --run-once
}
