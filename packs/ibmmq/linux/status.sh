#!/usr/bin/env bash
#
# status.sh - an IBM MQ queue manager's health: running, its command
# server and channel initiator, connections, its log and file systems, and
# its dead-letter queue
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
# Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its status
# (DISPLAY QMSTATUS) and its dead-letter queue's depth, and reports whether
# it runs, its version, how long it has run, whether its command server and
# channel initiator run, its connections, how much of its log is in use,
# the file systems under its data and its log, whether queue monitoring is
# on (the oldest message's age needs it), and the messages on its
# dead-letter queue: those MQ could not deliver.
#
# On the queue manager's machine, runmqsc connects in bindings, as the
# account Vigil runs as, which needs display authority and no more
# (packs/ibmmq/README.md says how). From anywhere else, it connects as a
# client when the job gives MQSERVER (CHANNEL/TCP/host(port)) or a channel
# table (MQCHLLIB, MQCCDTURL), as MQ_USER, its password in MQ_PASSWORD,
# which runmqsc reads as its first line of input: never on a command line.
# runmqsc is found on the PATH, or in MQ_INSTALLATION_PATH (/opt/mqm by
# default). It sends DISPLAY commands only.
#
# Metrics:
#   up                        1 when the queue manager runs, else 0, tagged
#                             reason=<stopped (or not available to a
#                             client), missing (no queue manager of that
#                             name here), unreachable, or unset: no MQ_QMGR>
#   info                      always 1, tagged version=<its version> and
#                             qmgr=<its name>
#   uptime_seconds            since it started
#   command_server            1 when its command server runs (clients'
#                             runmqsc and monitoring need it)
#   channel_initiator         1 when its channel initiator runs (channels
#                             need it)
#   connections               connections to it now
#   log_in_use_pct            its primary log in use, of its size: past 100,
#                             it uses secondary logs
#   log_utilization_pct       the log it needs, of its primary log: what a
#                             long transaction, or one left open, makes grow
#   filesystem_used_pct       the file system under its data, used (when it
#                             is its own: SHARED otherwise, and left out)
#   log_filesystem_used_pct   the file system under its log, used (likewise)
#   queue_monitoring          1 when queue monitoring (MONQ) is on, for the
#                             oldest message's age
#   dead_letter_messages      messages on its dead-letter queue, tagged
#                             queue=<it> (when it has one)
#   dead_letter_pct           of the queue's maximum depth
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric info 1 version=9.4.5.0 qmgr=QM1
#   metric command_server 1
#   metric connections 24
#   metric log_in_use_pct 2
#   metric dead_letter_messages 3 queue=DEV.DEAD.LETTER.QUEUE
#
# Reading the results (starting points: tune them to the queue manager):
#   Healthy  up 1; command_server 1 and channel_initiator 1;
#            log_in_use_pct below 100; dead_letter_messages 0.
#   Watch    log_in_use_pct past 100: secondary logs in use;
#            log_utilization_pct climbing: a transaction held open;
#            filesystem_used_pct past 80; connections far above usual.
#   Act      up 0; command_server 0 or channel_initiator 0;
#            dead_letter_messages rising: messages MQ could not deliver
#            (amqsdlq or runmqdlq says why); log_utilization_pct near 100:
#            the log fills, and transactions are backed out.
#
# When the queue manager is not running, not there, or cannot be reached,
# it prints up 0 and succeeds: that is a reading.
#
# Requires: bash, awk, runmqsc (the IBM MQ server or client)
# Exit code: 0 on success, or when the queue manager does not run, is not
#   there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
#   queue manager refuses the login or the commands, and MQ says why
#
# Example (vigil.config):
#   [job.ibmmq_status]
#   file        = packs/ibmmq/status.sh
#   metric_name = ibmmq
#   run_every   = 1m
#   env         = MQ_QMGR=QM1

job=status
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

