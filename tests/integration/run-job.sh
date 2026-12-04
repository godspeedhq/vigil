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
# Integration test: "vigil run <job>" end to end on Linux and macOS
# (SPECIFICATION.md 4.3, 6.4). Builds a throwaway install root, runs real jobs
# through the real command, and checks the exit code, state file, spool
# events, job log and lock files of each run: through a runner, through the
# extension map, with {file} in a runner's argument, and directly, by a #!
# line and the executable bit.
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
# Run the command with the same bash as this test, so CI covers bash 3.2.
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-it.$$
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

# The value of key $2 in state file $1.
state_value() {
    sed -n "s/^$2 *= \{0,1\}//p" "$1"
}

printf 'bash %s\n' "$BASH_VERSION"
mkdir -p "$root/config" "$root/scripts"
# Canonical form, as vigil prints it (TMPDIR may end in /).
root=$(cd "$root" && pwd)

cat > "$root/scripts/ok.sh" <<'EOF'
#!/bin/sh
echo "starting"
echo "metric rows 5 table=orders"
echo "metric bad"
echo "to stderr" >&2
exit 0
EOF
cat > "$root/scripts/check_disk.sh" <<'EOF'
echo "DISK WARNING - / 85% | /=11700MB;15600;17550;0;19500"
exit 1
EOF
cat > "$root/scripts/fail.sh" <<'EOF'
#!/bin/sh
echo "metric partial 1"
exit 2
EOF
cat > "$root/scripts/env.sh" <<'EOF'
echo "metric greeting_len ${#GREETING}"
echo "metric run_id_set $([ -n "$VIGIL_RUN_ID" ] && echo 1 || echo 0)"
echo "metric args $#"
EOF
chmod +x "$root/scripts/ok.sh" "$root/scripts/fail.sh"
# Run directly (6.4): no runner names it and no extension maps it, so its
# #! line and executable bit decide. noexec is the same without the bit.
cat > "$root/scripts/direct.tool" <<'EOF'
#!/bin/sh
echo "metric direct 1"
EOF
cp "$root/scripts/direct.tool" "$root/scripts/noexec.tool"
chmod +x "$root/scripts/direct.tool"
chmod -x "$root/scripts/noexec.tool"
# {file} (6.4): the path goes inside the runner's argument, and is not
# appended. If it were appended, sh -c would take it as $0.
cat > "$root/scripts/sourced.txt" <<'EOF'
echo "metric sourced 1"
case $0 in */sourced.txt) echo "metric appended 1" ;; *) echo "metric appended 0" ;; esac
EOF
# Empty lines at the end of the output are the job's too (13.1).
printf 'printf "last\\n\\n\\n"\n' > "$root/scripts/trailing.sh"
# Of a line's trailing carriage returns only the last is removed (13.1).
printf 'printf "cr\\r\\r\\n"\n' > "$root/scripts/cr.sh"

cat > "$root/config/vigil.config" <<'EOF'
[vigil]
instance = it

[tags]
env = test

[runner.sh]
command = /bin/sh

[runner.nosuch]
command = /nonexistent/vigil-runner

[job.gone]
file      = scripts/gone.sh
runner    = nosuch
run_every = 5m

[job.norunner]
file      = scripts/fail.sh
runner    = nosuch
run_every = 5m

[job.trailing]
file      = scripts/trailing.sh
run_every = 5m

[job.cr]
file      = scripts/cr.sh
run_every = 5m

[runner.dot]
command = /bin/sh
arg     = -c
arg     = . {file}

[runners]
.sh = sh

[job.direct]
file      = scripts/direct.tool
run_every = 5m

[job.noexec]
file      = scripts/noexec.tool
run_every = 5m

[job.sourced]
file      = scripts/sourced.txt
runner    = dot
run_every = 5m

[job.ok]
file      = scripts/ok.sh
run_every = 5m

[job.disk]
metric_name = os.disk
file        = scripts/check_disk.sh
run_every   = 5m
exit_codes  = nagios

