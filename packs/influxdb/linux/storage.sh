#!/usr/bin/env bash
#
# storage.sh - an InfluxDB's series, shards, disk, write-ahead log and cache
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
# Reports the databases (InfluxDB 1) or buckets (2), the series, and for
# InfluxDB 1 the database with the most, which its series limit counts; the
# shards and the bytes they take on disk, the write-ahead log and the cache;
# writes to the cache and the log that failed, and compactions that failed or
# wait; for InfluxDB 3, the Parquet files it keeps in memory and its object
# store's errors. Series that grow without end are InfluxDB 1's and 2's most
# common trouble: memory grows with them, and so does every restart. It only
# reads: every request is a GET, and it changes nothing.
#
# Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
# /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
# is set.
# What the scripts share is in _influxdb.sh, beside this one.
#
# Metrics:
#   up                         1 when InfluxDB answered, else 0 (and nothing
#                              more is read)
#   databases                  InfluxDB 1: databases (with _internal)
#   series                     series, over every database or bucket (InfluxDB
#                              1 and 2)
#   series_max_database        InfluxDB 1: the series of the database with the
#                              most: what max-series-per-database limits
#   measurements               InfluxDB 1: measurements
#   shards                     shards (InfluxDB 1 and 2)
#   disk_bytes                 bytes its shards take on disk, their
#                              write-ahead logs included (InfluxDB 1 and 2)
#   wal_bytes                  bytes its write-ahead logs take on disk
#                              (InfluxDB 1 and 2)
#   cache_bytes                bytes of points in memory, not yet written to
#                              its shards (InfluxDB 1 and 2)
#   cache_writes_failed_count  writes to its cache that failed or were dropped
#                              (InfluxDB 1 and 2; a running total)
#   wal_writes_failed_count    writes to its write-ahead log that failed
#                              (InfluxDB 1 and 2; a running total)
#   compactions_failed_count   compactions that failed (InfluxDB 1 and 2; a
#                              running total)
#   buckets                    InfluxDB 2: buckets (with _monitoring and
#                              _tasks)
#   compactions_queued         InfluxDB 2: compactions waiting
#   parquet_cache_bytes        InfluxDB 3: bytes of Parquet files it keeps in
#                              memory
#   object_store_errors_count  InfluxDB 3: requests to its object store that
#                              failed (a running total)
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric databases 3
#   metric series 46
#   metric series_max_database 26
#   metric measurements 14
#   metric shards 3
#   metric disk_bytes 11686
#   metric wal_bytes 11686
#   metric cache_bytes 52831
#   metric cache_writes_failed_count 0
#   metric wal_writes_failed_count 0
#   metric compactions_failed_count 0
#
# Reading the results (starting points: tune them to your own):
#   Healthy  series steady, or growing with your fleet; the failed counts
#            flat; wal_bytes and cache_bytes rising and falling as the cache
#            is written out.
#   Watch    series growing without end: a tag with values that never repeat
#            (a request ID, a timestamp, a container ID); series_max_database
#            near max-series-per-database (InfluxDB 1: writes past it are
#            dropped); compactions_queued staying up.
#   Act      compactions_failed_count, wal_writes_failed_count or
#            cache_writes_failed_count moving: a disk full or failing;
#            cache_bytes near cache-max-memory-size (InfluxDB 1 and 2 refuse
#            writes past it); object_store_errors_count moving (InfluxDB 3).
#
# Requires: bash, curl, awk
# Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
#   the reading); 1 when it answers wrong (a login refused, not HTTP), said on
#   stderr, or curl or awk is missing

set -u

