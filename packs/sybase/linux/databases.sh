#!/usr/bin/env bash
#
# databases.sh - SAP ASE: each database, online or why not, its data and
# log space, a full log, the time since its last transaction dump, and
# what holds its log: an open transaction, or replication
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
# login with mon_role only, and reads, for each database: whether it is
# online (or suspect, offline, recovering, loading, read only, single
# user, for its owner only); the space of its data and of its log, from the
# counts ASE keeps now (curunreservedpgs and lct_admin, not sysusages' own
# count, which lags); whether its log is full, so that its transactions
# wait or are refused; how long since its log was last dumped, for a
# database whose log is kept for dumps; and the oldest of what keeps its
# log from being truncated: an open transaction, or the replication
# truncation point (a Rep Agent behind, or stopped).
#
# A database whose data and log share their pieces (no log device of its
# own) has data_used_pct only, which counts its log too.
#
# SYBASE_SERVER is host:port (db1.example.com:5000), or a server's name in
# the interfaces file. The password is SYBASE_PASSWORD, from the job's
# secret line, and goes to isql on its standard input: on no command line.
# isql is SYBASE_ISQL, else the one on the PATH, else $SYBASE's.
#
# Metrics:
#   databases                   on the server
#   online                      1 when the database is online, else 0;
#                               tagged db=<its name> and state=<online,
#                               suspect, offline, recovering, loading,
#                               read_only, single_user, dbo_only>
#   data_used_pct               of its data space, in use (with its log,
#                               when they share)
#   data_free_bytes             the data space free
#   log_used_pct                of its log, in use (a log of its own)
#   log_free_bytes              the log space free
#   log_full                    1 when the log is full: its transactions
#                               wait (or are refused: abort tran on log full)
#   tran_dump_seconds           since its log was last dumped (never: since
#                               the database was made); a database whose log
#                               is kept for dumps only
#   oldest_transaction_seconds  its oldest open transaction, which keeps its
#                               log from being truncated
#   replication_hold_seconds    since the replication truncation point was
#                               last moved on: the log the Rep Agent has not
#                               passed on yet, which cannot be truncated
#   rep_agent_running           1 when the Rep Agent of a replicated
#                               database (one with a replication truncation
#                               point) is running, else 0: stopped, its log
#                               is held until it runs again
#   device_size_bytes           each device's size (not a dump device);
#                               tagged device=<its name>
#   device_used_pct             of it, taken by databases: what is left is
#                               what they can still grow by there
#   log_suspended_processes     with monitoring on and mon_role: the tasks
#                               of each database waiting for space in its
#                               log (suspended, not failed)
#   backup_failed               the same: 1 when its last backup (a dump of
#                               the database or its log) failed
#   backup_running              the same: 1 while one runs
#   last_backup_seconds         the same: since its last backup began, if
#                               one has since the server started (when it
#                               last succeeded is sp_dump_history's, which
#                               needs sa_role or sso_role: not this login's)
#   up                          0, with reason=unreachable or timeout, when
#                               the server does not answer (and nothing else
#                               is printed)
#
# Example output:
#   metric databases 9
#   metric online 1 db=sales state=online
#   metric data_used_pct 71.20 db=sales
#   metric data_free_bytes 8294236160 db=sales
#   metric log_used_pct 12.40 db=sales
#   metric log_free_bytes 1880096768 db=sales
#   metric log_full 0 db=sales
#   metric tran_dump_seconds 840 db=sales
#   metric oldest_transaction_seconds 35 db=sales
#   metric replication_hold_seconds 4 db=sales
#   metric rep_agent_running 1 db=sales
#   metric device_size_bytes 10737418240 device=data01
#   metric device_used_pct 92.50 device=data01
#   metric log_suspended_processes 0 db=sales
#   metric backup_failed 0 db=sales
#   metric backup_running 0 db=sales
#   metric last_backup_seconds 41200 db=sales
#
# Reading the results (starting points: tune them to your databases):
#   Healthy  online 1; data_used_pct below 80; log_used_pct below 50,
#            falling after each dump; tran_dump_seconds within your dump
#            schedule; replication_hold_seconds in seconds.
#   Watch    data_used_pct above 80; log_used_pct above 50, or not falling
#            after a dump (something holds it: oldest_transaction_seconds,
#            replication_hold_seconds); tran_dump_seconds past your
#            schedule; replication_hold_seconds in minutes.
#   Act      online 0; log_full 1; log_suspended_processes above 0;
#            backup_failed 1; rep_agent_running 0; log_used_pct above 85;
#            data_used_pct above 95; device_used_pct at 100 for a device
#            the databases should grow on; replication_hold_seconds rising
#            while log_used_pct rises (the Rep Agent is down or the
#            replication server is not taking the log: the log will fill).
#
# Requires: bash, isql (SAP Open Client 15.7 or later), awk, and a login
#   with mon_role (packs/sybase/README.md)
# Exit code: 0 on success, server up or down; 1 if the server refuses the
#   login or the query, or isql is missing
#
# Example (vigil.config):
#   [job.sybase_databases]
#   file        = packs/sybase/databases.sh
#   metric_name = sybase.database
#   cron        = 2/5 * * * *
#   env         = SYBASE_SERVER=localhost:5000
#   env         = SYBASE_USER=vigil_monitor
#   secret      = SYBASE_PASSWORD=secret:SYBASE_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=databases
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
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-sybase.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>...,
# which the footer turns into a metric line.
cat > "$work/q.sql" << 'SQL'
set nocount on
go
-- A database's state: online, or why not.
select 'm|databases|' + convert(varchar(20), count(*)) from master..sysdatabases
select 'm|online|' + case when d.status & 256 = 0 and d.status2 & 48 = 0 and d.status & 32 = 0 then '1' else '0' end
    + '|db=' + d.name + '|state=' + case when d.status & 256 = 256 then 'suspect' when d.status2 & 16 = 16 then 'offline'
        when d.status2 & 32 = 32 then 'recovering' when d.status & 32 = 32 then 'loading' when d.status & 1024 = 1024 then 'read_only'
        when d.status & 4096 = 4096 then 'single_user' when d.status & 2048 = 2048 then 'dbo_only' else 'online' end
    from master..sysdatabases d
