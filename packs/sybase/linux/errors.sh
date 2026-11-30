#!/usr/bin/env bash
#
# errors.sh - SAP ASE: its error log, through SQL: the messages of the last
# minutes, the errors and the severe, tasks waiting for log space, and
# which errors, by number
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
# login with mon_role only, and reads the server's error log as
# monErrorLog keeps it: its last messages, in memory, which the error log
# pipe fills. No file is read, so the job runs from any machine, and the
# log's turns (a new file each week, say) do not matter. Of the last
# SYBASE_ERRORLOG_SECONDS (300: the job's 5 minutes): the messages, the
# errors (severity 11 and above; 10 is information), the severe (17 and
# above: a resource gone, or the server itself), the log suspensions (a
# task waiting for space in a log, or a log at its last-chance
# threshold), and each error's number and how often.
#
# It needs, as sa, once (packs/sybase/README.md):
#   sp_configure 'errorlog pipe max messages', 1000
#   sp_configure 'errorlog pipe active', 1
# Without them, or without mon_role, it reads readable 0, and nothing more.
#
# SYBASE_SERVER is host:port (db1.example.com:5000), or a server's name in
# the interfaces file. The password is SYBASE_PASSWORD, from the job's
# secret line, and goes to isql on its standard input: on no command line.
# isql is SYBASE_ISQL, else the one on the PATH, else $SYBASE's.
#
# Metrics:
#   readable         1 when the error log can be read (monitoring, the error
#                    log pipe, mon_role); 0, and nothing more, when not
#   messages         of the last SYBASE_ERRORLOG_SECONDS
#   errors           of those, the errors (severity 11 and above)
#   severe_errors    of those, the severe (severity 17 and above)
#   log_suspends     of those, tasks waiting for space in a log (7413), and
#                    logs at their last-chance threshold
#   error_count      of each error number, how many, tagged number=<it> and
#                    severity=<the highest>; the 20 most frequent
#   up               0, with reason=unreachable or timeout, when the server
#                    does not answer (and nothing else is printed)
#
# Example output:
#   metric readable 1
#   metric messages 14
#   metric errors 3
#   metric severe_errors 1
#   metric log_suspends 2
#   metric error_count 2 number=2812 severity=16
#   metric error_count 1 number=1105 severity=17
#
# Reading the results (starting points: tune them to your server):
#   Healthy  readable 1; errors 0; severe_errors 0; log_suspends 0.
#   Watch    errors above 0: error_count says which (2812: a procedure
#            not found, often sp_thresholdaction, which a server does not
#            have until someone writes it).
#   Act      severe_errors above 0 (1105: a segment full; 17 and above: a
#            resource gone, or the server itself); log_suspends above 0:
#            a log is full and its tasks wait (sybase.database.log_full).
#
# Requires: bash, isql (SAP Open Client 15.7 or later), awk, sort, and a
#   login with mon_role (packs/sybase/README.md)
# Exit code: 0 on success, server up or down; 1 if the server refuses the
#   login or the query, or isql is missing
#
# Example (vigil.config):
#   [job.sybase_errors]
#   file        = packs/sybase/errors.sh
#   metric_name = sybase.errorlog
#   cron        = 4/5 * * * *
#   env         = SYBASE_SERVER=localhost:5000
#   env         = SYBASE_USER=vigil_monitor
#   env         = SYBASE_ERRORLOG_SECONDS=300
#   secret      = SYBASE_PASSWORD=secret:SYBASE_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=errors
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
window=${SYBASE_ERRORLOG_SECONDS:-300}
case $window in '' | *[!0-9]*) echo "$me: SYBASE_ERRORLOG_SECONDS is not a number of seconds: $window" >&2; exit 1 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-sybase.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>...,
# which the footer turns into a metric line.
cat > "$work/q.sql" << 'SQL'
set nocount on
go
-- The error log as monErrorLog keeps it (its last messages, in memory),
-- which needs monitoring on, the error log pipe on, and mon_role.
declare @on int
select @on = count(*) from master..syscurconfigs c, master..sysconfigures f
    where c.config = f.config and c.value > 0 and f.name in ('enable monitoring', 'errorlog pipe active', 'errorlog pipe max messages')
if @on = 3 and has_role('mon_role', 1) > 0
begin
    select 'm|readable|1'
    -- The messages of the last WINDOW seconds: all of them; errors
    -- (severity 11 and above: 10 is information); the severe (17 and
    -- above: resources, or the server itself); and the log suspensions
    -- (a task waiting for log space, 7413, and a log at its last-chance
    -- threshold).
    -- monErrorLog is stateful: a connection is given each message once, so
    -- it is read once, into a table of this session's own, and counted
    -- there.
    create table #e (n int, s int, t datetime, m varchar(512) null)
    exec('insert #e select ErrorNumber, Severity, Time, ErrorMessage from master..monErrorLog where datediff(ss, Time, getdate()) <= WINDOW')
    select 'm|messages|' + convert(varchar(20), count(*)) from #e
    select 'm|errors|' + convert(varchar(20), count(*)) from #e where s >= 11
    select 'm|severe_errors|' + convert(varchar(20), count(*)) from #e where s >= 17
    select 'm|log_suspends|' + convert(varchar(20), count(*)) from #e where n = 7413 or m like '%has fallen critically low%'
    select 'm|error_count|' + convert(varchar(20), count(*)) + '|number=' + convert(varchar(20), n) + '|severity=' + convert(varchar(20), max(s))
        from #e where s >= 11 group by n
end
else
    select 'm|readable|0'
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
    # column separator, |, at both ends of a row. At most 20 error numbers,
    # the most frequent.
    awk -F'|' '
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        function tag(s) { s = trim(s); gsub(/[^A-Za-z0-9_.-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        { for (i = 1; i <= NF; i++) $i = trim($i) }
        $2 == "m" && $4 != "" {
            line = "metric " $3 " " $4
            for (i = 5; i <= NF; i++) if (index($i, "=") > 1) line = line " " substr($i, 1, index($i, "=") - 1) "=" tag(substr($i, index($i, "=") + 1))
            if ($3 == "error_count") print $4 "\t" line > "/dev/stderr"; else print line
        }' "$work/out" 2> "$work/counts"
    sort -t "$(printf '\t')" -k 1,1nr "$work/counts" | head -n 20 | cut -f 2-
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
