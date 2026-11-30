#!/usr/bin/env bash
#
# memory.sh - a Memcached server's memory: how full, and what it evicts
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
# Asks the server for its stats, its settings, and its items' and slabs'
# stats, and reports the memory its items take against its limit (-m), the
# memory it has taken for them, its items, and what it throws out: items
# evicted to make room (and those evicted never read), stores refused for
# want of memory, and how recently the last item evicted had been used.
#
# Connects to MEMCACHED_HOST and MEMCACHED_PORT, set by the job, and speaks
# the server's text protocol itself, with bash: there is no client to
# install. MEMCACHED_TLS=1 connects with TLS (Memcached 1.6 started with
# -Z), through openssl (or the one MEMCACHED_OPENSSL names), the server's
# certificate checked against the system's CAs or MEMCACHED_CACERT, a CA
# file, and its name against MEMCACHED_HOST. It sends "stats" requests and
# nothing that reads or changes an item.
#
# Metrics:
#   up                         1 when the server answers, else 0
#   used_bytes                 memory its items take
#   max_bytes                  its limit (-m), tagged evictions=<on, or off:
#                              -M, stores are refused when it is full>
#   used_pct                   used_bytes as a percent of the limit
#   allocated_bytes            memory it has taken for items (it takes it a
#                              page at a time, and keeps it)
#   allocated_pct              allocated_bytes as a percent of the limit: at
#                              100, every new item takes an old one's place
#   items                      items it holds
#   evictions_count            items thrown out to make room, before their
#                              time (a running total)
#   evicted_unfetched_count    of those, items never read once (a running
#                              total)
#   expired_unfetched_count    items that ran out their time never read (a
#                              running total)
#   reclaimed_count            new items stored in an expired item's place (a
#                              running total)
#   outofmemory_count          stores that found no memory to take, of every
#                              item size (a running total)
#   last_evicted_idle_seconds  how long the last item evicted had gone
#                              unread; left out before the first eviction
#   oldest_item_seconds        how long ago the least recently used item it
#                              holds was last used
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric used_bytes 7059456
#   metric max_bytes 8388608 evictions=on
#   metric used_pct 84
#   metric allocated_pct 100
#   metric evictions_count 1696
#   metric last_evicted_idle_seconds 0
#
# Reading the results (starting points: tune them to the cache):
#   Healthy  allocated_pct below 100, or at 100 with evictions_count flat
#            or slow; last_evicted_idle_seconds long (hours): what it throws
#            out had gone unused; oldest_item_seconds longer than the items'
#            time to live.
#   Watch    evictions_count rising steadily; last_evicted_idle_seconds
#            falling to minutes: items still in use are thrown out, and
#            become misses (memcached_status's hit_pct);
#            evicted_unfetched_count rising with evictions_count: items
#            stored and never read, a waste of the cache.
#   Act      last_evicted_idle_seconds near 0 with evictions_count rising
#            fast: the cache is too small for what it is given (raise -m,
#            or add servers); outofmemory_count rising, or evictions=off and
#            allocated_pct at 100: stores fail. The _count totals restart
#            with the server: graph them as a rate.
#
# When the server cannot be reached, it prints up 0 and succeeds: that is a
# reading. At its limit of connections, it prints up 1 and nothing else.
#
# Requires: bash, awk; for TLS, OpenSSL 1.1.1 or later (not macOS's own
#   LibreSSL 2.8: MEMCACHED_OPENSSL names another)
# Exit code: 0 on success, or when the server cannot be reached; 1 if what
#   answers is not Memcached, or refuses stats (a server that asks for a
#   login, -Y), or the TLS handshake fails

set -u

job=memory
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

reqs=(stats 'stats settings' 'stats items' 'stats slabs')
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
            exit 0
        fi
        # At its limit (-c), it turns this connection away: up, and nothing
        # else read (memcached_status reports it, as accepting 0).
        if [ "${first#ERROR Too many open connections}" != "$first" ]; then
            echo "metric up 1"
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

# The replies, one section for each request: stats, settings, items, slabs.
awk '
    function num(x) { return x ~ /^-?[0-9]+(\.[0-9]+)?$/ }
    function put(name, key) { if ((key in v) && num(v[key])) print "metric " name " " v[key] }
    function pct(name, a, b) { if (num(v[a]) && num(v[b]) && v[b] > 0) print "metric " name " " int(100 * v[a] / v[b]) }
    $1 == "END" { sec++; next }
    $1 != "STAT" { next }
    sec == 0 { v[$2] = $3 }
    sec == 1 && $2 == "evictions" { evict = $3 }
    sec == 2 {
        split($2, k, ":")
        if (k[3] == "outofmemory" && num($3)) { oom += $3; saw_oom = 1 }
        if (k[3] == "evicted" && num($3)) evicted[k[2]] = $3
        if (k[3] == "evicted_time" && num($3)) etime[k[2]] = $3
        if (k[3] == "age" && num($3)) { if (!saw_age || $3 > oldest) oldest = $3; saw_age = 1 }
    }
    sec == 3 && $2 == "total_malloced" { v["total_malloced"] = $3 }
    END {
        print "metric up 1"
        put("used_bytes", "bytes")
        if (num(v["limit_maxbytes"])) print "metric max_bytes " v["limit_maxbytes"] " evictions=" (evict == "off" ? "off" : "on")
        pct("used_pct", "bytes", "limit_maxbytes")
        put("allocated_bytes", "total_malloced")
        pct("allocated_pct", "total_malloced", "limit_maxbytes")
        put("items", "curr_items")
        put("evictions_count", "evictions")
        put("evicted_unfetched_count", "evicted_unfetched")
        put("expired_unfetched_count", "expired_unfetched")
        put("reclaimed_count", "reclaimed")
        if (saw_oom) print "metric outofmemory_count " oom
        # The most recent eviction of all: the class whose evicted item had
        # gone unread the least.
        best = ""
        for (c in evicted) if (evicted[c] > 0 && (c in etime) && (best == "" || etime[c] < best)) best = etime[c]
        if (best != "") print "metric last_evicted_idle_seconds " best
        if (saw_age) print "metric oldest_item_seconds " oldest
    }' "$out"
