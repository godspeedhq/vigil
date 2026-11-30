#!/usr/bin/env bash
#
# stats.sh - a restic repository's size: what it stores, and how well it
# compresses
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
# Asks restic for the statistics of the repository RESTIC_REPOSITORY's data
# (restic stats --mode raw-data), with its password in RESTIC_PASSWORD, and
# reports what it stores, what that was before compression, and how many
# blobs (pieces of files and folders) it holds.
#
# It reads the repository's index, which takes longer the larger the
# repository: hence once an hour. It reads without a lock (--no-lock), and
# changes nothing. The password, and anything else the repository's place
# needs, are given by the job, in the environment. RESTIC_BIN names restic,
# when it is not on the PATH.
#
# Metrics:
#   up                  1 when the repository answers, else 0, tagged
#                       reason=<unreachable, missing, or unset>
#   stored_bytes        the data it stores, compressed, deduplicated
#   uncompressed_bytes  that data before compression (repository version 2)
#   compression_ratio   uncompressed_bytes over stored_bytes (version 2)
#   blobs               the blobs it holds
#   snapshots           snapshots in it
#
# Example output:
#   metric up 1
#   metric stored_bytes 301661
#   metric uncompressed_bytes 303440
#   metric compression_ratio 1.01
#   metric blobs 7
#   metric snapshots 2
#
# Reading the results (starting points: tune them to the repository):
#   Healthy  stored_bytes growing with your data, and falling after each
#            prune.
#   Watch    stored_bytes growing faster than the data backed up: snapshots
#            kept longer than meant, or prunes that do not run (a lock left
#            behind fails them: restic_locks).
#   Act      stored_bytes near the space under the repository: backups fail
#            when it is full.
#
# When the repository cannot be reached, or is not there, it prints up 0 and
# succeeds: that is a reading.
#
# Requires: bash, awk, restic (0.16 on)
# Exit code: 0 on success, or when the repository cannot be reached or is
#   not there (up 0); 1 if restic is missing, the password is wrong, or the
#   repository's place refuses the login, and restic says why

job=stats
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

rr stats stats --mode raw-data --json
awk '
    function num(r, k) { return match(r, "\"" k "\":[0-9.eE+-]+") ? substr(r, RSTART + length(k) + 3, RLENGTH - length(k) - 3) : "" }
    function put(name, r, k,    v) { v = num(r, k); if (v != "") print "metric " name " " v }
    { all = all $0 }
    END {
        print "metric up 1"
        put("stored_bytes", all, "total_size")
        put("uncompressed_bytes", all, "total_uncompressed_size")
        if (num(all, "compression_ratio") != "") printf "metric compression_ratio %.2f\n", num(all, "compression_ratio")
        put("blobs", all, "total_blob_count")
        put("snapshots", all, "snapshots_count")
    }' "$work/stats"
