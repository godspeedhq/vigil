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
# Integration test: vigil precheck (SPECIFICATION.md 16.3, 16.4) on Linux
# and macOS, and the supervisor refusing to start with the full list of
# problems. Precheck must change nothing and never print a secret's value.
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-pre.$$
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

# Whether the output in $out has the line $1 exactly.
has() {
    if printf '%s\n' "$out" | grep -F -x -e "$1" > /dev/null; then echo yes; else echo no; fi
}

vigil() {
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

printf 'bash %s\n' "$BASH_VERSION"
mkdir -p "$root/config" "$root/scripts"
root=$(cd "$root" && pwd)
printf 'echo "metric ok 1"\n' > "$root/scripts/ok.sh"

good_config() {
    cat > "$root/config/vigil.config" <<EOF
[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[secret_store.vault]
type  = hashicorp_vault
url   = https://vault.example.com
auth  = token
token = secret:VAULT_TOKEN

[job.show]
file        = scripts/ok.sh
run_every   = 1h
secret      = PGPASSWORD=secret:PGPASSWORD
require_env = PGPASSWORD
require_env = HOME
EOF
}

# 1. Everything in place: passes, and changes nothing.
good_config
printf 'pg value %s' "$$" | vigil secret set PGPASSWORD --stdin > /dev/null
printf 'vault value %s' "$$" | vigil secret set VAULT_TOKEN --stdin > /dev/null
out=$(vigil precheck 2>&1)
check "passes: exit code" 0 "$?"
check "passes: no configuration problems" yes "$(has '  no problems')"
check "passes: the job" yes "$(has '  ok    job.show')"
check "passes: a store credential, by reference" yes "$(has '  ok    secret_store.vault: token secret:VAULT_TOKEN')"
check "passes: result" yes "$(has 'precheck passed')"
# In the same order as Precheck.ps1: jobs, credentials, data format, then
# the directories.
check "passes: the checks in order" 'job.show|secret_store.vault|data format|no metrics backend|state directory|log directory|spool directory' \
    "$(printf '%s\n' "$out" | sed -n '/^Checks$/,/^$/p' | grep -e '  ok  ' -e '  note  no metrics' | sed 's/^  [a-z]* *//; s/:.*//' | tr '\n' '|' | sed 's/|$//')"
check "changes nothing" "config scripts" "$(ls "$root" | tr '\n' ' ' | sed 's/ $//')"

# 2. With a job: its effective settings and their sources.
out=$(vigil precheck show 2>&1)
check "job: exit code" 0 "$?"
check "job: header" yes "$(has 'job.show')"
check "job: runner from the extension map" yes "$(has '  runner            = sh                     (runners)')"
check "job: secret by reference" yes "$(has '  secret            = PGPASSWORD=secret:PGPASSWORD (job)')"
out=$(vigil precheck nosuch 2>&1)
check "unknown job: exit code" 1 "$?"
check "unknown job: result" yes "$(has 'precheck failed: no job nosuch in the configuration')"

# 3. What a run would trip on, each reported, nothing else stopped.
cat >> "$root/config/vigil.config" <<EOF

[runner.gone]
command = /nonexistent/bin/tool

[job.broken]
file        = scripts/missing.sh
runner      = gone
run_every   = 1h
working_dir = no/such/dir
secret      = X=secret:NO_SUCH_SECRET
require_env = VIGIL_IT_SURELY_UNSET
EOF
vigil secret delete VAULT_TOKEN > /dev/null
out=$(VIGIL_FAULT=crash VIGIL_TEST_SENDER_LIMIT=3 VIGIL_TEST_SENDER_BATCH=0 VIGIL_TEST_WRITE_FAIL=$root/none vigil precheck 2>&1)
check "fails: exit code" 1 "$?"
check "fails: the good job still passes" yes "$(has '  ok    job.show')"
check "fails: working directory" yes "$(has "  FAIL  job.broken: working directory not found: $root/no/such/dir")"
check "fails: runner command" yes "$(has '  FAIL  job.broken: not found: /nonexistent/bin/tool')"
check "fails: job file" yes "$(has "  FAIL  job.broken: file not found: $root/scripts/missing.sh")"
check "fails: secret" yes "$(has "  FAIL  job.broken: secret secret:NO_SUCH_SECRET unavailable: not found in Vigil's secret store (vigil secret set NO_SUCH_SECRET)")"
check "fails: require_env" yes "$(has '  FAIL  job.broken: missing environment variable VIGIL_IT_SURELY_UNSET')"
check "fails: store credential" yes "$(has "  FAIL  secret_store.vault: token secret:VAULT_TOKEN unavailable: not found in Vigil's secret store (vigil secret set VAULT_TOKEN)")"
check "fails: VIGIL_FAULT" yes "$(has '  FAIL  VIGIL_FAULT is set: fault injection is for tests only (22.4.1)')"
check "fails: VIGIL_TEST_SENDER_LIMIT" yes "$(has "  FAIL  VIGIL_TEST_SENDER_LIMIT is set: the sender's shorter limit is for tests only (22.4.7)")"
check "fails: VIGIL_TEST_SENDER_BATCH" yes "$(has "  FAIL  VIGIL_TEST_SENDER_BATCH is set: the sender's shorter wait is for tests only (22.4.8)")"
check "fails: VIGIL_TEST_WRITE_FAIL" yes "$(has '  FAIL  VIGIL_TEST_WRITE_FAIL is set: writes made to fail are for tests only (22.4.10)')"
check "fails: result" yes "$(has 'precheck failed: 10 problem(s)')"
check "no secret value printed" "" "$(printf '%s\n' "$out" | grep -e "pg value $$" -e "vault value $$")"

# 4. A rejected configuration: every problem, in file order, and nothing else.
printf '[log]\nretain_days = 0\n\n[job.x]\nfile = a.sh\n\n[weird]\n' > "$root/config/vigil.config"
out=$(vigil precheck 2>&1)
check "rejected: exit code" 1 "$?"
check "rejected: first problem" yes "$(has "  ERROR    line 2: 'retain_days' must be at least 1 (E_INTEGER)")"
check "rejected: invalid job" yes "$(has '  INVALID  job.x, line 4: [job.x] needs run_every, run_at or cron (E_SCHEDULE_NONE)')"
check "rejected: last problem" yes "$(has '  ERROR    line 7: unknown section [weird] (E_SECTION_UNKNOWN)')"
check "rejected: result" yes "$(has 'precheck failed: the configuration is rejected; nothing else was checked')"

# 5. The supervisor will not start, and says why, in full.
out=$(vigil supervise --once 2>&1)
check "supervisor refuses: exit code" 1 "$?"
check "supervisor refuses: summary" yes "$(has 'vigil: the configuration has errors; run vigil precheck')"
check "supervisor refuses: every problem" yes "$(has "  ERROR    line 2: 'retain_days' must be at least 1 (E_INTEGER)")"

# 6. The busiest minute (8, 16.4): information, never a failure. A disabled
# job does not count, and each job counts once.
cat > "$root/config/vigil.config" <<EOF
[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.a]
file   = scripts/ok.sh
run_at = 03:00

[job.b]
file   = scripts/ok.sh
run_at = 03:00, 15:00

[job.c]
file   = scripts/ok.sh
run_at = 03:00

[job.d]
file   = scripts/ok.sh
run_at = 04:00

[job.f]
file = scripts/ok.sh
cron = 0 3 * * *

[job.e]
file    = scripts/ok.sh
run_at  = 03:00
enabled = false
EOF
out=$(vigil precheck 2>&1)
check "busiest minute: exit code" 0 "$?"
check "busiest minute: said" yes "$(has '  note  busiest minute in the next 24 hours: 03:00, 4 jobs start in it')"
out=$(vigil precheck a 2>&1)
check "busiest minute: not for one job" no "$(printf '%s\n' "$out" | grep -q 'busiest minute' && echo yes || echo no)"
# A job the configuration is refused for is not counted, and none of its
# settings is read: pre-flight worked the busiest minute out from every
# job (backlog 86).
cat >> "$root/config/vigil.config" <<EOF

[job.g]
file        = scripts/ok.sh
run_at      = 03:00
max_runtime = soon

[job.h]
file      = scripts/ok.sh
run_every = soon
EOF
out=$(vigil precheck 2> "$root/precheck.err")
check "busiest minute, jobs refused: pre-flight fails, and says each" '1 1 1' "$? $(printf '%s\n' "$out" | grep -c "^  INVALID  job\.g, line [0-9]*: .*: soon (E_DURATION)$") $(printf '%s\n' "$out" | grep -c "^  INVALID  job\.h, line [0-9]*: 'run_every' must be a duration such as 30s, 5m, 2h or 7d: soon (E_DURATION)$")"
check "busiest minute, jobs refused: only the jobs that will run are counted" yes "$(has '  note  busiest minute in the next 24 hours: 03:00, 4 jobs start in it')"
check "busiest minute, jobs refused: nothing of the shell's own is shown" '' "$(cat "$root/precheck.err")"

# 7. The CPU the runs need (8, 16.4): each job's runs in the next 24 hours
# at what its runs took in the last hour, plus a sender each batch (every
# 30 seconds here), against this machine's cores. A warning above half of
# them; nothing said before a job's run was measured.
cat > "$root/config/vigil.config" <<EOF
[scheduler]
tick = 10s

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.heavy]
file      = scripts/ok.sh
run_every = 1m

[job.unmeasured]
file   = scripts/ok.sh
run_at = 03:00
EOF
out=$(vigil precheck 2>&1)
check "cpu need: nothing before a run is measured" no "$(printf '%s\n' "$out" | grep -q 'CPU:' && echo yes || echo no)"
cpu_log() {
    mkdir -p "$root/logs/jobs/$1"
    printf '%s 20260101T000000Z-1-1 run end succeeded in 1s, cpu %ss\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$2" > "$root/logs/jobs/$1/$(date '+%Y-%m-%d').log"
}
# 1440 runs a day at 5000 CPU s: above half of any machine.
cpu_log heavy 5000.00
out=$(vigil precheck 2>&1)
check "cpu need: exit code" 0 "$?"
check "cpu need: a warning above half the cores" yes "$(printf '%s\n' "$out" | grep -E -q "^  WARN  CPU: the jobs and the sender need about [0-9]+\.[0-9]{2} of this machine's [0-9]+ cores, at what their runs took in the last hour: above half of them" && echo yes || echo no)"
check "cpu need: counted as a warning" yes "$(printf '%s\n' "$out" | grep -E -q '^precheck passed with [1-9][0-9]* warning\(s\)$' && echo yes || echo no)"
# 1440 runs at 0.01 s, one unmeasured at their average, and 2880 senders at
# 0.01 s (one each 30 seconds): about 0.00 of a core.
cpu_log heavy 0.01
cpu_log vigil_sender 0.01
out=$(vigil precheck 2>&1)
check "cpu need: ok when light" yes "$(printf '%s\n' "$out" | grep -E -q "^  ok    CPU: the jobs and the sender need about 0\.0[0-9] of this machine's [0-9]+ cores" && echo yes || echo no)"
out=$(vigil precheck heavy 2>&1)
check "cpu need: not for one job" no "$(printf '%s\n' "$out" | grep -q 'CPU:' && echo yes || echo no)"

rm -rf "$root"
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
