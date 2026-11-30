#!/usr/bin/env bash
#
# storage.sh - IBM Db2: each tablespace, normal or why not, and its space,
# the file systems under it, the transaction log and what holds it, and a
# database left pending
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
# packs/db2/README.md grants) and reads, for each tablespace: its state
# (NORMAL, or what it is instead: BACKUP_PENDING, OFFLINE, QUIESCED ...);
# for one whose space Db2 manages (DMS, automatic storage): the share of it
# in use and what is free; for one that grows by itself (auto-resize), how
# near it is to the most it may grow to, when that is set; and the file
# system under its containers, which is what an auto-resizing tablespace
# fills in the end. Then: containers Db2 cannot reach; the transaction log
# in use against what it may use (primary and secondary logs), the
# secondary logs taken, and how long the transaction that holds the oldest
# log has been open (the log cannot be reused past it); and whether the
# database waits for a backup, a restore or a rollforward.
#
# DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
# job's secret line) as status.sh says; the password on no command line.
#
# Metrics:
#   tablespaces               in the database
#   tablespace_normal         1 when the tablespace is NORMAL, else 0;
#                             tagged tablespace=<its name> and state=<its
#                             state>
#   tablespace_used_pct       of its usable space, in use (DMS and
#                             automatic storage); tagged auto_resize=<yes,
#                             no>: one that grows by itself will be near 100
#                             between growths
#   tablespace_free_bytes     its usable space free
#   tablespace_max_used_pct   for one that grows by itself and has a most
#                             (MAXSIZE): the share of that in use
#   containers_inaccessible   containers Db2 cannot reach
#   filesystem_used_pct       the fullest file system under a tablespace's
#                             containers
#   log_used_pct              of the transaction log it may use (primary and
#                             secondary), in use
#   log_used_bytes            in use
#   log_available_bytes       still free
#   secondary_logs            secondary log files taken (the primary ones
#                             were not enough)
#   log_holder_seconds        how long the transaction that holds the oldest
#                             log has been open; tagged application=<its
#                             name>
#   backup_pending            1 when the database waits for a backup before
#                             it can be used, else 0
#   restore_pending           the same, for a restore
#   rollfwd_pending           the same, for a rollforward
#   up                        0, with reason=unreachable, when the database
#                             does not answer (and nothing else is printed)
#
# Example output:
#   metric tablespaces 6
#   metric tablespace_normal 1 tablespace=USERSPACE1 state=NORMAL
#   metric tablespace_used_pct 41.20 tablespace=USERSPACE1 auto_resize=yes
#   metric tablespace_free_bytes 6291456000 tablespace=USERSPACE1
#   metric tablespace_max_used_pct 22.10 tablespace=USERSPACE1
#   metric containers_inaccessible 0
#   metric filesystem_used_pct 63.40 tablespace=USERSPACE1
#   metric log_used_pct 12.50
#   metric log_used_bytes 41943040
#   metric log_available_bytes 293601280
#   metric secondary_logs 0
#   metric log_holder_seconds 35 application=db2bp
#   metric backup_pending 0
#   metric restore_pending 0
#   metric rollfwd_pending 0
#
# Reading the results (starting points: tune them to your database):
#   Healthy  tablespace_normal 1; tablespace_used_pct below 80 (for one that
#            does not grow by itself); filesystem_used_pct below 80;
#            log_used_pct below 50; secondary_logs 0; no pending.
#   Watch    tablespace_used_pct above 80 where auto_resize=no;
#            tablespace_max_used_pct above 80; filesystem_used_pct above 80;
#            log_used_pct above 50; secondary_logs above 0;
#            log_holder_seconds in minutes.
#   Act      tablespace_normal 0; containers_inaccessible above 0;
#            tablespace_used_pct above 95 where auto_resize=no;
#            filesystem_used_pct above 95; log_used_pct above 85 (SQL0964C,
#            the log is full, comes next); any pending 1.
#
# Requires: bash, IBM Data Server Driver for ODBC and CLI (db2cli), awk, and
#   a user with the role packs/db2/README.md grants
# Exit code: 0 on success, database up or down; 1 if the database refuses
#   the login or the query, or db2cli is missing
#
# Example (vigil.config):
#   [job.db2_storage]
#   file        = packs/db2/storage.sh
#   metric_name = db2.storage
#   cron        = 2/5 * * * *
#   env         = DB2_HOST=localhost
#   env         = DB2_PORT=50000
#   env         = DB2_DATABASE=SALES
#   env         = DB2_USER=vigilmon
#   secret      = DB2_PASSWORD=secret:DB2_MONITOR_PASSWORD

