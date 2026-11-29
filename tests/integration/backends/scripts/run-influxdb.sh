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
# run-influxdb.sh - the influxdb pack against InfluxDB 1, 2 and 3 in trouble
# on purpose, with its evidence kept like the other runs'.
#
#   scripts/run-influxdb.sh
#
# It starts compose.influxdb.yaml and puts each InfluxDB in trouble:
# - 1.11, authentication on, at most 100 series a database: points written;
#   lines that do not parse; a database that is not there; points older
#   than their retention policy keeps; a database pushed past its series
#   limit; a continuous query into a database since dropped; a subscription
#   to a host that is not there; a query that does not parse; a wrong password.
# - 2.10: set up through its API (a bucket kept 1 hour), the same writes, a
#   wrong token, a task that fails every 10 seconds, and a restart, read
#   while it is not yet ready.
# - 3 Core (only on a processor with AVX2; elsewhere, see VIGIL_IT_INFLUXDB_V3
#   below): an admin token; lines written and rejected; requests with no
#   token; queries, and one that fails. Read with the token (i3), and with
#   no token where the server leaves its health and metrics pages open (i3o).
# Every job runs against each, and what each reads is checked; then a wrong
# token, and nothing listening. Then tests/integration/service-packs.sh runs
# the pack through Vigil, against each. The passwords and tokens are made
# here, into this run's own folder, and kept out of the evidence.
#
# VIGIL_IT_INFLUXDB_V3=<token file>: InfluxDB 3 runs elsewhere (a machine
# with AVX2), its i3 and i3o reached on 127.0.0.1:18181 and 18182 (an SSH
# tunnel), with the admin token of each in <token file> (two lines: i3's,
# then i3o's). VIGIL_IT_INFLUXDB_HOLD (below) keeps them up for other
# machines' tests.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: InfluxDB runs in containers'
for p in curl openssl; do command -v "$p" > /dev/null 2>&1 || die "$p not found"; done
file=compose.influxdb.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-influxdb-it.XXXXXX") || exit 1
chmod 700 "$work"
root=$work/none
(umask 077 && openssl rand -hex 16 > "$work/secret.v1")
export INFLUXDB_V1_PASSWORD; INFLUXDB_V1_PASSWORD=$(cat "$work/secret.v1")

v3=local
if [ -n "${VIGIL_IT_INFLUXDB_V3-}" ]; then
    v3=remote
    (umask 077 && sed -n 1p "$VIGIL_IT_INFLUXDB_V3" > "$work/secret.v3" && sed -n 2p "$VIGIL_IT_INFLUXDB_V3" > "$work/secret.v3o")
elif ! grep -qw avx2 /proc/cpuinfo 2> /dev/null && ! sysctl -n machdep.cpu.leaf7_features 2> /dev/null | grep -qw AVX2; then
    v3=none
fi
profiles='--profile v1v2'
[ "$v3" = local ] && profiles="$profiles --profile v3"
# shellcheck disable=SC2086
dc() { docker compose -p vigil-influxdb --project-directory "$bk_dir" -f "$bk_dir/$file" $profiles "$@"; }
secrets() { local f; for f in "$work"/secret.*; do [ -f "$f" ] && cat "$f"; done; }
trap 'dc down -v > /dev/null 2>&1; evidence_save $(secrets); rm -rf "$work"' EXIT

evidence_start pack-influxdb "$bk_dir/$file" "$0" "$@"
pack=$bk_repo/packs/influxdb/linux
[ "$(uname -s)" = Darwin ] && pack=$bk_repo/packs/influxdb/macos

