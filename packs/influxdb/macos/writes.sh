#!/usr/bin/env bash
#
# writes.sh - the points an InfluxDB writes, and those it fails or drops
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
# Reports the points written, those that failed and those dropped (outside
# their retention, or past a series limit: InfluxDB keeps no error for them
# but the writer's), the write requests and those refused, the bytes, and
# writes to its shards that failed or timed out. A writer that sends to a
# database or a bucket that is not there, a token that may not write, lines
# that do not parse: each is a request refused here. It only reads: every
# request is a GET, and it changes nothing.
#
# Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
# /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
# is set.
# What the scripts share is in _influxdb.sh, beside this one.
#
# Metrics:
#   up                           1 when InfluxDB answered, else 0 (and nothing
#                                more is read)
#   points_written_count         points (InfluxDB 3: lines) written and kept
#                                (a running total)
#   points_failed_count          points it failed to write, or (InfluxDB 3)
#                                lines it rejected (a running total)
#   points_dropped_count         points dropped: outside their retention, or
#                                past a series limit (InfluxDB 1 and 2; a
#                                running total)
#   write_requests_count         write requests (a running total)
#   write_bytes_count            bytes written to it (a running total)
#   write_requests_active        InfluxDB 1: write requests being handled now
#   write_errors_count           InfluxDB 1: writes to its shards that failed
#                                (a running total)
#   write_timeouts_count         writes to its shards that timed out (InfluxDB
#                                1 and 2; a running total)
#   write_requests_failed_count  InfluxDB 2 and 3: write requests refused or
#                                failed, any status but success (a running
#                                total; a token refused is not among them)
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric points_written_count 400
#   metric points_failed_count 0
#   metric points_dropped_count 151
#   metric write_requests_count 9
#   metric write_bytes_count 9265
#   metric write_requests_active 0
#   metric write_errors_count 1
#   metric write_timeouts_count 0
#
# Reading the results (starting points: tune them to your own):
#   Healthy  points_written_count moving at the rate your writers send;
#            points_failed_count, points_dropped_count and the failed requests
#            flat.
#   Watch    points_dropped_count moving: points older than their retention (a
#            writer's clock, or a backfill), or a series limit reached
#            (InfluxDB 1: max-series-per-database);
#            write_requests_failed_count moving: a writer refused (a database
#            or bucket not there, a token that may not write, lines that do
#            not parse).
#   Act      points_written_count flat while writers send: nothing is kept;
#            points_failed_count or write_errors_count moving: writes to its
#            shards fail (disk full, or a shard that cannot be opened);
#            write_timeouts_count moving.
#
# Requires: bash, curl, awk
# Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
#   the reading); 1 when it answers wrong (a login refused, not HTTP), said on
#   stderr, or curl or awk is missing

set -u

job=writes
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
index($0, "\"httpd:") == 1 { n0++; x = val("pointsWrittenOK"); s0 += x; if (n0 == 1 || x > m0) m0 = x; x = val("pointsWrittenFail"); s1 += x; if (n0 == 1 || x > m1) m1 = x; x = val("pointsWrittenDropped"); s2 += x; if (n0 == 1 || x > m2) m2 = x; x = val("writeReq"); s3 += x; if (n0 == 1 || x > m3) m3 = x; x = val("writeReqBytes"); s4 += x; if (n0 == 1 || x > m4) m4 = x; x = val("writeReqActive"); s5 += x; if (n0 == 1 || x > m5) m5 = x }
index($0, "\"write\":") == 1 { n1++; x = val("writeError"); s6 += x; if (n1 == 1 || x > m6) m6 = x; x = val("writeTimeout"); s7 += x; if (n1 == 1 || x > m7) m7 = x }
END {
    r["points_written_count"] = s0 + 0
    print "metric points_written_count " fmt(r["points_written_count"])
    r["points_failed_count"] = s1 + 0
    print "metric points_failed_count " fmt(r["points_failed_count"])
    r["points_dropped_count"] = s2 + 0
    print "metric points_dropped_count " fmt(r["points_dropped_count"])
    r["write_requests_count"] = s3 + 0
    print "metric write_requests_count " fmt(r["write_requests_count"])
    r["write_bytes_count"] = s4 + 0
    print "metric write_bytes_count " fmt(r["write_bytes_count"])
    r["write_requests_active"] = s5 + 0
    print "metric write_requests_active " fmt(r["write_requests_active"])
    r["write_errors_count"] = s6 + 0
    print "metric write_errors_count " fmt(r["write_errors_count"])
    r["write_timeouts_count"] = s7 + 0
    print "metric write_timeouts_count " fmt(r["write_timeouts_count"])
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
_ok2|sum|storage_writer_ok_points_sum
_ok3|sum|influxdb3_write_lines_total
points_written_count|add|_ok2|_ok3
_err2|sum|storage_writer_err_points_sum
_err3|sum|influxdb3_write_lines_rejected_total
points_failed_count|add|_err2|_err3
points_dropped_count|sum?|storage_writer_dropped_points_sum
_rq2|sum|http_write_request_count
_rq3|sum|http_requests_total|path~write
write_requests_count|add|_rq2|_rq3
_rf2|sum|http_write_request_count|status!~^2
_rf3|sum|http_requests_total|path~write,status!=ok
write_requests_failed_count|add|_rf2|_rf3
_b2|sum|http_write_request_bytes
_b3|sum|influxdb3_write_bytes_total
write_bytes_count|add|_b2|_b3
write_timeouts_count|sum?|storage_writer_timeouts
T
exit 0
