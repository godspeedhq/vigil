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
# run-restic.sh - the restic pack against restic repositories in trouble on
# purpose, with its evidence kept like the other runs'.
#
#   scripts/run-restic.sh
#
# It starts compose.restic.yaml: restic's REST server, with a user for the
# backups and one for the monitor, and a client ("web01") that backs up to
# it, and to repositories of its own. In trouble on purpose:
# - web, on the REST server: two hosts' snapshots, web02's two days old; a
#   backup killed (SIGKILL) part way, which leaves no snapshot and its lock,
#   and the prune after it refused; and a backup that runs while the pack
#   reads, and must not be disturbed by it;
# - db, a folder: its last snapshot three days old, read by vigil through
#   the group restic (a group-readable repository, restic 0.14 on);
# - text, a folder: data that compresses;
# - stuck, a folder: a prune killed (SIGKILL), its exclusive lock left, and
#   the backups after it refused; still refused once the lock is stale (31
#   minutes on), until restic unlock removes it;
# - private: made without the group, which vigil cannot read.
# Then a wrong password, a wrong login to the REST server, repositories not
# there, a port where nothing listens, a host not there, no repository
# set, and restic 0.20.0, 0.19.1, 0.17.3 and 0.16.5. Then
# tests/integration/service-packs.sh runs the pack through Vigil, in the
# client, as vigil. The passwords are made here, into this run's own
# folder, and kept out of the evidence. VIGIL_IT_RESTIC_HOLD (below) keeps
# the servers up for other machines' tests. VIGIL_IT_RESTIC_STALE=0 skips
# the 31 minutes' wait for a stale lock.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: the server and client run in containers'
command -v openssl > /dev/null 2>&1 || die 'openssl not found: it makes the passwords'
file=compose.restic.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-restic-it.XXXXXX") || exit 1
chmod 700 "$work"
root=$work/none
export RESTIC_IT_DIR=$work/auth
mkdir -p "$RESTIC_IT_DIR"
dc() { docker compose -p vigil-restic --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
# The passwords, each a value the evidence must not hold.
secrets() { cat "$work"/secret.* 2> /dev/null; }
trap 'dc down -v > /dev/null 2>&1; evidence_save $(secrets); rm -rf "$work"' EXIT
for n in web db text stuck half private wrong rest-backup rest-monitor; do (umask 077 && openssl rand -hex 16 > "$work/secret.$n"); done
# The REST server's users, before it starts: it reads them then.
{
    for u in backup monitor; do
        docker run --rm --entrypoint htpasswd restic/rest-server:0.15.0 -B -b -n "$u" "$(cat "$work/secret.rest-$u")" | grep .
    done
} > "$RESTIC_IT_DIR/htpasswd" 2> "$work/htpasswd.err" || { cat "$work/htpasswd.err"; die 'the users would not be made'; }
chmod 755 "$RESTIC_IT_DIR" && chmod 644 "$RESTIC_IT_DIR/htpasswd"

evidence_start pack-restic "$bk_dir/$file" "$0" "$@"
dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the server and client would not start'; }
c=$(dc ps -q client)
W=rest:http://rest:8000/web

# as <user> <repository password> <REST user> <command>: a shell in the
# client, the passwords (secret.<name>) on its standard input, never on a
# command line.
as() {
    local u=$1 pw=$2 ru=$3
    shift 3
    {
        if [ -n "$pw" ]; then cat "$work/secret.$pw"; else echo; fi
        if [ -n "$ru" ]; then cat "$work/secret.rest-$ru"; else echo; fi
    } | docker exec -i -u "$u" ${ru:+-e RESTIC_REST_USERNAME=$ru} "$c" bash -c 'read -r RESTIC_PASSWORD; read -r RESTIC_REST_PASSWORD; export RESTIC_PASSWORD RESTIC_REST_PASSWORD; [ -n "$RESTIC_PASSWORD" ] || unset RESTIC_PASSWORD; [ -n "$RESTIC_REST_PASSWORD" ] || unset RESTIC_REST_PASSWORD; '"$*"
}
say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { grep -E "^metric $2 [^ ]+( .*)?$3" "$work/$1.out" | head -n 1 | awk '{ print $3 }'; }
least() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a) ? "yes" : "no [" v "]" }'; }
between() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" -v b="$5" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
has() { grep -qE "^metric $2( |$).*$3" "$work/$1.out" && echo yes || echo no; }
code() { tail -n 1 "$work/$1.err" | awk '{ print $2 }'; }
said() { grep -q -- "$2" "$work/$1.err" && echo yes || echo no; }
# job <name> <out> <repository password> <REST user> <env...>: a job of the
# pack, as vigil; its output in $work/<out>.out and .err, the last line of
# .err its exit code.
job() {
    local j=$1 o=$2 pw=$3 ru=$4 e=''
    shift 4
    for x in "$@"; do e="$e $x"; done
    printf '\n$%s bash packs/restic/linux/%s.sh   (as vigil%s%s)\n' "$e" "$j" "${pw:+, RESTIC_PASSWORD of $pw}" "${ru:+, REST user $ru}"
    as vigil "$pw" "$ru" "env $e bash /tmp/pack/$j.sh" > "$work/$o.out" 2> "$work/$o.err"
    printf 'exit %s\n' "$?" >> "$work/$o.err"
    cat "$work/$o.out"
    grep -v '^exit 0$' "$work/$o.err"
}
docker cp "$bk_repo/packs/restic/linux/." "$c:/tmp/pack"
docker exec "$c" chmod -R a+rX /tmp/pack
ago() { docker exec "$c" date -d "$1" '+%Y-%m-%d %H:%M:%S'; }
for _ in $(seq 1 30); do docker exec "$c" curl -s -o /dev/null http://rest:8000/ 2> /dev/null && break; sleep 1; done