[job.fail]
file      = scripts/fail.sh
run_every = 5m

[job.env]
file        = scripts/env.sh
arg         = one
arg         = two words
env         = GREETING=hello
require_env = HOME
run_every   = 5m

[job.needs_env]
file        = scripts/env.sh
require_env = VIGIL_IT_SURELY_UNSET
run_every   = 5m

[job.missing]
file      = scripts/missing.sh
run_every = 5m

[job.leaver]
file      = scripts/leave.sh
runner    = sh
run_every = 5m
EOF

# run <job> <expected exit code> <expected status> <expected reason>
run() {
    local out rc st
    out=$("$BASH" "$vigil_cmd" --root "$root" run "$1" 2>&1)
    rc=$?
    check "$1 exit code" "$2" "$rc"
    st="$root/state/jobs/$1.state"
    check "$1 status" "$3" "$(state_value "$st" status)"
    check "$1 reason" "$4" "$(state_value "$st" reason)"
    check "$1 no locks left" "" "$(ls "$root/state/locks" 2>/dev/null | grep "^$1\." || true)"
    check "$1 summary line" "$1: $3" "$(printf '%s' "$out" | sed -n "s/^\($1: [a-z_]*\).*/\1/p")"
}

# events <job>: the events of its latest run, without epoch and host.
events() {
    local f
    f=$(ls "$root/spool/incoming/"*"-$1-"*.events | tail -n 1)
    sed -e 's/^[0-9]* //' -e 's/ host=[^ ]*//' -e 's/ os=[^ ]*//' "$f"
}

run ok 0 succeeded ''

# Direct execution and {file} (6.4).
run direct 0 succeeded ''
check "direct: its own #! line ran it" 1 "$(events direct | grep -c '^direct\.direct 1 gauge')"
# Without the executable bit it cannot run directly: it fails, saying why.
run noexec 2 failed "not executable: $root/scripts/noexec.tool"
run sourced 0 succeeded ''
check "{file}: the path inside the runner's argument" 1 "$(events sourced | grep -c '^sourced\.sourced 1 gauge')"
check "{file}: and not appended" 1 "$(events sourced | grep -c '^sourced\.appended 0 gauge')"
check "ok events" "ok.duration_seconds 0 gauge instance=it job=ok env=test
ok.runs 1 count instance=it job=ok env=test
ok.succeeded 1 count instance=it job=ok env=test
ok.rows 5 gauge instance=it job=ok env=test table=orders
ok.invalid_metric_lines 1 count instance=it job=ok env=test" "$(events ok | sed 's/duration_seconds [0-9]*/duration_seconds 0/')"
check "ok state summary" "1 1 0" "$(st="$root/state/jobs/ok.state"; echo "$(state_value "$st" metric_lines) $(state_value "$st" invalid_lines) $(state_value "$st" dropped_lines)")"
log=$(cat "$root/logs/jobs/ok/"*.log)
check "ok log has stdout" 1 "$(printf '%s\n' "$log" | grep -c ' out metric rows 5 table=orders$')"
check "ok log has stderr" 1 "$(printf '%s\n' "$log" | grep -c ' err to stderr$')"
check "ok log has end" 1 "$(printf '%s\n' "$log" | grep -c ' run end succeeded in ')"

run disk 1 warning 'exit code 1'
check "disk perf event" "os.disk.perf 12268339200 gauge instance=it job=disk env=test label=/" "$(events disk | grep '^os.disk.perf ')"

run fail 2 failed 'exit code 2'
check "fail failures event" "fail.failures 1 count instance=it job=fail env=test exit_code=2" "$(events fail | grep failures)"

run env 0 succeeded ''
check "env passes env, run id and arguments" "env.greeting_len 5
env.run_id_set 1
env.args 2" "$(events env | grep -e greeting_len -e run_id_set -e '\.args' | sed 's/ gauge.*//')"