port() { case $1 in i1) echo 18086 ;; i2) echo 18087 ;; i3) echo 18181 ;; i3o) echo 18182 ;; esac; }
url() { echo "http://127.0.0.1:$(port "$1")"; }
say() { printf '\n# %s\n' "$*"; }
# auth <server>: curl's config for the server's admin login, on its standard
# input: never on a command line.
auth() {
    case $1 in
        i1) printf 'user = "admin:%s"\n' "$(cat "$work/secret.v1")" ;;
        i2) printf 'header = "Authorization: Token %s"\n' "$(cat "$work/secret.v2")" ;;
        i3) printf 'header = "Authorization: Bearer %s"\n' "$(cat "$work/secret.v3")" ;;
        i3o) printf 'header = "Authorization: Bearer %s"\n' "$(cat "$work/secret.v3o")" ;;
    esac
}
# call <server> <method> <path> [<curl options>...]: as its admin; the code.
call() {
    local s=$1 m=$2 p=$3
    shift 3
    auth "$s" | curl -s -K - -o "$work/call.body" -w '%{http_code}' -X "$m" "$(url "$s")$p" "$@"
}
# lines <n> <format>: n lines of line protocol, %d the line's number.
lines() { local i; for i in $(seq 1 "$1"); do printf "$2\n" "$i" "$i"; done; }

pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { grep -E "^metric $2 [^ ]+( .*)?$3" "$work/$1.out" | head -n 1 | awk '{ print $3 }'; }
least() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a) ? "yes" : "no [" v "]" }'; }
has() { grep -qE "^metric $2( |$).*$3" "$work/$1.out" && echo yes || echo no; }
run() {
    printf '\n$ INFLUXDB_URL=%s bash packs/influxdb/linux/%s.sh%s\n' "$INFLUXDB_URL" "$1" "${2:+   ($2)}"
    bash "$pack/$1.sh" > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    cat "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}
quiet() { bash "$pack/$1.sh" > "$work/$1.out" 2> "$work/$1.err"; echo $?; }
# use <server> [token]: the pack's settings for it; i3 with its token.
use() {
    export INFLUXDB_URL; INFLUXDB_URL=$(url "$1")
    unset INFLUXDB_TOKEN
    if [ "${2-}" = token ]; then export INFLUXDB_TOKEN; INFLUXDB_TOKEN=$(cat "$work/secret.v3${1#i3}"); fi
}
jobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$bk_repo/packs/influxdb/pack.config")

dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'InfluxDB would not start'; }
# InfluxDB 2, at its first start: healthy (its /health says "pass") before
# it is ready (its /ready says "starting", and it refuses writes). Read at
# once, again and again, until it is ready.
use i2
seen=''
for _ in $(seq 1 1200); do
    if [ "$(quiet status)" = 0 ]; then
        case $(val status ready '') in
            0) seen=yes; cp "$work/status.out" "$work/starting.out"; break ;;
            1) break ;;
        esac
    fi
done
for s in i1 i2; do
    for _ in $(seq 1 90); do curl -s -o /dev/null "$(url "$s")/ping" && break; sleep 1; done
done
printf 'servers  %s\n' "$(dc ps --format '{{.Service}} {{.Image}}' | sort | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
case $v3 in
    local) printf 'v3       here: this processor has AVX2\n' ;;
    remote) printf 'v3       elsewhere, through a tunnel (VIGIL_IT_INFLUXDB_V3): this processor has no AVX2, which InfluxDB 3 needs\n' ;;
    none) printf 'v3       not tested here: this processor has no AVX2, which InfluxDB 3 needs (VIGIL_IT_INFLUXDB_V3 tests one elsewhere)\n' ;;
esac

