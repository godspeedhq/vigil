#!/usr/bin/env bash
#
# names.sh - DNS names: whether each resolves, why not, how many answers,
# whether one is the value expected, and how long the server took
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
# Asks a DNS server for each name in DNS_TARGETS, as a client would, and
# reads the answer: whether the name resolved, and if not why (no such
# name, no record of that type, the server failing or refusing, no answer
# at all), how many records came back, how long the server took, and, when
# a value is given, whether it is among them. It asks the server given, or
# the first in /etc/resolv.conf, directly, with dig: what this machine's
# own cache or hosts file says is not read.
#
# DNS_TARGETS lists the names, separated by spaces, each
#   name[/type][@server[:port]][=value]
# type: A (when none is given), AAAA, CNAME, MX, NS, TXT, SOA, SRV or PTR;
# server: an address or a name ([::1] in brackets); value: an address, or a
# name for CNAME, MX, NS, SOA, SRV and PTR, or a TXT string without spaces.
# Each has DNS_TIMEOUT seconds (5 by default); DNS_TCP=1 asks over TCP.
#
# Metrics:
#   targets              the names in DNS_TARGETS
#   targets_failed       of those, how many did not resolve, or not to the
#                        value given
#   up                   1 when the server answered with records of that
#                        type, else 0; tagged target=<as listed> and
#                        reason=<ok, nxdomain, no_answer, servfail,
#                        refused, timeout, unreachable, failed,
#                        bad_target>. nxdomain: no such name; no_answer: the
#                        name, but no record of that type; refused: the
#                        server refused to answer; timeout: no answer;
#                        unreachable: nothing to ask at that address;
#                        failed: any other error; bad_target: a type this
#                        job does not ask for, or not a name
#   query_ms             the time the server took, when it answered
#   answers              the records of that type it answered with
#   matches              1 when the value given is among them, else 0; only
#                        when a value is given
#   targets_not_shown    names past the first 50, left out
#
# Example output:
#   metric up 1 target=www.example.com reason=ok
#   metric query_ms 12 target=www.example.com
#   metric answers 2 target=www.example.com
#   metric up 1 target=example.com/MX@10.0.0.53_mail.example.com reason=ok
#   metric query_ms 1 target=example.com/MX@10.0.0.53_mail.example.com
#   metric answers 1 target=example.com/MX@10.0.0.53_mail.example.com
#   metric matches 1 target=example.com/MX@10.0.0.53_mail.example.com
#   metric up 0 target=old.example.com reason=nxdomain
#   metric query_ms 14 target=old.example.com
#   metric answers 0 target=old.example.com
#   metric targets 3
#   metric targets_failed 1
#
# Reading the results (starting points: tune them to your zones):
#   Healthy  up 1 and matches 1 for every name; targets_failed 0.
#   Watch    query_ms well above its usual (a server, or what it asks,
#            under strain); answers lower than usual (a record gone from a
#            round robin).
#   Act      up 0 (reason says why: nxdomain or no_answer, a record gone;
#            servfail, the server cannot resolve it, a zone broken or
#            DNSSEC failing; refused or timeout, the server is not
#            answering clients); matches 0 (the name points somewhere else
#            now); targets_failed above 0.
#
# Requires: bash, dig (bind-utils, dnsutils or bind-tools; macOS has it),
#   awk
# Exit code: 0, whatever the names; 1 if dig is missing
#
# Example (vigil.config):
#   [job.dns_names]
#   file        = packs/dns/names.sh
#   metric_name = dns
#   run_every   = 1m
#   env         = DNS_TARGETS=www.example.com example.com/MX@10.0.0.53=mail.example.com

set -u

job=names
command -v dig > /dev/null 2>&1 || { echo "$job: dig not found: install bind-utils (Fedora, RHEL), dnsutils (Debian, Ubuntu) or bind-tools (Alpine)" >&2; exit 1; }
limit=${DNS_TIMEOUT:-5}
case $limit in '' | *[!0-9]*) limit=5 ;; esac
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-dns.XXXXXX") || exit 1
trap 'rm -rf "$work"' EXIT
a=(+time="$limit" +tries=1 +nocmd +noquestion +noauthority +noadditional)
[ "${DNS_TCP-}" = 1 ] && a+=(+tcp)

