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
# run-borg.sh - the borg pack against BorgBackup repositories in trouble on
# purpose, with its evidence kept like the other runs'.
#
#   scripts/run-borg.sh
#
# It starts compose.borg.yaml: a backup server ("backup") and a client
# ("web01") that backs up to it over SSH, with a key the server lets run
# "borg serve --umask 027" for the backups, and an append-only one for the
# monitor, as packs/borg/README.md says. On the server, in /repos:
# - web: two hosts' archives (web01-*, web02-*), the last of web01 cut short
#   (a checkpoint), and a backup made while the pack reads, which must not
#   be disturbed by it;
# - db: its last archive made 3 days ago;
# - stuck: a backup killed in a container of another host name, its lock
#   left behind, and the next backup refused for it;
# - quota: a storage quota of 10 MB (made on the server: one given to
#   "borg init" over SSH is not kept), and a backup past it, over SSH;
# - plain: no encryption, read with no passphrase;
# - private: made with Borg's default umask, which the account Vigil runs as
#   cannot read.
# Then a wrong passphrase, a repository not there, a host not there, a port
# where nothing listens, and a reader in another time zone. Then
# tests/integration/service-packs.sh runs the pack through Vigil, on the
# server, as its account vigil. The passphrases and keys are made here, into
# this run's own folder, and kept out of the evidence. VIGIL_IT_BORG_HOLD
# (below) keeps the server up for other machines' tests.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: the server and client run in containers'
for p in openssl ssh-keygen; do command -v "$p" > /dev/null 2>&1 || die "$p not found"; done
file=compose.borg.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-borg-it.XXXXXX") || exit 1
chmod 700 "$work"
root=$work/none
dc() { docker compose -p vigil-borg --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
# The passphrases and private keys, each line a value the evidence must not
# hold (the public keys are not secret, and their comments are common words).
secrets() { local f; for f in "$work"/secret.*; do case $f in *.pub) continue ;; esac; [ -f "$f" ] && grep -v '^-----' "$f"; done; }
trap 'dc down -v > /dev/null 2>&1; evidence_save $(secrets); rm -rf "$work"' EXIT
for n in web db stuck quota; do (umask 077 && openssl rand -hex 16 > "$work/secret.pw-$n"); done
(umask 077 && ssh-keygen -q -t ed25519 -N '' -C backup -f "$work/secret.backup" && ssh-keygen -q -t ed25519 -N '' -C monitor -f "$work/secret.monitor")

evidence_start pack-borg "$bk_dir/$file" "$0" "$@"
dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the server and client would not start'; }
s=$(dc ps -q server)
c=$(dc ps -q client)
# as <container> <user> <command>: a shell there, this run's passphrase for
# <repo> (BORG_PW=<repo>) on its standard input, never on a command line.
as() {
    local ct=$1 u=$2 pw=/dev/null
    shift 2
    [ -n "${BORG_PW-}" ] && pw=$work/secret.pw-$BORG_PW
    docker exec -i -u "$u" ${XENV:+-e "$XENV"} "$ct" bash -c 'read -r BORG_PASSPHRASE; export BORG_PASSPHRASE; [ -n "$BORG_PASSPHRASE" ] || unset BORG_PASSPHRASE; '"$*" < "$pw"
}
say() { printf '\n# %s\n' "$*"; }

say "The server's keys: one for the backups, one append-only for the monitor; the client's, and vigil's."
{
    printf 'command="borg serve --umask 027 --restrict-to-path /repos",restrict %s\n' "$(cat "$work/secret.backup.pub")"
    printf 'command="borg serve --append-only --restrict-to-path /repos",restrict %s\n' "$(cat "$work/secret.monitor.pub")"
} > "$work/authorized_keys"
docker exec "$s" bash -c 'mkdir -p -m 700 /home/borg/.ssh /home/vigil/.ssh && chown borg:borg /home/borg/.ssh && chown vigil:vigil /home/vigil/.ssh'
docker cp "$work/authorized_keys" "$s:/home/borg/.ssh/authorized_keys"
docker exec "$s" bash -c 'chown borg:borg /home/borg/.ssh/authorized_keys && chmod 600 /home/borg/.ssh/authorized_keys'
for ct in "$c" "$s"; do
    docker exec "$ct" bash -c 'mkdir -p -m 700 /root/.ssh /home/vigil/.ssh && chown vigil:vigil /home/vigil/.ssh'
