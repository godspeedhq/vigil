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
# Integration test: forwarding Vigil's own logs (SPECIFICATION.md 13.4) on
# Linux and macOS, against mock-backend.py as an OTLP/HTTP receiver on this
# host. What is forwarded and what stays local, checkpoints that move only
# on acceptance, every failure the destination can give, and every kind of
# gap.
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
root=${TMPDIR:-/tmp}/vigil-logs.$$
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

yes_no() { if "$@" > /dev/null 2>&1; then echo yes; else echo no; fi; }

vigil() {
    if [ "${1-}" = precheck ]; then (unset VIGIL_TEST_SENDER_BATCH; "$BASH" "$vigil_cmd" --root "$root" "$@"); return; fi
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

# One supervisor tick, then wait (up to 60s) for the workers it started.
tick() {
    local i=0
    vigil supervise --once > /dev/null 2>&1
    while ls "$root/state/locks" 2>/dev/null | grep '^vigil_\(logs\|sender\)\.' > /dev/null; do
        i=$((i + 1))
        [ "$i" -ge 120 ] && break
        sleep 0.5
    done
}

# A forwarder run now: its schedule and any backoff are forgotten, and a
# line is added so that a log has grown.
forward() {
    sed -i.bak -e 's/^checked_epoch = .*/checked_epoch = 0/' -e 's/^next_try = .*/next_try = 0/' -e 's/^total = .*/total = 0/' \
        "$root/state/logs/forwarder.state" 2>/dev/null
    rm -f "$root/state/logs/forwarder.state.bak"
    tick
}

# How many requests the mock received holding the text.
received() { grep -cF -- "$1" "$root/mock/requests.log"; }
reason() { sed -n 's/^reason *= *//p' "$root/state/jobs/vigil_logs.state" 2>/dev/null; }
status() { sed -n 's/^status *= *//p' "$root/state/jobs/vigil_logs.state" 2>/dev/null; }
prom() { yes_no grep -Eq "$1" "$root/metrics/vigil.prom"; }

cleanup() {
    [ -n "$mock_pid" ] && kill "$mock_pid" 2>/dev/null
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
port=$(cat "$root/mock/port" 2>/dev/null)
check "mock started" yes "$([ -n "$port" ] && echo yes || echo no)"
if [ -z "$port" ]; then
    cat "$root/mock/stderr"
    exit 1
fi
: > "$root/mock/requests.log"

token="logs-token-$$"
export VIGIL_IT_LOGS_AUTH="Bearer $token"

cat > "$root/scripts/chatty.sh" <<'EOF'
echo "hello from chatty"
echo "chatty on stderr" >&2
EOF
cat > "$root/scripts/quiet.sh" <<'EOF'
echo "private output of quiet"
EOF

config() {
    cat <<EOF
[vigil]
instance = lg

[scheduler]
tick = 1s

[backend.file]
path = metrics/vigil.prom

[runner.sh]
command = /bin/sh

[runners]
.sh = sh

[log_forward]
destination = ${1:-ops}
include     = supervisor, run, stdout
check_every = 1s

[log_destination.ops]
type         = otel
endpoint     = http://127.0.0.1:$port/v1/logs
header_name  = Authorization
header_value = env:VIGIL_IT_LOGS_AUTH
timeout      = 5s

[log_destination.other]
type     = otel
endpoint = http://127.0.0.1:$port/other/v1/logs

[log_destination.hec]
type     = splunk
endpoint = http://127.0.0.1:$port
token    = env:VIGIL_IT_HEC_TOKEN
timeout  = 5s

[log_destination.dd]
type     = datadog
endpoint = http://127.0.0.1:$port
api_key  = env:VIGIL_IT_DD_KEY
timeout  = 5s

[job.chatty]
file      = scripts/chatty.sh
run_every = 3650d

[job.quiet]
file           = scripts/quiet.sh
run_every      = 3650d
forward_output = false
EOF
}
export VIGIL_IT_HEC_TOKEN="hec-it-$$" VIGIL_IT_DD_KEY="dd-it-$$"
config > "$root/config/vigil.config"

check "precheck" 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"
vigil run chatty > /dev/null
vigil run quiet > /dev/null
tick
tick

# What reaches the destination.
check "delivered" succeeded "$(status)"
check "the OTLP logs path" yes "$(yes_no grep -q '"path": "/v1/logs"' "$root/mock/requests.log")"
check "the credential in its header" yes "$(yes_no grep -qF "\"Authorization\": \"Bearer $token\"" "$root/mock/requests.log")"
check "stdout, as asked" 1 "$(received 'hello from chatty')"
check "the job and run named" yes "$(yes_no grep -F '\"key\":\"job\",\"value\":{\"stringValue\":\"chatty\"}' "$root/mock/requests.log")"
check "run lines" yes "$(yes_no grep -F '\"stringValue\":\"end succeeded in' "$root/mock/requests.log")"
check "supervisor lines" yes "$(yes_no grep -F '\"category\",\"value\":{\"stringValue\":\"supervisor\"}' "$root/mock/requests.log")"
check "the resource" yes "$(yes_no grep -F '\"key\":\"instance\",\"value\":{\"stringValue\":\"lg\"}' "$root/mock/requests.log")"
check "the revision" yes "$(yes_no grep -F '\"key\":\"config.revision\"' "$root/mock/requests.log")"
check "one stream per instance: service.instance.id = host/instance" yes "$(yes_no grep -Eq 'service\.instance\.id\\",\\"value\\":[{]\\"stringValue\\":\\"[a-z0-9._-]+/lg\\"' "$root/mock/requests.log")"
check "stderr stays local: not in include" 0 "$(received 'chatty on stderr')"
check "forward_output = false stays local" 0 "$(received 'private output of quiet')"
check "but the job's run lines go" yes "$(yes_no grep -F '\"key\":\"job\",\"value\":{\"stringValue\":\"quiet\"}' "$root/mock/requests.log")"
check "local logs untouched" yes "$(yes_no grep -rq 'private output of quiet' "$root/logs/jobs/quiet")"
ck=$(ls "$root"/state/logs/*chatty*.checkpoint 2>/dev/null | head -1)
check "a checkpoint per file" yes "$(yes_no test -f "$ck")"
check "metrics: records sent" yes "$(prom '^vigil_logs_records_sent_total')"
check "metrics: enabled" yes "$(prom '^vigil_logs_enabled')"

# Nothing is sent twice.
forward
check "not sent twice" 1 "$(received 'hello from chatty')"

# The forwarder's own log is never forwarded.
check "its own log stays local" 0 "$(received 'vigil_logs/')"

# A failing destination keeps what it has not taken, and backs off.
echo 503 > "$root/mock/status"
cat >> "$root/logs/jobs/chatty/$(ls "$root/logs/jobs/chatty" | tail -1)" <<EOF
2026-10-30T15:07:35Z 20261030T150733Z-1 out after the outage
EOF
forward
check "503: fetch failed" failed "$(status)"
check "503: reason" yes "$(reason | grep -q 'HTTP 503' && echo yes || echo no)"
check "503: backoff recorded" yes "$(sed -n 's/^next_try = //p' "$root/state/logs/forwarder.state" | grep -qv '^0$' && echo yes || echo no)"
tick
tick
check "503: counted" yes "$(prom '^vigil_logs_failures_total.*reason="unreachable"')"
check "503: pending" yes "$(prom '^vigil_logs_pending_bytes')"
rm -f "$root/mock/status"
: > "$root/mock/requests.log"
forward
check "recovered: resent" 1 "$(received 'after the outage')"

# A line goes with the revision and tags active when it was written, not
# when it is sent (13.4.2): one written before a change and one after, held
# back together by an outage, arrive in two requests, each with its own.
iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
printf '\n[tags]\nwave = first\n' >> "$root/config/vigil.config"
tick
sleep 2
echo 503 > "$root/mock/status"
clog=$root/logs/jobs/chatty/$(ls "$root/logs/jobs/chatty" | tail -1)
printf '%s 20261030T150733Z-1 out written under the first\n' "$(iso)" >> "$clog"
forward
sleep 2
sed -i.bak 's/^wave = first$/wave = second/' "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
tick
sleep 2
printf '%s 20261030T150733Z-1 out written under the second\n' "$(iso)" >> "$clog"
rm -f "$root/mock/status"
: > "$root/mock/requests.log"
forward
rev1=$(tail -n 2 "$root/state/config.history" 2>/dev/null | head -n 1 | cut -d' ' -f2)
rev2=$(tail -n 1 "$root/state/config.history" 2>/dev/null | cut -d' ' -f2)
check "revision at writing: the change is in the history" yes "$([ -n "$rev1" ] && [ -n "$rev2" ] && [ "$rev1" != "$rev2" ] && echo yes || echo no)"
check "revision at writing: the first line has the first tags" 1 "$(grep -F 'written under the first' "$root/mock/requests.log" | grep -cF '\"stringValue\":\"first\"')"
check "revision at writing: and the first revision" 1 "$(grep -F 'written under the first' "$root/mock/requests.log" | grep -cF "$rev1")"
check "revision at writing: the second line has the second tags" 1 "$(grep -F 'written under the second' "$root/mock/requests.log" | grep -cF '\"stringValue\":\"second\"')"
check "revision at writing: and the second revision" 1 "$(grep -F 'written under the second' "$root/mock/requests.log" | grep -cF "$rev2")"
check "revision at writing: in separate requests" 0 "$(grep -F 'written under the first' "$root/mock/requests.log" | grep -cF 'written under the second')"

# A destination that hangs never holds the jobs back, and a forwarder
# killed mid-send loses nothing (13.4): the next one sends from the
# checkpoint. A real supervisor runs a 1-second job meanwhile.
echo 60 > "$root/mock/delay"
cat >> "$root/logs/jobs/chatty/$(ls "$root/logs/jobs/chatty" | tail -1)" <<EOF
2026-10-30T15:07:36Z 20261030T150733Z-1 out while it hangs
EOF
printf '\n[job.beat]\nfile      = scripts/quiet.sh\nrun_every = 1s\n' >> "$root/config/vigil.config"
"$BASH" "$vigil_cmd" --root "$root" supervise > /dev/null 2>&1 &
lsup=$!
started=$(date '+%s')
i=0
while ! ls "$root/state/locks" 2>/dev/null | grep -q '^vigil_logs\.' && [ "$i" -lt 40 ]; do sleep 0.25; i=$((i + 1)); done
sleep 1
fwd=$(sed -n 's/^worker_pid *= *//p' "$root/state/jobs/vigil_logs.state" 2>/dev/null)
[ -n "$fwd" ] && kill -KILL "$fwd" 2>/dev/null
check "hung: the forwarder was killed mid-send" yes "$([ -n "$fwd" ] && echo yes || echo no)"
while [ $(($(date '+%s') - started)) -lt 12 ]; do sleep 1; done
kill -TERM "$lsup"
wait "$lsup"
beat_runs=$(cat "$root"/logs/jobs/beat/*.log 2>/dev/null | grep -c ' run start')
printf '        hung: %s runs in 12 s\n' "$beat_runs"
check "hung: jobs still run" yes "$([ "$beat_runs" -ge 5 ] && echo yes || echo no)"
check "hung: on time, no slot missed" "" "$(cat "$root"/logs/supervisor/2*.log | grep 'job beat: slot .* missed')"
rm -f "$root/mock/delay"
: > "$root/mock/requests.log"
i=0
while [ "$(received 'while it hangs')" -lt 1 ] && [ "$i" -lt 10 ]; do forward; sleep 1; i=$((i + 1)); done
check "killed: nothing lost, sent from the checkpoint" yes "$([ "$(received 'while it hangs')" -ge 1 ] && echo yes || echo no)"
config > "$root/config/vigil.config"

# A rejected login is reported as such.
echo 401 > "$root/mock/status"
forward
check "401: reported" yes "$(reason | grep -q 'permission denied' && echo yes || echo no)"
rm -f "$root/mock/status"
forward

# An answer that is no text at all, where the account's locale is UTF-8
# (backlog 86). The answer's blanks are taken out by tr in that locale, and
# BSD tr stops at a byte that is no character there: read in the code, an
# answer that began with such a byte looked as if it would be empty, and
# an empty answer is a success (13.4.5). Run on macOS 12 and Fedora 44, it
# is refused as it should be: this check keeps it so.
utf8=''
for l in en_US.UTF-8 C.UTF-8; do
    [ -n "$utf8" ] || [ "$(LC_ALL=$l locale charmap 2> /dev/null)" != UTF-8 ] || utf8=$l
done
if [ -n "$utf8" ]; then
    log=$root/logs/jobs/chatty/$(ls "$root/logs/jobs/chatty" | tail -1)
    printf '2026-10-30T15:07:34Z 20261030T150733Z-1 out before an answer that is no text\n' >> "$log"
    printf 'fffe3c68746d6c3e\n' > "$root/mock/reply.hex"
    LC_ALL=$utf8 forward
    check "an answer that is no text, in a UTF-8 locale: a failure, never a success" 'failed yes' "$(status) $(reason | grep -q 'an answer from .* that is not ' && echo yes || echo no)"
    rm -f "$root/mock/reply.hex"
    forward
    check "an answer that is no text: its lines are sent again once the destination answers as it should" 'succeeded 2' "$(status) $(received 'before an answer that is no text')"
fi

# Accepted in part: only the leading records count.
log=$root/logs/jobs/chatty/$(ls "$root/logs/jobs/chatty" | tail -1)
printf '2026-10-30T15:07:35Z 20261030T150733Z-1 out part one\n2026-10-30T15:07:35Z 20261030T150733Z-1 out part two\n' >> "$log"
printf '{"partialSuccess":{"rejectedLogRecords":1}}' > "$root/mock/reply"
: > "$root/mock/requests.log"
forward
check "partial: reported" yes "$(reason | grep -q 'rejected 1 of' && echo yes || echo no)"
rm -f "$root/mock/reply"
: > "$root/mock/requests.log"
forward
check "partial: the rest retried" 0 "$(received 'part one')"
check "partial: the last record resent" 1 "$(received 'part two')"

# An answer Vigil cannot interpret is a failure, never a success.
printf '2026-10-30T15:07:35Z 20261030T150733Z-1 out not understood\n' >> "$log"
echo '<html>ok</html>' > "$root/mock/reply"
forward
check "invalid response: failed" yes "$(reason | grep -q 'not OTLP' && echo yes || echo no)"
rm -f "$root/mock/reply"
: > "$root/mock/requests.log"
forward
check "invalid response: resent" 1 "$(received 'not understood')"

# An incomplete last line waits for its newline.
printf '2026-10-30T15:07:35Z 20261030T150733Z-1 out half a' >> "$log"
: > "$root/mock/requests.log"
forward
check "incomplete line: held back" 0 "$(received 'half a')"
printf ' line\n' >> "$log"
forward
check "incomplete line: sent whole" 1 "$(received 'half a line')"

# Gaps: an unreadable checkpoint sends the file again.
: > "$root/mock/requests.log"
ck=$(ls "$root"/state/logs/*chatty*.checkpoint | head -1)
echo garbage > "$ck"
forward
check "checkpoint reset: sent again" yes "$(yes_no grep -q 'hello from chatty' "$root/mock/requests.log")"
tick
tick
check "checkpoint reset: reported" yes "$(prom '^vigil_logs_gaps_total.*reason="checkpoint_reset"')"

# A checkpoint that cannot be read at all: the same, from the start (13.4.4).
: > "$root/mock/requests.log"
ck=$(ls "$root"/state/logs/*chatty*.checkpoint | head -1)
chmod 000 "$ck"
if [ -r "$ck" ]; then
    chmod 644 "$ck"
    printf '  SKIP  checkpoint unreadable: a file cannot be made unreadable here\n'
else
    forward
    check "checkpoint unreadable: sent again" yes "$(yes_no grep -q 'hello from chatty' "$root/mock/requests.log")"
    check "checkpoint unreadable: written anew" yes "$(yes_no test -r "$ck")"
fi

# A forwarder state with failures and next_try that are not numbers: read
# as none, and the run goes ahead (13.4.3).
printf '2026-10-30T15:07:35Z 20261030T150733Z-1 out after a damaged state\n' >> "$log"
printf '[forwarder]\ndestination = ops\nfailures = many\nnext_try = soon\nchecked_epoch = 0\ntotal = 0\n' > "$root/state/logs/forwarder.state"
: > "$root/mock/requests.log"
tick
check "damaged state: sent" 1 "$(received 'after a damaged state')"
check "damaged state: no failures" 0 "$(sed -n 's/^failures = //p' "$root/state/logs/forwarder.state")"
check "damaged state: no backoff" 0 "$(sed -n 's/^next_try = //p' "$root/state/logs/forwarder.state")"

# A file replaced under its checkpoint.
: > "$root/mock/requests.log"
printf '2026-10-30T15:07:35Z 20261030T150733Z-2 out a new first line\n' > "$log"
forward
check "replaced: sent from the start" 1 "$(received 'a new first line')"
tick
tick
check "replaced: reported" yes "$(prom '^vigil_logs_gaps_total.*reason="replaced"')"

# A file deleted before it was all delivered.
echo 503 > "$root/mock/status"
printf '2026-10-30T15:07:35Z 20261030T150733Z-2 out never delivered\n' >> "$log"
forward
ck=$(ls "$root"/state/logs/*chatty*.checkpoint | head -1)
sed -i.bak 's/^size .*/size        = 999999/' "$ck" && rm -f "$ck.bak"
rm -f "$log" "$root/mock/status"
forward
check "deleted: checkpoint removed" no "$(yes_no test -f "$ck")"
tick
tick
check "deleted: reported" yes "$(prom '^vigil_logs_gaps_total.*reason="deleted"')"

# A new destination starts at the end of every file.
vigil run chatty > /dev/null
config other > "$root/config/vigil.config"
: > "$root/mock/requests.log"
tick
forward
check "destination changed: no history" 0 "$(received 'hello from chatty')"
tick
check "destination changed: reported" yes "$(prom '^vigil_logs_gaps_total.*reason="destination_changed"')"
vigil run chatty > /dev/null
forward
check "destination changed: new lines go there" yes "$(yes_no grep -q '"path": "/other/v1/logs"' "$root/mock/requests.log")"

# Splunk's HEC, with each answer it can give.
config hec > "$root/config/vigil.config"
tick
forward
vigil run chatty > /dev/null
: > "$root/mock/requests.log"
forward
check "splunk: delivered" succeeded "$(status)"
check "splunk: the HEC path" yes "$(yes_no grep -q '"path": "/services/collector/event"' "$root/mock/requests.log")"
check "splunk: the token in its header" yes "$(yes_no grep -qF "\"Authorization\": \"Splunk $VIGIL_IT_HEC_TOKEN\"" "$root/mock/requests.log")"
check "splunk: the record" yes "$(yes_no grep -F '\"sourcetype\":\"vigil:log\"' "$root/mock/requests.log")"
check "splunk: the job named" yes "$(yes_no grep -F '\"job\":\"chatty\"' "$root/mock/requests.log")"
check "splunk: tags as fields" yes "$(yes_no grep -F '\"instance\":\"lg\"' "$root/mock/requests.log")"
check "splunk: events one after another" no "$(yes_no grep -F '}},{' "$root/mock/requests.log")"

vigil run chatty > /dev/null
echo 400 > "$root/mock/status"
printf '{"text":"Invalid data format","code":6,"invalid-event-number":1}' > "$root/mock/reply"
forward
check "splunk: refused" yes "$(reason | grep -q 'HTTP 400' && echo yes || echo no)"
tick
tick
check "splunk: refusal reported" yes "$(prom '^vigil_logs_failures_total.*reason="rejected"')"
echo 200 > "$root/mock/status"
printf '{"text":"Server is busy","code":9}' > "$root/mock/reply"
forward
check "splunk: 200 without code 0 is not accepted" yes "$(reason | grep -q 'not HEC' && echo yes || echo no)"
echo 403 > "$root/mock/status"
printf '{"text":"Token disabled","code":1}' > "$root/mock/reply"
forward
check "splunk: a bad token" yes "$(reason | grep -q 'permission denied' && echo yes || echo no)"
rm -f "$root/mock/status" "$root/mock/reply"
: > "$root/mock/requests.log"
forward
check "splunk: nothing refused is lost" succeeded "$(status)"
check "splunk: resent whole" yes "$(yes_no grep -q 'hello from chatty' "$root/mock/requests.log")"

# Datadog's logs intake.
config dd > "$root/config/vigil.config"
tick
forward
vigil run chatty > /dev/null
: > "$root/mock/requests.log"
forward
check "datadog: delivered" succeeded "$(status)"
check "datadog: the intake path" yes "$(yes_no grep -q '"path": "/api/v2/logs"' "$root/mock/requests.log")"
check "datadog: the key in its header" yes "$(yes_no grep -qF "\"DD-API-KEY\": \"$VIGIL_IT_DD_KEY\"" "$root/mock/requests.log")"
check "datadog: the record" yes "$(yes_no grep -F '\"ddsource\":\"vigil\"' "$root/mock/requests.log")"
check "datadog: tags" yes "$(yes_no grep -F 'instance:lg,' "$root/mock/requests.log")"
check "datadog: the revision" yes "$(yes_no grep -F 'config.revision:' "$root/mock/requests.log")"
vigil run chatty > /dev/null
echo 413 > "$root/mock/status"
forward
check "datadog: too large is refused" yes "$(reason | grep -q 'HTTP 413' && echo yes || echo no)"
rm -f "$root/mock/status"
check "no native credential on disk" "" "$(grep -rlF -e "$VIGIL_IT_HEC_TOKEN" -e "$VIGIL_IT_DD_KEY" "$root/logs" "$root/state" "$root/spool" "$root/metrics" 2>/dev/null)"

# Turned off, nothing more is forwarded.
config ops | sed 's/^destination = ops/destination = ops\nenabled     = false/' > "$root/config/vigil.config"
tick
vigil run chatty > /dev/null
: > "$root/mock/requests.log"
forward
check "disabled: nothing sent" 0 "$(wc -l < "$root/mock/requests.log" | tr -d ' ')"

# Retention: old files go, whole, by the job's own setting if it has one.
printf 'log_retain_days = 99999\n\n[log]\nretain_days = 3\n' >> "$root/config/vigil.config"
mkdir -p "$root/logs/jobs/gone"
for f in supervisor/2020-01-01.log supervisor/2020-01-01.1.log jobs/chatty/2020-01-01.log jobs/quiet/2020-01-01.log jobs/gone/2020-01-01.log; do
    echo old > "$root/logs/$f"
done
tick
check "retention: old supervisor log" no "$(yes_no test -e "$root/logs/supervisor/2020-01-01.log")"
check "retention: its numbered part" no "$(yes_no test -e "$root/logs/supervisor/2020-01-01.1.log")"
check "retention: old job log" no "$(yes_no test -e "$root/logs/jobs/chatty/2020-01-01.log")"
check "retention: a job no longer configured" no "$(yes_no test -e "$root/logs/jobs/gone/2020-01-01.log")"
check "retention: log_retain_days wins" yes "$(yes_no test -e "$root/logs/jobs/quiet/2020-01-01.log")"
check "retention: today's log stays" yes "$(yes_no test -e "$root/logs/supervisor/$(date '+%Y-%m-%d').log")"
check "retention: the status file stays" yes "$(yes_no test -e "$root/logs/supervisor/jobs.log")"

# The size cap: writing continues in the next file, and nothing is cut.
sed -i.bak 's/^retain_days = 3$/retain_days = 3\nmax_file_mb = 1/' "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"
log=$root/logs/jobs/chatty/$(date '+%Y-%m-%d').log
head -c 1100000 /dev/zero | tr '\000' x >> "$log"
size=$(wc -c < "$log")
vigil run chatty > /dev/null
check 'size cap: a full file is left alone' "$size" "$(wc -c < "$log")"
check 'size cap: the run went to the next file' yes "$(yes_no grep -q 'run start' "${log%.log}.1.log")"
slog=$root/logs/supervisor/$(date '+%Y-%m-%d').log
head -c 1100000 /dev/zero | tr '\000' x >> "$slog"
printf '\n' >> "$slog"
tick
tick
check 'size cap: the supervisor moves on too' yes "$(yes_no test -s "${slog%.log}.1.log")"

# The credential is only ever in a header.
check "no credential in logs, state, spool or metrics" "" "$(grep -rlF "$token" "$root/logs" "$root/state" "$root/spool" "$root/metrics" 2>/dev/null)"

if [ "$fail" -gt 0 ]; then
    printf '\nforwarder log:\n'
    cat "$root/logs/jobs/vigil_logs/"*.log 2>/dev/null | tail -30
    printf '\nforwarder state:\n'
    cat "$root/state/logs/forwarder.state" "$root/state/jobs/vigil_logs.state" 2>/dev/null
fi
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
