#!/usr/bin/env bash
#
# clock.sh - this machine's clock against NTP servers: how far it is from
# each, how far the server is from the source of time, and whether it
# answered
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
# Asks each NTP server in NTP_TARGETS for the time, once (SNTP, as any
# client does), and reports how far this machine's clock is from it, the
# round trip, and the server's stratum (1: it has a clock of its own, a GPS
# or an atomic one; each server it learns from adds one). A server that
# answers that it is not synchronised itself, or that tells clients to go
# away (a kiss of death), is not up: its time is not to be trusted.
#
# It reads the clock; it never sets it. It runs alongside whatever keeps
# this machine's time (chrony, ntpd, systemd-timesyncd, Windows Time), and
# says whether that is working: a clock that drifts away from every server
# is one nothing is keeping right.
#
# NTP_TARGETS lists the servers, separated by spaces: host or host:port
# (123 when none is given; an IPv6 address in brackets, [::1]:123). Each has
# NTP_TIMEOUT seconds (3 by default) to answer.
#
# Metrics:
#   targets              the servers in NTP_TARGETS
#   targets_down         of those, how many were not up
#   max_offset_ms        the largest offset (either way) from a server that
#                        is up; none when none is
#   up                   1 when the server answered with time it trusts,
#                        else 0; tagged target=<as listed> and reason=<ok,
#                        unsynchronised, kiss_of_death, timeout,
#                        unreachable, no_such_host, bad_answer,
#                        bad_target>. unsynchronised: the server says it is
#                        not synchronised itself; kiss_of_death: it told
#                        this client to stop asking (tagged code=<its
#                        four letters>); bad_answer: not NTP
#   offset_ms            this clock minus the server's: above 0, this clock
#                        is ahead; below 0, behind; to a millisecond or
#                        better
#   rtt_ms               the round trip to the server and back, its own
#                        time inside left out
#   stratum              the server's distance from the source of time
#                        (when it answered)
#   targets_not_shown    servers past the first 50, left out
#
# Example output:
#   metric up 1 target=time.example.com reason=ok
#   metric offset_ms 2.41 target=time.example.com
#   metric rtt_ms 18.07 target=time.example.com
#   metric stratum 2 target=time.example.com
#   metric up 0 target=10.0.0.123 reason=timeout
#   metric targets 2
#   metric targets_down 1
#   metric max_offset_ms 2.41
#
# Reading the results (starting points: tune them to what needs the time):
#   Healthy  max_offset_ms below 100 (most things: logs, schedules); below
#            10 where it matters (databases that order by time, Kerberos
#            within its 5 minutes with room to spare); every server up.
#   Watch    max_offset_ms above 100, or growing run after run: what keeps
#            the time is not working; a server's stratum higher than it
#            was.
#   Act      max_offset_ms above 1000: logs and traces out of order,
#            certificates and tokens refused as not yet valid; above
#            300000 (5 minutes), Kerberos and Active Directory refuse
#            logins; up 0 for every server.
#
# Requires: bash (its /dev/udp), dd, od, awk, and bash 5 (its own clock)
#   or perl (macOS has perl) to tell the time; getent for a name's IPv4
# Exit code: 0, whatever the servers
#
# Example (vigil.config):
#   [job.ntp_clock]
#   file        = packs/ntp/clock.sh
#   metric_name = ntp
#   run_every   = 5m
#   env         = NTP_TARGETS=time.example.com 10.0.0.123 pool.ntp.org

set -u
export LC_ALL=C

limit=${NTP_TIMEOUT:-3}
case $limit in '' | *[!0-9]*) limit=3 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-ntp.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
# The request, as printf's format: version 4, mode 3 (a client), the rest
# zeros. printf, bash's own, sends it in one write: one datagram, with no
# process started between the time taken and the sending.
req='\043'
for _ in $(seq 1 47); do req="$req\\0"; done

