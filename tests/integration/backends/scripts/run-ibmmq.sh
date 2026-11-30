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
# run-ibmmq.sh - the ibmmq pack against IBM MQ queue managers in trouble on
# purpose, with its evidence kept like the other runs'.
#
#   scripts/run-ibmmq.sh
#
# It starts compose.ibmmq.yaml: QM1 and QM2, from IBM's own image of MQ
# Advanced for Developers. On QM1, in trouble on purpose:
# - APP.ORDERS: 95 messages of its maximum 100, and nobody reading it;
# - APP.LIVE: an application reading it, as messages arrive;
# - APP.HELD: gets disabled, messages waiting;
# - the dead-letter queue, with messages on it;
# - QM1.TO.QM2, a sender to QM2, running; QM1.TO.GONE, a sender to an
#   address that drops the packets, retrying, a message waiting on its
#   transmission queue; QM1.HALTED, a sender stopped;
# - QM3, a queue manager made and not started.
# The pack reads QM1 in bindings, as vigilmon (display authority only, as
# packs/ibmmq/README.md grants it), and as a client, as the image's user app
# (given the client's display authority), its password the run's own, on
# runmqsc's standard input. Then a queue manager not there, an account with
# no authority, a wrong password, nothing listening, a host not there, an
# address that drops the packets, and no MQ_QMGR. Then
# tests/integration/service-packs.sh runs the pack through Vigil, in QM1's
# container, as vigilmon. VIGIL_IT_IBMMQ_HOLD (below) keeps QM1 up for
# other machines' tests.

set -u

here=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC1091
. "$here/common.sh"

command -v docker > /dev/null 2>&1 || die 'docker not found: the queue managers run in containers'
command -v openssl > /dev/null 2>&1 || die 'openssl not found: it makes the password'
file=compose.ibmmq.yaml
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-ibmmq-it.XXXXXX") || exit 1
chmod 700 "$work"
root=$work/none
export MQ_IT_DIR=$work/mq
mkdir -p "$MQ_IT_DIR"
dc() { docker compose -p vigil-ibmmq --project-directory "$bk_dir" -f "$bk_dir/$file" "$@"; }
secrets() { cat "$MQ_IT_DIR/app.pw" 2> /dev/null; }
trap 'dc down -v > /dev/null 2>&1; evidence_save $(secrets); rm -rf "$work"' EXIT
(umask 022 && openssl rand -hex 12 > "$MQ_IT_DIR/app.pw")

