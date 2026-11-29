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
# run-sybase.sh - the sybase pack against SAP ASE 16.0 in trouble on
# purpose, with its evidence kept like the other runs'.
#
#   scripts/run-sybase.sh
#
# One server, ASE1, from compose.sybase.yaml. Docker may be another
# machine's (DOCKER_HOST): the repository goes into the server's
# container, and the pack runs there, with the container's own isql, as
# the account vigil.
#
# As sa: a login with mon_role only, as packs/sybase/README.md says, and
# one without it; monitoring and the error log pipe on; a database, sales,
# with its log on a device of its own, and a Rep Agent for a replication
# server that is not there, which stops and leaves its log held; one made
# for load, one read only, and one, fill, whose log is filled until it is
# full. Then, while the jobs run: a session holds a row of sales with its
# transaction open, another waits for it, two deadlock, and idle sessions
# take most of the connections the server allows (Developer Edition: 25).
# Every job is run and what it reads is checked; then a wrong password,
# nothing listening, the login without mon_role, and the password on no
# process's command line. Then tests/integration/service-packs.sh runs the
# pack through Vigil, in the container, as vigil. The passwords are made
# here, into this run's own folder, and kept out of the evidence.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: ASE runs in a container'
command -v openssl > /dev/null 2>&1 || die 'openssl not found'
# Git Bash would turn the container's paths (/opt/sybase, /repo) into
# Windows ones; so, there, the Compose file's own path as Windows has it.
export MSYS_NO_PATHCONV=1
dc_dir=$bk_dir
command -v cygpath > /dev/null 2>&1 && dc_dir=$(cygpath -m "$bk_dir")
file=compose.sybase.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-sybase-it.XXXXXX") || exit 1
root=$work/none
dc() { docker compose -p vigil-sybase --project-directory "$dc_dir" -f "$dc_dir/$file" "$@"; }
for n in monitor nomon; do (umask 077 && printf 'Vg%s\n' "$(openssl rand -hex 12)" > "$work/$n.pw"); done
pw=$(cat "$work/monitor.pw")
trap 'dc down -v -t 30 > /dev/null 2>&1; evidence_save "$pw" "$(cat "$work/nomon.pw")"; rm -rf "$work"' EXIT

dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
evidence_start pack-sybase "$bk_dir/$file" "$0" "$@"
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the server would not start'; }
ctr=$(dc ps -q ase1)
for _ in $(seq 1 60); do docker logs "$ctr" 2>&1 | grep -q 'ASE ASE1 is up' && break; sleep 5; done
docker logs "$ctr" 2>&1 | grep -q 'ASE ASE1 is up' || { docker logs --tail 30 "$ctr"; die 'ASE did not start'; }

# as_sa: a batch on standard input, as sa, the password read in the
# container from the image's own build file.
as_sa() {
    docker exec -i "$ctr" bash -c '. /opt/sybase/SYBASE.sh > /dev/null; { sed -n "s/^sqlsrv.sa_password: *//p" /opt/sybase/ASE-16_0/sybase-ase.rs; cat; } | isql -Usa -SMYSYBASE -b -w 2000'
}
# in_bg <name>: a batch on standard input, run as sa in the background
# until it ends (or the container does).
in_bg() {
    docker exec -i "$ctr" sh -c "cat > /tmp/$1.sql"
    docker exec -d "$ctr" bash -c ". /opt/sybase/SYBASE.sh > /dev/null; { sed -n 's/^sqlsrv.sa_password: *//p' /opt/sybase/ASE-16_0/sybase-ase.rs; cat /tmp/$1.sql; } | isql -Usa -SMYSYBASE -b -w 2000 > /tmp/$1.out 2>&1"
}

