#!/bin/bash

# Weekly server maintenance job logic (sourced; run from the root-owned
# /usr/local/sbin/server-maintenance launcher, provisioned by
# config/server/maintenance-timer.sh as a thin launcher over a root-owned
# snapshot of this file — never from a user-writable path, because the
# systemd unit runs the launcher as root; issues #113 and #138). Every
# step is best-effort — one failure never blocks the rest, and a missing
# docker socket just logs and moves on (the pre-launcher unit carried a
# leading dash on each ExecStart; the launcher is a single process now,
# so the steps guard themselves). The prune intentionally omits
# --volumes so named data volumes are never touched. Standalone: the
# root-owned snapshot is copied alone, so this file must not source
# other repo files.

server_maintenance() {
    apt-get autoremove --purge -y || true
    apt-get autoclean || true
    docker system prune -f || true
}
