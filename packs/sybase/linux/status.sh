#!/usr/bin/env bash
#
# status.sh - SAP ASE: whether it answers, what it is, how long it has run,
# its connections against their limit, blocking, open transactions, and
# what it has done since it started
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
# login with mon_role only, and reads: the server's name and version, how
# long since it started, its engines, the connections against the most it
# allows, the sessions blocked and for how long, the open transactions and
# the oldest, each resource that sp_monitorconfig counts against its limit,
# and, when monitoring is on, its transactions, deadlocks and lock waits
# since it started (monState), and each data cache's reads and how many of
# them went to disk (monDataCache): all without sp_sysmon, which waits for
# its whole interval and clears the counters others read.
#
# SYBASE_SERVER is host:port (db1.example.com:5000), or a server's name in
# the interfaces file. The password is SYBASE_PASSWORD, from the job's
# secret line, and goes to isql on its standard input: on no command line.
# isql is SYBASE_ISQL, else the one on the PATH, else $SYBASE's.
#
# Metrics:
#   up                          1 when the server answers; 0, with reason=
#                               unreachable or timeout, when it does not
#   info                        1, tagged server=<its name> and version=<16.0
#                               SP04 PL06, as _>
#   uptime_seconds              since the server started
#   engines                     the engines online
#   connections                 the user connections
#   connections_max             the most it allows (number of user
#                               connections)
#   connections_pct             connections against connections_max
#   blocked                     sessions waiting for another's lock
#   longest_blocked_seconds     the longest of those waits
#   blockers                    sessions holding a lock others wait for,
#                               themselves waiting for none (the heads)
#   open_transactions           transactions open now (systransactions)
#   oldest_transaction_seconds  the oldest of them that holds a log
#                               (syslogshold), which cannot be truncated
#                               past it
#   resource_used_pct           of each resource sp_monitorconfig counts
#                               (locks, open objects, ...): the share in
#                               use, tagged resource=<its name>
#   resource_reuse_count        of each: how often one was taken back from
#                               another to be reused (a running total; above
#                               0, the resource is too small); both need
#                               mon_role
#   monitoring                  1 when monitoring is on (enable monitoring)
#                               and the login has mon_role; all below need
#                               it
#   transactions_count          since the server started (a running total)
#   deadlocks_count             the same
#   lock_waits_count            the same
#   cache_hit_pct               of each data cache, its reads found in
#                               memory, since the server started; tagged
#                               cache=<its name>
#   cache_logical_reads_count   of each: its reads (a running total)
#   cache_physical_reads_count  of each: those that went to disk
#   procedure_cache_hit_pct     of the procedure cache's requests, those
#                               found in memory (not loaded from disk)
#   procedure_cache_requests_count  its requests (a running total)
#   procedure_cache_loads_count     those loaded from disk
#   procedure_cache_stalls_count    those that waited for room
#   statement_monitoring        1 when statement statistics, per object
#                               statistics and wait event timing are on
#                               too; the two below need them
#   statements_running          the statements running now, but this job's
#   longest_statement_seconds   the longest of them, so far
#
# Example output:
#   metric up 1
#   metric info 1 server=PROD1 version=16.0_SP04_PL06
#   metric uptime_seconds 1209600
#   metric engines 4
#   metric connections 212
#   metric connections_max 500
#   metric connections_pct 42.40
#   metric blocked 3
#   metric longest_blocked_seconds 95
#   metric blockers 1
#   metric open_transactions 7
#   metric oldest_transaction_seconds 1840
#   metric resource_used_pct 81.20 resource=number_of_locks
#   metric resource_reuse_count 0 resource=number_of_locks
#   metric monitoring 1
#   metric transactions_count 91230045
#   metric deadlocks_count 12
#   metric lock_waits_count 40211
#   metric cache_hit_pct 99.12 cache=default_data_cache
#   metric cache_logical_reads_count 880120334 cache=default_data_cache
#   metric cache_physical_reads_count 7745058 cache=default_data_cache
#   metric procedure_cache_hit_pct 98.40
#   metric procedure_cache_requests_count 5120044
#   metric procedure_cache_loads_count 81920
#   metric procedure_cache_stalls_count 0
#   metric statement_monitoring 1
#   metric statements_running 6
#   metric longest_statement_seconds 42
#
# Reading the results (starting points: tune them to your server):
#   Healthy  up 1; connections_pct below 80; blocked 0 or brief;
#            oldest_transaction_seconds in minutes; resource_used_pct below
#            80; resource_reuse_count steady; cache_hit_pct above 95;
#            procedure_cache_hit_pct above 95; longest_statement_seconds
#            what your work takes.
#   Watch    connections_pct above 80; longest_blocked_seconds above 60;
#            oldest_transaction_seconds above 600 (its log cannot be
#            truncated past it); resource_used_pct above 80;
#            resource_reuse_count rising; deadlocks_count rising;
#            cache_hit_pct below 90 (or the rate of physical reads rising);
#            procedure_cache_stalls_count rising (the cache is too small);
#            longest_statement_seconds far past what your work takes;
#            uptime_seconds back near 0: it restarted.
#   Act      up 0; connections_pct near 100 (logins are refused);
#            longest_blocked_seconds above 300; oldest_transaction_seconds
#            above 3600 while a log fills (sybase.database.log_used_pct).
#
# Requires: bash, isql (SAP Open Client 15.7 or later), awk, and a login
#   with mon_role (packs/sybase/README.md)
# Exit code: 0 on success, server up or down; 1 if the server refuses the
#   login or the query, or isql is missing
#
# Example (vigil.config):
#   [job.sybase_status]
#   file        = packs/sybase/status.sh
#   metric_name = sybase
#   run_every   = 1m
#   env         = SYBASE_SERVER=localhost:5000
#   env         = SYBASE_USER=vigil_monitor
#   secret      = SYBASE_PASSWORD=secret:SYBASE_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=status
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
# which the footer turns into a metric line; sp_monitorconfig's own rows
# start with |.
cat > "$work/q.sql" << 'SQL'
set nocount on
go
declare @v varchar(255), @max int, @n int
select @v = substring(@@version, charindex('/', @@version) + 1, 200)
select @v = substring(@v, 1, charindex('/', @v) - 1)
select @max = value from master..syscurconfigs
    where config = (select config from master..sysconfigures where name = 'number of user connections')