mq status 'DISPLAY QMSTATUS ALL' 'DISPLAY QMGR VERSION DEADQ MONQ'
# The dead-letter queue's depth, when there is one.
dlq=$(awk -v FS='DEADQ\\(' 'NF > 1 { sub(/\).*/, "", $2); gsub(/ /, "", $2); print $2; exit }' "$work/status")
[ -n "$dlq" ] && mq dlq "DISPLAY QLOCAL($dlq) CURDEPTH MAXDEPTH"
[ -f "$work/dlq" ] || : > "$work/dlq"
cat "$work/status" "$work/dlq" | awk -v now="$(date +%s)" -v tz="$(date +%z)" "$mqsc_awk"'
    # A local date and time (2026-11-30, 00.16.40) to seconds since 1970,
    # with this machine'"'"'s offset (+0100).
    function epoch(d, t,    y, mo, dd, days, off) {
        y = substr(d, 1, 4) + 0; mo = substr(d, 6, 2) + 0; dd = substr(d, 9, 2) + 0
        if (mo <= 2) { y--; mo += 12 }
        days = 365 * y + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (mo - 3) + 2) / 5) + dd - 719469
        off = (substr(tz, 1, 1) == "-" ? -1 : 1) * (substr(tz, 2, 2) * 3600 + substr(tz, 4, 2) * 60)
        return days * 86400 + substr(t, 1, 2) * 3600 + substr(t, 4, 2) * 60 + substr(t, 7, 2) - off
    }
    /^AMQ8705I/ { sec = "qmstatus"; next }
    /^AMQ8408I/ { sec = "qmgr"; next }
    /^AMQ8409I/ { sec = "dlq"; next }
    /^AMQ[0-9]+[IEW]/ { sec = ""; next }
    sec != "" {
        delete attr
        parse($0)
        for (k in attr) v[sec, k] = attr[k]
    }
    END {
        st = v["qmstatus", "STATUS"]
        print "metric up " (st == "RUNNING" ? 1 : 0) (st == "RUNNING" ? "" : " reason=" tolower(tag(st)))
        ver = v["qmgr", "VERSION"]
        # 09040500: 9.4.5.0
        if (ver ~ /^[0-9]{8}$/ || length(ver) == 8) ver = (substr(ver, 1, 2) + 0) "." (substr(ver, 3, 2) + 0) "." (substr(ver, 5, 2) + 0) "." (substr(ver, 7, 2) + 0)
        print "metric info 1 version=" tag(ver) " qmgr=" tag(v["qmstatus", "QMNAME"])
        if (v["qmstatus", "STARTDA"] != "") printf "metric uptime_seconds %d\n", now - epoch(v["qmstatus", "STARTDA"], v["qmstatus", "STARTTI"])
        print "metric command_server " (v["qmstatus", "CMDSERV"] == "RUNNING" ? 1 : 0)
        if (v["qmstatus", "CHINIT"] != "") print "metric channel_initiator " (v["qmstatus", "CHINIT"] == "RUNNING" ? 1 : 0)
        if (num(v["qmstatus", "CONNS"])) print "metric connections " v["qmstatus", "CONNS"]
        if (num(v["qmstatus", "LOGINUSE"])) print "metric log_in_use_pct " v["qmstatus", "LOGINUSE"]
        if (num(v["qmstatus", "LOGUTIL"])) print "metric log_utilization_pct " v["qmstatus", "LOGUTIL"]
        if (num(v["qmstatus", "QMFSUSE"])) print "metric filesystem_used_pct " v["qmstatus", "QMFSUSE"]
        if (num(v["qmstatus", "LOGFSUSE"])) print "metric log_filesystem_used_pct " v["qmstatus", "LOGFSUSE"]
        if (v["qmgr", "MONQ"] != "") print "metric queue_monitoring " (v["qmgr", "MONQ"] == "OFF" || v["qmgr", "MONQ"] == "NONE" ? 0 : 1)
        if (num(v["dlq", "CURDEPTH"])) {
            print "metric dead_letter_messages " v["dlq", "CURDEPTH"] " queue=" tag(v["dlq", "QUEUE"])
            if (num(v["dlq", "MAXDEPTH"]) && v["dlq", "MAXDEPTH"] > 0) printf "metric dead_letter_pct %.2f\n", 100 * v["dlq", "CURDEPTH"] / v["dlq", "MAXDEPTH"]
        }
    }'