# tag <text>: as a tag's value: no spaces, quotes or control characters, at
# most 120 characters.
tag() {
    local t=${1//[^A-Za-z0-9@._:\/+-]/_}
    [ -n "$t" ] || t=none
    printf '%s' "${t:0:120}"
}

# The names, one a line.
targets() {
    local t
    set -f
    # shellcheck disable=SC2086
    for t in ${DNS_TARGETS-}; do printf '%s\n' "$t"; done
    set +f
}

n=0
failed=0
while IFS= read -r e; do
    [ -n "$e" ] || continue
    n=$((n + 1))
    [ "$n" -gt 50 ] && continue
    # name[/type][@server[:port]][=value]
    want=''
    q=$e
    case $q in *=*) want=${q#*=}; q=${q%%=*} ;; esac
    t="target=$(tag "$e")"
    server=''
    case $q in *@*) server=${q#*@}; q=${q%%@*} ;; esac
    name=${q%%/*}
    type=A
    case $q in */*) type=$(printf '%s' "${q#*/}" | tr '[:lower:]' '[:upper:]') ;; esac
    case $type in A | AAAA | CNAME | MX | NS | TXT | SOA | SRV | PTR) ok=1 ;; *) ok=0 ;; esac
    case $name in '' | *[!A-Za-z0-9._-]*) ok=0 ;; esac
    if [ "$ok" = 0 ]; then
        echo "metric up 0 $t reason=bad_target"
        failed=$((failed + 1))
        continue
    fi
    s=()
    if [ -n "$server" ]; then
        port=''
        case $server in
            \[*\]:*) port=${server##*]:}; server=${server%%]*}; server=${server#[} ;;
            \[*\]) server=${server#[}; server=${server%]} ;;
            *:*:*) ;;
            *:*) port=${server##*:}; server=${server%:*} ;;
        esac
        s=("@$server")
        [ -n "$port" ] && s+=(-p "$port")
    fi
    dig "${a[@]}" ${s[@]+"${s[@]}"} "$name" "$type" > "$work/out" 2> "$work/err"
    rc=$?
    status=$(sed -n 's/.*status: \([A-Z]*\),.*/\1/p' "$work/out" | head -n 1)
    if [ -z "$status" ]; then
        cat "$work/err" >> "$work/out"
        if grep -qi 'timed out' "$work/out"; then why=timeout
        elif grep -qi 'refused\|unreachable\|no route\|network is down\|reset' "$work/out"; then why=unreachable
        elif [ "$rc" = 10 ] || grep -qi "couldn't get address" "$work/out"; then why=unreachable
        else why=failed
        fi
        echo "metric up 0 $t reason=$why"
        failed=$((failed + 1))
        continue
    fi
    # The answers of that type, and their values (names without the final
    # dot, MX's host, SRV's target, TXT without quotes), lower case.
    awk -v ty="$type" '
        /^;; ANSWER SECTION:/ { on = 1; next }
        on && /^$/ { on = 0 }
        on && $4 == ty {
            v = $5
            if (ty == "MX") v = $6
            if (ty == "SRV") v = $8
            if (ty == "TXT") { v = $0; sub(/^[^\t ]+[\t ]+[0-9]+[\t ]+IN[\t ]+TXT[\t ]+/, "", v); gsub(/"/, "", v) }
            sub(/\.$/, "", v)
            print tolower(v)
        }' "$work/out" > "$work/values"
    count=$(grep -c . "$work/values")
    ms=$(sed -n 's/^;; Query time: \([0-9]*\) msec.*/\1/p' "$work/out" | head -n 1)
    case $status in
        NOERROR) if [ "$count" -gt 0 ]; then why=ok; else why=no_answer; fi ;;
        NXDOMAIN) why=nxdomain ;;
        SERVFAIL) why=servfail ;;
        REFUSED) why=refused ;;
        *) why=failed ;;
    esac
    if [ "$why" = ok ]; then echo "metric up 1 $t reason=ok"; else echo "metric up 0 $t reason=$why"; fi
    [ -n "$ms" ] && echo "metric query_ms $ms $t"
    echo "metric answers $count $t"
    bad=0
    [ "$why" = ok ] || bad=1
    if [ -n "$want" ]; then
        w=$(printf '%s' "$want" | tr '[:upper:]' '[:lower:]')
        w=${w%.}
        if grep -qxF -- "$w" "$work/values"; then echo "metric matches 1 $t"; else echo "metric matches 0 $t"; bad=1; fi
    fi
    failed=$((failed + bad))
done <<< "$(targets)"

echo "metric targets $n"
echo "metric targets_failed $failed"
[ "$n" -gt 50 ] && echo "metric targets_not_shown $((n - 50))"
exit 0
