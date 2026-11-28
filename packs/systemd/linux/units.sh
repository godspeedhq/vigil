#!/usr/bin/env bash
#
# units.sh - systemd units: whether each you list is up, its state, how
# often it restarted, how long it has run, its memory; each timer's last
# run and whether it succeeded; and which units have failed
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
# Reads systemd's own view of each unit in SYSTEMD_UNITS (systemctl show,
# which any account may run): whether it is active, its state and sub
# state, and for a service how many times systemd restarted it (a service
# in a crash loop looks active most of the time; its restarts tell), how
# long since it last started, and the memory it uses. For a timer: how long
# since it last fired, and whether the unit it fired last ended in success
# (a nightly backup that fails every night has a timer that is fine).
# And, whatever SYSTEMD_UNITS says, the name of every unit in the failed
# state. The base pack counts them (system.services.failed); this names
# them.
#
# SYSTEMD_UNITS lists the units, separated by spaces: nginx.service,
# backup.timer, docker.socket; a name with no type is a service. Empty, the
# job reports the failed units only.
#
# Metrics:
#   units                the units in SYSTEMD_UNITS
#   units_down           of those, how many are not up
#   up                   1 when the unit is active, else 0; tagged
#                        unit=<its name>, state=<active, inactive, failed,
#                        activating, deactivating, reloading, not_found>
#                        and sub=<systemd's sub state: running, exited,
#                        waiting, listening, auto-restart, dead...>
#   restarts_count       for a service: the times systemd restarted it
#                        since it was last started by hand (a running total)
#   active_seconds       since the unit last became active, when it is
#   memory_bytes         for a service: the memory it uses, where systemd
#                        counts it
#   timer_last_seconds   for a timer: since it last fired (-1: never)
#   timer_last_ok        for a timer: 1 when the unit it fires last ended
#                        in success, else 0; tagged result=<systemd's word:
#                        success, exit-code, signal, timeout, core-dump...>
#   failed_unit          1 for each unit in the failed state on this
#                        machine, tagged unit=<its name>, the first 20
#   units_not_shown      units past the first 50, left out
#
# Example output:
#   metric up 1 unit=nginx.service state=active sub=running
#   metric restarts_count 0 unit=nginx.service
#   metric active_seconds 86400 unit=nginx.service
#   metric memory_bytes 9093120 unit=nginx.service
#   metric up 1 unit=backup.timer state=active sub=waiting
#   metric active_seconds 604800 unit=backup.timer
#   metric timer_last_seconds 3600 unit=backup.timer
#   metric timer_last_ok 0 unit=backup.timer result=exit-code
#   metric failed_unit 1 unit=backup.service
#   metric units 2
#   metric units_down 0
#
# Reading the results (starting points: tune them to your units):
#   Healthy  up 1 for every unit; restarts_count steady; timer_last_ok 1;
#            timer_last_seconds within its schedule; no failed_unit.
#   Watch    restarts_count rising (a crash loop, or a service killed and
#            brought back); active_seconds always small (the same);
#            memory_bytes growing run after run.
#   Act      up 0 (state says why: failed, or inactive for a service that
#            should run, or not_found); timer_last_ok 0 (the job it runs
#            is failing); timer_last_seconds past its schedule (it is not
#            firing); any failed_unit.
#
# Requires: bash, systemctl (systemd), awk, date (GNU)
# Exit code: 0, whatever the units; 1 if systemctl is missing, systemd is
#   not running, or it does not answer (it says which)
#
# Example (vigil.config):
#   [job.systemd_units]
#   file        = packs/systemd/units.sh
#   metric_name = systemd
#   run_every   = 1m
#   env         = SYSTEMD_UNITS=nginx.service postgresql.service backup.timer

set -u
export LC_ALL=C

job=units
command -v systemctl > /dev/null 2>&1 || { echo "$job: systemctl not found: this job is for machines run by systemd" >&2; exit 1; }
[ -d /run/systemd/system ] || { echo "$job: systemd is not running here" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-systemd.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
now=$(date +%s)

# tag <text>: as a tag's value: no spaces, quotes or control characters, at
# most 120 characters.
tag() {
    local t=${1//[^A-Za-z0-9@._:\/+-]/_}
    [ -n "$t" ] || t=none
    printf '%s' "${t:0:120}"
}

# show <properties> <units>...: systemctl show, one unit's properties a
# block, its times as seconds since 1970 (systemd 251 and later say so
# themselves; before, in UTC, read by date).
show() {
    local p=$1
    shift
    if systemctl show --timestamp=unix -p "$p" -- "$@" > "$work/show" 2> /dev/null; then
        sed 's/=@\([0-9]*\)$/=\1/' "$work/show"
        return
    fi
    TZ=UTC systemctl show -p "$p" -- "$@" 2> "$work/error" | while IFS= read -r l; do
        case $l in
            ActiveEnterTimestamp=?* | LastTriggerUSec=?*)
                printf '%s=%s\n' "${l%%=*}" "$(date -u -d "${l#*=}" +%s 2> /dev/null)" ;;
            *) printf '%s\n' "$l" ;;
        esac
    done
}

# The units, a name with no type taken as a service.
units=()
n=0
set -f
# shellcheck disable=SC2086
for u in ${SYSTEMD_UNITS-}; do
    n=$((n + 1))
    [ "$n" -gt 50 ] && continue
    case $u in *.*) ;; *) u=$u.service ;; esac
    units+=("$u")
