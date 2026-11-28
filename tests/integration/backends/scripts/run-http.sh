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
# run-http.sh - the http and tcp packs against an answer of each kind, with
# their evidence kept like the other runs'.
#
#   scripts/run-http.sh
#
# It makes a CA of its own and from it a certificate for localhost; nginx
# answers plain HTTP (200, a redirect, 404, 500, and a page that waits
# forever), HTTPS with that certificate, a port that answers but not in
# HTTP, and a port that takes every connection and never answers. The http
# job runs against URLs of each kind, with the CA as HTTP_CACERT, and the
# tcp job against ports of each kind, and what each read is checked. A
# password in a URL and a token in a query are looked for in everything
# they printed: neither may be there. Then tests/integration/service-packs.sh
# runs both packs through Vigil. VIGIL_IT_HTTP_HOLD (below) keeps the targets
# up for other machines' tests.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: nginx runs in a container'
for p in curl openssl; do command -v "$p" > /dev/null 2>&1 || die "$p not found"; done
file=compose.http.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-http-it.XXXXXX") || exit 1
root=$work/none
export HTTP_CONF=$work/nginx.conf HTTP_CERTS=$work/certs
c=$HTTP_CERTS
mkdir -p "$c"
dc() { docker compose -p vigil-http --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
trap 'dc down -v > /dev/null 2>&1; evidence_save; rm -rf "$work"' EXIT

# The CA, and from it a certificate for localhost (not for 127.0.0.1).
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$c/ca.key" -out "$c/ca.pem" -days 3650 \
    -subj '/CN=Vigil Test Root CA' -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" > /dev/null 2>&1 || die 'could not make the CA'
openssl req -new -newkey rsa:2048 -nodes -keyout "$c/web.key" -out "$c/web.csr" -subj '/CN=localhost' > /dev/null 2>&1
openssl x509 -req -in "$c/web.csr" -CA "$c/ca.pem" -CAkey "$c/ca.key" -set_serial "0x$(openssl rand -hex 8)" -days 365 \
    -out "$c/web.crt" -extfile <(printf 'basicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\nsubjectAltName=DNS:localhost\n') > /dev/null 2>&1 || die 'could not make the certificate'
rm -f "$c"/*.csr
chmod 755 "$c"
chmod 644 "$c"/*
cat > "$HTTP_CONF" << 'EOF'
events {}
http {
    access_log off;
    server {
        listen 8580;
        location = / { return 200 "ok\n"; }
        location = /health { return 200 "healthy\n"; }
        location = /moved { return 301 /; }
        location = /missing { return 404; }
        location = /broken { return 500; }
        # Waits on an address that does not answer.
        location = /slow { proxy_pass http://10.255.255.1:9; proxy_connect_timeout 600s; }
    }
    server { listen 8581 ssl; ssl_certificate /certs/web.crt; ssl_certificate_key /certs/web.key; return 200 "secure\n"; }
}
stream {
    # Answers, but not in HTTP.
    server { listen 8582; return "SSH-2.0-OpenSSH_9.9\r\n"; }
    # Takes every connection and never answers.
    server { listen 8583; proxy_pass 10.255.255.1:9; proxy_connect_timeout 600s; }
}
EOF
chmod 644 "$HTTP_CONF"
evidence_start pack-http-tcp "$bk_dir/$file" "$0" "$@"
os=linux
[ "$(uname -s)" = Darwin ] && os=macos

dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'nginx would not start'; }
for _ in $(seq 1 30); do curl -s -o /dev/null http://127.0.0.1:18580/ && break; sleep 1; done
curl -s -o /dev/null http://127.0.0.1:18580/ || { dc logs --tail 20; die 'nginx never answered'; }
printf 'servers  %s\n' "$(dc ps --format '{{.Service}} {{.Image}}' | sort | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
printf 'curl     %s\n' "$(curl --version | head -n 1 | cut -d' ' -f1-2)"
printf 'bash     %s\n' "$BASH_VERSION"
echo 'targets  18580 plain HTTP (200, a health page, a redirect, 404, 500, a page that waits forever); 18581 HTTPS (a certificate for localhost, from a CA of its own); 18582 answers, not in HTTP; 18583 takes the connection, never answers; 18589 nothing listens'

h=http://127.0.0.1:18580
# The URLs, each with what it should read: up, and the reason, and the
# status (- when there is none).
urls="$h/=1_ok_200 $h/moved=1_ok_301 $h/missing=0_http_error_404 $h/broken=0_http_error_500 $h/slow=0_timeout_- https://localhost:18581/=1_ok_200 https://127.0.0.1:18581/=0_tls_failed_- http://127.0.0.1:18582/=0_bad_answer_- http://127.0.0.1:18583/=0_timeout_- http://127.0.0.1:18589/=0_refused_- http://no-such-host.invalid/=0_no_such_host_- ftp://127.0.0.1:18580/=0_bad_target_- http://vigil:hunter2-secret@127.0.0.1:18580/login=0_bad_target_- $h/health?token=t0ken-secret=1_ok_200"
http_targets=$(for x in $urls; do printf '%s ' "${x%=*}"; done)
http_targets=${http_targets% }
http_down=10
# The ports, each with what it should read.
ports='127.0.0.1:18580=1_ok 127.0.0.1:18583=1_ok 127.0.0.1:18589=0_refused no-such-host.invalid:80=0_no_such_host 10.255.255.1:9=0_timeout [2001:db8::1]:80=0_unreachable nope=0_bad_target 127.0.0.1:99999=0_bad_target'
tcp_targets=$(for x in $ports; do printf '%s ' "${x%=*}"; done)
tcp_targets=${tcp_targets% }
tcp_down=6

say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
# val <out> <metric> <target>: its value; reason <out> <target>: up's reason.
val() { awk -v m="$2" -v t="target=$3" '$1 == "metric" && $2 == m && (t == "target=" ? NF == 3 : $4 == t) { print $3; exit }' "$work/$1.out"; }
reason() { awk -v t="target=$2" '$1 == "metric" && $2 == "up" && $4 == t { sub(/^reason=/, "", $5); print $5; exit }' "$work/$1.out"; }
# tagof <url>: its tag, as the job makes it: no query, no login.
tagof() { printf '%s' "$1" | sed 's/[?#].*//; s|^\([a-z]*://\)[^/@]*@|\1|' | tr -c 'A-Za-z0-9@._:/+\n-' '_'; }
run() {
    printf '\n$ %s bash packs/%s%s\n' "$2" "$3" "${4:+   ($4)}"
    local start end
    start=$(date +%s)
    bash "$bk_repo/packs/$3" > "$work/$1.out" 2> "$work/$1.err"
    printf 'exit %s\n' "$?" >> "$work/$1.err"
    end=$(date +%s)
    echo $((end - start)) > "$work/$1.secs"
    cat "$work/$1.out"
    grep -v '^exit 0$' "$work/$1.err"
}

say "The http job: every URL, as it prints them."
HTTP_TARGETS=$http_targets HTTP_CACERT=$c/ca.pem HTTP_TIMEOUT=5 run http "HTTP_TARGETS=... HTTP_CACERT=ca.pem HTTP_TIMEOUT=5" "http/$os/urls.sh"
say "What it read."
check 'the job runs' 'exit 0' "$(tail -n 1 "$work/http.err")"
check 'every URL counted; those down counted' "14 $http_down" "$(val http targets '') $(val http targets_down '')"
for x in $urls; do
    u=${x%=*}
    w=${x##*=}
    t=$(tagof "$u")
    st=$(val http status_code "$t")
    check "$u" "$w" "$(val http up "$t")_$(reason http "$t")_${st:--}"
done
check 'an answer is timed' yes "$(awk -v m="$(val http response_ms "$h/")" 'BEGIN { print (m >= 0 && m < 5000) ? "yes" : "no [" m "]" }')"
check 'a login and a query are in no tag, and neither secret is printed' 'none' "$(grep -l 'hunter2-secret\|t0ken-secret' "$work/http.out" "$work/http.err" || echo none)"
check 'the page that waits forever, and the port that never answers: within HTTP_TIMEOUT each' yes "$(awk -v s="$(cat "$work/http.secs")" 'BEGIN { print (s < 20) ? "yes" : "no [" s "]" }')"
check 'without the CA, HTTPS from it is not trusted' tls_failed "$(HTTP_TARGETS=https://localhost:18581/ bash "$bk_repo/packs/http/$os/urls.sh" | awk '$2 == "up" { sub(/^reason=/, "", $5); print $5 }')"
check 'a CA that cannot be read: the run fails, and says why' '1 yes' "$(HTTP_TARGETS=$h/ HTTP_CACERT=/nonexistent/ca.pem bash "$bk_repo/packs/http/$os/urls.sh" > /dev/null 2> "$work/noca.err"; echo "$?") $(grep -q 'HTTP_CACERT: cannot read' "$work/noca.err" && echo yes || echo no)"
check 'no URLs: none counted, the run succeeding' '0 metric targets 0 metric targets_down 0' "$(HTTP_TARGETS= bash "$bk_repo/packs/http/$os/urls.sh" > "$work/none.out" 2>&1; echo "$?" $(cat "$work/none.out"))"

say "The tcp job: every port, as it prints them."
TCP_TARGETS=$tcp_targets TCP_TIMEOUT=3 run tcp "TCP_TARGETS=... TCP_TIMEOUT=3" "tcp/$os/ports.sh"
say "What it read."
check 'the job runs' 'exit 0' "$(tail -n 1 "$work/tcp.err")"
check 'every port counted; those down counted' "8 $tcp_down" "$(val tcp targets '') $(val tcp targets_down '')"
for x in $ports; do
    p=${x%=*}
    t=$(printf '%s' "$p" | tr -c 'A-Za-z0-9@._:/+\n-' '_')
    check "$p" "${x##*=}" "$(val tcp up "$t")_$(reason tcp "$t")"
done
check 'a connection is timed; the port that never answers takes it all the same' 'yes yes' "$(for p in 127.0.0.1:18580 127.0.0.1:18583; do awk -v m="$(val tcp connect_ms "$p")" 'BEGIN { print (m != "" && m >= 0 && m < 3000) ? "yes" : "no [" m "]" }'; done | tr '\n' ' ' | sed 's/ $//')"
check 'the address that never answers: within TCP_TIMEOUT' yes "$(awk -v s="$(cat "$work/tcp.secs")" 'BEGIN { print (s < 10) ? "yes" : "no [" s "]" }')"
check 'no ports: none counted, the run succeeding' '0 metric targets 0 metric targets_down 0' "$(TCP_TARGETS= bash "$bk_repo/packs/tcp/$os/ports.sh" > "$work/none.out" 2>&1; echo "$?" $(cat "$work/none.out"))"

say "Both packs through Vigil."
export VIGIL_IT_HTTP=$http_targets VIGIL_IT_HTTP_CACERT=$c/ca.pem VIGIL_IT_HTTP_DOWN=$http_down VIGIL_IT_HTTP_SECRETS='hunter2-secret t0ken-secret'
export VIGIL_IT_TCP=$tcp_targets VIGIL_IT_TCP_DOWN=$tcp_down
bash "$bk_repo/tests/integration/service-packs.sh"
rc=$?
# VIGIL_IT_HTTP_HOLD=<file>: the targets stay up for the tests of other
# machines, until <file> is deleted; the CA is copied beside it.
if [ -n "${VIGIL_IT_HTTP_HOLD-}" ]; then
    cp "$c/ca.pem" "$VIGIL_IT_HTTP_HOLD.ca.pem"
    : > "$VIGIL_IT_HTTP_HOLD"
    printf 'hold     the targets stay up (18580 to 18583) until %s is deleted; the CA is %s.ca.pem\n' "$VIGIL_IT_HTTP_HOLD" "$VIGIL_IT_HTTP_HOLD"
    while [ -e "$VIGIL_IT_HTTP_HOLD" ]; do sleep 5; done
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
