#!/usr/bin/env bash
#
# maintenance.sh - SAP ASE: what keeps it whole and accountable: dbcc
# checkstorage's last run on each database and the faults it found, a
# threshold procedure for full logs, and auditing on and still writing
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
# Logs in to SYBASE_SERVER with isql (SAP Open Client) as SYBASE_USER, a
# login with mon_role only, and reads:
# - Whether sp_thresholdaction exists (in sybsystemprocs). A log's
#   last-chance threshold calls it, when the log is all but full; without
#   it, the threshold does nothing but say so (error 2812), and the log's
#   tasks wait.
# - dbcc checkstorage, from dbccdb: for each database it has checked, how
#   long since its last check ended, and the hard faults, soft faults and
#   checks aborted that check counted (as sp_dbcc_summaryreport reads
#   them). A hard fault is damage; a soft fault may be, if it persists. It
#   needs, as sa, in dbccdb: the login as a user, and select on
#   dbcc_operation_log and dbcc_operation_results.
# - Auditing: whether it is on, and, from the audit table in use, how long
#   since its last event and the failed logins of the last
#   SYBASE_AUDIT_SECONDS (900: the job's 15 minutes). Auditing can stop
#   writing with no error (when the server runs short of locks, or the
#   audit device fills); the age of its last event shows it. It needs, as
#   the System Security Officer, in sybsecurity: the login as a user, and
#   select on the audit tables (sysaudits_01 ...).
# Without what a part needs, that part reads readable 0, and the rest runs.
#
# SYBASE_SERVER is host:port (db1.example.com:5000), or a server's name in
# the interfaces file. The password is SYBASE_PASSWORD, from the job's
# secret line, and goes to isql on its standard input: on no command line.
# isql is SYBASE_ISQL, else the one on the PATH, else $SYBASE's.
#
# Metrics:
#   threshold_procedure       1 when sp_thresholdaction exists, else 0
#   dbcc_readable             1 when dbccdb is there and the login may read
#                             it, else 0
#   checkstorage_seconds      since a database's last checkstorage ended;
#                             tagged db=<its name>
#   checkstorage_hard_faults  the hard faults that check found
#   checkstorage_soft_faults  the soft faults it found
#   checkstorage_aborted      the checks it could not finish
#   auditing                  1 when auditing is on, else 0
#   audit_readable            1 when sybsecurity is there and the login may
#                             read its audit table in use, else 0
#   audit_last_event_seconds  since the last event in that table
#   audit_failed_logins       failed logins in the last SYBASE_AUDIT_SECONDS
#                             (audited: sp_audit 'login', 'all', ...)
#   up                        0, with reason=unreachable or timeout, when the
#                             server does not answer (and nothing else is
#                             printed)
#
# Example output:
#   metric threshold_procedure 1
#   metric dbcc_readable 1
#   metric checkstorage_seconds 86400 db=sales
#   metric checkstorage_hard_faults 0 db=sales
#   metric checkstorage_soft_faults 0 db=sales
#   metric checkstorage_aborted 0 db=sales
#   metric auditing 1
#   metric audit_readable 1
#   metric audit_last_event_seconds 2
#   metric audit_failed_logins 0
#
# Reading the results (starting points: tune them to your server):
#   Healthy  threshold_procedure 1; checkstorage_seconds within your check
#            schedule (a week, say); no faults; auditing 1, its last event
#            seconds or minutes ago.
#   Watch    checkstorage_soft_faults above 0 (check again: a soft fault
#            that persists is a fault); checkstorage_aborted above 0;
#            checkstorage_seconds past your schedule; audit_failed_logins
#            rising (a password guessed at, or an application's login
#            broken).
#   Act      checkstorage_hard_faults above 0 (damage: sp_dbcc_faultreport
#            says where); threshold_procedure 0 on a server whose logs can
#            fill; auditing 0 where it must be on; audit_last_event_seconds
#            far past what the server's activity makes (auditing stopped
#            writing).
#
# Requires: bash, isql (SAP Open Client 15.7 or later), awk, and a login
#   with mon_role (packs/sybase/README.md)
# Exit code: 0 on success, server up or down; 1 if the server refuses the
#   login or the query, or isql is missing
#
# Example (vigil.config):
#   [job.sybase_maintenance]
#   file        = packs/sybase/maintenance.sh
#   metric_name = sybase.maintenance
#   cron        = 6/15 * * * *
#   env         = SYBASE_SERVER=localhost:5000
#   env         = SYBASE_USER=vigil_monitor
#   env         = SYBASE_AUDIT_SECONDS=900
#   secret      = SYBASE_PASSWORD=secret:SYBASE_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=maintenance
# isql: SYBASE_ISQL, else the one on the PATH, else $SYBASE's Open Client.
client=${SYBASE_ISQL-}
[ -n "$client" ] || client=$(command -v isql 2> /dev/null) || client=''
if [ -z "$client" ] && [ -n "${SYBASE-}" ]; then
    for c in "$SYBASE/${SYBASE_OCS:-OCS-16_0}/bin/isql" "$SYBASE"/OCS-*/bin/isql; do
        [ -x "$c" ] && { client=$c; break; }
    done
