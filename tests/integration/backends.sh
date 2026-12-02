#!/usr/bin/env bash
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
# Integration test: the Datadog and OTLP backends (SPECIFICATION.md 15.3) on
# Linux and macOS, against mock-backend.py on this host. A run's metrics
# reach both with their credentials in headers, a failing backend keeps its
# events and backs off until it recovers, a rejected batch is dropped and
# counted, the spool size cap drops the oldest queued files and counts them
# (and still does with 5,000 files queued, more than one command line
# holds, backlog 82), and no credential ever reaches a log, state, spool or
# metrics file.
#
# Needs python3 (or python).
#
# Exit code: 0 all passed, 1 any failed.

set -u
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8); precheck refuses it, so it is left out of precheck.
export VIGIL_TEST_SENDER_BATCH=0

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-backends.$$
pass=0
fail=0
mock_pid=''

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  PASS  %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"
    fi
}

vigil() {
    if [ "${1-}" = precheck ]; then (unset VIGIL_TEST_SENDER_BATCH; "$BASH" "$vigil_cmd" --root "$root" "$@"); return; fi
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

# One supervisor tick, then wait (up to $1 seconds, default 60) for the
# sender it may have started.
tick() {
    local i=0 max=$((${1:-60} * 2))
    vigil supervise --once > /dev/null 2>&1
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_sender\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge "$max" ] && break
        sleep 0.5
    done
}

# Whether the mock's request log has a line containing every argument.
received() {
    local line a ok
    while IFS= read -r line; do
        ok=yes
        for a in "$@"; do
            case $line in *"$a"*) ;; *) ok=no; break ;; esac
        done
        [ "$ok" = yes ] && { echo yes; return 0; }
    done < "$root/mock/requests.log"
    echo no
}

queued() {
    ls "$root/spool/backends/$1" 2>/dev/null | grep -c '\.events$'
}

cleanup() {
    [ -n "$mock_pid" ] && kill "$mock_pid" 2>/dev/null
    rm -rf "$root"
}
trap cleanup EXIT

printf 'bash %s\n' "$BASH_VERSION"
# The first Python that runs: on Windows, python3 may be only a placeholder.
python=''
for p in python3 python; do
    if "$p" -c 'import http.server' > /dev/null 2>&1; then
        python=$p
        break
    fi
done
[ -n "$python" ] || { echo "needs python3"; exit 1; }
mkdir -p "$root/config" "$root/scripts" "$root/mock"
root=$(cd "$root" && pwd)

# Git Bash: the mock is a Windows program, needing a Windows path.
case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) mockdir=$(cygpath -m "$root/mock") ;;
    *) mockdir=$root/mock ;;