# tag <text>: as a tag's value: no spaces, quotes or control characters, at
# most 120 characters.
tag() {
    local t=${1//[^A-Za-z0-9@._:\/+-]/_}
    [ -n "$t" ] || t=none
    printf '%s' "${t:0:120}"
}

# stamp: sets T to the time now, in seconds since 1970 with its fraction:
# bash 5's own clock (no process started), GNU date, or perl.
stamp() {
    if [ -n "${EPOCHREALTIME-}" ]; then T=$EPOCHREALTIME; return; fi
    T=$(date +%s.%N 2> /dev/null)
    case $T in *N* | '' | *.) T=$(perl -MTime::HiRes=time -e 'printf "%.6f\n", time()' 2> /dev/null) ;; esac
}

# within <seconds> <command>...: runs it, stopped (exit 143) when it takes
# longer. A UDP read has no time limit of its own.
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
    # Stopped: bash 3.2 (macOS) reports a read it was stopped in as an
    # error of its own, not as stopped.
    [ -e "$work/late" ] && { rm -f "$work/late"; return 143; }
    return "$rc"
}

# ask <host> <port>: one request and its answer (in its own subshell),
# with the times it was sent and received. Where bash cannot tell the time
# itself (bash 3.2, as macOS has), perl makes the whole exchange: starting
# a process to read the clock between sending and receiving would put its
# start in the round trip. A name's IPv4 address first, as sntp does.
ask() {
    if [ -z "${EPOCHREALTIME-}" ] && command -v perl > /dev/null 2>&1; then
        perl -MSocket=:addrinfo,SOCK_DGRAM,AF_INET -MTime::HiRes=time -e '
            my ($h, $p, $f, $tf) = @ARGV;
            my ($err, @ai) = getaddrinfo($h, $p, { socktype => SOCK_DGRAM });
            if ($err) { print STDERR "lookup: $err\n"; exit 3 }
            @ai = sort { ($b->{family} == AF_INET) <=> ($a->{family} == AF_INET) } @ai;
            socket(my $s, $ai[0]->{family}, SOCK_DGRAM, 0) or exit 4;
            connect($s, $ai[0]->{addr}) or do { print STDERR "connect: $!\n"; exit 4 };
            my $t1 = time;
            send($s, "\x23" . ("\0" x 47), 0) or do { print STDERR "send: $!\n"; exit 4 };
            defined(recv($s, my $buf, 512, 0)) or do { print STDERR "read: $!\n"; exit 4 };
            my $t4 = time;
            open(my $o, ">", $f) or exit 4; binmode $o; print $o substr($buf, 0, 48); close $o;
            open(my $t, ">", $tf) or exit 4; printf $t "%.6f %.6f\n", $t1, $t4; close $t;
        ' "$1" "$2" "$work/reply" "$work/times"
        exit
    fi
    local addr=$1 v4
    case $1 in
        *:* | *[!0-9.]*)
            case $1 in *:*) ;; *)
                v4=$(getent ahostsv4 "$1" 2> /dev/null | awk 'NR == 1 { print $1 }')
                [ -n "$v4" ] && addr=$v4 ;;
            esac ;;
    esac
    set -- "$addr" "$2"
    exec 3<> "/dev/udp/$1/$2" || exit 3
    stamp
    local t1=$T
    # shellcheck disable=SC2059
    printf "$req" >&3
    dd bs=48 count=1 <&3 > "$work/reply" 2> "$work/read" || exit 4
    stamp
    printf '%s %s\n' "$t1" "$T" > "$work/times"
}

# The servers, one a line.
targets() {
    local t
    set -f
    # shellcheck disable=SC2086
    for t in ${NTP_TARGETS-}; do printf '%s\n' "$t"; done
    set +f
}

