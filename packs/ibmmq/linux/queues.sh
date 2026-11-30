#!/usr/bin/env bash
#
# queues.sh - an IBM MQ queue manager's local queues: how full, read or
# not, the oldest message, and the dead-letter and transmission queues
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
# Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its local
# queues (DISPLAY QLOCAL) and their status (DISPLAY QSTATUS), and reports
# for each: its depth against its maximum, the applications reading and
# writing it, the age of its oldest message, how long since a message was
# last got from it, its file's use of its maximum size, messages not yet
# committed, and whether gets and puts are allowed.
#
# MQ_QUEUES names the queues, as MQSC does (PAYROLL.*); by default every
# local queue but SYSTEM.*, with the dead-letter queue and the transmission
# queues whatever their names (tagged kind=deadletter, kind=xmit). The
# oldest message's age needs queue monitoring on, for the queue or the
# queue manager (MONQ: packs/ibmmq/README.md). It connects as status.sh
# does, and sends DISPLAY commands only.
#
# Metrics (each tagged queue=<its name>, and kind=<deadletter or xmit> for
# those):
#   depth                   messages on it
#   max_depth               its maximum (MAXDEPTH): puts fail past it
#   depth_pct               depth, of max_depth
#   readers                 handles open to get from it (IPPROCS)
#   writers                 handles open to put to it (OPPROCS)
#   oldest_message_seconds  the age of its oldest message (with MONQ on)
#   last_get_seconds        since a message was last got from it (left out
#                           before the first)
#   file_used_pct           its file, of the largest it may grow to
#                           (CURFSIZE of CURMAXFS): puts fail at 100
#   uncommitted             messages put or got, not yet committed
#   get_enabled             1 when gets are allowed
#   put_enabled             1 when puts are allowed
#   queues                  (no queue tag) the queues read
#   queues_nearly_full      (no queue tag) those 90% full or more
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric depth 95 queue=APP.ORDERS
#   metric depth_pct 95.00 queue=APP.ORDERS
#   metric readers 0 queue=APP.ORDERS
#   metric oldest_message_seconds 3600 queue=APP.ORDERS
#   metric queues 6
#
# Reading the results (starting points: tune them to the queues):
#   Healthy  depth low and falling back, at the rate messages arrive;
#            readers 1 or more where an application should be reading;
#            oldest_message_seconds in seconds.
#   Watch    depth_pct past 70; oldest_message_seconds climbing:
#            messages wait longer than they should; depth on a
#            transmission queue (kind=xmit) growing: its channel is not
#            sending (ibmmq_channels).
#   Act      depth_pct past 90: puts fail at 100 (MQRC 2053, queue full);
#            readers 0 with depth rising: the application that reads it
#            has stopped; get_enabled or put_enabled 0 where it should be
#            1; depth on the dead-letter queue (kind=deadletter);
#            file_used_pct near 100.
#
# When the queue manager is not running, not there, or cannot be reached,
# it prints up 0 and succeeds: that is a reading.
#
# Requires: bash, awk, runmqsc (the IBM MQ server or client)
# Exit code: 0 on success, or when the queue manager does not run, is not
#   there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
#   queue manager refuses the login or the commands, and MQ says why

job=queues
set -u

qm=${MQ_QMGR-}
if [ -z "$qm" ]; then
    echo "metric up 0 reason=unset"
    echo "$job: MQ_QMGR is not set: the queue manager's name, in the job's env line" >&2
    exit 0
