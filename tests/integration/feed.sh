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
# Integration test: the feed backend (SPECIFICATION.md 15.3). The webhook's
# changes, written as an Atom feed: well-formed, with what RFC 4287 requires,
# an entry when a job's run ends differently from its last one and none
# otherwise, at most 'entries' of them, and never one twice, even when the
# sender stops after writing the feed. Twin of Feed.ps1.

set -u
export VIGIL_TEST_SENDER_BATCH=0

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
vigil_cmd=$repo/app/vigil
root=${TMPDIR:-/tmp}/vigil-feed.$$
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

vigil() {
    if [ "${1-}" = precheck ]; then (unset VIGIL_TEST_SENDER_BATCH; "$BASH" "$vigil_cmd" --root "$root" "$@"); return; fi
    "$BASH" "$vigil_cmd" --root "$root" "$@"
}

senders() {
    local i=0
    while ls "$root/state/locks" 2> /dev/null | grep -q '^vigil_sender\.' && [ "$i" -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
}

# A run of job $1 that exits $2, then a tick and its sender.
run() {
    printf '%s\n' "$2" > "$root/rc.$1"
    vigil run "$1" > /dev/null 2>&1
    vigil supervise --once > /dev/null 2>&1
    senders
}

# The feed at $1, read as Atom: "bad <why>" when it is not well-formed or
# misses what RFC 4287 requires, else one line for the feed (feed|id|title)
# and one per entry (entry|id|title|updated|category|content's first
# line|content's type).
atom() {
    "$python" -c '
import re, sys, xml.etree.ElementTree as ET
A = "{http://www.w3.org/2005/Atom}"
try:
    f = ET.parse(sys.argv[1]).getroot()
except Exception as e:
    print("bad parse", e); sys.exit()
if f.tag != A + "feed":
    print("bad root", f.tag); sys.exit()
for k in ("id", "title", "updated"):
    if f.find(A + k) is None or not (f.find(A + k).text or "").strip():
        print("bad feed", k); sys.exit()
if f.find(A + "author/" + A + "name") is None:
    print("bad author"); sys.exit()
t = re.compile(r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")
if not t.match(f.find(A + "updated").text):
    print("bad updated", f.find(A + "updated").text); sys.exit()
print("feed|%s|%s" % (f.find(A + "id").text, f.find(A + "title").text))
for e in f.findall(A + "entry"):
    for k in ("id", "title", "updated", "content"):
        if e.find(A + k) is None:
            print("bad entry", k); sys.exit()
    if not t.match(e.find(A + "updated").text):
        print("bad entry updated"); sys.exit()
    c = e.find(A + "category")
    print("entry|%s|%s|%s|%s|%s" % (e.find(A + "id").text, e.find(A + "title").text, e.find(A + "updated").text,
                                   c.get("term") if c is not None else "", e.find(A + "content").text.split("<br>")[0] + "|" + e.find(A + "content").get("type")))
' "$1"
}
entries() { atom "$feed" | grep -c '^entry|'; }
titles() { atom "$feed" | awk -F '|' '$1 == "entry" { print $3 }'; }

cleanup() {
    rm -rf "$root"
}
trap cleanup EXIT

printf 'bash %s\n' "$BASH_VERSION"
python=''
for p in python3 python; do
    if "$p" -c 'import xml.etree.ElementTree' > /dev/null 2>&1; then
        python=$p
        break
    fi
done
[ -n "$python" ] || { echo "needs python3"; exit 1; }
mkdir -p "$root/config" "$root/scripts"
root=$(cd "$root" && pwd)
case $(uname -s) in
    MINGW* | MSYS* | CYGWIN*) feed=$(cygpath -m "$root/feed/changes.atom") ;;
    *) feed=$root/feed/changes.atom ;;
esac

printf 'exit "$(cat "$1")"\n' > "$root/scripts/rc.sh"
# The jobs are run by hand, never by their schedule: with run_every = 1h a
# slot came due when the suite ran across the top of an hour, the tick ran
# the job itself, with no exit code to read yet, and its "first run" was
# no longer the first.
cat > "$root/config/vigil.config" <<EOF
[vigil]
instance = fd

[scheduler]
tick = 1s

[backend.changes]
type = feed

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

echo '== the feed'
run flaky 0
check 'written at feed/<name>.atom' yes "$([ -f "$root/feed/changes.atom" ] && echo yes || echo no)"
check 'well-formed Atom, with what RFC 4287 requires' feed "$(atom "$feed" | head -n 1 | cut -d '|' -f 1)"
check 'its title names the instance and host' yes "$(atom "$feed" | head -n 1 | grep -Eq '^feed\|urn:uuid:[0-9a-f-]{36}\|Vigil: fd on .+$' && echo yes || echo no)"
fid=$(atom "$feed" | head -n 1 | cut -d '|' -f 2)
# The same id as the PowerShell twin's for the same text (Feed.ps1 checks it too).
check 'its ids, as the PowerShell twin makes them' dfcb1a8f-aa0b-8cf0-8e85-6c49d6a632da "$(. "$repo/app/lib/posix/backends.sh"; _vigil_feed_uuid 'feed demo fedora changes'; printf '%s' "$_vb_uuid")"