run needs_env 2 failed 'missing environment variable VIGIL_IT_SURELY_UNSET'
run missing 2 failed "file not found: $root/scripts/missing.sh"
check "missing failures event has no exit code" "missing.failures 1 count instance=it job=missing env=test" "$(events missing | grep failures)"
# The job's file is checked before the program that would run it, so a
# pack's job names the pack that is missing (backlog 67).
run gone 2 failed "file not found: $root/scripts/gone.sh"
run norunner 2 failed "not found: /nonexistent/vigil-runner"

run trailing 0 succeeded ''
check "trailing: the empty lines at the end are logged" "last||" \
    "$(sed -n 's/^[^ ]* [^ ]* out \{0,1\}//p' "$root/logs/jobs/trailing/"*.log | tr '\n' '|' | sed 's/|$//')"
run cr 0 succeeded ''
check "cr: one of the two carriage returns is kept" 1 "$(grep -c " out cr$(printf '\r')\$" "$root/logs/jobs/cr/"*.log)"

# A job that starts a program and leaves it running (backlog 85). The run
# is the job's own process: it is recorded when that ends, with what the job
# printed, the job can be run again beside the program, and the program is
# left alone, its output too. So it has always been here, where the job's
# output is two files and its token can be deleted while the program still
# has it open; on Windows it was not (Run-Job.ps1). The program writes a
# line to its output every second and then notes that it has, in a file
# named by its run, until stay.stop appears, five minutes at most; it stops
# at a line it cannot write.
cat > "$root/scripts/leave.sh" <<'EOF'
echo "metric before 1"
sh "$(dirname "$0")/stay.sh" &
echo "metric after 1"
EOF
cat > "$root/scripts/stay.sh" <<'EOF'
d=$(dirname "$0")
n=0
while [ ! -e "$d/stay.stop" ] && [ "$n" -lt 300 ]; do
    n=$((n + 1))
    echo "still here $n" || exit 1
    echo "$n" > "$d/stay.$VIGIL_RUN_ID.wrote"
    sleep 1
done
EOF
# How many lines the program run $1 left has written to its output so far:
# what its note says, 0 while there is none.
wrote() {
    local n
    n=$(cat "$root/scripts/stay.$1.wrote" 2> /dev/null)
    echo "${n:-0}"
}
# Waits, 20 seconds at most, for it to have written more than $2 lines;
# prints how many it has.
wait_wrote() {
    local i=0
    while [ "$(wrote "$1")" -le "$2" ] && [ "$i" -lt 40 ]; do sleep 0.5; i=$((i + 1)); done
    wrote "$1"
}
"$BASH" "$vigil_cmd" --root "$root" run leaver > /dev/null 2>&1
rc=$?
st="$root/state/jobs/leaver.state"
rid1=$(state_value "$st" run_id)
took=$(state_value "$st" duration_seconds)
check "left running: the run is recorded when the job's own process ends" "0 succeeded yes 2" \
    "$rc $(state_value "$st" status) $([ -n "$took" ] && [ "$took" -le 10 ] && echo yes || echo no) $(state_value "$st" metric_lines)"
check "left running: what the job printed before and after starting it is the run's" "1 1" \
    "$(events leaver | grep -c '^leaver\.before 1 gauge') $(events leaver | grep -c '^leaver\.after 1 gauge')"
# The worker has gone by now: the program writes on, to the output it was
# given.
w1=$(wait_wrote "$rid1" 0)
w2=$(wait_wrote "$rid1" $((w1 + 1)))
check "left running: the program goes on, and what it writes to its output still has somewhere to go" yes \
    "$([ "$w1" -ge 1 ] && [ "$w2" -gt $((w1 + 1)) ] && echo yes || echo no)"