say 'The client'"'"'s restic, and restic'"'"'s own builds.'
docker exec "$c" bash -c 'for r in restic /opt/restic/*; do printf "  %-22s %s\n" "$r" "$($r version | cut -d" " -f1-2)"; done'

say 'web, on the REST server: web01 twice (a file changed, one new between), web02 two days ago.'
docker exec "$c" bash -c 'mkdir -p /data/site /data/big && head -c 400000 /dev/urandom > /data/site/a && echo one > /data/site/b && head -c 3000000 /dev/urandom > /data/big/x'
as root web backup "restic -r $W init" > /dev/null && echo 'web: initialised'
as root web backup "restic -r $W backup /data/site -q" && echo 'web01: backup 1'
docker exec "$c" bash -c 'echo two > /data/site/b && echo new > /data/site/c'
as root web backup "restic -r $W backup /data/site -q" && echo 'web01: backup 2'
as root web backup "restic -r $W backup /data/site -q --host web02 --time '$(ago '2 days ago')'" && echo 'web02: backup, dated 2 days ago'
job snapshots web.snapshots web monitor RESTIC_REPOSITORY=$W
check 'web: up, 3 snapshots of 2 hosts' '1 3 2' "$(val web.snapshots up '') $(val web.snapshots snapshots '') $(val web.snapshots hosts '')"
check 'web: web01 seconds ago, web02 2 days ago' 'yes yes' "$(between web.snapshots host_last_snapshot_seconds host=web01 0 600) $(between web.snapshots host_last_snapshot_seconds host=web02 172800 173700)"
check 'web: the last backup (web01'"'"'s second): 3 files, 1 new, 1 changed, data added' '3 1 1 yes' "$(val web.snapshots last_files '') $(val web.snapshots last_files_new '') $(val web.snapshots last_files_changed '') $(least web.snapshots last_added_bytes '' 1)"
check 'web: its restic named' yes "$(has web.snapshots info restic=0.19.1)"

say 'web: a backup killed (SIGKILL) part way, 3 MB at 64 KiB/s.'
as root web backup "restic -r $W backup /data/big -q --limit-upload 64" > "$work/killed.log" 2>&1 &
bk=$!
for _ in $(seq 1 60); do docker exec "$c" pgrep -f 'restic.*backup /data/big' > /dev/null && sleep 8 && break; sleep 0.5; done
docker exec "$c" pkill -9 -f 'restic.*backup /data/big'
wait "$bk"
printf '  the backup, killed: exit %s\n' "$?"
job snapshots web.killed web monitor RESTIC_REPOSITORY=$W
check 'web: no snapshot made by it' 3 "$(val web.killed snapshots '')"
job locks web.locks web monitor RESTIC_REPOSITORY=$W
check 'web: its lock left behind, not exclusive, refreshed under a minute ago' '1 0 yes 0' "$(val web.locks locks '') $(val web.locks exclusive_locks '') $(between web.locks oldest_lock_seconds '' 0 60) $(val web.locks stale_locks '')"
as root web backup "restic -r $W forget --keep-last 10 --prune" > "$work/prune.web" 2>&1
printf '  a prune after it: exit %s: %s\n' "$?" "$(grep -m 1 -i 'locked' "$work/prune.web")"
check 'web: the prune after it refused, for that lock' yes "$(grep -qi 'already locked' "$work/prune.web" && echo yes || echo no)"

