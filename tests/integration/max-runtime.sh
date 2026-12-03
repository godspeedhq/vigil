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
# Integration test: max_runtime (SPECIFICATION.md 10.3, 11.5, 11.6) on
# Linux and macOS. A real supervisor stops four overrunning jobs: one that
# exits on TERM, one that ignores TERM and is killed after grace, one that
# exits on TERM while its child ignores it, and one that keeps starting
# children for as long as it runs. All are recorded as timed_out, counted
# as timeouts, and leave nothing behind: no job process and no descendant
# lives on.
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-mrt.$$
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

# One supervisor tick, then wait (up to 60s) for the sender it may start.
tick() {
    local i=0
    vigil supervise --once >> "$root/once.out" 2>&1; echo "rc=$?" >> "$root/once.out"
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_sender\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge 120 ] && break
        sleep 0.5
    done
}

prom() {
    grep "^$1[{ ]" "$root/metrics/vigil.prom" 2>/dev/null | head -n 1 | sed 's/.* //'
}

printf 'bash %s\n' "$BASH_VERSION"
mkdir -p "$root/config" "$root/scripts"
root=$(cd "$root" && pwd)

# Each job would finish after 30 seconds and leave a marker; none may. Each
# also starts a child that would leave its own: the whole tree is stopped,
# not only the job's shell. orphan's child ignores TERM though its parent
# does not, so only the KILL after grace can stop it.
cat > "$root/scripts/long.sh" <<'EOF'
( sleep 30; touch "$IT_ROOT/long.child" ) &
sleep 30
touch "$IT_ROOT/long.finished"
EOF
cat > "$root/scripts/stubborn.sh" <<'EOF'
trap '' TERM
( sleep 30; touch "$IT_ROOT/stubborn.child" ) &
sleep 30
touch "$IT_ROOT/stubborn.finished"
EOF
cat > "$root/scripts/orphan.sh" <<'EOF'
( trap '' TERM; sleep 30; touch "$IT_ROOT/orphan.child" ) &
sleep 30
touch "$IT_ROOT/orphan.finished"
EOF
# spawner keeps starting children, twenty a second, for as long as it runs:
# the signal goes to the job's process group, so one started a moment before
# it is ended with the rest. (On Windows the tree is read and then ended,
# and one started while it was read lived on: backlog 84.)
cat > "$root/scripts/spawner.sh" <<'EOF'
while :; do
    ( sleep 30; touch "$IT_ROOT/spawner.child" ) &
    sleep 0.05
done
EOF

cat > "$root/config/vigil.config" <<EOF
[vigil]
instance       = mrt

[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.long]
file        = scripts/long.sh
env         = IT_ROOT=$root
run_every   = 2s
max_runtime = 3s
grace       = 2s

[job.stubborn]
file        = scripts/stubborn.sh
env         = IT_ROOT=$root
run_every   = 2s
max_runtime = 3s
grace       = 2s

[job.orphan]
file        = scripts/orphan.sh
env         = IT_ROOT=$root
run_every   = 2s
max_runtime = 3s
grace       = 2s

[job.spawner]
file        = scripts/spawner.sh
env         = IT_ROOT=$root
run_every   = 2s
max_runtime = 3s
grace       = 2s
EOF

"$BASH" "$vigil_cmd" --root "$root" supervise > "$root/supervise.out" 2>&1 &
sup=$!
sleep 18
kill -TERM "$sup"
wait "$sup"

# No new runs from here on; let everything settle.
sed -i.bak "s/^run_every   = 2s$/run_every   = 3650d/" "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
# Tick until no run is left: a run started just before the supervisor
# stopped still needs its TERM and, after grace, its KILL.
i=0
while [ "$i" -lt 15 ] && ls "$root/state/locks" 2>/dev/null | grep -e '^long.' -e '^stubborn.' -e '^orphan.' -e '^spawner.' > /dev/null; do
    tick
    sleep 1
    i=$((i + 1))
done
tick

check "long recorded as timed_out" timed_out "$(state_value "$root/state/jobs/long.state" status)"
check "long reason" "stopped after max_runtime 3s" "$(state_value "$root/state/jobs/long.state" reason)"
check "stubborn recorded as timed_out" timed_out "$(state_value "$root/state/jobs/stubborn.state" status)"
check "orphan recorded as timed_out" timed_out "$(state_value "$root/state/jobs/orphan.state" status)"
check "spawner recorded as timed_out" timed_out "$(state_value "$root/state/jobs/spawner.state" status)"
check "deadline recorded" yes "$([ -n "$(state_value "$root/state/jobs/long.state" deadline_epoch)" ] && echo yes || echo no)"
check "long timeouts counted" yes "$([ -n "$(prom long_timeouts_total)" ] && echo yes || echo no)"
check "stubborn timeouts counted" yes "$([ -n "$(prom stubborn_timeouts_total)" ] && echo yes || echo no)"
check "timeouts are not failures" "" "$(prom long_failures_total)"
check "TERM sent and logged" yes "$(grep 'job long: run .* passed max_runtime; sent TERM' "$root/logs/supervisor/"*.log > /dev/null && echo yes || echo no)"
check "KILL sent to the job ignoring TERM" yes "$(grep 'job stubborn: run .* sent KILL' "$root/logs/supervisor/"*.log > /dev/null && echo yes || echo no)"
check "TERM was enough for long" "" "$(grep 'job long: run .* sent KILL' "$root/logs/supervisor/"*.log)"
check "orphan never taken for uncertain while its worker waits" "" "$(grep 'job orphan: .*uncertain' "$root/logs/supervisor/"*.log)"
check "no locks or markers left" "" "$(ls "$root/state/locks")"

# Every job process is gone: none lives on to finish its sleep.
sleep 30
check "long's process did not survive" "" "$(ls "$root" | grep '^long.finished')"
check "stubborn's process did not survive" "" "$(ls "$root" | grep '^stubborn.finished')"
check "orphan's process did not survive" "" "$(ls "$root" | grep '^orphan.finished')"
check "long's child did not survive" "" "$(ls "$root" | grep '^long.child')"
check "stubborn's child did not survive" "" "$(ls "$root" | grep '^stubborn.child')"
check "orphan's child, ignoring TERM, did not survive" "" "$(ls "$root" | grep '^orphan.child')"
check "none of the children spawner kept starting survived" "" "$(ls "$root" | grep '^spawner.child')"

if [ "$fail" -gt 0 ]; then
    printf '\nsupervisor log:\n'
    cat "$root/logs/supervisor/"*.log | tail -30
    printf '
--once output:
'
    cat "$root/once.out" 2>/dev/null
    printf '
processes:
'
    ps -ef 2>/dev/null | grep -v grep | grep -e vigil -e sleep | head -20
fi
rm -rf "$root"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