job=storage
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
index($0, "\"database:") == 1 { n0++; x = val("numSeries"); s0 += x; if (n0 == 1 || x > m0) m0 = x; x = val("numMeasurements"); s1 += x; if (n0 == 1 || x > m1) m1 = x }
index($0, "\"shard:") == 1 { n1++; x = val("diskBytes"); s2 += x; if (n1 == 1 || x > m2) m2 = x }
index($0, "\"tsm1_wal:") == 1 { n2++; x = val("currentSegmentDiskBytes"); s3 += x; if (n2 == 1 || x > m3) m3 = x; x = val("oldSegmentsDiskBytes"); s4 += x; if (n2 == 1 || x > m4) m4 = x; x = val("writeErr"); s8 += x; if (n2 == 1 || x > m8) m8 = x }
index($0, "\"tsm1_cache:") == 1 { n3++; x = val("memBytes"); s5 += x; if (n3 == 1 || x > m5) m5 = x; x = val("writeErr"); s6 += x; if (n3 == 1 || x > m6) m6 = x; x = val("writeDropped"); s7 += x; if (n3 == 1 || x > m7) m7 = x }
index($0, "\"tsm1_engine:") == 1 { n4++; x = val("cacheCompactionErr"); s9 += x; if (n4 == 1 || x > m9) m9 = x; x = val("tsmLevel1CompactionErr"); s10 += x; if (n4 == 1 || x > m10) m10 = x; x = val("tsmLevel2CompactionErr"); s11 += x; if (n4 == 1 || x > m11) m11 = x; x = val("tsmLevel3CompactionErr"); s12 += x; if (n4 == 1 || x > m12) m12 = x; x = val("tsmFullCompactionErr"); s13 += x; if (n4 == 1 || x > m13) m13 = x; x = val("tsmOptimizeCompactionErr"); s14 += x; if (n4 == 1 || x > m14) m14 = x }
END {
    r["databases"] = n0 + 0
    print "metric databases " fmt(r["databases"])
    r["series"] = s0 + 0
    print "metric series " fmt(r["series"])
    r["series_max_database"] = m0 + 0
    print "metric series_max_database " fmt(r["series_max_database"])
    r["measurements"] = s1 + 0
    print "metric measurements " fmt(r["measurements"])
    r["shards"] = n1 + 0
    print "metric shards " fmt(r["shards"])
    r["disk_bytes"] = s2 + 0
    print "metric disk_bytes " fmt(r["disk_bytes"])
    r["_w1"] = s3 + 0
    r["_w2"] = s4 + 0
    r["wal_bytes"] = r["_w1"] + r["_w2"] + 0
    print "metric wal_bytes " fmt(r["wal_bytes"])
    r["cache_bytes"] = s5 + 0
    print "metric cache_bytes " fmt(r["cache_bytes"])
    r["_ce1"] = s6 + 0
    r["_ce2"] = s7 + 0
    r["cache_writes_failed_count"] = r["_ce1"] + r["_ce2"] + 0
    print "metric cache_writes_failed_count " fmt(r["cache_writes_failed_count"])
    r["wal_writes_failed_count"] = s8 + 0
    print "metric wal_writes_failed_count " fmt(r["wal_writes_failed_count"])
    r["_k1"] = s9 + 0
    r["_k2"] = s10 + 0
    r["_k3"] = s11 + 0
    r["_k4"] = s12 + 0
    r["_k5"] = s13 + 0
    r["_k6"] = s14 + 0
    r["_k12"] = r["_k1"] + r["_k2"] + 0
    r["_k34"] = r["_k3"] + r["_k4"] + 0
    r["_k56"] = r["_k5"] + r["_k6"] + 0
    r["_k1234"] = r["_k12"] + r["_k34"] + 0
    r["compactions_failed_count"] = r["_k1234"] + r["_k56"] + 0
    print "metric compactions_failed_count " fmt(r["compactions_failed_count"])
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
buckets|sum?|influxdb_buckets_total
series|sum?|storage_shard_series
shards|count?|storage_shard_disk_size
disk_bytes|sum?|storage_shard_disk_size
wal_bytes|sum?|storage_wal_size
cache_bytes|sum?|storage_cache_inuse_bytes
_ce1|sum?|storage_cache_writes_err
_ce2|sum?|storage_cache_writes_dropped
cache_writes_failed_count|add|_ce1|_ce2
wal_writes_failed_count|sum?|storage_wal_writes_err
compactions_failed_count|sum?|storage_compactions_failed
compactions_queued|sum?|storage_compactions_queued
parquet_cache_bytes|sum?|influxdb3_parquet_cache_size_bytes
object_store_errors_count|sum?|object_store_op_duration_seconds_count|result=error
T
exit 0
