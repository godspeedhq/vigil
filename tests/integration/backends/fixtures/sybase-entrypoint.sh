#!/bin/bash
# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# sybase-entrypoint.sh - starts the SAP ASE of compose.sybase.yaml's image
# (ASE 16.0 Developer Edition, as datagrip/sybase built it), in place of the
# image's own start, which prints a password. On the first start, the
# server takes the name in ASE_NAME (each server of a replication needs its
# own; the image builds every one as MYSYBASE) and is started again. Then
# its Backup Server, which the image has but does not start (MYSYBASE_BS,
# in its interfaces file, on port 5001), for dumps to /opt/sybase/dumps.
# It prints no password; scripts/run-sybase.sh does the rest through isql.
# Stopping the container shuts both down cleanly.

. /opt/sybase/SYBASE.sh > /dev/null
log=/opt/sybase/ASE-16_0/install/MYSYBASE.log
rs=/opt/sybase/ASE-16_0/sybase-ase.rs

# sql: a batch as sa, on standard input, the password read here.
sql() { { sed -n 's/^sqlsrv.sa_password: *//p' "$rs"; printf 'set nocount on\ngo\n'; cat; } | isql -Usa -SMYSYBASE -b -w 2000 -l 5; }
# name: the server's name, as it says it.
name() { printf 'select @@servername\ngo\n' | sql 2> /dev/null | tr -d ' \r' | grep -v '^$' | tail -n 1; }

# start: until ASE has recovered every database (it takes logins before:
# a database not yet recovered answers Msg 921), as its log says.
start() {
    local n
    n=$(wc -l < "$log" 2> /dev/null || echo 0)
    sh /opt/sybase/ASE-16_0/install/RUN_MYSYBASE > /dev/null 2>&1 &
    for _ in $(seq 1 180); do
        tail -n +"$((n + 1))" "$log" 2> /dev/null | grep -q 'Recovery complete\.' &&
            printf 'select 1\ngo\n' | sql 2> /dev/null | grep -q '^ *1 *$' && return 0
        sleep 1
    done
    echo 'ASE did not start: the end of its log:' >&2
    tail -n 30 "$log" >&2
    exit 1
}

stop() {
    printf 'shutdown SYB_BACKUP with nowait\ngo\nshutdown with nowait\ngo\n' | sql > /dev/null 2>&1
    exit 0
}
trap stop TERM INT

start
if [ -n "${ASE_NAME-}" ] && [ "$(name)" != "$ASE_NAME" ]; then
    # The image's server is in the interfaces file as MYSYBASE, which stays
    # its network name.
    printf 'sp_dropserver MYSYBASE\ngo\nsp_addserver %s, local, MYSYBASE\ngo\nshutdown with nowait\ngo\n' "$ASE_NAME" | sql > /dev/null 2>&1
    sleep 3
    start
fi
# Backup Server, as SAP's RUN_ files start it.
mkdir -p /opt/sybase/dumps
(cd /opt/sybase/ASE-16_0/install && nohup /opt/sybase/ASE-16_0/bin/backupserver -SMYSYBASE_BS -e/opt/sybase/ASE-16_0/install/MYSYBASE_BS.log \
    -N25 -C20 -I/opt/sybase/interfaces -M/opt/sybase/ASE-16_0/bin/sybmultbuf -Lus_english -Jiso_1 > /dev/null 2>&1 &)
for _ in $(seq 1 30); do grep -q 'Started listener' /opt/sybase/ASE-16_0/install/MYSYBASE_BS.log 2> /dev/null && break; sleep 1; done
echo "ASE $(name) is up, with its Backup Server"
sleep infinity &
wait
