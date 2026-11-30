#!/usr/bin/env bash
#
# snapshots.sh - a restic repository's snapshots: how long since the last,
# for each host, and what the last backup did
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
# Lists the snapshots of the restic repository RESTIC_REPOSITORY (a folder,
# sftp:, rest:, s3: and the rest restic reaches), with its password in
# RESTIC_PASSWORD, and reports whether it answers, its snapshots and hosts,
# how long since the last snapshot of all and of each host, and what the
# last backup did: how long it took, the files and bytes it read, the files
# new and changed, and the data it added.
#
# A backup that fails or is cut short makes no snapshot: the time since the
# last one is what says backups have stopped.
#
# It reads without a lock (--no-lock), so it never waits on a backup, nor
# holds up a prune; it changes nothing. The password stays in the
# environment, and anything else the repository's place needs
# (RESTIC_REST_USERNAME and RESTIC_REST_PASSWORD, AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY, ...) is given the same way, by the job.
# RESTIC_BIN names restic, when it is not on the PATH.
#
# Metrics:
#   up                          1 when the repository answers, else 0, tagged
#                               reason=<unreachable, missing (no repository
#                               there), or unset: no RESTIC_REPOSITORY>
#   info                        always 1, tagged restic=<this restic's
#                               version>
#   snapshots                   snapshots in the repository
#   hosts                       hosts with snapshots in it
#   last_snapshot_seconds       since the last snapshot, of any host
#   last_duration_seconds       how long the last backup took (restic 0.17 on)
#   last_files                  files the last backup read (0.17 on)
#   last_bytes                  bytes it read (0.17 on)
#   last_files_new              files it found new (0.17 on)
#   last_files_changed          files it found changed (0.17 on)
#   last_added_bytes            data it added to the repository (0.17 on)
#   host_snapshots              snapshots of each host, tagged host=<it>
#   host_last_snapshot_seconds  since each host's last snapshot, tagged
#                               host=<it>
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric info 1 restic=0.20.0
#   metric snapshots 42
#   metric last_snapshot_seconds 3120
#   metric last_added_bytes 18320
#   metric host_last_snapshot_seconds 172800 host=web02
#
# Reading the results (starting points: tune them to your schedule):
#   Healthy  host_last_snapshot_seconds under each host's interval (daily:
#            26 hours); last_files and last_bytes steady from day to day;
#            last_added_bytes small beside last_bytes.
#   Watch    a host past its interval; last_duration_seconds growing;
#            last_added_bytes jumping: something large and new, or not
#            excluded.
#   Act      up 0; a host past twice its interval: its backups have stopped
#            (failed, cut short, or not run); last_files near 0: the source
#            is empty or not mounted; hosts falling: a machine no longer
#            backs up here.
#
# When the repository cannot be reached, or is not there, it prints up 0 and
# succeeds: that is a reading.
#
# Requires: bash, awk, restic (0.16 on; 0.17 on for the last backup's
#   figures)
# Exit code: 0 on success, or when the repository cannot be reached or is
#   not there (up 0); 1 if restic is missing, the password is wrong, or the
#   repository's place refuses the login, and restic says why
#
# Example (vigil.config):
#   [job.restic_snapshots]
#   file        = packs/restic/snapshots.sh
#   metric_name = restic
#   cron        = 7/15 * * * *
#   env         = RESTIC_REPOSITORY=sftp:backup@nas:/srv/restic/web
#   secret      = RESTIC_PASSWORD=secret:RESTIC_PASSWORD

job=snapshots
set -u

restic=${RESTIC_BIN:-restic}
command -v "$restic" > /dev/null 2>&1 || { echo "$job: $restic not found: install restic (packs/restic/README.md), or name it in RESTIC_BIN" >&2; exit 1; }
if [ -z "${RESTIC_REPOSITORY-}" ] && [ -z "${RESTIC_REPOSITORY_FILE-}" ]; then
    echo "metric up 0 reason=unset"
    echo "$job: RESTIC_REPOSITORY is not set: the repository, in the job's env line" >&2
    exit 0
