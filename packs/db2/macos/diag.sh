#!/usr/bin/env bash
#
# diag.sh - IBM Db2: its diagnostic log, through SQL: the records of the
# last minutes by level, and the administration notifications, by message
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
# packs/db2/README.md grants) and reads the instance's diagnostic log
# (db2diag.log) and its administration notifications through
# PD_GET_DIAG_HIST: no file is read, so the job runs from any machine. Of
# the last DB2_DIAG_SECONDS (300: the job's 5 minutes): the records, and
# those at each level (critical, severe, error, warning); the
# administration notifications (ADM messages: what Db2 writes for its
# administrators, such as a full log, a failed archive, a tablespace full)
# at warning and above; and each message, how often, at its highest level.
#
# Db2 writes many records at level error that are its own (an internal
# return code on the way, a configuration file it could not open): count
# them, but alert on the notifications, and on severe and critical.
#
# DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
# job's secret line) as status.sh says; the password on no command line.
#
# Metrics:
#   records              of the last DB2_DIAG_SECONDS, in the diagnostic log
#   critical             of those, critical
#   severe               of those, severe
#   errors               of those, at level error (many are Db2's own)
#   warnings             of those, warnings
#   notifications        administration notifications (ADM) at warning and
#                        above
#   notification_count   of each message (ADM, and others with a number),
#                        how many, tagged message=<ADM1823 ...> and
#                        level=<critical, severe, error, warning>; the 20
#                        most frequent
#   up                   0, with reason=unreachable, when the database
#                        does not answer (and nothing else is printed)
#
# Example output:
#   metric records 41
#   metric critical 0
#   metric severe 0
#   metric errors 6
#   metric warnings 3
#   metric notifications 2
#   metric notification_count 2 message=ADM1823 level=error
#
# Reading the results (starting points: tune them to your database):
#   Healthy  critical 0; severe 0; notifications 0.
#   Watch    notifications above 0: notification_count says which (look
#            the message up: db2 ? ADM1823); warnings rising.
#   Act      critical above 0; severe above 0; a notification at level
#            error or above.
#
# Requires: bash, IBM Data Server Driver for ODBC and CLI (db2cli), awk, and
#   a user with the role packs/db2/README.md grants
# Exit code: 0 on success, database up or down; 1 if the database refuses
#   the login or the query, or db2cli is missing
#
# Example (vigil.config):
#   [job.db2_diag]
#   file        = packs/db2/diag.sh
#   metric_name = db2.diag
#   cron        = 4/5 * * * *
#   env         = DB2_HOST=localhost
#   env         = DB2_PORT=50000
#   env         = DB2_DATABASE=SALES
#   env         = DB2_USER=vigilmon
#   env         = DB2_DIAG_SECONDS=300
#   secret      = DB2_PASSWORD=secret:DB2_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=diag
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
window=${DB2_DIAG_SECONDS:-300}
case $window in '' | *[!0-9]*) echo "$me: DB2_DIAG_SECONDS is not a number of seconds: $window" >&2; exit 1 ;; esac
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
SELECT 'm|records|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL));
SELECT 'm|critical|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'C';
SELECT 'm|severe|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'S';
SELECT 'm|errors|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'E';
SELECT 'm|warnings|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'W';
SELECT 'm|notifications|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE MSGTYPE = 'ADM' AND LEVEL IN ('C', 'S', 'E', 'W');
SELECT 'm|notification_count|' || VARCHAR(COUNT(*)) || '|message=' || MSGTYPE || VARCHAR(MSGNUM) || '|level=' || CASE MIN(CASE LEVEL WHEN 'C' THEN 1 WHEN 'S' THEN 2 WHEN 'E' THEN 3 ELSE 4 END) WHEN 1 THEN 'critical' WHEN 2 THEN 'severe' WHEN 3 THEN 'error' ELSE 'warning' END FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE MSGNUM IS NOT NULL AND LEVEL IN ('C', 'S', 'E', 'W') GROUP BY MSGTYPE, MSGNUM ORDER BY COUNT(*) DESC FETCH FIRST 20 ROWS ONLY;
SQL
sed -i.bak "s/WINDOW/$window/g" "$work/q.sql" && rm -f "$work/q.sql.bak"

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