say "InfluxDB 1.11 (i1): databases, writes good and bad, a series limit, a continuous query into a database dropped, a subscription to nowhere."
q1() { call i1 POST /query --data-urlencode "q=$1" > /dev/null; }
q1 'CREATE DATABASE app WITH DURATION 1h'
q1 'CREATE DATABASE capped'
# A continuous query into a database that is then dropped (one that is not
# there at all is refused when the query is made).
q1 'CREATE DATABASE rollup'
q1 'CREATE CONTINUOUS QUERY cq_lost ON app RESAMPLE EVERY 10s BEGIN SELECT mean(v) INTO rollup.autogen.cpu_10s FROM app.autogen.cpu GROUP BY time(10s), * END'
q1 'DROP DATABASE rollup'
q1 'CREATE SUBSCRIPTION sub_lost ON app.autogen DESTINATIONS ALL '"'"'http://nowhere.invalid:9090'"'"''
awk 'BEGIN { for (i = 1; i <= 200; i++) printf "cpu,host=h%d v=%d\n", i % 20, i }' > "$work/ok.lp"
split -l 50 "$work/ok.lp" "$work/ok1."
for f in "$work"/ok1.*; do c_ok=$(call i1 POST '/write?db=app' --data-binary @"$f"); done
[ "$c_ok" = 204 ] || c_ok="$c_ok: $(head -c 160 "$work/call.body")"
c_bad=$(call i1 POST '/write?db=app' --data-binary 'garbage line')
c_nodb=$(call i1 POST '/write?db=nope' --data-binary 'cpu v=1')
old=$(( ($(date +%s) - 3 * 86400) * 1000000000 ))
c_old=$(call i1 POST '/write?db=app' --data-binary "cpu,host=h1 v=1 $old")
old1_said=$(head -c 100 "$work/call.body")
lines 150 'm,s=s%d v=%d' > "$work/many.lp"
c_cap=$(call i1 POST '/write?db=capped' --data-binary @"$work/many.lp")
cap_said=$(head -c 120 "$work/call.body")
for _ in 1 2 3; do call i1 POST /query --data-urlencode 'db=app' --data-urlencode 'q=SELECT count(v) FROM cpu' > /dev/null; done
c_q=$(call i1 POST /query --data-urlencode 'q=SELECT nope(')
c_pw=$(printf 'user = "admin:wrong"\n' | curl -s -K - -o /dev/null -w '%{http_code}' "$(url i1)/query?q=SHOW+DATABASES")
printf 'i1       200 points (HTTP %s); a line that does not parse (%s); database nope (%s); a point 3 days old in a 1 h policy (%s: %s); 150 series in capped, limit 100 (%s: %s); a query that does not parse (%s); a wrong password (%s)\n' \
    "$c_ok" "$c_bad" "$c_nodb" "$c_old" "$old1_said" "$c_cap" "$cap_said" "$c_q" "$c_pw"

say "InfluxDB 2.10 (i2): set up through its API; writes good and bad; a wrong token; a task that fails."
for _ in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' "$(url i2)/ready")" = 200 ] && break; sleep 1; done
(umask 077 && openssl rand -hex 32 > "$work/secret.v2" && openssl rand -hex 16 > "$work/secret.v2pw")
(umask 077 && printf '{"username":"admin","password":"%s","org":"vigil","bucket":"app","retentionPeriodSeconds":3600,"token":"%s"}' \
    "$(cat "$work/secret.v2pw")" "$(cat "$work/secret.v2")" > "$work/secret.setup")
