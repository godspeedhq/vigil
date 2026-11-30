#!/usr/bin/env bash
#
# locks.sh - a restic repository's locks: held, exclusive, and left behind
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
# Reads the locks of the restic repository RESTIC_REPOSITORY, with its
# password in RESTIC_PASSWORD, and reports how many there are, how many are
# exclusive (a prune, a forget, a check), and how long since the oldest was
# last refreshed.
#
# A restic process refreshes its lock every 5 minutes. A lock not refreshed
# for 30 minutes is stale, by restic's own measure: its process has died
# (killed, the machine restarted). Restic leaves it there: an exclusive one
# fails every backup after it ("repository is already locked exclusively"),
# and any one fails every prune, until someone runs restic unlock.
#
# It reads without a lock (--no-lock), and changes nothing: it never removes
# a lock. The password, and anything else the repository's place needs, are
# given by the job, in the environment. RESTIC_BIN names restic, when it is
# not on the PATH. It reads the first 20 locks' times; past that, it counts
# them.
#
# Metrics:
#   up                    1 when the repository answers, else 0, tagged
#                         reason=<unreachable, missing, or unset>
#   locks                 locks in the repository
#   exclusive_locks       of those, exclusive
#   oldest_lock_seconds   since the oldest lock was last refreshed (0 when
#                         there is none)
#   stale_locks           locks not refreshed for 30 minutes: left by a
#                         process that has gone
#   unreadable_locks      locks it cannot read, counted in locks but not in
#                         the rest: on a folder, restic makes a lock
#                         readable to the repository's group only once it is
#                         written, so a process killed in between leaves one
#                         that its owner alone can read
#
# Example output:
#   metric up 1
#   metric locks 1
#   metric exclusive_locks 1
#   metric oldest_lock_seconds 7400
#   metric stale_locks 1
#   metric unreadable_locks 0
#
# Reading the results (starting points: tune them to your schedule):
#   Healthy  locks 0 between backups; while they run, oldest_lock_seconds
#            under 600 (a running process refreshes its lock every 5
#            minutes); stale_locks 0.
#   Watch    exclusive_locks 1 for longer than your prune takes;
#            oldest_lock_seconds past 600: a process that stopped
#            refreshing its lock; unreadable_locks above 0 for more than a
#            run: almost surely one left by a process that died.
#   Act      stale_locks above 0: a process died holding its lock. An
#            exclusive one fails every backup; any one fails every prune,
#            and the repository grows. Once nothing runs, restic unlock
#            removes them.
#
# When the repository cannot be reached, or is not there, it prints up 0 and
# succeeds: that is a reading.
#
# Requires: bash, awk, restic (0.16 on)
# Exit code: 0 on success, or when the repository cannot be reached or is
#   not there (up 0); 1 if restic is missing, the password is wrong, or the
#   repository's place refuses the login, and restic says why

job=locks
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

rr list list locks
now=$(date +%s)
n=$(grep -c . "$work/list")
: > "$work/locks"
# Each lock's time and kind (the first 20: each is a run of restic). One
# gone since the list (its backup done) is not counted; one that cannot be
# read is, as unreadable.
unread=0
for id in $(head -n 20 "$work/list"); do
    if "$restic" --no-lock cat lock "$id" < /dev/null > "$work/lock" 2> "$work/lockerr"; then
        tr -d '\n' < "$work/lock" >> "$work/locks"
        echo >> "$work/locks"
    elif grep -qi 'no such file\|does not exist\|not found\|cannot find' "$work/lockerr"; then
        n=$((n - 1))
    else
        unread=$((unread + 1))
        echo "$job: lock $(printf '%.8s' "$id") cannot be read: $(grep -v '^[[:space:]]*$' "$work/lockerr" | tail -n 1)" >&2
    fi
done
awk -v now="$now" -v n="$n" -v unread="$unread" "$epoch"'
    match($0, /"time": *"[^"]*"/) {
        t = substr($0, RSTART, RLENGTH); sub(/^"time": *"/, "", t); sub(/"$/, "", t)
        age = now - epoch(t)
        if (age > oldest) oldest = age
        if (age > 1800) stale++
        if ($0 ~ /"exclusive": *true/) excl++
    }
    END {
        print "metric up 1"
        print "metric locks " n
        print "metric exclusive_locks " excl + 0
        printf "metric oldest_lock_seconds %d\n", oldest + 0
        print "metric stale_locks " stale + 0
        print "metric unreadable_locks " unread
    }' "$work/locks"