say 'web: a backup run while the pack reads.'
docker exec "$c" bash -c 'head -c 2000000 /dev/urandom > /data/site/d'
as root web backup "restic -r $W backup /data/site -q --limit-upload 128" > "$work/during.log" 2>&1 &
bk=$!
sleep 4
job snapshots during.snapshots web monitor RESTIC_REPOSITORY=$W
job locks during.locks web monitor RESTIC_REPOSITORY=$W
job stats during.stats web monitor RESTIC_REPOSITORY=$W
check 'during: each job read it' '0 0 0' "$(code during.snapshots) $(code during.locks) $(code during.stats)"
check 'during: the running backup'"'"'s lock seen beside the killed one' 2 "$(val during.locks locks '')"
wait "$bk"
check 'during: the backup finished, undisturbed' 0 "$?"
job stats web.stats web monitor RESTIC_REPOSITORY=$W
check 'web: its size, its blobs, its 4 snapshots' 'yes yes 4' "$(least web.stats stored_bytes '' 2000000) $(least web.stats blobs '' 4) $(val web.stats snapshots '')"

say 'db, a folder of web01'"'"'s, group-readable (restic): its snapshot 3 days old.'
as root db '' "restic -r /repos/db init -q && chgrp -R restic /repos/db && chmod -R g+rX /repos/db && restic -r /repos/db backup /data/site -q --time '$(ago '3 days ago')'" && echo 'db: backup, dated 3 days ago'
as root '' '' 'ls -l /repos/db/config; ls -ld /repos/db/snapshots' | sed 's/^/  /'
job snapshots db.snapshots db '' RESTIC_REPOSITORY=/repos/db
check 'db: read through its group; 3 days since its snapshot' 'yes' "$(between db.snapshots last_snapshot_seconds '' 259200 260100)"

say 'text, a folder: 4 MB of text.'
as root text '' "restic -r /repos/text init -q && chgrp -R restic /repos/text && chmod -R g+rX /repos/text && mkdir -p /data/text && for i in \$(seq 1 40000); do echo line \$i of a text that compresses well, line after line; done > /data/text/t && restic -r /repos/text backup /data/text -q" && echo 'text: backup'
job stats text.stats text '' RESTIC_REPOSITORY=/repos/text
check 'text: compressed, more than 3 to 1' yes "$(least text.stats compression_ratio '' 3)"

