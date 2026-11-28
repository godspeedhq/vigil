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
# run-dns.sh - the dns pack against a DNS server answering each way, with
# its evidence kept like the other runs'.
#
#   scripts/run-dns.sh
#
# CoreDNS serves a zone of its own (every record type the pack asks for),
# fails every query under one name and refuses every query under another.
# The job runs against names of each kind, over UDP and then TCP, and what
# it read is checked: records found, values matched and not, no such name,
# no record of that type, a server failing, refusing, not answering, and
# nothing at an address. Then the zone changes, and the job sees it. Then
# tests/integration/service-packs.sh runs the pack through Vigil.
# VIGIL_IT_DNS_HOLD (below) keeps the server up for other machines' tests.
#
# Port 53 is not used to make a server that does not answer: some networks
# answer every query to port 53 themselves, whatever the address (the test
# machines' does). 10.255.255.1:5353 is silent.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: CoreDNS runs in a container'
command -v dig > /dev/null 2>&1 || die 'dig not found'
file=compose.dns.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-dns-it.XXXXXX") || exit 1
root=$work/none
export DNS_CONF=$work/conf
c=$DNS_CONF
mkdir -p "$c"
dc() { docker compose -p vigil-dns --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
trap 'dc down -v > /dev/null 2>&1; evidence_save; rm -rf "$work"' EXIT

cat > "$c/Corefile" << 'EOF'
test:53 {
    file /etc/coredns/test.db {
        reload 2s
    }
}
servfail.test:53 {
    template IN ANY servfail.test {
        rcode SERVFAIL
    }
}
refused.test:53 {
    acl {
        block
    }
}
EOF
zone() {
    cat > "$c/test.db" << EOF
\$ORIGIN test.
@           3600 IN SOA   ns.test. admin.test. $1 3600 600 86400 60
@           3600 IN NS    ns.test.
@            300 IN MX    10 mail.test.
@            300 IN TXT   "v=spf1-all"
ns           300 IN A     10.0.0.53
www          300 IN A     10.0.0.80
www          300 IN A     10.0.0.81
www          300 IN AAAA  2001:db8::80
mail         300 IN A     $2
alias        300 IN CNAME www.test.
_http._tcp   300 IN SRV   10 5 80 www.test.
EOF
    chmod 644 "$c/test.db"
}
zone 2026112801 10.0.0.25
chmod 755 "$c"
chmod 644 "$c/Corefile"
evidence_start pack-dns "$bk_dir/$file" "$0" "$@"
os=linux
[ "$(uname -s)" = Darwin ] && os=macos

dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'CoreDNS would not start'; }
for _ in $(seq 1 30); do dig +time=1 +tries=1 -p 15353 @127.0.0.1 www.test | grep -q 'status: NOERROR' && break; sleep 1; done
dig +time=1 +tries=1 -p 15353 @127.0.0.1 www.test | grep -q 'status: NOERROR' || { dc logs --tail 20; die 'CoreDNS never answered'; }
printf 'servers  %s\n' "$(dc ps --format '{{.Service}} {{.Image}}' | sort | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
printf 'dig      %s\n' "$(dig -v 2>&1 | head -n 1)"
printf 'bash     %s\n' "$BASH_VERSION"
echo 'zone     test. on 127.0.0.1:15353: www (two A, one AAAA), mail, ns, alias (CNAME), MX, NS, TXT, SOA, SRV; every query under servfail.test fails, under refused.test is refused; 10.255.255.1:5353 never answers; 127.0.0.1:15359 has nothing'

