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
# run-ntp.sh - the ntp pack against a real NTP server and servers wrong on
# purpose, with its evidence kept like the other runs'.
#
#   scripts/run-ntp.sh
#
# chrony (compose.ntp.yaml) serves the host's own clock; fixtures/
# ntp-fixture.py serves one 5 seconds ahead, one 120 seconds behind, one
# not synchronised, one sending a kiss of death, one that is not NTP, and
# one that never answers. The job runs against them all, with a port that
# has nothing and a host that does not exist, and what it read is checked.
# Then tests/integration/service-packs.sh runs the pack through Vigil. The
# other machines run the fixture themselves: SSH tunnels carry no UDP.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: chrony runs in a container'
command -v python3 > /dev/null 2>&1 || die 'python3 not found: the servers wrong on purpose need it'
file=compose.ntp.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-ntp-it.XXXXXX") || exit 1
root=$work/none
dc() { docker compose -p vigil-ntp --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
trap ': > "$work/stop"; dc down -v > /dev/null 2>&1; evidence_save; rm -rf "$work"' EXIT

dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
evidence_start pack-ntp "$bk_dir/$file" "$0" "$@"
os=linux
[ "$(uname -s)" = Darwin ] && os=macos
pack=$bk_repo/packs/ntp/$os/clock.sh

dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'chrony would not start'; }
python3 "$bk_dir/fixtures/ntp-fixture.py" 18124 "$work/stop" > "$work/fixture.log" 2>&1 &
# Until chrony serves time it trusts.
for _ in $(seq 1 60); do NTP_TARGETS=127.0.0.1:18123 bash "$pack" | grep -q '^metric up 1 ' && break; sleep 2; done
printf 'servers  %s; %s\n' "$(dc exec -T ntp chronyd -v | head -n 1)" "$(head -n 1 "$work/fixture.log")"
printf 'bash     %s\n' "$BASH_VERSION"
printf 'clock    %s\n' "$(chronyc -n tracking 2> /dev/null | grep -E '^System time' | sed 's/  */ /g' || echo 'not read')"
echo 'targets  18123 chrony (this clock, stratum 8); 18124 5 s ahead; 18125 120 s behind; 18126 not synchronised; 18127 a kiss of death (RATE); 18128 not NTP; 18129 never answers; 18139 nothing'

# Each server, with what it should read: up_reason.
servers='127.0.0.1:18123=1_ok 127.0.0.1:18124=1_ok 127.0.0.1:18125=1_ok 127.0.0.1:18126=0_unsynchronised 127.0.0.1:18127=0_kiss_of_death 127.0.0.1:18128=0_bad_answer 127.0.0.1:18129=0_timeout 127.0.0.1:18139=0_unreachable no-such-host.invalid=0_no_such_host nope:x=0_bad_target'
targets=$(for x in $servers; do printf '%s ' "${x%=*}"; done)
targets=${targets% }
down=7

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { awk -v m="$1" -v t="target=$2" '$1 == "metric" && $2 == m && (t == "target=" ? NF == 3 : $4 == t) { print $3; exit }' "$work/clock.out"; }
reason() { awk -v t="target=$1" '$1 == "metric" && $2 == "up" && $4 == t { sub(/^reason=/, "", $5); print $5; exit }' "$work/clock.out"; }
# near <value> <want> <within>: yes when the value is within that of want.
near() { awk -v v="$1" -v w="$2" -v d="$3" 'BEGIN { print (v != "" && v - w <= d && w - v <= d) ? "yes" : "no [" v "]" }'; }

say "Every server, as the job prints it."
printf '\n$ NTP_TARGETS=... NTP_TIMEOUT=2 bash packs/ntp/%s/clock.sh\n' "$os"
start=$(date +%s)
NTP_TARGETS=$targets NTP_TIMEOUT=2 bash "$pack" > "$work/clock.out" 2> "$work/clock.err"
printf 'exit %s\n' "$?" >> "$work/clock.err"
secs=$(($(date +%s) - start))
cat "$work/clock.out"
grep -v '^exit 0$' "$work/clock.err"

say "What it read."
check 'the job runs' 'exit 0' "$(tail -n 1 "$work/clock.err")"
check 'every server counted; those down counted' "10 $down" "$(val targets '') $(val targets_down '')"
for x in $servers; do check "${x%=*}" "${x##*=}" "$(val up "${x%=*}")_$(reason "${x%=*}")"; done
check 'chrony: this clock, within 10 ms; its stratum 8; a round trip timed' 'yes 8 yes' "$(near "$(val offset_ms 127.0.0.1:18123)" 0 10) $(val stratum 127.0.0.1:18123) $(near "$(val rtt_ms 127.0.0.1:18123)" 5 5)"
check '5 s ahead: this clock reads 5000 ms behind it (below 0)' yes "$(near "$(val offset_ms 127.0.0.1:18124)" -5000 10)"
check '120 s behind: this clock reads 120000 ms ahead of it (above 0); its stratum 3' 'yes 3' "$(near "$(val offset_ms 127.0.0.1:18125)" 120000 10) $(val stratum 127.0.0.1:18125)"
check 'the largest offset, either way: the one 120 s behind' yes "$(near "$(val max_offset_ms '')" 120000 10)"
check 'not synchronised: its stratum 16; a kiss of death: its code' 'stratum=16 code=RATE' "stratum=$(val stratum 127.0.0.1:18126) $(awk '$2 == "up" && $4 == "target=127.0.0.1:18127" { print $6 }' "$work/clock.out")"
check 'the server that never answers: within NTP_TIMEOUT' yes "$([ "$secs" -lt 10 ] && echo yes || echo "no [$secs]")"
check 'no servers: none counted, the run succeeding' '0 metric targets 0 metric targets_down 0' "$(NTP_TARGETS= bash "$pack" > "$work/none.out" 2>&1; echo "$?" $(cat "$work/none.out"))"

say "The pack through Vigil."
export VIGIL_IT_NTP=$targets VIGIL_IT_NTP_DOWN=$down
bash "$bk_repo/tests/integration/service-packs.sh"
rc=$?

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
