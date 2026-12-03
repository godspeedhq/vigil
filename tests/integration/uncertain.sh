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
# Integration test: uncertain runs (SPECIFICATION.md 11.4, 11.5; fault
# injection 22.4 cases 10, 11, 12, 18, 19, and 35 to 38) on Linux and macOS.
#
# Each of three jobs gets a run that is alive (a process holds its run
# token) and past its deadline, but whose recorded job process is an
# unrelated one: ownership cannot be proven, so nothing may be killed.
# The jobs differ only in on_uncertain:
#   w  wait     held while uncertain; released when the evidence clears
#   r  replace  scheduling goes on, posting possible_duplicates
#   m  manual   still held after the evidence clears, until vigil resolve
# Five more, all replace and in a root of their own, show what follows the
# first run started beside an uncertain one (backlog 83):
#   k  the job goes on, each run a possible duplicate, until the uncertain
#      run's process has gone
#   o  the operator resolves a run that was replaced
#   d  a second run becomes uncertain while the first still is: held
#   l  the run started beside it has not written its state yet
#   g  a real run, its worker alive, is replaced, and ends by itself
# Every tick is a fresh supervisor process, so holds must survive restarts.
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-unc.$$
pass=0
fail=0
pids=''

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
    sed -n "s/^$2 *= \{0,1\}//p" "$1" 2>/dev/null
}

vigil() {
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

tick() {
    local i=0
    vigil supervise --once >> "$root/once.out" 2>&1
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_sender\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge 120 ] && break
        sleep 0.5
    done
}

prom() {
    grep "^$1[{ ]" "$root/metrics/vigil.prom" 2>/dev/null | head -n 1 | sed 's/.* //'
}

section() {
    sed -n "/^$1\$/,/^\$/p" "$root/logs/supervisor/jobs.log"
}

printf 'bash %s\n' "$BASH_VERSION"
mkdir -p "$root/config" "$root/scripts" "$root/state/jobs" "$root/state/locks"
root=$(cd "$root" && pwd)

printf 'sleep 1\n' > "$root/scripts/quick.sh"
cat > "$root/config/vigil.config" <<'EOF'
[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.w]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = wait

[job.r]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = replace

[job.m]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = manual

[job.v]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = wait
EOF

# This system's boot id, as Vigil computes it.
for lib in config worker; do . "$repo/app/lib/posix/$lib.sh"; done
_vigil_wk_boot_id
boot=$_vw_boot

# An unrelated process: the recorded "job process" of every fake run. It
# must never be killed.
sleep 900 &
unrelated=$!
pids="$pids $unrelated"

now=$(date '+%s')
# A run of job $1 under run id $2 that is alive and past its deadline, with
# a job process that is not provably its own: a token, held open by a
# stand-in worker (its pid in $holder), and a state file when $3 is state.
fake_run() {
    : > "$root/state/locks/$1.$2.token"
    ( exec 9< "$root/state/locks/$1.$2.token"; exec sleep 900 ) &
    holder=$!
    pids="$pids $holder"
    [ "${3-}" = state ] || return 0
    printf '[state]\nschema_version = 1\njob = %s\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = %s\ndeadline_epoch = 1\njob_pid = %s\njob_name = sleep\n' \
        "$1" "$2" "$boot" "$now" "$unrelated" > "$root/state/jobs/$1.state"
}
# The recovery record of run $2 of job $1, uncertain under replace.
replaced_record() {
    mkdir -p "$root/state/recovery"
    printf '[recovery]\njob          = %s\nrun_id       = %s\nconclusion   = uncertain\nreason       = %s\nfirst_seen   = %s\nlast_checked = %s\npolicy       = replace\nresolved_by  =\nresolved_at  =\n' \
        "$1" "$2" "past max_runtime, but its job process cannot be proven to be the run's" "$now" "$now" > "$root/state/recovery/$1.recovery"
}
for j in w r m v; do
    fake_run "$j" "20260101T000000Z-9-$j" state
    eval "holder_$j=\$holder"
done

tick
sleep 3
tick

