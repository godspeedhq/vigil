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
# Integration test: the supervisor and the sender (SPECIFICATION.md 4.1,
# 4.5, 7, 8, 11.3) on Linux and macOS. Runs a real supervisor with a
# one-second tick against real jobs, then checks what it did through the
# file backend's Prometheus file: runs started, jobs running together with
# no ceiling, overlaps skipped, a crashed run and an abandoned launch
# recorded, events for a backend type not implemented yet counted as
# dropped, a second supervisor refused, and the faults of 22.4 tests 1, 2,
# 13, 17 and 24 (a corrupt or missing state file, a reboot, a launch from
# the previous boot), and a queue_one run held across a restart; then what
# the core verification found (V-03, V-04, V-07, V-08), a run stopped at
# its max_runtime when its timeout marker cannot be written, the sender
# waiting for a batch, and no events and no sender when there is no backend;
# then what the second verification found (backlog 82; 22.4 tests 30 to
# 34): a file of its own that the supervisor cannot write (a cursor,
# jobs.log, its events) is that step's alone, and the tick goes on; a run
# whose outcome cannot be written is not concluded, and keeps its token
# and its events; two launchers of one job never start two runs; and the
# spool stays bounded while the configuration waits for its first fetch;
# then what fixing those found (backlog 83; 22.4 tests 39 and 40): nothing
# is started beside an uncertain run whose record cannot be written, and a
# program that reads the supervisor's lock file is not another supervisor;
# then what fixing those found in its turn (backlog 84; 22.4 test 43): a
# file of Vigil's own events is never written over, when two ticks are in
# one second.
#
# Exit code: 0 all passed, 1 any failed.

set -u
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8). Precheck would refuse it, and none runs here.
export VIGIL_TEST_SENDER_BATCH=0

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-sup.$$
pass=0
fail=0

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  PASS  %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"
    fi
}

state_value() {
    sed -n "s/^$2 *= \{0,1\}//p" "$1"
}

vigil() {
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

# One supervisor tick, then wait (up to 60s) for the sender it may have
# started, so the Prometheus file is current.
tick() {
    local i=0
    vigil supervise --once > /dev/null 2>&1
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_sender\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge 120 ] && break
        sleep 0.5
    done
}

# The value of series $1 (a name, or name{labels} prefix) in the file.
prom() {
    grep "^$1[{ ]" "$root/metrics/vigil.prom" 2>/dev/null | head -n 1 | sed 's/.* //'
}

printf 'bash %s\n' "$BASH_VERSION"
mkdir -p "$root/config" "$root/scripts"
root=$(cd "$root" && pwd)

# Both jobs take the same in-flight marker. Nothing caps how many run at
# once (8), and both start on the same slots, so slow (3s) and fast (1s)
# are in flight together whatever it takes each to start.
cat > "$root/scripts/work.sh" <<'EOF'
if ! mkdir "$IT_ROOT/inflight" 2>/dev/null; then echo overlap >> "$IT_ROOT/overlap"; fi
sleep "$1"
rmdir "$IT_ROOT/inflight" 2>/dev/null
echo "metric slept $1"
EOF

cat > "$root/config/vigil.config" <<EOF
[vigil]
instance = sup

[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

# Not implemented yet: its events are counted as dropped.
[backend.newrelic]
api_key = env:NEW_RELIC_KEY

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.fast]
file      = scripts/work.sh
arg       = 1
env      = IT_ROOT=$root
run_every = 2s

[job.slow]
file      = scripts/work.sh
arg       = 3
env       = IT_ROOT=$root
run_every = 2s

[job.off]
file      = scripts/work.sh
run_every = 2s
enabled   = false
EOF

# Run a real supervisor for a while, then stop it.
"$BASH" "$vigil_cmd" --root "$root" supervise > "$root/supervise.out" 2>&1 &
sup=$!
sleep 20
# A loaded machine gives fast fewer chances: wait up to 40s more for a second run.
i=0
while [ "$i" -lt 40 ]; do
    runs=$(prom fast_runs_total)
    [ "${runs:-0}" -ge 2 ] && break
    sleep 1
    i=$((i + 1))
done
check "a second supervisor is refused" 1 "$(vigil supervise --once > /dev/null 2>&1; echo $?)"
kill -TERM "$sup"
wait "$sup"
check "supervisor exits cleanly on TERM" 0 "$?"

# From here on nothing new may start: 3650-day slots (the next one in
# 2029) are never due before the 2-second cursors. An hour would be crossed
# by a run at hh:59. Let the last workers finish; one more tick reconciles them.
# A run still waiting for a slot is kept across a restart (8), and would start.
rm -f "$root/state/pending"
sed -i.bak "s/^run_every = 2s$/run_every = 3650d/" "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
sleep 5
tick
tick

check "jobs run together: no ceiling" yes "$([ -s "$root/overlap" ] && echo yes || echo no)"
check "fast ran and succeeded" succeeded "$(state_value "$root/state/jobs/fast.state" status)"
check "slow ran and succeeded" succeeded "$(state_value "$root/state/jobs/slow.state" status)"
check "sender ran and succeeded" succeeded "$(state_value "$root/state/jobs/vigil_sender.state" status)"
runs=$(prom fast_runs_total)
check "fast ran more than once" yes "$([ "${runs:-0}" -ge 2 ] && echo yes || echo "no (${runs:-0})")"
check "fast succeeded counted" "$runs" "$(prom fast_succeeded_total)"
check "job metric delivered" 1 "$(prom fast_slept)"
check "slow overlaps were skipped" yes "$([ -n "$(prom slow_skipped_total)" ] && echo yes || echo no)"
check "heartbeat delivered" 1 "$(prom vigil_supervisor_up)"
check "unimplemented backend counted as dropped" yes "$(grep '^vigil_spool_dropped_total{backend="newrelic".*reason="not_implemented"' "$root/metrics/vigil.prom" > /dev/null && echo yes || echo no)"
check "disabled job never ran" "" "$(ls "$root/state/jobs" | grep '^off')"
check "disabled job listed" yes "$(sed -n '/^DISABLED/,/^$/p' "$root/logs/supervisor/jobs.log" | grep '  off' > /dev/null && echo yes || echo no)"
check "no locks left" "" "$(ls "$root/state/locks")"
check "cursors kept" "fast.cursor slow.cursor" "$(ls "$root/state/schedule" | tr '\n' ' ' | sed 's/ $//')"
check "file backend queue drained" "" "$(ls "$root/spool/backends/file" 2>/dev/null)"
check "no fan-out left over" "" "$(ls "$root/spool/fanout" 2>/dev/null)"

# A run whose worker vanished without an outcome is recorded as crashed.
boot=$(state_value "$root/state/jobs/fast.state" boot_id)
rid=20260101T000000Z-1-1
printf '[state]\nschema_version = 1\njob = fast\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = 1\n' "$rid" "$boot" > "$root/state/jobs/fast.state"
: > "$root/state/locks/fast.$rid.token"
tick
tick
check "vanished worker recorded as crashed" crashed "$(state_value "$root/state/jobs/fast.state" status)"
check "crash delivered" 1 "$(prom fast_crashes_total)"
check "stale token removed" "" "$(ls "$root/state/locks")"

# A run whose worker went before its final state, while the sender was
# copying its events: they are in fanout/, and still prove it finished.
rid=20260101T000000Z-1-4
printf '[state]\nschema_version = 1\njob = fast\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = 1\n' "$rid" "$boot" > "$root/state/jobs/fast.state"
: > "$root/state/locks/fast.$rid.token"
mkdir -p "$root/spool/fanout"
# As a worker writes them: the duration, the run, then its outcome (4.3).
printf '1 fast.duration_seconds 0 gauge host=it\n1 fast.runs 1 count host=it\n1 fast.succeeded 1 count host=it\n' > "$root/spool/fanout/1-fast-$rid.events"
tick
check "run reconciled from its events in the fan-out" "succeeded|reconciled from the spool file" \
    "$(state_value "$root/state/jobs/fast.state" status)|$(state_value "$root/state/jobs/fast.state" reason)"

# A launch never claimed within the grace is abandoned; the job did not run.
rid=20260101T000000Z-1-2
printf '[launch]\njob           = slow\nrun_id        = %s\nboot_id       = %s\nlaunch_epoch  = 1\n' "$rid" "$boot" > "$root/state/locks/slow.$rid.launch"
tick
tick
check "old unclaimed launch abandoned" "" "$(ls "$root/state/locks" | grep "^slow.$rid")"
check "abandonment delivered" 1 "$(prom slow_abandoned_launches_total)"

# A young launch is held: nothing else starts for the job.
now=$(date '+%s')
rid=20260101T000000Z-1-3
printf '[launch]\njob           = slow\nrun_id        = %s\nboot_id       = %s\nlaunch_epoch  = %s\n' "$rid" "$boot" "$now" > "$root/state/locks/slow.$rid.launch"
vigil supervise --once > /dev/null 2>&1
check "young launch kept" "slow.$rid.launch" "$(ls "$root/state/locks" | grep "^slow\.")"
check "job with a young launch is running" yes "$(sed -n '/^RUNNING/,/^$/p' "$root/logs/supervisor/jobs.log" | grep '  slow' > /dev/null && echo yes || echo no)"
rm -f "$root/state/locks/slow.$rid.launch"