echo '== on a change, never twice'
check 'a first success: no entry' 0 "$(entries)"
run flaky 0
check 'a second success: no entry' 0 "$(entries)"
run flaky 2
check 'a failure after a success: an entry' 1 "$(entries)"
check 'said for a person' yes "$(titles | head -n 1 | grep -Eq '^flaky on [^ ]+ is now failed \(exit code 2\), was succeeded$' && echo yes || echo no)"
check 'its outcome as its category' failed "$(atom "$feed" | awk -F '|' '$1 == "entry" { print $5; exit }')"
check 'its details as HTML, a line each' 'job: flaky|html' "$(atom "$feed" | awk -F '|' '$1 == "entry" { print $6 "|" $7; exit }')"
check 'the HTML escaped as text' yes "$(grep -q '<content type="html">job: flaky&lt;br&gt;' "$feed" && echo yes || echo no)"
check 'its id a UUID, version 8' yes "$(atom "$feed" | awk -F '|' '$1 == "entry" { print $2; exit }' | grep -Eq '^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' && echo yes || echo no)"
run flaky 2
check 'the same failure again: nothing more' 1 "$(entries)"
run flaky 0
check 'the recovery: an entry, newest first' yes "$(titles | head -n 1 | grep -Eq '^flaky on [^ ]+ is now succeeded, was failed$' && echo yes || echo no)"
run newbad 3
check "a job's first run, failing: an entry" 1 "$(titles | grep -Ec '^newbad on [^ ]+ is now failed \(exit code 3\)$')"
check 'three entries in all' 3 "$(entries)"
check 'the feed keeps its id' "$fid" "$(atom "$feed" | head -n 1 | cut -d '|' -f 2)"
check 'every entry its own id' 3 "$(atom "$feed" | awk -F '|' '$1 == "entry" { print $2 }' | sort -u | wc -l | tr -d ' ')"

echo '== the sender stops after writing the feed'
printf '2\n' > "$root/rc.flaky"
vigil run flaky > /dev/null 2>&1
VIGIL_FAULT=feed.after_write vigil supervise --once > /dev/null 2>&1
senders
check 'the entry is written' 4 "$(entries)"
check 'its events are still queued' yes "$(ls "$root/spool/backends/changes" 2> /dev/null | grep -q -- '-flaky-' && echo yes || echo no)"
vigil supervise --once > /dev/null 2>&1
senders
check 'read again: not written twice' 4 "$(entries)"
check 'the queue is empty' 0 "$(ls "$root/spool/backends/changes" 2> /dev/null | wc -l | tr -d ' ')"
check 'still well-formed' feed "$(atom "$feed" | head -n 1 | cut -d '|' -f 1)"

echo '== two changes in one batch'
printf '0\n' > "$root/rc.newbad"
printf '0\n' > "$root/rc.flaky"
vigil run newbad > /dev/null 2>&1
vigil run flaky > /dev/null 2>&1
vigil supervise --once > /dev/null 2>&1
senders
check 'both written' 6 "$(entries)"
# Times are in whole seconds: two runs that end in the same one may come in
# either order.
check 'both newest' 'flaky|newbad|' "$(titles | head -n 2 | sed 's/ .*//' | sort | tr '\n' '|')"

echo '== entries'
awk '{ print } /^type = feed$/ { print "entries = 2" }' "$root/config/vigil.config" > "$root/config/vigil.config.new"
mv "$root/config/vigil.config.new" "$root/config/vigil.config"
run flaky 2
check 'at most entries, the newest kept' 2 "$(entries)"
check 'the newest first' yes "$(titles | head -n 1 | grep -Eq '^flaky on [^ ]+ is now failed \(exit code 2\), was succeeded$' && echo yes || echo no)"

echo '== validation'
v=$root/v
mkdir -p "$v/config"
printf '[backend.changes]\ntype = feed\n' > "$v/config/vigil.config"
check 'a feed needs nothing more' yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q '^  no problems$' && echo yes || echo no)"
printf '[backend.changes]\ntype = feed\nentries = 0\n' > "$v/config/vigil.config"
check 'entries at least 1' yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q "'entries' must be a whole number from 1 to 1000: 0 (E_INTEGER)" && echo yes || echo no)"
printf '[backend.changes]\ntype = feed\nentries = 1001\n' > "$v/config/vigil.config"
check 'entries at most 1000' yes "$("$BASH" "$vigil_cmd" --root "$v" precheck 2>&1 | grep -q "'entries' must be a whole number from 1 to 1000: 1001 (E_INTEGER)" && echo yes || echo no)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