S=127.0.0.1:15353
# Each name, with what it should read: up_reason_answers_matches (- when
# there is none).
names="www.test@$S=10.0.0.81:1_ok_2_1 www.test/AAAA@$S=2001:db8::80:1_ok_1_1 test/MX@$S=mail.test:1_ok_1_1 alias.test/CNAME@$S=www.test:1_ok_1_1 test/TXT@$S=v=spf1-all:1_ok_1_1 _http._tcp.test/SRV@$S=www.test:1_ok_1_1 test/SOA@$S=ns.test:1_ok_1_1 test/NS@$S:1_ok_1_- www.test@$S=10.9.9.9:1_ok_2_0 nope.test@$S:0_nxdomain_0_- mail.test/AAAA@$S:0_no_answer_0_- x.servfail.test@$S:0_servfail_0_- x.refused.test@$S:0_refused_0_- www.test@10.255.255.1:5353:0_timeout_-_- www.test@127.0.0.1:15359:0_unreachable_-_- www.test@no-such-host.invalid:0_unreachable_-_- www.test/CAA@$S:0_bad_target_-_- example.com:1_ok_-_-"
# The list the job is given; and the tag of each, as the job makes it.
targets=$(for x in $names; do printf '%s ' "${x%:*_*_*_*}"; done)
targets=${targets% }
failing=9

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { awk -v m="$2" -v t="target=$3" '$1 == "metric" && $2 == m && (t == "target=" ? NF == 3 : $4 == t) { print $3; exit }' "$work/$1.out"; }
reason() { awk -v t="target=$2" '$1 == "metric" && $2 == "up" && $4 == t { sub(/^reason=/, "", $5); print $5; exit }' "$work/$1.out"; }
run() {
    printf '\n$ DNS_TARGETS=... DNS_TIMEOUT=3%s bash packs/dns/%s/names.sh\n' "${2:+ DNS_TCP=$2}" "$os"
    local start
    start=$(date +%s)
    DNS_TARGETS=$targets DNS_TIMEOUT=3 DNS_TCP=${2-} bash "$bk_repo/packs/dns/$os/names.sh" > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    echo $(($(date +%s) - start)) > "$work/$1.secs"
    cat "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}
readings() {
    local x q t a m
    for x in $names; do
        q=${x%:*_*_*_*}
        t=$(printf '%s' "${q%%=*}" | tr -c 'A-Za-z0-9@._:/+\n-' '_')
        a=$(val "$1" answers "$t")
        m=$(val "$1" matches "$t")
        # example.com, from this machine's own server: its answers are not ours to know.
        [ "$q" = example.com ] && a=''
        check "$2$q" "${x##*:}" "$(val "$1" up "$t")_$(reason "$1" "$t")_${a:--}_${m:--}"
    done
}

for proto in udp tcp; do
    tcp=''
    [ "$proto" = tcp ] && tcp=1
    say "Every name, over $proto, as the job prints it."
    run "$proto" "$tcp"
    say "What it read, over $proto."
    check "$proto: the job runs" 'exit 0' "$(tail -n 1 "$work/$proto.err")"
    check "$proto: every name counted; those failing counted" "18 $failing" "$(val "$proto" targets '') $(val "$proto" targets_failed '')"
    readings "$proto" "$proto: "
    check "$proto: each answer timed" yes "$(awk -v m="$(val "$proto" query_ms "www.test@$S")" 'BEGIN { print (m != "" && m >= 0 && m < 3000) ? "yes" : "no [" m "]" }')"
    check "$proto: the server that never answers: within DNS_TIMEOUT" yes "$(awk -v s="$(cat "$work/$proto.secs")" 'BEGIN { print (s < 15) ? "yes" : "no [" s "]" }')"
done

say "The zone changes: mail.test moves to 10.0.0.26."
zone 2026112802 10.0.0.26
for _ in $(seq 1 20); do dig +time=1 +tries=1 -p 15353 @127.0.0.1 mail.test +short | grep -q 10.0.0.26 && break; sleep 1; done
DNS_TARGETS="mail.test@$S=10.0.0.25 mail.test@$S=10.0.0.26" bash "$bk_repo/packs/dns/$os/names.sh" | tee "$work/moved.out"
check 'the old address no longer matches; the new one does' '0 1' "$(awk '$2 == "matches" { print $3 }' "$work/moved.out" | tr '\n' ' ' | sed 's/ $//')"
check 'no names: none counted, the run succeeding' '0 metric targets 0 metric targets_failed 0' "$(DNS_TARGETS= bash "$bk_repo/packs/dns/$os/names.sh" > "$work/none.out" 2>&1; echo "$?" $(cat "$work/none.out"))"

say "The pack through Vigil."
export VIGIL_IT_DNS=$targets VIGIL_IT_DNS_FAILED=$failing
bash "$bk_repo/tests/integration/service-packs.sh"
rc=$?
# VIGIL_IT_DNS_HOLD=<file>: the server stays up for the tests of other
# machines, until <file> is deleted. Its zone is as first written again.
if [ -n "${VIGIL_IT_DNS_HOLD-}" ]; then
    zone 2026112803 10.0.0.25
    : > "$VIGIL_IT_DNS_HOLD"
    printf 'hold     the server stays up (127.0.0.1:15353) until %s is deleted\n' "$VIGIL_IT_DNS_HOLD"
    while [ -e "$VIGIL_IT_DNS_HOLD" ]; do sleep 5; done
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