-- Space, of the databases that are online, from the counts ASE keeps now
-- (curunreservedpgs, lct_admin): data on every piece but those for the log
-- alone; the log, when it has pieces of its own.
select 'm|data_used_pct|' + convert(varchar(20), convert(numeric(10, 2), 100.0 * (1 - 1.0 * sum(curunreservedpgs(u.dbid, u.lstart, u.unreservedpgs)) / sum(u.size))))
    + '|db=' + db_name(u.dbid)
    from master..sysusages u, master..sysdatabases d
    where d.dbid = u.dbid and u.segmap != 4 and d.status & 288 = 0 and d.status2 & 48 = 0 group by u.dbid
select 'm|data_free_bytes|' + convert(varchar(20), convert(numeric(20, 0), 1.0 * sum(curunreservedpgs(u.dbid, u.lstart, u.unreservedpgs)) * @@maxpagesize))
    + '|db=' + db_name(u.dbid)
    from master..sysusages u, master..sysdatabases d
    where d.dbid = u.dbid and u.segmap != 4 and d.status & 288 = 0 and d.status2 & 48 = 0 group by u.dbid
select 'm|log_used_pct|' + convert(varchar(20), convert(numeric(10, 2), 100.0 * (1 - 1.0 * lct_admin('logsegment_freepages', u.dbid) / sum(u.size))))
    + '|db=' + db_name(u.dbid)
    from master..sysusages u, master..sysdatabases d
    where d.dbid = u.dbid and u.segmap = 4 and d.status & 288 = 0 and d.status2 & 48 = 0 group by u.dbid
select 'm|log_free_bytes|' + convert(varchar(20), convert(numeric(20, 0), 1.0 * lct_admin('logsegment_freepages', u.dbid) * @@maxpagesize))
    + '|db=' + db_name(u.dbid)
    from master..sysusages u, master..sysdatabases d
    where d.dbid = u.dbid and u.segmap = 4 and d.status & 288 = 0 and d.status2 & 48 = 0 group by u.dbid
