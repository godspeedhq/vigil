#!/usr/bin/env bash
#
# queries.sh - the queries and requests an InfluxDB handles, and those that fail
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
# Reports the queries run, those that failed and those running, how long one
# takes on average, the HTTP requests and those refused (4xx) or failed (5xx),
# the logins and tokens refused, and the panics it recovered from; for
# InfluxDB 3, its query memory in use and the queries stopped for want of it.
# It only reads: every request is a GET, and it changes nothing.
#
# Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
# /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
# is set.
# What the scripts share is in _influxdb.sh, beside this one.
#
# Metrics:
#   up                         1 when InfluxDB answered, else 0 (and nothing
#                              more is read)
#   queries_count              queries run (a running total)
#   queries_active             queries running now (InfluxDB 1 and 2)
#   query_avg_ms               a query, on average since it started, in
#                              milliseconds
#   requests_count             InfluxDB 1 and 3: HTTP requests (a running
#                              total; InfluxDB 2 counts only those that
#                              succeed)
#   client_errors_count        requests refused, 4xx: lines or queries that do
#                              not parse, a database or bucket not there
#                              (InfluxDB 2: its writes and queries; a running
#                              total)
#   server_errors_count        requests that failed, 5xx (InfluxDB 2: its
#                              writes and queries; a running total)
#   auth_failed_count          InfluxDB 1: logins refused, 401 (a running
#                              total; InfluxDB 2 and 3 count them nowhere this
#                              pack can read)
#   panics_count               InfluxDB 1 and 3: panics it recovered from, or
#                              threads that panicked (a running total)
#   queries_failed_count       InfluxDB 2 and 3: queries that failed: did not
#                              compile, failed as they ran, or were refused (a
#                              running total)
#   query_memory_used_pct      InfluxDB 3: its query memory pool in use, of
#                              its limit
#   query_out_of_memory_count  InfluxDB 3: queries stopped for want of memory
#                              (a running total)
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric queries_count 7
#   metric queries_failed_count 4
#   metric queries_active 0
#   metric query_avg_ms 6.183516
#   metric client_errors_count 4
#   metric server_errors_count 0
#
# Reading the results (starting points: tune them to your own):
#   Healthy  queries_failed_count, server_errors_count and auth_failed_count
#            flat; query_avg_ms steady.
#   Watch    client_errors_count or queries_failed_count moving: dashboards or
#            tasks with queries that no longer work (a measurement renamed, a
#            bucket deleted); auth_failed_count moving: a client with a stale
#            token or password, or someone guessing; query_avg_ms rising.
#   Act      server_errors_count moving; panics_count moving;
#            query_out_of_memory_count moving, or query_memory_used_pct near
#            100: queries are stopped for want of memory.
#
# Requires: bash, curl, awk
# Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
#   the reading); 1 when it answers wrong (a login refused, not HTTP), said on
#   stderr, or curl or awk is missing

set -u

job=queries
# shellcheck source=/dev/null
. "$(dirname "$0")/_influxdb.sh"
needs curl awk