n=0
down=0
worst=''
while IFS= read -r e; do
    [ -n "$e" ] || continue
    n=$((n + 1))
    [ "$n" -gt 50 ] && continue
    t="target=$(tag "$e")"
    case $e in
        \[*\]:*) host=${e%%]*}; host=${host#[}; port=${e##*]:} ;;
        \[*\]) host=${e#[}; host=${host%]}; port=123 ;;
        *:*:*) host=$e; port=123 ;;
        *:*) host=${e%:*}; port=${e##*:} ;;
        *) host=$e; port=123 ;;
    esac
    case $port in '' | *[!0-9]*) port=0 ;; esac
    if [ -z "$host" ] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo "metric up 0 $t reason=bad_target"
        down=$((down + 1))
        continue
    fi
    rm -f "$work/reply" "$work/times" "$work/read"
    within "$limit" ask "$host" "$port" 2> "$work/err"
    rc=$?
    if [ "$rc" != 0 ]; then
        cat "$work/read" >> "$work/err" 2> /dev/null
        if [ "$rc" -ge 128 ]; then why=timeout
        elif grep -qi 'not known\|nodename nor servname\|no address associated\|name resolution\|unknown host' "$work/err"; then why=no_such_host
        else why=unreachable
        fi
        echo "metric up 0 $t reason=$why"
        down=$((down + 1))
        continue
    fi
    # The answer's bytes, and the times; then what they say: its leap
    # indicator, mode, stratum and reference (a kiss of death's code), and
    # its receive and transmit times, NTP's seconds since 1900.
    out=$(od -An -tu1 -v "$work/reply" | tr -s ' \n' '  ' | awk -v times="$(cat "$work/times")" '
        {
            n = split($0, b, " ")
            split(times, tt, " ")
            if (n < 48) { print "bad_answer"; exit }
            li = int(b[1] / 64); mode = b[1] % 8; st = b[2]
            if (mode != 4 && mode != 5) { print "bad_answer"; exit }
            code = sprintf("%c%c%c%c", b[13], b[14], b[15], b[16])
            t2 = (b[33] * 16777216 + b[34] * 65536 + b[35] * 256 + b[36]) - 2208988800 + (b[37] * 16777216 + b[38] * 65536 + b[39] * 256 + b[40]) / 4294967296
            t3 = (b[41] * 16777216 + b[42] * 65536 + b[43] * 256 + b[44]) - 2208988800 + (b[45] * 16777216 + b[46] * 65536 + b[47] * 256 + b[48]) / 4294967296
            t1 = tt[1] + 0; t4 = tt[2] + 0
            if (st == 0) { gsub(/[^A-Za-z0-9]/, "", code); print "kiss_of_death " st " " code; exit }
            if (li == 3 || st >= 16) { print "unsynchronised " st; exit }
            off = -((t2 - t1) + (t3 - t4)) / 2 * 1000
            rtt = ((t4 - t1) - (t3 - t2)) * 1000
            if (rtt < 0) rtt = 0
            printf "ok %d %.2f %.2f\n", st, off, rtt
        }')
    set -- $out
    why=${1:-bad_answer}
    case $why in
        ok)
            echo "metric up 1 $t reason=ok"
            echo "metric offset_ms $3 $t"
            echo "metric rtt_ms $4 $t"
            echo "metric stratum $2 $t"
            worst=$(awk -v o="$3" -v w="$worst" 'BEGIN { if (o < 0) o = -o; print (w == "" || o > w + 0) ? sprintf("%.2f", o) : w }')
            ;;
        kiss_of_death)
            echo "metric up 0 $t reason=kiss_of_death code=$(tag "${3:-none}")"
            echo "metric stratum $2 $t"
            down=$((down + 1))
            ;;
        unsynchronised)
            echo "metric up 0 $t reason=unsynchronised"
            echo "metric stratum $2 $t"
            down=$((down + 1))
            ;;
        *)
            echo "metric up 0 $t reason=bad_answer"
            down=$((down + 1))
            ;;
    esac
done <<< "$(targets)"

echo "metric targets $n"
echo "metric targets_down $down"
[ -n "$worst" ] && echo "metric max_offset_ms $worst"
[ "$n" -gt 50 ] && echo "metric targets_not_shown $((n - 50))"
exit 0