# vigil status from an account that cannot read the logs (backlog 40).
out=$(vigil status 2>&1)
rc=$?
check "status shows jobs.log" "0 yes" "$rc $(printf '%s\n' "$out" | grep '^Vigil .* at ' > /dev/null && echo yes || echo no)"
# vigil status --watch (backlog 57), given 5 seconds from its first frame
# (or until it ends, within a minute): prints how it ended, "running" when it
# was still going and was stopped, else its exit code. What it printed is in
# $root.watch.
watch_for() {
    "$BASH" "$vigil_cmd" --root "$root" status --watch > "$root.watch" 2>&1 &
    local p=$! i=0
    while kill -0 "$p" 2> /dev/null && ! grep '^every 2 s' "$root.watch" > /dev/null 2>&1 && [ "$i" -lt 120 ]; do
        sleep 0.5
        i=$((i + 1))
    done
    i=0
    while kill -0 "$p" 2> /dev/null && [ "$i" -lt 10 ]; do sleep 0.5; i=$((i + 1)); done
    if kill -0 "$p" 2> /dev/null; then
        kill "$p"
        wait "$p" 2> /dev/null
        echo running
    else
        wait "$p"
        echo $?
    fi
}
check "status --watch keeps going" running "$(watch_for)"
frames=$(grep -c '^every 2 s, Ctrl+C to stop: ' "$root.watch")
check "a frame every 2 seconds" yes "$([ "$frames" -ge 2 ] && echo yes || echo no)"
check "each with jobs.log" "$frames" "$(grep -c '^Vigil .* at ' "$root.watch")"
check "status --watch with more: usage" 64 "$(vigil status --watch now > /dev/null 2>&1; echo $?)"
if [ "$(id -u)" = 0 ]; then
    printf '  SKIP  status with logs it cannot read: root reads everything\n'
else
    chmod 000 "$root/logs/supervisor"
    out=$(vigil status 2>&1)
    rc=$?
    watched=$(watch_for)
    chmod 755 "$root/logs/supervisor"
    check "status --watch with logs it cannot read: refused, once" "1 1" "$watched $(grep -c 'cannot read' "$root.watch")"
    check "status with logs it cannot read: refused" 1 "$rc"
    check "saying why, not that there is no jobs.log yet" \
        "vigil: cannot read $root/logs/supervisor from this account: run vigil status as the account that installed Vigil (sudo for a system install)" \
        "$(printf '%s\n' "$out" | tail -n 1)"
    check "and nothing else about jobs.log" no "$(printf '%s\n' "$out" | grep 'no jobs.log yet' > /dev/null && echo yes || echo no)"
fi
rm -f "$root.watch"

# Orphaned (11.3, §22 item 14): kill a run's worker while its job keeps
# running. The job holds the run (fd 9), so no second run starts beside it,
# and jobs.log says ORPHANED; once the job ends, the run is concluded.
main_root=$root
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-orphan.XXXXXX")
mkdir -p "$root/config" "$root/scripts"
# The job runs until the test has checked it, not for a time a slow machine
# may outlast before the checks (49): it ends when long.stop appears, or after
# five minutes, so it never outlives a failed run.
stop=$root/scripts/long.stop
printf 'i=0\nwhile [ ! -f "%s" ] && [ "$i" -lt 300 ]; do sleep 1; i=$((i + 1)); done\necho metric done 1\n' "$stop" > "$root/scripts/long.sh"
printf '[vigil]\ninstance = orphan\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n[job.long]\nfile      = scripts/long.sh\nrun_every = 1s\n' > "$root/config/vigil.config"
st=$root/state/jobs/long.state
# The first tick may only schedule the job: tick until its run has started.
i=0
while [ -z "$(state_value "$st" job_pid 2>/dev/null)" ] && [ "$i" -lt 30 ]; do
    vigil supervise --once > /dev/null 2>&1
    sleep 1
    i=$((i + 1))
done
rid=$(state_value "$st" run_id)
wpid=$(state_value "$st" worker_pid)
jpid=$(state_value "$st" job_pid)
check "orphan: the run started" yes "$([ -n "$wpid" ] && [ -n "$jpid" ] && echo yes || echo no)"

# While that run is alive (22.4, 17, 1 and 2). The job is due every second,
# so a supervisor that lost track of the run would start another.
others() { ls "$root/state/locks" | grep '^long\.' | grep -vF "long.$rid."; }
# 17. The supervisor never writes a live run's state file.
sum=$(cksum < "$st")
vigil supervise --once > /dev/null 2>&1
vigil supervise --once > /dev/null 2>&1
check "17: a live run's state file is never written" "$sum" "$(cksum < "$st")"
# 1. Its state file corrupted: the run is found by its token and run id.
cp "$st" "$root/long.state.good"
printf 'not a state file\n' > "$st"
vigil supervise --once > /dev/null 2>&1
vigil supervise --once > /dev/null 2>&1
check "1: corrupt state: the job still runs" yes "$(kill -0 "$jpid" 2>/dev/null && kill -0 "$wpid" 2>/dev/null && echo yes || echo no)"
check "1: no run started beside it" '' "$(others)"
check "1: and its state file left as it is" 'not a state file' "$(cat "$st")"
# 2. Its state file deleted: the same.
rm -f "$st"
vigil supervise --once > /dev/null 2>&1
vigil supervise --once > /dev/null 2>&1
check "2: deleted state: the job still runs" yes "$(kill -0 "$jpid" 2>/dev/null && kill -0 "$wpid" 2>/dev/null && echo yes || echo no)"
check "2: no run started beside it" '' "$(others)"
check "2: and nothing writes it" no "$([ -e "$st" ] && echo yes || echo no)"
mv "$root/long.state.good" "$st"

kill -9 "$wpid" 2>/dev/null
i=0
while kill -0 "$wpid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.25; i=$((i + 1)); done
vigil supervise --once > /dev/null 2>&1
vigil supervise --once > /dev/null 2>&1
check "orphan: its job still runs" yes "$(kill -0 "$jpid" 2>/dev/null && echo yes || echo no)"
check "orphan: still the same run" "$rid" "$(state_value "$st" run_id)"
check "orphan: jobs.log says ORPHANED" yes "$(sed -n '/^ORPHANED$/,/^$/p' "$root/logs/supervisor/jobs.log" | grep -F "  long: run $rid, its worker (pid $wpid) is gone" > /dev/null && echo yes || echo no)"
: > "$stop"
i=0
while kill -0 "$jpid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
vigil supervise --once > /dev/null 2>&1
# From the supervisor's log: that tick may already have started the next
# run, whose worker rewrites the state file.
check "orphan: once the job ends, the run is concluded" yes "$(cat "$root/logs/supervisor/"*.log | grep -F "job long: run $rid crashed" > /dev/null && echo yes || echo no)"
check "orphan: and its token is gone" '' "$(ls "$root/state/locks" | grep -F "long.$rid.")"
# Let the next run end before cleaning up.
i=0
while ls "$root/state/locks" 2>/dev/null | grep '^long\.' > /dev/null && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
rm -rf "$root"

# A reboot (22.4, 13 and 24), as a boot id that is not this boot's: every
# run recorded as running then is concluded, and a launch record from then is
# abandoned at once, however young. Neither job is ever due, so no run of
# theirs rewrites what this checks.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-reboot.XXXXXX")
mkdir -p "$root/config" "$root/scripts" "$root/state/locks" "$root/state/jobs"
printf 'echo metric done 1\n' > "$root/scripts/quick.sh"
printf '[vigil]\ninstance = reboot\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n' > "$root/config/vigil.config"
for j in one two three; do
    printf '[job.%s]\nfile      = scripts/quick.sh\nrun_every = 3650d\n\n' "$j" >> "$root/config/vigil.config"
done
# The processes of before the reboot: one that has ended.
sh -c 'exit 0' &
gone=$!
wait "$gone"
for j in one two; do
    printf '[state]\nschema_version = 1\njob = %s\nrun_id = 20260101T000000Z-1-%s\nstatus = running\nboot_id = before-the-reboot\nstarted_epoch = 1\njob_pid = %s\nworker_pid = %s\n' "$j" "$j" "$gone" "$gone" > "$root/state/jobs/$j.state"
    : > "$root/state/locks/$j.20260101T000000Z-1-$j.token"
done
printf '[launch]\njob           = three\nrun_id        = 20260101T000000Z-1-three\nboot_id       = before-the-reboot\nlaunch_epoch  = %s\n' "$(date '+%s')" > "$root/state/locks/three.20260101T000000Z-1-three.launch"
vigil supervise --once > /dev/null 2>&1
check "13: after a reboot, every run recorded as running is concluded" "crashed crashed" \
    "$(state_value "$root/state/jobs/one.state" status) $(state_value "$root/state/jobs/two.state" status)"
check "13: and their tokens are gone" '' "$(ls "$root/state/locks" | grep -e '^one\.' -e '^two\.')"
check "24: a launch from before the reboot is abandoned at once" '' "$(ls "$root/state/locks" | grep '^three\.')"
check "24: and logged" yes "$(cat "$root/logs/supervisor/"*.log | grep -F 'job three: launch 20260101T000000Z-1-three abandoned' > /dev/null && echo yes || echo no)"
check "24: never run" '' "$(ls "$root/state/jobs" | grep '^three')"
rm -rf "$root"