done
docker cp "$work/secret.backup" "$c:/root/.ssh/id_ed25519"
for ct in "$c" "$s"; do
    docker cp "$work/secret.monitor" "$ct:/home/vigil/.ssh/monitor"
    docker exec "$ct" bash -c 'chown vigil:vigil /home/vigil/.ssh/monitor && chmod 600 /home/vigil/.ssh/monitor /root/.ssh/id_ed25519 2> /dev/null
        for h in backup localhost; do ssh-keyscan -q "$h" 2> /dev/null; done | tee /root/.ssh/known_hosts > /home/vigil/.ssh/known_hosts; chown vigil:vigil /home/vigil/.ssh/known_hosts'
done
mon_rsh='ssh -i /home/vigil/.ssh/monitor -o BatchMode=yes'
printf 'borg     %s\n' "$(docker exec "$c" borg --version)"
printf 'servers  %s\n' "$(dc ps --format '{{.Service}} {{.Image}}' | sort | tr '\n' ';' | sed 's/;$//; s/;/; /g')"

say "The client's data, and the repositories, over SSH."
docker exec "$c" bash -c 'mkdir -p /data && for i in $(seq 1 40); do head -c 50000 /dev/urandom > /data/f$i; done'
for n in web db stuck; do
    BORG_PW=$n as "$c" root "borg init -e repokey ssh://borg@backup/repos/$n" > /dev/null 2>&1 || die "borg init $n failed"
done
# A quota given to "borg init" over SSH is not kept (the repository's config
# says 0): it is made on the server, where it is.
BORG_PW=quota as "$s" borg "borg --umask 027 init -e repokey --storage-quota 10M /repos/quota" > /dev/null 2>&1 || die 'borg init quota failed'
printf 'quota    %s\n' "$(docker exec "$s" grep storage_quota /repos/quota/config)"
as "$c" root 'borg init -e none ssh://borg@backup/repos/plain && borg create ssh://borg@backup/repos/plain::one /data' > /dev/null 2>&1
B=ssh://borg@backup/repos
day=86400
ts() { date -u -d "@$(( $(date +%s) - $1 ))" '+%Y-%m-%dT%H:%M:%S'; }
BORG_PW=web as "$c" root "
    borg create --timestamp $(ts $((2 * day))) $B/web::web01-a /data &&
    borg create --timestamp $(ts $((2 * day))) $B/web::web02-a /data &&
    borg create --timestamp $(ts $((3 * day))) $B/web::web02-old /data/f1 &&
    borg create $B/web::web01-b /data" > /dev/null 2>&1 || die 'the web backups failed'
BORG_PW=db as "$c" root "borg create --timestamp $(ts $((3 * day))) $B/db::db-a /data" > /dev/null 2>&1
sleep 2
printf 'web      web01-a and web02-a 2 days old, web02-old 3 days old, web01-b now\n'
printf 'db       db-a, 3 days old\n'

say "web: a backup of web01, slowed to 8 MB/s, cut short (SIGINT after a checkpoint): a checkpoint is the newest archive."
docker exec "$c" bash -c 'head -c 300000000 /dev/urandom > /data/big'
BORG_PW=web as "$c" root "borg create --checkpoint-interval 2 --upload-ratelimit 8000 $B/web::web01-c /data > /dev/null 2>&1 & sleep 12; pkill -INT -f 'borg create'; wait" > /dev/null 2>&1
BORG_PW=web as "$c" root "borg list --consider-checkpoints --short $B/web" | sed 's/^/         /'