cat > "$work/v1.awk" <<'A'
function val(f,   s, i) {
    i = index($0, "\"values\":{"); if (!i) return 0
    s = substr($0, i + 10); i = index(s, "\"" f "\":"); if (!i) return 0
    s = substr(s, i + length(f) + 3); sub(/[,}].*/, "", s); return s + 0
}
function fmt(v,   s, a, d) {
    a = (v < 0 ? -v : v)
    if (v == int(v)) return sprintf("%.0f", v)
    d = 15 - length(sprintf("%.0f", int(a))); if (d > 6) d = 6
    s = sprintf("%." d "f", v); sub(/0+$/, "", s); sub(/\.$/, "", s); return s
}
index($0, "\"queryExecutor\":") == 1 { n0++; x = val("queriesExecuted"); s0 += x; if (n0 == 1 || x > m0) m0 = x; x = val("queriesActive"); s1 += x; if (n0 == 1 || x > m1) m1 = x; x = val("queryDurationNs"); s2 += x; if (n0 == 1 || x > m2) m2 = x; x = val("queriesFinished"); s3 += x; if (n0 == 1 || x > m3) m3 = x; x = val("recoveredPanics"); s8 += x; if (n0 == 1 || x > m8) m8 = x }
index($0, "\"httpd:") == 1 { n1++; x = val("req"); s4 += x; if (n1 == 1 || x > m4) m4 = x; x = val("clientError"); s5 += x; if (n1 == 1 || x > m5) m5 = x; x = val("serverError"); s6 += x; if (n1 == 1 || x > m6) m6 = x; x = val("authFail"); s7 += x; if (n1 == 1 || x > m7) m7 = x; x = val("recoveredPanics"); s9 += x; if (n1 == 1 || x > m9) m9 = x }
END {
    r["queries_count"] = s0 + 0
    print "metric queries_count " fmt(r["queries_count"])
    r["queries_active"] = s1 + 0
    print "metric queries_active " fmt(r["queries_active"])
    r["_qd"] = s2 + 0
    r["_qf"] = s3 + 0
    r["query_avg_ms"] = (r["_qf"] == 0 ? 0 : 0.000001 * r["_qd"] / r["_qf"]) + 0
    print "metric query_avg_ms " fmt(r["query_avg_ms"])
    r["requests_count"] = s4 + 0
    print "metric requests_count " fmt(r["requests_count"])
    r["client_errors_count"] = s5 + 0
    print "metric client_errors_count " fmt(r["client_errors_count"])
    r["server_errors_count"] = s6 + 0
    print "metric server_errors_count " fmt(r["server_errors_count"])
    r["auth_failed_count"] = s7 + 0
    print "metric auth_failed_count " fmt(r["auth_failed_count"])
    r["_p1"] = s8 + 0
    r["_p2"] = s9 + 0
    r["panics_count"] = r["_p1"] + r["_p2"] + 0
    print "metric panics_count " fmt(r["panics_count"])
}
A
# InfluxDB 1: what it counts is at /debug/vars (its /metrics has only its
# process). InfluxDB 2 and 3 have no such page: they go on to /metrics.
get '/debug/vars' vars 2> /dev/null
case $? in
    2) echo "metric up 0"; exit 0 ;;
esac
if [ -s "$work/vars" ] && grep -q '^"system": ' "$work/vars"; then
echo "metric up 1"
awk -f "$work/v1.awk" "$work/vars" || exit 1
exit 0
fi
page '/metrics'
readings <<'T'
_q2|sum|qc_requests_total
_q3|sum|http_requests_total|path~query
queries_count|add|_q2|_q3
_qf2|sum|qc_requests_total|result!=success
_qf3|sum|http_requests_total|path~query,status!=ok
queries_failed_count|add|_qf2|_qf3
queries_active|sum?|qc_all_active
_qs2|sum|qc_all_duration_seconds_sum
_qn2|sum|qc_all_duration_seconds_count
_qs3|sum|http_request_duration_seconds_sum|path~query
_qn3|sum|http_request_duration_seconds_count|path~query
_qs|add|_qs2|_qs3
_qn|add|_qn2|_qn3
_qa|div|_qs|_qn
query_avg_ms|mul|_qa|1000
requests_count|sum?|http_requests_total
_c2w|sum|http_write_request_count|status~^4
_c2q|sum|http_query_request_count|status~^4
_c3|sum|http_requests_total|status=client_error
_c2|add|_c2w|_c2q
client_errors_count|add|_c2|_c3
_s2w|sum|http_write_request_count|status~^5
_s2q|sum|http_query_request_count|status~^5
_s3|sum|http_requests_total|status=server_error
_s2|add|_s2w|_s2q
server_errors_count|add|_s2|_s3
panics_count|sum?|thread_panic_count_total
_mr|sum?|datafusion_mem_pool_bytes|state=reserved
_ml|sum?|datafusion_mem_pool_bytes|state=limit
query_memory_used_pct|pct|_mr|_ml
query_out_of_memory_count|sum?|query_datafusion_query_execution_ooms_total
T
exit 0