for j in w r m; do
    check "$j: recovery record written" uncertain "$(state_value "$root/state/recovery/$j.recovery" conclusion)"
    check "$j: listed as uncertain" yes "$(section UNCERTAIN | grep "  $j: past max_runtime, but its job process cannot be proven" > /dev/null && echo yes || echo no)"
done
check "w: policy recorded" wait "$(state_value "$root/state/recovery/w.recovery" policy)"
check "unrelated process never killed" yes "$(kill -0 "$unrelated" 2>/dev/null && echo yes || echo no)"
check "w: held, no new run" "" "$(ls "$root/state/locks" | grep '^w\.' | grep -v 20260101T000000Z-9-w)"
check "m: held, no new run" "" "$(ls "$root/state/locks" | grep '^m\.' | grep -v 20260101T000000Z-9-m)"
check "r: replaced, a new run started" yes "$(grep 'job r: run .* started beside an uncertain run' "$root/logs/supervisor/"*-*.log > /dev/null && echo yes || echo no)"
tick
check "uncertain gauge delivered" 1 "$(prom w_uncertain)"
check "possible duplicates counted" yes "$([ -n "$(prom r_possible_duplicates_total)" ] && echo yes || echo no)"
check "resolve refuses a job that is not held" 1 "$(vigil resolve nosuch > /dev/null 2>&1; echo $?)"

# Reported every tick (11.4), not once: jobs.log lists it and the gauge is
# posted at each, while the log says so only when it first became uncertain.
listed=0
for n in 1 2 3; do
    tick
    section UNCERTAIN | grep -q '  v: past max_runtime' && listed=$((listed + 1))
done
check "v: listed as uncertain at every tick" 3 "$listed"
check "v: still posted as uncertain" 1 "$(prom v_uncertain)"
check "v: logged once, when it became uncertain" 1 "$(cat "$root/logs/supervisor/"*-*.log | grep -c 'job v: run 20260101T000000Z-9-v is uncertain')"

# vigil resolve on a run still uncertain: the operator's word concludes it.
# Its stand-in worker still holds the token, and nothing is killed.
check "v: resolve while still uncertain" 0 "$(vigil resolve v > /dev/null 2>&1; echo $?)"
tick
# Released at once, v may already have run again: its conclusion is in the log.
check "v: concluded, resolved by the operator" 1 "$(cat "$root/logs/supervisor/"*-*.log | grep -c "job v: uncertain run 20260101T000000Z-9-v concluded, resolved by $(id -un)")"
check "v: as crashed" 1 "$(cat "$root/logs/supervisor/"*-*.log | grep -c 'job v: run 20260101T000000Z-9-v crashed')"
check "v: released, record gone" "" "$(ls "$root/state/recovery" | grep '^v\.')"
check "v: its worker never killed" yes "$(eval "kill -0 \$holder_v" 2>/dev/null && echo yes || echo no)"
check "v: nor the unrelated process" yes "$(kill -0 "$unrelated" 2>/dev/null && echo yes || echo no)"
eval "kill \$holder_v"
# Its worker lets go at last: the run was concluded already, so it is not
# concluded again, and the job's state stays its later runs'.
sleep 1
tick
tick
# Two ticks can both come before v's next slot (2s apart) on a fast
# machine: ticked until a later run has written its state, 10 at most.
i=0
while state_value "$root/state/jobs/v.state" run_id | grep -q '9-v' && [ "$i" -lt 10 ]; do sleep 1; tick; i=$((i + 1)); done
check "v: concluded once, not again when its worker lets go" 1 "$(cat "$root/logs/supervisor/"*-*.log | grep -c 'job v: run 20260101T000000Z-9-v crashed')"
check "v: its state is a later run's" no "$(state_value "$root/state/jobs/v.state" run_id | grep -q '9-v' && echo yes || echo no)"

