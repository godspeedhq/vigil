#!/usr/bin/env bash
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Integration test: the webhook backend (SPECIFICATION.md 15.3), against
# mock-backend.py on 127.0.0.1. A post when a job's run ends differently from
# its last one, never twice for the same change, nothing for a job that has
# only ever succeeded, and a post that cannot be delivered waits in the queue.
# Twin of Webhook.ps1.

set -u
export VIGIL_TEST_SENDER_BATCH=0

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-webhook.$$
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

# A run of job $1 that exits $2, then a tick and its sender.
run() {
    local i=0
    printf '%s\n' "$2" > "$root/rc.$1"
    vigil run "$1" > /dev/null 2>&1
    vigil supervise --once > /dev/null 2>&1
    while ls "$root/state/locks" 2> /dev/null | grep -q '^vigil_sender\.' && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
}

# The webhook's posts, one line each: job|outcome|previous|exit code|run id
# or -|whether content is text|the X-Test header.
posts() {
    "$python" -c '
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    r = json.loads(l)
    if r["path"] != "/hook":
        continue
    b = json.loads(r["body"])
    v = b["vigil"]
    h = {k.lower(): x for k, x in r["headers"].items()}
    print("|".join([v["job"], v["outcome"], v["previous"], v["exit_code"], "run" if v["run_id"] else "-",
                    "same" if b["content"] == b["text"] else "differs", h.get("x-test", "")]))
' "$mockdir/requests.log"
}
times() {
    "$python" -c '
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    r = json.loads(l)
    if r["path"] == "/hook":
        print(json.loads(r["body"])["vigil"]["time"])
' "$mockdir/requests.log"
}
texts() {
    "$python" -c '
import json, sys
for l in open(sys.argv[1], encoding="utf-8"):
    r = json.loads(l)
    if r["path"] == "/hook":
        print(json.loads(r["body"])["text"])
' "$mockdir/requests.log"
}

cleanup() {
    [ -n "$mock_pid" ] && kill "$mock_pid" 2> /dev/null
    rm -rf "$root"
}
trap cleanup EXIT

printf 'bash %s\n' "$BASH_VERSION"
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
case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) mockdir=$(cygpath -m "$root/mock") ;;
    *) mockdir=$root/mock ;;
esac
"$python" "$here/mock-backend.py" "$mockdir" 2> "$root/mock/stderr" &
mock_pid=$!
i=0
while [ ! -s "$root/mock/port" ] && [ "$i" -lt 600 ]; do sleep 0.1; i=$((i + 1)); done
port=$(cat "$root/mock/port" 2> /dev/null)
check "mock started" yes "$([ -n "$port" ] && echo yes || echo no)"
[ -n "$port" ] || { cat "$root/mock/stderr"; exit 1; }
: > "$root/mock/requests.log"

# The URL from the environment, as a chat tool's would be: it holds its secret.
export VIGIL_IT_WEBHOOK="http://127.0.0.1:$port/hook" VIGIL_IT_HOOK_TOKEN="hook-it-token-$$"
printf 'exit "$(cat "$1")"\n' > "$root/scripts/rc.sh"
# The jobs are run by hand, never by their schedule: with run_every = 1h a
# slot came due when the suite ran across the top of an hour, the tick ran
# the job itself, with no exit code to read yet, and its "first run" was
# no longer the first.
cat > "$root/config/vigil.config" <<EOF
[vigil]
instance = wh

[scheduler]
tick = 1s

[backend.alerts]
type         = webhook
endpoint     = env:VIGIL_IT_WEBHOOK
header_name  = X-Test
header_value = env:VIGIL_IT_HOOK_TOKEN
timeout      = 5s

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[job.flaky]
file      = scripts/rc.sh
arg       = $root/rc.flaky
run_every = 3650d

[job.newbad]
file      = scripts/rc.sh
arg       = $root/rc.newbad
run_every = 3650d
EOF

echo '== the configuration'
check 'precheck passes' 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"

echo '== on a change, never twice'
run flaky 0
check 'a first success: nothing posted' 0 "$(posts | wc -l | tr -d ' ')"
check 'its outcome is kept' 'flaky succeeded' "$(cat "$root/state/backends/alerts.jobs" 2> /dev/null)"
run flaky 0
check 'a second success: nothing posted' 0 "$(posts | wc -l | tr -d ' ')"
run flaky 2
check 'a failure after a success: posted' "flaky|failed|succeeded|2|run|same|hook-it-token-$$" "$(posts | tail -n 1)"
check 'when the run ended, in UTC' yes "$(times | tail -n 1 | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' && echo yes || echo no)"
check 'said for a person' yes "$(texts | tail -n 1 | grep -Eq '^vigil: flaky on [^ ]+ is now failed \(exit code 2\), was succeeded$' && echo yes || echo no)"
run flaky 2
check 'the same failure again: nothing more' 1 "$(posts | wc -l | tr -d ' ')"
run flaky 0
check 'the recovery: posted' "flaky|succeeded|failed||run|same|hook-it-token-$$" "$(posts | tail -n 1)"
run newbad 3
check "a job's first run, failing: posted, with no previous" "newbad|failed||3|run|same|hook-it-token-$$" "$(posts | tail -n 1)"
check 'three posts in all' 3 "$(posts | wc -l | tr -d ' ')"

echo '== a webhook that is down'
echo 500 > "$root/mock/status"
run flaky 2
check 'the post was tried' 4 "$(posts | wc -l | tr -d ' ')"
check 'the backend backs off' yes "$([ -f "$root/state/backends/alerts.state" ] && echo yes || echo no)"
check 'the change waits in the queue' yes "$(ls "$root/spool/backends/alerts" 2> /dev/null | grep -q -- '-flaky-' && echo yes || echo no)"
check 'and is not taken as said' 'flaky succeeded' "$(grep '^flaky ' "$root/state/backends/alerts.jobs")"
rm -f "$root/mock/status"
sleep 6
vigil supervise --once > /dev/null 2>&1
i=0; while ls "$root/state/locks" 2> /dev/null | grep -q '^vigil_sender\.' && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
check 'back up: the change is posted' "flaky|failed|succeeded|2|run|same|hook-it-token-$$" "$(posts | tail -n 1)"
check 'once' 5 "$(posts | wc -l | tr -d ' ')"
check 'the queue is empty' 0 "$(ls "$root/spool/backends/alerts" 2> /dev/null | wc -l | tr -d ' ')"
check 'no backoff left' no "$([ -f "$root/state/backends/alerts.state" ] && echo yes || echo no)"

echo '== validation'
v=$root/v
mkdir -p "$v/config"
printf '[backend.alerts]\ntype = webhook\n' > "$v/config/vigil.config"
check "a webhook needs 'endpoint'" yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q "needs 'endpoint' (E_KEY_REQUIRED)" && echo yes || echo no)"
printf '[backend.alerts]\ntype = webhook\nendpoint = http://example.com/hook\n' > "$v/config/vigil.config"
check 'plain http only to this host' yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q "'endpoint' must start with https:// (E_URL)" && echo yes || echo no)"
printf '[backend.alerts]\ntype = webhook\nendpoint = https://hooks.example.com/abc\n' > "$v/config/vigil.config"
check 'an https URL is valid' yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q '^  no problems$' && echo yes || echo no)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