c_setup=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$(url i2)/api/v2/setup" -H 'Content-Type: application/json' --data-binary @"$work/secret.setup")
rm -f "$work/secret.setup"
c_ok=$(call i2 POST '/api/v2/write?org=vigil&bucket=app' --data-binary @"$work/ok.lp")
c_bad=$(call i2 POST '/api/v2/write?org=vigil&bucket=app' --data-binary 'garbage line')
c_nodb=$(call i2 POST '/api/v2/write?org=vigil&bucket=nope' --data-binary 'cpu v=1')
c_old=$(call i2 POST '/api/v2/write?org=vigil&bucket=app' --data-binary "cpu,host=h1 v=1 $old")
old_said=$(head -c 120 "$work/call.body")
c_tok=$(printf 'header = "Authorization: Token wrong"\n' | curl -s -K - -o /dev/null -w '%{http_code}' -X POST "$(url i2)/api/v2/write?org=vigil&bucket=app" --data-binary 'cpu v=1')
# Its JSON comes indented, over many lines.
orgid=$(call i2 GET '/api/v2/orgs?org=vigil' > /dev/null; grep -o '"id": *"[0-9a-f]\{16\}"' "$work/call.body" | head -n 1 | cut -d'"' -f4)
flux='option task = {name: \"fails\", every: 10s}\nfrom(bucket: \"nowhere\") |> range(start: -1m) |> to(bucket: \"app\")'
c_task=$(call i2 POST /api/v2/tasks -H 'Content-Type: application/json' --data-binary "{\"orgID\":\"$orgid\",\"flux\":\"$flux\"}")
[ "$c_task" = 201 ] || c_task="$c_task: $(head -c 160 "$work/call.body")"
for _ in 1 2 3; do call i2 POST '/api/v2/query?org=vigil' -H 'Content-Type: application/vnd.flux' --data-binary 'from(bucket:"app") |> range(start:-1h) |> count()' > /dev/null; done
c_q=$(call i2 POST '/api/v2/query?org=vigil' -H 'Content-Type: application/vnd.flux' --data-binary 'from(bucket:')
printf 'i2       set up (HTTP %s); 200 points (%s); a line that does not parse (%s); bucket nope (%s); a point 3 days old in a 1 h bucket (%s: %s); a wrong token (%s); a task that fails every 10 s (%s); a query that does not parse (%s)\n' \
    "$c_setup" "$c_ok" "$c_bad" "$c_nodb" "$c_old" "$old_said" "$c_tok" "$c_task" "$c_q"

if [ "$v3" != none ]; then
    say "InfluxDB 3 Core (i3, i3o): lines written and rejected; requests with no token; queries, and one that fails."
    for s in i3 i3o; do
        if [ "$v3" = local ]; then
            for _ in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' "$(url "$s")/ping")" != 000 ] && break; sleep 1; done
            (umask 077 && dc exec -T "$s" influxdb3 create token --admin 2>&1 | grep -o 'apiv3_[A-Za-z0-9_-]*' | head -n 1 > "$work/secret.v3${s#i3}")
        fi
        c_ok=$(call "$s" POST '/api/v3/write_lp?db=app' --data-binary @"$work/ok.lp")
        c_bad=$(call "$s" POST '/api/v3/write_lp?db=app' --data-binary "$(printf 'cpu,host=x v=1\ngarbage line\nalso bad')")
        bad_said=$(head -c 100 "$work/call.body")
        c_none=''
        for _ in 1 2 3 4 5; do c_none=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$(url "$s")/api/v3/write_lp?db=app" --data-binary 'cpu v=1'); done
        for _ in 1 2 3; do call "$s" GET '/api/v3/query_sql?db=app&q=SELECT+count(*)+FROM+cpu' > /dev/null; done
        c_q=$(call "$s" GET '/api/v3/query_sql?db=app&q=SELECT+nope+FROM')
        c_qdb=$(call "$s" GET '/api/v3/query_sql?db=nope&q=SELECT+1')
        printf '%-8s an admin token; 200 lines (HTTP %s); 3 lines, 2 that do not parse (%s: %s); 5 writes with no token (%s); a query that does not parse (%s); database nope (%s)\n' \
            "$s" "$c_ok" "$c_bad" "$bad_said" "$c_none" "$c_q" "$c_qdb"
    done
fi

# The continuous query runs every 10 seconds, the task too, the
# subscription with each write: give them time to fail.
sleep 30
call i1 POST '/write?db=app' --data-binary @"$work/ok.lp" > /dev/null


