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
# run-db2.sh - the db2 pack against IBM Db2 12.1 in trouble on purpose,
# with HADR, its evidence kept like the other runs'.
#
#   scripts/run-db2.sh
#
# compose.db2.yaml: db2a, with TESTDB, and db2b; the pack runs in client,
# with IBM's CLI driver, as the account vigil. TESTDB is put in HADR (db2a
# the primary, db2b the standby, NEARSYNC). On db2a, a second database,
# TRBDB, with small logs, is put in trouble: a row held with its
# transaction open, a session waiting for it, two that deadlock, a lock
# escalation; a tablespace that cannot grow, filled; one left backup
# pending by a LOAD ... COPY NO; a backup that fails; and a transaction
# that fills the log and holds it. Then HADR: the standby cut off (paused)
# while the primary writes, then back. Every job is run and what it reads
# is checked; then a wrong password, nothing listening, a user without the
# role, the standby asked, and the password on no process's command line.
# Then tests/integration/service-packs.sh runs the pack through Vigil, in
# the client, as vigil. The passwords are made here, into this run's own
# folder, and kept out of the evidence.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: Db2 runs in a container'
command -v openssl > /dev/null 2>&1 || die 'openssl not found'
file=compose.db2.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-db2-it.XXXXXX") || exit 1
root=$work/none
for n in instance monitor norole; do (umask 077 && printf 'Vg%s\n' "$(openssl rand -hex 12)" > "$work/$n.pw"); done
export DB2_INSTANCE_PASSWORD; DB2_INSTANCE_PASSWORD=$(cat "$work/instance.pw")
pw=$(cat "$work/monitor.pw")
dc() { docker compose -p vigil-db2 --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
trap 'dc down -v -t 30 > /dev/null 2>&1; evidence_save "$pw" "$DB2_INSTANCE_PASSWORD" "$(cat "$work/norole.pw")"; rm -rf "$work"' EXIT

dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the client would not build'; }
evidence_start pack-db2 "$bk_dir/$file" "$0" "$@"
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the servers would not start'; }
a=$(dc ps -q db2a)
b=$(dc ps -q db2b)
c=$(dc ps -q client)
for s in "$a" "$b"; do
    for _ in $(seq 1 120); do docker logs "$s" 2>&1 | grep -q 'Setup has completed' && break; sleep 10; done
    docker logs "$s" 2>&1 | grep -q 'Setup has completed' || { docker logs --tail 30 "$s"; die 'Db2 did not start'; }
done

# inst <container> <commands>: as the instance owner. db2's connection is
# its parent process's: never run db2 in a pipe or a subshell here.
inst() { docker exec "$1" su - db2inst1 -c "$2"; }
# in_bg <name> <commands>: the same, in the background, until they end.
in_bg() { docker exec -d "$a" su - db2inst1 -c "$2 > /tmp/$1.out 2>&1"; }

printf 'server   %s\n' "$(inst "$a" 'db2level' | sed -n 's/.*Informational tokens are "\(DB2 v[0-9.]*\)".*/\1/p')"
printf 'driver   %s\n' "$(docker exec -e LD_LIBRARY_PATH=/opt/clidriver/lib "$c" /opt/clidriver/bin/db2level 2>&1 | sed -n 's/.*Informational tokens are "\(DB2 v[0-9.]*\)".*/\1/p') (IBM Data Server Driver for ODBC and CLI)"
printf 'machine  %s, in Docker (%s, %s CPUs, %s MB)\n' "$(docker exec "$a" sed -n 's/^PRETTY_NAME="\(.*\)"/\1/p' /etc/os-release)" \
    "$(docker info --format '{{.OperatingSystem}}' 2> /dev/null)" "$(docker info --format '{{.NCPU}}' 2> /dev/null)" \
    "$(( $(docker info --format '{{.MemTotal}}' 2> /dev/null || echo 0) / 1048576 ))"

# The monitoring user, an account of the machines' (Db2 authenticates
# against them), on both; one without the role.
for s in "$a" "$b"; do
    printf 'vigilmon:%s\nnorole:%s\n' "$pw" "$(cat "$work/norole.pw")" | docker exec -i "$s" bash -c 'useradd -M vigilmon 2> /dev/null; useradd -M norole 2> /dev/null; chpasswd'
done
# The role, as packs/db2/README.md grants it, in each database.
grants=$(sed -n '/^ *```sql$/,/^ *```$/p' "$bk_repo/packs/db2/README.md" | sed -n '/CREATE ROLE VIGIL_MONITOR/,/GRANT ROLE VIGIL_MONITOR/p' | sed 's/^ *//')
[ -n "$grants" ] || die 'packs/db2/README.md has no grants to run'
printf '%s\n' "$grants" | docker exec -i "$a" bash -c 'cat > /tmp/grants.sql; chmod 644 /tmp/grants.sql'

# TRBDB: small logs (3 primary and 2 secondary of 1 MB), archived, backed
# up (archiving asks a backup first), activated; a tablespace that cannot
# grow, and one for the LOAD.
docker exec "$a" bash -c 'mkdir -p /database/logs/trb && chown db2inst1 /database/logs/trb; chown db2inst1 /backup'
inst "$a" "db2 create db TRBDB > /dev/null
db2 update db cfg for TRBDB using LOGARCHMETH1 DISK:/database/logs/trb/ LOGFILSIZ 256 LOGPRIMARY 3 LOGSECOND 2 LOCKLIST 50 MAXLOCKS 10 > /dev/null
db2 backup db TRBDB to /backup > /dev/null
db2 activate db TRBDB > /dev/null
db2 connect to TRBDB > /dev/null
db2 -tf /tmp/grants.sql > /tmp/grants-trb.out
db2 \"create tablespace SMALL managed by database using (file '/database/data/small.dat' 512) autoresize no\" > /dev/null
db2 \"create tablespace LDTS\" > /dev/null
db2 \"create table s (c char(254)) in SMALL\" > /dev/null
db2 \"create table ld (i int) in LDTS\" > /dev/null
db2 \"create table t (id int not null primary key, v int)\" > /dev/null
db2 \"insert into t values (1, 0), (2, 0), (3, 0)\" > /dev/null
db2 \"create table big (i int)\" > /dev/null
db2 \"create table lf (c char(254)) in USERSPACE1\" > /dev/null
db2 terminate > /dev/null"
inst "$a" 'db2 connect to TESTDB > /dev/null; db2 -tf /tmp/grants.sql > /tmp/grants-test.out; db2 "create table tl (i int)" > /dev/null; db2 "insert into tl values 1" > /dev/null; db2 terminate > /dev/null'
for f in grants-trb grants-test; do
    [ "$(docker exec "$a" grep -c 'DB20000I' "/tmp/$f.out")" -ge 16 ] || { docker exec "$a" cat "/tmp/$f.out"; die "the grants failed ($f)"; }
done
echo 'set up   user vigilmon (the role VIGIL_MONITOR, as the README grants it) and norole; TRBDB: logs of 3 + 2 MB, archived; SMALL (2 MB, no growing); LDTS'

# HADR: TESTDB backed up online, restored on db2b, both configured, the
# standby started, then the primary.
hadr_cfg() { printf 'db2 update db cfg for TESTDB using HADR_LOCAL_HOST %s HADR_LOCAL_SVC 50100 HADR_REMOTE_HOST %s HADR_REMOTE_SVC 50100 HADR_REMOTE_INST db2inst1 HADR_SYNCMODE NEARSYNC HADR_TIMEOUT 30 HADR_PEER_WINDOW 0 LOGINDEXBUILD ON > /dev/null' "$1" "$2"; }
inst "$a" "$(hadr_cfg db2a db2b); db2 backup db TESTDB online to /backup include logs > /dev/null"
ts=$(docker exec "$a" ls /backup | sed -n 's/^TESTDB\..*\.\([0-9]\{14\}\)\.001$/\1/p' | tail -n 1)
inst "$b" "db2 restore db TESTDB from /backup taken at $ts replace history file without prompting > /dev/null; $(hadr_cfg db2b db2a); db2 start hadr on db TESTDB as standby > /dev/null"
inst "$a" 'db2 start hadr on db TESTDB as primary > /dev/null'
for _ in $(seq 1 30); do inst "$a" 'db2pd -db TESTDB -hadr' | grep -q 'HADR_STATE = PEER' && break; sleep 2; done
echo "hadr     TESTDB: db2a primary, db2b standby, NEARSYNC: $(inst "$a" 'db2pd -db TESTDB -hadr' | sed -n 's/^ *HADR_STATE = //p')"

# The repository, into the client.
docker exec "$c" mkdir -p /repo
tar -C "$bk_repo" --exclude=./.git --exclude=./.temp --exclude=./tests/integration/backends/reports -cf - . | docker cp - "$c:/repo"
docker exec "$c" chown -R vigil /repo

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
# run <name> <job> <database> [<host> [<user> <password file> [<port>]]]:
# the job as vigil, its password on standard input.
run() {
    printf '\n$ bash packs/db2/linux/%s.sh   (as vigil; DB2_DATABASE=%s DB2_HOST=%s DB2_USER=%s)\n' "$2" "$3" "${4:-db2a}" "${5:-vigilmon}"
    docker exec -i -u vigil -e DB2_CLIDRIVER=/opt/clidriver -e DB2_DATABASE="$3" -e DB2_HOST="${4:-db2a}" -e DB2_PORT="${7:-50000}" -e DB2_USER="${5:-vigilmon}" "$c" \
        bash -c 'read -r DB2_PASSWORD; export DB2_PASSWORD; bash /repo/packs/db2/linux/'"$2"'.sh' < "${6:-$work/monitor.pw}" > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    cat "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}
val() { awk -v m="$2" -v t="${3-}" '$1 == "metric" && $2 == m && (t == "" ? NF == 3 : index(" " $0 " ", " " t " ")) { print $3; exit }' "$work/$1.out"; }
tags() { awk -v m="$2" -v t="$3" '$1 == "metric" && $2 == m && index(" " $0 " ", " " t " ") { $1 = $2 = $3 = ""; sub(/^ +/, ""); print; exit }' "$work/$1.out"; }
between() { awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN { print (v != "" && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }

# Locks, on TRBDB: a row held with its transaction open, a session waiting
# for it, two sessions that deadlock (each holds the row the other
# wants), and one that updates 3000 rows with locks for 10% of a small
# lock list: Db2 turns its row locks into a table lock.
in_bg holder 'db2 connect to TRBDB; db2 +c "update t set v = v + 1 where id = 1"; sleep 3600'
sleep 3
in_bg waiter 'db2 connect to TRBDB; db2 "update t set v = v + 1 where id = 1"'
in_bg dl1 'db2 connect to TRBDB; db2 +c "update t set v = v + 1 where id = 2"; sleep 5; db2 +c "update t set v = v + 1 where id = 3"; db2 commit'
in_bg dl2 'db2 connect to TRBDB; db2 +c "update t set v = v + 1 where id = 3"; sleep 5; db2 +c "update t set v = v + 1 where id = 2"; db2 commit'
inst "$a" 'db2 connect to TRBDB > /dev/null; db2 "insert into big select row_number() over () from syscat.columns fetch first 3000 rows only" > /dev/null; db2 +c "update big set i = i + 1" > /dev/null; db2 commit > /dev/null; db2 terminate > /dev/null'
echo 'trouble  TRBDB: a row held with its transaction open, a session waiting for it, two that deadlock, 3000 rows updated with a small lock list'
sleep 25

say 'The status job, on TRBDB.'
run status status TRBDB
check 'it runs as vigil, with the role only' 'exit 0' "$(tail -n 1 "$work/status.err")"
check 'up; the database, its instance, its version' "1 database=TRBDB instance=db2inst1 version=DB2_v12.1.6.0" "$(val status up) $(tags status info database=TRBDB)"
check 'active, and activated by someone' '1 1' "$(val status active status=ACTIVE) $(val status activated activation=explicit)"
check 'one application waiting for a lock, for seconds, held by one head' '1 yes 1' "$(val status lock_waiting) $(between "$(val status longest_lock_wait_seconds)" 10 600) $(val status blockers)"
check 'the transactions open: the held row, and the waiter; the oldest in seconds' 'yes yes' "$(between "$(val status transactions)" 2 10) $(between "$(val status oldest_transaction_seconds)" 20 600)"
check 'the deadlock counted; the lock escalation counted; lock waits counted' 'yes yes yes' \
    "$(between "$(val status deadlocks_count)" 1 10) $(between "$(val status lock_escalations_count)" 1 100) $(between "$(val status lock_waits_count)" 1 1000)"
check 'locks held; the lock list in use read' 'yes yes' "$(between "$(val status locks_held)" 1 100000) $(between "$(val status lock_list_used_pct)" 0.01 100)"
check 'commits counted; a buffer pool'"'"'s hit rate' 'yes yes' "$(between "$(val status commits_count)" 1 1e12) $(between "$(val status bufferpool_hit_pct bufferpool=IBMDEFAULTBP)" 1 100)"

# Space, on TRBDB: SMALL filled until Db2 refuses (SQL0289N); a LOAD ...
# COPY NO into LDTS (Db2 asks a backup of it); a backup to a folder that
# is not there; then a transaction that inserts until the log is full
# (SQL0964C), and holds it.
inst "$a" 'db2 connect to TRBDB > /dev/null
for i in $(seq 1 12); do db2 "insert into s values ('"'"'x'"'"')" > /dev/null; done
for i in $(seq 1 16); do db2 "insert into s select c from s" > /tmp/small.out; done
db2 "load from /dev/null of del insert into ld copy no" > /dev/null
db2 terminate > /dev/null
db2 backup db TRBDB online to /backup/none > /tmp/failed-backup.out'
in_bg logfull 'db2 connect to TRBDB; for i in $(seq 1 60); do db2 +c "insert into lf select c from (values (char('"'"'x'"'"', 254))) v(c), syscat.columns fetch first 2000 rows only" > /tmp/lf.last || break; done; sleep 3600'
for _ in $(seq 1 60); do docker exec "$a" grep -q 'SQL0964C' /tmp/lf.last 2> /dev/null && break; sleep 2; done
echo "trouble  TRBDB: SMALL filled ($(docker exec "$a" grep -o 'SQL0289N' /tmp/small.out | head -n 1)); LDTS loaded COPY NO; a backup to /backup/none ($(docker exec "$a" grep -o 'SQL2036N' /tmp/failed-backup.out | head -n 1)); the log filled and held (its last insert: $(docker exec "$a" grep -o 'SQL[0-9]*[NCW]' /tmp/lf.last | head -n 1))"

say 'The storage job, on TRBDB.'
run storage storage TRBDB
check 'it runs' 'exit 0' "$(tail -n 1 "$work/storage.err")"
check 'SMALL: normal, full, cannot grow' '1 yes auto_resize=no' "$(val storage tablespace_normal tablespace=SMALL) $(between "$(val storage tablespace_used_pct tablespace=SMALL)" 99 100) $(tags storage tablespace_used_pct tablespace=SMALL | cut -d' ' -f2)"
check 'LDTS: not normal, waiting for a backup (the LOAD COPY NO)' '0 state=BACKUP_PENDING' "$(val storage tablespace_normal tablespace=LDTS) $(tags storage tablespace_normal tablespace=LDTS | cut -d' ' -f2)"
check 'the log nearly full, secondary logs taken, held by the transaction that filled it' 'yes yes yes' \
    "$(between "$(val storage log_used_pct)" 80 100) $(between "$(val storage secondary_logs)" 1 2) $(between "$(val storage log_holder_seconds application=db2bp)" 1 600)"
check 'the file system under each tablespace read; every container reachable; nothing pending' 'yes 0 0 0 0' \
    "$(between "$(val storage filesystem_used_pct tablespace=SMALL)" 0.01 100) $(val storage containers_inaccessible) $(val storage backup_pending) $(val storage restore_pending) $(val storage rollfwd_pending)"

say 'The backups job, on TRBDB.'
run backups backups TRBDB
check 'it runs' 'exit 0' "$(tail -n 1 "$work/backups.err")"
check 'the last full backup: the offline one at the setup, minutes ago' yes "$(between "$(val backups last_full_backup_seconds)" 1 3600)"
check 'the last backup failed, and says how (SQL2036N)' '1 yes' "$(val backups backup_failed sqlcode=-2036) $(between "$(val backups backups_failed_24h)" 1 10)"
check 'logs archived; a log archived since' '1 yes 0' "$(val backups archive_logging) $(between "$(val backups last_log_archive_seconds)" 0 3600) $(val backups log_archives_failed_24h)"

say 'The diag job: the last 5 minutes of the diagnostic log.'
run diag diag TRBDB
check 'it runs; records read' 'exit 0 yes' "$(tail -n 1 "$work/diag.err") $(between "$(val diag records)" 1 1e6)"
check 'the notifications: the full log (ADM1822), the full tablespace (ADM6044), the lock escalation (ADM5502)' 'yes yes yes' \
    "$(for n in ADM1822 ADM6044 ADM5502; do grep -q "^metric notification_count [0-9]* message=$n " "$work/diag.out" && echo yes || echo no; done | tr '\n' ' ' | sed 's/ $//')"

say 'HADR, on TESTDB: db2a the primary, db2b the standby.'
run hadr hadr TESTDB
check 'it runs; the primary, one standby, connected, in peer state' 'exit 0 role=primary 1 1 1 state=PEER syncmode=NEARSYNC' \
    "$(tail -n 1 "$work/hadr.err") $(tags hadr role role=primary) $(val hadr standbys) $(val hadr connected standby=db2b) $(val hadr peer standby=db2b) $(tags hadr peer standby=db2b | cut -d' ' -f2-)"
check 'caught up: no time behind' '0 0' "$(val hadr log_lag_seconds standby=db2b) $(val hadr replay_lag_seconds standby=db2b)"
docker pause "$b" > /dev/null
in_bg writer 'db2 connect to TESTDB; for i in $(seq 1 16); do db2 "insert into tl select i from tl" > /dev/null; done'
echo 'trouble  db2b paused (its network cut, as it were) while db2a writes'
sleep 50
run hadrcut hadr TESTDB
check 'the standby cut off: not connected, not in peer state' '0 status=DISCONNECTED 0 state=DISCONNECTED' \
    "$(val hadrcut connected standby=db2b) $(tags hadrcut connected standby=db2b | cut -d' ' -f2) $(val hadrcut peer standby=db2b) $(tags hadrcut peer standby=db2b | cut -d' ' -f2)"
check 'the primary'"'"'s commits waited for it, seconds' yes \
    "$(awk -v a="$(val hadr commit_wait_ms_count standby=db2b)" -v b="$(val hadrcut commit_wait_ms_count standby=db2b)" 'BEGIN { print (b - a >= 5000) ? "yes" : "no [" a " " b "]" }')"
docker unpause "$b" > /dev/null
for _ in $(seq 1 30); do inst "$a" 'db2pd -db TESTDB -hadr' | grep -q 'HADR_STATE = PEER' && break; sleep 2; done
run hadrback hadr TESTDB
check 'the standby back: connected, in peer state' '1 1' "$(val hadrback connected standby=db2b) $(val hadrback peer standby=db2b)"
run standby hadr TESTDB db2b
check 'the standby asked: it says so, and nothing more' 'exit 0 metric role 1 role=standby' "$(tail -n 1 "$work/standby.err") $(cat "$work/standby.out")"

say 'A wrong password, nothing listening, a user without the role.'
printf 'wrong\n' > "$work/monitor_bad.pw"
run badpw status TRBDB db2a vigilmon "$work/monitor_bad.pw"
check 'a wrong password: the run fails, and says the login was refused' 'exit 1 yes' "$(tail -n 1 "$work/badpw.err") $(grep -q 'refused the login' "$work/badpw.err" && echo yes || echo no)"
run down status TRBDB db2a vigilmon "$work/monitor.pw" 50999
check 'nothing listening: up 0, unreachable, the run succeeding' 'metric up 0 reason=unreachable exit 0' "$(cat "$work/down.out") $(tail -n 1 "$work/down.err")"
run norole status TRBDB db2a norole "$work/norole.pw"
check 'a user without the role: refused at its connection (SQL1060N, no CONNECT), and says so' 'exit 1 yes' "$(tail -n 1 "$work/norole.err") $(grep -q 'SQL1060N' "$work/norole.err" && echo yes || echo no)"

say 'The password on no command line, while a job runs.'
docker exec -i "$c" sh -c 'cat > /tmp/vigil.pw; chown vigil /tmp/vigil.pw; chmod 600 /tmp/vigil.pw' < "$work/monitor.pw"
docker exec -d -u vigil -e DB2_CLIDRIVER=/opt/clidriver -e DB2_HOST=db2a -e DB2_DATABASE=TRBDB -e DB2_USER=vigilmon "$c" \
    bash -c 'read -r DB2_PASSWORD < /tmp/vigil.pw; export DB2_PASSWORD; for i in 1 2 3 4 5 6; do bash /repo/packs/db2/linux/status.sh > /dev/null; done; rm -f /tmp/vigil.pw'
seen=no
for _ in $(seq 1 25); do
    docker exec "$c" sh -c 'cat /proc/[0-9]*/cmdline 2> /dev/null | tr "\0" " "' | grep -qF -- "$pw" && seen=yes
    sleep 0.2
done
check 'the password is on no process'"'"'s command line' no "$seen"

say 'The pack through Vigil, in the client, as vigil.'
docker exec -i -u vigil -e VIGIL_IT_DB2_HOST=db2a -e VIGIL_IT_DB2_DATABASE=TRBDB -e VIGIL_IT_DB2_CLIDRIVER=/opt/clidriver "$c" \
    bash -c 'read -r VIGIL_IT_DB2_PASSWORD; export VIGIL_IT_DB2_PASSWORD; bash /repo/tests/integration/service-packs.sh' < "$work/monitor.pw"
rc=$?

# VIGIL_IT_DB2_HOLD=<file>: the servers stay up for the tests of other
# machines (db2a on 127.0.0.1:50000, db2b on 50001), until <file> is
# deleted; vigilmon's password is beside it, this account's alone.
if [ -n "${VIGIL_IT_DB2_HOLD-}" ]; then
    (umask 077 && cp "$work/monitor.pw" "$VIGIL_IT_DB2_HOLD.pw")
    : > "$VIGIL_IT_DB2_HOLD"
    printf '\nhold     the servers stay up (db2a 50000, db2b 50001) until %s is deleted\n' "$VIGIL_IT_DB2_HOLD"
    while [ -e "$VIGIL_IT_DB2_HOLD" ]; do sleep 5; done
    rm -f "$VIGIL_IT_DB2_HOLD.pw"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
