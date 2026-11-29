#!/usr/bin/env bash
#
# archives.sh - a Borg repository: reachable or not, its archives, how long
# since the last one, and backups that were interrupted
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
# Reports whether the Borg repository at BORG_REPO answers, how many
# archives it holds (those whose names match BORG_ARCHIVES_GLOB, when it is
# set: one host's, in a repository several share), how long since the last
# complete one was made, and the checkpoints: what a backup that was
# interrupted leaves behind. When the newest archive is a checkpoint, the
# last backup did not finish.
#
# It only reads: "borg list", with --bypass-lock, so it never holds the
# repository's lock (a backup that finds a lock held waits only a second by
# default, then fails), from a folder of its own (BORG_MONITOR_DIR), so it
# never waits on the backups' cache either. It needs the repository's
# passphrase (BORG_PASSPHRASE, from Vigil's secret store): Borg asks it to
# list an encrypted repository. Over SSH it uses BORG_RSH (ssh -i <a key>):
# a key the repository's server lets run "borg serve --append-only" is
# enough (packs/borg/README.md).
#
# Metrics:
#   up                    1 when the repository answered, else 0, tagged
#                         reason=<unreachable or missing>
#   info                  always 1 when it answered, tagged encryption=<its
#                         mode> and borg=<this machine's borg version>
#   archives              complete archives (matching BORG_ARCHIVES_GLOB)
#   checkpoints           checkpoint archives: backups interrupted, kept as
#                         far as they got
#   last_archive_seconds  since the last complete archive was started
#   last_interrupted      1 when the newest archive is a checkpoint: the last
#                         backup did not finish
#
# Example output (the rest are in the same form):
#   metric up 1
#   metric info 1 encryption=repokey borg=1.4.5
#   metric archives 3
#   metric checkpoints 1
#   metric last_archive_seconds 3712
#   metric last_interrupted 1
#
# Reading the results (starting points: tune them to your schedule):
#   Healthy  up 1; last_archive_seconds under your schedule's interval (a
#            daily backup: under 26 hours); last_interrupted 0.
#   Watch    checkpoints rising: backups are being cut short (a reboot, a
#            timeout, a network drop) and starting over; last_interrupted 1
#            once.
#   Act      up 0; last_archive_seconds past twice your interval: backups are
#            not being made; archives 0; last_interrupted 1 run after run.
#
# Requires: bash, awk, borg 1.2 or 1.4 (and ssh, for a repository on another
#   machine)
# Exit code: 0, whatever it reads, and when the repository does not answer
#   (up 0 is the reading); 1 when borg is missing, BORG_REPO is not set, the
#   passphrase is wrong, or borg fails otherwise (it says why)
#
# Example (vigil.config):
#   [job.borg_archives]
#   file        = packs/borg/archives.sh
#   metric_name = borg
#   cron        = 7/15 * * * *
#   env         = BORG_REPO=ssh://backup@backup.example.com/./repos/web01
#   env         = BORG_RSH=ssh -i /etc/vigil/borg_monitor_key
#   secret      = BORG_PASSPHRASE=secret:BORG_PASSPHRASE

set -u