# VIGIL_IT_INFLUXDB_PAGES=<dir>: save each server's pages there (to write
# the pack's tables from), and stop.
if [ -n "${VIGIL_IT_INFLUXDB_PAGES-}" ]; then
    mkdir -p "$VIGIL_IT_INFLUXDB_PAGES"
    for s in i1 i2; do
        for p in ping health ready metrics debug/vars; do
            curl -s -o "$VIGIL_IT_INFLUXDB_PAGES/$s-${p//\//_}" "$(url "$s")/$p"
        done
    done
    if [ "$v3" != none ]; then
        for p in ping health ready metrics; do
            auth i3 | curl -s -K - -o "$VIGIL_IT_INFLUXDB_PAGES/i3-$p" "$(url i3)/$p"
            curl -s -o "$VIGIL_IT_INFLUXDB_PAGES/i3o-$p" "$(url i3o)/$p"
        done
    fi
    printf 'pages    saved in %s\n' "$VIGIL_IT_INFLUXDB_PAGES"
    exit 0
fi

servers='i1 i2'
[ "$v3" != none ] && servers="$servers i3 i3o"
for s in $servers; do
    say "$s: every job, as the pack's scripts print it."
    case $s in i3) use i3 token ;; *) use "$s" ;; esac
    for j in $jobs; do run "$j"; cp "$work/$j.out" "$work/$s.$j.out"; cp "$work/$j.err" "$work/$s.$j.err"; done
    for j in $jobs; do check "$s: $j runs, and says nothing on stderr" 'exit 0' "$(cat "$work/$s.$j.err")"; done
done

say "What they read."
check 'i1: InfluxDB 1, healthy, its uptime' 'yes 1 yes' "$(has i1.status info 'line=1.x') $(val i1.status health '') $(has i1.status uptime_seconds '')"
check 'i1: points written; dropped (outside retention, past the series limit): 151' 'yes 151' "$(least i1.writes points_written_count '' 400) $(val i1.writes points_dropped_count '')"
check 'i1: the write past the series limit, an error writing to its shards' yes "$(least i1.writes write_errors_count '' 1)"
check 'i1: queries counted and timed; requests refused (4xx); the wrong password' 'yes yes yes 1' "$(least i1.queries queries_count '' 4) $(has i1.queries query_avg_ms '') $(least i1.queries client_errors_count '' 4) $(val i1.queries auth_failed_count '')"
check 'i1: app, capped, _internal (rollup dropped); series, the most in one database; shards on disk' '3 yes yes yes yes' "$(val i1.storage databases '') $(least i1.storage series '' 20) $(least i1.storage series_max_database '' 20) $(least i1.storage shards '' 1) $(least i1.storage disk_bytes '' 1)"
check 'i1: the continuous query into a database dropped, failing' yes "$(least i1.tasks continuous_queries_failed_count '' 1)"
check 'i1: the subscription to nowhere: one, its sends failing, nothing delivered' '1 yes 0' "$(val i1.tasks subscriptions '') $(least i1.tasks subscription_failures_count '' 1) $(val i1.tasks subscription_points_count '')"
check 'i2: InfluxDB 2, healthy, ready, no check failing' 'yes 1 1 0' "$(has i2.status info 'line=2.x') $(val i2.status health '') $(val i2.status ready '') $(val i2.status health_checks_failed '')"
check 'i2: points written; the one outside its bucket'"'"'s retention dropped' 'yes 1' "$(least i2.writes points_written_count '' 200) $(val i2.writes points_dropped_count '')"
check 'i2: write requests refused: the line that does not parse, the bucket not there, the old point (not the wrong token)' '4 3' "$(val i2.writes write_requests_count '') $(val i2.writes write_requests_failed_count '')"
check 'i2: queries that failed (the one that does not parse, the task'"'"'s); requests refused' 'yes yes' "$(least i2.queries queries_failed_count '' 2) $(least i2.queries client_errors_count '' 4)"
check 'i2: app, _monitoring, _tasks; series' '3 yes' "$(val i2.storage buckets '') $(least i2.storage series '' 20)"
c=$(val i2.tasks task_runs_count '')
check 'i2: the task that fails: every run failed' "yes $c" "$(least i2.tasks task_runs_failed_count '' 2) $(val i2.tasks task_runs_failed_count '')"
if [ "$v3" != none ]; then
    for s in i3 i3o; do
        check "$s: InfluxDB 3 Core, healthy, its uptime" 'yes 1 yes' "$(has "$s.status" info 'line=3-core') $(val "$s.status" health '') $(has "$s.status" uptime_seconds '')"
        check "$s: lines written; the 2 that do not parse rejected" 'yes yes' "$(least "$s.writes" points_written_count '' 201) $(least "$s.writes" points_failed_count '' 2)"
        check "$s: write requests refused: the bad lines, the 5 with no token" yes "$(least "$s.writes" write_requests_failed_count '' 6)"
        check "$s: a query failed; requests refused" 'yes yes' "$(least "$s.queries" queries_failed_count '' 1) $(least "$s.queries" client_errors_count '' 6)"
        o=$(val "$s.storage" object_store_errors_count '')
        use "$s" $([ "$s" = i3 ] && echo token)
        sleep 5
        quiet storage > /dev/null
        check "$s: its query memory read; its object store's errors read (the files a new server looks for), and not moving" "yes yes $o" "$(has "$s.queries" query_memory_used_pct '') $([ -n "$o" ] && echo yes || echo no) $(val storage object_store_errors_count '')"
    done
    say "InfluxDB 3 with no token, where its pages ask one (i3)."
    use i3
    bash "$pack/status.sh" > "$work/notoken.out" 2>&1
    check 'i3, no token: the run fails, saying the login may not read it' '1 yes' "$? $(grep -q 'may not read it' "$work/notoken.out" && echo yes || echo no)"
    sed 's/^/        /' "$work/notoken.out"