select 'm|log_full|' + convert(varchar(20), lct_admin('logfull', d.dbid)) + '|db=' + d.name
    from master..sysdatabases d where d.status & 288 = 0 and d.status2 & 48 = 0
-- Since the last transaction dump: the databases whose log is kept for
-- dumps (not trunc log on chkpt), with a log of its own, but tempdb and
-- model. Never dumped: since the database was made.
select 'm|tran_dump_seconds|' + convert(varchar(20), datediff(ss, d.dumptrdate, getdate())) + '|db=' + d.name
    from master..sysdatabases d
    where d.status & 8 = 0 and d.status & 288 = 0 and d.status2 & 48 = 0 and d.name not in ('tempdb', 'model') and d.status3 & 256 = 0
        and exists (select 1 from master..sysusages u where u.dbid = d.dbid and u.segmap = 4)
-- The oldest of what holds each log: a transaction, or the replication
-- truncation point, which the Rep Agent moves on only as the replication
-- server takes the log.
select 'm|oldest_transaction_seconds|' + convert(varchar(20), max(datediff(ss, starttime, getdate()))) + '|db=' + db_name(dbid)
    from master..syslogshold where spid > 0 group by dbid
select 'm|replication_hold_seconds|' + convert(varchar(20), datediff(ss, starttime, getdate())) + '|db=' + db_name(dbid)
    from master..syslogshold where spid = 0
-- A database with a replication truncation point is replicated: is its
-- Rep Agent running (a task of its own, REP AGENT, in the database)?
select 'm|rep_agent_running|' + case when exists (select 1 from master..sysprocesses p where p.dbid = h.dbid and p.cmd like 'REP AGENT%')
        then '1' else '0' end + '|db=' + db_name(h.dbid)
    from master..syslogshold h where h.spid = 0
-- Each device (not one for dumps): its size, and how much of it the
-- databases have taken; what is left is what they can still grow by. A
-- device's size is in 2 KB pages, a database's pieces in its own pages.
select 'm|device_size_bytes|' + convert(varchar(20), convert(numeric(20, 0), 2048.0 * (high - low + 1))) + '|device=' + name
    from master..sysdevices where status & 16 = 0
select 'm|device_used_pct|' + convert(varchar(20), convert(numeric(10, 2), 100.0 * isnull((select sum(1.0 * u.size) from master..sysusages u
        where u.vdevno = d.vdevno), 0) * @@maxpagesize / (2048.0 * (d.high - d.low + 1)))) + '|device=' + d.name
    from master..sysdevices d where d.status & 16 = 0
-- With monitoring on and mon_role: the processes of each database waiting
-- for space in its log (suspended, not failed), and its backups: whether
-- the last failed, one runs, and since the last began (monOpenDatabases).
if exists (select 1 from master..syscurconfigs where value = 1
        and config = (select config from master..sysconfigures where name = 'enable monitoring'))
    and has_role('mon_role', 1) > 0
    exec('select ''m|log_suspended_processes|'' + convert(varchar(20), SuspendedProcesses) + ''|db='' + DBName from master..monOpenDatabases
        select ''m|backup_failed|'' + convert(varchar(20), LastBackupFailed) + ''|db='' + DBName from master..monOpenDatabases
        select ''m|backup_running|'' + convert(varchar(20), BackupInProgress) + ''|db='' + DBName from master..monOpenDatabases
        select ''m|last_backup_seconds|'' + convert(varchar(20), datediff(ss, BackupStartTime, getdate())) + ''|db='' + DBName
            from master..monOpenDatabases where BackupStartTime is not null')
go
SQL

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
    # column separator, |, at both ends of a row. At most 1000 lines: Vigil
    # reads no more from one run.
    awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function tag(s) { s = trim(s); gsub(/[^A-Za-z0-9_.-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        { for (i = 1; i <= NF; i++) $i = trim($i) }
        $2 == "m" && $4 != "" && ++n <= 1000 {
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