# killprune <repository>: two backups, the first forgotten, then a prune
# killed (SIGKILL) once its lock is written and made group-readable: restic
# writes it as "<id>-tmp-...", renames it, then chmods it
# (internal/backend/local/local.go), and a kill between leaves it 0600.
docker exec -i "$c" bash -c 'cat > /usr/local/bin/killprune && chmod 755 /usr/local/bin/killprune' << 'EOF'
#!/bin/bash
r=$1
restic -r "$r" init -q && chgrp -R restic "$r" && chmod -R g+rX "$r" && restic -r "$r" backup /data/site -q && restic -r "$r" backup /data/text -q && restic -r "$r" forget --keep-last 1 -q && echo "  $(basename "$r"): 2 backups, the first forgotten"
restic -r "$r" prune > /dev/null 2>&1 &
p=$!
for i in $(seq 1 400); do
    for f in "$r"/locks/*; do
        case $f in *-tmp-* | *'*') ;; *) [ "$(stat -c %a "$f" 2> /dev/null)" = 440 ] && break 3 ;; esac
    done
    sleep 0.01
done
kill -9 $p
wait $p 2> /dev/null
ls -l "$r/locks" | awk 'NR > 1 { print "  its lock: " $1 " " $NF }'
EOF

say 'stuck, a folder: a prune killed (SIGKILL), holding its exclusive lock.'
as root stuck '' 'killprune /repos/stuck'
stuck_at=$(date +%s)
job locks stuck.locks stuck '' RESTIC_REPOSITORY=/repos/stuck
check 'stuck: one lock, exclusive, not stale yet, read' '1 1 0 0' "$(val stuck.locks locks '') $(val stuck.locks exclusive_locks '') $(val stuck.locks stale_locks '') $(val stuck.locks unreadable_locks '')"
as root stuck '' 'restic -r /repos/stuck backup /data/site' > "$work/stuck.next" 2>&1
printf '  the next backup: exit %s: %s\n' "$?" "$(grep -m 1 -i 'locked' "$work/stuck.next")"
check 'stuck: the next backup refused, locked exclusively' yes "$(grep -qi 'locked exclusively' "$work/stuck.next" && echo yes || echo no)"

say 'half, a folder: the same, its lock left 0600, as a kill between restic'"'"'s rename and its chmod leaves it (one of our runs did).'
as root half '' 'killprune /repos/half && chmod 600 /repos/half/locks/* && ls -l /repos/half/locks | awk "NR > 1 { print \"  now: \" \$1 }"'
job locks half.locks half '' RESTIC_REPOSITORY=/repos/half
check 'half: the lock counted, as one it cannot read, and says why' '0 1 1 yes' "$(code half.locks) $(val half.locks locks '') $(val half.locks unreadable_locks '') $(said half.locks 'cannot be read')"
as root half '' 'restic -r /repos/half backup /data/site' > "$work/half.next" 2>&1
check 'half: and the next backup refused for it' yes "$(grep -qi 'locked exclusively' "$work/half.next" && echo yes || echo no)"

say 'private: made without the group, which vigil cannot read.'
as root private '' 'restic -r /repos/private init -q && restic -r /repos/private backup /data/site -q && ls -ld /repos/private | sed "s/^/  /"'
job snapshots private.snapshots private '' RESTIC_REPOSITORY=/repos/private
check 'private: the run fails, with restic'"'"'s words (permission denied)' '1 yes' "$(code private.snapshots) $(said private.snapshots 'permission denied')"

say 'A wrong password, a wrong login, repositories not there, nothing listening, no such host, nothing set.'
job snapshots wrongpw wrong '' RESTIC_REPOSITORY=/repos/db
check 'a wrong password: the run fails, and says so' '1 yes' "$(code wrongpw) $(said wrongpw 'the password is wrong')"
job snapshots wronglogin web '' RESTIC_REPOSITORY=$W RESTIC_REST_USERNAME=monitor RESTIC_REST_PASSWORD=not-the-password
check 'a wrong login to the REST server: the run fails, with its 401' '1 yes' "$(code wronglogin) $(said wronglogin '401')"
job snapshots nolocal db '' RESTIC_REPOSITORY=/repos/nope
check 'a folder with no repository: up 0, missing' '0 metric up 0 reason=missing' "$(code nolocal) $(cat "$work/nolocal.out")"
job snapshots norest web monitor RESTIC_REPOSITORY=rest:http://rest:8000/nope
check 'a REST path with no repository: up 0, missing' '0 metric up 0 reason=missing' "$(code norest) $(cat "$work/norest.out")"
s=$(date +%s)
job snapshots noport web monitor RESTIC_REPOSITORY=rest:http://rest:8099/web
check 'nothing listening: up 0, unreachable, in seconds (restic would retry for minutes)' '0 metric up 0 reason=unreachable yes' "$(code noport) $(cat "$work/noport.out") $([ $(( $(date +%s) - s )) -le 20 ] && echo yes || echo no)"
s=$(date +%s)
job locks nohost web monitor RESTIC_REPOSITORY=rest:http://nohost.invalid:8000/web
check 'a host not there: up 0, unreachable, in seconds' '0 metric up 0 reason=unreachable yes' "$(code nohost) $(cat "$work/nohost.out") $([ $(( $(date +%s) - s )) -le 20 ] && echo yes || echo no)"
job stats unset web ''
check 'no RESTIC_REPOSITORY: up 0, unset' '0 metric up 0 reason=unset' "$(code unset) $(cat "$work/unset.out")"
check 'no restic left running from the jobs' '' "$(docker exec "$c" pgrep -u vigil restic)"

say 'restic 0.20.0, 0.17.3 and 0.16.5 (RESTIC_BIN), against db and web.'
for v in 0.20.0 0.17.3 0.16.5; do
    job snapshots "v$v" db '' RESTIC_REPOSITORY=/repos/db RESTIC_BIN=/opt/restic/$v
done
check '0.20.0 and 0.17.3: the last backup'"'"'s figures; 0.16.5: none (no summary before 0.17)' 'yes yes no' "$(has v0.20.0 last_duration_seconds '') $(has v0.17.3 last_duration_seconds '') $(has v0.16.5 last_duration_seconds '')"
check 'each named, each 3 days since db'"'"'s snapshot' 'yes yes yes yes' "$(has v0.16.5 info restic=0.16.5) $(between v0.20.0 last_snapshot_seconds '' 259200 260100) $(between v0.17.3 last_snapshot_seconds '' 259200 260100) $(between v0.16.5 last_snapshot_seconds '' 259200 260100)"
job locks v0.16.5.web web monitor RESTIC_REPOSITORY=$W RESTIC_BIN=/opt/restic/0.16.5
check '0.16.5: the REST server'"'"'s login from RESTIC_REST_USERNAME (0.16.1 on), the killed backup'"'"'s lock read' '1 1' "$(val v0.16.5.web up '') $(val v0.16.5.web locks '')"
job snapshots v0.16.5.none db '' RESTIC_REPOSITORY=/repos/nope RESTIC_BIN=/opt/restic/0.16.5
check '0.16.5, a folder with no repository (no exit code 10 before 0.17): up 0, missing' '0 metric up 0 reason=missing' "$(code v0.16.5.none) $(cat "$work/v0.16.5.none.out")"
check 'the passwords: in nothing the jobs printed' '' "$(grep -rlF -f <(secrets) "$work"/*.out "$work"/*.err 2> /dev/null)"

say 'The pack through Vigil, in the client, as vigil: web on the REST server, as monitor.'
docker exec "$c" bash -c 'rm -rf /tmp/vigil-repo && mkdir -p /tmp/vigil-repo'
tar -C "$bk_repo" --exclude=./.git --exclude=./.temp --exclude=./tests/integration/backends/reports -cf - . | docker cp - "$c:/tmp/vigil-repo"
docker exec "$c" chown -R vigil /tmp/vigil-repo
as vigil web monitor "VIGIL_IT_RESTIC_REPOSITORY=$W VIGIL_IT_RESTIC_PASSWORD=\$RESTIC_PASSWORD VIGIL_IT_RESTIC_REST_USERNAME=monitor VIGIL_IT_RESTIC_REST_PASSWORD=\$RESTIC_REST_PASSWORD bash /tmp/vigil-repo/tests/integration/service-packs.sh" | grep -v '  SKIP  '
rc=${PIPESTATUS[0]}

# VIGIL_IT_RESTIC_HOLD=<file>: the REST server stays up (127.0.0.1:28000),
# web's password and monitor's in <file>.d/ (this account's alone), for the
# tests of other machines, until <file> is deleted.
if [ -n "${VIGIL_IT_RESTIC_HOLD-}" ]; then
    (umask 077 && mkdir -p "$VIGIL_IT_RESTIC_HOLD.d" && cp "$work/secret.web" "$work/secret.rest-monitor" "$VIGIL_IT_RESTIC_HOLD.d/")
    : > "$VIGIL_IT_RESTIC_HOLD"
    printf 'hold     the REST server stays up (127.0.0.1:28000) until %s is deleted\n' "$VIGIL_IT_RESTIC_HOLD"
    while [ -e "$VIGIL_IT_RESTIC_HOLD" ]; do sleep 5; done
    rm -rf "$VIGIL_IT_RESTIC_HOLD.d"
fi

if [ "${VIGIL_IT_RESTIC_STALE:-1}" != 0 ]; then
    left=$((stuck_at + 31 * 60 - $(date +%s)))
    say "stuck, again: its lock stale (31 minutes on: $((left > 0 ? left : 0)) seconds to wait)."
    [ "$left" -gt 0 ] && sleep "$left"
    job locks stuck.stale stuck '' RESTIC_REPOSITORY=/repos/stuck
    check 'stuck: its lock stale now, not refreshed for more than restic'"'"'s 30 minutes' '1 1 yes' "$(val stuck.stale exclusive_locks '') $(val stuck.stale stale_locks '') $(least stuck.stale oldest_lock_seconds '' 1800)"
    as root stuck '' 'restic -r /repos/stuck backup /data/site' > "$work/stuck.stale.next" 2>&1
    printf '  a backup now: exit %s: %s\n' "$?" "$(grep -m 1 -i 'locked' "$work/stuck.stale.next")"
    check 'stuck: a stale lock still refuses the backup (restic leaves it to unlock)' yes "$(grep -qi 'locked exclusively' "$work/stuck.stale.next" && echo yes || echo no)"
    as root stuck '' 'restic -r /repos/stuck unlock' 2>&1 | sed 's/^/  unlock: /'
    as root stuck '' 'restic -r /repos/stuck backup /data/site -q' > "$work/stuck.after" 2>&1
    check 'stuck: after restic unlock, the backup runs' 0 "$?"
    job locks stuck.after stuck '' RESTIC_REPOSITORY=/repos/stuck
    check 'stuck: no lock left' '0 0' "$(val stuck.after locks '') $(val stuck.after stale_locks '')"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