say "stuck: a backup killed (SIGKILL), once it holds the lock, in a container of another host name; its lock stays."
docker exec "$s" bash -c 'mkdir -p /tmp/d && for i in $(seq 1 10); do head -c 50000 /dev/urandom > /tmp/d/f$i; done && chown -R borg /tmp/d'
docker run --rm -i -u borg --hostname gone -v vigil-borg_repos:/repos vigil-it-borg:1 bash -c \
    'read -r BORG_PASSPHRASE; export BORG_PASSPHRASE; head -c 300000000 /dev/urandom > /tmp/big; borg --umask 027 create /repos/stuck::cut /tmp/big & p=$!; for i in $(seq 1 200); do [ -d /repos/stuck/lock.exclusive ] && break; sleep 0.05; done; sleep 0.5; kill -9 $p; sleep 1; cat /repos/stuck/lock.roster; echo' \
    < "$work/secret.pw-stuck" 2>&1 | sed 's/^/         lock: /'
lock_at=$(date +%s)
BORG_PW=stuck as "$c" root "borg create --lock-wait 3 $B/stuck::next /data/f1" > "$work/stuck.next" 2>&1
printf 'stuck    the next backup: exit %s: %s\n' "$?" "$(head -n 1 "$work/stuck.next")"

say "quota: a backup past its 10 MB quota."
docker exec "$c" bash -c 'head -c 15000000 /dev/urandom > /data/q15'
BORG_PW=quota as "$c" root "borg create $B/quota::past /data/q15" > "$work/quota.out" 2>&1
printf 'quota    exit %s: %s\n' "$?" "$(grep -m 1 -i quota "$work/quota.out")"
docker exec "$c" rm -f /data/q15

say "private: a repository made with Borg's default umask (077), on the server."
docker exec -u borg "$s" bash -c 'BORG_PASSPHRASE=x borg init -e repokey /repos/private > /dev/null 2>&1; ls -ld /repos/private' | sed 's/^/         /'

pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { grep -E "^metric $2 [^ ]+( .*)?$3" "$work/$1.out" | head -n 1 | awk '{ print $3 }'; }
least() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a) ? "yes" : "no [" v "]" }'; }
between() { awk -v v="$(val "$1" "$2" '')" -v a="$3" -v b="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
has() { grep -qE "^metric $2( |$).*$3" "$work/$1.out" && echo yes || echo no; }
# job <name> <out> <where: client or server> <env...>: a job of the pack as
# vigil, with BORG_PW's passphrase; its output in $work/<out>.out and .err.
job() {
    local j=$1 o=$2 ct=$c e=''
    [ "$3" = server ] && ct=$s
    shift 3
    for x in "$@"; do e="$e $x"; done
    printf '\n$%s bash packs/borg/linux/%s.sh   (%s, as vigil)\n' "$e" "$j" "$([ "$ct" = "$s" ] && echo server || echo client)"
    as "$ct" vigil "env $e bash /tmp/pack/$j.sh" > "$work/$o.out" 2> "$work/$o.err"
    printf 'exit %s\n' "$?" >> "$work/$o.err"
    cat "$work/$o.out"
    grep -v '^exit 0$' "$work/$o.err"
}
for ct in "$c" "$s"; do
    docker cp "$bk_repo/packs/borg/linux/." "$ct:/tmp/pack"
    docker exec "$ct" chmod -R a+rX /tmp/pack
done
R="BORG_RSH='$mon_rsh'"

say "web, from the client, with the monitor's append-only key."
BORG_PW=web job archives web.archives client "BORG_REPO=$B/web" "$R"
BORG_PW=web job stats web.stats client "BORG_REPO=$B/web" "$R"
check 'web: up; repokey; its 4 archives, the checkpoint apart' 'yes 4 1' "$(has web.archives info 'encryption=repokey') $(val web.archives archives '') $(val web.archives checkpoints '')"
check 'web: the last complete archive (web01-b) minutes old; the last backup interrupted' 'yes 1' "$(between web.archives last_archive_seconds 1 1800) $(val web.archives last_interrupted '')"
check 'web: stats of web01-b, the last complete one: 40 files, 2 MB' '40 2000000' "$(val web.stats last_files '') $(val web.stats last_original_bytes '')"
check 'web: web01-b added next to nothing: web01-a had the same files (deduplicated)' yes "$(awk -v d="$(val web.stats last_deduplicated_bytes '')" -v o="$(val web.stats last_original_bytes '')" 'BEGIN { print (o > 0 && d < o / 10) ? "yes" : "no [" d " " o "]" }')"
check 'web: the repository stores more than its archives hold: the interrupted backup'"'"'s 300 MB, kept for its checkpoint' yes "$(awk -v s="$(val web.stats repository_stored_bytes '')" -v o="$(val web.stats repository_original_bytes '')" 'BEGIN { print (s > 250000000 && o < 50000000) ? "yes" : "no [" s " " o "]" }')"
BORG_PW=web job archives web02.archives client "BORG_REPO=$B/web" "$R" "BORG_ARCHIVES_GLOB='web02-*'"
check "web, BORG_ARCHIVES_GLOB=web02-*: its 2 archives, the last 2 days old, not interrupted" 'yes 2 0' "$(between web02.archives last_archive_seconds $((2 * day)) $((2 * day + 3600))) $(val web02.archives archives '') $(val web02.archives last_interrupted '')"
XENV=TZ=America/New_York BORG_PW=web job archives web.tz client "BORG_REPO=$B/web" "$R" "BORG_ARCHIVES_GLOB='web02-*'"
check 'web, read in New York time: the same age' yes "$(awk -v a="$(val web02.archives last_archive_seconds '')" -v b="$(val web.tz last_archive_seconds '')" 'BEGIN { d = b - a; print (d >= 0 && d < 60) ? "yes" : "no [" a " " b "]" }')"

say "db: its last archive 3 days old."
BORG_PW=db job archives db.archives client "BORG_REPO=$B/db" "$R"
check 'db: 1 archive, 3 days old' 'yes 1' "$(between db.archives last_archive_seconds $((3 * day)) $((3 * day + 3600))) $(val db.archives archives '')"

say "plain: no encryption, no passphrase."
job archives plain.archives client "BORG_REPO=$B/plain" "$R"
check 'plain: read with no passphrase; encryption none' 'yes 1' "$(has plain.archives info 'encryption=none') $(val plain.archives archives '')"

say "A backup running while the pack reads: neither waits on the other."
BORG_PW=web as "$c" root "borg create --stats $B/web::web01-d /data/f1 /data/big > /tmp/bg.out 2>&1; echo \$? > /tmp/bg.rc" &
bg=$!
sleep 3
BORG_PW=web job archives during.archives client "BORG_REPO=$B/web" "$R"
BORG_PW=web job stats during.stats client "BORG_REPO=$B/web" "$R"
wait "$bg"
check 'while a backup runs: archives and stats read' '1 1' "$(val during.archives up '') $(val during.stats up '')"
check 'and the backup finishes, undisturbed' 0 "$(docker exec "$c" cat /tmp/bg.rc)"
docker exec "$c" rm -f /data/big

say "Where the repositories live: the server, as vigil (in the group borg)."
job repository web.repository server BORG_REPO_PATH=/repos/web
check 'web: up, not locked, committed minutes ago, its size read, not append-only' 'yes 0 yes 0' "$(has web.repository up '') $(val web.repository locked '') $(between web.repository last_commit_seconds 0 1800) $(val web.repository append_only '')"
check 'web: its size on disk' yes "$(least web.repository disk_bytes '' 1000000)"
job repository stuck.repository server BORG_REPO_PATH=/repos/stuck
check 'stuck: locked, for as long as the lock has been there' 'yes 1 yes' "$(has stuck.repository up '') $(val stuck.repository locked '') $(between stuck.repository lock_seconds 5 $(( $(date +%s) - lock_at + 120 )))"
check 'stuck: and the next backup was refused for it' yes "$(grep -q 'Failed to create/acquire the lock' "$work/stuck.next" && echo yes || echo no)"
job repository quota.repository server BORG_REPO_PATH=/repos/quota
check 'quota: its 10 MB quota, past 90% used' '10000000 yes' "$(val quota.repository quota_bytes '') $(least quota.repository quota_used_pct '' 90)"
check 'the file system under them read' 'yes yes' "$(has web.repository filesystem_used_pct '') $(has web.repository filesystem_free_bytes '')"
job repository private.repository server BORG_REPO_PATH=/repos/private
check 'private: made with umask 077: the run fails, saying vigil cannot read it' '1 yes' "$(tail -n 1 "$work/private.repository.err" | awk '{ print $2 }') $(grep -q 'cannot be read by vigil' "$work/private.repository.err" && echo yes || echo no)"
job repository none.repository server BORG_REPO_PATH=/repos/nope
check 'a folder with no repository: up 0, missing' '0 metric up 0 reason=missing' "$(tail -n 1 "$work/none.repository.err" | awk '{ print $2 }') $(cat "$work/none.repository.out")"

say "Wrong passphrase, no such repository, no such host, nothing listening."
cp "$work/secret.pw-db" "$work/secret.pw-wrong"
BORG_PW=wrong job archives wrongpw client "BORG_REPO=$B/web" "$R"
check 'a wrong passphrase: the run fails, and says so' '1 yes' "$(tail -n 1 "$work/wrongpw.err" | awk '{ print $2 }') $(grep -q 'incorrect' "$work/wrongpw.err" && echo yes || echo no)"
BORG_PW=web job archives nope client "BORG_REPO=$B/nope" "$R"
check 'a repository not there: up 0, missing' '0 metric up 0 reason=missing' "$(tail -n 1 "$work/nope.err" | awk '{ print $2 }') $(cat "$work/nope.out")"
BORG_PW=web job archives nohost client "BORG_REPO=ssh://borg@nohost.invalid/repos/web" "$R"
check 'a host not there: up 0, unreachable' '0 metric up 0 reason=unreachable' "$(tail -n 1 "$work/nohost.err" | awk '{ print $2 }') $(cat "$work/nohost.out")"
BORG_PW=web job stats noport client "BORG_REPO=ssh://borg@backup:2299/repos/web" "$R"
check 'nothing listening: up 0, unreachable' '0 metric up 0 reason=unreachable' "$(tail -n 1 "$work/noport.err" | awk '{ print $2 }') $(cat "$work/noport.out")"
check 'the passphrases and keys: in nothing the jobs printed' '' "$(grep -rlF -f <(secrets) "$work"/*.out "$work"/*.err 2> /dev/null)"

say "The pack through Vigil, on the server, as vigil: web over SSH (to itself), and its folder."
docker exec "$s" bash -c 'rm -rf /tmp/vigil-repo && mkdir -p /tmp/vigil-repo'
tar -C "$bk_repo" --exclude=./.git --exclude=./.temp --exclude=./tests/integration/backends/reports -cf - . | docker cp - "$s:/tmp/vigil-repo"
docker exec "$s" chown -R vigil /tmp/vigil-repo
BORG_PW=web as "$s" vigil "VIGIL_IT_BORG_REPO=ssh://borg@localhost/repos/web VIGIL_IT_BORG_RSH='$mon_rsh' VIGIL_IT_BORG_REPO_PATH=/repos/web VIGIL_IT_BORG_PASSPHRASE=\$BORG_PASSPHRASE bash /tmp/vigil-repo/tests/integration/service-packs.sh" | grep -v '  SKIP  '
rc=${PIPESTATUS[0]}

# VIGIL_IT_BORG_HOLD=<file>: the server stays up (its SSH on 127.0.0.1:2222),
# the monitor's key and web's passphrase in <file>.d/ (this account's
# alone), for the tests of other machines, until <file> is deleted.
if [ -n "${VIGIL_IT_BORG_HOLD-}" ]; then
    (umask 077 && mkdir -p "$VIGIL_IT_BORG_HOLD.d" && cp "$work/secret.monitor" "$work/secret.pw-web" "$VIGIL_IT_BORG_HOLD.d/")
    : > "$VIGIL_IT_BORG_HOLD"
    printf 'hold     the server stays up (SSH on 127.0.0.1:2222) until %s is deleted\n' "$VIGIL_IT_BORG_HOLD"
    while [ -e "$VIGIL_IT_BORG_HOLD" ]; do sleep 5; done
    rm -rf "$VIGIL_IT_BORG_HOLD.d"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
