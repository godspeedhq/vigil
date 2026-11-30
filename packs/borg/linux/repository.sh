#!/usr/bin/env bash
#
# repository.sh - a Borg repository on this machine, from its files: locked
# or not and for how long, since its last commit, its size against its
# quota, and the space left under it
#
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Reports, for the Borg repository in the folder BORG_REPO_PATH on this
# machine (a backup server's, or a disk the backups write to): whether it
# is locked, and for how long; how long since its last commit (a backup, a
# prune or a compaction); its size on disk, against its storage quota when
# it has one; whether it is append-only; and the file system under it.
#
# A lock held for hours is a backup still running, or one that died and left
# it: Borg clears a lock left by a process of its own host that has gone,
# but not one from another host (a container, a machine sharing the disk),
# and every backup after it fails ("Failed to create/acquire the lock").
#
# It needs no passphrase and runs no borg: it reads the repository's
# folder (its config, the lock, the index file's time, the size of its
# data), so the account Vigil runs as needs to read it (packs/borg/README.md
# says how). It changes nothing.
#
# Metrics:
#   up                    1 when BORG_REPO_PATH holds a Borg repository,
#                         else 0, tagged reason=<missing, or unset: no
#                         BORG_REPO_PATH>
#   locked                1 when it is locked (a backup, prune, compact or
#                         check running, or one that died)
#   lock_seconds          since the lock was taken (0 when there is none)
#   last_commit_seconds   since its last commit
#   append_only           1 when it is append-only
#   disk_bytes            its size on disk (its data)
#   quota_bytes           its storage quota (0: none)
#   quota_used_pct        its size, of its quota (when it has one)
#   filesystem_used_pct   the file system under it, used
#   filesystem_free_bytes free on it
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric locked 1
#   metric lock_seconds 7400
#   metric last_commit_seconds 7460
#   metric append_only 0
#   metric disk_bytes 31551488
#   metric quota_bytes 0
#   metric filesystem_used_pct 31.20
#   metric filesystem_free_bytes 81604710400
#
# Reading the results (starting points: tune them to your schedule):
#   Healthy  locked 0 between backups, locked 1 while they run, for about
#            as long as they take; last_commit_seconds under your schedule's
#            interval; filesystem_used_pct below 80.
#   Watch    lock_seconds past your longest backup; quota_used_pct past 80;
#            filesystem_used_pct past 80.
#   Act      lock_seconds for hours with no backup running: a stale lock,
#            and every backup fails until it is broken (borg break-lock,
#            once you are sure nothing runs); quota_used_pct near 100 or
#            filesystem_free_bytes near 0: backups fail; last_commit_seconds
#            past twice your interval.
#
# Requires: bash, awk, du, df, stat
# Exit code: 0, whatever it reads, and when the folder holds no repository,
#   or BORG_REPO_PATH is not set (up 0); 1 when the folder cannot be read
#   (it says why)
#
# Example (vigil.config):
#   [job.borg_repository]
#   file        = packs/borg/repository.sh
#   metric_name = borg.repository
#   cron        = 2/5 * * * *
#   env         = BORG_REPO_PATH=/srv/borg/web01

set -u

job=repository
repo=${BORG_REPO_PATH-}
if [ -z "$repo" ]; then
    echo "metric up 0 reason=unset"
    echo "$job: BORG_REPO_PATH is not set: the repository's folder on this machine, in its env line" >&2
    exit 0
fi
repo=${repo%/}
now=$(date +%s)

# mtime <file>: its time, in seconds (GNU stat, then BSD's).
mtime() { stat -c %Y "$1" 2> /dev/null || stat -f %m "$1" 2> /dev/null; }

if [ ! -e "$repo/config" ]; then
    if [ -d "$repo" ] && [ ! -x "$repo" ]; then
        echo "$job: $repo cannot be read by $(id -un): give it read access (packs/borg/README.md)" >&2
        exit 1
    fi
    echo "metric up 0 reason=missing"
    echo "$job: $repo holds no Borg repository (no config)" >&2
    exit 0
fi
[ -r "$repo/config" ] || { echo "$job: $repo/config cannot be read by $(id -un): give it read access (packs/borg/README.md)" >&2; exit 1; }
grep -q '^\[repository\]' "$repo/config" || { echo "metric up 0 reason=missing"; echo "$job: $repo/config is not a Borg repository's" >&2; exit 0; }
echo "metric up 1"

if [ -d "$repo/lock.exclusive" ]; then
    t=$(mtime "$repo/lock.exclusive")
    echo "metric locked 1"
    echo "metric lock_seconds $((now - ${t:-$now}))"
else
    echo "metric locked 0"
    echo "metric lock_seconds 0"
fi

# The index file is written at each commit: index.<transaction>.
newest=0
for f in "$repo"/index.*; do
    [ -e "$f" ] || continue
    t=$(mtime "$f")
    [ -n "$t" ] && [ "$t" -gt "$newest" ] && newest=$t
done
[ "$newest" -gt 0 ] && echo "metric last_commit_seconds $((now - newest))"

conf() { awk -F' *= *' -v k="$1" '$1 == k { print $2; exit }' "$repo/config"; }
ao=$(conf append_only)
quota=$(conf storage_quota)
case $quota in '' | *[!0-9]*) quota=0 ;; esac
echo "metric append_only $([ "$ao" = 1 ] && echo 1 || echo 0)"

# du fails when any of it cannot be read: a part counted is no size.
kb=''
if du=$(du -sk "$repo/data" 2> /dev/null); then kb=${du%%[!0-9]*}; fi
if [ -n "$kb" ]; then
    echo "metric disk_bytes $((kb * 1024))"
else
    echo "$job: $repo/data cannot be read by $(id -un): its size is not read (packs/borg/README.md)" >&2
fi
echo "metric quota_bytes $quota"
if [ "$quota" -gt 0 ] && [ -n "$kb" ]; then
    awk -v u="$((kb * 1024))" -v q="$quota" 'BEGIN { printf "metric quota_used_pct %.2f\n", 100 * u / q }'
fi
df -Pk "$repo" 2> /dev/null | awk 'NR == 2 {
    used = $3; avail = $4
    if (used + avail > 0) printf "metric filesystem_used_pct %.2f\n", 100 * used / (used + avail)
    printf "metric filesystem_free_bytes %.0f\n", avail * 1024
}'
exit 0