select @n = count(*) from master..sysprocesses where suid > 0
select 'm|up|1'
select 'm|info|1|server=' + @@servername + '|version=' + @v
select 'm|uptime_seconds|' + convert(varchar(20), datediff(ss, @@boottime, getdate()))
select 'm|engines|' + convert(varchar(20), count(*)) from master..sysengines where status = 'online'
select 'm|connections|' + convert(varchar(20), @n)
select 'm|connections_max|' + convert(varchar(20), @max)
select 'm|connections_pct|' + convert(varchar(20), convert(numeric(10, 2), 100.0 * @n / @max)) where @max > 0
select 'm|blocked|' + convert(varchar(20), count(*)) from master..sysprocesses where blocked > 0
select 'm|longest_blocked_seconds|' + convert(varchar(20), isnull(max(time_blocked), 0)) from master..sysprocesses where blocked > 0
select 'm|blockers|' + convert(varchar(20), count(distinct p.blocked)) from master..sysprocesses p
    where p.blocked > 0 and not exists (select 1 from master..sysprocesses b where b.spid = p.blocked and b.blocked > 0)
-- Every transaction open (systransactions); syslogshold has the oldest of
-- each database only, which is the one that holds its log.
select 'm|open_transactions|' + convert(varchar(20), count(*)) from master..systransactions
select 'm|oldest_transaction_seconds|' + convert(varchar(20), isnull(max(datediff(ss, starttime, getdate())), 0))
    from master..syslogshold where spid > 0