check "left running: no lock is left for as long as it lives" "" "$(ls "$root/state/locks" 2>/dev/null | grep '^leaver\.' || true)"
"$BASH" "$vigil_cmd" --root "$root" run leaver > /dev/null 2>&1
rc=$?
rid2=$(state_value "$st" run_id)
check "left running: the job is run again beside it" "0 succeeded yes" "$rc $(state_value "$st" status) $([ -n "$rid2" ] && [ "$rid2" != "$rid1" ] && echo yes || echo no)"
check "left running: and the first program is still at it" yes "$([ "$(wait_wrote "$rid1" "$w2")" -gt "$w2" ] && echo yes || echo no)"
# The programs end by themselves at their next look for this file.
: > "$root/scripts/stay.stop"
sleep 2

# A run of a job that is in progress is refused.
touch "$root/state/locks/ok.20260101T000000Z-1.token"
"$BASH" "$vigil_cmd" --root "$root" run ok > /dev/null 2>&1
check "run refused while a token exists" 4 "$?"
rm -f "$root/state/locks/ok.20260101T000000Z-1.token"

# A worker whose launch record is gone does not run the job.
"$BASH" "$vigil_cmd" --root "$root" worker ok --run-id 20260101T000000Z-2 > /dev/null 2>&1
check "abandoned launch is not run" 4 "$?"

"$BASH" "$vigil_cmd" --root "$root" run nosuchjob > /dev/null 2>&1
check "unknown job is not run" 4 "$?"

# Events that cannot be written to the spool do not cost the run its
# outcome: the final state is written, and the job's log says it (V-06).
if [ "$(id -u)" = 0 ]; then
    printf '  SKIP  a spool that cannot be written: root writes anywhere\n'
else
    chmod a-w "$root/spool/incoming"
    "$BASH" "$vigil_cmd" --root "$root" run ok > /dev/null 2>&1
    chmod u+w "$root/spool/incoming"
    check "spool not writable: the run's outcome is still recorded" succeeded "$(state_value "$root/state/jobs/ok.state" status)"
    check "spool not writable: the job's log says its events were lost" 1 "$(cat "$root"/logs/jobs/ok/2*.log | grep -c 'events not written to the spool')"
fi

# A state that cannot be written does not stop the run: it goes on, its
# events are spooled, and the job's log says so, at its start and its end
# (12.3). Where the mode is not kept (Git Bash), nothing can be shown.
chmod a-w "$root/state/jobs"
if [ "$(id -u)" = 0 ] || : 2> /dev/null > "$root/state/jobs/probe"; then
    rm -f "$root/state/jobs/probe"
    printf '  SKIP  a state that cannot be written: the directory can be written all the same\n'
else
    rm -f "$root/spool/incoming/"*-fail-*.events
    "$BASH" "$vigil_cmd" --root "$root" run fail > /dev/null 2>&1
    check "state not writable: the run's outcome is its exit code" 2 "$?"
    check "state not writable: its events are spooled" "fail.failures 1 count instance=it job=fail env=test exit_code=2" "$(events fail | grep failures)"
    check "state not writable: the job's log says so, at its start and its end" "1 1" \
        "$(cat "$root"/logs/jobs/fail/2*.log | grep -c ' state not written (a full disk?): the run goes on') $(cat "$root"/logs/jobs/fail/2*.log | grep -c ' final state not written (a full disk?)')"
fi
chmod u+w "$root/state/jobs"

# A state write that fails is not published over what was there (V-05):
# the worker's own writer, with every printf made to fail as on a full disk.
printf 'kept\n' > "$root/wtest.state"
rc=$(
    . "$repo/app/lib/posix/config.sh"
    . "$repo/app/lib/posix/worker.sh"
    _vw_state=("status succeeded")
    printf() { builtin printf "$@"; return 1; }
    _vigil_wk_write_state "$root/wtest.state" 2> /dev/null
    echo $?
)
check "a state write that fails says so" 1 "$rc"
check "and leaves what was there, with no temporary file" "kept 0" "$(cat "$root/wtest.state") $(ls "$root" | grep -c 'wtest.state.tmp')"

rm -rf "$root"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
