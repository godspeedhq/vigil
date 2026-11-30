#!/usr/bin/env bash
#
# hadr.sh - IBM Db2 HADR: the database's role, and for each standby
# whether it is connected and in peer state, how far behind it receives and
# replays, and how long the primary's commits wait for it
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
# Connects as status.sh does (db2cli, a db2cli.ini of its own, the role
# packs/db2/README.md grants) to the HADR primary, and reads MON_GET_HADR:
# its role (standard: no HADR; primary; standby), and for each standby:
# connected or not, and its state (PEER, or REMOTE_CATCHUP, DISCONNECTED
# ...) with the sync mode; the log the standby has not received yet
# (bytes); the log it has received and not replayed; how far, in time, the
# log it has received and the log it has replayed trail the primary's; the
# heartbeats it missed; how full its log spool is; and how long the
# primary's commits have waited for it (a running total).
#
# A standby takes no connection unless reads on standby are on (SQL1776N):
# point the job at the primary. Pointed at a standby, it reads
# role 1 role=standby, and nothing more.
#
# DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
# job's secret line) as status.sh says; the password on no command line.
#
# Metrics:
#   role                  1, tagged role=<standard, primary, standby>
#   standbys              the standbys the primary has (0: no HADR)
#   connected             1 when the standby is connected, else 0; tagged
#                         standby=<its host> and status=<CONNECTED,
#                         DISCONNECTED, CONGESTED>
#   peer                  1 when it is in PEER state, else 0; tagged
#                         state=<PEER, REMOTE_CATCHUP, DISCONNECTED ...>
#                         and syncmode=<SYNC, NEARSYNC, ASYNC, SUPERASYNC>
#   log_gap_bytes         the log the standby has not received yet
#   replay_gap_bytes      the log it has received and not replayed
#   log_lag_seconds       how far the log it has received trails the
#                         primary's, in time (0 once it has caught up:
#                         just after it starts, the times can differ
#                         while the log does not)
#   replay_lag_seconds    how far the log it has replayed trails the
#                         primary's: what a takeover now would not have
#   heartbeats_missed     heartbeats it missed (a running total)
#   spool_used_pct        of its log spool, in use (when it spools)
#   commit_wait_ms_count  how long the primary's commits have waited for it
#                         (a running total)
#   up                    0, with reason=unreachable, when the database
#                         does not answer (and nothing else is printed)
#
# Example output:
#   metric role 1 role=primary
#   metric standbys 1
#   metric connected 1 standby=db2b status=CONNECTED
#   metric peer 1 standby=db2b state=PEER syncmode=NEARSYNC
#   metric log_gap_bytes 0 standby=db2b
#   metric replay_gap_bytes 0 standby=db2b
#   metric log_lag_seconds 0 standby=db2b
#   metric replay_lag_seconds 0 standby=db2b
#   metric heartbeats_missed 0 standby=db2b
#   metric commit_wait_ms_count 412 standby=db2b
#
# Reading the results (starting points: tune them to your sync mode):
#   Healthy  connected 1; peer 1 (in SYNC and NEARSYNC); gaps near 0;
#            replay_lag_seconds in seconds.
#   Watch    peer 0 with state=REMOTE_CATCHUP (catching up: commits do not
#            wait for it meanwhile); replay_lag_seconds in minutes;
#            commit_wait_ms_count rising fast (the standby slows the
#            primary); heartbeats_missed rising.
#   Act      connected 0 (the primary runs with no standby); log_gap_bytes
#            growing; replay_lag_seconds growing without end.
#
# Requires: bash, IBM Data Server Driver for ODBC and CLI (db2cli), awk, and
#   a user with the role packs/db2/README.md grants
# Exit code: 0 on success, database up or down; 1 if the database refuses
#   the login or the query, or db2cli is missing
#
# Example (vigil.config):
#   [job.db2_hadr]
#   file        = packs/db2/hadr.sh
#   metric_name = db2.hadr
#   run_every   = 1m
#   env         = DB2_HOST=localhost
#   env         = DB2_PORT=50000
#   env         = DB2_DATABASE=SALES
#   env         = DB2_USER=vigilmon
#   secret      = DB2_PASSWORD=secret:DB2_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=hadr
# db2cli: DB2_CLIDRIVER's, else IBM_DB_HOME's, else the one on the PATH.
client=''
for d in "${DB2_CLIDRIVER-}" "${IBM_DB_HOME-}"; do
    [ -n "$d" ] && [ -x "$d/bin/db2cli" ] && { client=$d/bin/db2cli; break; }
