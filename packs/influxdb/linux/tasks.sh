#!/usr/bin/env bash
#
# tasks.sh - an InfluxDB's tasks, continuous queries and subscriptions, and those that fail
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
# Reports, for InfluxDB 2, the task runs and those that failed, those running,
# how busy its workers are and how full its queue; for InfluxDB 1, the
# continuous queries run and those that failed, and the subscriptions, the
# points sent to them and the sends that failed. A task or a continuous query
# that fails writes nothing, and says so nowhere but here and its own log: the
# downsampled data a dashboard reads simply stops. InfluxDB 3 reads up only.
# It only reads: every request is a GET, and it changes nothing.
#
# Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
# /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
# is set.
# What the scripts share is in _influxdb.sh, beside this one.
#
# Metrics:
#   up                               1 when InfluxDB answered, else 0 (and
#                                    nothing more is read)
#   continuous_queries_ok_count      InfluxDB 1: continuous queries run (a
#                                    running total)
#   continuous_queries_failed_count  InfluxDB 1: continuous queries that
#                                    failed (a running total)
#   subscriptions                    InfluxDB 1: subscriptions: where it sends
#                                    a copy of what is written
#   subscription_points_count        InfluxDB 1: points sent to them (a
#                                    running total)
#   subscription_failures_count      InfluxDB 1: sends to them that failed (a
#                                    running total)
#   task_runs_count                  InfluxDB 2: task runs finished (a running
#                                    total)
#   task_runs_failed_count           InfluxDB 2: of them, those that failed (a
#                                    running total)
#   task_runs_active                 InfluxDB 2: task runs running now
#   task_workers_busy_pct            InfluxDB 2: its task workers busy
#   task_queue_used_pct              InfluxDB 2: its queue of task runs, full
#   task_schedule_failures_count     InfluxDB 2: tasks it failed to schedule
#                                    (a running total)
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric task_runs_count 3
#   metric task_runs_failed_count 3
#   metric task_runs_active 0
#   metric task_workers_busy_pct 0
#   metric task_queue_used_pct 0
#   metric task_schedule_failures_count 0
#
# Reading the results (starting points: tune them to your own):
#   Healthy  task_runs_failed_count and continuous_queries_failed_count flat;
#            subscription_failures_count flat.
#   Watch    task_workers_busy_pct or task_queue_used_pct high for long: more
#            tasks than workers; subscription_points_count flat while points
#            are written: a subscription that delivers nothing.
#   Act      task_runs_failed_count or continuous_queries_failed_count moving:
#            downsampled data is no longer written (a bucket or database
#            renamed or deleted, a query that no longer compiles);
#            subscription_failures_count moving: a Kapacitor or other
#            subscriber that does not answer.
#
# Requires: bash, curl, awk
# Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
#   the reading); 1 when it answers wrong (a login refused, not HTTP), said on
#   stderr, or curl or awk is missing

set -u

job=tasks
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
index($0, "\"cq\":") == 1 { n0++; x = val("queryOk"); s0 += x; if (n0 == 1 || x > m0) m0 = x; x = val("queryFail"); s1 += x; if (n0 == 1 || x > m1) m1 = x }
index($0, "\"subscriber") == 1 { n1++ }
index($0, "\"subscriber\":") == 1 { n2++; x = val("pointsWritten"); s2 += x; if (n2 == 1 || x > m2) m2 = x; x = val("writeFailures"); s3 += x; if (n2 == 1 || x > m3) m3 = x }
END {
    r["continuous_queries_ok_count"] = s0 + 0
    print "metric continuous_queries_ok_count " fmt(r["continuous_queries_ok_count"])
    r["continuous_queries_failed_count"] = s1 + 0
    print "metric continuous_queries_failed_count " fmt(r["continuous_queries_failed_count"])
    r["_sn"] = n1 + 0
    r["_one"] = n2 + 0
    r["subscriptions"] = r["_sn"] - r["_one"] + 0
    print "metric subscriptions " fmt(r["subscriptions"])
    r["subscription_points_count"] = s2 + 0
    print "metric subscription_points_count " fmt(r["subscription_points_count"])
    r["subscription_failures_count"] = s3 + 0
    print "metric subscription_failures_count " fmt(r["subscription_failures_count"])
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
task_runs_count|sum?|task_executor_total_runs_complete
task_runs_failed_count|sum?|task_executor_total_runs_complete|status=failed
task_runs_active|sum?|task_executor_total_runs_active
task_workers_busy_pct|max?|task_executor_workers_busy
task_queue_used_pct|max?|task_executor_promise_queue_usage
task_schedule_failures_count|sum?|task_scheduler_total_schedule_fails
T
exit 0