fi
# runmqsc: on the PATH, or in the installation (MQ_INSTALLATION_PATH, else
# /opt/mqm, where IBM MQ installs on Linux).
mqsc=$(command -v runmqsc 2> /dev/null) || mqsc=${MQ_INSTALLATION_PATH:-/opt/mqm}/bin/runmqsc
[ -x "$mqsc" ] || { echo "$job: runmqsc not found: install the IBM MQ server or client, or name its installation in MQ_INSTALLATION_PATH (packs/ibmmq/README.md)" >&2; exit 1; }
# As a client (-c) when the job says where (MQSERVER, or a channel table:
# MQCHLLIB or MQCCDTURL); else in bindings, on this machine.
args=(-e)
[ -n "${MQSERVER-}${MQCHLLIB-}${MQCCDTURL-}" ] && args+=(-c)
[ -n "${MQ_USER-}" ] && args+=(-u "$MQ_USER")
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-ibmmq.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# mq <out> <MQSC command...>: the commands, through runmqsc, its output in
# $work/<out>. With MQ_USER, the password (MQ_PASSWORD) is its first line
# of input, as runmqsc -u reads it: never on a command line. A queue manager
# that is not running, not there, or cannot be reached is a reading: up 0,
# and the run ends. A login or an authority refused fails the run, with
# MQ's own words.
mq() {
    local out=$1 pid n=0 rc why
    shift
    {
        [ -n "${MQ_USER-}" ] && printf '%s\n' "${MQ_PASSWORD-}"
        printf '%s\n' "$@"
    } | "$mqsc" "${args[@]}" "$qm" > "$work/$out" 2>&1 &
    pid=$!
    # No answer within 20 seconds (a client connection to a host that drops
    # the packets): down.
    while kill -0 "$pid" 2> /dev/null; do
        if [ "$n" -ge 100 ]; then
            kill "$pid" 2> /dev/null
            wait "$pid" 2> /dev/null
            echo "metric up 0 reason=unreachable"
            echo "$job: no answer from queue manager $qm in 20 seconds" >&2
            exit 0
        fi
        sleep 0.2
        n=$((n + 1))
    done
    wait "$pid"
    rc=$?
    # 0: every command worked; 10: some did not (one found nothing). 20:
    # runmqsc could not run them at all.
    [ "$rc" -eq 0 ] || [ "$rc" -eq 10 ] && ! grep -q '^AMQ8135E\|^AMQ8146E\|^AMQ8118E' "$work/$out" && return 0
    why=$(grep -m 1 -E '^AMQ[0-9]+E' "$work/$out")
    # A client that reaches nothing: runmqsc says no more than that no
    # command was answered.
    if [ -z "$why" ] && [ "${args[1]-}" = -c ]; then
        echo "metric up 0 reason=unreachable"
        echo "$job: queue manager $qm did not answer, as a client (${MQSERVER:-the channel table}): $(grep -v '^[[:space:]]*$' "$work/$out" | tail -n 1)" >&2
        exit 0
    fi
    [ -n "$why" ] || why=$(grep -v '^[[:space:]]*$' "$work/$out" | grep -v '^5724-H72\|^Starting MQSC\|Enter password' | tail -n 1)
    case $why in
        # Not running (bindings), or not available (a client: reason 2059).
        AMQ8146E* | *'2059'* | *'MQRC_Q_MGR_NOT_AVAILABLE'*)
            echo "metric up 0 reason=stopped"; echo "$job: $why" >&2; exit 0 ;;
        AMQ8118E*)
            echo "metric up 0 reason=missing"; echo "$job: $why" >&2; exit 0 ;;
        # A host that cannot be reached, refuses, or has no such name
        # (AMQ9202E remote host not available, AMQ9204E connection
        # refused, AMQ9205E host name not valid; reason 2538).
        AMQ9202E* | AMQ9204E* | AMQ9205E* | *'2538'* | *'MQRC_HOST_NOT_AVAILABLE'*)
            echo "metric up 0 reason=unreachable"; echo "$job: $why" >&2; exit 0 ;;
    esac
    echo "$job: runmqsc failed (exit $rc): $why" >&2
    exit 1
}

