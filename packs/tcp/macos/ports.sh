#!/usr/bin/env bash
#
# ports.sh - TCP ports: whether each target takes a connection, why not, and
# how long it took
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
# Opens a TCP connection to each target in TCP_TARGETS, as a client would,
# and closes it: nothing is sent. It reports whether the connection was
# taken, and if not why (refused, no such host, unreachable, timeout), and
# how long connecting took. A port that takes the connection is up, whatever
# answers there: the http and tls packs read what answers.
#
# TCP_TARGETS lists the targets, separated by spaces: host:port (an IPv6
# address in brackets, [::1]:22). Each has TCP_TIMEOUT seconds (5 by
# default) to connect.
#
# Metrics:
#   targets              the targets in TCP_TARGETS
#   targets_down         of those, how many did not take the connection
#   up                   1 when the connection was taken, else 0; tagged
#                        target=<as listed> and reason=<ok, refused,
#                        no_such_host, unreachable, timeout, bad_target,
#                        failed>. bad_target: not host:port; failed: any
#                        other error
#   connect_ms           the time to look up the name and connect, when it
#                        did (with the start of a subshell, a few ms)
#   targets_not_shown    targets past the first 50, left out
#
# Example output:
#   metric up 1 target=db.example.com:5432 reason=ok
#   metric connect_ms 3 target=db.example.com:5432
#   metric up 0 target=10.0.0.7:6379 reason=refused
#   metric up 0 target=old.example.com:22 reason=no_such_host
#   metric targets 3
#   metric targets_down 2
#
# Reading the results (starting points: tune them to your network):
#   Healthy  up 1 for every target; targets_down 0.
#   Watch    connect_ms well above its usual: a host, or the network to it,
#            under strain.
#   Act      up 0 (reason says why: refused, nothing listens; timeout,
#            nothing answers, or a firewall drops it; no_such_host, DNS);
#            targets_down above 0.
#
# Requires: bash (its /dev/tcp), awk; for connect_ms, GNU date or perl
#   (macOS has perl)
# Exit code: 0, whatever the targets
#
# Example (vigil.config):
#   [job.tcp_ports]
#   file        = packs/tcp/ports.sh
#   metric_name = tcp
#   run_every   = 1m
#   env         = TCP_TARGETS=db.example.com:5432 10.0.0.7:6379 [2001:db8::5]:22

set -u

limit=${TCP_TIMEOUT:-5}
case $limit in '' | *[!0-9]*) limit=5 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-tcp.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# tag <text>: as a tag's value: no spaces, quotes or control characters, at
# most 120 characters.
tag() {
    local t=${1//[^A-Za-z0-9@._:\/+-]/_}
    [ -n "$t" ] || t=none
    printf '%s' "${t:0:120}"
}

# ms: milliseconds since 1970, from GNU date or perl; nothing without them.
ms() {
    local t
    t=$(date +%s%N 2> /dev/null)
    case $t in
        '' | *[!0-9]*) command -v perl > /dev/null 2>&1 && perl -MTime::HiRes=time -e 'printf "%d\n", time() * 1000' ;;
        *) printf '%s\n' "${t%??????}" ;;
    esac
}

# within <seconds> <command>...: runs it, stopped (exit 143) when it takes
# longer. bash's /dev/tcp has no time limit of its own for connecting.
within() {
    local t=$1 p w rc
    shift
    "$@" &
    p=$!
    (
        trap 'kill "$s" 2> /dev/null; exit 0' TERM
        sleep "$t" &
        s=$!
        wait "$s"
        : > "$work/late"
        kill "$p" 2> /dev/null
    ) &
    w=$!
    wait "$p"
    rc=$?
    kill "$w" 2> /dev/null
    wait "$w" 2> /dev/null
    # Stopped: bash 3.2 (macOS) reports a connect it was stopped in as an
    # error of its own, not as stopped.
    [ -e "$work/late" ] && { rm -f "$work/late"; return 143; }
    return "$rc"
}

# dial <host> <port>: connects, and closes at once (in its own subshell).
dial() { exec 3<> "/dev/tcp/$1/$2"; }

# The targets, one a line.
targets() {
    local t
    set -f
    # shellcheck disable=SC2086
    for t in ${TCP_TARGETS-}; do printf '%s\n' "$t"; done
    set +f
}

n=0
down=0
while IFS= read -r e; do
    [ -n "$e" ] || continue
    n=$((n + 1))
    [ "$n" -gt 50 ] && continue
    t="target=$(tag "$e")"
    case $e in
        \[*\]:*) host=${e%%]*}; host=${host#[}; port=${e##*]:} ;;
        *:*) host=${e%:*}; port=${e##*:} ;;
        *) host=''; port='' ;;
    esac
    case $port in '' | *[!0-9]*) port=0 ;; esac
    if [ -z "$host" ] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo "metric up 0 $t reason=bad_target"
        down=$((down + 1))
        continue
    fi
    start=$(ms)
    within "$limit" dial "$host" "$port" 2> "$work/err"
    rc=$?
    end=$(ms)
    if [ "$rc" = 0 ]; then
        echo "metric up 1 $t reason=ok"
        [ -n "$start" ] && [ -n "$end" ] && echo "metric connect_ms $((end - start)) $t"
        continue
    fi
    if [ "$rc" -ge 128 ] || grep -qi 'timed out' "$work/err"; then why=timeout
    elif grep -qi 'refused' "$work/err"; then why=refused
    elif grep -qi 'not known\|nodename nor servname\|no address associated\|name resolution\|unknown host' "$work/err"; then why=no_such_host
    elif grep -qi 'unreachable\|no route' "$work/err"; then why=unreachable
    else why=failed
    fi
    echo "metric up 0 $t reason=$why"
    down=$((down + 1))
done <<< "$(targets)"

echo "metric targets $n"
echo "metric targets_down $down"
[ "$n" -gt 50 ] && echo "metric targets_not_shown $((n - 50))"
exit 0