done
[ -n "$client" ] || client=$(command -v db2cli 2> /dev/null) || client=''
[ -n "$client" ] && [ -x "$client" ] || { echo "$me: db2cli not found: install IBM Data Server Driver for ODBC and CLI, and set DB2_CLIDRIVER to its folder (or put its bin on the PATH)" >&2; exit 1; }
[ -n "${DB2_PASSWORD-}" ] || { echo "$me: no password: the job's secret line gives DB2_PASSWORD" >&2; exit 1; }
[ -n "${DB2_DATABASE-}" ] || { echo "$me: no DB2_DATABASE: set it to the database's name" >&2; exit 1; }
case $DB2_PASSWORD in *$'\n'* | *$'\r'*) echo "$me: the password holds a line break, which db2cli.ini cannot" >&2; exit 1 ;; esac
# The driver finds its libraries in its own lib folder only through the
# loader's path.
drv=$(cd "$(dirname "$client")/.." && pwd)
case $(uname -s) in
    Darwin) export DYLD_LIBRARY_PATH="$drv/lib${DYLD_LIBRARY_PATH:+:$DYLD_LIBRARY_PATH}" ;;
    *) export LD_LIBRARY_PATH="$drv/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ;;
esac
work=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/vigil-db2.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT

# The connection, in a db2cli.ini of this job's own: the password in it,
# never on a command line, the folder readable by this account only.
(
    umask 077
    printf '[VIGIL]\nDatabase=%s\nHostname=%s\nPort=%s\nProtocol=TCPIP\nUID=%s\nPWD=%s\nConnectTimeout=10\nQueryTimeout=30\n' \
        "$DB2_DATABASE" "${DB2_HOST:-localhost}" "${DB2_PORT:-50000}" "${DB2_USER:-vigilmon}" "$DB2_PASSWORD" > "$work/db2cli.ini"
    if [ -n "${DB2_AUTHENTICATION-}" ]; then printf 'Authentication=%s\n' "$DB2_AUTHENTICATION" >> "$work/db2cli.ini"; fi
    if [ -n "${DB2_SSL_CERT-}" ]; then printf 'Security=SSL\nSSLServerCertificate=%s\n' "$DB2_SSL_CERT" >> "$work/db2cli.ini"; fi
)
export DB2CLIINIPATH=$work

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>...,
# which the footer turns into a metric line. Ages are counted exactly, in
# seconds (TIMESTAMPDIFF estimates: 30-day months).
cat > "$work/q.sql" << 'SQL'
SELECT 'm|role|1|role=' || LCASE(VALUE) FROM SYSIBMADM.DBCFG WHERE NAME = 'hadr_db_role';
SELECT 'm|standbys|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|connected|' || CASE WHEN HADR_CONNECT_STATUS = 'CONNECTED' THEN '1' ELSE '0' END || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) || '|status=' || HADR_CONNECT_STATUS FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|peer|' || CASE WHEN HADR_STATE = 'PEER' THEN '1' ELSE '0' END || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) || '|state=' || HADR_STATE || '|syncmode=' || HADR_SYNCMODE FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|log_gap_bytes|' || VARCHAR(HADR_LOG_GAP) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|replay_gap_bytes|' || VARCHAR(STANDBY_RECV_REPLAY_GAP) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE STANDBY_RECV_REPLAY_GAP IS NOT NULL;
SELECT 'm|log_lag_seconds|' || VARCHAR(CASE WHEN STANDBY_LOG_POS >= PRIMARY_LOG_POS THEN 0 ELSE (DAYS(PRIMARY_LOG_TIME) - DAYS(STANDBY_LOG_TIME)) * 86400 + MIDNIGHT_SECONDS(PRIMARY_LOG_TIME) - MIDNIGHT_SECONDS(STANDBY_LOG_TIME) END) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE PRIMARY_LOG_TIME IS NOT NULL AND STANDBY_LOG_TIME IS NOT NULL;
SELECT 'm|replay_lag_seconds|' || VARCHAR(CASE WHEN STANDBY_REPLAY_LOG_POS >= PRIMARY_LOG_POS THEN 0 ELSE (DAYS(PRIMARY_LOG_TIME) - DAYS(STANDBY_REPLAY_LOG_TIME)) * 86400 + MIDNIGHT_SECONDS(PRIMARY_LOG_TIME) - MIDNIGHT_SECONDS(STANDBY_REPLAY_LOG_TIME) END) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE PRIMARY_LOG_TIME IS NOT NULL AND STANDBY_REPLAY_LOG_TIME IS NOT NULL;
SELECT 'm|heartbeats_missed|' || VARCHAR(HEARTBEAT_MISSED) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|spool_used_pct|' || VARCHAR(DECIMAL(STANDBY_SPOOL_PERCENT, 12, 2)) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE STANDBY_SPOOL_PERCENT IS NOT NULL AND STANDBY_SPOOL_PERCENT >= 0;
SELECT 'm|commit_wait_ms_count|' || VARCHAR(LOG_HADR_WAIT_TIME) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
SQL