# The evidence clears: the stand-in workers exit, releasing their tokens.
eval "kill \$holder_w \$holder_m"
sleep 1
tick
# Released at once, w may already have run again: its conclusion is in the log.
check "w: concluded crashed" yes "$(grep 'job w: run 20260101T000000Z-9-w crashed' "$root/logs/supervisor/"*-*.log > /dev/null && echo yes || echo no)"
check "w: released, record gone" "" "$(ls "$root/state/recovery" | grep '^w\.')"
check "m: concluded crashed" crashed "$(state_value "$root/state/jobs/m.state" status)"
check "m: still held after the evidence cleared" crashed "$(state_value "$root/state/recovery/m.recovery" conclusion)"
check "m: listed as held until resolved" yes "$(section UNCERTAIN | grep '  m: run .* crashed; held until vigil resolve' > /dev/null && echo yes || echo no)"
tick
check "m: held across another restart" yes "$([ -f "$root/state/recovery/m.recovery" ] && echo yes || echo no)"

check "resolve succeeds for a held job" 0 "$(vigil resolve m > /dev/null 2>&1; echo $?)"
tick
check "m: released after resolve" "" "$(ls "$root/state/recovery" | grep '^m\.')"
check "release logged with who resolved it" yes "$(grep "job m: hold on run 20260101T000000Z-9-m released, resolved by" "$root/logs/supervisor/"*-*.log > /dev/null && echo yes || echo no)"
check "unrelated process still never killed" yes "$(kill -0 "$unrelated" 2>/dev/null && echo yes || echo no)"

# --- What follows the first run started beside an uncertain one (backlog 83)
# on_uncertain = replace goes on replacing (11.4). The run started beside an
# uncertain one takes the job's state file, and the uncertain run is
# accounted for apart from then on, by its token and its record: listed and
# posted at every tick, each later run a possible duplicate, until its
# process has gone or vigil resolve says it is over. Five jobs, all replace,
# in a root of their own.
root1=$root
root=$root1.2
# A sender at every tick with anything in the spool (22.4.8), so that what a
# check reads in the file backend is what the last tick left.
export VIGIL_TEST_SENDER_BATCH=0
mkdir -p "$root/config" "$root/scripts" "$root/state/jobs" "$root/state/locks"
printf 'sleep 1\n' > "$root/scripts/quick.sh"
# g's script: its first run takes half a minute, and the ones after it a
# second. Long enough for a slow machine to tick twice while it runs.
printf 'if [ -e "%s/g.first" ]; then sleep 1; exit 0; fi\n: > "%s/g.first"\nsleep 30\necho "metric first 1"\n' "$root" "$root" > "$root/scripts/first.sh"
cat > "$root/config/vigil.config" <<'EOF'
[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.k]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = replace

[job.o]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = replace

[job.d]
file         = scripts/quick.sh
run_every    = 2s
on_uncertain = replace

[job.l]
file         = scripts/quick.sh
run_every    = 3650d
on_uncertain = replace

[job.g]
file         = scripts/first.sh
run_every    = 2s
on_uncertain = replace
EOF
logs() { cat "$root/logs/supervisor/"*-*.log 2>/dev/null; }
beside() { logs | grep -c "job $1: run .* started beside an uncertain run"; }
started() { logs | grep -c "job $1: run .* started\$"; }
now=$(date '+%s')
for j in k o; do
    fake_run "$j" "20260101T000000Z-9-$j" state
    eval "holder_$j=\$holder"
done
# d: an uncertain run that was replaced already (its record, and its token
# still held), and the run started beside it, uncertain too: the state file
# is that one's.
d1=20260101T000000Z-9-d
d2=20260102T000000Z-9-d
fake_run d "$d1"
holder_d1=$holder
fake_run d "$d2" state
holder_d2=$holder
replaced_record d "$d1"

tick
sleep 3
tick