done
set +f

down=0
if [ "${#units[@]}" -gt 0 ]; then
    show Id,LoadState,ActiveState,SubState,Result,NRestarts,ActiveEnterTimestamp,MemoryCurrent,Unit,LastTriggerUSec "${units[@]}" > "$work/units"
    # Nothing read: systemd did not answer (as an account that is not
    # root, systemctl asks it through D-Bus).
    if ! grep -q '^Id=' "$work/units"; then
        echo "$job: systemctl show: $(head -n 1 "$work/error" 2> /dev/null || echo 'no answer from systemd')" >&2
        exit 1
    fi
    # The units the timers fire, and how each last ended.
    awk -F= '$1 == "Id" { id = $2 } $1 == "Unit" && id ~ /\.timer$/ && $2 != "" { print $2 }' "$work/units" | sort -u > "$work/fired"
    : > "$work/results"
    if [ -s "$work/fired" ]; then
        # shellcheck disable=SC2046
        show Id,Result $(cat "$work/fired") | awk -F= '$1 == "Id" { id = $2 } $1 == "Result" { print id, $2 }' > "$work/results"
    fi
    awk -F= -v now="$now" -v results="$work/results" '
        function tag(s) { gsub(/[^A-Za-z0-9@._:\/+-]/, "_", s); if (s == "") s = "none"; return substr(s, 1, 120) }
        BEGIN { while ((getline l < results) > 0) { split(l, r, " "); res[r[1]] = r[2] } }
        function flush() {
            if (id == "") return
            t = "unit=" tag(id)
            state = (load == "not-found") ? "not_found" : act
            up = (act == "active" && load != "not-found") ? 1 : 0
            if (!up) down++
            printf "metric up %d %s state=%s sub=%s\n", up, t, tag(state), tag(ss)
            if (id ~ /\.service$/ && load != "not-found") printf "metric restarts_count %d %s\n", restarts, t
            if (up && enter > 0) printf "metric active_seconds %d %s\n", now - enter, t
            if (id ~ /\.service$/ && mem ~ /^[0-9]+$/ && mem + 0 < 1e18) printf "metric memory_bytes %s %s\n", mem, t
            if (id ~ /\.timer$/ && load != "not-found") {
                printf "metric timer_last_seconds %d %s\n", (last > 0) ? now - last : -1, t
                if (last > 0 && fired != "") {
                    rs = (fired in res) ? res[fired] : "unknown"
                    printf "metric timer_last_ok %d %s result=%s\n", (rs == "success") ? 1 : 0, t, tag(rs)
                }
            }
            id = load = act = ss = mem = fired = ""; restarts = enter = last = 0
        }
        /^$/ { flush(); next }
        { k = $1; v = substr($0, length($1) + 2) }
        k == "Id" { id = v }
        k == "LoadState" { load = v }
        k == "ActiveState" { act = v }
        k == "SubState" { ss = v }
        k == "NRestarts" { restarts = v + 0 }
        k == "ActiveEnterTimestamp" { enter = v + 0 }
        k == "MemoryCurrent" { mem = v }
        k == "Unit" { fired = v }
        k == "LastTriggerUSec" { last = v + 0 }
        END { flush(); print down > "/dev/stderr" }' "$work/units" 2> "$work/down"
    down=$(cat "$work/down")
fi

# Every failed unit, by name.
systemctl list-units --state=failed --all --no-legend --plain 2> /dev/null |
    awk '$1 != "" { if (++k <= 20) { s = $1; gsub(/[^A-Za-z0-9@._:\/+-]/, "_", s); printf "metric failed_unit 1 unit=%s\n", substr(s, 1, 120) } }'

echo "metric units $n"
echo "metric units_down ${down:-0}"
[ "$n" -gt 50 ] && echo "metric units_not_shown $((n - 50))"
exit 0