esac
"$python" "$here/mock-backend.py" "$mockdir" 2> "$root/mock/stderr" &
mock_pid=$!
i=0
# A cold Python can take a while to start on a busy CI machine.
while [ ! -s "$root/mock/port" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
port=$(cat "$root/mock/port" 2>/dev/null)
check "mock started" yes "$([ -n "$port" ] && echo yes || echo no)"
if [ -z "$port" ]; then
    printf 'the mock did not start:\n'
    cat "$root/mock/stderr"
    exit 1
fi
: > "$root/mock/requests.log"

dd_key="dd-it-key-$$"
otel_token="otel-it-token-$$"
hec_token="hec-it-token-$$"
export VIGIL_IT_DD_KEY=$dd_key VIGIL_IT_HEC_TOKEN=$hec_token

cat > "$root/scripts/emit.sh" <<'EOF'
echo "metric answer 42"
EOF

cat > "$root/config/vigil.config" <<EOF
[vigil]
instance = bk

[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[backend.datadog]
endpoint = http://127.0.0.1:$port
api_key  = env:VIGIL_IT_DD_KEY
timeout  = 5s

[backend.otel]
endpoint = http://127.0.0.1:$port/v1/metrics
api_key  = secret:OTEL_TOKEN
timeout  = 5s

[backend.splunk]
endpoint = http://127.0.0.1:$port
token    = env:VIGIL_IT_HEC_TOKEN
timeout  = 5s

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.emit]
file      = scripts/emit.sh
run_every = 3650d

[job.disk]
metric_name = os.disk
file        = scripts/check_disk.sh
exit_codes  = nagios
run_every   = 3650d
EOF
printf '%s' "$otel_token" | vigil secret set OTEL_TOKEN --stdin > /dev/null
# A Nagios plugin's output, performance data after the |.
cat > "$root/scripts/check_disk.sh" <<'EOF'
echo "DISK WARNING - / 85% | /=11700MB;15600;17550;0;19500"
exit 1
EOF

# Delivered to both, the credential in its header.
vigil run emit > /dev/null
tick
check "datadog: series API" yes "$(received '"path": "/api/v2/series"' "\"DD-API-KEY\": \"$dd_key\"" '\"metric\":\"emit.answer\",\"type\":3' '\"value\":42')"
check "datadog: host as a resource" yes "$(received '"path": "/api/v2/series"' '\"type\":\"host\"' '\"instance:bk\"' '\"job:emit\"')"
check "otel: OTLP receiver" yes "$(received '"path": "/v1/metrics"' "\"Authorization\": \"Bearer $otel_token\"" '\"name\":\"emit.answer\",\"gauge\"' '\"asDouble\":42')"
check "otel: counts as cumulative sums" yes "$(received '"path": "/v1/metrics"' '\"name\":\"emit.runs\",\"sum\":{\"aggregationTemporality\":2')"
check "otel: running totals kept" yes "$(grep -q "^emit\.runs .*"$'\t'"1"$'\t' "$root/state/backends/otel.totals" 2> /dev/null && echo yes || echo no)"
check "splunk: HEC" yes "$(received '"path": "/services/collector/event"' "\"Authorization\": \"Splunk $hec_token\"" '\"event\":\"metric\"' '\"metric_name\":\"emit.answer\",\"_value\":42,\"metric_type\":\"gauge\"')"
check "datadog queue drained" 0 "$(queued datadog)"
check "otel queue drained" 0 "$(queued otel)"
check "splunk queue drained" 0 "$(queued splunk)"
check "sender succeeded" succeeded "$(sed -n 's/^status *= *//p' "$root/state/jobs/vigil_sender.state")"

# Nagios performance data (14.4): parsed, normalised to base units (11700MB
# is 12268339200 bytes), and delivered like any metric.
vigil run disk > /dev/null
tick
check "nagios: perfdata delivered to datadog, in bytes" yes "$(received '"path": "/api/v2/series"' '\"metric\":\"os.disk.perf\"' '\"value\":12268339200' '\"label:/\"')"
check "nagios: and to otel" yes "$(received '"path": "/v1/metrics"' '\"name\":\"os.disk.perf\",\"gauge\"' '12268339200')"
check "nagios: and its outcome, a warning" yes "$(received '"path": "/v1/metrics"' '\"name\":\"os.disk.warnings\"')"

# A failing backend keeps its events and backs off.
echo 503 > "$root/mock/status"
vigil run emit > /dev/null
tick
check "failing: datadog events kept" yes "$([ "$(queued datadog)" -gt 0 ] && echo yes || echo no)"
check "failing: otel events kept" yes "$([ "$(queued otel)" -gt 0 ] && echo yes || echo no)"
check "failing: backoff recorded" yes "$([ -f "$root/state/backends/datadog.state" ] && [ -f "$root/state/backends/otel.state" ] && echo yes || echo no)"
check "failing: reason logged" yes "$(grep -r "datadog (HTTP 503 from 127.0.0.1:$port)" "$root/logs/jobs/vigil_sender" > /dev/null && echo yes || echo no)"
check "failing: first failure counted" 1 "$(sed -n 's/^failures = //p' "$root/state/backends/datadog.state")"
# Recovered: the kept events go after the backoff, and the failures are counted.
rm -f "$root/mock/status"
sleep 6
tick
check "recovered: datadog queue drained" 0 "$(queued datadog)"
check "recovered: otel queue drained" 0 "$(queued otel)"
check "recovered: backoff cleared" no "$([ -f "$root/state/backends/datadog.state" ] && echo yes || echo no)"
tick
check "recovered: failures counted" yes "$(grep '^vigil_backend_failures_total{backend="datadog"' "$root/metrics/vigil.prom" > /dev/null && echo yes || echo no)"