fi
[ -n "$client" ] && [ -x "$client" ] || { echo "$me: isql not found: install SAP Open Client, and put its bin on the PATH, or set SYBASE_ISQL or SYBASE" >&2; exit 1; }
[ -n "${SYBASE_PASSWORD-}" ] || { echo "$me: no password: the job's secret line gives SYBASE_PASSWORD" >&2; exit 1; }
# Open Client finds its locales and libraries under $SYBASE: the folder two
# above isql's own, when SYBASE is not set.
ocs=$(cd "$(dirname "$client")/.." && pwd)
export SYBASE="${SYBASE:-$(dirname "$ocs")}"
export LD_LIBRARY_PATH="$ocs/lib:$ocs/lib3p64:$ocs/lib3p${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
window=${SYBASE_AUDIT_SECONDS:-900}
case $window in '' | *[!0-9]*) echo "$me: SYBASE_AUDIT_SECONDS is not a number of seconds: $window" >&2; exit 1 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-sybase.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>...,
# which the footer turns into a metric line.
cat > "$work/q.sql" << 'SQL'
set nocount on
go
-- The procedure a log's last-chance threshold calls.
select 'm|threshold_procedure|' + case when exists (select 1 from sybsystemprocs..sysobjects where name = 'sp_thresholdaction' and type = 'P')
    then '1' else '0' end