fi
# Restic asks for nothing: it fails at once when it needs an answer.
export RESTIC_PROGRESS_FPS=0
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-restic.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# rr <out> <restic args...>: restic, reading without a lock (--no-lock), so
# it never waits on a backup nor holds up a prune; its output in
# $work/<out>. Returns when it worked. A repository that cannot be reached,
# or is not there, is a reading: up 0, and the run ends. Anything else fails
# the run, with restic's own words.
rr() {
    local out=$1 pid rc msg
    shift
    "$restic" --no-lock "$@" < /dev/null > "$work/$out" 2> "$work/err" &
    pid=$!
    # Restic retries a connection that failed for minutes: once it says it
    # is retrying one, that is the answer.
    while kill -0 "$pid" 2> /dev/null; do
        if grep -qiE 'retrying after .*(connection refused|no such host|i/o timeout|no route to host|network is unreachable|connection reset|handshake timeout|server misbehaving)' "$work/err"; then
            kill "$pid" 2> /dev/null
            wait "$pid" 2> /dev/null
            echo "metric up 0 reason=unreachable"
            echo "$job: cannot reach the repository: $(grep -iE 'retrying after' "$work/err" | head -n 1 | sed 's/.*retrying after [^:]*: //')" >&2
            exit 0
        fi
        sleep 0.2
    done
    wait "$pid"
    rc=$?
    [ "$rc" -eq 0 ] && return 0
    # Its last word: with --json, a JSON line from 0.17 on; before that,
    # its lines from the last "Fatal:" on; else its last line.
    msg=$(grep -v '^[[:space:]]*$' "$work/err" | tail -n 1)
    case $msg in
        *'"message":"'*) msg=$(printf '%s' "$msg" | sed 's/.*"message":"\(.*\)"}[[:space:]]*$/\1/; s/\\n/ /g; s/\\"/"/g; s/\\u003c/</g; s/\\u003e/>/g; s/\\u0026/\&/g') ;;
        *) grep -q '^Fatal:' "$work/err" && msg=$(awk '/^Fatal:/ { m = "" } /^Fatal:/, 0 { if (NF) m = m (m == "" ? "" : " ") $0 } END { print m }' "$work/err") ;;
    esac
    # 10: there is no repository there (0.17 on; the words before that).
    if [ "$rc" -eq 10 ] || grep -q 'repository does not exist\|Is there a repository at the following location' "$work/err"; then
        echo "metric up 0 reason=missing"
        echo "$job: $msg" >&2
        exit 0
    fi
    # 12: the password is wrong (0.17 on).
    if [ "$rc" -eq 12 ] || grep -q 'wrong password or no key found' "$work/err"; then
        echo "$job: restic $1: the password is wrong (RESTIC_PASSWORD): $msg" >&2
        exit 1
    fi
    echo "$job: restic $1 failed (exit $rc): $msg" >&2
    exit 1
}

# epoch: awk's function from an RFC 3339 time (restic's, to the nanosecond,
# with Z or an offset) to seconds since 1970, in any awk.
epoch='
function epoch(s,    y, mo, d, h, mi, se, rest, frac, off, days) {
    y = substr(s, 1, 4) + 0; mo = substr(s, 6, 2) + 0; d = substr(s, 9, 2) + 0
    h = substr(s, 12, 2) + 0; mi = substr(s, 15, 2) + 0; se = substr(s, 18, 2) + 0
    rest = substr(s, 20); frac = 0; off = 0
    if (match(rest, /^\.[0-9]+/)) { frac = ("0" substr(rest, 1, RLENGTH)) + 0; rest = substr(rest, RLENGTH + 1) }
    if (rest ~ /^[+-][0-9][0-9]:[0-9][0-9]/) off = (substr(rest, 1, 1) == "-" ? -1 : 1) * (substr(rest, 2, 2) * 3600 + substr(rest, 5, 2) * 60)
    if (mo <= 2) { y--; mo += 12 }
    days = 365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (mo - 3) + 2) / 5) + d - 719469
    return days * 86400 + h * 3600 + mi * 60 + se + frac - off
}'

rr version version
ver=$(awk '{ print $2; exit }' "$work/version")
rr snapshots snapshots --json
awk -v now="$(date +%s)" -v ver="$ver" "$epoch"'
    function tag(x) { gsub(/[^A-Za-z0-9_.-]/, "_", x); return x == "" ? "unknown" : x }
    function str(r, k) { return match(r, "\"" k "\":\"[^\"]*\"") ? substr(r, RSTART + length(k) + 4, RLENGTH - length(k) - 5) : "" }
    function int_of(r, k) { return match(r, "\"" k "\":[0-9]+") ? substr(r, RSTART + length(k) + 3, RLENGTH - length(k) - 3) : "" }
    function put(name, r, k,    v) { v = int_of(r, k); if (v != "") print "metric " name " " v }
    { all = all $0 }
    END {
        # Each snapshot starts with its time: restic writes them so.
        n = split(all, recs, /\{"time":/)
        count = 0; hosts = 0; newest = ""
        for (i = 2; i <= n; i++) {
            r = "\"time\":" recs[i]
            e = epoch(str(r, "time"))
            h = str(r, "hostname")
            count++
            if (!(h in hc)) { hosts++; hc[h] = 0 }
            hc[h]++
            if (!(h in hl) || e > hl[h]) hl[h] = e
            if (newest == "" || e > newest) { newest = e; last = r }
        }
        print "metric up 1"
        print "metric info 1 restic=" tag(ver)
        print "metric snapshots " count
        print "metric hosts " hosts
        if (count == 0) exit
        printf "metric last_snapshot_seconds %d\n", now - newest
        # The last backup, from its summary (restic 0.17 on).
        if (str(last, "backup_start") != "" && str(last, "backup_end") != "") {
            printf "metric last_duration_seconds %.1f\n", epoch(str(last, "backup_end")) - epoch(str(last, "backup_start"))
            put("last_files", last, "total_files_processed")
            put("last_bytes", last, "total_bytes_processed")
            put("last_files_new", last, "files_new")
            put("last_files_changed", last, "files_changed")
            put("last_added_bytes", last, "data_added")
        }
        for (h in hc) {
            print "metric host_snapshots " hc[h] " host=" tag(h)
            printf "metric host_last_snapshot_seconds %d host=%s\n", now - hl[h], tag(h)
        }
    }' "$work/snapshots"