# mqsc_awk: awk's functions for runmqsc's output: each object starts at an
# AMQ84nnI line, and its attributes are KEY(value) pairs.
mqsc_awk='
function parse(line,    rest, k, v, i) {
    rest = line
    while (match(rest, /[A-Z][A-Z0-9]*\(/)) {
        k = substr(rest, RSTART, RLENGTH - 1)
        rest = substr(rest, RSTART + RLENGTH)
        i = index(rest, ")")
        if (i == 0) break
        v = substr(rest, 1, i - 1)
        gsub(/^ +| +$/, "", v)
        attr[k] = v
        rest = substr(rest, i + 1)
    }
}
function num(x) { return x ~ /^-?[0-9]+(\.[0-9]+)?$/ }
function tag(x) { gsub(/[^A-Za-z0-9_.-]/, "_", x); return x == "" ? "unknown" : x }'

# MQ_QUEUES: the queues to read, an MQSC name or generic name (PAYROLL.*);
# by default every local queue, but SYSTEM.* (the dead-letter queue and
# the transmission queues among them are read whatever their names).
pat=${MQ_QUEUES:-*}
case $pat in *[!A-Za-z0-9._/%*]*) echo "$job: MQ_QUEUES is '$pat': a queue name, or a generic one ending in *" >&2; exit 1 ;; esac
mq queues "DISPLAY QLOCAL($pat) CURDEPTH MAXDEPTH USAGE GET PUT" "DISPLAY QSTATUS($pat) TYPE(QUEUE) CURDEPTH IPPROCS OPPROCS MSGAGE LGETDATE LGETTIME UNCOM CURFSIZE CURMAXFS" 'DISPLAY QMGR DEADQ'
awk -v now="$(date +%s)" -v tz="$(date +%z)" -v all="$([ "$pat" = '*' ] && echo 1)" "$mqsc_awk"'
    function epoch(d, t,    y, mo, dd, days, off) {
        y = substr(d, 1, 4) + 0; mo = substr(d, 6, 2) + 0; dd = substr(d, 9, 2) + 0
        if (mo <= 2) { y--; mo += 12 }
        days = 365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (mo - 3) + 2) / 5) + dd - 719469
        off = (substr(tz, 1, 1) == "-" ? -1 : 1) * (substr(tz, 2, 2) * 3600 + substr(tz, 4, 2) * 60)
        return days * 86400 + substr(t, 1, 2) * 3600 + substr(t, 4, 2) * 60 + substr(t, 7, 2) - off
    }
    function flush() {
        if (sec == "def" && ("QUEUE" in attr)) { q = attr["QUEUE"]; names[q] = 1; for (k in attr) d[q, k] = attr[k] }
        if (sec == "st" && ("QUEUE" in attr)) { q = attr["QUEUE"]; for (k in attr) s[q, k] = attr[k] }
        if (sec == "qmgr" && ("DEADQ" in attr)) deadq = attr["DEADQ"]
        delete attr
    }
    /^AMQ8409I/ { flush(); sec = "def"; next }
    /^AMQ8450I/ { flush(); sec = "st"; next }
    /^AMQ8408I/ { flush(); sec = "qmgr"; next }
    /^AMQ[0-9]+[IEW]/ { flush(); sec = ""; next }
    sec != "" { parse($0) }
    END {
        flush()
        print "metric up 1"
        n = 0; full = 0
        for (q in names) {
            # SYSTEM.* only when it is the dead-letter queue, or a transmission
            # queue, and only when every queue is read.
            xmit = (d[q, "USAGE"] == "XMITQ")
            if (all && q ~ /^SYSTEM\./ && q != deadq && !xmit) continue
            n++
            t = "queue=" tag(q) (q == deadq ? " kind=deadletter" : (xmit ? " kind=xmit" : ""))
            depth = d[q, "CURDEPTH"]; max = d[q, "MAXDEPTH"]
            if (num(depth)) print "metric depth " depth " " t
            if (num(max)) print "metric max_depth " max " " t
            if (num(depth) && num(max) && max > 0) {
                printf "metric depth_pct %.2f %s\n", 100 * depth / max, t
                if (100 * depth / max >= 90) full++
            }
            if (num(s[q, "IPPROCS"])) print "metric readers " s[q, "IPPROCS"] " " t
            if (num(s[q, "OPPROCS"])) print "metric writers " s[q, "OPPROCS"] " " t
            if (num(s[q, "MSGAGE"])) print "metric oldest_message_seconds " s[q, "MSGAGE"] " " t
            if (num(s[q, "CURFSIZE"]) && num(s[q, "CURMAXFS"]) && s[q, "CURMAXFS"] > 0) printf "metric file_used_pct %.2f %s\n", 100 * s[q, "CURFSIZE"] / s[q, "CURMAXFS"], t
            if (s[q, "LGETDATE"] ~ /^[0-9][0-9][0-9][0-9]-/) printf "metric last_get_seconds %d %s\n", now - epoch(s[q, "LGETDATE"], s[q, "LGETTIME"]), t
            if (s[q, "UNCOM"] != "") print "metric uncommitted " (s[q, "UNCOM"] == "NO" ? 0 : (num(s[q, "UNCOM"]) ? s[q, "UNCOM"] : 1)) " " t
            if (d[q, "GET"] != "") print "metric get_enabled " (d[q, "GET"] == "ENABLED" ? 1 : 0) " " t
            if (d[q, "PUT"] != "") print "metric put_enabled " (d[q, "PUT"] == "ENABLED" ? 1 : 0) " " t
        }
        print "metric queues " n
        print "metric queues_nearly_full " full
    }' "$work/queues"
