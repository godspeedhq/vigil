#!/usr/bin/env bash
#
# status.sh - is this InfluxDB up, healthy and ready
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
# Reports whether the server answers, its version and line (1.x, 2.x, 3-core,
# 3-enterprise), whether it says it is healthy, and how many of its checks
# fail; whether InfluxDB 2 is ready (it says it is healthy while it is still
# starting, and refuses every write until it is ready); and since it started.
# It only reads: every request is a GET, and it changes nothing.
#
# Reads INFLUXDB_URL (default http://localhost:8086): /health, then InfluxDB
# 1's /debug/vars, InfluxDB 2's /ready, or InfluxDB 3's /ping and /metrics,
# with INFLUXDB_TOKEN when it is set.
# What the scripts share is in _influxdb.sh, beside this one.
#
# Metrics:
#   up                    1 when the server answered, else 0
#   info                  always 1, tagged version= and line=<1.x, 2.x, 3-core
#                         or 3-enterprise>
#   health                1 when it says it is healthy (InfluxDB 1 and 2:
#                         "pass"; 3: "OK")
#   health_checks_failed  InfluxDB 2: its checks that fail (bolt, sqlite,
#                         query, shards, task-scheduler ...)
#   ready                 InfluxDB 2: 1 when it is ready; 0 while it starts
#                         (it refuses writes and queries then)
#   uptime_seconds        since it started
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric info 1 version=2.10.1 line=2.x
#   metric health 1
#   metric health_checks_failed 0
#   metric ready 1
#   metric uptime_seconds 38
#
# Reading the results (starting points: tune them to your own):
#   Healthy  up 1; health 1; ready 1 on InfluxDB 2; uptime_seconds growing.
#   Watch    uptime_seconds small more than once a day: it restarts (out of
#            memory, often: the base pack's processes job shows it).
#   Act      up 0; health 0, or health_checks_failed above 0 (InfluxDB 2 names
#            the check in its /health); ready 0 for more than a few minutes: a
#            large server reads its shards at start, and refuses writes until
#            it has.
#
# Requires: bash, curl, awk
# Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
#   the reading); 1 when it answers wrong (a login refused, not HTTP), said on
#   stderr, or curl or awk is missing

set -u

job=status
# shellcheck source=/dev/null
. "$(dirname "$0")/_influxdb.sh"
needs curl awk

# Its health page answers with no token on InfluxDB 1 and 2 (JSON, with
# its version), and InfluxDB 3 says "OK" there; its version is then at
# /ping. InfluxDB 2 says at /ready whether it is ready: its health says
# "pass" while it is still starting, and refuses everything else.
first() { grep -o "\"$2\": *\"[^\"]*\"" "$1" | head -n 1 | sed 's/.*: *"\(.*\)"/\1/'; }
num() { grep -o "\"$2\": *[0-9.]*" "$1" | head -n 1 | sed 's/.*: *//'; }
get '/health' health
case $? in
    0) echo "metric up 1" ;;
    2 | 5) echo "metric up 0"; exit 0 ;;
    3) echo "metric up 0"; echo "$job: $url/health: no such page (HTTP 404): is INFLUXDB_URL InfluxDB's address?" >&2; exit 0 ;;
    *) echo "metric up 0"; exit 1 ;;
esac
h=$work/health
if grep -q '"version"' "$h"; then
    v=$(first "$h" version)
    v=${v#v}
    line=${v%%.*}.x
    st=$(first "$h" status)
    fails=$(grep -o '"status": *"fail"' "$h" | wc -l | tr -d ' ')
    [ "$st" = pass ] && health=1 || { health=0; fails=$((fails - 1)); }
    echo "metric info 1 version=$(tag "$v") line=$(tag "$line")"
    echo "metric health $health"
    if [ "$line" = 1.x ]; then
        get '/debug/vars' vars 2> /dev/null && grep '^"system": ' "$work/vars" > "$work/system"
        [ -s "$work/system" ] && echo "metric uptime_seconds $(num "$work/system" uptime)"
    else
        echo "metric health_checks_failed $fails"
        get '/ready' ready
        case $? in
            0) echo "metric ready 1"
               u=$(num "$work/ready" value)
               [ -n "$u" ] && echo "metric uptime_seconds ${u%%.*}" ;;
            5) echo "metric ready 0" ;;
        esac
    fi
else
    get '/ping' ping
    product=$(first "$work/ping" product_name)
    case $product in
        *Enterprise*) line=3-enterprise ;;
        *) line=3-core ;;
    esac
    echo "metric info 1 version=$(tag "$(first "$work/ping" version)") line=$line"
    grep -q '^OK' "$h" && echo "metric health 1" || echo "metric health 0"
    if get '/metrics' metrics; then
        s=$(awk '/^process_start_time_seconds[{ ]/ { print $NF; exit }' "$work/metrics")
        [ -n "$s" ] && echo "metric uptime_seconds $((now - ${s%%.*}))"
    fi
fi
exit 0
