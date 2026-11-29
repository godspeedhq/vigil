#!/usr/bin/env bash
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# run-memcached.sh - the memcached pack against Memcached servers in trouble
# on purpose, with its evidence kept like the other runs'.
#
#   scripts/run-memcached.sh
#
# It starts compose.memcached.yaml (its header lists the servers), and
# fills them as this script's own client, with bash's /dev/tcp: one past its
# memory, so it evicts; one with hits, misses, items that expired and one
# too large to store; one with evictions off, filled until it refuses; one
# with more connections asked for than its limit, then held at it. Then
# TLS against the run's own CA (and refused with no CA, or by the wrong
# name, or without TLS), a server that asks for a login, Memcached 1.5.22
# and 1.6.21, a port where nothing listens, an address that drops the
# packets, a name that does not resolve, and a port that is not Memcached.
# Then tests/integration/service-packs.sh runs the pack through Vigil.
# The CA's key, the server's key and the login are made here, into this
# run's own folder, and kept out of the evidence. VIGIL_IT_MEMCACHED_HOLD
# (below) keeps the servers up for other machines' tests.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: the servers run in containers'
command -v openssl > /dev/null 2>&1 || die 'openssl not found: it makes the TLS certificates'
file=compose.memcached.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-memcached-it.XXXXXX") || exit 1
chmod 700 "$work"
root=$work/none
export MEMCACHED_IT_TLS=$work/tls
mkdir -p "$MEMCACHED_IT_TLS"
dc() { docker compose -p vigil-memcached --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
# The keys and the login, each line a value the evidence must not hold.
secrets() { grep -hv '^-----' "$work/tls/ca.key" "$work/tls/server.key" "$work/tls/auth" 2> /dev/null; }
trap 'dc down -v > /dev/null 2>&1; evidence_save $(secrets); rm -rf "$work"' EXIT

# The run's own CA, and the server's certificate from it, for localhost
# alone (no address in it).
(
    cd "$work/tls" || exit 1
    openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj '/CN=vigil-it memcached CA' > /dev/null 2>&1
    openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj '/CN=localhost' > /dev/null 2>&1
    printf 'subjectAltName=DNS:localhost\n' > ext
    openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out server.crt -days 2 -extfile ext > /dev/null 2>&1
    printf 'vigil_it:%s\n' "$(openssl rand -hex 16)" > auth
    # The server runs as its own account (memcache): it must read them.
    chmod 644 server.key auth
    chmod 755 .
) || die 'the certificates would not be made'

evidence_start pack-memcached "$bk_dir/$file" "$0" "$@"
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the servers would not start'; }
for p in 21211 21212 21213 21214 21216 21217 21218; do
    for _ in $(seq 1 30); do (exec 3<> "/dev/tcp/127.0.0.1/$p") 2> /dev/null && break; sleep 1; done
done
sleep 2

pack=$bk_repo/packs/memcached/linux
say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { grep -E "^metric $2 [^ ]+( .*)?$3" "$work/$1.out" | head -n 1 | awk '{ print $3 }'; }
least() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a) ? "yes" : "no [" v "]" }'; }
between() { awk -v v="$(val "$1" "$2" '')" -v a="$3" -v b="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
has() { grep -qE "^metric $2( |$).*$3" "$work/$1.out" && echo yes || echo no; }
code() { tail -n 1 "$work/$1.err" | awk '{ print $2 }'; }
# job <name> <out> <env...>: a job of the pack; its output in $work/<out>.out
# and .err, the last line of .err its exit code.
job() {
    local j=$1 o=$2
    shift 2
    printf '\n$ %s bash packs/memcached/linux/%s.sh\n' "$*" "$j"
    env "$@" bash "$pack/$j.sh" > "$work/$o.out" 2> "$work/$o.err"
    printf 'exit %s\n' "$?" >> "$work/$o.err"
    cat "$work/$o.out"
    grep -v '^exit 0$' "$work/$o.err"
}
# mc <port>: this script's own client: its standard input sent to the
# server, then quit; the replies on its standard output.
mc() {
    exec 4<> "/dev/tcp/127.0.0.1/$1" || return 1
    cat >&4
    printf 'quit\r\n' >&4
    tr -d '\r' <&4
    exec 4>&-
}
# sets <port> <first> <last> <bytes> [exptime] [noreply]: items k<first>..
# k<last>, each <bytes> long.
sets() {
    local v i
    v=$(head -c "$4" /dev/zero | tr '\0' x)
    for i in $(seq "$2" "$3"); do printf 'set k%s 0 %s %s%s\r\n%s\r\n' "$i" "${5:-0}" "$4" "${6:+ noreply}" "$v"; done | mc "$1"
}
gets() { local i; for i in $(seq "$2" "$3"); do printf 'get k%s\r\n' "$i"; done | mc "$1" | grep -c '^VALUE'; }

say 'The servers, and what each was started with.'
dc ps --format '{{.Service}}  {{.Image}}  {{.Ports}}' | sort | sed 's/^/  /'
check 'all eight running' 8 "$(dc ps -q | wc -l | tr -d ' ')"

say 'full: 8 MB, and 12 MB of items stored into it (4,000 of 3,000 bytes).'
sets 21211 1 4000 3000 0 noreply > /dev/null
printf '  read back the first and the last: %s of 2 found\n' "$({ gets 21211 1 1; gets 21211 4000 4000; } | awk '{ s += $1 } END { print s }')"
job memory full.memory MEMCACHED_PORT=21211
check 'full: its limit of 8 MB, evictions on; every page of it taken' '8388608 yes 100' "$(val full.memory max_bytes evictions=on) $(has full.memory max_bytes evictions=on) $(val full.memory allocated_pct '')"
check 'full: items evicted, each never read; the last evicted unread for seconds only' 'yes yes yes' "$(least full.memory evictions_count '' 1000) $(least full.memory evicted_unfetched_count '' 1000) $(between full.memory last_evicted_idle_seconds 0 30)"
check 'full: no store refused, evictions being on' '0' "$(val full.memory outofmemory_count '')"
job status full.status MEMCACHED_PORT=21211
check 'full: up, its version, the 4,000 sets counted' '1 yes 4000' "$(val full.status up '') $(has full.status info version=1.6.45) $(val full.status sets_count '')"

say 'roomy: 100 items kept, 20 that expire in a second; then 100 gets that hit, 50 for keys never stored, the 20 after they expired; and a 2 MB item, past its 1 MB limit (-I).'
sets 21212 1 100 500 > /dev/null
sets 21212 101 120 500 1 > /dev/null
sleep 3
printf '  found: %s of the 100 kept, %s of the 50 never stored, %s of the 20 expired\n' "$(gets 21212 1 100)" "$(gets 21212 1001 1050)" "$(gets 21212 101 120)"
printf '  the 2 MB item: %s\n' "$(sets 21212 9999 9999 2097152 | head -n 1)"
job status roomy.status MEMCACHED_PORT=21212
check 'roomy: 100 hits; 70 misses, the 20 expired among them; hit_pct 58' '100 70 20 58' "$(val roomy.status hits_count '') $(val roomy.status misses_count '') $(val roomy.status expired_gets_count '') $(val roomy.status hit_pct '')"
check 'roomy: the item too large, refused and counted' 1 "$(val roomy.status store_too_large_count '')"
check 'roomy: accepting, its connections against its limit of 1024' '1 1024 yes' "$(val roomy.status accepting '') $(val roomy.status max_connections '') $(between roomy.status connections_pct 0 5)"
job memory roomy.memory MEMCACHED_PORT=21212
check 'roomy: nothing evicted; its oldest item unused for 3 seconds or more' '0 yes' "$(val roomy.memory evictions_count '') $(least roomy.memory oldest_item_seconds '' 3)"
check 'roomy: its 100 items (the expired gone as they were read)' '100' "$(val roomy.memory items '')"

say 'noevict: 8 MB, evictions off (-M), and 4,000 items of 3,000 bytes stored into it.'
sets 21213 1 4000 3000 | sort | uniq -c | sed 's/^/  /'
job memory noevict.memory MEMCACHED_PORT=21213
check 'noevict: evictions off; nothing evicted; stores refused for want of memory' 'yes 0 yes' "$(has noevict.memory max_bytes evictions=off) $(val noevict.memory evictions_count '') $(least noevict.memory outofmemory_count '' 1)"
job status noevict.status MEMCACHED_PORT=21213
check 'noevict: the stores refused, counted' yes "$(least noevict.status store_no_memory_count '' 1)"

say 'conns: a limit of 32 connections (one thread: 16 is too few for Memcached to start), and 40 opened and held.'
(
    for i in $(seq 1 40); do exec {fd}<> /dev/tcp/127.0.0.1/21214 2> /dev/null; done
    sleep 20
) &
holder=$!
sleep 3
job status conns.held MEMCACHED_PORT=21214
check 'conns, at its limit: up, not accepting this run'"'"'s connection, and the run succeeding' '0 1 0 yes' "$(code conns.held) $(val conns.held up '') $(val conns.held accepting '') $(grep -q 'at its limit of connections' "$work/conns.held.err" && echo yes || echo no)"
job memory conns.heldmem MEMCACHED_PORT=21214
check 'conns, at its limit: memory reads up 1, and nothing else, and succeeds' '0 metric up 1' "$(code conns.heldmem) $(cat "$work/conns.heldmem.out")"
kill "$holder" 2> /dev/null
wait "$holder" 2> /dev/null
sleep 2
job status conns.status MEMCACHED_PORT=21214
check 'conns, after: connections refused at the limit, counted' 'yes 32' "$(least conns.status rejected_connections_count '' 1) $(val conns.status max_connections '')"

say 'tls: TLS only (-Z), its certificate for localhost from the run'"'"'s own CA.'
job status tls.status MEMCACHED_HOST=localhost MEMCACHED_PORT=21215 MEMCACHED_TLS=1 "MEMCACHED_CACERT=$work/tls/ca.crt"
check 'tls: read through TLS, the CA given, the name right' '0 1 yes' "$(code tls.status) $(val tls.status up '') $(has tls.status info version=1.6.45)"
job memory tls.memory MEMCACHED_HOST=localhost MEMCACHED_PORT=21215 MEMCACHED_TLS=1 "MEMCACHED_CACERT=$work/tls/ca.crt"
check 'tls: memory read through it too' yes "$(has tls.memory max_bytes '')"
job status tls.noca MEMCACHED_HOST=localhost MEMCACHED_PORT=21215 MEMCACHED_TLS=1
check 'tls, no CA given (the system'"'"'s do not trust it): the run fails, and says why' '1 yes' "$(code tls.noca) $(grep -qi 'certificate' "$work/tls.noca.err" && echo yes || echo no)"
job status tls.name MEMCACHED_HOST=127.0.0.1 MEMCACHED_PORT=21215 MEMCACHED_TLS=1 "MEMCACHED_CACERT=$work/tls/ca.crt"
check 'tls, by an address the certificate does not name: the run fails' '1 yes' "$(code tls.name) $(grep -qi 'mismatch\|verify' "$work/tls.name.err" && echo yes || echo no)"
job status tls.plain MEMCACHED_PORT=21215
check 'tls, asked without TLS: the run fails' 1 "$(code tls.plain)"
job status plain.tls MEMCACHED_HOST=localhost MEMCACHED_PORT=21212 MEMCACHED_TLS=1 "MEMCACHED_CACERT=$work/tls/ca.crt"
check 'TLS asked of a server without it: the run fails' 1 "$(code plain.tls)"
job status tls.ossl MEMCACHED_HOST=localhost MEMCACHED_PORT=21215 MEMCACHED_TLS=1 "MEMCACHED_CACERT=$work/tls/ca.crt" "MEMCACHED_OPENSSL=$(command -v openssl)"
check 'tls, MEMCACHED_OPENSSL naming the openssl to use: read' '0 1' "$(code tls.ossl) $(val tls.ossl up '')"
job status tls.noossl MEMCACHED_HOST=localhost MEMCACHED_PORT=21215 MEMCACHED_TLS=1 MEMCACHED_OPENSSL=/nonexistent/openssl
check 'tls, MEMCACHED_OPENSSL naming none: the run fails, and says so' '1 yes' "$(code tls.noossl) $(grep -q 'not found' "$work/tls.noossl.err" && echo yes || echo no)"

say 'login: a server that asks for a login (-Y).'
job status login.status MEMCACHED_PORT=21216
check 'login: the run fails, and says it is not read by this pack' '1 yes' "$(code login.status) $(grep -q 'asks for a login' "$work/login.status.err" && echo yes || echo no)"

say 'Memcached 1.5.22 and 1.6.21, each filled past its 8 MB.'
for p in 21217 21218; do sets "$p" 1 4000 3000 0 noreply > /dev/null; done
job status v15.status MEMCACHED_PORT=21217
job memory v15.memory MEMCACHED_PORT=21217
check '1.5.22: its version; no store_ counters (1.6 on); rejected connections left out (1.5 counts every close); evictions read' 'yes no no yes' "$(has v15.status info version=1.5.22) $(has v15.status store_no_memory_count '') $(has v15.status rejected_connections_count '') $(least v15.memory evictions_count '' 1000)"
job status v1621.status MEMCACHED_PORT=21218
job memory v1621.memory MEMCACHED_PORT=21218
check '1.6.21: its version, its stores counted, evictions read' 'yes yes yes' "$(has v1621.status info version=1.6.21) $(has v1621.status store_no_memory_count '') $(least v1621.memory evictions_count '' 1000)"

say 'Nothing listening, packets dropped, a name that does not resolve, a port that is not Memcached.'
job status down.status MEMCACHED_PORT=21299
check 'nothing listening: up 0, the run succeeding' '0 metric up 0' "$(code down.status) $(cat "$work/down.status.out")"
job memory down.memory MEMCACHED_PORT=21299
check 'nothing listening: memory reads up 0 too, and succeeds' '0 metric up 0' "$(code down.memory) $(cat "$work/down.memory.out")"
s=$(date +%s)
job status dropped.status MEMCACHED_HOST=10.255.255.1
check 'packets dropped: up 0 after 15 seconds, well within max_runtime (30s)' '0 metric up 0 yes' "$(code dropped.status) $(cat "$work/dropped.status.out") $([ $(( $(date +%s) - s )) -le 20 ] && echo yes || echo no)"
job status noname.status MEMCACHED_HOST=nohost.invalid
check 'a name that does not resolve: up 0' '0 metric up 0' "$(code noname.status) $(cat "$work/noname.status.out")"
job status notmc.status MEMCACHED_PORT=22
check 'a port that is not Memcached (SSH): the run fails, and says what answered' '1 yes' "$(code notmc.status) $(grep -q 'is not Memcached' "$work/notmc.status.err" && echo yes || echo no)"
check 'no process of the runs left behind' '' "$(pgrep -f 'packs/memcached/linux/' 2> /dev/null)"
check 'the keys and the login: in nothing the jobs printed' '' "$(grep -rlF -f <(secrets) "$work"/*.out "$work"/*.err 2> /dev/null)"

say 'The pack through Vigil, against roomy, and TLS against tls.'
VIGIL_IT_MEMCACHED_HOST=127.0.0.1 VIGIL_IT_MEMCACHED_PORT=21212 VIGIL_IT_MEMCACHED_DOWN_PORT=21299 \
    VIGIL_IT_MEMCACHED_TLS_HOST=localhost VIGIL_IT_MEMCACHED_TLS_PORT=21215 VIGIL_IT_MEMCACHED_CACERT=$work/tls/ca.crt \
    bash "$bk_repo/tests/integration/service-packs.sh" | grep -v '  SKIP  '
rc=${PIPESTATUS[0]}

# VIGIL_IT_MEMCACHED_HOLD=<file>: the servers stay up, the CA's certificate
# in <file>.ca, for the tests of other machines, until <file> is deleted.
if [ -n "${VIGIL_IT_MEMCACHED_HOLD-}" ]; then
    cp "$work/tls/ca.crt" "$VIGIL_IT_MEMCACHED_HOLD.ca"
    : > "$VIGIL_IT_MEMCACHED_HOLD"
    printf 'hold     the servers stay up (127.0.0.1:21211 to 21218) until %s is deleted\n' "$VIGIL_IT_MEMCACHED_HOLD"
    while [ -e "$VIGIL_IT_MEMCACHED_HOLD" ]; do sleep 5; done
    rm -f "$VIGIL_IT_MEMCACHED_HOLD.ca"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