go
-- dbcc checkstorage, from dbccdb, when the login may read it: a user
-- there (valid_user: even its sysusers is closed to others), with select
-- (granted to it, its group or public) on what is read; or sa. In exec(),
-- so that a server without dbccdb compiles the batch.
create table #ok (n int)
if db_id('dbccdb') is not null and valid_user(suser_id(), db_id('dbccdb')) = 1
    exec('insert #ok select count(distinct p.id) from dbccdb..sysusers u, dbccdb..sysprotects p
        where u.suid = suser_id() and p.uid in (u.uid, u.gid, 0) and p.action = 193 and p.protecttype in (0, 1)
            and p.id in (object_id(''dbccdb..dbcc_operation_log''), object_id(''dbccdb..dbcc_operation_results''))')
if db_id('dbccdb') is not null and (has_role('sa_role', 1) > 0 or exists (select 1 from #ok where n = 2))
begin
    select 'm|dbcc_readable|1'
    -- Each database's last checkstorage (optype 2) that ended, and what it
    -- counted: 1000 hard faults, 1001 soft, 1002 checks aborted.
    exec('select l.dbid, l.opid, l.finish into #last from dbccdb..dbcc_operation_log l
            where l.optype = 2 and l.finish is not null
                and l.finish = (select max(x.finish) from dbccdb..dbcc_operation_log x where x.dbid = l.dbid and x.optype = 2)
        select ''m|checkstorage_seconds|'' + convert(varchar(20), datediff(ss, finish, getdate())) + ''|db='' + db_name(dbid) from #last
        select ''m|'' + case r.type_code when 1000 then ''checkstorage_hard_faults'' when 1001 then ''checkstorage_soft_faults'' else ''checkstorage_aborted'' end
                + ''|'' + convert(varchar(20), r.intvalue) + ''|db='' + db_name(r.dbid)
            from dbccdb..dbcc_operation_results r, #last l
            where r.dbid = l.dbid and r.opid = l.opid and r.optype = 2 and r.type_code in (1000, 1001, 1002)')
end
else
    select 'm|dbcc_readable|0'
go
-- Auditing: on or not; and from the audit table in use (sysaudits_0N, N
-- the current audit table), when the login may read it (a user in
-- sybsecurity with select on it, or the System Security Officer), its last
-- event and the failed logins (event 45, eventmod 2) of the last WINDOW
-- seconds.
declare @t varchar(40)
select 'm|auditing|' + convert(varchar(20), c.value) from master..syscurconfigs c, master..sysconfigures f
    where c.config = f.config and f.name = 'auditing'
select @t = 'sysaudits_0' + convert(varchar(2), c.value) from master..syscurconfigs c, master..sysconfigures f
    where c.config = f.config and f.name = 'current audit table'
create table #audit_ok (n int)
if db_id('sybsecurity') is not null and @t is not null and valid_user(suser_id(), db_id('sybsecurity')) = 1
    exec('insert #audit_ok select count(*) from sybsecurity..sysusers u, sybsecurity..sysprotects p
        where u.suid = suser_id() and p.uid in (u.uid, u.gid, 0) and p.action = 193 and p.protecttype in (0, 1)
            and p.id = object_id(''sybsecurity..' + @t + ''')')
if db_id('sybsecurity') is not null and @t is not null and (has_role('sso_role', 1) > 0 or exists (select 1 from #audit_ok where n > 0))
begin
    select 'm|audit_readable|1'
    exec('select ''m|audit_last_event_seconds|'' + convert(varchar(20), datediff(ss, max(eventtime), getdate())) from sybsecurity..' + @t + ' having count(*) > 0
        select ''m|audit_failed_logins|'' + convert(varchar(20), count(*)) from sybsecurity..' + @t + '
            where event = 45 and eventmod = 2 and datediff(ss, eventtime, getdate()) <= WINDOW')
end
else
    select 'm|audit_readable|0'
go
SQL
sed -i.bak "s/WINDOW/$window/g" "$work/q.sql" && rm -f "$work/q.sql.bak"

# The password on isql's standard input, from printf, a builtin: on no
# command line. -X encrypts it on the way. At most 10 seconds to log in,
# 30 to answer.
printf '%s\n' "$SYBASE_PASSWORD" | cat - "$work/q.sql" |
    "$client" -U"${SYBASE_USER:-vigil_monitor}" -S"${SYBASE_SERVER:-localhost:5000}" -X -b -w 4000 -s '|' -l 10 -t 30 \
        ${SYBASE_CHARSET:+-J "$SYBASE_CHARSET"} --retserverror > "$work/out" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && ! grep -qE '^Msg [0-9]+, Level (1[1-9]|2[0-9])' "$work/out"; then
    # The readings as metric lines: a tag's value keeps A-Z, a-z, 0-9, _, .
    # and -, has anything else as _, at most 120 characters. isql puts the
    # column separator, |, at both ends of a row.
    awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function tag(s) { s = trim(s); gsub(/[^A-Za-z0-9_.-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        { for (i = 1; i <= NF; i++) $i = trim($i) }
        $2 == "m" && $4 != "" {
            line = "metric " $3 " " $4
            for (i = 5; i <= NF; i++) if (index($i, "=") > 1) line = line " " substr($i, 1, index($i, "=") - 1) "=" tag(substr($i, index($i, "=") + 1))
            print line
        }' "$work/out"
    exit 0
fi
why=$(grep -E '^Msg [0-9]+|ct_connect|CT-LIBRARY|Login failed|[a-z].*error' "$work/out" | head -n 3 | tr -s '\r\n\t' '   ')
[ -n "$why" ] || why=$(tr -s '\r\n\t' '   ' < "$work/out" | cut -c 1-300)
# It could not be reached: a reading, not a failure. A refused login and a
# failed query are failures.
if grep -q 'Login failed' "$work/out"; then
    echo "$me: the server refused the login: $why" >&2
    exit 1
fi
if grep -qiE 'timed? ?out|timeout' "$work/out"; then
    echo "metric up 0 reason=timeout"
    exit 0
fi
if grep -qE 'ct_connect\(\): (network packet layer|directory service layer|protocol specific layer)' "$work/out"; then
    echo "metric up 0 reason=unreachable"
    exit 0
fi
echo "$me: the query failed: $why" >&2
exit 1
