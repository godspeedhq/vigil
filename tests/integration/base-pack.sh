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
# Integration test: the base pack on this machine (SPECIFICATION.md 18.10).
# vigil init turns it on, each job runs, and its metrics reach a backend. The
# twin of Base-Pack.ps1.
#
# Exit code: 0 all passed, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-base.XXXXXX")
work=$(cd "$work" && pwd)
root=$work/root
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
trap 'rm -rf "$work"' EXIT

# A tick starts a sender for anything in the spool, as these tests expect
# (22.4.8); only for supervise, since precheck refuses it.
vigil() { if [ "${1-}" = supervise ]; then VIGIL_TEST_SENDER_BATCH=0 bash "$root/app/vigil" --root "$root" "$@"; else bash "$root/app/vigil" --root "$root" "$@"; fi; }
reports() {
    if grep -q "^$1" "$root/metrics/vigil.prom" 2> /dev/null; then echo yes; else echo no; fi
}

printf 'bash %s on %s\n' "$BASH_VERSION" "$(uname -s)"
case $(uname -s) in Darwin) os=macos ;; *) os=linux ;; esac
mkdir -p "$root/packs/base"
cp -R "$repo/app" "$repo/vendor" "$root/"
cp "$repo/packs/base/pack.config" "$repo/packs/base/$os"/* "$root/packs/base/"

vigil init --instance base --backend file > "$work/out" 2>&1
check 'init turns on the base pack' 0 "$?"
sed 's/^/        /' "$work/out" | grep 'on: '
check 'precheck is happy' 0 "$(vigil precheck > /dev/null 2>&1; echo $?)"

for j in cpu memory disk diskio network load services processes host; do
    vigil run "base_$j" > "$work/out" 2>&1
    rc=$?
    check "base_$j runs" 0 "$rc"
    [ "$rc" -eq 0 ] || sed 's/^/        /' "$work/out"
    grep -h '^[^ ]* [^ ]* out metric' "$root/logs/jobs/base_$j"/*.log 2> /dev/null | sed 's/^[^ ]* [^ ]* out /        /' | head -3
done

# The sender delivers from the spool.
vigil supervise --once > /dev/null 2>&1
sleep 3
vigil supervise --once > /dev/null 2>&1
sleep 3
vigil supervise --once > /dev/null 2>&1
check 'CPU reaches the backend' yes "$(reports system_cpu_used_pct)"
check 'memory reaches the backend' yes "$(reports system_memory_used_pct)"
check 'disk reaches the backend' yes "$(reports system_disk_used_pct)"
check 'network reaches the backend' yes "$(reports system_network_rx_bytes)"
check 'load reaches the backend' yes "$(reports system_load_load1)"
check 'disk I/O reaches the backend' yes "$(reports system_diskio_read_bytes)"
check 'processes reach the backend' yes "$(reports system_processes_memory_bytes)"
check 'the host reaches the backend' yes "$(reports system_host_uptime_seconds)"
check 'the CPU split reaches the backend' yes "$(reports system_cpu_user_pct)"
check 'nothing failed' 0 "$(grep -c 'run end failed' "$root"/logs/jobs/base_*/*.log | awk -F: '{ n += $2 } END { print n + 0 }')"

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