# queue_one end to end (9, 8): a slot that comes due while a run is active
# is held, one only, and kept in state/pending across a supervisor restart.
# With no supervisor it never starts; after the restart it starts once the
# active run has ended, never beside it.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-queue.XXXXXX")
root=$(cd "$root" && pwd)
mkdir -p "$root/config" "$root/scripts"
cat > "$root/scripts/slow.sh" <<'EOF'
if ! mkdir "$IT_ROOT/inflight" 2>/dev/null; then echo overlap >> "$IT_ROOT/overlap"; fi
echo "$VIGIL_RUN_ID" >> "$IT_ROOT/runs"
sleep 10
rmdir "$IT_ROOT/inflight"
EOF
queue_config() {
    printf '[vigil]\ninstance = queue\n\n[scheduler]\ntick = 1s\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n[job.slow]\nfile      = scripts/slow.sh\nenv       = IT_ROOT=%s\noverlap   = queue_one\nrun_every = %s\n' "$root" "$1" > "$root/config/vigil.config"
}
held() { grep -Eq '^queued=(.* )?slow( |$)' "$root/state/pending" 2>/dev/null; }
runs() { cat "$root/runs" 2>/dev/null | grep -c . ; }
slow_idle() { ! ls "$root/state/locks" 2>/dev/null | grep -q '^slow\.'; }
queue_config 2s
"$BASH" "$vigil_cmd" --root "$root" supervise > /dev/null 2>&1 &
q_sup=$!
i=0
while ! held && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
# A later slot of the active run is skipped, not held too. Then nothing
# more comes due, and the supervisor stops while the run is still active.
skipped() { grep -q 'job slow: slot .* skipped: a run is still active' "$root"/logs/supervisor/*.log 2>/dev/null; }
i=0
while ! skipped && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
queue_config 3650d
kill -TERM "$q_sup"
wait "$q_sup"
check "queue_one: a slot due while a run is active is held" yes "$(held && echo yes || echo no)"
check "queue_one: one run active, one held" 1 "$(runs)"
i=0
while ! slow_idle && [ "$i" -lt 30 ]; do sleep 0.5; i=$((i + 1)); done
sleep 2
check "queue_one: with no supervisor, the held run never starts" "1 held" "$(runs) $(held && echo held)"
i=0
while [ "$(runs)" -lt 2 ] && [ "$i" -lt 20 ]; do vigil supervise --once > /dev/null 2>&1; sleep 1; i=$((i + 1)); done
check "queue_one: after a restart, the held run starts" 2 "$(runs)"
check "queue_one: and is no longer held" no "$(held && echo yes || echo no)"
i=0
while ! slow_idle && [ "$i" -lt 30 ]; do vigil supervise --once > /dev/null 2>&1; sleep 1; i=$((i + 1)); done
vigil supervise --once > /dev/null 2>&1
check "queue_one: one held run only, the others skipped" "2 yes" "$(runs) $(skipped && echo yes || echo no)"
check "queue_one: no run ever met another" "" "$(cat "$root/overlap" 2>/dev/null)"
rm -rf "$root"

# jobs.log (13.2): each section a job can be in, saying what 13.2 says it
# does. busy runs (its PID, how long, how long to max_runtime), quick has
# run (its outcome, when it ended, how long it took), later waits (its next
# time), broken is INVALID (why), and gone is a run whose worker vanished:
# CRASHED in the tick that concludes it.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-status.XXXXXX")
root=$(cd "$root" && pwd)
mkdir -p "$root/config" "$root/scripts" "$root/state/jobs" "$root/state/locks"
printf 'sleep 20\n' > "$root/scripts/busy.sh"
printf 'echo "metric done 1"\n' > "$root/scripts/quick.sh"
printf '[vigil]\ninstance = status\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n[job.busy]\nfile        = scripts/busy.sh\nrun_every   = 3650d\nmax_runtime = 10m\n\n[job.quick]\nfile      = scripts/quick.sh\nrun_every = 3650d\n\n[job.later]\nfile      = scripts/quick.sh\nrun_every = 1h\n\n[job.broken]\nfile = scripts/quick.sh\n\n[job.gone]\nfile      = scripts/quick.sh\nrun_every = 3650d\n' > "$root/config/vigil.config"
section() { sed -n "/^$1\$/,/^\$/p" "$root/logs/supervisor/jobs.log"; }
vigil run quick > /dev/null 2>&1
vigil run busy > /dev/null 2>&1 &
i=0
while [ "$(state_value "$root/state/jobs/busy.state" status 2>/dev/null)" != running ] && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
# gone: a run of this boot whose worker and job have both exited, its
# token left behind.
sh -c 'exit 0' &
gone=$!
wait "$gone"
boot=$(state_value "$root/state/jobs/quick.state" boot_id)
printf '[state]\nschema_version = 1\njob = gone\nrun_id = 20260101T000000Z-1-gone\nstatus = running\nboot_id = %s\nstarted_epoch = 1\njob_pid = %s\nworker_pid = %s\n' "$boot" "$gone" "$gone" > "$root/state/jobs/gone.state"
: > "$root/state/locks/gone.20260101T000000Z-1-gone.token"
vigil supervise --once > /dev/null 2>&1
check "jobs.log: RUNNING gives the PID, how long, and the time to max_runtime" yes \
    "$(section RUNNING | grep -Eq '^  busy: pid [0-9]+, running for [0-9]+s, max_runtime in [0-9]+s$' && echo yes || echo no)"
check "jobs.log: LAST RUN gives the outcome, when it ended, and how long it took" yes \
    "$(section 'LAST RUN' | grep -Eq '^  quick: succeeded at [0-9T:Z-]+, took [0-9]+s$' && echo yes || echo no)"
check "jobs.log: WAITING gives the next time" yes "$(section WAITING | grep -q '^  later: next ' && echo yes || echo no)"
check "jobs.log: INVALID gives why" yes "$(section INVALID | grep -q '^  broken: .*run_every, run_at or cron' && echo yes || echo no)"
check "jobs.log: CRASHED names the run that just crashed" yes "$(section CRASHED | grep -q '^  gone$' && echo yes || echo no)"
vigil supervise --once > /dev/null 2>&1
check "jobs.log: and only in the tick that concluded it" no "$(section CRASHED | grep -q gone && echo yes || echo no)"
check "jobs.log: then its LAST RUN says crashed" yes "$(section 'LAST RUN' | grep -q '^  gone: crashed' && echo yes || echo no)"
if [ "$fail" -gt 0 ]; then cat "$root/logs/supervisor/jobs.log"; fi
i=0
while ls "$root/state/locks" 2>/dev/null | grep -q '^busy\.' && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
rm -rf "$root"

# The revision (16.5): the same file gives the same revision on every
# platform. This one, byte for byte, is 746a566b1e8b, computed with Python's
# hashlib from 16.5's definition; Supervise.ps1 expects the same.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-revision.XXXXXX")
root=$(cd "$root" && pwd)
mkdir -p "$root/config"
printf '[vigil]\ninstance = revision\n\n[backend.file]\npath = metrics/vigil.prom\n' > "$root/config/vigil.config"
tick
tick
check "revision: the same as on every platform" 746a566b1e8b "$(sed -n 's/^vigil_config_info{.*revision="\([0-9a-f]*\)".*/\1/p' "$root/metrics/vigil.prom" 2>/dev/null | head -n 1)"
rm -rf "$root"

# Damaged numbers (11.3, backlog 44): a launch record whose epoch is not a
# number, a state file whose numbers are not, and an empty state file, next
# to a healthy job. Each is read as damage, never used in arithmetic: the
# supervisor carries on, the healthy job runs, the launch is abandoned, and
# both state files are quarantined and reported as state_corrupt.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-damaged.XXXXXX")
mkdir -p "$root/config" "$root/scripts" "$root/state/locks" "$root/state/jobs"
printf 'echo metric done 1\n' > "$root/scripts/quick.sh"
printf '[vigil]\ninstance = damaged\n\n[backend.file]\npath = metrics/vigil.prom\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n' > "$root/config/vigil.config"
for j in ok launch nums empty; do
    printf '[job.%s]\nfile      = scripts/quick.sh\nrun_every = 1s\n\n' "$j" >> "$root/config/vigil.config"
done
printf '[launch]\njob           = launch\nrun_id        = 20260101T000000Z-1-1\nlaunch_epoch  = 17x\n' > "$root/state/locks/launch.20260101T000000Z-1-1.launch"
printf '[state]\nschema_version = 1\nstatus = running\nrun_id = 20260101T000000Z-1-2\nstarted_epoch = abc\ndeadline_epoch = 1\njob_pid = 08\nworker_pid = 99999999999\n' > "$root/state/jobs/nums.state"
: > "$root/state/jobs/empty.state"
out=$(vigil supervise --once 2>&1)
check "damaged: the tick carries on" 0 "$?"
check "damaged: and says nothing on stderr" '' "$(printf '%s' "$out" | grep -v '^$')"
# The first tick only schedules a new job (7.6): tick until ok has run.
i=0
while [ "$(state_value "$root/state/jobs/ok.state" status 2>/dev/null)" != succeeded ] && [ "$i" -lt 30 ]; do
    tick
    sleep 1
    i=$((i + 1))
done
check "damaged: the healthy job ran" succeeded "$(state_value "$root/state/jobs/ok.state" status)"
check "damaged: the launch with a bad epoch was abandoned" '' "$(ls "$root/state/locks" | grep -F 'launch.20260101T000000Z-1-1.')"
check "damaged: bad numbers quarantined" yes "$(ls "$root/state/quarantine" 2>/dev/null | grep '^nums\.' > /dev/null && echo yes || echo no)"
check "damaged: an empty state file quarantined" yes "$(ls "$root/state/quarantine" 2>/dev/null | grep '^empty\.' > /dev/null && echo yes || echo no)"
tick
check "damaged: state_corrupt reported for bad numbers" 1 "$(prom nums_state_corrupt_total)"
check "damaged: state_corrupt reported for an empty file" 1 "$(prom empty_state_corrupt_total)"
check "damaged: the abandoned launch reported" 1 "$(prom launch_abandoned_launches_total)"
if [ "$fail" -gt 0 ]; then cat "$root/logs/supervisor/"*.log | tail -20; fi
i=0
while ls "$root/state/locks" 2>/dev/null | grep -v '\.abandoned$' | grep . > /dev/null && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
rm -rf "$root"

# A rejected edit (16.3): the last valid configuration stays active, and so
# the runs it launches use it, not the file that was rejected.
root=$(mktemp -d "${TMPDIR:-/tmp}/vigil-rejected.XXXXXX")
root=$(cd "$root" && pwd)
mkdir -p "$root/config" "$root/scripts"
printf 'echo "metric done 1"\n' > "$root/scripts/quick.sh"
good='[vigil]\ninstance = rejected\n\n[scheduler]\ntick = 1s\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n\n[job.kept]\nfile      = scripts/quick.sh\nrun_every = 1s\n'
printf "$good" > "$root/config/vigil.config"
kept=$root/state/jobs/kept.state
"$BASH" "$vigil_cmd" --root "$root" supervise > "$root/supervise.out" 2>&1 &
rej_sup=$!
i=0
while [ "$(state_value "$kept" status 2>/dev/null)" != succeeded ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
before=$(state_value "$kept" run_id 2>/dev/null)
check "rejected edit: the job ran before it" yes "$([ -n "$before" ] && echo yes || echo no)"
# An unknown section rejects the whole file.
printf "$good\n[weird]\n" > "$root/config/vigil.config"
i=0
while ! cat "$root/logs/supervisor/"*-*.log 2>/dev/null | grep -q 'configuration rejected' && [ "$i" -lt 30 ]; do sleep 1; i=$((i + 1)); done
check "rejected edit: the supervisor rejects it" yes "$(cat "$root/logs/supervisor/"*-*.log 2>/dev/null | grep -q 'configuration rejected' && echo yes || echo no)"
i=0
while ! grep -q '^CONFIGURATION REJECTED - the last valid configuration is active$' "$root/logs/supervisor/jobs.log" 2>/dev/null && [ "$i" -lt 10 ]; do sleep 1; i=$((i + 1)); done
check "rejected edit: jobs.log says so first" "CONFIGURATION REJECTED - the last valid configuration is active" "$(sed -n '3p' "$root/logs/supervisor/jobs.log")"
# A run launched after the rejection must still run, with the last valid
# configuration.
rejected=$(state_value "$kept" run_id 2>/dev/null)
i=0
while [ "$i" -lt 60 ]; do
    now=$(state_value "$kept" run_id 2>/dev/null)
    [ "$now" != "$rejected" ] && [ "$now" != "$before" ] && [ "$(state_value "$kept" status 2>/dev/null)" = succeeded ] && break
    sleep 1
    i=$((i + 1))
done
check "rejected edit: later runs still run" yes "$([ "$(state_value "$kept" run_id 2>/dev/null)" != "$rejected" ] && [ "$(state_value "$kept" status 2>/dev/null)" = succeeded ] && echo yes || echo no)"

# A valid edit activates at once (16.3): a job added is scheduled without a
# restart, and a run in progress across the activation finishes untouched,
# under the configuration it started with.
printf 'sleep 5\necho "metric done 1"\n' > "$root/scripts/span.sh"
printf "$good\n[job.span]\nfile      = scripts/span.sh\nrun_every = 1s\n" > "$root/config/vigil.config"
span=$root/state/jobs/span.state
i=0
while [ "$(state_value "$span" status 2>/dev/null)" != running ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
span_rid=$(state_value "$span" run_id 2>/dev/null)
check "live edit: a run in progress" running "$(state_value "$span" status 2>/dev/null)"
printf "$good\n[job.span]\nfile      = scripts/span.sh\nrun_every = 3650d\n\n[job.added]\nfile      = scripts/quick.sh\nrun_every = 1s\n" > "$root/config/vigil.config"
added=$root/state/jobs/added.state
i=0
while [ "$(state_value "$added" status 2>/dev/null)" != succeeded ] && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
check "live edit: a job added runs, without a restart" "succeeded yes" "$(state_value "$added" status 2>/dev/null) $(kill -0 "$rej_sup" 2>/dev/null && echo yes || echo no)"
i=0
while [ "$(state_value "$span" status 2>/dev/null)" = running ] && [ "$i" -lt 30 ]; do sleep 0.5; i=$((i + 1)); done
check "live edit: the run across the activation finished untouched" "succeeded $span_rid" "$(state_value "$span" status 2>/dev/null) $(state_value "$span" run_id 2>/dev/null)"
check "live edit: nothing was stopped" "" "$(cat "$root/logs/supervisor/"*-*.log 2>/dev/null | grep -e 'sent TERM' -e 'sent KILL' -e 'crashed')"
kill -TERM "$rej_sup"
wait "$rej_sup"
if [ "$fail" -gt 0 ]; then cat "$root/logs/supervisor/"*-*.log 2>/dev/null | tail -20; fi
i=0
while ls "$root/state/locks" 2>/dev/null | grep -e '^kept\.' -e '^span\.' -e '^added\.' > /dev/null && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
rm -rf "$root"
root=$main_root

if [ "$fail" -gt 0 ]; then
    printf '\nsupervisor log:\n'
    cat "$root/logs/supervisor/"*.log | tail -40
    printf '\nprom file:\n'
    cat "$root/metrics/vigil.prom" 2>/dev/null | head -60
    printf '\nsender log:\n'
    cat "$root/logs/jobs/vigil_sender/"*.log 2>/dev/null | tail -20
fi
# --- What the core verification found (V-03, V-04, V-07, V-08) -------------
# Each in a root of its own, $root.v, with nothing of the tests above in it.
vroot=$root.v
vcfg=$vroot/config/vigil.config
vlog() { cat "$vroot"/logs/supervisor/2*.log 2> /dev/null; }
vv() { "$BASH" "$vigil_cmd" --root "$vroot" "$@"; }
vtick() { vv supervise --once > /dev/null 2>&1; }
# A new root whose [scheduler] tick is $1.
vnew() {
    rm -rf "$vroot"
    mkdir -p "$vroot/config" "$vroot/scripts"
    printf '[vigil]\ninstance = v\n\n[scheduler]\ntick = %s\n\n[runner.sh]\ncommand = /bin/sh\n\n[runners]\n.sh = sh\n' "$1" > "$vcfg"
}
vstatus() { state_value "$vroot/state/jobs/$1.state" status; }
vwait_running() { local i=0; while [ "$(vstatus "$1")" != running ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done; }

printf 'Numbers with a leading zero (V-03)\n'
vnew 08s
printf 'exit 0\n' > "$vroot/scripts/ok.sh"
printf '\n[log]\nmax_file_mb = 08\nretain_days = 08\n\n[spool]\nmax_mb = 08\n\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 08m\nmax_runtime = 08s\n' >> "$vcfg"
vv supervise --once > "$vroot/once.out" 2>&1
check 'a supervisor reads 08 as eight, and runs' 0 "$?"
vv run ok > "$vroot/run.out" 2>&1
check 'so does a worker' 0 "$?"
check 'neither takes it for an octal number' 0 "$(cat "$vroot/once.out" "$vroot/run.out" | grep -c 'too great for base')"

printf 'A run held by queue_one, and its job then disabled (V-08)\n'
vnew 1s
printf 'sleep 5\n' > "$vroot/scripts/q.sh"
printf '\n[job.q]\nfile = scripts/q.sh\nrun_every = 2s\noverlap = queue_one\n' >> "$vcfg"
# New at the first tick; its first slot starts a run; the next finds it active.
vtick; sleep 2; vtick
vwait_running q
sleep 2; vtick
check 'queue_one holds the next run' q "$(sed -n 's/^queued=//p' "$vroot/state/pending" 2> /dev/null | tr -d ' ')"
printf 'enabled = false\n' >> "$vcfg"
vtick
check 'disabled: the held run is dropped, and it is said' 1 "$(vlog | grep -c 'job q: the run held for it is dropped: the job is disabled')"
# The active run ends; nothing must start in its place.
sleep 5; vtick; sleep 1; vtick
check 'and it is never started' 1 "$(vlog | grep -c 'job q: run .* started')"

printf 'A run held by queue_one, whose file then goes missing\n'
# The held run was admitted when the active run ended, and not started,
# its file being missing: dropped, and nothing said (Vigil-Lean,
# Overlap.lean). FILE MISSING is reported; the run lost is said now.
vnew 1s
printf 'sleep 5\n' > "$vroot/scripts/q.sh"
printf '\n[job.q]\nfile = scripts/q.sh\nrun_every = 2s\noverlap = queue_one\n' >> "$vcfg"
vtick; sleep 2; vtick
vwait_running q
sleep 2; vtick
check 'file missing: queue_one holds the next run' q "$(sed -n 's/^queued=//p' "$vroot/state/pending" 2> /dev/null | tr -d ' ')"
rm -f "$vroot/scripts/q.sh"
sleep 5; vtick; sleep 1; vtick
check 'file missing: the held run is not started, and it is said' 1 "$(vlog | grep -c 'job q: its run is not started: its file is missing')"
check 'file missing: and nothing else started' 1 "$(vlog | grep -c 'job q: run .* started')"

printf 'Waiting for a first fetch, with a run in progress (V-04)\n'
vnew 1s
printf 'sleep 30\n' > "$vroot/scripts/long.sh"
printf '\n[job.long]\nfile = scripts/long.sh\nrun_every = 2s\nmax_runtime = 2s\n' >> "$vcfg"
vtick; sleep 2; vtick
vwait_running long
# As on a host where a fetched configuration has been in force: there is no
# local one to stay with, and nothing runs until its sources answer.
: > "$vroot/state/config.fetched"
# A source that cannot be fetched, and a job that needs it.
printf '\n[source.extra]\ntype = local\npath = %s/nowhere\n\n[job.fromsource]\nsource = extra\nfile = check.sh\nrun_every = 1h\n' "$vroot" >> "$vcfg"
sleep 3; vtick; sleep 2; vtick; sleep 1; vtick
check 'the configuration waits for its first fetch' yes "$(grep -qx '  waiting for the first fetch' "$vroot/logs/supervisor/jobs.log" && echo yes || echo no)"
check 'a run in progress is still held to its max_runtime' timed_out "$(vstatus long)"

printf 'A timeout marker that cannot be written: the run is stopped all the same\n'
vnew 1s
printf 'sleep 30\n' > "$vroot/scripts/long.sh"
printf '\n[job.long]\nfile = scripts/long.sh\nrun_every = 2s\nmax_runtime = 2s\n' >> "$vcfg"
vtick; sleep 2; vtick
vwait_running long
chmod a-w "$vroot/state/locks"
if [ "$(id -u)" = 0 ] || : 2> /dev/null > "$vroot/state/locks/probe"; then
    rm -f "$vroot/state/locks/probe"
    printf '  SKIP  a marker that cannot be written: the directory can be written all the same\n'
else
    i=0; while [ "$(vstatus long)" = running ] && [ "$i" -lt 20 ]; do sleep 1; vtick; i=$((i + 1)); done
    check 'marker not writable: it is said' yes "$([ "$(vlog | grep -c 'job long: run .*: its timeout marker could not be written')" -ge 1 ] && echo yes || echo no)"
    check 'and the run is stopped all the same' yes "$([ "$(vstatus long)" != running ] && echo yes || echo no)"
fi
chmod u+w "$vroot/state/locks"

printf 'A source added that cannot be fetched yet: what was running goes on\n'
vnew 1s
printf 'exit 0\n' > "$vroot/scripts/ok.sh"
printf '\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 2s\n' >> "$vcfg"
vtick; sleep 2; vtick
vstarted() { vlog | grep -c "job $1: run .* started"; }
vjobs=$vroot/logs/supervisor/jobs.log
before=$(vstarted ok)
printf '\n[source.extra]\ntype = local\npath = %s/later\ncheck_every = 1s\n\n[job.fromsource]\nsource = extra\nfile = check.sh\nrun_every = 2s\n' "$vroot" >> "$vcfg"
sleep 3; vtick; sleep 2; vtick; sleep 2; vtick
check 'jobs.log says which configuration is in force' yes "$(grep -qx '  waiting for the first fetch: the last valid configuration stays active' "$vjobs" && echo yes || echo no)"
check 'the job that was running still runs' yes "$([ "$(vstarted ok)" -gt "$before" ] && echo yes || echo no)"
# The last tick may have just launched a run: until its worker has written
# its state, the file still shows the run before. So the run is waited for
# by its launch record and token, which are there from the launch to the end.
i=0; while ls "$vroot/state/locks" 2> /dev/null | grep -q '^ok[.]' && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
check 'and succeeds' succeeded "$(vstatus ok)"
check 'the job that needs the source does not run yet' 0 "$(vstarted fromsource)"
# The source can be fetched now: the configuration that names it takes over.
mkdir -p "$vroot/later" && printf 'exit 0\n' > "$vroot/later/check.sh"
i=0; while ! grep -q '^  revision ' "$vjobs" && [ "$i" -lt 40 ]; do vtick; sleep 1; i=$((i + 1)); done
check 'once fetched, the configuration that names the source is in force' yes "$(grep -q '^  revision ' "$vjobs" && echo yes || echo no)"
i=0; while [ "$(vstarted fromsource)" -lt 1 ] && [ "$i" -lt 20 ]; do vtick; sleep 1; i=$((i + 1)); done
check 'and the job that needed it runs' yes "$([ "$(vstarted fromsource)" -ge 1 ] && echo yes || echo no)"

printf 'state_dir changed while a run is in progress (V-07)\n'
vnew 1s
printf 'sleep 8\n' > "$vroot/scripts/long.sh"
printf '\n[job.long]\nfile = scripts/long.sh\nrun_every = 2s\n' >> "$vcfg"
"$BASH" "$vigil_cmd" --root "$vroot" supervise > /dev/null 2>&1 &
vsup=$!
vtokens() { ls "$vroot/state/locks" 2> /dev/null | grep -c '^long\..*\.token$'; }
i=0; while [ "$(vtokens)" -lt 1 ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
check 'a run is in progress' 1 "$(vtokens)"
{ printf '[vigil]\ninstance = v\nstate_dir = state2\n'; sed '1,2d' "$vcfg"; } > "$vcfg.new" && mv -f "$vcfg.new" "$vcfg"
sleep 4
check 'the supervisor says the change waits for the next start' 1 "$(vlog | grep -c 'state_dir is now .* takes effect when Vigil is next started')"
check 'it keeps the state directory it started with' no "$([ -e "$vroot/state2/locks" ] && echo yes || echo no)"
check 'and starts no second run beside the first' 1 "$(vlog | grep -c 'job long: run .* started')"
# The first run ends; the next one's worker must find its launch record in
# the supervisor's directory, whatever the file says now.
i=0; while [ "$(vlog | grep -c 'job long: run .* started')" -lt 2 ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
i=0; while [ "$(vtokens)" -lt 1 ] && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
# Its own launch records: a sender may be launching at this moment.
check 'a run started after the edit claims its launch there' '1 0' "$(vtokens) $(ls "$vroot/state/locks" | grep -c '^long\..*\.launch$')"
kill "$vsup" 2> /dev/null
wait "$vsup" 2> /dev/null

printf 'A rejected edit while waiting for a first fetch: none of its settings apply\n'
# Nothing runs until the source answers, under the settings of the last
# valid local file. bash read the file again for them, and it was the one
# just rejected: its log directory was taken (Vigil-Lean, Reload.lean).
vnew 1s
printf '\n[source.extra]\ntype = local\npath = %s/nowhere\n\n[job.fromsource]\nsource = extra\nfile = check.sh\nrun_every = 1h\n' "$vroot" >> "$vcfg"
"$BASH" "$vigil_cmd" --root "$vroot" supervise > /dev/null 2>&1 &
vsup=$!
vjobs=$vroot/logs/supervisor/jobs.log
i=0; while ! grep -qx '  waiting for the first fetch' "$vjobs" 2> /dev/null && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
check 'rejected while waiting: the configuration waits for its first fetch' yes "$(grep -qx '  waiting for the first fetch' "$vjobs" 2> /dev/null && echo yes || echo no)"
printf '\n[log]\ndir = %s/moved\nnot a line\n' "$vroot" >> "$vcfg"
i=0; while [ "$(vlog | grep -c 'configuration rejected')" -lt 1 ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
sleep 3
check 'rejected while waiting: it is said' 1 "$(vlog | grep -c 'configuration rejected')"
check "rejected while waiting: the rejected file's log directory is not taken" no "$([ -e "$vroot/moved" ] && echo yes || echo no)"
check 'rejected while waiting: jobs.log still says so where it was' yes "$(grep -q '^CONFIGURATION REJECTED' "$vjobs" 2> /dev/null && echo yes || echo no)"
kill "$vsup" 2> /dev/null
wait "$vsup" 2> /dev/null

printf 'The sender waits for a batch (4.5)\n'
# Without VIGIL_TEST_SENDER_BATCH: a sender starts once a file in the spool
# has waited 30 seconds or three ticks, whichever is less.
vbtick() { (unset VIGIL_TEST_SENDER_BATCH; vv supervise --once) > /dev/null 2>&1; }
vsender() { if ls "$vroot/state/locks" 2> /dev/null | grep -q '^vigil_sender\.' || [ -f "$vroot/state/jobs/vigil_sender.state" ]; then echo yes; else echo no; fi; }
vsender_done() {
    local i=0
    while ls "$vroot/state/locks" 2> /dev/null | grep -q '^vigil_sender\.' && [ "$i" -lt 60 ]; do sleep 0.5; i=$((i + 1)); done
    rm -f "$vroot/state/jobs/vigil_sender.state"
}
vnew 10s
printf '\n[backend.file]\npath = metrics/vigil.prom\n' >> "$vcfg"
vbtick
check 'a 10s tick: the supervisor has its own events in the spool' yes "$(ls "$vroot/spool/incoming" | grep -q 'vigil_supervisor\.events$' && echo yes || echo no)"
check 'but no sender for events that have just arrived' no "$(vsender)"
printf '' > "$vroot/spool/incoming/$(($(date +%s) - 31))-vigil_supervisor.events"
vbtick
check 'one that has waited 30 seconds starts one' yes "$(vsender)"
vsender_done
printf '' > "$vroot/spool/incoming/$(($(date +%s) + 3600))-vigil_supervisor.events"
vbtick
check 'so does one from the future (a clock set back)' yes "$(vsender)"
vsender_done
# An epoch with a leading zero is not one Vigil writes: unreadable.
printf '' > "$vroot/spool/incoming/0$(date +%s)-vigil_supervisor.events"
vbtick
check 'and one whose epoch has a leading zero (unreadable)' yes "$(vsender)"
vsender_done
vnew 1s
printf '\n[backend.file]\npath = metrics/vigil.prom\n' >> "$vcfg"
vbtick
check 'a 1s tick: no sender at once' no "$(vsender)"
sleep 4
vbtick
check 'one once a file has waited three ticks' yes "$(vsender)"
vsender_done

printf 'With no backend, no events and no sender (4.5)\n'
# Nothing would receive them: the supervisor writes none of its own and
# starts no sender, and what a sender would take is deleted instead.
vnew 1s
printf 'echo "metric ok 1"\n' > "$vroot/scripts/ok.sh"
# Hourly, so no run starts during the test: one is run by hand, and leaves
# its events in the spool.
printf '\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 1h\n' >> "$vcfg"
mkdir -p "$vroot/spool/backends/gone" && printf '' > "$vroot/spool/backends/gone/1-x.events"
vtick
check 'no backend: a run succeeds all the same' 0 "$(vv run ok > /dev/null 2>&1; echo $?)"
check 'no backend: its events are in the spool' 1 "$(ls "$vroot/spool/incoming" 2> /dev/null | grep -c -- '-ok-.*\.events$')"
vtick
check 'no backend: no sender is started' no "$(vsender)"
check 'no backend: the supervisor writes no events' 0 "$(ls "$vroot/spool/incoming" 2> /dev/null | grep -c 'vigil_supervisor')"
check "no backend: a run's events go once it has ended" 0 "$(ls "$vroot/spool/incoming" 2> /dev/null | grep -c -- '-ok-.*\.events$')"
check 'no backend: a removed backend left nothing queued' no "$([ -e "$vroot/spool/backends/gone" ] && echo yes || echo no)"
printf '\n[backend.file]\npath = metrics/vigil.prom\n' >> "$vcfg"
i=0; while [ "$(vsender)" = no ] && [ "$i" -lt 10 ]; do vtick; sleep 1; i=$((i + 1)); done
check 'a backend added: a sender delivers again' yes "$(vsender)"
vsender_done

# --- What the second core verification found (backlog 82) -----------------
# A write is made to fail by VIGIL_TEST_WRITE_FAIL (22.4.10): a file of
# patterns, read at each write, so each test says which file cannot be
# written, and for how long. Precheck refuses it, and none runs here.
vfail=$root.fail
export VIGIL_TEST_WRITE_FAIL=$vfail
vrefuse() { printf '%s\n' "$@" > "$vfail"; }
vallow() { : > "$vfail"; }
vsaid() { vlog | grep -c -- "$1"; }
vevents() { ls "$vroot/spool/incoming" 2> /dev/null | grep -c -- "-$1-.*\.events$"; }
vheld() { ls "$vroot/state/locks" 2> /dev/null | grep -c "^$1\..*\.$2$"; }
vallow

printf 'A file of its own that the supervisor cannot write: the tick goes on (backlog 82)\n'
# Four jobs, in this order in the configuration. The cursor of the second
# cannot be written, nor jobs.log, nor the supervisor's own events. The
# jobs before and after it are started all the same, and the run of the
# last is still stopped at its max_runtime.
vnew 1s
printf 'exit 0\n' > "$vroot/scripts/ok.sh"
printf 'sleep 30\n' > "$vroot/scripts/long.sh"
printf '\n[backend.file]\npath = metrics/vigil.prom\n' >> "$vcfg"
for j in first a last; do printf '\n[job.%s]\nfile = scripts/ok.sh\nrun_every = 5s\n' "$j" >> "$vcfg"; done
printf '\n[job.long]\nfile = scripts/long.sh\nrun_every = 5s\nmax_runtime = 2s\n' >> "$vcfg"
# New at the first tick; the first slot of each starts a run.
vtick; sleep 5; vtick
vwait_running long 2> /dev/null
n_first=$(vstarted first) n_a=$(vstarted a) n_last=$(vstarted last)
check 'each job has run once' '1 1 1' "$n_first $n_a $n_last"
line0=$(head -n 1 "$vjobs")
vrefuse '*/schedule/a.cursor' '*/logs/supervisor/jobs.log' '*/spool/incoming/*-vigil_supervisor.events'
# The next slot of each has passed, and long is past its max_runtime.
sleep 5; vtick; sleep 1; vtick
check 'a cursor that cannot be written: it is said' yes "$([ "$(vsaid 'job a: its schedule cursor could not be written')" -ge 1 ] && echo yes || echo no)"
check 'and nothing is started for the slot, at that tick or the next' "$n_a" "$(vstarted a)"
check 'the job before it in the configuration is started all the same' yes "$([ "$(vstarted first)" -gt "$n_first" ] && echo yes || echo no)"
check 'and the job after it' yes "$([ "$(vstarted last)" -gt "$n_last" ] && echo yes || echo no)"
# The status that ends the wait is the one checked: read again, it could be
# that of the job's next run, which its schedule starts five seconds on.
i=0; st=$(vstatus long); while [ "$st" = running ] && [ "$i" -lt 20 ]; do sleep 1; vtick; i=$((i + 1)); st=$(vstatus long); done
check 'a run past its max_runtime is stopped all the same' timed_out "$st"
check 'jobs.log cannot be written: it is said' yes "$([ "$(vsaid 'jobs.log could not be written')" -ge 1 ] && echo yes || echo no)"
check 'and the last one written stays' "$line0" "$(head -n 1 "$vjobs")"
check "the supervisor's own events cannot be written: it is said" yes "$([ "$(vsaid "the supervisor's own events could not be written")" -ge 1 ] && echo yes || echo no)"
check 'nothing was started for the job meanwhile' "$n_a" "$(vstarted a)"
vallow
vtick
c1=$(cat "$vroot/state/schedule/a.cursor")
check 'once its cursor can be written, the slot is dealt with' "$((n_a + 1))" "$(vstarted a)"
check 'and jobs.log is written again' no "$([ "$(head -n 1 "$vjobs")" = "$line0" ] && echo yes || echo no)"
sleep 1; vtick
# A run for each slot, and no more: the last tick started one only if a
# new slot had come, and then the cursor moved.
n=$(vstarted a)
check 'a run is started only when the cursor moves' yes "$(if [ "$n" -eq $((n_a + 1)) ] || { [ "$n" -eq $((n_a + 2)) ] && [ "$(cat "$vroot/state/schedule/a.cursor")" != "$c1" ]; }; then echo yes; else echo no; fi)"
i=0; while ls "$vroot/state/locks" 2> /dev/null | grep -q . && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done

printf "A run's outcome that the supervisor cannot write, with no backend (backlog 82)\n"
# The worker dies after writing its events and before its final state: the
# events are what proves how the run ended (4.3). The supervisor reads
# them, and then cannot write the state. The run is not concluded: nothing
# is said or counted of its outcome, and its token and its events stay
# until a tick can write it.
vnew 1s
printf 'echo "metric ok 1"\n' > "$vroot/scripts/ok.sh"
printf '\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 1h\n' >> "$vcfg"
vtick
VIGIL_FAULT=worker.after_spool vv run ok > /dev/null 2>&1
check 'a worker died before its final state: events, a token, and a state that says running' '1 1 running' "$(vevents ok) $(vheld ok token) $(vstatus ok)"
vrefuse '*/jobs/ok.state'
vtick
check 'the outcome cannot be written: it is said' 1 "$(vsaid 'job ok: run .*: its outcome (finished) could not be written')"
check 'and nothing is said of an outcome that is not recorded' 0 "$(vsaid 'job ok: run .* finished')"
check 'its events are kept: the only record of how it ended' 1 "$(vevents ok)"
check 'and its token' 1 "$(vheld ok token)"
check 'jobs.log says the job is held, and why' yes "$(grep -q '^  ok: run .* is over, but its outcome could not be written' "$vjobs" && echo yes || echo no)"
vtick
check 'the next tick finds the same, and says it again' 2 "$(vsaid 'job ok: run .*: its outcome (finished) could not be written')"
vallow
vtick
check 'once it can be written, the run is recorded as it ended' succeeded "$(vstatus ok)"
check 'said once' 1 "$(vsaid 'job ok: run .* finished (succeeded), reconciled from its spool file')"
check 'its token goes' 0 "$(vheld ok token)"
check 'and its events, as they do with no backend' 0 "$(vevents ok)"
check 'the job is no longer held' no "$(grep -q 'its outcome could not be written' "$vjobs" && echo yes || echo no)"

printf 'A worker that cannot write its own final state (backlog 82)\n'
# The job itself makes its state file unwritable, so the write that fails
# is its worker's last one. The worker lets go of its token all the same:
# the state still says running, under that run id, and that is what keeps
# the events until the supervisor has concluded the run from them.
vnew 1s
cat > "$vroot/scripts/ok.sh" <<EOF
printf '%s\n' '*/jobs/ok.state' > "$vfail"
echo "metric ok 1"
EOF
printf '\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 1h\n' >> "$vcfg"
vtick
vv run ok > /dev/null 2>&1
check 'the worker could not write how its run ended, and let go of its token' 'running 0 1' "$(vstatus ok) $(vheld ok token) $(vevents ok)"
vtick
check 'no backend: its events are kept though its token is gone' 1 "$(vevents ok)"
vallow
vtick
check 'and the run is recorded as it ended, not as crashed' succeeded "$(vstatus ok)"
# The same with a backend: a sender must not take the events either.
vnew 1s
cat > "$vroot/scripts/ok.sh" <<EOF
printf '%s\n' '*/jobs/ok.state' > "$vfail"
echo "metric ok 1"
EOF
printf '\n[backend.file]\npath = metrics/vigil.prom\n\n[job.ok]\nfile = scripts/ok.sh\nrun_every = 1h\n' >> "$vcfg"
vtick
vsender_done
vv run ok > /dev/null 2>&1
vtick
vsender_done
check 'a backend: a sender leaves the events of a run that is not concluded' 1 "$(vevents ok)"
vallow
vtick
vsender_done
check 'the run is recorded as it ended' succeeded "$(vstatus ok)"
i=0; while [ "$(vevents ok)" -gt 0 ] && [ "$i" -lt 10 ]; do vtick; vsender_done; i=$((i + 1)); done
check 'and its events are then delivered' yes "$(grep -q '^ok' "$vroot/metrics/vigil.prom" 2> /dev/null && [ "$(vevents ok)" -eq 0 ] && echo yes || echo no)"

printf 'A crashed run whose outcome cannot be written is counted once (backlog 82)\n'
vnew 1s
printf 'exit 0\n' > "$vroot/scripts/ok.sh"
printf '\n[job.x]\nfile = scripts/ok.sh\nrun_every = 1h\n' >> "$vcfg"
vtick
VIGIL_FAULT=worker.after_claim vv run x > /dev/null 2>&1
vrefuse '*/jobs/x.state'
vtick; vtick
check 'not written: nothing is said of a crash yet' 0 "$(vsaid 'job x: run .* crashed')"
check 'and its token stays' 1 "$(vheld x token)"
vallow
vtick; vtick
check 'written: recorded crashed' crashed "$(vstatus x)"
check 'and said once' 1 "$(vsaid 'job x: run .* crashed')"

printf 'Two launchers of one job (backlog 82)\n'
# vigil run looked for a run of the job, then launched: of six started
# together, several ran at once. Each launcher now writes its launch
# record, then looks, and gives way to another it sees. The job marks a
# run that finds another in progress.
vnew 1s
cat > "$vroot/scripts/slow.sh" <<EOF
mkdir "$vroot/running" 2> /dev/null || echo overlap >> "$vroot/marks"
echo s >> "$vroot/marks"
sleep 4
rmdir "$vroot/running" 2> /dev/null
EOF
printf '\n[job.slow]\nfile = scripts/slow.sh\nrun_every = 1h\n' >> "$vcfg"
vtick
pids=''
for i in 1 2 3 4 5 6; do
    vv run slow > "$vroot/run.$i.out" 2>&1 &
    pids="$pids $!"
done
# shellcheck disable=SC2086
wait $pids
vran=$(grep -cx s "$vroot/marks" 2> /dev/null)
check 'six vigil run of one job at once: never two runs together' 0 "$(grep -cx overlap "$vroot/marks" 2> /dev/null)"
check 'and one of them runs' yes "$([ "${vran:-0}" -ge 1 ] && echo yes || echo no)"
check 'the others say so, and start nothing' "$((6 - ${vran:-0}))" "$(cat "$vroot"/run.*.out | grep -c 'not starting')"
check 'nothing is left behind' 0 "$(ls "$vroot/state/locks" | grep -c '^slow\.')"
# The supervisor looks too. Here a run started by hand is in progress, and
# beside it lies a launch record that was never claimed. The tick accounts
# for the record (it abandons it), finds the job free, and comes to start
# it: its look, after writing its own launch record, finds the token.
vnew 1s
cat > "$vroot/scripts/slow.sh" <<EOF
echo s >> "$vroot/marks"
sleep 8
EOF
printf '\n[job.slow]\nfile = scripts/slow.sh\nrun_every = 2s\n' >> "$vcfg"
vtick
vv run slow > /dev/null 2>&1 &
vrun=$!
i=0; while [ "$(vheld slow token)" -lt 1 ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
printf '[launch]\njob           = slow\nrun_id        = 20200101T000000Z-1\nlaunch_epoch  = 1577836800\n' > "$vroot/state/locks/slow.20200101T000000Z-1.launch"
sleep 2; vtick
check 'the launch never claimed is abandoned' 1 "$(vsaid 'job slow: launch 20200101T000000Z-1 abandoned')"
check 'the supervisor starts no run beside the one in progress' 0 "$(vstarted slow)"
check 'and says it gave way' 1 "$(vsaid 'job slow: not started: another run of it')"
check 'its own launch record is gone' 0 "$(vheld slow launch)"
wait "$vrun"
check 'one run of the job, not two' 1 "$(grep -cx s "$vroot/marks" 2> /dev/null)"

printf 'Waiting for a first fetch, the spool is still bounded (backlog 82)\n'
# No sender runs until the first fetch, and only a sender applied max_age:
# the supervisor's own events, one file a tick, had nothing to bound them.
vnew 1s
printf '\n[spool]\nmax_age = 1h\n' >> "$vcfg"
vtick
: > "$vroot/state/config.fetched"
printf '\n[source.extra]\ntype = local\npath = %s/nowhere\n\n[job.fromsource]\nsource = extra\nfile = check.sh\nrun_every = 1h\n' "$vroot" >> "$vcfg"
e=$(date '+%s')
printf '' > "$vroot/spool/incoming/$((e - 7200))-vigil_supervisor.events"
printf '' > "$vroot/spool/incoming/$((e - 1800))-vigil_supervisor.events"
vtick
check 'waiting for the first fetch' yes "$(grep -qx '  waiting for the first fetch' "$vjobs" && echo yes || echo no)"
check 'no sender is started' no "$(vsender)"
check 'events older than max_age are dropped by the supervisor' 0 "$(ls "$vroot/spool/incoming" | grep -c "^$((e - 7200))-")"
check 'younger ones are kept' 1 "$(ls "$vroot/spool/incoming" | grep -c "^$((e - 1800))-")"
check 'and it is said' 1 "$(vsaid 'waiting for the first fetch: events older than max_age')"
sed -i.bak 's/^max_age = 1h$/max_age = 0s/' "$vcfg" && rm -f "$vcfg.bak"
printf '' > "$vroot/spool/incoming/$((e - 7400))-vigil_supervisor.events"
vtick
check 'max_age = 0s: nothing is too old' 1 "$(ls "$vroot/spool/incoming" | grep -c "^$((e - 7400))-")"

# --- What fixing those found (backlog 83) ----------------------------------
printf 'A run is not replaced while its record cannot be written (backlog 83)\n'
# Under on_uncertain = replace a run is started beside an uncertain one, and
# takes the job's state file: from then on the recovery record is all that
# tells the uncertain run from the job's latest. So nothing is started
# beside a run whose record could not be written (21). x's run is alive (a
# process holds its token) and past its deadline, with a job process that is
# not provably its own.
vnew 1s
printf 'sleep 1\n' > "$vroot/scripts/quick.sh"
printf '\n[job.x]\nfile = scripts/quick.sh\nrun_every = 2s\non_uncertain = replace\n' >> "$vcfg"
mkdir -p "$vroot/state/jobs" "$vroot/state/locks"
vboot=$(. "$repo/app/lib/posix/config.sh"; . "$repo/app/lib/posix/worker.sh"; _vigil_wk_boot_id; printf '%s' "$_vw_boot")
sleep 300 &
vunrelated=$!
xrid=20260101T000000Z-9-x
: > "$vroot/state/locks/x.$xrid.token"
( exec 9< "$vroot/state/locks/x.$xrid.token"; exec sleep 300 ) &
vholder=$!
printf '[state]\nschema_version = 1\njob = x\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = %s\ndeadline_epoch = 1\njob_pid = %s\njob_name = sleep\n' \
    "$xrid" "$vboot" "$(date '+%s')" "$vunrelated" > "$vroot/state/jobs/x.state"
vrefuse '*/recovery/x.recovery'
vtick; sleep 3; vtick; sleep 3; vtick
check 'a recovery record that cannot be written: it is said' yes "$([ "$(vsaid 'job x: its recovery record could not be written')" -ge 1 ] && echo yes || echo no)"
check 'and no run is started beside the uncertain one' 0 "$(vstarted x)"
check 'the job is held, and listed as uncertain' yes "$(grep -q '^  x: past max_runtime' "$vjobs" && echo yes || echo no)"
vallow
sleep 3; vtick; sleep 3; vtick
check 'once it can be written, a run is started beside it' yes "$([ "$(vsaid 'job x: run .* started beside an uncertain run')" -ge 1 ] && echo yes || echo no)"
check 'and the record names the uncertain run' "$xrid" "$(state_value "$vroot/state/recovery/x.recovery" run_id)"
# The run started beside it is detached, and still writing to the root: the
# next block's vnew would race it, and keep its recovery record. So it ends
# first.
i=0
while [ "$i" -lt 40 ] && { [ "$(state_value "$vroot/state/jobs/x.state" run_id)" = "$xrid" ] || [ "$(vstatus x)" = running ] || ls "$vroot/state/locks" 2> /dev/null | grep -q '^x\..*\.launch$'; }; do sleep 0.5; i=$((i + 1)); done
kill "$vholder" "$vunrelated" 2> /dev/null
wait "$vholder" "$vunrelated" 2> /dev/null

printf 'Beside an uncertain run, a run started by hand is seen (8)\n'
# Under on_uncertain = replace the supervisor passes over the uncertain
# run's token, which is there on purpose, and only its: a run vigil run
# started after the tick looked at the job has a token too, and the slot's
# run gives way to it. Before 1.5.18 every token was passed over then, and
# the two ran side by side (Vigil-Lean, Launch.lean). x's uncertain run is
# set up as above, its record refused until a slot of x is due. Then a tick
# pauses before x's launch record (launch.before_record), and a second
# token, held, appears meanwhile: the run by hand.
vnew 1s
printf 'sleep 1\n' > "$vroot/scripts/quick.sh"
printf '\n[job.x]\nfile = scripts/quick.sh\nrun_every = 2s\non_uncertain = replace\n' >> "$vcfg"
mkdir -p "$vroot/state/jobs" "$vroot/state/locks"
sleep 300 &
vunrelated=$!
xrid=20260101T000000Z-9-x
: > "$vroot/state/locks/x.$xrid.token"
( exec 9< "$vroot/state/locks/x.$xrid.token"; exec sleep 300 ) &
vholder=$!
printf '[state]\nschema_version = 1\njob = x\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = %s\ndeadline_epoch = 1\njob_pid = %s\njob_name = sleep\n' \
    "$xrid" "$vboot" "$(date '+%s')" "$vunrelated" > "$vroot/state/jobs/x.state"
vrefuse '*/recovery/x.recovery'
vtick; sleep 3; vtick
vallow
sleep 3
VIGIL_FAULT=launch.before_record VIGIL_FAULT_SLEEP=6 vv supervise --once > /dev/null 2>&1 &
vtk=$!
# Until the tick has looked at x: its recovery record is written then.
i=0
while [ "$i" -lt 100 ] && [ ! -f "$vroot/state/recovery/x.recovery" ]; do sleep 0.2; i=$((i + 1)); done
hrid=20260101T000001Z-8
: > "$vroot/state/locks/x.$hrid.token"
( exec 9< "$vroot/state/locks/x.$hrid.token"; exec sleep 300 ) &
vhand=$!
wait "$vtk"
check 'beside an uncertain run: the run by hand is seen, and the slot gives way' yes "$([ "$(vsaid 'job x: not started: another run of it is being started')" -ge 1 ] && echo yes || echo no)"
check 'beside an uncertain run: nothing is started beside the run by hand' 0 "$(vstarted x)"
kill "$vholder" "$vhand" "$vunrelated" 2> /dev/null
wait "$vholder" "$vhand" "$vunrelated" 2> /dev/null

unset VIGIL_TEST_WRITE_FAIL
rm -f "$vfail"


printf 'A reader of the lock file is not another supervisor (backlog 83)\n'
# A supervisor that starts looks for another process that has
# state/supervisor.lock open (12.4). A program that reads the file has it
# open too, for a moment: an indexer, a backup, a virus scanner. Spotlight
# does when the file is new, and a supervisor starting at that moment took
# it for another supervisor, and exited. Only a process that has the lock
# open for writing, as a supervisor does, holds it.
vnew 1s
vtick
( exec 7< "$vroot/state/supervisor.lock"; exec sleep 60 ) &
vreader=$!
sleep 1
check 'the lock file is there, and a process is reading it' yes "$([ -f "$vroot/state/supervisor.lock" ] && kill -0 "$vreader" 2> /dev/null && echo yes || echo no)"
vv supervise --once > "$vroot/once.err" 2>&1
check 'a supervisor starts all the same' 0 "$?"
check 'and does not take the reader for another supervisor' 0 "$(grep -c 'another supervisor owns' "$vroot/once.err")"
kill "$vreader" 2> /dev/null
wait "$vreader" 2> /dev/null
( exec 7>> "$vroot/state/supervisor.lock"; exec sleep 60 ) &
vwriter=$!
sleep 1
vv supervise --once > "$vroot/once.err" 2>&1
check 'a process that has the lock open for writing is taken for one' 1 "$?"
check 'and it is said' 1 "$(grep -c 'another supervisor owns' "$vroot/once.err")"
kill "$vwriter" 2> /dev/null
wait "$vwriter" 2> /dev/null
sleep 1
vv supervise --once > "$vroot/once.err" 2>&1
check 'once it has gone, a supervisor starts again' 0 "$?"

# --- What fixing those found in its turn (backlog 84) ----------------------
printf 'Two ticks in one second: the events of the first are not written over (backlog 84)\n'
# The supervisor's events for a tick are in a file named by the tick's
# second (4.5). A supervisor that stops and one that starts can tick in the
# same second (a restart, a reload after an update, vigil supervise --once
# twice), and the second wrote its file over the first's where no sender had
# taken it yet: that tick's counts, and the zeros that lower a gauge, which
# are sent once, were lost. Here the name of every second of the next two
# minutes is taken, as a tick in that second leaves it, so the tick below
# finds its own taken whichever second it is in. The root waits for its
# first fetch: the supervisor writes its events and starts no sender (16.5),
# so the spool stays as the ticks leave it. The tick starts a fetcher, whose
# source is not there: its own events, a failure counted, are named by its
# second in the same way, and that name is taken too.
# Twice: with the names taken in incoming/, where a tick leaves its file,
# and then further on, where a sender has put it and a backend that is down
# has not taken it yet (the supervisor's in a backend's queue, the fetcher's
# in fanout/). A file written under such a name would be put over the one
# queued by the next sender.
for place in incoming queued; do
    vnew 1s
    vtick
    : > "$vroot/state/config.fetched"
    printf '\n[source.extra]\ntype = local\npath = %s/nowhere\n\n[job.fromsource]\nsource = extra\nfile = check.sh\nrun_every = 1h\n' "$vroot" >> "$vcfg"
    vin=$vroot/spool/incoming
    mkdir -p "$vin" "$vroot/spool/fanout" "$vroot/spool/backends/gone"
    if [ "$place" = incoming ]; then
        vsup=$vin
        vfet=$vin
    else
        vsup=$vroot/spool/backends/gone
        vfet=$vroot/spool/fanout
    fi
    e=$(date '+%s')
    s=$e
    while [ "$s" -le $((e + 120)) ]; do
        printf '%s vigil.heartbeat 1 gauge instance=v\n' "$s" > "$vsup/$s-vigil_supervisor.events"
        printf '%s vigil.heartbeat 1 gauge instance=v\n' "$s" > "$vfet/$s-vigil_fetch.events"
        s=$((s + 1))
    done
    vtick
    # The fetcher the tick started has ended.
    i=0; while ls "$vroot/state/locks" 2> /dev/null | grep -q '^vigil_fetch\.' && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
    check "$place: waiting for the first fetch, and no sender" 'yes no' "$(grep -qx '  waiting for the first fetch' "$vjobs" && echo yes || echo no) $(vsender)"
    for who in vigil_supervisor vigil_fetch; do
        if [ "$who" = vigil_supervisor ]; then was=$vsup; else was=$vfet; fi
        whole=0
        s=$e
        while [ "$s" -le $((e + 120)) ]; do
            [ "$(cat "$was/$s-$who.events" 2> /dev/null)" = "$s vigil.heartbeat 1 gauge instance=v" ] && whole=$((whole + 1))
            s=$((s + 1))
        done
        check "$place, $who: every file that was there is as it was" 121 "$whole"
        # Its own: the one file of that name in incoming/ whose second is
        # none of those taken.
        own=$(ls "$vin" | grep -- "-$who\.events\$" | while IFS= read -r f; do
            s=${f%%-*}
            if [ "$s" -lt "$e" ] || [ "$s" -gt $((e + 120)) ]; then printf '%s\n' "$f"; fi
        done)
        check "$place, $who: it wrote a file of its own, under a name that was free" 1 "$(printf '%s\n' "$own" | grep -c .)"
        # Its events carry the second it is named by, as those of every file
        # in the spool do (backlog 85). They carried the second of the tick,
        # of which the files before it had spoken already: a store that
        # keeps one value for a series at one time kept theirs.
        s=$(cut -d' ' -f1 "$vin/$own" 2> /dev/null | sort -u | tr '\n' ' ')
        check "$place, $who: and its events carry the second it is named by" yes "$([ -n "$own" ] && [ "$s" = "${own%%-*} " ] && echo yes || echo no)"
    done
done

# --- What fixing those found once more (backlog 85) --------------------------
printf "A file of Vigil's own named by a later second: its events carry that second (backlog 85)\n"
# The stamping by itself (4.5): the events of the second the file was made
# in are given the second it is named by, and no other line is touched.
vnew 1s
mkdir -p "$vroot/spool/incoming"
: > "$vroot/spool/incoming/100-vigil_logs.events"
u=$(
    . "$repo/app/lib/posix/config.sh"
    . "$repo/app/lib/posix/worker.sh"
    _vigil_wk_own "$vroot/spool/incoming" 100 vigil_logs
    printf '100 a 1 gauge x=1\n99 b 2 gauge x=1\n100 c 3 count x=1\n' > "$_vw_own.tmp"
    _vigil_wk_own_stamp "$_vw_own.tmp" 100 2> /dev/null
    printf '%s|%s' "${_vw_own##*/}" "$(tr '\n' ';' < "$_vw_own.tmp")"
    _vigil_wk_own "$vroot/spool/incoming" 100 vigil_fetch
    printf '100 a 1 gauge x=1\n' > "$_vw_own.tmp"
    _vigil_wk_own_stamp "$_vw_own.tmp" 100 2> /dev/null
    printf '|%s|%s' "${_vw_own##*/}" "$(tr '\n' ';' < "$_vw_own.tmp")"
)
check "its events of the second it was made in carry the name's, and no other does; a file named by its own second is as it was made" \
    '101-vigil_logs.events|101 a 1 gauge x=1;99 b 2 gauge x=1;101 c 3 count x=1;|100-vigil_fetch.events|100 a 1 gauge x=1;' "$u"

printf 'A job that leaves a program running keeps neither its run nor its job (backlog 85)\n'
# A job that starts a program and leaves it running (&, a service started
# by hand) gives it what it had itself: its output and the run's token. The
# run is the job's own process all the same: it is recorded when that ends,
# the job is due again beside the program, the program is left alone, its
# output too, and nothing is uncertain or times out, though the job has a
# max_runtime that the program outlives. So it has always been here, where
# the job's output is two files and the token is deleted while the program
# still has it open; on Windows it was not (Supervise.ps1). The job leaves a
# program the first time it runs, and is due every two seconds, with a
# max_runtime of four. The program writes a line to its output every second
# and then notes that it has, until stay.stop appears, five minutes at
# most; it stops at a line it cannot write.
vnew 1s
printf '\n[job.leaver]\nfile        = scripts/leave.sh\nrun_every   = 2s\nmax_runtime = 4s\n' >> "$vcfg"
cat > "$vroot/scripts/leave.sh" <<'EOF'
echo "metric ran 1"
d=$(dirname "$0")
[ -e "$d/left.once" ] && exit 0
echo "$VIGIL_RUN_ID" > "$d/left.once"
sh "$d/stay.sh" &
EOF
cat > "$vroot/scripts/stay.sh" <<'EOF'
d=$(dirname "$0")
n=0
while [ ! -e "$d/stay.stop" ] && [ "$n" -lt 300 ]; do
    n=$((n + 1))
    echo "still here $n" || exit 1
    echo "$n" > "$d/stay.wrote"
    sleep 1
done
EOF
# How many lines the program has written to its output so far: what its
# note says, 0 while there is none.
vwrote() {
    local n
    n=$(cat "$vroot/scripts/stay.wrote" 2> /dev/null)
    echo "${n:-0}"
}
# Waits, 20 seconds at most, for it to have written more than $1 lines;
# prints how many it has.
vwait_wrote() {
    local i=0
    while [ "$(vwrote)" -le "$1" ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
    vwrote
}
vlast() { state_value "$vroot/state/jobs/leaver.state" run_id; }
i=0; while [ ! -s "$vroot/scripts/left.once" ] && [ "$i" -lt 40 ]; do vtick; sleep 1; i=$((i + 1)); done
x1=$(cat "$vroot/scripts/left.once" 2> /dev/null)
i=0; while ! grep -q "$x1 run end " "$vroot"/logs/jobs/leaver/2*.log 2> /dev/null && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
w1=$(vwait_wrote 0)
check "left running: the first run is recorded when its own process ends, and the program writes on" '1 yes' \
    "$(cat "$vroot"/logs/jobs/leaver/2*.log 2> /dev/null | grep -c "$x1 run end succeeded in [0-9]s") $([ "$w1" -ge 1 ] && [ "$(vwait_wrote "$w1")" -gt "$w1" ] && echo yes || echo no)"
# Until a later run has been recorded, and the first run's max_runtime is
# well behind: what is seen then is kept, since the job runs on.
past=$(($(date '+%s') + 6))
seen=''
i=0
while [ "$i" -lt 40 ]; do
    r=$(vlast)
    s=$(vstatus leaver)
    if [ -n "$r" ] && [ "$r" != "$x1" ] && [ "$s" = succeeded ]; then seen="yes $s"; fi
    if [ -n "$seen" ] && [ "$(date '+%s')" -ge "$past" ]; then break; fi
    vtick
    sleep 1
    i=$((i + 1))
done
check "left running: the job runs again beside it" 'yes succeeded' "$seen"
w2=$(vwrote)
check "left running: past its max_runtime nothing is uncertain and nothing has timed out, and the program writes on" '0 0 0 yes' \
    "$(vlog | grep -c ' is uncertain ') $(ls "$vroot/state/recovery" 2> /dev/null | grep -c .) $(vlog | grep -c 'passed max_runtime') $([ "$(vwait_wrote "$w2")" -gt "$w2" ] && echo yes || echo no)"
check "left running: no lock of the first run is left for as long as the program lives" 0 "$(ls "$vroot/state/locks" 2> /dev/null | grep -c "^leaver\.$x1\.")"
# The program ends by itself at its next look for this file.
: > "$vroot/scripts/stay.stop"
sleep 2

# Let a sender started by the last tick finish before cleaning up.
sleep 3
rm -rf "$root" "$vroot"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
