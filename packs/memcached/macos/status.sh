#!/usr/bin/env bash
#
# status.sh - a Memcached server's health: up, connections, and lookups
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
# Asks the server for its stats, and reports whether it answers and what it
# is, its connections against its limit, connections it refused at the
# limit, and running totals of gets, sets, the gets that found their item
# and those that did not, and stores it refused.
#
# Connects to MEMCACHED_HOST and MEMCACHED_PORT, set by the job, and speaks
# the server's text protocol itself, with bash: there is no client to
# install. MEMCACHED_TLS=1 connects with TLS (Memcached 1.6 started with
# -Z), through openssl (or the one MEMCACHED_OPENSSL names), the server's
# certificate checked against the system's CAs or MEMCACHED_CACERT, a CA
# file, and its name against MEMCACHED_HOST. It sends "stats" and nothing
# that reads or changes an item.
#
# Metrics:
#   up                            1 when the server answers, else 0
#   info                          always 1, tagged version=<its version>
#   uptime_seconds                how long it has run
#   accepting                     1 while it accepts connections; 0 when it
#                                 has stopped listening at its limit, or turned
#                                 this run's connection away there
#   connections                   connections open now (its own listening
#                                 sockets among them)
#   max_connections               its limit (-c, maxconns)
#   connections_pct               connections as a percent of the limit
#   rejected_connections_count    connections refused at the limit (a running
#                                 total; 1.6 on: 1.5 counts every connection
#                                 that closes)
#   listen_disabled_count         times it stopped listening at the limit (a
#                                 running total)
#   connections_total_count       connections accepted (a running total)
#   threads                       its worker threads
#   gets_count                    get requests, each key counted (a running
#                                 total)
#   sets_count                    set requests (a running total)
#   hits_count                    gets that found their item (a running total)
#   misses_count                  gets that did not (a running total)
#   expired_gets_count            misses for an item found but past its time
#                                 (a running total)
#   hit_pct                       hits as a percent of gets since the server
#                                 started; left out before the first
#   store_no_memory_count         stores refused, out of memory (evictions off,
#                                 -M) (a running total; 1.6 on)
#   store_too_large_count         stores refused, the item bigger than its
#                                 largest (-I) (a running total; 1.6 on)
#   read_bytes_count              bytes read from clients (a running total)
#   written_bytes_count           bytes sent to them (a running total)
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric info 1 version=1.6.45
#   metric connections 12
#   metric max_connections 1024
#   metric connections_pct 1
#   metric hit_pct 93
#
# Reading the results (starting points: tune them to the server):
#   Healthy  up 1; connections_pct below 70; rejected_connections_count
#            flat; hit_pct steady, at what the application expects.
#   Watch    connections_pct 70 to 90: raise -c before clients are turned
#            away; hit_pct falling: the cache holds less of what is asked
#            for (memcached_memory says if it is full); misses_count rising
#            faster than usual: an application restart, a flush, or keys
#            that changed.
#   Act      up 0; accepting 0, or rejected_connections_count or
#            listen_disabled_count rising: clients are turned away at -c;
#            store_no_memory_count rising: sets fail (evictions are off, and
#            the memory is full); store_too_large_count rising: items larger
#            than -I are not cached. The _count totals restart with the
#            server: graph them as a rate.
#
# When the server cannot be reached, it prints up 0 and succeeds: that is a
# reading.
#
# Requires: bash, awk; for TLS, OpenSSL 1.1.1 or later (not macOS's own
#   LibreSSL 2.8: MEMCACHED_OPENSSL names another)
# Exit code: 0 on success, server up or down; 1 if what answers is not
#   Memcached, or refuses stats (a server that asks for a login, -Y), or the
#   TLS handshake fails

set -u

job=status
host=${MEMCACHED_HOST:-127.0.0.1}
port=${MEMCACHED_PORT:-11211}
case $port in '' | *[!0-9]*) echo "$job: MEMCACHED_PORT is '$port', not a port" >&2; exit 1 ;; esac
case ${MEMCACHED_TLS:-0} in
    1 | yes | true) tls=1 ;;
    0 | no | false) tls=0 ;;
    *) echo "$job: MEMCACHED_TLS is '$MEMCACHED_TLS': set it to 1 for TLS, or 0" >&2; exit 1 ;;
esac
if [ "$tls" = 1 ]; then
    # MEMCACHED_OPENSSL: another openssl than the one on the PATH (macOS's
    # own, LibreSSL 2.8, cannot check a certificate from s_client).
    ossl=${MEMCACHED_OPENSSL:-openssl}
    command -v "$ossl" > /dev/null 2>&1 || { echo "$job: $ossl not found: it makes the TLS connection (MEMCACHED_OPENSSL names another)" >&2; exit 1; }
    h=$("$ossl" s_client -help 2>&1)
    case $h in
        *-verify_return_error*-verify_hostname* | *-verify_hostname*-verify_return_error*) ;;
        *)
            echo "$job: $("$ossl" version 2> /dev/null) cannot check the server's certificate (its s_client has no -verify_return_error and -verify_hostname): TLS needs OpenSSL 1.1.1 or later; MEMCACHED_OPENSSL names one" >&2
            exit 1
            ;;
    esac
    [ -z "${MEMCACHED_CACERT-}" ] || [ -r "$MEMCACHED_CACERT" ] || { echo "$job: MEMCACHED_CACERT: cannot read $MEMCACHED_CACERT" >&2; exit 1; }
fi
out=$(mktemp "${TMPDIR:-/tmp}/vigil-memcached.XXXXXX") || exit 1
errf=$out.err
trap 'rm -f "$out" "$errf"' EXIT