# Rejected as malformed: dropped and counted, never retried.
echo 400 > "$root/mock/status"
vigil run emit > /dev/null
tick
check "rejected: datadog queue drained" 0 "$(queued datadog)"
rm -f "$root/mock/status"
tick
tick
check "rejected: drop counted" yes "$(grep '^vigil_spool_dropped_total{backend="datadog".*reason="rejected"' "$root/metrics/vigil.prom" > /dev/null && echo yes || echo no)"

# A large batch, as after an outage: 1000 metric lines, the most one run
# gives (14.3), about 120 KB of events, to three HTTP backends and the file.
# Building and escaping a body that size once took longer than the 5
# minutes a sender may run (4.5), so the queue never drained.
cat > "$root/scripts/many.sh" <<'EOF'
i=0
while [ "$i" -lt 1000 ]; do echo "metric series_$i $i shard=s$((i % 7))"; i=$((i + 1)); done
EOF
printf '\n[job.many]\nfile      = scripts/many.sh\nrun_every = 3650d\n' >> "$root/config/vigil.config"
vigil run many > /dev/null
t0=$(date '+%s')
tick 240
printf '        large batch: %ss\n' "$(($(date '+%s') - t0))"
check "large batch: delivered in one sender run" 0 "$(($(queued datadog) + $(queued otel) + $(queued splunk)))"
check "large batch: the sender run succeeded" succeeded "$(sed -n 's/^status *= *//p' "$root/state/jobs/vigil_sender.state")"
check "large batch: the last series sent" yes "$(received '"path": "/v1/metrics"' '\"name\":\"many.series_999\",\"gauge\"' '\"asDouble\":999')"

