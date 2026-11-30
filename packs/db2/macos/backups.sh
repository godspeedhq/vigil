#!/usr/bin/env bash
#
# backups.sh - IBM Db2: since the last full backup and the last of any
# kind, whether the last failed, and the transaction logs archived, from
# the database's own history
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
# packs/db2/README.md grants) and reads the database's recovery history
# (SYSIBMADM.DB_HISTORY), which every backup and every archived log is
# written to, success or not: how long since the last full backup that
# succeeded (online or offline), and since the last backup of any kind
# (incremental and delta too); whether the last backup failed, and how many
# failed in the last 24 hours; whether logs are archived (LOGARCHMETH1); and
# how long since a log was last archived, and how many archives failed in
# the last 24 hours. A database whose logs are archived and whose archiving
# stops keeps its logs, until the log path fills.
#
# DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
# job's secret line) as status.sh says; the password on no command line.
#
# Metrics:
#   last_full_backup_seconds   since the last full backup that succeeded
#                              ended (none in the history: no reading)
#   last_backup_seconds        since the last backup of any kind that
#                              succeeded ended
#   backup_failed              1 when the last backup failed, else 0;
#                              tagged sqlcode=<its SQLCODE>
#   backups_failed_24h         backups that failed in the last 24 hours
#   archive_logging            1 when logs are archived (LOGARCHMETH1 not
#                              OFF), else 0
#   last_log_archive_seconds   since a log was last archived
#   log_archives_failed_24h    archives that failed in the last 24 hours
#   up                         0, with reason=unreachable, when the database
#                              does not answer (and nothing else is printed)
#
# Example output:
#   metric last_full_backup_seconds 41200
#   metric last_backup_seconds 3300
#   metric backup_failed 0 sqlcode=0
#   metric backups_failed_24h 0
#   metric archive_logging 1
#   metric last_log_archive_seconds 120
#   metric log_archives_failed_24h 0
#
# Reading the results (starting points: tune them to your schedule):
#   Healthy  last_full_backup_seconds within your schedule (a day, a week);
#            backup_failed 0; archive_logging 1 where you recover to a
#            point in time; last_log_archive_seconds near your log's pace.
#   Watch    last_full_backup_seconds past your schedule;
#            backups_failed_24h above 0; last_log_archive_seconds far past
#            your log's pace (archiving may have stopped).
#   Act      backup_failed 1; log_archives_failed_24h above 0;
#            last_full_backup_seconds far past your schedule.
#
# Requires: bash, IBM Data Server Driver for ODBC and CLI (db2cli), awk, and
#   a user with the role packs/db2/README.md grants
# Exit code: 0 on success, database up or down; 1 if the database refuses
#   the login or the query, or db2cli is missing
#
# Example (vigil.config):
#   [job.db2_backups]
#   file        = packs/db2/backups.sh
#   metric_name = db2.backups
#   cron        = 12/15 * * * *
#   env         = DB2_HOST=localhost
#   env         = DB2_PORT=50000
#   env         = DB2_DATABASE=SALES
#   env         = DB2_USER=vigilmon
#   secret      = DB2_PASSWORD=secret:DB2_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=backups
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
SELECT 'm|last_full_backup_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND OPERATIONTYPE IN ('F', 'N') AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|last_backup_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|backup_failed|' || CASE WHEN SQLCODE < 0 THEN '1' ELSE '0' END || '|sqlcode=' || COALESCE(VARCHAR(SQLCODE), '0') FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' ORDER BY START_TIME DESC FETCH FIRST 1 ROW ONLY;
SELECT 'm|backups_failed_24h|' || VARCHAR(COUNT(*)) FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND SQLCODE < 0 AND TIMESTAMP_FORMAT(START_TIME, 'YYYYMMDDHH24MISS') > CURRENT TIMESTAMP - 24 HOURS;
SELECT 'm|archive_logging|' || CASE WHEN VALUE = 'OFF' THEN '0' ELSE '1' END FROM SYSIBMADM.DBCFG WHERE NAME = 'logarchmeth1';
SELECT 'm|last_log_archive_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'X' AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|log_archives_failed_24h|' || VARCHAR(COUNT(*)) FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'X' AND SQLCODE < 0 AND TIMESTAMP_FORMAT(START_TIME, 'YYYYMMDDHH24MISS') > CURRENT TIMESTAMP - 24 HOURS;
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
if grep -q -E 'SQL30081N|SQL1336N' "$work/out"; then
    echo "metric up 0 reason=unreachable"
    exit 0
fi
echo "$me: the query failed: ${why:-db2cli exited $rc}" >&2
exit 1