# g: a real run, whose worker lives. Once it is under way its state is made
# to say it is past its deadline, with a job process that is not provably
# its own, as a probe that fails would have it. So it is taken for
# uncertain and replaced, while its worker goes on, to end it itself.
i=0
while [ -z "$(state_value "$root/state/jobs/g.state" job_pid)" ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
g1=$(state_value "$root/state/jobs/g.state" run_id)
sed "s/^deadline_epoch .*/deadline_epoch = 1/; s/^job_pid .*/job_pid = $unrelated/" "$root/state/jobs/g.state" > "$root/g.state.new" &&
    mv -f "$root/g.state.new" "$root/state/jobs/g.state"

# k and o are replaced at each slot from here on: ticked until k has been
# twice, and a run beside it has ended and been delivered; twenty times at
# most.
i=0
while { [ "$(beside k)" -lt 2 ] || [ "$(beside o)" -lt 1 ] || [ -z "$(prom k_runs_total)" ]; } && [ "$i" -lt 20 ]; do sleep 1; tick; i=$((i + 1)); done
check "k: runs go on beside the uncertain one" yes "$([ "$(beside k)" -ge 2 ] && echo yes || echo no)"
check "k: still listed as uncertain" yes "$(section UNCERTAIN | grep '  k: past max_runtime, but its job process cannot be proven' > /dev/null && echo yes || echo no)"
check "k: its record is kept" 20260101T000000Z-9-k "$(state_value "$root/state/recovery/k.recovery" run_id)"
check "k: still posted as uncertain" 1 "$(prom k_uncertain)"
check "k: the runs beside it are delivered" yes "$([ -n "$(prom k_runs_total)" ] && echo yes || echo no)"
first=$(logs | sed -n 's/.* job k: run \([^ ]*\) started beside an uncertain run.*/\1/p' | head -n 1)
check "k: the first of them is concluded like any run, its token gone" no "$([ -e "$root/state/locks/k.$first.token" ] && echo yes || echo no)"
check "k: never two beside it at once" yes "$([ "$(ls "$root/state/locks" | grep '^k\..*\.token$' | grep -vc 9-k)" -le 1 ] && echo yes || echo no)"
check "k: the uncertain run's process never killed" yes "$(eval "kill -0 \$holder_k" 2>/dev/null && echo yes || echo no)"

# Its process goes at last: the uncertain run is concluded, once, without
# the state file, which is a later run's by now.
eval "kill \$holder_k"
sleep 1
tick
check "k: concluded once its process has gone" 1 "$(logs | grep -c 'job k: run 20260101T000000Z-9-k crashed')"
check "k: the job's state stays its later run's" no "$(state_value "$root/state/jobs/k.state" run_id | grep -q '9-k' && echo yes || echo no)"
check "k: released, record gone" "" "$(ls "$root/state/recovery" | grep '^k\.')"
check "k: its token gone" "" "$(ls "$root/state/locks" | grep '^k\.20260101T000000Z-9-k\.')"
n=$(beside k)
s=$(started k)
sleep 3
tick
tick
check "k: the job runs on" yes "$([ "$(started k)" -gt "$s" ] && echo yes || echo no)"
check "k: and its runs are no longer possible duplicates" "$n" "$(beside k)"
check "k: no longer listed as uncertain" no "$(section UNCERTAIN | grep '  k: ' > /dev/null && echo yes || echo no)"
check "k: nor posted as uncertain" 0 "$(prom k_uncertain)"
check "k: concluded once, not again" 1 "$(logs | grep -c 'job k: run 20260101T000000Z-9-k crashed')"

# The job's on_uncertain is read at every tick, for a run that was replaced
# as for any other: set to wait, it holds the job from the next tick on.
check "o: replaced, its record kept" 20260101T000000Z-9-o "$(state_value "$root/state/recovery/o.recovery" run_id)"
sed '/^\[job\.o\]$/,/^$/ s/^on_uncertain = replace$/on_uncertain = wait/' "$root/config/vigil.config" > "$root/config.new" &&
    mv -f "$root/config.new" "$root/config/vigil.config"
tick
i=0
while ls "$root/state/locks" | grep '^o\.' | grep -qv 9-o && [ "$i" -lt 20 ]; do sleep 0.5; i=$((i + 1)); done
s=$(started o)
sleep 3
tick
tick
check "o: its job set to wait since: nothing more is started beside it" "$s" "$(started o)"
check "o: and it is still listed as uncertain" yes "$(section UNCERTAIN | grep '  o: past max_runtime' > /dev/null && echo yes || echo no)"

# vigil resolve on a run that was replaced: the operator's word concludes
# it, as it does a held one. Its process still holds the token, and nothing
# is killed.
check "o: resolve a run that was replaced" 0 "$(vigil resolve o > /dev/null 2>&1; echo $?)"
tick
check "o: concluded, resolved by the operator" 1 "$(logs | grep -c "job o: uncertain run 20260101T000000Z-9-o concluded, resolved by $(id -un)")"
check "o: as crashed" 1 "$(logs | grep -c 'job o: run 20260101T000000Z-9-o crashed')"
check "o: released, record gone" "" "$(ls "$root/state/recovery" | grep '^o\.')"
check "o: its process never killed" yes "$(eval "kill -0 \$holder_o" 2>/dev/null && echo yes || echo no)"
check "o: the job's state stays its later run's" no "$(state_value "$root/state/jobs/o.state" run_id | grep -q '9-o' && echo yes || echo no)"
eval "kill \$holder_o"
sleep 1
tick
tick
check "o: concluded once, not again when its process lets go" 1 "$(logs | grep -c 'job o: run 20260101T000000Z-9-o crashed')"

# One at a time. replace starts one run beside an uncertain one, never a
# third beside two: while a replaced run is still uncertain, a later run
# that becomes uncertain too holds the job, as wait does. d has been in that
# state since this root's first tick.
check "d: the replaced run's record is kept" "$d1" "$(state_value "$root/state/recovery/d.recovery" run_id)"
check "d: both runs are listed as uncertain" 2 "$(section UNCERTAIN | grep -c '^  d: ')"
check "d: the later one says what it waits for" yes "$(section UNCERTAIN | grep "  d: run $d2 is uncertain too (past max_runtime, .*); held until run $d1, replaced before it, is over or resolved" > /dev/null && echo yes || echo no)"
check "d: held, no third run" 0 "$(started d)"
check "d: neither process killed" yes "$(kill -0 "$holder_d1" 2>/dev/null && kill -0 "$holder_d2" 2>/dev/null && echo yes || echo no)"
# The first goes: it is concluded, and the second is replaced in its turn.
kill "$holder_d1"
sleep 1
tick
sleep 3
tick
tick
check "d: the first concluded once its process has gone" 1 "$(logs | grep -c "job d: run $d1 crashed")"
check "d: the record is now the second's" "$d2" "$(state_value "$root/state/recovery/d.recovery" run_id)"
check "d: which is replaced in its turn" yes "$([ "$(beside d)" -ge 1 ] && echo yes || echo no)"
kill "$holder_d2"
sleep 1
tick
tick
check "d: the second concluded once its process has gone" 1 "$(logs | grep -c "job d: run $d2 crashed")"
check "d: released, record gone" "" "$(ls "$root/state/recovery" | grep '^d\.')"
check "d: no token of either left" "" "$(ls "$root/state/locks" | grep '^d\..*9-d\.')"

# The run started beside an uncertain one has not written its state yet:
# the state file is still the uncertain run's. Should that run be over at
# that very moment, nothing is concluded yet, or the conclusion and the
# later run's first write would cross in the one file. l's uncertain run is
# over (nothing holds its token), and a launch record is all there is of
# the later run.
l1=20260101T000000Z-9-l
l2=20260103T000000Z-9-l
: > "$root/state/locks/l.$l1.token"
printf '[state]\nschema_version = 1\njob = l\nrun_id = %s\nstatus = running\nboot_id = %s\nstarted_epoch = %s\ndeadline_epoch = 1\njob_pid = %s\njob_name = sleep\n' \
    "$l1" "$boot" "$now" "$unrelated" > "$root/state/jobs/l.state"
replaced_record l "$l1"
printf '[launch]\njob           = l\nrun_id        = %s\nboot_id       = %s\nlaunch_epoch  = %s\n' "$l2" "$boot" "$(date '+%s')" > "$root/state/locks/l.$l2.launch"
tick
check "l: nothing concluded while the later run has no state" 0 "$(logs | grep -c "job l: run $l1 crashed")"
check "l: its record kept meanwhile" "$l1" "$(state_value "$root/state/recovery/l.recovery" run_id)"
check "l: and still listed as uncertain" yes "$(section UNCERTAIN | grep '  l: past max_runtime' > /dev/null && echo yes || echo no)"
# The later run never starts: its launch record goes, as an abandoned one
# does, and the uncertain run is the job's latest again, concluded as one.
rm -f "$root/state/locks/l.$l2.launch"
tick
check "l: then concluded as the job's latest run" "$l1 crashed" "$(state_value "$root/state/jobs/l.state" run_id) $(state_value "$root/state/jobs/l.state" status)"
check "l: once" 1 "$(logs | grep -c "job l: run $l1 crashed")"
check "l: released, record gone" "" "$(ls "$root/state/recovery" | grep '^l\.')"

# Its job set to manual since it was replaced: a run that was replaced is
# concluded when it is over, and the job is then held until vigil resolve,
# as manual holds any job. l has such a run again: over, with a record that
# says it was replaced, and the state file another run's.
l3=20260104T000000Z-9-l
: > "$root/state/locks/l.$l3.token"
replaced_record l "$l3"
sed '/^\[job\.l\]$/,/^$/ s/^on_uncertain = replace$/on_uncertain = manual/' "$root/config/vigil.config" > "$root/config.new" &&
    mv -f "$root/config.new" "$root/config/vigil.config"
tick
check "l: manual since: concluded when it is over" 1 "$(logs | grep -c "job l: uncertain run $l3 is over (crashed); the job is held until vigil resolve (on_uncertain = manual)")"
check "l: its record is a manual one now" "$l3 manual" "$(state_value "$root/state/recovery/l.recovery" run_id) $(state_value "$root/state/recovery/l.recovery" policy)"
check "l: listed as held until resolved, with how it ended" yes "$(section UNCERTAIN | grep "  l: run $l3 crashed; held until vigil resolve (on_uncertain = manual)" > /dev/null && echo yes || echo no)"
check "l: resolve releases it" 0 "$(vigil resolve l > /dev/null 2>&1; echo $?)"
tick
check "l: released after resolve" "" "$(ls "$root/state/recovery" | grep '^l\.')"

# A real run that was replaced, and whose worker lived: it ends its run
# itself, as any worker does. The state file is a later run's by then, with
# the deadline that run is held to, so the worker leaves it alone (12.3):
# its outcome is in its events and its log. Its token going tells the
# supervisor it ended, and nothing is counted crashed.
i=0
while [ -e "$root/state/locks/g.$g1.token" ] && [ "$i" -lt 180 ]; do sleep 0.5; i=$((i + 1)); done
tick
glog() { cat "$root/logs/jobs/g/"*.log 2>/dev/null; }
check "g: a real run was taken for uncertain" 1 "$(logs | grep -c "job g: run $g1 is uncertain")"
check "g: and replaced" yes "$([ "$(beside g)" -ge 1 ] && echo yes || echo no)"
check "g: its worker ended it, and says how in the job's log" 1 "$(glog | grep -c "$g1 run end succeeded")"
check "g: it left the state file to the later run" 1 "$(glog | grep -c "$g1 final state not written: the job's state file is a later run's")"
check "g: which is the job's state" no "$(state_value "$root/state/jobs/g.state" run_id | grep -q "^$g1\$" && echo yes || echo no)"
check "g: the supervisor says it is over, and how" 1 "$(logs | grep -c "job g: uncertain run $g1 is over (ended by its worker)")"
check "g: it is not counted crashed" 0 "$(logs | grep -c "job g: run $g1 crashed")"
check "g: released, record gone" "" "$(ls "$root/state/recovery" | grep '^g\.')"
tick
check "g: what it measured is delivered" 1 "$(prom g_first)"
check "unrelated process never killed by any of it" yes "$(kill -0 "$unrelated" 2>/dev/null && echo yes || echo no)"

if [ "$fail" -gt 0 ]; then
    printf '\nsupervisor log:\n'
    cat "$root/logs/supervisor/"*.log | tail -40
    printf '\n--once output:\n'
    cat "$root/once.out" 2>/dev/null | tail -20
fi
# shellcheck disable=SC2086
kill $pids 2>/dev/null
sleep 3
rm -rf "$root1" "$root"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
