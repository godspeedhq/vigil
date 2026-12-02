#!/bin/bash
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Datadog + two webhooks, side by side, against three local stand-ins
# (mock-backend.py): what each received, and each one's outage on its own.
# Usage: webhooks-and-datadog.sh <vigil tree>
set -u
tree=$1
r=$(mktemp -d)
export VIGIL_TEST_SENDER_BATCH=0
v() { bash "$tree/app/vigil" --root "$r" "$@"; }

start_mock() {
    mkdir -p "$r/$1"
    python3 "$tree/tests/integration/mock-backend.py" "$r/$1" 2> "$r/$1/stderr" &
    eval "pid_$1=\$!"
    i=0; while [ ! -s "$r/$1/port" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
    : > "$r/$1/requests.log"
}
start_mock dd; start_mock chat; start_mock oncall
export DD_API_KEY="demo-key-not-real"
export ALERTS_WEBHOOK_URL="http://127.0.0.1:$(cat $r/chat/port)/hook"
export ONCALL_WEBHOOK_URL="http://127.0.0.1:$(cat $r/oncall/port)/hook"

v init empty --instance demo > /dev/null 2>&1
for j in backup_check disk_report cpu; do
    printf 'echo "metric value 1"\nexit "$(cat %s/rc.%s)"\n' "$r" "$j" > "$r/scripts/$j.sh"
    echo 0 > "$r/rc.$j"
done
cat >> "$r/config/vigil.config" <<EOF

[backend.datadog]
type     = datadog
endpoint = http://127.0.0.1:$(cat $r/dd/port)
api_key  = env:DD_API_KEY

[backend.alerts]
type     = webhook
endpoint = env:ALERTS_WEBHOOK_URL

[backend.oncall]
type     = webhook
endpoint = env:ONCALL_WEBHOOK_URL

[job.backup_check]
file      = scripts/backup_check.sh
run_every = 1h
backends  = datadog, alerts, oncall

[job.disk_report]
file      = scripts/disk_report.sh
run_every = 1h
backends  = datadog, alerts

[job.cpu]
file      = scripts/cpu.sh
run_every = 1h
backends  = datadog
EOF

sender_wait() {
    i=0; while ls "$r/state/locks" 2>/dev/null | grep -q '^vigil_sender\.' && [ $i -lt 120 ]; do sleep 0.5; i=$((i+1)); done
}
tick() { v supervise --once > /dev/null 2>&1; sender_wait; }
runjob() { echo "$2" > "$r/rc.$1"; v run "$1" > /dev/null 2>&1; }

# Lines received since the last report, per receiver.
seen_dd=0 seen_chat=0 seen_oncall=0
report() {
    python3 -I "$(dirname "$0")/report.py" "$r" "$seen_dd" "$seen_chat" "$seen_oncall" > "$r/report.out"
    grep -v '^#' "$r/report.out"
    eval "$(sed -n 's/^#\(.*\)=\(.*\)/seen_\1=\2/p' "$r/report.out")"
}
queues() {
    for b in datadog alerts oncall; do
        printf '  queued for %-9s %s\n' "$b" "$(ls "$r/spool/backends/$b" 2>/dev/null | wc -l)"
    done
}

echo '$ vigil precheck'
(unset VIGIL_TEST_SENDER_BATCH; v precheck 2>&1 | sed -n '/^Configuration/,$p' | sed "s|$r|<root>|g")
echo

echo '== 1. all three jobs succeed'
runjob backup_check 0; runjob disk_report 0; runjob cpu 0; tick
report
echo
echo '== 2. all three jobs fail (exit 2)'
runjob backup_check 2; runjob disk_report 2; runjob cpu 2; tick
report
echo
echo '== 3. they fail again'
runjob backup_check 2; runjob disk_report 2; runjob cpu 2; tick
report
echo
echo '== 4. alerts is down (answers 500); backup_check recovers'
echo 500 > "$r/chat/status"
runjob backup_check 0; tick
report
queues
grep -h 'alerts' "$r"/logs/jobs/vigil_sender/*.log | tail -n 1 | sed 's/^/  sender log: /'
echo
echo '== 5. alerts is back'
rm -f "$r/chat/status"; sleep 6; tick
report
queues
echo
echo '== 6. datadog is down (answers 503); disk_report recovers'
echo 503 > "$r/dd/status"
runjob disk_report 0; tick
report
queues
grep -h 'datadog' "$r"/logs/jobs/vigil_sender/*.log | tail -n 1 | sed 's/^/  sender log: /'
echo
echo '== 7. datadog is back'
rm -f "$r/dd/status"; sleep 6; tick
report
queues
echo
echo '== what each webhook remembers'
for b in alerts oncall; do echo "state/backends/$b.jobs:"; sed 's/^/  /' "$r/state/backends/$b.jobs"; done
echo
echo '== a misspelt name'
sed -i 's/^backends  = datadog, alerts$/backends  = datadog, alrets/' "$r/config/vigil.config"
echo '$ vigil precheck'
(unset VIGIL_TEST_SENDER_BATCH; v precheck 2>&1 | sed -n '/^Configuration/,/^$/p;/precheck failed/p' | sed "s|$r|<root>|g")
kill $pid_dd $pid_chat $pid_oncall
rm -rf "$r"
