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
# 1.5.9 notes: a feed on its own, a feed beside a webhook, the sender stopped
# after writing the feed, and entries capping it. Usage: feed-and-webhook.sh <vigil tree>
set -u
tree=$1
r=$(mktemp -d)
export VIGIL_TEST_SENDER_BATCH=0
v() { bash "$tree/app/vigil" --root "$r" "$@"; }
wait_sender() { i=0; while ls "$r/state/locks" 2>/dev/null | grep -q '^vigil_sender\.' && [ $i -lt 120 ]; do sleep 0.5; i=$((i+1)); done; }
count() { if [ -f "$r/feed/changes.atom" ]; then grep -c '<entry>' "$r/feed/changes.atom"; else echo 0; fi; }
posts() { grep -c '"POST' "$r/hook/requests.log" 2>/dev/null || wc -l < "$r/hook/requests.log"; }

mkdir -p "$r/hook"
python3 "$tree/tests/integration/mock-backend.py" "$r/hook" 2> "$r/hook/stderr" &
mock=$!
i=0; while [ ! -s "$r/hook/port" ] && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done
: > "$r/hook/requests.log"
export ALERTS_WEBHOOK_URL="http://127.0.0.1:$(cat "$r/hook/port")/hook"

v init empty --instance demo > /dev/null 2>&1
for j in backup_check disk_space; do
    printf 'exit "$(cat %s/rc.%s)"\n' "$r" "$j" > "$r/scripts/$j.sh"
done
cat >> "$r/config/vigil.config" <<'EOF'

; Atom 1.0 (RFC 4287): RSS readers open it too
[backend.changes]
type = feed

[backend.alerts]
type     = webhook
endpoint = env:ALERTS_WEBHOOK_URL

[job.backup_check]
file      = scripts/backup_check.sh
run_every = 1h
backends  = changes, alerts

[job.disk_space]
file      = scripts/disk_space.sh
run_every = 1h
backends  = changes
EOF

step() {
    echo "$2" > "$r/rc.$1"
    v run "$1" > /dev/null 2>&1
    ${3:+env VIGIL_FAULT=$3} bash "$tree/app/vigil" --root "$r" supervise --once > /dev/null 2>&1
    wait_sender
    printf 'run %-12s exits %s  ->  feed entries: %s   webhook posts: %s\n' "$1" "$2" "$(count)" "$(wc -l < "$r/hook/requests.log" | tr -d ' ')"
    sleep 1
}

echo '$ vigil precheck'
(unset VIGIL_TEST_SENDER_BATCH; v precheck 2>&1 | sed -n '/^Configuration/,$p' | sed "s|$r|<root>|g")
echo
echo '$ sed -n "/backend.changes/,/^\[job.disk/p" config/vigil.config'
sed -n '/^; Atom/,/^\[job.disk_space\]/p' "$r/config/vigil.config" | sed '$d'
echo
echo '== seven runs'
step backup_check 0
step backup_check 0
step backup_check 2
step backup_check 2
step disk_space 1
step disk_space 2
step backup_check 0
echo
echo '$ ls -l feed/'
ls -l "$r/feed" | sed 1d | awk '{print $1, $5, $NF}'
echo
echo '$ cat feed/changes.atom'
cat "$r/feed/changes.atom"
echo
echo '$ cat state/backends/changes.jobs'
cat "$r/state/backends/changes.jobs"
echo
echo '$ python3 -c "...xml.etree: is it Atom?"'
python3 -I -c '
import sys, xml.etree.ElementTree as ET
A = "{http://www.w3.org/2005/Atom}"
f = ET.parse(sys.argv[1]).getroot()
print("root:", f.tag)
print("title:", f.find(A + "title").text)
for e in f.findall(A + "entry"):
    print(" ", e.find(A + "updated").text, e.find(A + "category").get("term").ljust(9), e.find(A + "title").text)
' "$r/feed/changes.atom"
echo
echo '== the sender stops right after writing the feed (VIGIL_FAULT=feed.after_write)'
step backup_check 2 feed.after_write
printf '  still queued for changes: %s\n' "$(ls "$r/spool/backends/changes" 2>/dev/null | wc -l | tr -d ' ')"
echo '$ vigil supervise --once   (the next tick reads the same batch again)'
v supervise --once > /dev/null 2>&1; wait_sender
printf '  feed entries: %s   webhook posts: %s   still queued for changes: %s   entry ids: %s distinct\n' "$(count)" \
    "$(wc -l < "$r/hook/requests.log" | tr -d ' ')" \
    "$(ls "$r/spool/backends/changes" 2>/dev/null | wc -l | tr -d ' ')" \
    "$(grep -o '<id>urn:uuid:[^<]*' "$r/feed/changes.atom" | sed 1d | sort -u | wc -l | tr -d ' ')"
echo
echo '== entries = 2'
awk '{ print } /^type = feed$/ { print "entries = 2" }' "$r/config/vigil.config" > "$r/c.new" && mv "$r/c.new" "$r/config/vigil.config"
step backup_check 0
grep '<title>' "$r/feed/changes.atom"
echo
echo '== what the webhook received'
python3 -I -c '
import json, sys
for line in open(sys.argv[1]):
    line = line.strip()
    if not line: continue
    try:
        d = json.loads(line)
        b = d.get("body", d)
        if isinstance(b, str): b = json.loads(b)
        print(" ", b["text"])
    except Exception as e:
        print("  ?", line[:120])
' "$r/hook/requests.log"
kill "$mock" 2>/dev/null
rm -rf "${r:?}"