-- Since it started, which needs monitoring on and mon_role: monState, and
-- each data cache's reads, of which those from disk (its hit rate). In
-- exec(), so that a server without them still compiles the batch.
if exists (select 1 from master..syscurconfigs where value = 1
        and config = (select config from master..sysconfigures where name = 'enable monitoring'))
    and has_role('mon_role', 1) > 0
begin
    select 'm|monitoring|1'
    exec('select ''m|transactions_count|'' + convert(varchar(20), Transactions) from master..monState
        select ''m|deadlocks_count|'' + convert(varchar(20), NumDeadlocks) from master..monState
        select ''m|lock_waits_count|'' + convert(varchar(20), LockWaits) from master..monState
        select ''m|cache_hit_pct|'' + convert(varchar(20), convert(numeric(10, 2), 100.0 - 100.0 * PhysicalReads / LogicalReads)) + ''|cache='' + CacheName
            from master..monDataCache where LogicalReads > 0
        select ''m|cache_logical_reads_count|'' + convert(varchar(20), LogicalReads) + ''|cache='' + CacheName from master..monDataCache
        select ''m|cache_physical_reads_count|'' + convert(varchar(20), PhysicalReads) + ''|cache='' + CacheName from master..monDataCache
        select ''m|procedure_cache_hit_pct|'' + convert(varchar(20), convert(numeric(10, 2), 100.0 - 100.0 * Loads / Requests)) from master..monProcedureCache where Requests > 0
        select ''m|procedure_cache_requests_count|'' + convert(varchar(20), Requests) from master..monProcedureCache
        select ''m|procedure_cache_loads_count|'' + convert(varchar(20), Loads) from master..monProcedureCache
        select ''m|procedure_cache_stalls_count|'' + convert(varchar(20), Stalls) from master..monProcedureCache')
end
else
    select 'm|monitoring|0'
go
-- The statements running now, and the longest (monProcessStatement), but
-- this job's own: with monitoring, statement statistics, per object
-- statistics and wait event timing on, and mon_role.
if 4 = (select count(*) from master..syscurconfigs c, master..sysconfigures f where c.config = f.config and c.value > 0
        and f.name in ('enable monitoring', 'statement statistics active', 'per object statistics active', 'wait event timing'))
    and has_role('mon_role', 1) > 0
begin
    select 'm|statement_monitoring|1'
    exec('select ''m|statements_running|'' + convert(varchar(20), count(*)) from master..monProcessStatement where SPID != @@spid
        select ''m|longest_statement_seconds|'' + convert(varchar(20), isnull(max(datediff(ss, StartTime, getdate())), 0))
            from master..monProcessStatement where SPID != @@spid')
end
else
    select 'm|statement_monitoring|0'
go
-- Each resource against its limit: sp_monitorconfig, which needs mon_role.
if has_role('mon_role', 1) > 0 or has_role('sa_role', 1) > 0
    exec sp_monitorconfig 'all'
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
    # column separator, |, at both ends of a row. Of sp_monitorconfig's rows
    # (|Name|Num_free|Num_active|Pct_act|Max_Used|Reuse_cnt|...), each
    # resource with a limit.
    awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function tag(s) { s = trim(s); gsub(/[^A-Za-z0-9_.-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        { for (i = 1; i <= NF; i++) $i = trim($i) }
        $2 == "m" && $4 != "" {
            line = "metric " $3 " " $4
            for (i = 5; i <= NF; i++) if (index($i, "=") > 1) line = line " " substr($i, 1, index($i, "=") - 1) "=" tag(substr($i, index($i, "=") + 1))
            print line; next
        }
        $2 != "m" && NF >= 8 && $3 ~ /^[0-9]+$/ && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9.]+$/ && $7 ~ /^[0-9]+$/ {
            if ($3 + $4 == 0 || $2 ~ /^max online engines/) next
            r = tag($2)
            printf "metric resource_used_pct %.2f resource=%s\n", $5, r
            printf "metric resource_reuse_count %d resource=%s\n", $7, r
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