fi

say "InfluxDB 2, at its first start: healthy before it is ready."
[ -f "$work/starting.out" ] && cat "$work/starting.out"
check 'i2, starting: up, healthy, and not ready' 'yes 1 1 0' "${seen:-no} $(val starting up '') $(val starting health '') $(val starting ready '')"

say "Nothing listening."
INFLUXDB_URL=http://127.0.0.1:18099 bash "$pack/writes.sh" > "$work/down.out" 2>&1
check 'nothing listening: up 0, the run succeeding' '0 metric up 0' "$? $(cat "$work/down.out")"
check 'the passwords and tokens: in nothing the jobs printed' '' "$(grep -rlF -f <(secrets) "$work"/*.out "$work"/*.err 2> /dev/null)"

say "The pack through Vigil, against i1 (InfluxDB 1) and, for up 0, a port nothing listens on."
export VIGIL_IT_OBS_INFLUXDB="INFLUXDB_URL=$(url i1)" VIGIL_IT_OBS_INFLUXDB_DOWN=INFLUXDB_URL=http://127.0.0.1:18099
unset INFLUXDB_URL INFLUXDB_TOKEN
bash "$bk_repo/tests/integration/service-packs.sh"
rc=$?

# VIGIL_IT_INFLUXDB_HOLD=<file>: the servers stay up, i3's and i3o's tokens
# in <file>.d/ (this account's alone), for the tests of other machines,
# until <file> is deleted.
if [ -n "${VIGIL_IT_INFLUXDB_HOLD-}" ]; then
    (umask 077 && mkdir -p "$VIGIL_IT_INFLUXDB_HOLD.d" && for f in "$work"/secret.v3 "$work"/secret.v3o; do [ -f "$f" ] && cp "$f" "$VIGIL_IT_INFLUXDB_HOLD.d/"; done)
    : > "$VIGIL_IT_INFLUXDB_HOLD"
    printf 'hold     the servers stay up (i1 18086, i2 18087%s) until %s is deleted\n' "$([ "$v3" = local ] && echo ', i3 18181, i3o 18182')" "$VIGIL_IT_INFLUXDB_HOLD"
    while [ -e "$VIGIL_IT_INFLUXDB_HOLD" ]; do sleep 5; done
    rm -rf "$VIGIL_IT_INFLUXDB_HOLD.d"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
