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
# 1.5.9 notes, part 2: a job's journey through every outcome, a quiet day,
# the feed published from a web folder, and how big 50 entries get.
# Usage: outcomes-quiet-published-size.sh <vigil tree>
set -u
tree=$1
r=$(mktemp -d)
export VIGIL_TEST_SENDER_BATCH=0
v() { bash "$tree/app/vigil" --root "$r" "$@"; }
wait_sender() { i=0; while ls "$r/state/locks" 2>/dev/null | grep -q '^vigil_sender\.' && [ $i -lt 120 ]; do sleep 0.5; i=$((i+1)); done; }
feed=$r/www/vigil/changes.atom
count() { if [ -f "$feed" ]; then grep -c '<entry>' "$feed"; else echo 0; fi; }

v init empty --instance demo > /dev/null 2>&1
cat > "$r/scripts/nightly.sh" <<EOF
rc=\$(cat $r/rc.nightly)
if [ "\$rc" = hang ]; then sleep 60; fi
exit "\$rc"
EOF
printf 'exit "$(cat %s/rc.flip)"\n' "$r" > "$r/scripts/flip.sh"
cat >> "$r/config/vigil.config" <<EOF

[backend.changes]
type = feed
; written where the web server already serves from
path = $r/www/vigil/changes.atom

[job.nightly]
file        = scripts/nightly.sh
run_every   = 1h
exit_codes  = nagios
max_runtime = 3s
grace       = 1s

[job.flip]
file      = scripts/flip.sh
run_every = 1h
EOF

step() {
    echo "$2" > "$r/rc.$1"
    if [ "$2" = hang ]; then
        v run "$1" > "$r/run.out" 2>&1 &
        sleep 5
        v supervise --once > /dev/null 2>&1
        wait
    else
        v run "$1" > "$r/run.out" 2>&1
    fi
    v supervise --once > /dev/null 2>&1
    wait_sender
    printf '%-15s %-46s entries: %s\n' "$3" "$(head -n 1 "$r/run.out" | sed 's/, run [^ ]*$//')" "$(count)"
    sleep 1
}

echo '$ sed -n "/backend.changes/,/^grace/p" config/vigil.config'
sed -n '/^\[backend.changes\]/,/^grace/p' "$r/config/vigil.config" | sed "s|$r|/srv|g"
echo
echo '== one job, every outcome'
step nightly 0 'exits 0'
step nightly 1 'exits 1'
step nightly 1 'exits 1 again'
step nightly 2 'exits 2'
step nightly hang 'hangs'
step nightly 3 'exits 3'
step nightly 2 'exits 2'
step nightly 0 'exits 0'
echo
echo '== the feed, read as a list'
python3 -I -c '
import sys, xml.etree.ElementTree as ET
A = "{http://www.w3.org/2005/Atom}"
for e in ET.parse(sys.argv[1]).getroot().findall(A + "entry"):
    print(" ", e.find(A + "category").get("term").ljust(9), e.find(A + "title").text)
' "$feed"
echo
echo '== a quiet day'
before=$(stat -c '%y' "$feed")
for i in 1 2 3; do step nightly 0 'exits 0'; done
after=$(stat -c '%y' "$feed")
echo "  modified before: $before"
echo "  modified after:  $after"
echo
echo '== published from a web folder'
( cd "$r/www" && exec python3 -m http.server 8799 --bind 127.0.0.1 > /dev/null 2>&1 ) &
srv=$!
sleep 1
echo '$ curl -sI http://127.0.0.1:8799/vigil/changes.atom'
curl -sI http://127.0.0.1:8799/vigil/changes.atom | grep -i -E '^(HTTP|content-type|content-length)' | tr -d '\r'
echo '$ curl -s http://127.0.0.1:8799/vigil/changes.atom | grep -c "<entry>"'
curl -s http://127.0.0.1:8799/vigil/changes.atom | grep -c '<entry>'
kill "$srv" 2>/dev/null
echo
echo '== how big does it get? 60 changes, the default 50 kept'
t0=$(date +%s)
for i in $(seq 1 60); do
    if [ $((i % 2)) -eq 1 ]; then echo 2 > "$r/rc.flip"; else echo 0 > "$r/rc.flip"; fi
    v run flip > /dev/null 2>&1
    v supervise --once > /dev/null 2>&1
    wait_sender
done
t1=$(date +%s)
printf '  60 changes in %ss\n' "$((t1 - t0))"
printf '  entries in the feed: %s\n' "$(count)"
printf '  kept in state/backends/changes.feed: %s lines\n' "$(wc -l < "$r/state/backends/changes.feed" | tr -d ' ')"
printf '  feed size: %s bytes\n' "$(wc -c < "$feed" | tr -d ' ')"
printf '  entry ids, distinct: %s\n' "$(grep -o '<id>urn:uuid:[^<]*' "$feed" | sed 1d | sort -u | wc -l | tr -d ' ')"
rm -rf "${r:?}"