printf 'server   %s\n' "$(printf 'set nocount on\ngo\nselect @@version\ngo\n' | as_sa | tr -s ' ' | sed 's/^ //' | grep -v '^$' | tail -n 1)"
printf 'isql     %s\n' "$(docker exec "$ctr" /opt/sybase/OCS-16_0/bin/isql -v 2>&1 | head -n 1)"
printf 'machine  %s, in Docker (%s, %s CPUs, %s MB)\n' "$(docker exec "$ctr" cat /etc/redhat-release 2> /dev/null)" \
    "$(docker info --format '{{.OperatingSystem}}' 2> /dev/null)" "$(docker info --format '{{.NCPU}}' 2> /dev/null)" \
    "$(( $(docker info --format '{{.MemTotal}}' 2> /dev/null || echo 0) / 1048576 ))"

# The repository, into the container (Docker may be another machine's).
docker exec "$ctr" mkdir -p /repo
tar -C "$bk_repo" --exclude=./.git --exclude=./.temp --exclude=./tests/integration/backends/reports -cf - . | docker cp - "$ctr:/repo"
docker exec "$ctr" chown -R vigil /repo

# The logins, the settings the README asks for, the databases, and what
# each holds. A table locks its pages by default (allpages): sales' locks
# rows, so that two sessions on two rows meet only where they mean to.
{ cat << 'SQL'
sp_configure 'enable monitoring', 1
go
sp_configure 'errorlog pipe max messages', 1000
go
sp_configure 'errorlog pipe active', 1
go
disk init name = 'app_data', physname = '/opt/sybase/data/app_data.dat', size = '160m'
go
disk init name = 'app_log', physname = '/opt/sybase/data/app_log.dat', size = '60m'
go
create database sales on app_data = '60m' log on app_log = '20m'
go
create database fill on app_data = '24m' log on app_log = '6m'
go
create database ro on app_data = '24m' log on app_log = '4m'
go
create database forload on app_data = '24m' log on app_log = '4m' for load
go
sp_dboption ro, 'read only', true
go
use sales
go
create table t (id int primary key, v int) lock datarows
go
insert t values (1, 0) insert t values (2, 0) insert t values (3, 0)
go
use fill
go
create table f (c char(1900))
go
use master
go
SQL
printf "create login vigil_monitor with password '%s'\ngo\ngrant role mon_role to vigil_monitor\ngo\n" "$pw"
printf "create login vigil_nomon with password '%s'\ngo\n" "$(cat "$work/nomon.pw")"
} | as_sa > "$work/setup.out" 2>&1
grep -E '^Msg [0-9]+, Level (1[1-9]|2[0-9])' -A 2 "$work/setup.out" && die 'the setup failed'
# A Rep Agent, configured from within its database, for a replication
# server that is not there.
printf "sp_configure 'enable rep agent threads', 1\ngo\nuse sales\ngo\nsp_config_rep_agent sales, 'enable', 'REPSRV', 'sa', 'none'\ngo\nsp_start_rep_agent sales\ngo\n" |
    as_sa > "$work/rep.out" 2>&1
grep -E '^Msg [0-9]+, Level (1[1-9]|2[0-9])' -A 2 "$work/rep.out" && die 'the Rep Agent setup failed'
# Backups, through the Backup Server: sales, and then its log; ro, to a
# folder that is not there.
printf "dump database sales to '/opt/sybase/dumps/sales.dmp'\ngo\ndump tran sales to '/opt/sybase/dumps/sales.trn'\ngo\ndump database ro to '/opt/sybase/none/ro.dmp'\ngo\n" |
    as_sa > "$work/dumps.out" 2>&1
echo 'dumps    the Backup Server:'
grep -E 'DUMP is complete|failed|Msg 8009' "$work/dumps.out" | cut -c 1-200 | sed 's/^/  /'
echo 'set up   logins vigil_monitor (mon_role) and vigil_nomon; monitoring and the error log pipe on'
echo '         databases sales (a Rep Agent for REPSRV, a replication server that is not there), fill (6 MB of log), ro (read only), forload (made for load)'