"$client" execsql -dsn VIGIL -inputsql "$work/q.sql" > "$work/out" 2>&1
rc=$?
# db2cli carries on past a statement that fails, and exits 0: what failed
# is in its SQLState lines. Warnings (01...) and no rows (02000) are not
# failures.
states=$(sed -n 's/.*SQLState *: *\([0-9A-Z]\{5\}\).*/\1/p' "$work/out" | grep -v -E '^(01|02)' | sort -u | tr '\n' ' ')
if [ "$rc" -eq 0 ] && [ -z "$states" ] && grep -q '^ *m|' "$work/out"; then
    # The readings as metric lines: a tag's value keeps A-Z, a-z, 0-9, _, .
    # and -, has anything else as _, at most 120 characters. A value gets
    # the 0 Db2 leaves out before a decimal point (.05).
    awk -F'|' '
        function tag(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); gsub(/[^A-Za-z0-9_.-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        { sub(/^[ \t]+/, ""); sub(/[ \t]+$/, "") }
        $1 == "m" && $3 != "" {
            v = $3; sub(/^\./, "0.", v); sub(/^-\./, "-0.", v)
            line = "metric " $2 " " v
            for (i = 4; i <= NF; i++) if (index($i, "=") > 1) line = line " " substr($i, 1, index($i, "=") - 1) "=" tag(substr($i, index($i, "=") + 1))
            print line
        }' "$work/out"
    exit 0
fi
why=$(grep -E 'SQL[0-9]+[NC]|SQLState|ErrorMsg' "$work/out" | grep -o 'SQL[0-9]*[NC] .*' | head -n 2 | tr -s '\r\n\t' '   ' | cut -c 1-300)
[ -n "$why" ] || why=$(tr -s '\r\n\t' '   ' < "$work/out" | cut -c 1-300)
# It could not be reached: a reading, not a failure (SQL30081N: no route,
# nothing listening, a time out). A refused login (08001 with SQL30082N,
# 28000) and a failed query are failures.
if grep -q 'SQL30082N' "$work/out"; then
    echo "$me: the database refused the login: $why" >&2
    exit 1
fi
if grep -q 'SQL1776N' "$work/out"; then
    echo "metric role 1 role=standby"
    exit 0
fi
if grep -q -E 'SQL30081N|SQL1336N' "$work/out"; then
    echo "metric up 0 reason=unreachable"
    exit 0
fi
echo "$me: the query failed: ${why:-db2cli exited $rc}" >&2
exit 1
