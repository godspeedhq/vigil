#!/usr/bin/env bash
#
# channels.sh - an IBM MQ queue manager's channels: running, retrying,
# stopped, and the clients connected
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
# Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its channels'
# status (DISPLAY CHSTATUS), and reports for each channel that moves
# messages between queue managers (sender, receiver, server, requester,
# cluster) whether it runs, retries (it cannot reach the other end, and
# messages wait on its transmission queue) or is stopped (by hand, or after
# it gave up retrying), and the messages it has moved since it started; for
# each client channel (SVRCONN), its instances: the clients connected
# through it. A channel that has not run since the queue manager started
# has no status, and is not listed: inactive, not a fault in itself.
#
# Channels named SYSTEM.* are left out. It connects as status.sh does, and
# sends DISPLAY commands only.
#
# Metrics (each tagged channel=<its name> and type=<its type, lower case>):
#   running            1 when it runs
#   retrying           1 when it is trying to start and not getting there:
#                      RETRYING, or between its tries BINDING, STARTING,
#                      INITIALIZING or REQUESTING
#   stopped            1 when it is stopped
#   messages           messages it has moved since it started
#   instances          a client channel's instances: clients connected
#   channels           (no channel tag) the channels with a status
#   channels_running   (no channel tag) of those, running
#   channels_retrying  (no channel tag) retrying
#   channels_stopped   (no channel tag) stopped
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric running 0 channel=QM1.TO.QM2 type=sdr
#   metric retrying 1 channel=QM1.TO.QM2 type=sdr
#   metric instances 12 channel=APP.SVRCONN type=svrconn
#   metric channels_retrying 1
#
# Reading the results (starting points: tune them to the channels):
#   Healthy  running 1 for every sender that has messages to send (an idle
#            one may end, inactive, after its disconnect interval);
#            channels_retrying and channels_stopped 0.
#   Watch    retrying 1 for more than a few minutes: the other end cannot
#            be reached; messages wait on its transmission queue
#            (ibmmq_queues, kind=xmit); instances near the channel's limit
#            (MAXINST).
#   Act      stopped 1 on a channel that should run: nothing moves until it
#            is started; retrying 1 for long: messages pile up, and the
#            transmission queue fills.
#
# When the queue manager is not running, not there, or cannot be reached,
# it prints up 0 and succeeds: that is a reading.
#
# Requires: bash, awk, runmqsc (the IBM MQ server or client)
# Exit code: 0 on success, or when the queue manager does not run, is not
#   there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
#   queue manager refuses the login or the commands, and MQ says why

job=channels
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

# The channels' status alone: a stopped or retrying channel keeps one, and
# DISPLAY CHANNEL(*) took 30 seconds to a client in our tests.
mq channels 'DISPLAY CHSTATUS(*) STATUS CHLTYPE MSGS'
awk "$mqsc_awk"'
    function flush() {
        if (sec == "st" && ("CHANNEL" in attr)) {
            c = attr["CHANNEL"]; st = attr["STATUS"]
            # Between its tries, a channel that retries reads BINDING,
            # STARTING, INITIALIZING or REQUESTING: trying, like RETRYING.
            if (st ~ /^(BINDING|STARTING|INITIALIZING|REQUESTING)$/) st = "RETRYING"
            type[c] = attr["CHLTYPE"]
            inst[c]++
            # The worst of its instances: stopped, then retrying, then the rest.
            if (st == "STOPPED" || (st == "RETRYING" && worst[c] != "STOPPED") || worst[c] == "") worst[c] = st
            if (num(attr["MSGS"])) msgs[c] += attr["MSGS"]
        }
        delete attr
    }
    /^AMQ8417I/ { flush(); sec = "st"; next }
    /^AMQ[0-9]+[IEW]/ { flush(); sec = ""; next }
    sec != "" { parse($0) }
    END {
        flush()
        print "metric up 1"
        nrun = 0; nretry = 0; nstop = 0; n = 0
        for (c in type) {
            if (c ~ /^SYSTEM\./) continue
            t = type[c]
            n++
            tags = "channel=" tag(c) " type=" tolower(tag(t))
            if (t == "SVRCONN") {
                # Client connections: how many there are now.
                print "metric instances " inst[c] " " tags
                continue
            }
            st = worst[c]
            print "metric running " (st == "RUNNING" ? 1 : 0) " " tags
            print "metric retrying " (st == "RETRYING" ? 1 : 0) " " tags
            print "metric stopped " (st == "STOPPED" ? 1 : 0) " " tags
            if (c in msgs) print "metric messages " msgs[c] " " tags
            if (st == "RUNNING") nrun++
            if (st == "RETRYING") nretry++
            if (st == "STOPPED") nstop++
        }
        print "metric channels " n
        print "metric channels_running " nrun
        print "metric channels_retrying " nretry
        print "metric channels_stopped " nstop
    }' "$work/channels"