# A hung sender is ended at its limit (4.5), recorded timed_out, and what it
# was sending goes with a later sender: at least once, never lost. The mock
# answers after 60 s, and each request may wait 30 s for it; the test's limit
# is 3 s (22.4.7), not 5 minutes. The sender runs in its own process group,
# so the TERM ends the curl it is waiting on too: the run is over within a
# tick or two, not when that curl gives up (11.6).
echo 60 > "$root/mock/delay"
sed -i.bak 's/^timeout  = 5s$/timeout  = 30s/' "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
vigil run emit > /dev/null
sender_state() { sed -n 's/^status *= *//p' "$root/state/jobs/vigil_sender.state" 2>/dev/null; }
sender_run() { sed -n 's/^run_id *= *//p' "$root/state/jobs/vigil_sender.state" 2>/dev/null; }
before=$(sender_run)
hung_t0=$(date '+%s')
VIGIL_TEST_SENDER_LIMIT=3 vigil supervise --once > /dev/null 2>&1
# A new sender run, then until it is concluded.
i=0
while [ "$(sender_run)" = "$before" ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
i=0
while [ "$(sender_state)" = running ] && [ "$i" -lt 30 ]; do
    sleep 2
    vigil supervise --once > /dev/null 2>&1
    i=$((i + 1))
done
check "hung sender: recorded timed_out" timed_out "$(sender_state)"
check "hung sender: over before its curl gave up" yes "$([ $(($(date '+%s') - hung_t0)) -lt 20 ] && echo yes || echo no)"
sed -i.bak 's/^timeout  = 30s$/timeout  = 5s/' "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
check "hung sender: ended for its limit" yes "$(cat "$root"/logs/supervisor/2*.log | grep -q 'job vigil_sender: run .* passed max_runtime' && echo yes || echo no)"
rm -f "$root/mock/delay"
tick
check "hung sender: a later sender delivers" 0 "$(($(queued datadog) + $(queued otel) + $(queued splunk)))"
check "hung sender: and succeeds" succeeded "$(sender_state)"

# The spool size cap (4.5): the HTTP backends down, three runs' events of
# about 400 KB each queued for them, max_mb = 1. The oldest files go until
# the queues fit, each counted as spool_full for its backend; the file
# backend, still up, takes the count.
echo 503 > "$root/mock/status"
printf '\n[spool]\nmax_mb = 1\n\n[job.fill]\nfile      = scripts/emit.sh\nrun_every = 3650d\nbackends  = datadog, otel, splunk\n' >> "$root/config/vigil.config"
e=$(date '+%s')
for r in 1 2 3; do
    awk -v e="$e" 'BEGIN { p = sprintf("%900s", ""); gsub(/ /, "x", p); for (i = 0; i < 400; i++) printf "%s fill.x_%d %d gauge host=it pad=%s\n", e, i % 10, i, p }' > "$root/spool/incoming/$((e + r))-fill-r$r.events.tmp"
    mv "$root/spool/incoming/$((e + r))-fill-r$r.events.tmp" "$root/spool/incoming/$((e + r))-fill-r$r.events"
done
tick
queued_bytes=$(cat "$root"/spool/backends/*/*.events 2>/dev/null | wc -c | tr -d ' ')
check "spool full: the queues fit in max_mb" yes "$([ "$queued_bytes" -le 1048576 ] && echo yes || echo no)"
check "spool full: the oldest dropped" 0 "$(ls "$root"/spool/backends/*/ | grep -c 'fill-r1\.events$')"
check "spool full: the newest kept" yes "$(ls "$root"/spool/backends/*/ | grep -q 'fill-r3\.events$' && echo yes || echo no)"
# Oldest first over every backend's queue, not one backend after another:
# only the newest run's files fit, so no backend keeps the middle one.
check "spool full: oldest first across the backends, none of the middle run kept" 0 "$(ls "$root"/spool/backends/*/ | grep -c 'fill-r2\.events$')"
tick
check "spool full: the drop counted, by backend" yes "$(grep -q '^vigil_spool_dropped_total{backend="datadog".*reason="spool_full"} [1-9]' "$root/metrics/vigil.prom" && echo yes || echo no)"

# The cap at any number of files (backlog 82). The queues were measured with
# one command over every file's name, which the system refuses once the
# names no longer fit a command line: the total read as nothing, and nothing
# was dropped. Here 5,000 files with names of about 250 characters, 1.3 MB
# together, are queued for one backend. They are the newest, so what was
# queued before them goes first, then the oldest of them, until the queues
# fit again. The stack limit is lowered for this tick where it can be: on
# Linux the room for a command line is a quarter of it; on macOS it is
# always 1 MB, which these names exceed as they are.
pad=$(awk 'BEGIN { p = sprintf("%220s", ""); gsub(/ /, "y", p); print p }')
e=$(date '+%s')
i=0
while [ "$i" -lt 5000 ]; do
    printf '%s fill.many %d gauge host=it pad=%s\n' "$e" "$i" "$pad" > "$root/spool/backends/datadog/$((e + 10 + i))-fillmany-$pad.events"
    i=$((i + 1))
done
(ulimit -s 1024 2> /dev/null; tick 180)
queued_bytes=$(find "$root/spool/backends" -name '*.events' -type f -exec cat {} + | wc -c | tr -d ' ')
check "spool full, 5,000 files: the queues still fit in max_mb" yes "$([ "$queued_bytes" -le 1048576 ] && echo yes || echo no)"
check "spool full, 5,000 files: the newest kept" 1 "$(ls "$root/spool/backends/datadog" | grep -c "^$((e + 10 + 4999))-fillmany-")"
check "spool full, 5,000 files: the oldest of them dropped" 0 "$(ls "$root/spool/backends/datadog" | grep -c "^$((e + 10))-fillmany-")"
find "$root/spool/backends/datadog" -name '*-fillmany-*' -type f -exec rm -f {} +

# The age limit (4.5): the HTTP backends still down, max_age = 1h. A run's
# file two hours old is dropped from every queue and counted as too_old;
# one half an hour old waits. With max_age = 0s, nothing is too old.
awk '{ print } /^max_mb = 1$/ { print "max_age = 1h" }' "$root/config/vigil.config" > "$root/config/vigil.config.new" && mv "$root/config/vigil.config.new" "$root/config/vigil.config"
e=$(date '+%s')
for a in 7200:old 1800:recent; do
    f="$root/spool/incoming/$((e - ${a%%:*}))-fill-${a#*:}.events"
    echo "$((e - ${a%%:*})) fill.age 1 gauge host=it" > "$f.tmp" && mv "$f.tmp" "$f"
done
tick
check "age limit: the file older than max_age dropped" 0 "$(ls "$root"/spool/backends/*/ | grep -c 'fill-old\.events$')"
check "age limit: the younger one kept, in each queue" 3 "$(ls "$root"/spool/backends/*/ | grep -c 'fill-recent\.events$')"
tick
check "age limit: the drop counted as too_old, by backend" yes "$(grep -q '^vigil_spool_dropped_total{backend="otel".*reason="too_old"} [1-9]' "$root/metrics/vigil.prom" && echo yes || echo no)"
sed -i.bak 's/^max_age = 1h$/max_age = 0s/' "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
f="$root/spool/incoming/$((e - 7200))-fill-kept.events"
echo "$((e - 7200)) fill.age 1 gauge host=it" > "$f.tmp" && mv "$f.tmp" "$f"
tick
check "age limit: max_age = 0s keeps any age" 3 "$(ls "$root"/spool/backends/*/ | grep -c 'fill-kept\.events$')"
check "age limit: max_age = 0s is valid" 0 "$(vigil precheck 2>&1 | grep -c "max_age")"
rm -f "$root/mock/status"

# Backends down or hung never hold jobs back (4.5, VIGIL-009): a real
# supervisor ticking every second, its sender stuck on backends that answer
# only after 60 seconds, still starts a 1-second job on time.
echo 60 > "$root/mock/delay"
printf '\n[job.beat]\nfile      = scripts/emit.sh\nrun_every = 1s\n' >> "$root/config/vigil.config"
"$BASH" "$vigil_cmd" --root "$root" supervise > /dev/null 2>&1 &
beat_sup=$!
sleep 12
kill -TERM "$beat_sup"
wait "$beat_sup"
beat_runs=$(cat "$root"/logs/jobs/beat/*.log 2>/dev/null | grep -c ' run start')
printf '        outage: %s runs in 12 s\n' "$beat_runs"
check "outage: jobs still run" yes "$([ "$beat_runs" -ge 5 ] && echo yes || echo no)"
check "outage: on time, no slot missed" "" "$(cat "$root"/logs/supervisor/2*.log | grep 'job beat: slot .* missed')"
check "outage: the sender was held up meanwhile" yes "$([ "$(queued datadog)" -gt 0 ] && echo yes || echo no)"
rm -f "$root/mock/delay"
# Its last sender waits on the mock for up to its timeout.
i=0
while ls "$root/state/locks" 2>/dev/null | grep -q '^vigil_sender\.' && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done

# The credentials are only ever in headers: never on disk outside the
# secret store, and never in a URL.
check "no credential in logs, state, spool or metrics" "" "$(grep -rlF -e "$dd_key" -e "$otel_token" -e "$hec_token" "$root/logs" "$root/state" "$root/spool" "$root/metrics" 2>/dev/null)"
check "no credential in a URL" "" "$(sed -n 's/.*"path": "\([^"]*\)".*/\1/p' "$root/mock/requests.log" | grep -F -e "$dd_key" -e "$otel_token" -e "$hec_token")"

if [ "$fail" -gt 0 ]; then
    printf '\nmock stderr:\n'
    cat "$root/mock/stderr"
    printf '\nsender log:\n'
    cat "$root/logs/jobs/vigil_sender/"*.log 2>/dev/null | tail -20
fi
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