reqs=(stats)
# talk: each request, and the server's replies as lines on stdout. Plain TCP
# is bash's own /dev/tcp, one request at a time, stopping at the first reply
# that is not stats (a server closing on an error loses what it was sent
# after it); it exits 111 when it cannot connect. TLS is openssl, given
# them all, then quit.
talk() {
    local r line
    if [ "$tls" = 1 ]; then
        # A name is checked as a name, an address as an address.
        local v=(-verify_hostname "$host")
        [[ $host =~ ^[0-9.]+$ || $host == *:* ]] && v=(-verify_ip "$host")
        # -quiet keeps the connection after the requests are sent, until the
        # server closes it at quit.
        exec "$ossl" s_client -quiet -connect "$host:$port" -servername "$host" -verify_return_error "${v[@]}" \
            ${MEMCACHED_CACERT:+-CAfile "$MEMCACHED_CACERT"} <<< "$(for r in "${reqs[@]}" quit; do printf '%s\r\n' "$r"; done)"
    fi
    exec 3<> "/dev/tcp/$host/$port" || exit 111
    for r in "${reqs[@]}"; do
        printf '%s\r\n' "$r" >&3
        while IFS= read -r -t 10 line <&3; do
            line=${line%$'\r'}
            printf '%s\n' "$line"
            case $line in
                END) continue 2 ;;
                STAT\ *) ;;
                *) exit 0 ;;
            esac
        done
        exit 0
    done
    printf 'quit\r\n' >&3
}
(talk) > "$out" 2> "$errf" &
pid=$!
# No answer within 15 seconds (a firewall that drops the packets): down.
n=0
while kill -0 "$pid" 2> /dev/null; do
    [ "$n" -ge 150 ] && { kill "$pid" 2> /dev/null; break; }
    sleep 0.1
    n=$((n + 1))
done
wait "$pid"
rc=$?
tr -d '\r' < "$out" > "$out.n" && mv "$out.n" "$out"

# Why it failed: bash's first word on it (refused, no such name), or
# openssl's lines, without its notes on the certificates it checked.
if [ "$tls" = 1 ]; then
    why=$(grep -v '^$' "$errf" | grep -v '^depth=\|^verify return\|^Connecting to' | head -n 3 | tr '\n' ' ')
else
    why=$(grep -v '^$' "$errf" | head -n 1 | sed 's/.*: //')
fi
first=$(head -n 1 "$out")
case $first in
    STAT\ *) ;;
    *)
        # Not reached at all: refused, no route, no such name, no answer. A
        # reading, not a failure.
        if { [ "$rc" = 111 ] || [ "$rc" = 143 ]; } && [ -z "$first" ] ||
            { [ "$tls" = 1 ] && [ -z "$first" ] && grep -qiE 'connect:errno|Connection refused|No route to host|Name or service not known|nodename nor servname|Network is unreachable|Operation timed out|BIO_lookup|getaddrinfo' "$errf"; }; then
            echo "metric up 0"
            echo "$job: cannot reach $host:$port: ${why:-no answer in 15 seconds}" >&2
            exit 0
        fi
        # At its limit (-c), it answers a new connection with this, and
        # closes it: up, but turning clients away. A reading.
        if [ "${first#ERROR Too many open connections}" != "$first" ]; then
            echo "metric up 1"
            echo "metric accepting 0"
            echo "$job: $host:$port turned this connection away: it is at its limit of connections (-c)" >&2
            exit 0
        fi
        if [ -z "$first" ]; then
            echo "$job: $host:$port did not answer stats${why:+: $why}" >&2
        elif [ "$first" = ERROR ] || [ "${first#CLIENT_ERROR}" != "$first" ] || [ "${first#SERVER_ERROR}" != "$first" ]; then
            echo "$job: $host:$port refused stats: $first (a server that asks for a login, -Y, is not read by this pack)" >&2
        else
            echo "$job: $host:$port is not Memcached: it answered '$(printf '%.80s' "$first")'" >&2
        fi
        exit 1
        ;;
esac

awk '
    function num(x) { return x ~ /^-?[0-9]+(\.[0-9]+)?$/ }
    function put(name, key) { if ((key in v) && num(v[key])) print "metric " name " " v[key] }
    function tag(x) { gsub(/[^A-Za-z0-9_.-]/, "_", x); return x == "" ? "unknown" : x }
    $1 == "STAT" { v[$2] = $3 }
    END {
        print "metric up 1"
        print "metric info 1 version=" tag(v["version"])
        put("uptime_seconds", "uptime")
        put("accepting", "accepting_conns")
        put("connections", "curr_connections")
        put("max_connections", "max_connections")
        if (num(v["curr_connections"]) && num(v["max_connections"]) && v["max_connections"] > 0)
            print "metric connections_pct " int(100 * v["curr_connections"] / v["max_connections"])
        # Before 1.6, it counts every connection that closes, refused or not
        # (1.5.22: 11 of 11 ordinary ones): no reading. Left out there.
        split(v["version"], ver, ".")
        if (ver[1] > 1 || ver[2] >= 6) put("rejected_connections_count", "rejected_connections")
        put("listen_disabled_count", "listen_disabled_num")
        put("connections_total_count", "total_connections")
        put("threads", "threads")
        put("gets_count", "cmd_get")
        put("sets_count", "cmd_set")
        put("hits_count", "get_hits")
        put("misses_count", "get_misses")
        put("expired_gets_count", "get_expired")
        if (num(v["get_hits"]) && num(v["get_misses"]) && v["get_hits"] + v["get_misses"] > 0)
            print "metric hit_pct " int(100 * v["get_hits"] / (v["get_hits"] + v["get_misses"]))
        put("store_no_memory_count", "store_no_memory")
        put("store_too_large_count", "store_too_large")
        put("read_bytes_count", "bytes_read")
        put("written_bytes_count", "bytes_written")
    }' "$out"
