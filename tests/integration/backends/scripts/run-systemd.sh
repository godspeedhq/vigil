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
# run-systemd.sh - the systemd pack against a machine run by systemd, with
# units in each kind of trouble, its evidence kept like the other runs'.
#
#   scripts/run-systemd.sh
#
# It starts compose.systemd.yaml (Fedora, systemd its first process) and
# waits until the timers have fired and the service in a crash loop has
# been restarted. The pack runs in it as the account vigil, and what it
# read of each unit is checked: running, stopped, failed, restarting,
# timers that succeed, fail and have never fired, a socket, a unit that
# does not exist; and the failed units by name. Then a service is restarted
# by hand, and how long it has run starts again. Then the pack runs where
# systemd does not, and says so. Then tests/integration/service-packs.sh
# runs the pack through Vigil, in the machine as vigil. Last, D-Bus stops,
# and the job says systemd did not answer.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: systemd runs in a container'
file=compose.systemd.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-systemd-it.XXXXXX") || exit 1
root=$work/none
export SYSTEMD_REPO=$bk_repo
dc() { docker compose -p vigil-systemd --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
trap 'dc down -v > /dev/null 2>&1; evidence_save; rm -rf "$work"' EXIT

dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
evidence_start pack-systemd "$bk_dir/$file" "$0" "$@"
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the machine would not start'; }
# Until systemd has started (degraded: broken.service fails on purpose),
# both timers have fired, and flappy.service has been restarted twice.
for _ in $(seq 1 90); do
    s=$(dc exec -T host systemctl is-system-running 2> /dev/null)
    case $s in running | degraded) ;; *) sleep 1; continue ;; esac
    [ "$(dc exec -T host systemctl show -p NRestarts --value flappy.service 2> /dev/null)" -ge 2 ] 2> /dev/null || { sleep 1; continue; }
    dc exec -T host systemctl show -p Result --value backup.service 2> /dev/null | grep -q exit-code || { sleep 1; continue; }
    dc exec -T host systemctl show -p LastTriggerUSec --value nightly.timer 2> /dev/null | grep -q . && break
    sleep 1
done
printf 'machine  %s; %s, as its first process\n' "$(dc exec -T host sh -c '. /etc/os-release; echo "$PRETTY_NAME"')" "$(dc exec -T host systemctl --version | head -n 1)"
printf 'state    %s\n' "$(dc exec -T host systemctl is-system-running 2> /dev/null)"
echo 'units    web (running), stopped (not started), broken (fails at once), flappy (exits after 2 s, restarted every second), nightly.timer (its service succeeds), backup.timer (its service fails), never.timer (due in 2099), echo.socket, missing (does not exist)'