# The display authority packs/ibmmq/README.md grants: in bindings, and as
# a client (which also puts its commands to the command queue, and gets
# the replies from a queue made from the model SYSTEM.MQSC.REPLY.QUEUE).
cat > "$MQ_IT_DIR/qm1.mqsc" << 'EOF'
SET AUTHREC PRINCIPAL('vigilmon') OBJTYPE(QMGR) AUTHADD(CONNECT,INQ,DSP)
SET AUTHREC PROFILE('**') PRINCIPAL('vigilmon') OBJTYPE(QUEUE) AUTHADD(DSP,INQ)
SET AUTHREC PROFILE('**') PRINCIPAL('vigilmon') OBJTYPE(CHANNEL) AUTHADD(DSP)
SET AUTHREC PRINCIPAL('app') OBJTYPE(QMGR) AUTHADD(CONNECT,INQ,DSP)
SET AUTHREC PROFILE('**') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(DSP,INQ)
SET AUTHREC PROFILE('DEV.**') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(DSP)
SET AUTHREC PROFILE('**') PRINCIPAL('app') OBJTYPE(CHANNEL) AUTHADD(DSP)
SET AUTHREC PROFILE('SYSTEM.ADMIN.COMMAND.QUEUE') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(PUT,INQ,DSP)
SET AUTHREC PROFILE('SYSTEM.MQSC.REPLY.QUEUE') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(GET,BROWSE,INQ,DSP)
ALTER QMGR MONQ(MEDIUM)
DEFINE QLOCAL(APP.ORDERS) MAXDEPTH(100) REPLACE
DEFINE QLOCAL(APP.LIVE) REPLACE
DEFINE QLOCAL(APP.HELD) REPLACE
DEFINE QLOCAL(QM2) USAGE(XMITQ) REPLACE
DEFINE QLOCAL(GONE) USAGE(XMITQ) REPLACE
DEFINE QLOCAL(HALTED) USAGE(XMITQ) REPLACE
DEFINE QREMOTE(TO.QM2) RNAME(APP.IN) RQMNAME(QM2) XMITQ(QM2) REPLACE
DEFINE QREMOTE(TO.GONE) RNAME(APP.IN) RQMNAME(GONE) XMITQ(GONE) REPLACE
DEFINE CHANNEL(QM1.TO.QM2) CHLTYPE(SDR) CONNAME('qm2(1414)') XMITQ(QM2) REPLACE
DEFINE CHANNEL(QM1.TO.GONE) CHLTYPE(SDR) CONNAME('10.255.255.1(1414)') XMITQ(GONE) REPLACE
DEFINE CHANNEL(QM1.HALTED) CHLTYPE(SDR) CONNAME('qm2(1414)') XMITQ(HALTED) REPLACE
EOF
cat > "$MQ_IT_DIR/qm2.mqsc" << 'EOF'
DEFINE QLOCAL(APP.IN) REPLACE
DEFINE CHANNEL(QM1.TO.QM2) CHLTYPE(RCVR) REPLACE
DEFINE CHANNEL(QM1.HALTED) CHLTYPE(RCVR) REPLACE
SET CHLAUTH('QM1.*') TYPE(ADDRESSMAP) ADDRESS('*') USERSRC(MAP) MCAUSER('app') ACTION(REPLACE)
SET AUTHREC PRINCIPAL('app') OBJTYPE(QMGR) AUTHADD(SETALL)
SET AUTHREC PROFILE('APP.IN') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(PUT,INQ,SETALL)
SET AUTHREC PROFILE('DEV.DEAD.LETTER.QUEUE') PRINCIPAL('app') OBJTYPE(QUEUE) AUTHADD(PUT,INQ,SETALL)
EOF
chmod 644 "$MQ_IT_DIR"/*.mqsc && chmod 755 "$MQ_IT_DIR"

evidence_start pack-ibmmq "$bk_dir/$file" "$0" "$@"
dc build -q > "$work/build.log" 2>&1 || { tail -n 20 "$work/build.log"; die 'the image would not build'; }
dc up -d > "$work/up.log" 2>&1 || { tail -n 20 "$work/up.log"; die 'the queue managers would not start'; }
q1=$(dc ps -q qm1)
q2=$(dc ps -q qm2)
for ct in "$q1" "$q2"; do
    for _ in $(seq 1 90); do docker exec "$ct" chkmqready > /dev/null 2>&1 && break; sleep 2; done
done
mqsc() { docker exec -i "$1" runmqsc -e "$2"; }
put() { docker exec -i "$q1" /opt/mqm/samp/bin/amqsput "$1" QM1 > /dev/null; }
say() { printf '\n# %s\n' "$*"; }
pass=0
fail=0
check() {
    if [ "$2" = "$3" ]; then pass=$((pass + 1)); printf '  PASS  %s\n' "$1"; else fail=$((fail + 1)); printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"; fi
}
val() { grep -E "^metric $2 [^ ]+( .*)?$3" "$work/$1.out" | head -n 1 | awk '{ print $3 }'; }
least() { awk -v v="$(val "$1" "$2" "$3")" -v a="$4" 'BEGIN { print (v ~ /^-?[0-9.]+$/ && v + 0 >= a) ? "yes" : "no [" v "]" }'; }
has() { grep -qE "^metric $2( |$).*$3" "$work/$1.out" && echo yes || echo no; }
code() { tail -n 1 "$work/$1.err" | awk '{ print $2 }'; }
said() { grep -q -- "$2" "$work/$1.err" && echo yes || echo no; }
docker cp "$bk_repo/packs/ibmmq/linux/." "$q1:/tmp/pack"
docker exec -u 0 "$q1" chmod -R a+rX /tmp/pack
# local <name> <out> <user> <env...>: a job in bindings, in QM1's container.
local_() {
    local j=$1 o=$2 u=$3 e=''
    shift 3
    for x in "$@"; do e="$e -e $x"; done
    printf '\n$ %s bash packs/ibmmq/linux/%s.sh   (in QM1'"'"'s container, as %s)\n' "$*" "$j" "$u"
    docker exec -u "$u" $e "$q1" bash "/tmp/pack/$j.sh" > "$work/$o.out" 2> "$work/$o.err"
    printf 'exit %s\n' "$?" >> "$work/$o.err"
    cat "$work/$o.out"
    grep -v '^exit 0$' "$work/$o.err"
}
# client <name> <out> <password file> <env...>: a job as a client, from a
# container of its own, as app, its password on standard input.
client() {
    local j=$1 o=$2 pw=$3 e=''
    shift 3
    for x in "$@"; do e="$e -e $x"; done
    printf '\n$ %s MQ_USER=app bash packs/ibmmq/linux/%s.sh   (a client, MQ_PASSWORD app'"'"'s%s)\n' "$*" "$j" "$([ "$pw" = /dev/null ] && echo ', none' || true)"
    docker run --rm -i --network "$(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$q1")" \
        -v "$bk_repo/packs/ibmmq/linux:/tmp/pack:ro" -e MQ_USER=app $e --entrypoint bash vigil-it-ibmmq:1 \
        -c 'read -r MQ_PASSWORD; export MQ_PASSWORD; bash /tmp/pack/'"$j"'.sh' < "$pw" > "$work/$o.out" 2> "$work/$o.err"
    printf 'exit %s\n' "$?" >> "$work/$o.err"
    cat "$work/$o.out"
    grep -v '^exit 0$' "$work/$o.err"
}

say 'The queue managers.'
docker exec "$q1" dspmq -o all | sed 's/^/  /'
docker exec "$q2" dspmq | sed 's/^/  /'

say 'QM1 in trouble: 95 orders of 100 and nobody reading; a reader on APP.LIVE; APP.HELD with gets disabled; the dead-letter queue; three senders.'
for i in $(seq 1 95); do echo "order $i"; done | put APP.ORDERS
docker exec -d "$q1" bash -c 'while :; do /opt/mqm/samp/bin/amqsget APP.LIVE QM1 > /dev/null 2>&1; done'
sleep 2
for i in 1 2 3; do echo "live $i"; done | put APP.LIVE
for i in 1 2 3 4 5; do echo "held $i"; done | put APP.HELD
printf 'ALTER QLOCAL(APP.HELD) GET(DISABLED)\n' | mqsc "$q1" QM1 | grep -c AMQ8008I | sed 's/^/  APP.HELD altered: /'
for i in 1 2 3; do echo "undeliverable $i"; done | put DEV.DEAD.LETTER.QUEUE
echo 'to QM2' | put TO.QM2
echo 'to nowhere' | put TO.GONE
printf 'START CHANNEL(QM1.TO.QM2)\nSTART CHANNEL(QM1.TO.GONE)\nSTART CHANNEL(QM1.HALTED)\n' | mqsc "$q1" QM1 > /dev/null
sleep 8
printf 'STOP CHANNEL(QM1.HALTED)\n' | mqsc "$q1" QM1 > /dev/null
sleep 5
printf 'DISPLAY CHSTATUS(QM1.*) STATUS\n' | mqsc "$q1" QM1 | grep -o 'CHANNEL([^)]*)\|STATUS([^)]*)' | paste - - | sed 's/^/  /'
docker exec "$q1" crtmqm QM3 > /dev/null 2>&1 && echo '  QM3: made, not started'

say 'QM1 in bindings, as vigilmon: display authority only.'
local_ status q1.status vigilmon MQ_QMGR=QM1
check 'QM1: up, 9.4.5.0, its command server and channel initiator running, queue monitoring on' '1 yes 1 1 1' "$(val q1.status up '') $(has q1.status info version=9.4.5.0) $(val q1.status command_server '') $(val q1.status channel_initiator '') $(val q1.status queue_monitoring '')"
check 'QM1: 3 messages on its dead-letter queue; its log and connections read' '3 yes yes' "$(val q1.status dead_letter_messages queue=DEV.DEAD.LETTER.QUEUE) $(has q1.status log_in_use_pct '') $(least q1.status connections '' 1)"
local_ queues q1.queues vigilmon MQ_QMGR=QM1
check 'APP.ORDERS: 95 of 100, nobody reading, its oldest message seconds old' '95 95.00 0 yes' "$(val q1.queues depth queue=APP.ORDERS) $(val q1.queues depth_pct queue=APP.ORDERS) $(val q1.queues readers queue=APP.ORDERS) $(least q1.queues oldest_message_seconds queue=APP.ORDERS 5)"
check 'APP.LIVE: read as messages arrive: a reader, nothing waiting, a get seconds ago' '1 0 yes' "$(val q1.queues readers queue=APP.LIVE) $(val q1.queues depth queue=APP.LIVE) $(has q1.queues last_get_seconds queue=APP.LIVE)"
check 'APP.HELD: gets disabled, 5 waiting' '0 5' "$(val q1.queues get_enabled queue=APP.HELD) $(val q1.queues depth queue=APP.HELD)"
check 'GONE: the transmission queue of the sender that cannot reach, its message waiting' '1 yes' "$(val q1.queues depth 'queue=GONE kind=xmit') $(has q1.queues depth 'queue=GONE kind=xmit')"
check 'the dead-letter queue, tagged; one queue nearly full' 'yes 1' "$(has q1.queues depth 'queue=DEV.DEAD.LETTER.QUEUE kind=deadletter') $(val q1.queues queues_nearly_full '')"
check 'SYSTEM.* left out, but for transmission queues' 'no' "$(grep -q 'queue=SYSTEM\.ADMIN' "$work/q1.queues.out" && echo yes || echo no)"
local_ channels q1.channels vigilmon MQ_QMGR=QM1
check 'QM1.TO.QM2 running, QM1.TO.GONE retrying, QM1.HALTED stopped' '1 1 1' "$(val q1.channels running channel=QM1.TO.QM2) $(val q1.channels retrying channel=QM1.TO.GONE) $(val q1.channels stopped channel=QM1.HALTED)"
check 'the totals: 1 running, 1 retrying, 1 stopped; messages moved to QM2' '1 1 1 yes' "$(val q1.channels channels_running '') $(val q1.channels channels_retrying '') $(val q1.channels channels_stopped '') $(least q1.channels messages channel=QM1.TO.QM2 1)"

say 'QM1 as a client, as app, its password on runmqsc'"'"'s standard input.'
S="MQSERVER=DEV.APP.SVRCONN/TCP/qm1(1414)"
client status c.status "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "$S"
check 'a client: up, the same queue manager' '1 yes' "$(val c.status up '') $(has c.status info qmgr=QM1)"
client queues c.queues "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "$S"
check 'a client: APP.ORDERS 95 of 100' 95 "$(val c.queues depth queue=APP.ORDERS)"
client channels c.channels "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "$S"
check 'a client: QM1.TO.GONE retrying; its own connection counted on DEV.APP.SVRCONN' '1 yes' "$(val c.channels retrying channel=QM1.TO.GONE) $(least c.channels instances channel=DEV.APP.SVRCONN 1)"

say 'Not there, not started, no authority, a wrong password, nothing listening, no such host, packets dropped, nothing set.'
local_ status none vigilmon MQ_QMGR=NOPE
check 'a queue manager not there: up 0, missing' '0 metric up 0 reason=missing' "$(code none) $(cat "$work/none.out")"
local_ status qm3 vigilmon MQ_QMGR=QM3
check 'QM3, made and not started: up 0, stopped' '0 metric up 0 reason=stopped' "$(code qm3) $(cat "$work/qm3.out")"
local_ status intruder intruder MQ_QMGR=QM1
check 'an account with no authority: the run fails, and says so' '1 yes' "$(code intruder) $(said intruder 'Not authorized')"
printf 'not-the-password\n' > "$work/wrong.pw"
client status wrongpw "$work/wrong.pw" MQ_QMGR=QM1 "$S"
check 'a wrong password: the run fails, and says so' '1 yes' "$(code wrongpw) $(said wrongpw 'Not authorized')"
client status noport "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "MQSERVER=DEV.APP.SVRCONN/TCP/qm1(1499)"
check 'nothing listening: up 0, unreachable' '0 metric up 0 reason=unreachable' "$(code noport) $(cat "$work/noport.out")"
client status nohost "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "MQSERVER=DEV.APP.SVRCONN/TCP/nohost.invalid(1414)"
check 'a host not there: up 0, unreachable' '0 metric up 0 reason=unreachable' "$(code nohost) $(cat "$work/nohost.out")"
s=$(date +%s)
client status dropped "$MQ_IT_DIR/app.pw" MQ_QMGR=QM1 "MQSERVER=DEV.APP.SVRCONN/TCP/10.255.255.1(1414)"
check 'packets dropped: up 0, unreachable, within the job'"'"'s max_runtime' '0 metric up 0 reason=unreachable yes' "$(code dropped) $(cat "$work/dropped.out") $([ $(( $(date +%s) - s )) -le 40 ] && echo yes || echo no)"
local_ queues unset vigilmon
check 'no MQ_QMGR: up 0, unset' '0 metric up 0 reason=unset' "$(code unset) $(cat "$work/unset.out")"
check 'the password: in nothing the jobs printed' '' "$(grep -rlF -f <(secrets) "$work"/*.out "$work"/*.err 2> /dev/null)"

say 'The pack through Vigil, in QM1'"'"'s container, as vigilmon.'
docker exec -u 0 "$q1" bash -c 'rm -rf /tmp/vigil-repo && mkdir -p /tmp/vigil-repo'
tar -C "$bk_repo" --exclude=./.git --exclude=./.temp --exclude=./tests/integration/backends/reports -cf - . | docker cp - "$q1:/tmp/vigil-repo"
docker exec -u 0 "$q1" chown -R vigilmon /tmp/vigil-repo
docker exec -u vigilmon -e VIGIL_IT_IBMMQ_QMGR=QM1 -e VIGIL_IT_IBMMQ_DOWN_QMGR=QM3 "$q1" bash /tmp/vigil-repo/tests/integration/service-packs.sh | grep -v '  SKIP  '
rc=${PIPESTATUS[0]}

# VIGIL_IT_IBMMQ_HOLD=<file>: QM1 stays up (its listener on
# 127.0.0.1:21414), app's password in <file>.pw (this account's alone), for
# the tests of other machines, until <file> is deleted.
if [ -n "${VIGIL_IT_IBMMQ_HOLD-}" ]; then
    (umask 077 && cp "$MQ_IT_DIR/app.pw" "$VIGIL_IT_IBMMQ_HOLD.pw")
    : > "$VIGIL_IT_IBMMQ_HOLD"
    printf 'hold     QM1 stays up (127.0.0.1:21414) until %s is deleted\n' "$VIGIL_IT_IBMMQ_HOLD"
    while [ -e "$VIGIL_IT_IBMMQ_HOLD" ]; do sleep 5; done
    rm -f "$VIGIL_IT_IBMMQ_HOLD.pw"
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$rc" -eq 0 ]