# The trouble, in the background: a log filled until full (its session
# waits there), a row held with its transaction open, a session waiting
# for it, two that deadlock, and idle sessions.
in_bg fill << 'SQL'
use fill
go
while 1 = 1 insert f values ('x')
go
SQL
in_bg holder << 'SQL'
use sales
go
begin tran
update t set v = v + 1 where id = 1
waitfor delay '00:20:00'
commit
go
SQL
sleep 2
in_bg waiter << 'SQL'
use sales
go
update t set v = v + 1 where id = 1
go
SQL
printf "use sales\ngo\nbegin tran\nupdate t set v = v + 1 where id = 2\nwaitfor delay '00:00:03'\nupdate t set v = v + 1 where id = 3\ncommit\ngo\n" | in_bg dl1
printf "use sales\ngo\nbegin tran\nupdate t set v = v + 1 where id = 3\nwaitfor delay '00:00:03'\nupdate t set v = v + 1 where id = 2\ncommit\ngo\n" | in_bg dl2
for i in $(seq 1 17); do printf "waitfor delay '00:20:00'\ngo\n" | in_bg "idle$i"; done
echo 'trouble  fill: inserting until its log is full; sales: a row held with its transaction open, a session waiting for it, two sessions that deadlock; 17 idle sessions'
for _ in $(seq 1 60); do docker exec "$ctr" grep -q 'waiting for space to become available in the log segment for database fill' /opt/sybase/ASE-16_0/install/MYSYBASE.log && break; sleep 2; done
sleep 20
echo 'the error log, as ASE wrote it:'
docker exec "$ctr" grep -E "Rep Agent|RepAgent\(4\): (Failed|This)|deadlock|fallen critically low|sp_thresholdaction|waiting for space" /opt/sybase/ASE-16_0/install/MYSYBASE.log |
    cut -c 1-200 | sed 's/^/  /'

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
# run <name> <job> [<login> <password file> [<server>]]: the job as
# vigil, its password on standard input.
run() {
    printf '\n$ bash packs/sybase/linux/%s.sh   (as vigil; SYBASE_USER=%s SYBASE_SERVER=%s)\n' "$2" "${3:-vigil_monitor}" "${5:-localhost:5000}"
    docker exec -i -u vigil -e SYBASE_SERVER="${5:-localhost:5000}" -e SYBASE_USER="${3:-vigil_monitor}" \
        -e SYBASE_ISQL=/opt/sybase/OCS-16_0/bin/isql "$ctr" \
        bash -c 'read -r SYBASE_PASSWORD; export SYBASE_PASSWORD; bash /repo/packs/sybase/linux/'"$2"'.sh' < "${4:-$work/monitor.pw}" > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    # sp_monitorconfig's resources: the first five of some forty.
    awk '/^metric resource_/ { if (++r == 11) print "(... " "every resource, used and reused)"; if (r > 10) next } { print }' "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}
# val <out> <metric> [<tag>]: its value; tags: its other tags.
val() { awk -v m="$2" -v t="${3-}" '$1 == "metric" && $2 == m && (t == "" ? NF == 3 : index(" " $0 " ", " " t " ")) { print $3; exit }' "$work/$1.out"; }
tags() { awk -v m="$2" -v t="$3" '$1 == "metric" && $2 == m && index(" " $0 " ", " " t " ") { $1 = $2 = $3 = ""; sub(/^ +/, ""); print; exit }' "$work/$1.out"; }
between() { awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN { print (v != "" && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }

say 'The status job.'
run status status
check 'it runs as vigil, with mon_role only' 'exit 0' "$(tail -n 1 "$work/status.err")"
check 'up; the server by name, its version' '1 server=ASE1 version=16.0_SP02_PL02' "$(val status up) $(tags status info server=ASE1)"
check 'uptime and engines read' 'yes yes' "$(between "$(val status uptime_seconds)" 1 86400) $(between "$(val status engines)" 1 64)"
check 'most connections taken: 20 or more of the 25 allowed' 'yes 25 yes' "$(between "$(val status connections)" 20 25) $(val status connections_max) $(between "$(val status connections_pct)" 80 100)"
check 'one session blocked, for seconds, by one head' '1 yes 1' "$(val status blocked) $(between "$(val status longest_blocked_seconds)" 1 600) $(val status blockers)"
check 'open transactions: the held row, and the filling log; the oldest in seconds' 'yes yes' "$(between "$(val status open_transactions)" 2 10) $(between "$(val status oldest_transaction_seconds)" 20 600)"
check 'monitoring on; the deadlock counted; transactions counted' '1 yes yes' "$(val status monitoring) $(between "$(val status deadlocks_count)" 1 100) $(between "$(val status transactions_count)" 1 1e12)"
check 'the data cache: its hit rate, its reads, those from disk' 'yes yes yes' \
    "$(between "$(val status cache_hit_pct cache=default_data_cache)" 1 100) $(between "$(val status cache_logical_reads_count cache=default_data_cache)" 1 1e15) $(between "$(val status cache_physical_reads_count cache=default_data_cache)" 1 1e15)"
check 'each resource against its limit: user connections, as the connections say' 'yes yes' \
    "$(between "$(val status resource_used_pct resource=number_of_user_connection)" 80 100) $(grep -c '^metric resource_reuse_count ' "$work/status.out" | awk '{ print ($1 > 10) ? "yes" : "no" }')"
check 'max online engines, at 100 by design, left out' none "$(val status resource_used_pct resource=max_online_engines | grep . || echo none)"

say 'The databases job.'
run databases databases
check 'it runs' 'exit 0' "$(tail -n 1 "$work/databases.err")"
check 'every database counted' 10 "$(val databases databases)"
check 'sales online; ro online, read only; forload not, loading' '1 state=online 1 state=read_only 0 state=loading' \
    "$(val databases online db=sales) $(tags databases online db=sales | cut -d' ' -f2) $(val databases online db=ro) $(tags databases online db=ro | cut -d' ' -f2) $(val databases online db=forload) $(tags databases online db=forload | cut -d' ' -f2)"
check 'sales: its data and log read, each from its own pieces' 'yes yes yes yes' \
    "$(between "$(val databases data_used_pct db=sales)" 0.01 50) $(between "$(val databases data_free_bytes db=sales)" 1e7 7e7) $(between "$(val databases log_used_pct db=sales)" 0.01 50) $(between "$(val databases log_free_bytes db=sales)" 1e6 3e7)"
check 'fill: its log full (at its last-chance threshold, short of 100), and a task waiting for it' '1 yes 1' \
    "$(val databases log_full db=fill) $(between "$(val databases log_used_pct db=fill)" 80 100) $(val databases log_suspended_processes db=fill)"
check 'sales: dumped, and its log: seconds ago; none running' 'yes yes 0' \
    "$(between "$(val databases tran_dump_seconds db=sales)" 0 600) $(between "$(val databases last_backup_seconds db=sales)" 0 600) $(val databases backup_running db=sales)"
check 'fill: never dumped, its log kept for dumps: the time since it was made' yes "$(between "$(val databases tran_dump_seconds db=fill)" 1 3600)"
check 'master (data and log together): data only, no log of its own' 'yes none' "$(between "$(val databases data_used_pct db=master)" 0.01 100) $(val databases log_used_pct db=master | grep . || echo none)"
check 'sales: the held row is its oldest transaction' yes "$(between "$(val databases oldest_transaction_seconds db=sales)" 20 600)"
check 'sales: replicated, its Rep Agent stopped, its log held since' '0 yes' "$(val databases rep_agent_running db=sales) $(between "$(val databases replication_hold_seconds db=sales)" 20 3600)"
check 'app_data: 160 MB, of which the databases took 132 MB (83%)' '167772160 yes' "$(val databases device_size_bytes device=app_data) $(between "$(val databases device_used_pct device=app_data)" 80 86)"
check 'the dump of ro failed, and is read failed; that of sales did not' '1 0' "$(val databases backup_failed db=ro) $(val databases backup_failed db=sales)"

say 'The errors job: the last 5 minutes of the error log.'
run errors errors
check 'it runs; the error log readable' 'exit 0 1' "$(tail -n 1 "$work/errors.err") $(val errors readable)"
check 'the log at its last-chance threshold, and the task waiting for it' yes "$(between "$(val errors log_suspends)" 1 1000)"
check 'sp_thresholdaction, which the threshold calls, not found (2812, severity 16)' 'yes number=2812 severity=16' \
    "$(between "$(val errors error_count number=2812)" 1 100) $(tags errors error_count number=2812)"
check 'the failed dump is not in the error log: its error (8009) went to whoever ran it' none "$(val errors error_count number=8009 | grep . || echo none)"
check 'the Rep Agent: its connection failed (9214), and it aborted (9261, severity 20: severe)' 'yes yes number=9261 severity=20 yes' \
    "$(between "$(val errors error_count number=9214)" 1 100) $(between "$(val errors error_count number=9261)" 1 100) $(tags errors error_count number=9261) $(between "$(val errors severe_errors)" 1 100)"

say 'A wrong password, nothing listening, a login without mon_role.'
printf 'wrong\n' > "$work/monitor_bad.pw"
run badpw status vigil_monitor "$work/monitor_bad.pw"
check 'a wrong password: the run fails, and says the login was refused' 'exit 1 yes' "$(tail -n 1 "$work/badpw.err") $(grep -q 'refused the login' "$work/badpw.err" && echo yes || echo no)"
run down status vigil_monitor "$work/monitor.pw" localhost:5999
check 'nothing listening: up 0, unreachable, the run succeeding' 'metric up 0 reason=unreachable exit 0' "$(cat "$work/down.out") $(tail -n 1 "$work/down.err")"
run nomon status vigil_nomon "$work/nomon.pw"
check 'without mon_role: monitoring 0, no resources, the rest read' 'exit 0 0 0 1 1' \
    "$(tail -n 1 "$work/nomon.err") $(val nomon monitoring) $(grep -c '^metric resource_' "$work/nomon.out") $(val nomon up) $(val nomon blocked)"
run nomondb databases vigil_nomon "$work/nomon.pw"
check 'without mon_role, the databases still read, but for what needs it' 'exit 0 yes none' \
    "$(tail -n 1 "$work/nomondb.err") $(between "$(val nomondb data_used_pct db=sales)" 0.01 50) $(val nomondb log_suspended_processes db=fill | grep . || echo none)"
run nomonerr errors vigil_nomon "$work/nomon.pw"
check 'without mon_role, the error log not readable, and said so' 'exit 0 metric readable 0' "$(tail -n 1 "$work/nomonerr.err") $(cat "$work/nomonerr.out")"

say 'The password on no command line, while a job runs.'
docker exec -i "$ctr" sh -c 'cat > /tmp/vigil.pw; chown vigil /tmp/vigil.pw; chmod 600 /tmp/vigil.pw' < "$work/monitor.pw"
docker exec -d -u vigil -e SYBASE_SERVER=localhost:5000 -e SYBASE_ISQL=/opt/sybase/OCS-16_0/bin/isql "$ctr" \
    bash -c 'read -r SYBASE_PASSWORD < /tmp/vigil.pw; export SYBASE_PASSWORD; for i in 1 2 3 4 5 6 7 8; do bash /repo/packs/sybase/linux/status.sh > /dev/null; done; rm -f /tmp/vigil.pw'
seen=no
for _ in $(seq 1 20); do
    docker exec "$ctr" sh -c 'cat /proc/[0-9]*/cmdline 2> /dev/null | tr "\0" " "' | grep -qF -- "$pw" && seen=yes
    sleep 0.2
done
check 'the password is on no process'"'"'s command line' no "$seen"

say 'The pack through Vigil, in the container, as vigil.'
docker exec -i -u vigil -e VIGIL_IT_SYBASE_SERVER=localhost:5000 -e VIGIL_IT_SYBASE_ISQL=/opt/sybase/OCS-16_0/bin/isql "$ctr" \
    bash -c 'read -r VIGIL_IT_SYBASE_PASSWORD; export VIGIL_IT_SYBASE_PASSWORD; bash /repo/tests/integration/service-packs.sh' < "$work/monitor.pw"
rc=$?

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