units='web stopped.service broken flappy nightly.timer backup.timer never.timer echo.socket missing'

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
# val <out> <metric> <unit>: its value; tags <out> <metric> <unit>: its
# other tags.
val() { awk -v m="$2" -v t="unit=$3" '$1 == "metric" && $2 == m && (t == "unit=" ? NF == 3 : $4 == t) { print $3; exit }' "$work/$1.out"; }
tags() { awk -v m="$2" -v t="unit=$3" '$1 == "metric" && $2 == m && $4 == t { $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); print; exit }' "$work/$1.out"; }
between() { awk -v v="$1" -v a="$2" -v b="$3" 'BEGIN { print (v != "" && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
run() {
    printf '\n$ SYSTEMD_UNITS="%s" bash packs/systemd/linux/units.sh   (as vigil%s)\n' "${2:-}" "${3:+; $3}"
    dc exec -T -u vigil -e SYSTEMD_UNITS="${2:-}" host bash /repo/packs/systemd/linux/units.sh > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    cat "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}

say "Every unit, as the job prints it."
run all "$units"
say "What it read."
check 'it runs as vigil, an account with no rights over systemd' 'exit 0' "$(tail -n 1 "$work/all.err")"
fdown=$(( 1 - $(val all up flappy.service | grep . || echo 1) ))
check 'every unit counted; those not up counted (flappy is between two restarts, or not)' "9 $((3 + fdown))" "$(val all units '') $(val all units_down '')"
check 'web: up, running, never restarted, its time and memory read' '1 state=active sub=running 0 yes yes' "$(val all up web.service) $(tags all up web.service) $(val all restarts_count web.service) $(between "$(val all active_seconds web.service)" 0 600) $(between "$(val all memory_bytes web.service)" 1 1e9)"
check 'stopped: not up, inactive' '0 state=inactive sub=dead' "$(val all up stopped.service) $(tags all up stopped.service)"
check 'broken: not up, failed' '0 state=failed sub=failed' "$(val all up broken.service) $(tags all up broken.service)"
check 'flappy: restarted again and again' yes "$(between "$(val all restarts_count flappy.service)" 2 1000)"
check 'nightly.timer: up, waiting; fired within the last 25 s; its service succeeded' '1 state=active sub=waiting yes 1 result=success' "$(val all up nightly.timer) $(tags all up nightly.timer) $(between "$(val all timer_last_seconds nightly.timer)" 0 25) $(val all timer_last_ok nightly.timer) $(tags all timer_last_ok nightly.timer)"
check 'backup.timer: up, fired; its service failed, and how' '1 yes 0 result=exit-code' "$(val all up backup.timer) $(between "$(val all timer_last_seconds backup.timer)" 0 25) $(val all timer_last_ok backup.timer) $(tags all timer_last_ok backup.timer)"
check 'never.timer: up, never fired, so no last result' '1 -1 none' "$(val all up never.timer) $(val all timer_last_seconds never.timer) $(val all timer_last_ok never.timer | grep . || echo none)"
check 'echo.socket: up, listening' '1 state=active sub=listening' "$(val all up echo.socket) $(tags all up echo.socket)"
check 'missing: a name with no type is a service; not found' '0 state=not_found sub=dead' "$(val all up missing.service) $(tags all up missing.service)"
check 'the failed units, by name: broken and backup; not flappy, which systemd restarts' 'yes yes no' "$(for u in broken.service backup.service flappy.service; do grep -q "^metric failed_unit 1 unit=$u$" "$work/all.out" && echo yes || echo no; done | tr '\n' ' ' | sed 's/ $//')"

say "No units listed: the failed units only."
run none ''
check 'none counted; the failed units still named' '0 0 yes' "$(val none units '') $(val none units_down '') $(grep -q '^metric failed_unit 1 unit=broken.service$' "$work/none.out" && echo yes || echo no)"

say "web.service is restarted by hand."
sleep 3
dc exec -T host systemctl restart web.service
run restart 'web' 'after systemctl restart web'
check 'how long it has run starts again' yes "$(between "$(val restart active_seconds web.service)" 0 2)"

say "Where systemd does not run: a container of the same image, with no systemd in it."
printf '\n$ bash packs/systemd/linux/units.sh   (no systemd)\n'
docker run --rm -v "$bk_repo:/repo:ro,z" vigil-it-systemd:1 bash /repo/packs/systemd/linux/units.sh > "$work/nosd.out" 2> "$work/nosd.err"
echo "exit $?" >> "$work/nosd.err"
cat "$work/nosd.out" "$work/nosd.err"
check 'it fails, and says why' 'exit 1 yes' "$(tail -n 1 "$work/nosd.err") $(grep -q 'systemd is not running here' "$work/nosd.err" && echo yes || echo no)"

say "The pack through Vigil, in the machine as vigil."
dc exec -T -u vigil -e VIGIL_IT_SYSTEMD="$units" -e VIGIL_IT_SYSTEMD_FAILED=broken.service host bash /repo/tests/integration/service-packs.sh
rc=$?

say "D-Bus stops: an account that is not root asks systemd through it."
dc exec -T host sh -c 'systemctl stop dbus-broker.socket dbus-broker.service dbus.socket 2> /dev/null; true'
run nobus 'web' 'D-Bus stopped'
check 'it fails, and says systemd did not answer' 'exit 1 yes' "$(tail -n 1 "$work/nobus.err") $(grep -q '^units: systemctl show: ' "$work/nobus.err" && echo yes || echo no)"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
