#!/usr/bin/env bash
#
# stats.sh - a Borg repository's last complete archive: how long it took,
# its files and sizes, how near Borg's limit; and the repository's size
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
# Reports, for the last complete archive in the Borg repository at
# BORG_REPO (of those matching BORG_ARCHIVES_GLOB, when it is set), how long
# it took, its files, its size before and after compression, and the data
# it added (after deduplication); how near it came to Borg's limit on one
# archive's size; and the repository's own size: what it stores, against
# what its archives hold all together.
#
# It only reads: "borg list" and "borg info", with --bypass-lock, from a
# folder of its own (BORG_MONITOR_DIR). "borg info" keeps a cache there of
# the repository's chunks, as the backups do: the first run builds it (on a
# large repository that takes as long, and as much memory, as a backup's
# first run would), the next ones add only what is new. Hence once an hour.
# It needs the repository's passphrase (BORG_PASSPHRASE).
#
# Metrics:
#   up                          1 when the repository answered, else 0,
#                               tagged reason=<unreachable or missing>
#   last_duration_seconds       how long the last complete archive took
#   last_files                  its files
#   last_original_bytes         its size, before compression
#   last_compressed_bytes       after compression
#   last_deduplicated_bytes     the data it added to the repository
#   last_size_limit_pct         how near it came to Borg's limit on one
#                               archive (its item list's size)
#   repository_stored_bytes     what the repository stores: compressed, each
#                               chunk once
#   repository_original_bytes   what its archives hold, all together, before
#                               compression and deduplication
#   repository_chunks           its chunks, each counted once
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric last_duration_seconds 0.71
#   metric last_files 21
#   metric last_original_bytes 30400000
#   metric last_compressed_bytes 30410251
#   metric last_deduplicated_bytes 30406412
#   metric last_size_limit_pct 0
#   metric repository_stored_bytes 31424087
#   metric repository_original_bytes 31400000
#   metric repository_chunks 61
#
# Reading the results (starting points: tune them to your own):
#   Healthy  last_duration_seconds steady; last_deduplicated_bytes small
#            beside last_original_bytes (most data was there already).
#   Watch    last_deduplicated_bytes jumping: something new and large is
#            being backed up (or something that should be excluded);
#            last_duration_seconds growing towards your schedule's
#            interval; repository_stored_bytes against the space it has.
#   Act      last_size_limit_pct past 80: this archive's file list nears
#            Borg's limit (split the backup); last_files falling to near 0:
#            the backup reads an empty or unmounted source.
#
# Requires: bash, awk, borg 1.2 or 1.4 (and ssh, for a repository on another
#   machine)
# Exit code: 0, whatever it reads, and when the repository does not answer
#   (up 0); 1 when borg is missing, BORG_REPO is not set, the passphrase is
#   wrong, or borg fails otherwise (it says why)
#
# Example (vigil.config):
#   [job.borg_stats]
#   file        = packs/borg/stats.sh
#   metric_name = borg.stats
#   cron        = 23 * * * *
#   env         = BORG_REPO=ssh://backup@backup.example.com/./repos/web01
#   env         = BORG_RSH=ssh -i /etc/vigil/borg_monitor_key
#   secret      = BORG_PASSPHRASE=secret:BORG_PASSPHRASE

set -u

job=stats
borg=$(command -v borg) || { echo "$job: borg not found: install BorgBackup (1.2 or 1.4)" >&2; exit 1; }
[ -n "${BORG_REPO-}" ] || { echo "$job: BORG_REPO is not set: the repository to read, in its env line" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-borg.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

base=${BORG_MONITOR_DIR:-${HOME:-/tmp}/.cache/vigil-borg}
(umask 077 && mkdir -p "$base") || { echo "$job: cannot make $base (BORG_MONITOR_DIR)" >&2; exit 1; }
export BORG_BASE_DIR=$base
# An empty BORG_RSH (its env line left blank) would be an empty ssh command.
[ -n "${BORG_RSH-}" ] || unset BORG_RSH
export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes BORG_RELOCATED_REPO_ACCESS_IS_OK=no BORG_DISPLAY_PASSPHRASE=no

# run <file> <borg args...>: borg, its answer in $work/<file>. When the
# repository does not answer: "up 0", and exit 0. Any other failure but a
# wrong passphrase is tried once more, 10 seconds on: a read while a backup
# writes can, now and then, fail as it replays the backup's newest segments.
# Then exit 1, with borg's last word.
run() {
    local out=$1 rc try
    shift
    for try in 1 2; do
        "$borg" "$@" < /dev/null > "$work/$out" 2> "$work/err"
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        if grep -qiE 'connection (refused|closed|timed out|reset)|could not resolve|name or service not known|no route to host|network is unreachable|operation timed out|remote: ssh:|broken pipe' "$work/err"; then
            echo "metric up 0 reason=unreachable"
            exit 0
        fi
        if grep -q 'does not exist' "$work/err"; then
            echo "metric up 0 reason=missing"
            echo "$job: $(grep -m 1 'does not exist' "$work/err")" >&2
            exit 0
        fi
        grep -qi 'passphrase' "$work/err" && break
        [ "$try" = 1 ] && sleep 10
    done
    echo "$job: borg $1 failed (exit $rc): $(grep -v -e '^ *$' -e 'Replaying segments' "$work/err" | tail -n 1)" >&2
    exit 1
}

# The last complete archive: "borg info --last 1" would take a checkpoint.
set -- list --bypass-lock --consider-checkpoints --json
[ -n "${BORG_ARCHIVES_GLOB-}" ] && set -- "$@" --glob-archives "$BORG_ARCHIVES_GLOB"
run list "$@"
last=$(awk -F'"' '$2 == "name" { n = $4 } $2 == "time" { print substr($4, 1, 19) "\t" n }' "$work/list" |
    LC_ALL=C sort | awk -F'\t' '$2 !~ /\.checkpoint(\.[0-9]+)?$/ { n = $2 } END { print n }')
echo "metric up 1"
[ -n "$last" ] || exit 0
run info info --bypass-lock --json "::$last"
awk -F'[":,]+' '
    function num(s) { gsub(/[^0-9.eE+-]/, "", s); return s + 0 }
    function fmt(v,   s) {
        if (v == int(v)) return sprintf("%.0f", v)
        s = sprintf("%.6f", v); sub(/0+$/, "", s); sub(/\.$/, "", s); return s
    }
    /"duration":/          { d = num($3) }
    /"nfiles":/            { f = num($3) }
    /"original_size":/     { o = num($3) }
    /"compressed_size":/   { c = num($3) }
    /"deduplicated_size":/ { u = num($3) }
    /"max_archive_size":/  { m = num($3) }
    /"total_size":/        { ts = num($3) }
    /"unique_csize":/      { us = num($3) }
    /"total_unique_chunks":/ { tc = num($3) }
    END {
        print "metric last_duration_seconds " fmt(d)
        print "metric last_files " fmt(f)
        print "metric last_original_bytes " fmt(o)
        print "metric last_compressed_bytes " fmt(c)
        print "metric last_deduplicated_bytes " fmt(u)
        print "metric last_size_limit_pct " fmt(int(m * 10000 + 0.5) / 100)
        print "metric repository_stored_bytes " fmt(us)
        print "metric repository_original_bytes " fmt(ts)
        print "metric repository_chunks " fmt(tc)
    }
' "$work/info"
exit 0