set -u
export LC_ALL=C

me=storage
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
SELECT 'm|tablespaces|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_TABLESPACE(NULL, -2));
SELECT 'm|tablespace_normal|' || CASE WHEN TBSP_STATE = 'NORMAL' THEN '1' ELSE '0' END || '|tablespace=' || TBSP_NAME || '|state=' || TBSP_STATE FROM TABLE(MON_GET_TABLESPACE(NULL, -2));
SELECT 'm|tablespace_used_pct|' || VARCHAR(DECIMAL(100.0 * TBSP_USED_PAGES / TBSP_USABLE_PAGES, 12, 2)) || '|tablespace=' || TBSP_NAME || '|auto_resize=' || CASE WHEN TBSP_AUTO_RESIZE_ENABLED = 1 THEN 'yes' ELSE 'no' END FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_TYPE = 'DMS' AND TBSP_USABLE_PAGES > 0;
SELECT 'm|tablespace_free_bytes|' || VARCHAR((TBSP_USABLE_PAGES - TBSP_USED_PAGES) * TBSP_PAGE_SIZE) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_TYPE = 'DMS';
SELECT 'm|tablespace_max_used_pct|' || VARCHAR(DECIMAL(100.0 * TBSP_USED_PAGES * TBSP_PAGE_SIZE / TBSP_MAX_SIZE, 12, 2)) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_AUTO_RESIZE_ENABLED = 1 AND TBSP_MAX_SIZE > 0;
SELECT 'm|containers_inaccessible|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_CONTAINER(NULL, -2)) WHERE ACCESSIBLE = 0;
SELECT 'm|filesystem_used_pct|' || VARCHAR(DECIMAL(MAX(100.0 * FS_USED_SIZE / FS_TOTAL_SIZE), 12, 2)) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_CONTAINER(NULL, -2)) WHERE FS_TOTAL_SIZE > 0 GROUP BY TBSP_NAME;
SELECT 'm|log_used_pct|' || VARCHAR(DECIMAL(100.0 * TOTAL_LOG_USED / (TOTAL_LOG_USED + TOTAL_LOG_AVAILABLE), 12, 2)) FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) WHERE TOTAL_LOG_AVAILABLE >= 0;
SELECT 'm|log_used_bytes|' || VARCHAR(TOTAL_LOG_USED) FROM TABLE(MON_GET_TRANSACTION_LOG(-2));
SELECT 'm|log_available_bytes|' || VARCHAR(TOTAL_LOG_AVAILABLE) FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) WHERE TOTAL_LOG_AVAILABLE >= 0;
SELECT 'm|secondary_logs|' || VARCHAR(SEC_LOGS_ALLOCATED) FROM TABLE(MON_GET_TRANSACTION_LOG(-2));
SELECT 'm|log_holder_seconds|' || VARCHAR((DAYS(CURRENT TIMESTAMP) - DAYS(U.UOW_START_TIME)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(U.UOW_START_TIME)) || '|application=' || U.APPLICATION_NAME FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) L, TABLE(MON_GET_UNIT_OF_WORK(NULL, -2)) U WHERE U.APPLICATION_HANDLE = L.APPLID_HOLDING_OLDEST_XACT AND U.UOW_START_TIME IS NOT NULL;
SELECT 'm|' || NAME || '|' || CASE WHEN VALUE = 'YES' THEN '1' ELSE '0' END FROM SYSIBMADM.DBCFG WHERE NAME IN ('backup_pending', 'rollfwd_pending', 'restore_pending');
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