job=archives
borg=$(command -v borg) || { echo "$job: borg not found: install BorgBackup (1.2 or 1.4)" >&2; exit 1; }
[ -n "${BORG_REPO-}" ] || { echo "$job: BORG_REPO is not set: the repository to read, in its env line" >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-borg.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
now=$(date +%s)

# Borg's own folder for this monitor: its security records and cache, apart
# from the backups' (whose cache a backup holds locked while it runs).
base=${BORG_MONITOR_DIR:-${HOME:-/tmp}/.cache/vigil-borg}
(umask 077 && mkdir -p "$base") || { echo "$job: cannot make $base (BORG_MONITOR_DIR)" >&2; exit 1; }
export BORG_BASE_DIR=$base
# An empty BORG_RSH (its env line left blank) would be an empty ssh command.
[ -n "${BORG_RSH-}" ] || unset BORG_RSH
# Never a question: an unencrypted repository is read (this monitor is new
# to it, not the backups); one that has moved is refused, and says so.
export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=yes BORG_RELOCATED_REPO_ACCESS_IS_OK=no BORG_DISPLAY_PASSPHRASE=no

# tag <text>: a tag's value: no spaces, quotes or control characters.
tag() { local s; s=$(printf '%s' "$1" | tr -c 'A-Za-z0-9@._:/+-' '_' | cut -c 1-120); printf '%s' "${s:-none}"; }
# epoch <YYYY-MM-DDTHH:MM:SS>: in seconds; borg prints this machine's local time.
epoch() {
    date -d "${1/T/ } " +%s 2> /dev/null || date -j -f '%Y-%m-%dT%H:%M:%S' "$1" +%s 2> /dev/null
}

# run <file> <borg args...>: borg, its answer in $work/<file>. When the
# repository does not answer: "up 0", and exit 0. Any other failure but a
# wrong passphrase is tried once more, 10 seconds on: a read while a backup
# writes can, now and then, fail as it replays the backup's newest segments.
# Then exit 1, with borg's last word.
run() {
    local out=$1 rc try
    shift
    for try in 1 2; do
        "$borg" "$@" < /dev/null > "$work/$out" 2> "$work/err"
        rc=$?
        [ "$rc" -eq 0 ] && return 0
        if grep -qiE 'connection (refused|closed|timed out|reset)|could not resolve|name or service not known|no route to host|network is unreachable|operation timed out|remote: ssh:|broken pipe' "$work/err"; then
            echo "metric up 0 reason=unreachable"
            exit 0
        fi
        if grep -q 'does not exist' "$work/err"; then
            echo "metric up 0 reason=missing"
            echo "$job: $(grep -m 1 'does not exist' "$work/err")" >&2
            exit 0
        fi
        grep -qi 'passphrase' "$work/err" && break
        [ "$try" = 1 ] && sleep 10
    done
    echo "$job: borg $1 failed (exit $rc): $(grep -v -e '^ *$' -e 'Replaying segments' "$work/err" | tail -n 1)" >&2
    exit 1
}

set -- list --bypass-lock --consider-checkpoints --json
[ -n "${BORG_ARCHIVES_GLOB-}" ] && set -- "$@" --glob-archives "$BORG_ARCHIVES_GLOB"
run list "$@"

echo "metric up 1"
mode=$(awk -F'"' '/"mode":/ { print $4; exit }' "$work/list")
ver=$("$borg" --version 2> /dev/null | awk '{ print $2 }')
echo "metric info 1 encryption=$(tag "${mode:-unknown}") borg=$(tag "$ver")"
# Each archive has a "name" and a "time" (only archives have them), one key
# a line: "<time> <tab> <name>", oldest first.
awk -F'"' '
    $2 == "name" { n = $4 }
    $2 == "time" { print substr($4, 1, 19) "\t" n }
' "$work/list" | LC_ALL=C sort > "$work/archives"
total=$(grep -c . "$work/archives")
cps=$(cut -f 2 "$work/archives" | grep -cE '\.checkpoint(\.[0-9]+)?$')
echo "metric archives $((total - cps))"
echo "metric checkpoints $cps"
last=$(awk -F'\t' '$2 !~ /\.checkpoint(\.[0-9]+)?$/ { t = $1 } END { print t }' "$work/archives")
if [ -n "$last" ]; then
    t=$(epoch "$last")
    [ -n "$t" ] && echo "metric last_archive_seconds $((now - t))"
fi
newest=$(tail -n 1 "$work/archives" | cut -f 2)
case $newest in
    *.checkpoint | *.checkpoint.[0-9]*) echo "metric last_interrupted 1" ;;
    *) echo "metric last_interrupted 0" ;;
esac
exit 0
