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
# Integration test: the service packs (packs/postgres, packs/mysql,
# packs/redis, packs/mssql, packs/kafka and the others below) against real
# servers, on Linux and macOS. The twin of Service-Packs.ps1, which tests
# those with a Windows script on Windows.
#
# A pack is tested only when its server is given, and SKIPped otherwise:
#   VIGIL_IT_PG_HOST, VIGIL_IT_PG_PORT   a PostgreSQL server (default port 5432)
#   VIGIL_IT_PG_PASSWORD                 its vigil_monitor role's password; the
#                                        role has pg_monitor and nothing more
#   VIGIL_IT_PG_SUPER_PASSWORD           optional: its postgres superuser's, to
#                                        make dead rows and an unused slot
#   VIGIL_IT_PG_REPLICA_HOST, _PORT      optional: a streaming replica of it
#                                        (compose.replication.yaml)
#   VIGIL_IT_MYSQL_HOST, _PORT           a MySQL or MariaDB server (default
#                                        port 3306)
#   VIGIL_IT_MYSQL_PASSWORD              its vigil_monitor user's password;
#                                        the user has PROCESS and REPLICATION
#                                        CLIENT (and on MariaDB REPLICA
#                                        MONITOR), and nothing more
#   VIGIL_IT_MYSQL_ROOT_PASSWORD         optional: its root's, to hold a row
#                                        lock and make a deadlock
#   VIGIL_IT_MYSQL_REPLICA_HOST, _PORT   optional: a replica of it
#                                        (compose.mysql.yaml)
#   VIGIL_IT_REDIS_HOST, _PORT           a Redis or Valkey server (default
#                                        port 6379)
#   VIGIL_IT_REDIS_PASSWORD              its vigil_monitor user's password; the
#                                        user may run INFO and PING, and
#                                        nothing more
#   VIGIL_IT_REDIS_ADMIN_PASSWORD        optional: its admin user's, to make
#                                        keys, lookups, a blocked client,
#                                        evictions and a snapshot
#   VIGIL_IT_REDIS_REPLICA_HOST, _PORT   optional: a replica of it
#   VIGIL_IT_REDIS_TLS_HOST, _PORT       optional: a server that speaks TLS
#                                        only, its default user open, with
#   VIGIL_IT_REDIS_CACERT                the CA its certificate is from
#                                        (compose.redis.yaml has all three)
#   VIGIL_IT_MSSQL_HOST, _PORT           a SQL Server (default port 1433), by
#                                        the name on its certificate
#   VIGIL_IT_MSSQL_PASSWORD              its vigil_monitor login's password; the
#                                        login has what packs/README.md says
#                                        to grant, and nothing more
#   VIGIL_IT_MSSQL_CACERT                the CA its certificate is from, when
#                                        the system does not trust it
#   VIGIL_IT_MSSQL_SA_PASSWORD           optional: sa's, to make a database,
#                                        backups, an integrity check, blocking
#                                        and a failing Agent job
#   VIGIL_IT_MSSQL_REPLICA_HOST, _PORT   optional: the secondary of its
#                                        availability group (compose.mssql.yaml
#                                        has both, scripts/run-mssql.sh sets
#                                        them up)
#   VIGIL_IT_KAFKA_BOOTSTRAP             a Kafka cluster's SASL_SSL listener
#                                        (host:port, comma-separated), SCRAM
#   VIGIL_IT_KAFKA_PASSWORD              its vigil_monitor user's password; the
#                                        user has the ACLs packs/README.md lists,
#                                        and nothing more
#   VIGIL_IT_KAFKA_CACERT                the CA its certificates are from
#   VIGIL_IT_KAFKA_HOME                  Kafka's command-line tools (3.9 on)
#   VIGIL_IT_KAFKA_JMX                   optional: its brokers' JMX, host:port
#                                        each, comma-separated
#   VIGIL_IT_KAFKA_ADMIN_BOOTSTRAP       optional: a PLAINTEXT listener that may
#                                        do anything, to make topics, messages
#                                        and a consumer group with lag
#                                        (compose.kafka.yaml has all of these;
#                                        scripts/run-kafka.sh sets them up)
#   VIGIL_IT_BEAM_DIST, _COOKIE          Erlang nodes and their cookie, with
#                                        _ERLANG, _PROMETHEUS, _DUMPS and
#                                        _TROUBLE (scripts/run-beam.sh)
#   VIGIL_IT_RABBITMQ_TARGETS            RabbitMQ nodes' Prometheus pages
#                                        (scripts/run-rabbitmq.sh)
#   VIGIL_IT_JENKINS_URL, _USER, _TOKEN  a Jenkins, a read-only user and its
#                                        API token (scripts/run-jenkins.sh)
#   VIGIL_IT_ES_URL, _USER, _PASSWORD,   an Elasticsearch cluster, a user that
#     _CACERT                            may only monitor, its password and
#                                        the CA (scripts/run-elasticsearch.sh)
#   VIGIL_IT_OS_URL, _USER, _PASSWORD,   the same for OpenSearch
#     _CACERT                            (scripts/run-opensearch.sh)
#   VIGIL_IT_CRDB_URL, _USER, _PASSWORD, a CockroachDB node's HTTP port, a user
#     _CACERT                            with VIEWCLUSTERMETADATA,
#                                        VIEWCLUSTERSETTING and VIEWJOB, its
#                                        password, and the cluster's CA
#                                        (scripts/run-cockroachdb.sh)
#   VIGIL_IT_CLICKHOUSE_URL, _USER,      a ClickHouse server's HTTP interface,
#     _PASSWORD                          its read-only user and password
#                                        (scripts/run-clickhouse.sh)
#   VIGIL_IT_MONGODB_URL, _USER,         a MongoDB server, a user with
#     _PASSWORD, VIGIL_IT_MONGOSH        clusterMonitor, its password, and
#                                        mongosh (scripts/run-mongodb.sh)
#   VIGIL_IT_ORACLE_HOST, _PORT,         an Oracle database (its CDB root's
#     _SERVICE, _PASSWORD,               service), C##VIGIL_MONITOR's password,
#     VIGIL_IT_ORACLE_SQLPLUS            and SQL*Plus (scripts/run-oracle.sh)
#   VIGIL_IT_ZOOKEEPER_SERVERS           ZooKeeper servers, host:port;...,
#                                        that allow mntr, ruok and isro
#                                        (scripts/run-zookeeper.sh)
#   VIGIL_IT_NGINX_URL                   an nginx stub_status page
#   VIGIL_IT_WEB_NGINX, _HTTPD, _CADDY, _HAPROXY, _PHPFPM
#                                        a web pack's settings, NAME=value
#                                        separated by |, and _<PACK>_DOWN, one
#                                        where nothing answers (scripts/run-web.sh
#                                        sets them up)
#   VIGIL_IT_OBS_PROMETHEUS, _ALERTMANAGER, _GRAFANA, _LOKI, _MIMIR, _TEMPO,
#   _OTELCOL, _VICTORIAMETRICS, _VICTORIALOGS, _ETCD, _OPENBAO, _TRAEFIK, _NATS,
#   _INFLUXDB
#                                        the same for a pack that watches a
#                                        monitoring stack, with _<PACK>_DOWN;
#                                        VIGIL_IT_OBS_GRAFANA_TOKEN, a Viewer's
#                                        token for Grafana's data sources
#                                        (scripts/run-obs.sh sets them up;
#                                        scripts/run-etcd.sh, etcd's;
#                                        scripts/run-openbao.sh, OpenBao's,
#                                        with VIGIL_IT_OBS_OPENBAO_TOKEN;
#                                        scripts/run-influxdb.sh, InfluxDB's)
#   VIGIL_IT_DOCKER, VIGIL_IT_PODMAN     the same for the docker and podman
#                                        packs: "DOCKER_HOST=unix://..." and
#                                        "CONTAINER_HOST=" (empty: this
#                                        account's own Podman), with _DOWN
#                                        (scripts/run-containers.sh sets
#                                        them up, with containers to read)
#   VIGIL_IT_SQLITE                      SQLite databases for the sqlite pack,
#                                        separated by ;, the last one not there
#                                        (scripts/run-sqlite.sh makes them)
#   VIGIL_IT_TLS                         targets for the tls pack, separated by
#                                        spaces, with VIGIL_IT_TLS_CACERT (their
#                                        CA) and VIGIL_IT_TLS_FAILED (how many
#                                        fail a check) (scripts/run-tls.sh)
#   VIGIL_IT_HTTP                        URLs for the http pack, separated by
#                                        spaces, with VIGIL_IT_HTTP_CACERT (their
#                                        CA), VIGIL_IT_HTTP_DOWN (how many are
#                                        down) and VIGIL_IT_HTTP_SECRETS (a
#                                        password and a token in them, never to
#                                        be written) (scripts/run-http.sh)
#   VIGIL_IT_TCP                         ports for the tcp pack, host:port
#                                        separated by spaces, with
#                                        VIGIL_IT_TCP_DOWN (scripts/run-http.sh)
#   VIGIL_IT_DNS                         names for the dns pack, separated by
#                                        spaces, with VIGIL_IT_DNS_FAILED (how
#                                        many fail) (scripts/run-dns.sh)
#   VIGIL_IT_NTP                         NTP servers for the ntp pack, separated
#                                        by spaces, with VIGIL_IT_NTP_DOWN (how
#                                        many are down) (scripts/run-ntp.sh)
#   VIGIL_IT_DB2_HOST                    IBM Db2 for the db2 pack, with
#                                        VIGIL_IT_DB2_DATABASE,
#                                        VIGIL_IT_DB2_PASSWORD (vigilmon's) and
#                                        VIGIL_IT_DB2_CLIDRIVER (the CLI
#                                        driver's folder) (run in the client
#                                        of scripts/run-db2.sh)
#   VIGIL_IT_SYBASE_SERVER               SAP ASE for the sybase pack (host:port),
#                                        with VIGIL_IT_SYBASE_PASSWORD
#                                        (vigil_monitor's) and
#                                        VIGIL_IT_SYBASE_ISQL (isql) (run in the
#                                        container of scripts/run-sybase.sh)
#   VIGIL_IT_SYSTEMD                     units for the systemd pack, separated by
#                                        spaces, with VIGIL_IT_SYSTEMD_FAILED (a
#                                        unit that has failed) (run in the
#                                        machine of scripts/run-systemd.sh)
#   VIGIL_IT_BORG_REPO                   a BorgBackup repository for the borg
#                                        pack, with VIGIL_IT_BORG_RSH (its
#                                        ssh command), VIGIL_IT_BORG_PASSPHRASE
#                                        and VIGIL_IT_BORG_REPO_PATH (its folder
#                                        on this machine) (run in the server of
#                                        scripts/run-borg.sh)
#   VIGIL_IT_MEMCACHED_HOST, _PORT       a Memcached server for the memcached
#                                        pack, with optional
#                                        VIGIL_IT_MEMCACHED_TLS_HOST, _TLS_PORT
#                                        and _CACERT (one with TLS) and
#                                        VIGIL_IT_MEMCACHED_DOWN_PORT (nothing
#                                        listening) (scripts/run-memcached.sh)
#   VIGIL_IT_RESTIC_REPOSITORY           a restic repository for the restic
#                                        pack, with VIGIL_IT_RESTIC_PASSWORD,
#                                        and optional
#                                        VIGIL_IT_RESTIC_REST_USERNAME and
#                                        _REST_PASSWORD (a REST server's
#                                        login) (run in the client of
#                                        scripts/run-restic.sh)
#   VIGIL_IT_IBMMQ_QMGR                  an IBM MQ queue manager for the ibmmq
#                                        pack, in bindings; as a client with
#                                        VIGIL_IT_IBMMQ_SERVER (its MQSERVER),
#                                        _USER and _PASSWORD; _PATH its
#                                        installation; _DOWN_QMGR one not
#                                        running (scripts/run-ibmmq.sh)
#   VIGIL_IT_WIREGUARD                   1 where WireGuard runs and this account
#                                        has the wireguard pack's sudoers rule,
#                                        with VIGIL_IT_WIREGUARD_SECRETS, a file of
#                                        its keys, none of which may be written
#                                        anywhere (scripts/run-wireguard.sh)
# CI starts them as service containers; tests/integration/backends has
# them for a machine of your own (scripts/run-pack.sh, compose.*.yaml).
#
# For each pack: it is off until enabled; vigil pack enable puts its jobs in
# the configuration; each job runs and reports what the server says; a
# server that is down reads as up 0; and its metrics reach a backend. For
# postgres also: a long query and transaction are seen, a session idle in
# its transaction and one blocked behind its lock, a sort spilled to disk,
# dead rows and an unused replication slot, a replica from both sides; the
# other jobs say nothing while the server is down; a wrong password fails
# the run and says why, and the password is written nowhere. For mysql
# also: a row lock held by a transaction idle on its connection, with
# another waiting for it, and a deadlock; a replica from both sides; a wrong
# password and a server that is down. For redis also: keys in two
# databases, lookups that hit and miss, a blocked client, evictions at
# maxmemory and a snapshot; a replica from both sides; TLS against a CA, and
# refused when the certificate cannot be trusted or when asked without TLS;
# a server with no password; a wrong password, even where the server's
# default user would answer; a user that may not run INFO; and a server
# that is down. For mssql also: a session asleep with its transaction open
# and another blocked behind it, backups and an integrity check just done,
# Agent's jobs unreadable without their grants and then a failed one seen; an
# availability group from both sides; a certificate it cannot trust and a
# wrong password, which fail the run; and a server that is down. For kafka
# also: through an admin listener, a topic with messages, a group behind on
# it and a topic with one replica; the brokers' JMX; a certificate it cannot
# trust, which fails the run but is still read and reported untrusted; a
# wrong password; a cluster that is down; and no client configuration, with
# its password, left behind.
#
# Exit code: 0 all passed or skipped, 1 any failed.

set -u

here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$(dirname "$here")")
work=$(mktemp -d "${TMPDIR:-/tmp}/vigil-svcpack.XXXXXX")
work=$(cd "$work" && pwd)
root=$work/root
pass=0
fail=0
hold=''
hold2=''

check() {
    if [ "$2" = "$3" ]; then
        pass=$((pass + 1))
        printf '  PASS  %s\n' "$1"
    else
        fail=$((fail + 1))
        printf '  FAIL  %s: expected [%s] actual [%s]\n' "$1" "$2" "$3"
    fi
}
cleanup() {
    # The test's own clients, holding a transaction open, or waiting.
    [ -n "$hold" ] && kill "$hold" 2> /dev/null
    [ -n "$hold2" ] && kill "$hold2" 2> /dev/null
    rm -rf "$work"
}
trap cleanup EXIT

# A tick starts a sender for anything in the spool, as these tests expect
# (22.4.8); only for supervise, since precheck refuses it.
vigil() { if [ "${1-}" = supervise ]; then VIGIL_TEST_SENDER_BATCH=0 bash "$root/app/vigil" --root "$root" "$@"; else bash "$root/app/vigil" --root "$root" "$@"; fi; }
# The value job $1's last run printed for metric $2 (tags $3, if any).
printed() {
    grep -h " out metric $2 " "$root/logs/jobs/$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'
}
# Sets env NAME=value in every line of the configuration that sets NAME.
set_env() { sed -i.bak "s#^env\( *\)= $1=.*#env\1= $1=$2#" "$root/config/vigil.config" && rm -f "$root/config/vigil.config.bak"; }

printf 'bash %s on %s\n' "$BASH_VERSION" "$(uname -s)"
case $(uname -s) in Darwin) os=macos ;; *) os=linux ;; esac
mkdir -p "$root"
cp -R "$repo/app" "$repo/vendor" "$root/"
vigil init --instance svcpack --backend file --no-pack > "$work/out" 2>&1
check 'init' 0 "$?"
obs_packs='prometheus alertmanager grafana loki mimir tempo otelcol victoriametrics victorialogs etcd openbao traefik nats influxdb'
for p in postgres mysql redis mssql kafka jvm beam rabbitmq jenkins elasticsearch opensearch cockroachdb clickhouse zookeeper mongodb oracle nginx httpd caddy haproxy phpfpm $obs_packs docker podman sqlite tls http tcp dns ntp systemd sybase db2 wireguard borg memcached restic ibmmq; do
    [ -d "$repo/packs/$p/$os" ] || continue
    mkdir -p "$root/packs/$p"
    cp "$repo/packs/$p/pack.config" "$repo/packs/$p/$os"/* "$root/packs/$p/"
done
check 'the packs are off until enabled' 'off off off' "$(vigil pack list | awk '$1 == "postgres_status" || $1 == "postgres_size" || $1 == "nginx_status" { print $2 }' | tr '\n' ' ' | sed 's/ $//')"

# --- postgres ---------------------------------------------------------------
if [ -z "${VIGIL_IT_PG_HOST-}" ] || [ -z "${VIGIL_IT_PG_PASSWORD-}" ]; then
    printf '  SKIP  postgres: set VIGIL_IT_PG_HOST and VIGIL_IT_PG_PASSWORD\n'
elif ! command -v psql > /dev/null 2>&1; then
    printf '  SKIP  postgres: psql is not installed here\n'
else
    printf 'postgres at %s:%s\n' "$VIGIL_IT_PG_HOST" "${VIGIL_IT_PG_PORT:-5432}"
    printf '%s' "$VIGIL_IT_PG_PASSWORD" | vigil secret set POSTGRES_MONITOR_PASSWORD --stdin > /dev/null
    out=$(vigil pack enable postgres 2>&1)
    check 'postgres: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'postgres: its jobs are on' 'on on' "$(vigil pack list | awk '$1 == "postgres_status" || $1 == "postgres_size" { print $2 }' | tr '\n' ' ' | sed 's/ $//')"
    check 'postgres: the password is a secret reference' 1 "$(grep -c '^secret *= PGPASSWORD=secret:POSTGRES_MONITOR_PASSWORD' "$root/config/vigil.config" | awk '{ print ($1 >= 1) }')"
    # As an operator points the jobs at a server.
    set_env PGHOST "$VIGIL_IT_PG_HOST"
    set_env PGPORT "${VIGIL_IT_PG_PORT:-5432}"
    check 'postgres: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(cat "$work/precheck" | grep -c FAIL)" -eq 0 ] || sed 's/^/        /' "$work/precheck"

    # A transaction held open for the status job to see, by the same
    # read-only role.
    PGPASSWORD=$VIGIL_IT_PG_PASSWORD psql -X -q -h "$VIGIL_IT_PG_HOST" -p "${VIGIL_IT_PG_PORT:-5432}" -U vigil_monitor -d postgres \
        -c 'BEGIN; SELECT pg_sleep(30); COMMIT;' > /dev/null 2>&1 &
    hold=$!
    sleep 4
    vigil run postgres_status > "$work/out" 2>&1
    check 'postgres: status runs' 0 "$?"
    grep -h ' out metric ' "$root/logs/jobs/postgres_status"/*.log | sed 's/^[^ ]* [^ ]* out /        /'
    check 'postgres: up' 1 "$(printed postgres_status up)"
    check 'postgres: connections seen' yes "$([ "$(printed postgres_status connections)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: the limit' yes "$([ "$(printed postgres_status max_connections)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: a percentage of it' yes "$([ -n "$(printed postgres_status connections_pct)" ] && echo yes || echo no)"
    check 'postgres: the long query seen' yes "$([ "$(printed postgres_status longest_query_seconds)" -ge 2 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: the long transaction seen' yes "$([ "$(printed postgres_status longest_transaction_seconds)" -ge 2 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: commits counted' yes "$([ "$(printed postgres_status commits_count)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: cache hits' yes "$(v=$(printed postgres_status cache_hit_pct); [ "$v" -ge 0 ] 2> /dev/null && [ "$v" -le 100 ] && echo yes || echo no)"
    kill "$hold" 2> /dev/null
    hold=''

    vigil run postgres_size > "$work/out" 2>&1
    check 'postgres: size runs' 0 "$?"
    grep -h ' out metric ' "$root/logs/jobs/postgres_size"/*.log | sed 's/^[^ ]* [^ ]* out /        /'
    check 'postgres: the postgres database sized' yes "$([ "$(printed postgres_size size_bytes database=postgres)" -gt 0 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: no template database' 0 "$(grep -c 'database=template' "$root"/logs/jobs/postgres_size/*.log)"

    # The jobs from 1.2.0, on Linux and macOS.
    check 'postgres: the 1.2.0 jobs are on' 'on on on on on' "$(vigil pack list | awk '$1 ~ /^postgres_(activity|replication|wraparound|vacuum|io)$/ { print $2 }' | tr '\n' ' ' | sed 's/ $//')"
    pg() { PGPASSWORD=$VIGIL_IT_PG_PASSWORD psql -X -q -h "$VIGIL_IT_PG_HOST" -p "${VIGIL_IT_PG_PORT:-5432}" -U vigil_monitor -d postgres "$@"; }
    super() { PGPASSWORD=$VIGIL_IT_PG_SUPER_PASSWORD PGOPTIONS='-c client_min_messages=warning' psql -X -q -h "$VIGIL_IT_PG_HOST" -p "${VIGIL_IT_PG_PORT:-5432}" -U postgres -v ON_ERROR_STOP=1 "$@"; }
    shown() { grep -h ' out metric ' "$root/logs/jobs/$1"/*.log | tail -n "$2" | sed 's/^[^ ]* [^ ]* out /        /'; }

    # A session holds a lock, idle in its transaction; another waits for it.
    ( echo 'BEGIN; SELECT pg_advisory_xact_lock(4242);'; sleep 20 ) | pg > /dev/null 2>&1 &
    hold=$!
    sleep 2
    pg -c 'SELECT pg_advisory_lock(4242)' > /dev/null 2>&1 &
    waiter=$!
    sleep 4
    vigil run postgres_activity > "$work/out" 2>&1
    check 'postgres: activity runs' 0 "$?"
    shown postgres_activity 7
    check 'postgres: the session idle in its transaction' yes "$([ "$(printed postgres_activity idle_in_transaction)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: for some seconds' yes "$([ "$(printed postgres_activity longest_idle_in_transaction_seconds)" -ge 2 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: the session waiting on its lock' yes "$([ "$(printed postgres_activity waiting)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: blocked by it' yes "$([ "$(printed postgres_activity blocked)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: the wait timed' yes "$([ "$(printed postgres_activity longest_wait_seconds)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    kill "$hold" "$waiter" 2> /dev/null
    wait "$hold" "$waiter" 2> /dev/null
    hold=''

    vigil run postgres_wraparound > "$work/out" 2>&1
    check 'postgres: wraparound runs' 0 "$?"
    grep -h ' out metric ' "$root/logs/jobs/postgres_wraparound"/*.log | grep -e 'database=postgres' -e oldest | sed 's/^[^ ]* [^ ]* out /        /'
    check 'postgres: the postgres database aged' yes "$([ "$(printed postgres_wraparound xid_age_count database=postgres)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: and far from the limit' 0 "$(printed postgres_wraparound xid_pct database=postgres)"
    check 'postgres: template0 too, which vacuum must also freeze' yes "$([ -n "$(printed postgres_wraparound xid_age_count database=template0)" ] && echo yes || echo no)"

    # A sort larger than work_mem spills to disk.
    pg -c "SET work_mem = '64kB'; SELECT count(*) FROM (SELECT g FROM generate_series(1, 300000) g ORDER BY g DESC) s;" > /dev/null
    sleep 2
    vigil run postgres_io > "$work/out" 2>&1
    check 'postgres: io runs' 0 "$?"
    shown postgres_io 5
    check 'postgres: the spill counted' yes "$([ "$(printed postgres_io temp_files_count)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: and its bytes' yes "$([ "$(printed postgres_io temp_bytes)" -ge 100000 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: WAL written' yes "$([ "$(printed postgres_io wal_bytes)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: checkpoints counted' yes "$([ -n "$(printed postgres_io checkpoints_timed_count)" ] && [ -n "$(printed postgres_io checkpoints_requested_count)" ] && echo yes || echo no)"

    # With the server's superuser: dead rows autovacuum may not touch, and a
    # replication slot nothing uses. The read-only role can make neither.
    if [ -n "${VIGIL_IT_PG_SUPER_PASSWORD-}" ]; then
        super -d orders -c 'DROP TABLE IF EXISTS vigil_it_ledger; CREATE TABLE vigil_it_ledger(id int) WITH (autovacuum_enabled = false);
            INSERT INTO vigil_it_ledger SELECT generate_series(1, 20000); DELETE FROM vigil_it_ledger;' > /dev/null
        super -d postgres -c "SELECT pg_create_physical_replication_slot('vigil_it_slot', true);" > /dev/null
        sleep 2
    else
        printf '  SKIP  postgres: dead rows and an unused slot: set VIGIL_IT_PG_SUPER_PASSWORD\n'
    fi
    vigil run postgres_vacuum > "$work/out" 2>&1
    check 'postgres: vacuum runs' 0 "$?"
    shown postgres_vacuum 6
    check 'postgres: autovacuum workers' yes "$([ "$(printed postgres_vacuum autovacuum_max_workers)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'postgres: each database it may connect to' yes "$([ -n "$(printed postgres_vacuum dead_tuples_count database=postgres)" ] && [ -n "$(printed postgres_vacuum dead_tuples_count database=orders)" ] && echo yes || echo no)"
    vigil run postgres_replication > "$work/out" 2>&1
    check 'postgres: replication runs' 0 "$?"
    shown postgres_replication 4
    check 'postgres: a primary' 0 "$(printed postgres_replication is_replica)"
    if [ -n "${VIGIL_IT_PG_SUPER_PASSWORD-}" ]; then
        check 'postgres: the dead rows' yes "$([ "$(printed postgres_vacuum dead_tuples_count database=orders)" -ge 20000 ] 2> /dev/null && echo yes || echo no)"
        check 'postgres: their table due' yes "$([ "$(printed postgres_vacuum tables_due_count database=orders)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'postgres: the unused slot' yes "$([ "$(printed postgres_replication slots_inactive)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'postgres: the WAL it keeps' yes "$([ -n "$(printed postgres_replication slot_retained_bytes slot=vigil_it_slot)" ] && echo yes || echo no)"
        super -d orders -c 'DROP TABLE vigil_it_ledger;' > /dev/null
        super -d postgres -c "SELECT pg_drop_replication_slot('vigil_it_slot');" > /dev/null
    fi

    # With a streaming replica of this server: the primary sees it, and the
    # replica says it is one and receives.
    if [ -n "${VIGIL_IT_PG_REPLICA_HOST-}" ]; then
        check 'postgres: the replica seen from the primary' yes "$([ "$(printed postgres_replication replicas)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'postgres: its lag' yes "$([ -n "$(printed postgres_replication lag_bytes replica=)" ] && echo yes || echo no)"
        set_env PGHOST "$VIGIL_IT_PG_REPLICA_HOST"
        set_env PGPORT "${VIGIL_IT_PG_REPLICA_PORT:-5432}"
        vigil run postgres_replication > "$work/out" 2>&1
        check 'postgres: replication runs on the replica' 0 "$?"
        shown postgres_replication 4
        check 'postgres: a replica' 1 "$(printed postgres_replication is_replica)"
        check 'postgres: receiving' 1 "$(printed postgres_replication receiver_up)"
        set_env PGHOST "$VIGIL_IT_PG_HOST"
        set_env PGPORT "${VIGIL_IT_PG_PORT:-5432}"
    else
        printf '  SKIP  postgres: a replica: set VIGIL_IT_PG_REPLICA_HOST (compose.replication.yaml)\n'
    fi

    # A wrong password fails the run and says why; it is not "down".
    printf 'not-the-password' | vigil secret set POSTGRES_MONITOR_PASSWORD --stdin > /dev/null
    vigil run postgres_status > "$work/out" 2>&1
    check 'postgres: a wrong password fails the run' 2 "$?"
    check 'postgres: and says why' yes "$(grep -q 'refused the login' "$root"/logs/jobs/postgres_status/*.log && echo yes || echo no)"
    printf '%s' "$VIGIL_IT_PG_PASSWORD" | vigil secret set POSTGRES_MONITOR_PASSWORD --stdin > /dev/null

    # A server that does not answer is a reading.
    set_env PGPORT 1
    vigil run postgres_status > "$work/out" 2>&1
    check 'postgres: a server that is down still runs' 0 "$?"
    check 'postgres: and reads as up 0' 0 "$(printed postgres_status up)"
    # The others print nothing then, and succeed: status has said it.
    before=$(grep -c ' out metric ' "$root"/logs/jobs/postgres_activity/*.log)
    vigil run postgres_activity > "$work/out" 2>&1
    check 'postgres: the other jobs succeed when it is down' 0 "$?"
    check 'postgres: and say nothing' "$before" "$(grep -c ' out metric ' "$root"/logs/jobs/postgres_activity/*.log)"
    set_env PGPORT "${VIGIL_IT_PG_PORT:-5432}"
fi

# --- mysql ------------------------------------------------------------------
if [ -z "${VIGIL_IT_MYSQL_HOST-}" ] || [ -z "${VIGIL_IT_MYSQL_PASSWORD-}" ]; then
    printf '  SKIP  mysql: set VIGIL_IT_MYSQL_HOST and VIGIL_IT_MYSQL_PASSWORD\n'
elif ! command -v mysql > /dev/null 2>&1 && ! command -v mariadb > /dev/null 2>&1; then
    printf '  SKIP  mysql: neither mysql nor mariadb is installed here\n'
else
    printf 'mysql at %s:%s\n' "$VIGIL_IT_MYSQL_HOST" "${VIGIL_IT_MYSQL_PORT:-3306}"
    myclient=$(command -v mysql || command -v mariadb)
    # The test's own sessions; their stderr (MariaDB's client warns there)
    # is not the test's business.
    myroot() {
        MYSQL_PWD=$VIGIL_IT_MYSQL_ROOT_PASSWORD "$myclient" --protocol=TCP -h "$VIGIL_IT_MYSQL_HOST" \
            -P "${VIGIL_IT_MYSQL_PORT:-3306}" -u root -N -B orders "$@" 2> /dev/null
    }
    jobs_on() { vigil pack list | awk '$1 ~ /^mysql_/ { print $2 }' | tr '\n' ' ' | sed 's/ $//'; }
    check 'mysql: off until enabled' 'off off off off off' "$(jobs_on)"
    out=$(vigil pack enable mysql 2>&1)
    check 'mysql: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'mysql: its jobs are on' 'on on on on on' "$(jobs_on)"
    check 'mysql: the password is a secret reference' 1 "$(grep -c '^secret *= MYSQL_PWD=secret:MYSQL_MONITOR_PASSWORD' "$root/config/vigil.config" | awk '{ print ($1 >= 1) }')"
    printf '%s' "$VIGIL_IT_MYSQL_PASSWORD" | vigil secret set MYSQL_MONITOR_PASSWORD --stdin > /dev/null
    set_env MYSQL_HOST "$VIGIL_IT_MYSQL_HOST"
    set_env MYSQL_TCP_PORT "${VIGIL_IT_MYSQL_PORT:-3306}"
    check 'mysql: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    # With root: a transaction holds a row lock, idle on its connection, and
    # another statement waits for the row.
    if [ -n "${VIGIL_IT_MYSQL_ROOT_PASSWORD-}" ]; then
        printf 'DROP TABLE IF EXISTS vigil_it_ledger;
CREATE TABLE vigil_it_ledger (id INT PRIMARY KEY, v INT) ENGINE = InnoDB;
INSERT INTO vigil_it_ledger VALUES (1, 0), (2, 0);\n' | myroot
        ( echo 'BEGIN; UPDATE vigil_it_ledger SET v = v + 1 WHERE id = 1;'; sleep 20; echo 'ROLLBACK;' ) | myroot > /dev/null &
        hold=$!
        sleep 2
        echo 'UPDATE vigil_it_ledger SET v = v + 2 WHERE id = 1;' | myroot > /dev/null &
        waiter=$!
        sleep 4
    else
        printf '  SKIP  mysql: a held row lock and a deadlock: set VIGIL_IT_MYSQL_ROOT_PASSWORD\n'
    fi
    for j in status activity replication innodb size; do
        vigil run "mysql_$j" > "$work/out" 2>&1
        check "mysql: $j runs" 0 "$?"
        grep -h ' out metric ' "$root/logs/jobs/mysql_$j"/*.log | tail -n 10 | sed 's/^[^ ]* [^ ]* out /        /'
    done
    check 'mysql: up' 1 "$(printed mysql_status up)"
    check 'mysql: connections seen' yes "$([ "$(printed mysql_status connections)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'mysql: the limit' yes "$([ "$(printed mysql_status max_connections)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'mysql: statements counted' yes "$([ "$(printed mysql_status queries_count)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'mysql: a source' 0 "$(printed mysql_replication is_replica)"
    check 'mysql: the buffer pool' yes "$(v=$(printed mysql_innodb buffer_pool_used_pct); [ "$v" -ge 0 ] 2> /dev/null && [ "$v" -le 100 ] && echo yes || echo no)"
    check 'mysql: no warning taken for data' 0 "$(grep ' out metric ' "$root"/logs/jobs/mysql_*/*.log | grep -vcE ' out metric [a-z_]+ -?[0-9]+( [a-z]+=[A-Za-z0-9_.-]+)?$')"
    if [ -n "${VIGIL_IT_MYSQL_ROOT_PASSWORD-}" ]; then
        check 'mysql: the transaction idle on its connection' yes "$([ "$(printed mysql_activity idle_in_transaction)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'mysql: the statement waiting for its row' yes "$([ "$(printed mysql_activity waiting)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'mysql: the wait timed' yes "$([ "$(printed mysql_activity longest_wait_seconds)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'mysql: the waiting statement seen running' yes "$([ "$(printed mysql_status longest_query_seconds)" -ge 2 ] 2> /dev/null && echo yes || echo no)"
        check 'mysql: the table sized' yes "$([ "$(printed mysql_size size_bytes database=orders)" -gt 0 ] 2> /dev/null && echo yes || echo no)"
        kill "$hold" "$waiter" 2> /dev/null
        wait "$hold" "$waiter" 2> /dev/null
        hold=''
        # A deadlock: two transactions take the same two rows in opposite orders.
        before=$(printed mysql_innodb deadlocks_count)
        ( echo 'BEGIN; UPDATE vigil_it_ledger SET v = 1 WHERE id = 1;'; sleep 2; echo 'UPDATE vigil_it_ledger SET v = 1 WHERE id = 2;'; sleep 3; echo 'COMMIT;' ) | myroot > /dev/null &
        a=$!
        ( sleep 1; echo 'BEGIN; UPDATE vigil_it_ledger SET v = 2 WHERE id = 2;'; sleep 2; echo 'UPDATE vigil_it_ledger SET v = 2 WHERE id = 1;'; sleep 1; echo 'COMMIT;' ) | myroot > /dev/null &
        b=$!
        wait "$a" "$b" 2> /dev/null
        vigil run mysql_innodb > "$work/out" 2>&1
        check 'mysql: the deadlock counted' yes "$([ "$(printed mysql_innodb deadlocks_count)" -gt "${before:-0}" ] 2> /dev/null && echo yes || echo no)"
        echo 'DROP TABLE vigil_it_ledger;' | myroot
    fi

    # With a replica of this server: the source sees it, and the replica says
    # it is one, with both its threads running.
    if [ -n "${VIGIL_IT_MYSQL_REPLICA_HOST-}" ]; then
        check 'mysql: the replica seen from the source' yes "$([ "$(printed mysql_replication replicas)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        set_env MYSQL_HOST "$VIGIL_IT_MYSQL_REPLICA_HOST"
        set_env MYSQL_TCP_PORT "${VIGIL_IT_MYSQL_REPLICA_PORT:-3306}"
        vigil run mysql_replication > "$work/out" 2>&1
        check 'mysql: replication runs on the replica' 0 "$?"
        grep -h ' out metric ' "$root/logs/jobs/mysql_replication"/*.log | tail -n 5 | sed 's/^[^ ]* [^ ]* out /        /'
        check 'mysql: a replica' 1 "$(printed mysql_replication is_replica)"
        check 'mysql: receiving' 1 "$(printed mysql_replication io_running channel=default)"
        check 'mysql: applying' 1 "$(printed mysql_replication sql_running channel=default)"
        check 'mysql: its lag' yes "$([ -n "$(printed mysql_replication lag_seconds channel=default)" ] && echo yes || echo no)"
        set_env MYSQL_HOST "$VIGIL_IT_MYSQL_HOST"
        set_env MYSQL_TCP_PORT "${VIGIL_IT_MYSQL_PORT:-3306}"
    else
        printf '  SKIP  mysql: a replica: set VIGIL_IT_MYSQL_REPLICA_HOST (compose.mysql.yaml)\n'
    fi

    # A wrong password fails the run and says why; it is not "down".
    printf 'not-the-password' | vigil secret set MYSQL_MONITOR_PASSWORD --stdin > /dev/null
    vigil run mysql_status > "$work/out" 2>&1
    check 'mysql: a wrong password fails the run' 2 "$?"
    check 'mysql: and says why' yes "$(grep -q 'refused the login' "$root"/logs/jobs/mysql_status/*.log && echo yes || echo no)"
    printf '%s' "$VIGIL_IT_MYSQL_PASSWORD" | vigil secret set MYSQL_MONITOR_PASSWORD --stdin > /dev/null

    # A server that does not answer is a reading; the other jobs say nothing.
    set_env MYSQL_TCP_PORT 1
    vigil run mysql_status > "$work/out" 2>&1
    check 'mysql: a server that is down still runs' 0 "$?"
    check 'mysql: and reads as up 0' 0 "$(printed mysql_status up)"
    before=$(grep -c ' out metric ' "$root"/logs/jobs/mysql_activity/*.log)
    vigil run mysql_activity > "$work/out" 2>&1
    check 'mysql: the other jobs succeed when it is down' 0 "$?"
    check 'mysql: and say nothing' "$before" "$(grep -c ' out metric ' "$root"/logs/jobs/mysql_activity/*.log)"
    set_env MYSQL_TCP_PORT "${VIGIL_IT_MYSQL_PORT:-3306}"
fi

# --- redis ------------------------------------------------------------------
if [ -z "${VIGIL_IT_REDIS_HOST-}" ] || [ -z "${VIGIL_IT_REDIS_PASSWORD-}" ]; then
    printf '  SKIP  redis: set VIGIL_IT_REDIS_HOST and VIGIL_IT_REDIS_PASSWORD\n'
elif ! command -v redis-cli > /dev/null 2>&1 && ! command -v valkey-cli > /dev/null 2>&1; then
    printf '  SKIP  redis: neither redis-cli nor valkey-cli is installed here\n'
else
    # The jobs have their password from Vigil, or none: never from this
    # test's own environment.
    unset REDISCLI_AUTH VALKEYCLI_AUTH
    rport=${VIGIL_IT_REDIS_PORT:-6379}
    printf 'redis at %s:%s\n' "$VIGIL_IT_REDIS_HOST" "$rport"
    rclient=$(command -v redis-cli || command -v valkey-cli)
    # The test's own commands, as admin, which may do anything.
    radmin() {
        REDISCLI_AUTH=$VIGIL_IT_REDIS_ADMIN_PASSWORD "$rclient" -h "$VIGIL_IT_REDIS_HOST" -p "$rport" --user admin "$@" 2> /dev/null
    }
    rjobs_on() { vigil pack list | awk '$1 ~ /^redis_/ { print $2 }' | tr '\n' ' ' | sed 's/ $//'; }
    # Whether the last value job $1 printed for $2 (tags $3) is a number
    # from $4 to $5.
    between() { local v; v=$(printed "$1" "$2" "${3-}"); awk -v v="$v" -v a="$4" -v b="$5" 'BEGIN { print (v ~ /^-?[0-9]+(\.[0-9]+)?$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
    # The redis jobs' TLS lines: REDIS_TLS=$1 and REDIS_CACERT=$2, each left
    # out when empty, as an operator adds them under REDIS_PORT.
    tls_env() {
        awk -v tls="$1" -v ca="$2" '
            /^env *= REDIS_(TLS|CACERT)=/ { next }
            { print }
            /^env *= REDIS_PORT=/ {
                if (tls != "") print "env         = REDIS_TLS=" tls
                if (ca != "") print "env         = REDIS_CACERT=" ca
            }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    }
    # Its last run's log, for what it said.
    said() {
        local f rid
        f=$(ls "$root/logs/jobs/$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    runs() { vigil run "$1" > "$work/out" 2>&1; echo $?; }
    check 'redis: off until enabled' 'off off off off off' "$(rjobs_on)"
    out=$(vigil pack enable redis 2>&1)
    check 'redis: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'redis: its jobs are on' 'on on on on on' "$(rjobs_on)"
    check 'redis: the password is a secret reference' 1 "$(grep -c '^secret *= REDISCLI_AUTH=secret:REDIS_MONITOR_PASSWORD' "$root/config/vigil.config" | awk '{ print ($1 >= 1) }')"
    printf '%s' "$VIGIL_IT_REDIS_PASSWORD" | vigil secret set REDIS_MONITOR_PASSWORD --stdin > /dev/null
    set_env REDIS_HOST "$VIGIL_IT_REDIS_HOST"
    set_env REDIS_PORT "$rport"
    check 'redis: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    # With admin: a lookup that hits and one that misses; more data than
    # maxmemory allows, when there is a limit, so the server evicts; then
    # keys in two databases, some expiring; a client blocked on a list no one
    # writes; and a snapshot. The lookups come first, and the keys two
    # seconds after the fill: the server's LRU clock ticks once a second, and
    # a key written in the same second as the fill may be evicted with it.
    if [ -n "${VIGIL_IT_REDIS_ADMIN_PASSWORD-}" ]; then
        radmin SET vigil_it:key:1 1 > /dev/null
        radmin GET vigil_it:key:1 > /dev/null
        radmin GET vigil_it:no-such-key > /dev/null
        maxmem=$(radmin CONFIG GET maxmemory | tail -n 1 | tr -d '\r')
        if [ "${maxmem:-0}" -gt 0 ] 2> /dev/null; then
            n=$((maxmem / 4096 / 2000 + 1))
            for i in $(seq 1 $((n * 2))); do
                radmin EVAL "for i = 1, 2000 do redis.call('SET', 'vigil_it:fill:' .. ARGV[1] .. ':' .. i, string.rep('x', 4096)) end" 0 "$i" > /dev/null
            done
            sleep 2
        fi
        for i in 1 2 3 4 5; do radmin SET "vigil_it:key:$i" "$i" > /dev/null; done
        radmin -n 3 SET vigil_it:expiring 1 EX 600 > /dev/null
        radmin BLPOP vigil_it:never 25 > /dev/null &
        hold=$!
        radmin BGSAVE > /dev/null
        for _ in $(seq 1 30); do
            radmin INFO persistence | tr -d '\r' | grep -q '^rdb_bgsave_in_progress:0' && break
            sleep 1
        done
        sleep 2
    else
        printf '  SKIP  redis: keys, lookups, a blocked client, evictions and a snapshot: set VIGIL_IT_REDIS_ADMIN_PASSWORD\n'
    fi
    for j in status memory replication persistence keyspace; do
        check "redis: $j runs" 0 "$(runs "redis_$j")"
        grep -h ' out metric ' "$root/logs/jobs/redis_$j"/*.log | tail -n 20 | sed 's/^[^ ]* [^ ]* out /        /'
    done
    check 'redis: up' 1 "$(printed redis_status up)"
    check 'redis: what it is' yes "$(grep -h ' out metric info 1 server=' "$root"/logs/jobs/redis_status/*.log | grep -qE 'server=(redis|valkey) version=[0-9][0-9.]* mode=standalone$' && echo yes || echo no)"
    check 'redis: not loading' 0 "$(printed redis_status loading)"
    check 'redis: clients seen' yes "$(between redis_status clients '' 1 100000)"
    check 'redis: the limit' yes "$(between redis_status max_clients '' 1 10000000)"
    check 'redis: clients against it' yes "$(between redis_status clients_pct '' 0 100)"
    check 'redis: commands counted' yes "$(between redis_status commands_count '' 1 1e18)"
    check 'redis: memory used' yes "$(between redis_memory used_bytes '' 1 1e15)"
    check 'redis: memory from the system' yes "$(between redis_memory rss_bytes '' 1 1e15)"
    check 'redis: the limit and its policy' yes "$(grep -h ' out metric max_bytes [0-9]* policy=[a-z-]*$' "$root"/logs/jobs/redis_memory/*.log > /dev/null && echo yes || echo no)"
    check 'redis: fragmentation' yes "$(between redis_memory fragmentation_ratio '' 0 100000)"
    check 'redis: a primary' 0 "$(printed redis_replication is_replica)"
    check 'redis: the last snapshot worked' 1 "$(printed redis_persistence last_save_ok)"
    check 'redis: its age' yes "$(between redis_persistence last_save_age_seconds '' 0 1e9)"
    check 'redis: the append-only file is fine' 1 "$(printed redis_persistence aof_last_write_ok)"
    check 'redis: keys in db0' yes "$(between redis_keyspace keys db=db0 0 1e12)"
    check 'redis: no warning taken for data' 0 "$(grep ' out metric ' "$root"/logs/jobs/redis_*/*.log | grep -vcE ' out metric [a-z_]+ -?[0-9]+(\.[0-9]+)?( [a-z]+=[A-Za-z0-9_.-]+)*$')"
    if [ -n "${VIGIL_IT_REDIS_ADMIN_PASSWORD-}" ]; then
        check 'redis: a lookup that hit' yes "$(between redis_status hits_count '' 1 1e18)"
        check 'redis: one that missed' yes "$(between redis_status misses_count '' 1 1e18)"
        check 'redis: the hit rate' yes "$(between redis_status hit_pct '' 0 100)"
        check 'redis: the blocked client' yes "$(between redis_status blocked_clients '' 1 100000)"
        check 'redis: keys in db3' yes "$(between redis_keyspace keys db=db3 1 1e12)"
        check 'redis: expiring in db3' yes "$(between redis_keyspace expires db=db3 1 1e12)"
        check 'redis: the snapshot just written' yes "$(between redis_persistence last_save_age_seconds '' 0 60)"
        check 'redis: its fork timed' yes "$(between redis_persistence last_fork_usec '' 1 1e9)"
        if [ "${maxmem:-0}" -gt 0 ] 2> /dev/null; then
            check 'redis: keys evicted at maxmemory' yes "$(between redis_status evicted_keys_count '' 1 1e18)"
            check 'redis: memory against the limit' yes "$(between redis_memory used_pct '' 50 150)"
            check 'redis: the policy that evicts' yes "$(grep -h ' out metric max_bytes ' "$root"/logs/jobs/redis_memory/*.log | tail -n 1 | grep -q 'policy=allkeys-lru$' && echo yes || echo no)"
        fi
        kill "$hold" 2> /dev/null
        wait "$hold" 2> /dev/null
        hold=''
    fi

    # With a replica of this server: the primary sees it in step, and the
    # replica says it is one, linked and up to date.
    if [ -n "${VIGIL_IT_REDIS_REPLICA_HOST-}" ]; then
        check 'redis: the replica seen from the primary' yes "$(between redis_replication replicas '' 1 1000)"
        check 'redis: in step' 1 "$(printed redis_replication online replica=)"
        check 'redis: its lag in bytes' yes "$(between redis_replication lag_bytes replica= 0 1e15)"
        check 'redis: its lag in seconds' yes "$(between redis_replication lag_seconds replica= 0 1e9)"
        set_env REDIS_HOST "$VIGIL_IT_REDIS_REPLICA_HOST"
        set_env REDIS_PORT "${VIGIL_IT_REDIS_REPLICA_PORT:-6379}"
        check 'redis: replication runs on the replica' 0 "$(runs redis_replication)"
        grep -h ' out metric ' "$root/logs/jobs/redis_replication"/*.log | tail -n 5 | sed 's/^[^ ]* [^ ]* out /        /'
        check 'redis: a replica' 1 "$(printed redis_replication is_replica)"
        check 'redis: its link up' 1 "$(printed redis_replication link_up)"
        check 'redis: heard from the primary' yes "$(between redis_replication last_io_seconds '' 0 60)"
        check 'redis: no copy under way' 0 "$(printed redis_replication sync_in_progress)"
        if [ -n "${VIGIL_IT_REDIS_ADMIN_PASSWORD-}" ]; then
            check 'redis: keyspace runs on the replica' 0 "$(runs redis_keyspace)"
            check 'redis: the keys copied over' yes "$(between redis_keyspace keys db=db3 1 1e12)"
        fi
        set_env REDIS_HOST "$VIGIL_IT_REDIS_HOST"
        set_env REDIS_PORT "$rport"
    else
        printf '  SKIP  redis: a replica: set VIGIL_IT_REDIS_REPLICA_HOST (compose.redis.yaml)\n'
    fi

    # TLS: the server's certificate checked against the CA given; one that
    # cannot be trusted, and plain TCP to a TLS port, fail the run. This
    # server's default user is open: with no password the jobs read it as
    # that user, and a wrong password must still fail, though the default
    # user would answer.
    if [ -n "${VIGIL_IT_REDIS_TLS_HOST-}" ] && [ -n "${VIGIL_IT_REDIS_CACERT-}" ]; then
        set_env REDIS_HOST "$VIGIL_IT_REDIS_TLS_HOST"
        set_env REDIS_PORT "${VIGIL_IT_REDIS_TLS_PORT:-6379}"
        tls_env 1 "$VIGIL_IT_REDIS_CACERT"
        check 'redis: TLS, against its CA' 0 "$(runs redis_status)"
        check 'redis: TLS: up' 1 "$(printed redis_status up)"
        check 'redis: TLS: the other jobs too' '0 0 0 0' "$(for j in memory replication persistence keyspace; do runs "redis_$j"; done | tr '\n' ' ' | sed 's/ $//')"
        tls_env 1 ''
        check 'redis: TLS: a certificate it cannot trust fails the run' 2 "$(runs redis_status)"
        check 'redis: and says why' yes "$(said redis_status 'INFO failed')"
        tls_env 0 ''
        check 'redis: plain TCP to a TLS port fails the run' 2 "$(runs redis_status)"
        tls_env 1 "$VIGIL_IT_REDIS_CACERT"
        printf 'not-the-password' | vigil secret set REDIS_MONITOR_PASSWORD --stdin > /dev/null
        check 'redis: a wrong password fails, though the default user is open' 2 "$(runs redis_status)"
        check 'redis: and says why' yes "$(said redis_status 'refused the login')"
        printf '%s' "$VIGIL_IT_REDIS_PASSWORD" | vigil secret set REDIS_MONITOR_PASSWORD --stdin > /dev/null
        # No password at all, as on a server with none: the secret lines go.
        cp "$root/config/vigil.config" "$work/cfg.keep"
        grep -v '^secret *= REDISCLI_AUTH=' "$work/cfg.keep" > "$root/config/vigil.config"
        check 'redis: with no password, as the default user' 0 "$(runs redis_status)"
        check 'redis: up' 1 "$(printed redis_status up)"
        cat "$work/cfg.keep" > "$root/config/vigil.config"
        tls_env '' ''
        set_env REDIS_HOST "$VIGIL_IT_REDIS_HOST"
        set_env REDIS_PORT "$rport"
    else
        printf '  SKIP  redis: TLS: set VIGIL_IT_REDIS_TLS_HOST and VIGIL_IT_REDIS_CACERT (compose.redis.yaml)\n'
    fi

    # A wrong password fails the run and says why; it is not "down".
    printf 'not-the-password' | vigil secret set REDIS_MONITOR_PASSWORD --stdin > /dev/null
    check 'redis: a wrong password fails the run' 2 "$(runs redis_status)"
    check 'redis: and says why' yes "$(said redis_status 'refused the login')"
    printf '%s' "$VIGIL_IT_REDIS_PASSWORD" | vigil secret set REDIS_MONITOR_PASSWORD --stdin > /dev/null
    # A user that may not run INFO.
    set_env REDIS_USER vigil_noinfo
    check 'redis: a user that may not run INFO fails the run' 2 "$(runs redis_memory)"
    check 'redis: and says why' yes "$(said redis_memory 'NOPERM')"
    set_env REDIS_USER vigil_monitor

    # A server that does not answer is a reading; the other jobs say nothing.
    set_env REDIS_PORT 1
    check 'redis: a server that is down still runs' 0 "$(runs redis_status)"
    check 'redis: and reads as up 0' 0 "$(printed redis_status up)"
    before=$(grep -c ' out metric ' "$root"/logs/jobs/redis_memory/*.log)
    check 'redis: the other jobs succeed when it is down' 0 "$(runs redis_memory)"
    check 'redis: and say nothing' "$before" "$(grep -c ' out metric ' "$root"/logs/jobs/redis_memory/*.log)"
    set_env REDIS_PORT "$rport"
    # And it is up again, for the backend.
    runs redis_status > /dev/null
fi

# --- mssql ------------------------------------------------------------------
if [ -z "${VIGIL_IT_MSSQL_HOST-}" ] || [ -z "${VIGIL_IT_MSSQL_PASSWORD-}" ]; then
    printf '  SKIP  mssql: set VIGIL_IT_MSSQL_HOST and VIGIL_IT_MSSQL_PASSWORD\n'
elif ! command -v sqlcmd > /dev/null 2>&1 && [ ! -x /opt/mssql-tools18/bin/sqlcmd ]; then
    printf '  SKIP  mssql: sqlcmd is not installed here\n'
else
    # The jobs have their password, server and CA from Vigil: never from
    # this test's own environment.
    unset SQLCMDPASSWORD MSSQL_HOST MSSQL_PORT MSSQL_USER MSSQL_CACERT MSSQL_CERT_NAME SSL_CERT_FILE
    mport=${VIGIL_IT_MSSQL_PORT:-1433}
    printf 'mssql at %s:%s\n' "$VIGIL_IT_MSSQL_HOST" "$mport"
    mclient=$(command -v sqlcmd || echo /opt/mssql-tools18/bin/sqlcmd)
    # The test's own SQL, as sa, on stdin; the password in the environment.
    msa() {
        SQLCMDPASSWORD=$VIGIL_IT_MSSQL_SA_PASSWORD SSL_CERT_FILE=${VIGIL_IT_MSSQL_CACERT-} \
            "$mclient" -S "tcp:$VIGIL_IT_MSSQL_HOST,${2:-$mport}" -U sa -d master -Nm -l 10 -h -1 -W -b -i /dev/stdin <<< "SET NOCOUNT ON; $1" 2>&1
    }
    mjobs_on() { vigil pack list | awk '$1 ~ /^mssql_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    between() { local v; v=$(printed "$1" "$2" "${3-}"); awk -v v="$v" -v a="$4" -v b="$5" 'BEGIN { print (v ~ /^-?[0-9]+(\.[0-9]+)?$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
    # The mssql jobs' MSSQL_CACERT line, $1, or none when empty, as an
    # operator adds it under MSSQL_PORT.
    ca_env() {
        awk -v ca="$1" '
            /^env *= MSSQL_CACERT=/ { next }
            { print }
            /^env *= MSSQL_PORT=/ { if (ca != "") print "env         = MSSQL_CACERT=" ca }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    }
    said() {
        local f rid
        f=$(ls "$root/logs/jobs/$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    runs() { vigil run "$1" > "$work/out" 2>&1; echo $?; }
    # activity first, while the waiter waits.
    mjobs='activity status performance cpu replication waits io memory tempdb connections databases health config backups agent'
    check 'mssql: off until enabled' 'off=15' "$(mjobs_on)"
    out=$(vigil pack enable mssql 2>&1)
    check 'mssql: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'mssql: its jobs are on' 'on=15' "$(mjobs_on)"
    check 'mssql: the password is a secret reference' 15 "$(grep -c '^secret *= SQLCMDPASSWORD=secret:MSSQL_MONITOR_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_MSSQL_PASSWORD" | vigil secret set MSSQL_MONITOR_PASSWORD --stdin > /dev/null
    set_env MSSQL_HOST "$VIGIL_IT_MSSQL_HOST"
    set_env MSSQL_PORT "$mport"
    [ -n "${VIGIL_IT_MSSQL_CACERT-}" ] && ca_env "$VIGIL_IT_MSSQL_CACERT"
    check 'mssql: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    # As sa: a table, a full backup and a log backup, an integrity check, a
    # session asleep with its transaction open holding a row lock and
    # another blocked behind it, and an Agent job that fails.
    if [ -n "${VIGIL_IT_MSSQL_SA_PASSWORD-}" ]; then
        db=${VIGIL_IT_MSSQL_DATABASE:-vigil_it}
        msa "IF DB_ID('$db') IS NULL BEGIN CREATE DATABASE [$db]; ALTER DATABASE [$db] SET RECOVERY FULL; END" > /dev/null
        msa "USE [$db]; IF OBJECT_ID('dbo.t') IS NULL CREATE TABLE dbo.t (id int PRIMARY KEY, v int); IF NOT EXISTS (SELECT 1 FROM dbo.t) INSERT dbo.t VALUES (1, 0), (2, 0);" > /dev/null
        msa "BACKUP DATABASE [$db] TO DISK = N'/var/opt/mssql/data/$db.bak' WITH INIT; BACKUP LOG [$db] TO DISK = N'/var/opt/mssql/data/$db.trn' WITH INIT;" > /dev/null
        msa "DBCC CHECKDB([$db]) WITH NO_INFOMSGS;" > /dev/null
        msa "USE msdb; IF EXISTS (SELECT 1 FROM dbo.sysjobs WHERE name = N'vigil_it_failing') EXEC dbo.sp_delete_job @job_name = N'vigil_it_failing';
            EXEC dbo.sp_add_job @job_name = N'vigil_it_failing';
            EXEC dbo.sp_add_jobstep @job_name = N'vigil_it_failing', @step_name = N'fail', @subsystem = N'TSQL', @command = N'RAISERROR(''vigil test'', 16, 1);';
            EXEC dbo.sp_add_jobserver @job_name = N'vigil_it_failing';
            EXEC dbo.sp_start_job @job_name = N'vigil_it_failing';" > /dev/null
        # The holder: asleep, its transaction open, until the test ends it.
        { printf 'SET NOCOUNT ON; USE [%s]; BEGIN TRAN; UPDATE dbo.t SET v = v + 1 WHERE id = 1;\nGO\n' "$db"; sleep 160; } |
            SQLCMDPASSWORD=$VIGIL_IT_MSSQL_SA_PASSWORD SSL_CERT_FILE=${VIGIL_IT_MSSQL_CACERT-} "$mclient" -S "tcp:$VIGIL_IT_MSSQL_HOST,$mport" -U sa -Nm -l 10 > /dev/null 2>&1 &
        hold=$!
        sleep 3
        # The waiter, blocked behind it, gives up after 150 seconds.
        msa "SET LOCK_TIMEOUT 150000; USE [$db]; UPDATE dbo.t SET v = v + 1 WHERE id = 1;" > /dev/null &
        hold2=$!
        sleep 8
    else
        printf '  SKIP  mssql: a database, backups, CHECKDB, blocking and an Agent job: set VIGIL_IT_MSSQL_SA_PASSWORD\n'
    fi
    for j in $mjobs; do
        check "mssql: $j runs" 0 "$(runs "mssql_$j")"
        grep -h ' out metric ' "$root/logs/jobs/mssql_$j"/*.log | tail -n 12 | sed 's/^[^ ]* [^ ]* out /        /'
    done
    check 'mssql: up' 1 "$(printed mssql_status up)"
    check 'mssql: what it is' yes "$(grep -h ' out metric info 1 release=' "$root"/logs/jobs/mssql_status/*.log | grep -qE 'release=20(19|22|25) version=1[5-7]\.[0-9.]+ update=[A-Za-z0-9]+ edition=[a-z]+ os=(linux|windows)$' && echo yes || echo no)"
    check 'mssql: its uptime' yes "$(between mssql_status uptime_seconds '' 1 1e10)"
    check 'mssql: connections' yes "$(between mssql_status connections '' 1 100000)"
    check 'mssql: requests counted' yes "$(between mssql_performance batch_requests_count '' 1 1e18)"
    check 'mssql: page life' yes "$(between mssql_performance page_life_expectancy_seconds '' 0 1e10)"
    check 'mssql: the buffer cache hit ratio' yes "$(between mssql_performance buffer_cache_hit_pct '' 0 100)"
    check 'mssql: workers against the most' yes "$(between mssql_cpu workers_pct '' 0.01 100)"
    # SQL Server records its CPU once a minute: none yet on a server just
    # started.
    for _ in $(seq 1 12); do [ -n "$(printed mssql_cpu sql_pct)" ] && break; sleep 10; runs mssql_cpu > /dev/null; done
    check 'mssql: SQL Server CPU' yes "$(between mssql_cpu sql_pct '' 0 100)"
    check 'mssql: waits by kind' yes "$(between mssql_waits wait_ms_count kind=disk_read 0 1e18)"
    check 'mssql: reads, file by file' yes "$(between mssql_io reads_count 'database=master file=master kind=data' 1 1e18)"
    check 'mssql: memory it aims for' yes "$(between mssql_memory target_bytes '' 1 1e15)"
    check 'mssql: the plan cache' yes "$(between mssql_memory plan_cache_bytes '' 1 1e15)"
    check 'mssql: tempdb free' yes "$(between mssql_tempdb free_pct '' 0 100)"
    check 'mssql: our connections encrypted' yes "$(between mssql_connections connections encrypted=yes 1 100000)"
    check 'mssql: master online' 1 "$(printed mssql_databases online database=master)"
    check 'mssql: log use' yes "$(between mssql_databases log_used_pct database=master 0 100)"
    check 'mssql: virtual log files' yes "$(between mssql_health vlfs database=master 1 1e6)"
    check 'mssql: disk space' yes "$(between mssql_health volume_free_pct volume= 0 100)"
    check 'mssql: no damaged pages' 0 "$(printed mssql_health suspect_pages)"
    check 'mssql: xp_cmdshell off' 0 "$(printed mssql_config xp_cmdshell)"
    check 'mssql: Agent jobs not readable without their grants' 0 "$(printed mssql_agent readable)"
    check 'mssql: no warning taken for data' 0 "$(grep ' out metric ' "$root"/logs/jobs/mssql_*/*.log | grep -vcE ' out metric [a-z_]+ -?[0-9]+(\.[0-9]+)?( [a-z0-9_]+=[A-Za-z0-9_.-]+)*$')"
    if [ -n "${VIGIL_IT_MSSQL_SA_PASSWORD-}" ]; then
        check 'mssql: a request blocked' yes "$(between mssql_activity requests_blocked '' 1 1000)"
        check 'mssql: and its head blocker' yes "$(between mssql_activity head_blockers '' 1 1000)"
        check 'mssql: asleep with a transaction open' yes "$(between mssql_activity idle_in_transaction '' 1 1000)"
        check 'mssql: for some seconds' yes "$(between mssql_activity idle_in_transaction_seconds '' 3 120)"
        check 'mssql: the open transaction' yes "$(between mssql_activity oldest_transaction_seconds '' 3 120)"
        check 'mssql: the wait is a lock' yes "$(grep -h ' out metric longest_wait_seconds ' "$root"/logs/jobs/mssql_activity/*.log | tail -n 1 | grep -q 'type=LCK_M_' && echo yes || echo no)"
        check 'mssql: the database online' 1 "$(printed mssql_databases online "database=$db")"
        check 'mssql: in full recovery' yes "$(grep -h " out metric recovery 1 database=$db model=full" "$root"/logs/jobs/mssql_databases/*.log > /dev/null && echo yes || echo no)"
        check 'mssql: checked today' 0 "$(printed mssql_health checkdb_age_days "database=$db")"
        check 'mssql: its full backup just taken' yes "$(between mssql_backups full_age_seconds "database=$db" 0 3600)"
        check 'mssql: and its log backup' yes "$(between mssql_backups log_age_seconds "database=$db" 0 3600)"
        check 'mssql: no differential' -1 "$(printed mssql_backups diff_age_seconds "database=$db")"
        msa "USE msdb; IF USER_ID('vigil_monitor') IS NULL CREATE USER vigil_monitor FOR LOGIN vigil_monitor; GRANT SELECT ON dbo.sysjobs TO vigil_monitor; GRANT SELECT ON dbo.sysjobhistory TO vigil_monitor; GRANT SELECT ON dbo.sysjobactivity TO vigil_monitor; GRANT SELECT ON dbo.syssessions TO vigil_monitor;" > /dev/null
        check 'mssql: agent runs with its grants' 0 "$(runs mssql_agent)"
        grep -h ' out metric ' "$root/logs/jobs/mssql_agent"/*.log | tail -n 6 | sed 's/^[^ ]* [^ ]* out /        /'
        check 'mssql: Agent jobs readable' 1 "$(printed mssql_agent readable)"
        check 'mssql: Agent running' 1 "$(printed mssql_status agent_running)"
        check 'mssql: the failed job seen' yes "$(between mssql_agent job_failed_24h job=vigil_it_failing 1 100)"
        check 'mssql: failures counted' yes "$(between mssql_agent failed_24h '' 1 1000)"
        msa "USE msdb; DROP USER vigil_monitor; EXEC dbo.sp_delete_job @job_name = N'vigil_it_failing';" > /dev/null
        kill "$hold" "$hold2" 2> /dev/null
        wait "$hold" "$hold2" 2> /dev/null
        hold='' hold2=''
    fi

    if [ -n "${VIGIL_IT_MSSQL_REPLICA_HOST-}" ]; then
        check 'mssql: the primary seen' 1 "$(printed mssql_replication primary 'replica=mssql-primary')"
        check 'mssql: the secondary connected' 1 "$(printed mssql_replication connected 'replica=mssql-secondary')"
        check 'mssql: healthy' 2 "$(printed mssql_replication health 'replica=mssql-secondary')"
        check 'mssql: its database synchronized' 2 "$(printed mssql_replication sync_state 'replica=mssql-secondary database=')"
        check 'mssql: its send queue' yes "$(between mssql_replication send_queue_bytes 'replica=mssql-secondary database=' 0 1e15)"
        set_env MSSQL_HOST "$VIGIL_IT_MSSQL_REPLICA_HOST"
        set_env MSSQL_PORT "${VIGIL_IT_MSSQL_REPLICA_PORT:-1433}"
        check 'mssql: replication runs on the secondary' 0 "$(runs mssql_replication)"
        grep -h ' out metric ' "$root/logs/jobs/mssql_replication"/*.log | tail -n 6 | sed 's/^[^ ]* [^ ]* out /        /'
        check 'mssql: a secondary' 0 "$(printed mssql_replication primary 'replica=mssql-secondary')"
        check 'mssql: its database, from its side' 2 "$(printed mssql_replication sync_state 'replica=mssql-secondary database=')"
        set_env MSSQL_HOST "$VIGIL_IT_MSSQL_HOST"
        set_env MSSQL_PORT "$mport"
    else
        printf '  SKIP  mssql: an availability group: set VIGIL_IT_MSSQL_REPLICA_HOST (compose.mssql.yaml)\n'
    fi

    if [ -n "${VIGIL_IT_MSSQL_CACERT-}" ]; then
        ca_env ''
        check 'mssql: a certificate it cannot trust fails the run' 2 "$(runs mssql_status)"
        check 'mssql: and says why' yes "$(said mssql_status 'certificate')"
        ca_env "$VIGIL_IT_MSSQL_CACERT"
    fi
    printf 'not-the-Password1' | vigil secret set MSSQL_MONITOR_PASSWORD --stdin > /dev/null
    check 'mssql: a wrong password fails the run' 2 "$(runs mssql_status)"
    check 'mssql: and says why' yes "$(said mssql_status 'Login failed')"
    printf '%s' "$VIGIL_IT_MSSQL_PASSWORD" | vigil secret set MSSQL_MONITOR_PASSWORD --stdin > /dev/null
    # Not config/: the secret store is there, and holds it by design.
    leaks=$(grep -rlF -- "$VIGIL_IT_MSSQL_PASSWORD" "$root/logs" "$root/metrics" "$root/state" "$root/spool" 2> /dev/null)
    check 'mssql: the password is written nowhere' '' "$(printf '%s' "$leaks" | sed "s#^$root/##" | tr '
' ' ' | sed 's/ $//')"

    set_env MSSQL_PORT 1
    check 'mssql: a server that is down still runs' 0 "$(runs mssql_status)"
    check 'mssql: and reads as up 0' 0 "$(printed mssql_status up)"
    before=$(grep -c ' out metric ' "$root"/logs/jobs/mssql_databases/*.log)
    check 'mssql: the other jobs succeed when it is down' 0 "$(runs mssql_databases)"
    check 'mssql: and say nothing' "$before" "$(grep -c ' out metric ' "$root"/logs/jobs/mssql_databases/*.log)"
    set_env MSSQL_PORT "$mport"
    runs mssql_status > /dev/null
fi

# --- kafka ------------------------------------------------------------------
if [ -z "${VIGIL_IT_KAFKA_BOOTSTRAP-}" ] || [ -z "${VIGIL_IT_KAFKA_PASSWORD-}" ] || [ -z "${VIGIL_IT_KAFKA_HOME-}" ]; then
    printf '  SKIP  kafka: set VIGIL_IT_KAFKA_BOOTSTRAP, VIGIL_IT_KAFKA_PASSWORD and VIGIL_IT_KAFKA_HOME\n'
elif [ -z "${JAVA_HOME-}" ] && ! command -v java > /dev/null 2>&1; then
    printf '  SKIP  kafka: java is not installed here\n'
elif [ -z "${VIGIL_IT_KAFKA_PACK-}" ]; then
    printf '  SKIP  kafka: set VIGIL_IT_KAFKA_PACK to the pack with its jars built (scripts/run-kafka.sh builds it)\n'
else
    # The jobs have their cluster, passwords and CA from Vigil: never from
    # this test's own environment.
    unset KAFKA_BOOTSTRAP KAFKA_SECURITY KAFKA_SASL_MECHANISM KAFKA_USER KAFKA_PASSWORD KAFKA_CACERT KAFKA_CERT KAFKA_KEY KAFKA_CLIENT_CONFIG \
        KAFKA_JMX KAFKA_JMX_USER KAFKA_JMX_PASSWORD KAFKA_HOME KAFKA_LIBS
    printf 'kafka at %s\n' "$VIGIL_IT_KAFKA_BOOTSTRAP"
    # The pack as a release builds it: with its jars.
    rm -rf "$root/packs/kafka" && mkdir -p "$root/packs/kafka" && cp "$VIGIL_IT_KAFKA_PACK"/* "$root/packs/kafka/"
    kjobs='status quorum brokers replication reassignment consumers groups topics logdirs transactions config security features throughput requests controller connections tls'
    kjobs_on() { vigil pack list | awk '$1 ~ /^kafka_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    kbetween() { local v; v=$(printed "$1" "$2" "${3-}"); awk -v v="$v" -v a="$4" -v b="$5" 'BEGIN { print (v ~ /^-?[0-9]+(\.[0-9]+)?$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
    ksaid() {
        local f rid
        f=$(ls "$root/logs/jobs/$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    kruns() { vigil run "$1" > "$work/out" 2>&1; echo $?; }
    check 'kafka: off until enabled' 'off=18' "$(kjobs_on)"
    check 'kafka: its JVM is the jvm pack'"'"'s: no kafka_jvm' 0 "$(vigil pack list | grep -c '^ *kafka_jvm ')"
    out=$(vigil pack enable kafka 2>&1)
    check 'kafka: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'kafka: and it says so' yes "$(printf '%s\n' "$out" | grep -q "needs for the brokers' JVMs .*the jvm pack" && echo yes || echo no)"
    check 'kafka: its jobs are on' 'on=18' "$(kjobs_on)"
    check 'kafka: the password is a secret reference, in the jobs that log in' 14 "$(grep -c '^secret *= KAFKA_PASSWORD=secret:KAFKA_MONITOR_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_KAFKA_PASSWORD" | vigil secret set KAFKA_MONITOR_PASSWORD --stdin > /dev/null
    set_env KAFKA_BOOTSTRAP "$VIGIL_IT_KAFKA_BOOTSTRAP"
    set_env KAFKA_HOME "$VIGIL_IT_KAFKA_HOME"
    set_env KAFKA_CACERT "${VIGIL_IT_KAFKA_CACERT-}"
    if [ -n "${VIGIL_IT_KAFKA_JMX-}" ]; then
        set_env KAFKA_JMX "$VIGIL_IT_KAFKA_JMX"
        set_env KAFKA_JMX_USER monitor
        # JMX with a password: a secret line on the jobs that read JMX, as
        # packs/README.md says.
        awk '{ print } /^env *= KAFKA_JMX_USER=/ { print "secret      = KAFKA_JMX_PASSWORD=secret:KAFKA_JMX_PASSWORD" }' "$root/config/vigil.config" > "$work/cfg" &&
            cat "$work/cfg" > "$root/config/vigil.config"
        check 'kafka: the JMX password is a secret reference, in the jobs that read JMX' 5 "$(grep -c '^secret *= KAFKA_JMX_PASSWORD=secret:KAFKA_JMX_PASSWORD' "$root/config/vigil.config")"
        printf '%s' "$VIGIL_IT_KAFKA_JMX_PASSWORD" | vigil secret set KAFKA_JMX_PASSWORD --stdin > /dev/null
    fi
    check 'kafka: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    # Through the admin listener: a topic with messages, part of them read by a
    # group that then stops (lag), and a topic with a single replica.
    if [ -n "${VIGIL_IT_KAFKA_ADMIN_BOOTSTRAP-}" ]; then
        # Names of this run's own, so a run after another on the same cluster
        # finds its own counts.
        kid=$$
        kadmin() { local t=$1; shift; "$VIGIL_IT_KAFKA_HOME/bin/$t.sh" --bootstrap-server "$VIGIL_IT_KAFKA_ADMIN_BOOTSTRAP" "$@"; }
        kadmin kafka-topics --create --if-not-exists --topic vigil_it_orders_$kid --partitions 6 > /dev/null 2>&1
        kadmin kafka-topics --create --if-not-exists --topic vigil_it_single_$kid --partitions 1 --replication-factor 1 > /dev/null 2>&1
        "$VIGIL_IT_KAFKA_HOME/bin/kafka-producer-perf-test.sh" --topic vigil_it_orders_$kid --num-records 1000 --record-size 100 --throughput -1 \
            --producer-props "bootstrap.servers=$VIGIL_IT_KAFKA_ADMIN_BOOTSTRAP" acks=all > /dev/null 2>&1
        kadmin kafka-console-consumer --topic vigil_it_orders_$kid --group vigil_it_billing_$kid --from-beginning --max-messages 300 > /dev/null 2>&1
        kworkload=yes
    else
        printf '  SKIP  kafka: a topic, messages and a group with lag: set VIGIL_IT_KAFKA_ADMIN_BOOTSTRAP\n'
        kworkload=''
    fi
    for j in $kjobs; do
        check "kafka: $j runs" 0 "$(kruns "kafka_$j")"
        grep -h ' out metric ' "$root/logs/jobs/kafka_$j"/*.log | tail -n 8 | sed 's/^[^ ]* [^ ]* out /        /'
    done
    check 'kafka: up' 1 "$(printed kafka_status up)"
    check 'kafka: what it is' yes "$(grep -h ' out metric info 1 cluster_id=' "$root"/logs/jobs/kafka_status/*.log | grep -qE 'cluster_id=[A-Za-z0-9_-]+ kraft=(yes|no)$' && echo yes || echo no)"
    check 'kafka: its brokers' yes "$(kbetween kafka_status brokers '' 1 10000)"
    check 'kafka: every partition has a leader' 0 "$(printed kafka_replication offline)"
    check 'kafka: the topics it sees' yes "$(kbetween kafka_replication topics '' 1 1e9)"
    check 'kafka: the brokers it reads from' yes "$(kbetween kafka_logdirs dirs '' 1 1e6)"
    check 'kafka: data on disk' yes "$(kbetween kafka_logdirs broker_size_bytes '' 1 1e18)"
    check 'kafka: ACLs are checked' 1 "$(printed kafka_security authorizer)"
    check 'kafka: SCRAM users, counted' yes "$(kbetween kafka_security scram_users '' 1 1e9)"
    # Finalized features, metadata.version among them, are KRaft's: a
    # cluster on ZooKeeper has none.
    if grep -qh ' out metric info 1 cluster_id=.* kraft=no$' "$root"/logs/jobs/kafka_status/*.log; then
        check 'kafka: no KRaft quorum on ZooKeeper' 0 "$(printed kafka_quorum kraft)"
    else
        check 'kafka: the KRaft quorum, with its voters' yes "$(kbetween kafka_quorum voters '' 1 100)"
        check 'kafka: metadata.version, finalized' yes "$(grep -h ' out metric metadata_version 1 version=' "$root"/logs/jobs/kafka_features/*.log | grep -q 'supported=' && echo yes || echo no)"
    fi
    # run-kafka.sh holds a transaction open: it is seen as ongoing, where the
    # cluster can list transactions (3.0 and later); before, the job says so.
    if [ -n "${VIGIL_IT_KAFKA_TXN-}" ]; then
        if [ "$(ksaid kafka_transactions 'not supported by this cluster')" = yes ]; then
            check 'kafka: transactions, said to be beyond this cluster (before 3.0)' 0 "$(kruns kafka_transactions)"
        else
            check 'kafka: a transaction held open, seen' yes "$(kbetween kafka_transactions ongoing '' 1 1e9)"
        fi
    fi
    check 'kafka: unclean leader election off' 0 "$(printed kafka_config unclean_leader_election)"
    check 'kafka: TLS on its listener' 1 "$(printed kafka_tls tls)"
    check 'kafka: its certificates trusted' 0 "$(grep -h ' out metric trusted ' "$root"/logs/jobs/kafka_tls/*.log | tail -n "$(printed kafka_tls endpoints)" | grep -c ' trusted 0 ')"
    if [ -n "$kworkload" ]; then
        check 'kafka: a group behind on a topic' 700 "$(printed kafka_consumers lag "group=vigil_it_billing_$kid topic=vigil_it_orders_$kid")"
        check 'kafka: messages written, counted' 1000 "$(printed kafka_topics messages_count topic=vigil_it_orders_$kid)"
        check 'kafka: the topic has 6 partitions' 6 "$(printed kafka_topics partitions topic=vigil_it_orders_$kid)"
        check 'kafka: a topic with one replica, seen' yes "$(kbetween kafka_topics rf1_topics '' 1 1e6)"
        check 'kafka: the group, empty now' yes "$(grep -h " out metric members 0 group=vigil_it_billing_$kid " "$root"/logs/jobs/kafka_groups/*.log > /dev/null && echo yes || echo no)"
    fi
    if [ -n "${VIGIL_IT_KAFKA_JMX-}" ]; then
        check 'kafka: JMX over TLS with a password answers, every broker' yes "$(grep -h ' out metric jmx_up ' "$root"/logs/jobs/kafka_throughput/*.log | grep -q ' jmx_up 1 ' && ! grep -h ' out metric jmx_up 0 ' "$root"/logs/jobs/kafka_throughput/*.log | grep -q . && echo yes || echo no)"
        check 'kafka: messages in, counted' yes "$(grep -h ' out metric messages_in_count ' "$root"/logs/jobs/kafka_throughput/*.log | awk '$6 > 0 { f = 1 } END { print f ? "yes" : "no" }')"
        check 'kafka: one active controller' 1 "$(grep -h ' out metric active_controller ' "$root"/logs/jobs/kafka_controller/*.log | tail -n 20 | awk '{ s += $6 } END { print s }')"
        check 'kafka: logins counted, by listener' yes "$(grep -h ' out metric logins_count ' "$root"/logs/jobs/kafka_connections/*.log | grep ' listener=' | awk '$6 > 0 { f = 1 } END { print f ? "yes" : "no" }')"
        # Every Kafka has the log cleaner's figures; the flushes' only once a
        # broker has flushed (Kafka 2.8 registers them then).
        check 'kafka: the log cleaner, read from JMX' yes "$(grep -h ' out metric cleaner_dead_threads ' "$root"/logs/jobs/kafka_logdirs/*.log | awk '$6 >= 0 { f = 1 } END { print f ? "yes" : "no" }')"
        printf '        flushes: %s\n' "$(grep -h ' out metric flushes_count ' "$root"/logs/jobs/kafka_logdirs/*.log | tail -n 1 | sed 's/^[^ ]* [^ ]* out //')"
        check 'kafka: no heap, GC or threads: the jvm pack'"'"'s' 0 "$(cat "$root"/logs/jobs/kafka_*/*.log | grep -cE ' out metric (heap_|gc_|threads |cpu_pct |open_files )')"
        # JMX's failures: a wrong password and a certificate it cannot trust
        # fail the run, and say why.
        printf 'not-the-password' | vigil secret set KAFKA_JMX_PASSWORD --stdin > /dev/null
        check 'kafka: a wrong JMX password fails the run' 2 "$(kruns kafka_throughput)"
        check 'kafka: and says why' yes "$(ksaid kafka_throughput 'refused the login')"
        printf '%s' "$VIGIL_IT_KAFKA_JMX_PASSWORD" | vigil secret set KAFKA_JMX_PASSWORD --stdin > /dev/null
        if [ -n "${VIGIL_IT_KAFKA_CACERT-}" ]; then
            set_env KAFKA_CACERT ''
            check 'kafka: a JMX certificate it cannot trust fails the run' 2 "$(kruns kafka_controller)"
            check 'kafka: and says why' yes "$(ksaid kafka_controller 'certificate is not trusted')"
            set_env KAFKA_CACERT "$VIGIL_IT_KAFKA_CACERT"
        fi
    fi

    # The jars: one changed by a byte is not run.
    cp "$root/packs/kafka/_probe.jar" "$work/probe.keep"
    printf '\377' | dd of="$root/packs/kafka/_probe.jar" bs=1 seek=900 count=1 conv=notrunc 2> /dev/null
    check 'kafka: a jar changed by one byte is not run' 2 "$(kruns kafka_throughput)"
    check 'kafka: and says why' yes "$(ksaid kafka_throughput 'does not match the digest')"
    cp "$work/probe.keep" "$root/packs/kafka/_probe.jar"

    # Failures: a certificate it cannot trust and a wrong password fail the run
    # and say why; a cluster that is down reads as up 0.
    if [ -n "${VIGIL_IT_KAFKA_CACERT-}" ]; then
        set_env KAFKA_CACERT ''
        check 'kafka: a certificate it cannot trust fails the run' 2 "$(kruns kafka_status)"
        check 'kafka: and says why' yes "$(ksaid kafka_status 'certificate')"
        check 'kafka: the certificate is still read' 0 "$(kruns kafka_tls)"
        check 'kafka: and reported untrusted' yes "$(ksaid kafka_tls ' trusted 0 ')"
        set_env KAFKA_CACERT "$VIGIL_IT_KAFKA_CACERT"
    fi
    printf 'not-the-password' | vigil secret set KAFKA_MONITOR_PASSWORD --stdin > /dev/null
    check 'kafka: a wrong password fails the run' 2 "$(kruns kafka_status)"
    check 'kafka: and says why' yes "$(ksaid kafka_status 'refused the login')"
    printf '%s' "$VIGIL_IT_KAFKA_PASSWORD" | vigil secret set KAFKA_MONITOR_PASSWORD --stdin > /dev/null
    # Not config/: the secret store is there, and holds them by design.
    leaks=$(grep -rlF -e "$VIGIL_IT_KAFKA_PASSWORD" ${VIGIL_IT_KAFKA_JMX_PASSWORD:+-e "$VIGIL_IT_KAFKA_JMX_PASSWORD"} "$root/logs" "$root/metrics" "$root/state" "$root/spool" 2> /dev/null)
    check 'kafka: the passwords are written nowhere' '' "$(printf '%s' "$leaks" | sed "s#^$root/##" | tr '\n' ' ' | sed 's/ $//')"
    check 'kafka: nothing is left behind' '' "$(ls -d "${TMPDIR:-/tmp}"/vigil-kafka.* 2> /dev/null)"
    set_env KAFKA_BOOTSTRAP 'localhost:1'
    check 'kafka: a cluster that is down still runs' 0 "$(kruns kafka_status)"
    check 'kafka: and reads as up 0' 0 "$(printed kafka_status up)"
    before=$(grep -c ' out metric ' "$root"/logs/jobs/kafka_replication/*.log)
    check 'kafka: the other jobs succeed when it is down' 0 "$(kruns kafka_replication)"
    check 'kafka: and say nothing' "$before" "$(grep -c ' out metric ' "$root"/logs/jobs/kafka_replication/*.log)"
    set_env KAFKA_BOOTSTRAP "$VIGIL_IT_KAFKA_BOOTSTRAP"
    kruns kafka_status > /dev/null
    kruns kafka_consumers > /dev/null

    # Every job again, with a second Kafka library (VIGIL_IT_KAFKA_LIBS2),
    # on a JRE when one is given (VIGIL_IT_KAFKA_JRE): run directly, as the
    # jobs run them. The same lines as through Vigil, values apart.
    if [ -z "${VIGIL_IT_KAFKA_LIBS2-}" ]; then
        printf '  SKIP  kafka with a second library: set VIGIL_IT_KAFKA_LIBS2\n'
    else
        printf 'kafka with the library %s%s\n' "$(ls "$VIGIL_IT_KAFKA_LIBS2"/kafka-clients-*.jar | head -n 1 | sed 's#.*/##')" \
            "${VIGIL_IT_KAFKA_JRE:+, on $("$VIGIL_IT_KAFKA_JRE/bin/java" -version 2>&1 | head -n 1)}"
        kdirect() {
            JAVA_HOME=${VIGIL_IT_KAFKA_JRE:-${JAVA_HOME-}} KAFKA_LIBS=$VIGIL_IT_KAFKA_LIBS2 KAFKA_BOOTSTRAP=$VIGIL_IT_KAFKA_BOOTSTRAP \
                KAFKA_SECURITY=SASL_SSL KAFKA_SASL_MECHANISM=SCRAM-SHA-512 KAFKA_USER=vigil_monitor KAFKA_PASSWORD=$VIGIL_IT_KAFKA_PASSWORD \
                KAFKA_CACERT=${VIGIL_IT_KAFKA_CACERT-} KAFKA_JMX=${VIGIL_IT_KAFKA_JMX-} KAFKA_JMX_USER=monitor KAFKA_JMX_PASSWORD=${VIGIL_IT_KAFKA_JMX_PASSWORD-} \
                bash "$root/packs/kafka/$1.sh" > "$work/k2.$1" 2>&1
            echo $?
        }
        # Metric lines, values apart, without those only Kafka 4's library
        # gives (fenced brokers, eligible leader replicas), and metadata.version
        # by its level alone (a library names only the versions it knows): the same from
        # either library, then.
        knames() { awk '$1 == "metric" && $2 == "metadata_version" { print "metric metadata_version"; next } $1 == "metric" && $2 !~ /^(fenced|brokers_fenced|with_eligible_leaders)$/ { $3 = ""; print }' | sort; }
        # Those of job $1's last run through Vigil.
        klast() {
            local f rid
            f=$(ls "$root/logs/jobs/$1"/*.log | tail -n 1)
            rid=$(tail -n 1 "$f" | awk '{ print $2 }')
            grep " $rid out metric " "$f" | sed 's/^[^ ]* [^ ]* out //' | knames
        }
        failed='' same=''
        for j in $kjobs; do [ "$(kdirect "$j")" = 0 ] || failed="$failed $j"; done
        check 'kafka: every job runs with the second library' '' "$failed"
        for j in $failed; do tail -n 3 "$work/k2.$j" | sed 's/^/        /'; done
        for j in status brokers replication topics config security features throughput controller; do
            kruns "kafka_$j" > /dev/null
            kdirect "$j" > /dev/null
            knames < "$work/k2.$j" > "$work/k2.names"
            klast "kafka_$j" > "$work/k1.names"
            cmp -s "$work/k1.names" "$work/k2.names" || { same="$same $j"; diff "$work/k1.names" "$work/k2.names" | head -n 6 | sed 's/^/        /'; }
        done
        check 'kafka: the same lines as with the first library' '' "$same"
    fi
fi

# --- jvm --------------------------------------------------------------------
if [ -z "${VIGIL_IT_JVM_TARGETS-}" ] || [ -z "${VIGIL_IT_JVM_PASSWORD-}" ]; then
    printf '  SKIP  jvm: set VIGIL_IT_JVM_TARGETS and VIGIL_IT_JVM_PASSWORD (scripts/run-jvm.sh sets them up)\n'
elif [ -z "${JAVA_HOME-}" ] && ! command -v java > /dev/null 2>&1; then
    printf '  SKIP  jvm: java is not installed here\n'
elif [ -z "${VIGIL_IT_JVM_PACK-}" ]; then
    printf '  SKIP  jvm: set VIGIL_IT_JVM_PACK to the pack with its jars built (scripts/run-jvm.sh builds it)\n'
else
    # The jobs have their JVMs, password and CA from Vigil: never from this
    # test's own environment.
    unset JVM_TARGETS JVM_JMX_USER JVM_JMX_PASSWORD JVM_CACERT JVM_MBEANS JVM_DUMP_DIRS
    printf 'jvm: %s\n' "$VIGIL_IT_JVM_TARGETS"
    # The pack as a release builds it: with its jars.
    rm -rf "$root/packs/jvm" && mkdir -p "$root/packs/jvm" && cp "$VIGIL_IT_JVM_PACK"/* "$root/packs/jvm/"
    jjobs_on() { vigil pack list | awk '$1 ~ /^jvm_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    # The value job jvm_$1's last run printed for metric $2 of JVM $3 (with
    # text $4 in its line, if given).
    jval() { grep -h " out metric $2 " "$root/logs/jobs/jvm_$1"/*.log 2> /dev/null | grep -E " jvm=$3( |\$)" | grep -- "${4-}" | tail -n 1 | awk '{ print $6 }'; }
    jbetween() { local v; v=$(jval "$1" "$2" "$3" "${6-}"); awk -v v="$v" -v a="$4" -v b="$5" 'BEGIN { print (v ~ /^-?[0-9]+(\.[0-9]+)?$/ && v + 0 >= a && v + 0 <= b) ? "yes" : "no [" v "]" }'; }
    jsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/jvm_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    jrun() { vigil run "jvm_$1" > "$work/out" 2>&1; echo $?; }
    check 'jvm: off until enabled' 'off=41' "$(jjobs_on)"
    out=$(vigil pack enable jvm 2>&1)
    check 'jvm: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'jvm: its jobs are on' 'on=41' "$(jjobs_on)"
    check 'jvm: no secret line until JMX asks for one' 0 "$(grep -c '^secret *= JVM_JMX_PASSWORD=' "$root/config/vigil.config")"
    # JMX with a password: a secret line on each job, as packs/README.md says.
    awk '{ print } /^env *= JVM_CACERT=/ { print "secret      = JVM_JMX_PASSWORD=secret:JVM_JMX_PASSWORD" }' "$root/config/vigil.config" > "$work/cfg" &&
        cat "$work/cfg" > "$root/config/vigil.config"
    check 'jvm: the password is a secret reference, on every job' 41 "$(grep -c '^secret *= JVM_JMX_PASSWORD=secret:JVM_JMX_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_JVM_PASSWORD" | vigil secret set JVM_JMX_PASSWORD --stdin > /dev/null
    set_env JVM_TARGETS "$VIGIL_IT_JVM_TARGETS"
    set_env JVM_JMX_USER operator
    set_env JVM_CACERT "${VIGIL_IT_JVM_CACERT-}"
    set_env JVM_DUMP_DIRS "${VIGIL_IT_JVM_DUMPS-}"
    check 'jvm: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    jlist=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/jvm/pack.config")
    failed=''
    for j in $jlist; do
        [ "$(jrun "$j")" = 0 ] || failed="$failed $j"
    done
    check 'jvm: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/jvm_$j"/*.log | tail -n 4; done

    # Each tier reaches the JVMs it should.
    for v in j8 j11 j17 j21 j25 nojmx host plain; do check "jvm: $v is up" 1 "$(jval status up "$v")"; done
    for v in j8 j11 j17 j21 j25 host; do check "jvm: $v answers over JMX" 1 "$(jval status tier_jmx "$v")"; done
    for v in j8 j11 j17 j21 j25 nojmx host plain; do check "jvm: $v's process is found" 1 "$(jval process running "$v")"; done
    check "jvm: the counters of a JVM of this account are read" 1 "$(jval status tier_counters plain)"
    check "jvm: and of one in a container, as this account" 1 "$(jval status tier_counters j21)"
    check "jvm: a JVM run as root keeps its counters from this account" 0 "$(jval status tier_counters nojmx)"
    check 'jvm: Java 8 says what it is' yes "$(grep -h ' out metric info 1 jvm=j8 ' "$root"/logs/jobs/jvm_status/*.log | tail -n 1 | grep -q 'version=1\.8\.' && echo yes || echo no)"
    # Java 8 with JMX over TLS and a password, when it is among the JVMs.
    case $VIGIL_IT_JVM_TARGETS in
        *'j8tls:'*)
            check 'jvm: Java 8 with TLS is up' 1 "$(jval status up j8tls)"
            check 'jvm: and answers over JMX, with TLS' 1 "$(jval status tier_jmx j8tls)"
            check 'jvm: its process is found' 1 "$(jval process running j8tls)"
            check 'jvm: it says it is Java 8' yes "$(grep -h ' out metric info 1 jvm=j8tls ' "$root"/logs/jobs/jvm_status/*.log | tail -n 1 | grep -q 'version=1\.8\.' && echo yes || echo no)"
            check 'jvm: its heap, over JMX with TLS' yes "$(jbetween heap used_bytes j8tls 1 1e12)"
            check 'jvm: its threads, over JMX with TLS' yes "$(jbetween threads live j8tls 5 1e6)"
            ;;
    esac
    check 'jvm: its feature release' 8 "$(jval release_age feature_version j8)"
    check 'jvm: Java 25 too' 25 "$(jval release_age feature_version j25)"

    # Memory.
    check 'jvm: the heap, over JMX' yes "$(jbetween heap used_percent j21 0.1 100)"
    check 'jvm: and from the counters alone' yes "$(jbetween heap used_bytes plain 1 1e12)"
    check 'jvm: old gen after a collection' yes "$(jbetween pools after_gc_bytes j21 1 1e12 G1_Old_Gen)"
    check 'jvm: metaspace' yes "$(jbetween metaspace metaspace_used_bytes j17 1 1e12)"
    check 'jvm: direct buffers leaking' yes "$(jbetween buffers used_bytes j11 50000000 1e12 pool=direct)"
    check 'jvm: native memory, where it is tracked' 1 "$(jval native tracking j11)"
    check 'jvm: and not where it is not' 0 "$(jval native tracking j21)"
    check 'jvm: memory outside the heap' yes "$(jbetween native_overhead outside_heap_bytes j11 1 1e12)"

    # Collection.
    check 'jvm: collections, over JMX' yes "$(jbetween gc collections_total j8 1 1e12)"
    check 'jvm: and from the counters' yes "$(jbetween gc collections_total plain 1 1e12)"
    check "jvm: ZGC's concurrent cycles apart from its pauses" yes "$(jbetween gc_cycles concurrent_cycles j17 1 1e12)"
    check 'jvm: the last collection' yes "$(jbetween gc_last duration_ms j21 0 1e9)"
    check 'jvm: allocation, per second' yes "$(jbetween allocation allocation_bytes_per_second j17 1 1e13)"
    check 'jvm: pauses in a Java 8 GC log' yes "$(jbetween gclog pauses j8 1 1e9)"
    check 'jvm: in a ZGC log' yes "$(jbetween gclog pauses j17 1 1e9)"
    check 'jvm: in a G1 log' yes "$(jbetween gclog pauses j21 1 1e9)"
    check "jvm: G1's humongous allocations, from its log" yes "$(jbetween gclog_detail humongous_allocations_in_log j21 1 1e9)"
    check 'jvm: promotion, from the counters' yes "$(jbetween promotion tenuring_threshold plain 0 100)"

    # Threads.
    check 'jvm: a deadlock, in a container' 2 "$(jval deadlocks deadlocked j21)"
    check 'jvm: and on this machine' 2 "$(jval deadlocks deadlocked host)"
    check 'jvm: and none where there is none' 0 "$(jval deadlocks deadlocked j17)"
    check 'jvm: the deadlocked threads, named' yes "$(grep -h ' out metric thread 1 jvm=j21 thread=deadlock-a waits_on=java.lang.Object' "$root"/logs/jobs/jvm_deadlocks/*.log | grep -q 'held_by=deadlock-b' && echo yes || echo no)"
    check 'jvm: leaked threads, over JMX' yes "$(jbetween threads live j8 40 1e6)"
    check 'jvm: and from the counters' yes "$(jbetween threads live plain 40 1e6)"
    # A thread dump is a moment: the contenders queue for the lock nearly
    # always, so a moment with none is taken again, twice at most.
    for _ in 1 2; do [ "$(jbetween contention blocked j17 1 100)" = yes ] && break; vigil run jvm_contention > /dev/null 2>&1; done
    check 'jvm: threads blocked on a lock' yes "$(jbetween contention blocked j17 1 100)"
    check 'jvm: the busy thread, by name' yes "$(jbetween hot_threads cpu_percent j25 1 1000 thread=busy-loop)"
    check "jvm: virtual threads' carriers" yes "$(jbetween virtual_threads carriers j21 1 1000)"

    # The runtime.
    check 'jvm: classloaders leaking' yes "$(jbetween classloaders loaders j11 10 1e6)"
    check 'jvm: classes, from the counters' yes "$(jbetween classes loaded plain 100 1e7)"
    check 'jvm: the JIT' yes "$(jbetween jit compile_seconds j21 0 1e6)"
    check 'jvm: safepoints, from the counters' yes "$(jbetween safepoints safepoints plain 1 1e12)"
    # A share of the JVM's time, on every Java: JDK 25 keeps no timer ticks.
    check 'jvm: and a share of its time' yes "$(jbetween safepoints stopped_percent_lifetime plain 0 100)"
    check 'jvm: GC, a share of its time' yes "$(jbetween gc time_percent_lifetime plain 0 100)"
    check 'jvm: Flight Recorder there' 1 "$(jval jfr available j17)"
    check 'jvm: MBeans of your own' yes "$(jbetween mbeans value j21 1 1e6 attribute=ThreadCount)"

    # Trouble, settings and security.
    check 'jvm: a crash report' yes "$(jbetween crashes crash_reports_day j17 1 100)"
    check 'jvm: a heap dump, after out-of-memory' yes "$(jbetween oom heap_dumps_day j21 1 100)"
    check 'jvm: heap dump on out-of-memory, set' 1 "$(jval flags heap_dump_on_oom j21)"
    check 'jvm: and not set' 0 "$(jval flags heap_dump_on_oom j17)"
    check 'jvm: a debugger listening beyond this machine' 1 "$(jval security debug_agent_remote j25)"
    check 'jvm: and none' 0 "$(jval security debug_agent j21)"
    check 'jvm: JMX without TLS' 1 "$(jval security jmx_no_tls j8)"
    check 'jvm: JMX with a password' 0 "$(jval security jmx_no_password j8)"
    check 'jvm: the JVMs on this machine' yes "$(grep -h ' out metric jvms ' "$root"/logs/jobs/jvm_discovery/*.log | tail -n 1 | awk '{ print ($6 >= 8) ? "yes" : "no [" $6 "]" }')"

    # A readonly JMX user reads attributes, and is told what it may not run.
    set_env JVM_JMX_USER monitor
    check 'jvm: a readonly user still runs' 0 "$(jrun deadlocks)"
    check 'jvm: and is told an operation needs readwrite' yes "$(jsaid deadlocks 'needs readwrite access')"
    check 'jvm: and reads attributes' yes "$(jbetween heap used_bytes j21 1 1e12)"
    set_env JVM_JMX_USER operator
    vigil run jvm_deadlocks > /dev/null 2>&1

    # A wrong password and a certificate it cannot trust fail the run, and say why.
    printf 'not-the-password' | vigil secret set JVM_JMX_PASSWORD --stdin > /dev/null
    check 'jvm: a wrong password fails the run' 2 "$(jrun heap)"
    check 'jvm: and says why' yes "$(jsaid heap 'refused the login')"
    printf '%s' "$VIGIL_IT_JVM_PASSWORD" | vigil secret set JVM_JMX_PASSWORD --stdin > /dev/null
    if [ -n "${VIGIL_IT_JVM_CACERT-}" ]; then
        set_env JVM_CACERT ''
        check 'jvm: a certificate it cannot trust fails the run' 2 "$(jrun heap)"
        check 'jvm: and says why' yes "$(jsaid heap 'certificate is not trusted')"
        set_env JVM_CACERT "$VIGIL_IT_JVM_CACERT"
    fi

    # A JMX port that does not answer, and a JVM that is not running.
    set_env JVM_TARGETS 'gone: jmx=127.0.0.1:1; absent: main=-Dvigil.it=nowhere'
    check 'jvm: JMX that does not answer still runs' 0 "$(jrun status)"
    check 'jvm: and reads as jmx_up 0' 0 "$(jval status jmx_up gone)"
    check 'jvm: a JVM not running reads as running 0' 0 "$(printf '%s' "$(jrun process)" > /dev/null; jval process running absent)"
    set_env JVM_TARGETS "$VIGIL_IT_JVM_TARGETS"
    vigil run jvm_heap > /dev/null 2>&1
    check 'jvm: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_JVM_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"

    # On a JRE: the client compiled, as a packs release builds it
    # (tools/release/client-jar.sh), and checked before it runs. Each script
    # run directly, as the jobs run them.
    if [ -z "${VIGIL_IT_JVM_JRE-}" ]; then
        printf '  SKIP  jvm on a JRE: set VIGIL_IT_JVM_JRE to a JRE 11 or later\n'
    else
        printf 'jvm on a JRE: %s\n' "$("$VIGIL_IT_JVM_JRE/bin/java" -version 2>&1 | head -n 1)"
        # The JDK the jobs above ran on.
        jdk_home=$(java -XshowSettings:properties -version 2>&1 | awk '$1 == "java.home" { print $3; exit }')
        jsum() { if command -v sha256sum > /dev/null 2>&1; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -c1-64; }
        jp=$work/jvm-jar
        for d in "$jp" "$jp.2"; do
            rm -rf "$d" && mkdir -p "$d" && cp "$repo/packs/jvm/$os"/* "$d/" &&
                JAVA_HOME=${VIGIL_IT_JVM_JDK:-${JAVA_HOME-}} bash "$repo/tools/release/client-jar.sh" "$d" > "$work/jar.out" 2>&1 || { sed 's/^/        /' "$work/jar.out"; break; }
        done
        check 'jvm: its client and the probe compile to jars' yes "$([ -f "$jp/_client.jar" ] && [ -f "$jp/_probe.jar" ] && [ -f "$jp.2/_client.jar" ] && [ -f "$jp.2/_probe.jar" ] && echo yes || echo no)"
        check 'jvm: built twice, the same jars, byte for byte' yes "$(cmp -s "$jp/_client.jar" "$jp.2/_client.jar" && cmp -s "$jp/_probe.jar" "$jp.2/_probe.jar" && echo yes || echo no)"
        check "jvm: the client's digest is in every script" 41 "$(grep -l "^client_sha256=$(jsum "$jp/_client.jar")\$" "$jp"/*.sh | wc -l | tr -d ' ')"
        check "jvm: and the probe's" 41 "$(grep -l "^probe_sha256=$(jsum "$jp/_probe.jar")\$" "$jp"/*.sh | wc -l | tr -d ' ')"
        # The probe is the one every pack carries: the same source as tools/probe.
        check 'jvm: its probe is the shared one' yes "$(cmp -s "$jp/_probe.java" "$repo/tools/probe/_probe.java" && echo yes || echo no)"
        check 'jvm: the JRE has no compiler' no "$([ -e "$VIGIL_IT_JVM_JRE/bin/javac" ] && echo yes || echo no)"
        # $1 the Java, $2 the folder, $3 the job, into $work/jre.<job>; the exit code.
        jdirect() {
            JAVA_HOME=$1 JVM_TARGETS=$VIGIL_IT_JVM_TARGETS JVM_JMX_USER=operator JVM_JMX_PASSWORD=$VIGIL_IT_JVM_PASSWORD \
                JVM_CACERT=${VIGIL_IT_JVM_CACERT-} JVM_DUMP_DIRS=${VIGIL_IT_JVM_DUMPS-} \
                bash "$2/$3.sh" > "$work/jre.$3" 2>&1
            echo $?
        }
        failed='' t0=$(date +%s)
        for j in $jlist; do [ "$(jdirect "$VIGIL_IT_JVM_JRE" "$jp" "$j")" = 0 ] || failed="$failed $j"; done
        t1=$(date +%s)
        check 'jvm: every job runs on the JRE, from the jar' '' "$failed"
        for j in $failed; do tail -n 3 "$work/jre.$j" | sed 's/^/        /'; done
        printf '        41 jobs from the jar in %d s\n' $((t1 - t0))
        check 'jvm: and every JVM is up' "$(printf '%s' "$VIGIL_IT_JVM_TARGETS" | tr ';' '\n' | grep -c ':')" "$(grep -c '^metric up 1 ' "$work/jre.status")"
        # The same lines as the same jars give on a JDK, values apart.
        same=''
        for j in status heap gc threads classes jit metaspace codecache flags security; do
            awk '{ $3 = ""; print }' "$work/jre.$j" | sort > "$work/jre.names"
            jdirect "$jdk_home" "$jp" "$j" > /dev/null
            awk '{ $3 = ""; print }' "$work/jre.$j" | sort > "$work/jdk.names"
            if ! cmp -s "$work/jdk.names" "$work/jre.names"; then
                same="$same $j"
                diff "$work/jre.names" "$work/jdk.names" | grep '^[<>]' | head -n 6 | sed "s/^/        $j: /"
            fi
        done
        check 'jvm: the same lines as on a JDK' '' "$same"
        # A jar changed by one byte is not run, by any Java.
        cp "$jp/_client.jar" "$work/keep.jar"
        printf '\377' | dd of="$jp/_client.jar" bs=1 seek=1000 count=1 conv=notrunc 2> /dev/null
        check 'jvm: a jar changed by one byte is not run' 1 "$(jdirect "$VIGIL_IT_JVM_JRE" "$jp" heap)"
        check 'jvm: and says why' yes "$(grep -q 'does not match the digest in this script' "$work/jre.heap" && echo yes || echo no)"
        check 'jvm: nor by a JDK' 1 "$(jdirect "$jdk_home" "$jp" heap)"
        cp "$work/keep.jar" "$jp/_client.jar"
        # The probe too: the client runs on its engine.
        cp "$jp/_probe.jar" "$work/keep.jar"
        printf '\377' | dd of="$jp/_probe.jar" bs=1 seek=1000 count=1 conv=notrunc 2> /dev/null
        check 'jvm: a probe changed by one byte is not run' 1 "$(jdirect "$VIGIL_IT_JVM_JRE" "$jp" heap)"
        check 'jvm: and says which' yes "$(grep -q '_probe.jar does not match the digest in this script' "$work/jre.heap" && echo yes || echo no)"
        cp "$work/keep.jar" "$jp/_probe.jar"
        cp "$repo/packs/jvm/$os/heap.sh" "$jp/heap.sh"
        check 'jvm: a script with no digest runs no jar' 1 "$(jdirect "$VIGIL_IT_JVM_JRE" "$jp" heap)"
        rm -f "$jp/_probe.jar"
        check 'jvm: no probe, and nothing runs' 1 "$(jdirect "$VIGIL_IT_JVM_JRE" "$jp" status)"
        check 'jvm: and says so' yes "$(grep -q '_probe.jar not found' "$work/jre.status" && echo yes || echo no)"
    fi
fi

# --- a pack on the probe: tomcat, jetty, activemq, artemis -------------------
# One of the packs that are only tables for the probe, through Vigil, as its
# scripts/run-<pack>.sh sets it up: VIGIL_IT_PROBE_PACK its name,
# VIGIL_IT_PROBE_PACK_DIR the pack with its jar built, VIGIL_IT_PROBE_TARGETS
# its servers (name: jmxs=host:port; ...), VIGIL_IT_PROBE_USER and
# VIGIL_IT_PROBE_PASSWORD their JMX login, VIGIL_IT_PROBE_CACERT their CA, and
# VIGIL_IT_PROBE_EXPECT a metric that must reach the backend (tomcat_up).
if [ -z "${VIGIL_IT_PROBE_PACK-}" ]; then
    printf '  SKIP  a pack on the probe: set VIGIL_IT_PROBE_PACK (scripts/run-tomcat.sh, run-jetty.sh, run-activemq.sh, run-artemis.sh set it up)\n'
elif [ -z "${JAVA_HOME-}" ] && ! command -v java > /dev/null 2>&1; then
    printf '  SKIP  %s: java is not installed here\n' "$VIGIL_IT_PROBE_PACK"
else
    pp=$VIGIL_IT_PROBE_PACK
    PP=$(printf '%s' "$pp" | tr '[:lower:]' '[:upper:]')
    # The jobs have their servers, login and CA from Vigil: never from this
    # test's own environment.
    unset "${PP}_JMX" "${PP}_JMX_USER" "${PP}_JMX_PASSWORD" "${PP}_CACERT"
    printf '%s: %s\n' "$pp" "$VIGIL_IT_PROBE_TARGETS"
    rm -rf "$root/packs/$pp" && mkdir -p "$root/packs/$pp" && cp "$VIGIL_IT_PROBE_PACK_DIR"/* "$root/packs/$pp/"
    pjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$root/packs/$pp/pack.config")
    pn=$(printf '%s\n' $pjobs | wc -l | tr -d ' ')
    pjobs_on() { vigil pack list | awk -v p="^${pp}_" '$1 ~ p { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    # The value job <pack>_$1's last run printed for metric $2, in a line with $3.
    pval() { grep -h " out metric $2 " "$root/logs/jobs/${pp}_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    psaid() {
        local f rid
        f=$(ls "$root/logs/jobs/${pp}_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    prun() { vigil run "${pp}_$1" > "$work/out" 2>&1; echo $?; }
    check "$pp: off until enabled" "off=$pn" "$(pjobs_on)"
    out=$(vigil pack enable "$pp" 2>&1)
    check "$pp: enabled" 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check "$pp: it says its JVM is the jvm pack's" yes "$(printf '%s\n' "$out" | grep -q "the jvm pack, not this one" && echo yes || echo no)"
    check "$pp: its jobs are on" "on=$pn" "$(pjobs_on)"
    check "$pp: no secret line until JMX asks for one" 0 "$(grep -c "^secret *= ${PP}_JMX_PASSWORD=" "$root/config/vigil.config")"
    # JMX with a password: a secret line on each job, as packs/README.md says.
    awk -v e="^env *= ${PP}_CACERT=" -v s="secret      = ${PP}_JMX_PASSWORD=secret:${PP}_JMX_PASSWORD" '{ print } $0 ~ e { print s }' \
        "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    check "$pp: the password is a secret reference, on every job" "$pn" "$(grep -c "^secret *= ${PP}_JMX_PASSWORD=secret:${PP}_JMX_PASSWORD" "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_PROBE_PASSWORD" | vigil secret set "${PP}_JMX_PASSWORD" --stdin > /dev/null
    set_env "${PP}_JMX" "$VIGIL_IT_PROBE_TARGETS"
    set_env "${PP}_JMX_USER" "$VIGIL_IT_PROBE_USER"
    set_env "${PP}_CACERT" "${VIGIL_IT_PROBE_CACERT-}"
    check "$pp: precheck is happy" 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    failed=''
    for j in $pjobs; do
        [ "$(prun "$j")" = 0 ] || failed="$failed $j"
    done
    check "$pp: every job runs" '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/${pp}_$j"/*.log | tail -n 4; done
    for t in $(printf '%s\n' "$VIGIL_IT_PROBE_TARGETS" | tr ';' '\n' | sed -n 's/^ *\([A-Za-z0-9_.-]*\): .*/\1/p'); do
        check "$pp: $t answers over JMX" 1 "$(pval status jmx_up "=$t ")"
    done
    for j in $pjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/${pp}_$j"/*.log | wc -l | tr -d ' ')"
    done

    # What fails the run, saying why: a wrong password, a certificate it
    # cannot trust. A server that does not answer is a reading.
    printf 'not-the-password' | vigil secret set "${PP}_JMX_PASSWORD" --stdin > /dev/null
    check "$pp: a wrong password fails the run" 2 "$(prun status)"
    check "$pp: and says why" yes "$(psaid status 'refused the login')"
    printf '%s' "$VIGIL_IT_PROBE_PASSWORD" | vigil secret set "${PP}_JMX_PASSWORD" --stdin > /dev/null
    if [ -n "${VIGIL_IT_PROBE_CACERT-}" ]; then
        set_env "${PP}_CACERT" ''
        check "$pp: a certificate it cannot trust fails the run" 2 "$(prun status)"
        check "$pp: and says why" yes "$(psaid status 'certificate is not trusted')"
        set_env "${PP}_CACERT" "$VIGIL_IT_PROBE_CACERT"
    fi
    set_env "${PP}_JMX" 'gone: jmx=127.0.0.1:1'
    check "$pp: a server that does not answer still runs" 0 "$(prun status)"
    check "$pp: and reads as jmx_up 0" 0 "$(pval status jmx_up '=gone ')"
    set_env "${PP}_JMX" "$VIGIL_IT_PROBE_TARGETS"
    vigil run "${pp}_status" > /dev/null 2>&1
    check "$pp: the password is written nowhere" '' "$(grep -rlF -- "$VIGIL_IT_PROBE_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- jenkins ----------------------------------------------------------------
# A Jenkins, through Vigil, as scripts/run-jenkins.sh sets it up:
# VIGIL_IT_JENKINS_URL its address, VIGIL_IT_JENKINS_USER a read-only user
# (with SystemRead) and VIGIL_IT_JENKINS_TOKEN its API token.
if [ -z "${VIGIL_IT_JENKINS_URL-}" ] || [ -z "${VIGIL_IT_JENKINS_TOKEN-}" ]; then
    printf '  SKIP  jenkins: set VIGIL_IT_JENKINS_URL and VIGIL_IT_JENKINS_TOKEN (scripts/run-jenkins.sh sets them up)\n'
elif ! command -v jq > /dev/null 2>&1; then
    printf '  SKIP  jenkins: jq is not installed here\n'
else
    unset JENKINS_URL JENKINS_USER JENKINS_API_TOKEN JENKINS_CACERT
    printf 'jenkins: %s as %s\n' "$VIGIL_IT_JENKINS_URL" "${VIGIL_IT_JENKINS_USER-}"
    kjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/jenkins/pack.config")
    kn=$(printf '%s\n' $kjobs | wc -l | tr -d ' ')
    kjobs_on() { vigil pack list | awk '$1 ~ /^jenkins_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    kval() { grep -h " out metric $2 " "$root/logs/jobs/jenkins_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    ksaid() {
        local f rid
        f=$(ls "$root/logs/jobs/jenkins_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    krun() { vigil run "jenkins_$1" > "$work/out" 2>&1; echo $?; }
    check 'jenkins: off until enabled' "off=$kn" "$(kjobs_on)"
    out=$(vigil pack enable jenkins 2>&1)
    check 'jenkins: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check "jenkins: it says its JVM is the jvm pack's" yes "$(printf '%s\n' "$out" | tr '\n' ' ' | tr -s ' ' | grep -q 'the jvm pack, not this one' && echo yes || echo no)"
    check 'jenkins: its jobs are on' "on=$kn" "$(kjobs_on)"
    check 'jenkins: no secret line until the token is asked for' 0 "$(grep -c '^secret *= JENKINS_API_TOKEN=' "$root/config/vigil.config")"
    awk -v s='secret      = JENKINS_API_TOKEN=secret:JENKINS_API_TOKEN' '{ print } /^env *= JENKINS_CACERT=/ { print s }' \
        "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    check 'jenkins: the token is a secret reference, on every job' "$kn" "$(grep -c '^secret *= JENKINS_API_TOKEN=secret:JENKINS_API_TOKEN' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_JENKINS_TOKEN" | vigil secret set JENKINS_API_TOKEN --stdin > /dev/null
    set_env JENKINS_URL "$VIGIL_IT_JENKINS_URL"
    set_env JENKINS_USER "${VIGIL_IT_JENKINS_USER-}"
    check 'jenkins: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    failed=''
    for j in $kjobs; do [ "$(krun "$j")" = 0 ] || failed="$failed $j"; done
    check 'jenkins: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/jenkins_$j"/*.log | tail -n 4; done
    for j in $kjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/jenkins_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'jenkins: answers' 1 "$(kval status up)"
    check 'jenkins: nodes offline seen' yes "$([ "$(kval status nodes_offline)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'jenkins: failing jobs seen' yes "$([ "$(kval jobs failing)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'jenkins: the queue read' yes "$(grep -qh ' out metric queue_length ' "$root/logs/jobs/jenkins_queue"/*.log && echo yes || echo no)"
    printf 'not-the-token' | vigil secret set JENKINS_API_TOKEN --stdin > /dev/null
    check 'jenkins: a wrong token fails the run' 2 "$(krun status)"
    check 'jenkins: and says why' yes "$(ksaid status 'Jenkins refused the login (HTTP 401)')"
    printf '%s' "$VIGIL_IT_JENKINS_TOKEN" | vigil secret set JENKINS_API_TOKEN --stdin > /dev/null
    set_env JENKINS_URL 'http://127.0.0.1:1'
    check 'jenkins: a Jenkins that does not answer still runs' 0 "$(krun status)"
    check 'jenkins: and reads as up 0' 0 "$(kval status up)"
    set_env JENKINS_URL "$VIGIL_IT_JENKINS_URL"
    [ "$(krun status)" = 0 ] || true
    check 'jenkins: the token is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_JENKINS_TOKEN" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- elasticsearch, opensearch --------------------------------------------------
# A cluster, through Vigil, as scripts/run-elasticsearch.sh and
# run-opensearch.sh set it up, in trouble on purpose (red, write rejections):
# VIGIL_IT_ES_URL (or _OS_), a user that may only monitor in _USER, its
# password in _PASSWORD, and the cluster's CA in _CACERT.
search_pack() {
    local p=$1 E=$2 url=$3 user=$4 pw=$5 ca=$6 sjobs sn failed j
    unset "${E}_URL" "${E}_USER" "${E}_PASSWORD" "${E}_CACERT" "${E}_API_KEY"
    printf '%s: %s as %s\n' "$p" "$url" "$user"
    sjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/$p/pack.config")
    sn=$(printf '%s\n' $sjobs | wc -l | tr -d ' ')
    sjobs_on() { vigil pack list | awk -v p="$p" 'index($1, p "_") == 1 { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    sval() { grep -h " out metric $2 " "$root/logs/jobs/${p}_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    ssaid() {
        local f rid
        f=$(ls "$root/logs/jobs/${p}_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    srun() { vigil run "${p}_$1" > "$work/out" 2>&1; echo $?; }
    check "$p: off until enabled" "off=$sn" "$(sjobs_on)"
    out=$(vigil pack enable "$p" 2>&1)
    check "$p: enabled" 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check "$p: it says its JVM is the jvm pack's" yes "$(printf '%s\n' "$out" | tr '\n' ' ' | tr -s ' ' | grep -q 'the jvm pack, not this one' && echo yes || echo no)"
    check "$p: its jobs are on" "on=$sn" "$(sjobs_on)"
    check "$p: no secret line until the password is asked for" 0 "$(grep -c "^secret *= ${E}_PASSWORD=" "$root/config/vigil.config")"
    awk -v s="secret      = ${E}_PASSWORD=secret:${E}_PASSWORD" -v e="^env *= ${E}_CACERT=" '{ print } $0 ~ e { print s }' \
        "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    check "$p: the password is a secret reference, on every job" "$sn" "$(grep -c "^secret *= ${E}_PASSWORD=secret:${E}_PASSWORD" "$root/config/vigil.config")"
    printf '%s' "$pw" | vigil secret set "${E}_PASSWORD" --stdin > /dev/null
    set_env "${E}_URL" "$url"
    set_env "${E}_USER" "$user"
    set_env "${E}_CACERT" "$ca"
    check "$p: precheck is happy" 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    failed=''
    for j in $sjobs; do [ "$(srun "$j")" = 0 ] || failed="$failed $j"; done
    check "$p: every job runs" '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/${p}_$j"/*.log | tail -n 4; done
    for j in $sjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/${p}_$j"/*.log | wc -l | tr -d ' ')"
    done
    check "$p: answers" 1 "$(sval status up)"
    check "$p: the cluster read as red" 2 "$(sval status status)"
    check "$p: the unassigned primary explained" yes "$(grep -qh ' out metric explained 1 index=archive-red .*decider=filter' "$root/logs/jobs/${p}_shards"/*.log && echo yes || echo no)"
    check "$p: write rejections seen" yes "$([ "$(sval thread_pools rejected_total)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check "$p: the write-blocked index seen" yes "$([ "$(sval indices write_blocked)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    printf 'not-the-password' | vigil secret set "${E}_PASSWORD" --stdin > /dev/null
    check "$p: a wrong password fails the run" 2 "$(srun status)"
    check "$p: and says why" yes "$(ssaid status 'refused the login (HTTP 401)')"
    printf '%s' "$pw" | vigil secret set "${E}_PASSWORD" --stdin > /dev/null
    set_env "${E}_URL" 'http://127.0.0.1:1'
    check "$p: a cluster that does not answer still runs" 0 "$(srun status)"
    check "$p: and reads as up 0" 0 "$(sval status up)"
    set_env "${E}_URL" "$url"
    [ "$(srun status)" = 0 ] || true
    check "$p: the password is written nowhere" '' "$(grep -rlF -- "$pw" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
}
for s in elasticsearch:ES:ELASTICSEARCH opensearch:OS:OPENSEARCH; do
    p=${s%%:*} rest=${s#*:} k=${rest%%:*} E=${rest#*:}
    eval "u=\${VIGIL_IT_${k}_URL-} us=\${VIGIL_IT_${k}_USER-} pw=\${VIGIL_IT_${k}_PASSWORD-} ca=\${VIGIL_IT_${k}_CACERT-}"
    if [ -z "$u" ] || [ -z "$pw" ]; then
        printf '  SKIP  %s: set VIGIL_IT_%s_URL and VIGIL_IT_%s_PASSWORD (scripts/run-%s.sh sets them up)\n' "$p" "$k" "$k" "$p"
    elif ! command -v jq > /dev/null 2>&1; then
        printf '  SKIP  %s: jq is not installed here\n' "$p"
    else
        search_pack "$p" "$E" "$u" "$us" "$pw" "$ca"
    fi
done

# --- cockroachdb ------------------------------------------------------------
# A CockroachDB node of a cluster in trouble on purpose (a failed backup, a
# paused changefeed), through Vigil, as scripts/run-cockroachdb.sh sets it
# up: VIGIL_IT_CRDB_URL its HTTP port, _USER and _PASSWORD a user with the
# three read-only privileges, _CACERT the cluster's CA.
if [ -z "${VIGIL_IT_CRDB_URL-}" ] || [ -z "${VIGIL_IT_CRDB_PASSWORD-}" ]; then
    printf '  SKIP  cockroachdb: set VIGIL_IT_CRDB_URL and VIGIL_IT_CRDB_PASSWORD (scripts/run-cockroachdb.sh sets them up)\n'
elif ! command -v jq > /dev/null 2>&1; then
    printf '  SKIP  cockroachdb: jq is not installed here\n'
else
    unset COCKROACH_URL COCKROACH_USER COCKROACH_PASSWORD COCKROACH_CACERT
    printf 'cockroachdb: %s as %s\n' "$VIGIL_IT_CRDB_URL" "${VIGIL_IT_CRDB_USER:-vigil}"
    cjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/cockroachdb/pack.config")
    cn=$(printf '%s\n' $cjobs | wc -l | tr -d ' ')
    cjobs_on() { vigil pack list | awk '$1 ~ /^cockroachdb_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    cval() { grep -h " out metric $2 " "$root/logs/jobs/cockroachdb_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    crun() { vigil run "cockroachdb_$1" > "$work/out" 2>&1; echo $?; }
    csaid() {
        local f rid
        f=$(ls "$root/logs/jobs/cockroachdb_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    check 'cockroachdb: off until enabled' "off=$cn" "$(cjobs_on)"
    out=$(vigil pack enable cockroachdb 2>&1)
    check 'cockroachdb: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'cockroachdb: its jobs are on' "on=$cn" "$(cjobs_on)"
    check 'cockroachdb: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:COCKROACH_PASSWORD: not set' && echo yes || echo no)"
    check 'cockroachdb: the password is a secret reference, on the two jobs that log in' 2 "$(grep -c '^secret *= COCKROACH_PASSWORD=secret:COCKROACH_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_CRDB_PASSWORD" | vigil secret set COCKROACH_PASSWORD --stdin > /dev/null
    set_env COCKROACH_URL "$VIGIL_IT_CRDB_URL"
    set_env COCKROACH_CACERT "${VIGIL_IT_CRDB_CACERT-}"
    set_env COCKROACH_USER "${VIGIL_IT_CRDB_USER:-vigil}"
    check 'cockroachdb: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $cjobs; do [ "$(crun "$j")" = 0 ] || failed="$failed $j"; done
    check 'cockroachdb: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/cockroachdb_$j"/*.log | tail -n 4; done
    for j in $cjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/cockroachdb_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'cockroachdb: up and ready' '1 1' "$(cval status up) $(cval status ready)"
    check 'cockroachdb: the cluster, three live' 3 "$(cval cluster live)"
    check 'cockroachdb: the failed backup seen' yes "$([ "$(cval jobs failed)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'cockroachdb: the paused changefeed seen' yes "$([ "$(cval jobs paused)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    printf 'not-the-password' | vigil secret set COCKROACH_PASSWORD --stdin > /dev/null
    check 'cockroachdb: a wrong password fails the run' 2 "$(crun cluster)"
    check 'cockroachdb: and says why' yes "$(csaid cluster 'refused the login (HTTP 401)')"
    printf '%s' "$VIGIL_IT_CRDB_PASSWORD" | vigil secret set COCKROACH_PASSWORD --stdin > /dev/null
    set_env COCKROACH_URL 'http://127.0.0.1:1'
    check 'cockroachdb: a node that does not answer still runs' 0 "$(crun status)"
    check 'cockroachdb: and reads as up 0' 0 "$(cval status up)"
    set_env COCKROACH_URL "$VIGIL_IT_CRDB_URL"
    [ "$(crun cluster)" = 0 ] || true
    check 'cockroachdb: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_CRDB_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- clickhouse -------------------------------------------------------------
# A ClickHouse server in trouble on purpose (inserts refused for too many
# parts, a mutation failing), through Vigil, as scripts/run-clickhouse.sh
# sets it up: VIGIL_IT_CLICKHOUSE_URL its HTTP interface, _USER and
# _PASSWORD its read-only user.
if [ -z "${VIGIL_IT_CLICKHOUSE_URL-}" ] || [ -z "${VIGIL_IT_CLICKHOUSE_PASSWORD-}" ]; then
    printf '  SKIP  clickhouse: set VIGIL_IT_CLICKHOUSE_URL and VIGIL_IT_CLICKHOUSE_PASSWORD (scripts/run-clickhouse.sh sets them up)\n'
elif ! command -v jq > /dev/null 2>&1; then
    printf '  SKIP  clickhouse: jq is not installed here\n'
else
    unset CLICKHOUSE_URL CLICKHOUSE_USER CLICKHOUSE_PASSWORD CLICKHOUSE_CACERT
    printf 'clickhouse: %s as %s\n' "$VIGIL_IT_CLICKHOUSE_URL" "${VIGIL_IT_CLICKHOUSE_USER:-vigil}"
    hjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/clickhouse/pack.config")
    hn=$(printf '%s\n' $hjobs | wc -l | tr -d ' ')
    hjobs_on() { vigil pack list | awk '$1 ~ /^clickhouse_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    hval() { grep -h " out metric $2 " "$root/logs/jobs/clickhouse_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    hrun() { vigil run "clickhouse_$1" > "$work/out" 2>&1; echo $?; }
    hsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/clickhouse_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    check 'clickhouse: off until enabled' "off=$hn" "$(hjobs_on)"
    out=$(vigil pack enable clickhouse 2>&1)
    check 'clickhouse: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'clickhouse: its jobs are on' "on=$hn" "$(hjobs_on)"
    check 'clickhouse: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:CLICKHOUSE_PASSWORD: not set' && echo yes || echo no)"
    check 'clickhouse: the password is a secret reference, on every job' "$hn" "$(grep -c '^secret *= CLICKHOUSE_PASSWORD=secret:CLICKHOUSE_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_CLICKHOUSE_PASSWORD" | vigil secret set CLICKHOUSE_PASSWORD --stdin > /dev/null
    set_env CLICKHOUSE_URL "$VIGIL_IT_CLICKHOUSE_URL"
    set_env CLICKHOUSE_USER "${VIGIL_IT_CLICKHOUSE_USER:-vigil}"
    check 'clickhouse: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $hjobs; do [ "$(hrun "$j")" = 0 ] || failed="$failed $j"; done
    check 'clickhouse: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/clickhouse_$j"/*.log | tail -n 4; done
    for j in $hjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/clickhouse_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'clickhouse: up' 1 "$(hval status up)"
    check 'clickhouse: the inserts refused for too many parts, seen' yes "$([ "$(hval status inserts_rejected_count)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'clickhouse: the failing mutation, seen' yes "$([ "$(hval merges mutations_failing)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    printf 'not-the-password' | vigil secret set CLICKHOUSE_PASSWORD --stdin > /dev/null
    check 'clickhouse: a wrong password fails the run' 2 "$(hrun tables)"
    check 'clickhouse: and says why' yes "$(hsaid tables 'ClickHouse refused the login')"
    printf '%s' "$VIGIL_IT_CLICKHOUSE_PASSWORD" | vigil secret set CLICKHOUSE_PASSWORD --stdin > /dev/null
    set_env CLICKHOUSE_URL 'http://127.0.0.1:1'
    check 'clickhouse: a server that does not answer still runs' 0 "$(hrun status)"
    check 'clickhouse: and reads as up 0' 0 "$(hval status up)"
    set_env CLICKHOUSE_URL "$VIGIL_IT_CLICKHOUSE_URL"
    [ "$(hrun tables)" = 0 ] || true
    check 'clickhouse: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_CLICKHOUSE_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- mongodb ----------------------------------------------------------------
# A MongoDB replica set in trouble on purpose (a query running for
# minutes, a transaction held open), through Vigil, as
# scripts/run-mongodb.sh sets it up: VIGIL_IT_MONGODB_URL its primary,
# _USER and _PASSWORD a user with clusterMonitor, VIGIL_IT_MONGOSH mongosh.
if [ -z "${VIGIL_IT_MONGODB_URL-}" ] || [ -z "${VIGIL_IT_MONGODB_PASSWORD-}" ]; then
    printf '  SKIP  mongodb: set VIGIL_IT_MONGODB_URL and VIGIL_IT_MONGODB_PASSWORD (scripts/run-mongodb.sh sets them up)\n'
elif ! command -v "${VIGIL_IT_MONGOSH:-mongosh}" > /dev/null 2>&1; then
    printf '  SKIP  mongodb: mongosh is not here (VIGIL_IT_MONGOSH names it)\n'
else
    unset MONGODB_URL MONGODB_USER MONGODB_PASSWORD MONGODB_CACERT MONGOSH
    printf 'mongodb: %s as %s\n' "$VIGIL_IT_MONGODB_URL" "${VIGIL_IT_MONGODB_USER:-vigil}"
    gjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/mongodb/pack.config")
    gn=$(printf '%s\n' $gjobs | wc -l | tr -d ' ')
    gjobs_on() { vigil pack list | awk '$1 ~ /^mongodb_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    gval() { grep -h " out metric $2 " "$root/logs/jobs/mongodb_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    grun() { vigil run "mongodb_$1" > "$work/out" 2>&1; echo $?; }
    gsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/mongodb_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    check 'mongodb: off until enabled' "off=$gn" "$(gjobs_on)"
    out=$(vigil pack enable mongodb 2>&1)
    check 'mongodb: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'mongodb: its jobs are on' "on=$gn" "$(gjobs_on)"
    check 'mongodb: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:MONGODB_PASSWORD: not set' && echo yes || echo no)"
    check 'mongodb: the password is a secret reference, on every job' "$gn" "$(grep -c '^secret *= MONGODB_PASSWORD=secret:MONGODB_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_MONGODB_PASSWORD" | vigil secret set MONGODB_PASSWORD --stdin > /dev/null
    set_env MONGODB_URL "$VIGIL_IT_MONGODB_URL"
    set_env MONGODB_USER "${VIGIL_IT_MONGODB_USER:-vigil}"
    set_env MONGOSH "$(command -v "${VIGIL_IT_MONGOSH:-mongosh}")"
    check 'mongodb: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $gjobs; do [ "$(grun "$j")" = 0 ] || failed="$failed $j"; done
    check 'mongodb: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/mongodb_$j"/*.log | tail -n 4; done
    for j in $gjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/mongodb_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'mongodb: up' 1 "$(gval status up)"
    check 'mongodb: the replica set, with a primary' '1 1' "$(gval replication replicated) $(gval replication primary)"
    check 'mongodb: the transaction held open, seen' 1 "$(gval status transactions_open)"
    printf 'not-the-password' | vigil secret set MONGODB_PASSWORD --stdin > /dev/null
    check 'mongodb: a wrong password fails the run' 2 "$(grun databases)"
    check 'mongodb: and says why' yes "$(gsaid databases 'MongoDB refused the login')"
    printf '%s' "$VIGIL_IT_MONGODB_PASSWORD" | vigil secret set MONGODB_PASSWORD --stdin > /dev/null
    set_env MONGODB_URL 'mongodb://127.0.0.1:1'
    check 'mongodb: a server that does not answer still runs' 0 "$(grun status)"
    check 'mongodb: and reads as up 0' 0 "$(gval status up)"
    set_env MONGODB_URL "$VIGIL_IT_MONGODB_URL"
    [ "$(grun databases)" = 0 ] || true
    check 'mongodb: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_MONGODB_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- oracle -----------------------------------------------------------------
# An Oracle database in trouble on purpose (a session blocked, a tablespace
# full), through Vigil, as scripts/run-oracle.sh sets it up:
# VIGIL_IT_ORACLE_HOST, _PORT and _SERVICE its CDB root, _PASSWORD
# C##VIGIL_MONITOR's, VIGIL_IT_ORACLE_SQLPLUS SQL*Plus.
if [ -z "${VIGIL_IT_ORACLE_HOST-}" ] || [ -z "${VIGIL_IT_ORACLE_PASSWORD-}" ] || [ -z "${VIGIL_IT_ORACLE_SERVICE-}" ]; then
    printf '  SKIP  oracle: set VIGIL_IT_ORACLE_HOST, VIGIL_IT_ORACLE_SERVICE and VIGIL_IT_ORACLE_PASSWORD (scripts/run-oracle.sh sets them up)\n'
elif [ ! -x "${VIGIL_IT_ORACLE_SQLPLUS:-$(command -v sqlplus 2> /dev/null)}" ]; then
    printf '  SKIP  oracle: sqlplus is not here (VIGIL_IT_ORACLE_SQLPLUS names it)\n'
else
    unset ORACLE_HOST ORACLE_PORT ORACLE_SERVICE ORACLE_USER ORACLE_PASSWORD ORACLE_SQLPLUS
    printf 'oracle: %s:%s/%s as C##VIGIL_MONITOR\n' "$VIGIL_IT_ORACLE_HOST" "${VIGIL_IT_ORACLE_PORT:-1521}" "$VIGIL_IT_ORACLE_SERVICE"
    ojobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/oracle/pack.config")
    on=$(printf '%s\n' $ojobs | wc -l | tr -d ' ')
    ojobs_on() { vigil pack list | awk '$1 ~ /^oracle_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    oval() { grep -h " out metric $2 " "$root/logs/jobs/oracle_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    orun() { vigil run "oracle_$1" > "$work/out" 2>&1; echo $?; }
    osaid() {
        local f rid
        f=$(ls "$root/logs/jobs/oracle_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    check 'oracle: off until enabled' "off=$on" "$(ojobs_on)"
    out=$(vigil pack enable oracle 2>&1)
    check 'oracle: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'oracle: its jobs are on' "on=$on" "$(ojobs_on)"
    check 'oracle: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:ORACLE_MONITOR_PASSWORD: not set' && echo yes || echo no)"
    check 'oracle: the password is a secret reference, on every job' "$on" "$(grep -c '^secret *= ORACLE_PASSWORD=secret:ORACLE_MONITOR_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_ORACLE_PASSWORD" | vigil secret set ORACLE_MONITOR_PASSWORD --stdin > /dev/null
    set_env ORACLE_HOST "$VIGIL_IT_ORACLE_HOST"
    set_env ORACLE_PORT "${VIGIL_IT_ORACLE_PORT:-1521}"
    set_env ORACLE_SERVICE "$VIGIL_IT_ORACLE_SERVICE"
    # ORACLE_SQLPLUS is not in the pack's env lines: one for each job.
    awk -v sp="${VIGIL_IT_ORACLE_SQLPLUS:-$(command -v sqlplus)}" '{ print } /^env *= ORACLE_HOST=/ { print "env         = ORACLE_SQLPLUS=" sp }' \
        "$root/config/vigil.config" > "$work/vigil.config" && cp "$work/vigil.config" "$root/config/vigil.config"
    check 'oracle: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $ojobs; do [ "$(orun "$j")" = 0 ] || failed="$failed $j"; done
    check 'oracle: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/oracle_$j"/*.log | tail -n 4; done
    for j in $ojobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/oracle_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'oracle: up, open' '1 1' "$(oval status up) $(oval status open)"
    check 'oracle: the blocked session, seen' 1 "$(oval activity blocked)"
    check 'oracle: the alert log, readable' 1 "$(oval alerts readable)"
    printf 'not-the-password' | vigil secret set ORACLE_MONITOR_PASSWORD --stdin > /dev/null
    check 'oracle: a wrong password fails the run' 2 "$(orun memory)"
    check 'oracle: and says why' yes "$(osaid memory 'ORA-01017')"
    printf '%s' "$VIGIL_IT_ORACLE_PASSWORD" | vigil secret set ORACLE_MONITOR_PASSWORD --stdin > /dev/null
    set_env ORACLE_PORT 1
    check 'oracle: a database that does not answer still runs' 0 "$(orun status)"
    check 'oracle: and reads as up 0' 0 "$(oval status up)"
    set_env ORACLE_PORT "${VIGIL_IT_ORACLE_PORT:-1521}"
    [ "$(orun memory)" = 0 ] || true
    check 'oracle: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_ORACLE_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi

# --- zookeeper --------------------------------------------------------------
# ZooKeeper servers, through Vigil, as scripts/run-zookeeper.sh sets them
# up: VIGIL_IT_ZOOKEEPER_SERVERS an ensemble and a server (host:port;...).
if [ -z "${VIGIL_IT_ZOOKEEPER_SERVERS-}" ]; then
    printf '  SKIP  zookeeper: set VIGIL_IT_ZOOKEEPER_SERVERS (scripts/run-zookeeper.sh sets it up)\n'
else
    unset ZOOKEEPER_SERVERS
    printf 'zookeeper: %s\n' "$VIGIL_IT_ZOOKEEPER_SERVERS"
    zn=$(printf '%s' "$VIGIL_IT_ZOOKEEPER_SERVERS" | tr ';' '\n' | grep -c '[^ ]')
    zjobs_on() { vigil pack list | awk '$1 ~ /^zookeeper_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    zval() { grep -h " out metric $2 " "$root/logs/jobs/zookeeper_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    zsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/zookeeper_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    zrun() { vigil run "zookeeper_$1" > "$work/out" 2>&1; echo $?; }
    check 'zookeeper: off until enabled' 'off=1' "$(zjobs_on)"
    out=$(vigil pack enable zookeeper 2>&1)
    check 'zookeeper: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'zookeeper: its job is on' 'on=1' "$(zjobs_on)"
    check 'zookeeper: it says the words to allow' yes "$(printf '%s\n' "$out" | grep -q '4lw.commands.whitelist=mntr,ruok,isro' && echo yes || echo no)"
    set_env ZOOKEEPER_SERVERS "$VIGIL_IT_ZOOKEEPER_SERVERS"
    check 'zookeeper: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    check 'zookeeper: the job runs' 0 "$(zrun status)"
    printf '        status: %s lines\n' "$(grep -h ' out metric ' "$root/logs/jobs/zookeeper_status"/*.log | wc -l | tr -d ' ')"
    check 'zookeeper: every server serving, one leader' "$zn $zn 1" "$(zval status servers) $(zval status servers_serving) $(zval status leaders)"
    # A server that does not answer is a reading, and the run succeeds.
    set_env ZOOKEEPER_SERVERS "$VIGIL_IT_ZOOKEEPER_SERVERS; 127.0.0.1:1"
    check 'zookeeper: a server that does not answer: the run succeeds' 0 "$(zrun status)"
    check 'zookeeper: and it reads as up 0' 0 "$(zval status up 'server=127.0.0.1:1$')"
    set_env ZOOKEEPER_SERVERS "$VIGIL_IT_ZOOKEEPER_SERVERS"
    [ "$(zrun status)" = 0 ] || true
fi

# --- rabbitmq ---------------------------------------------------------------
# RabbitMQ nodes, through Vigil, as scripts/run-rabbitmq.sh sets them up:
# VIGIL_IT_RABBITMQ_TARGETS their Prometheus pages (name=address;...).
if [ -z "${VIGIL_IT_RABBITMQ_TARGETS-}" ]; then
    printf '  SKIP  rabbitmq: set VIGIL_IT_RABBITMQ_TARGETS (scripts/run-rabbitmq.sh sets it up)\n'
else
    unset RABBITMQ_TARGETS RABBITMQ_CACERT
    printf 'rabbitmq: %s\n' "$VIGIL_IT_RABBITMQ_TARGETS"
    rjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/rabbitmq/pack.config")
    rn=$(printf '%s\n' $rjobs | wc -l | tr -d ' ')
    rjobs_on() { vigil pack list | awk '$1 ~ /^rabbitmq_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    rval() { grep -h " out metric $2 " "$root/logs/jobs/rabbitmq_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    rsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/rabbitmq_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    rrun() { vigil run "rabbitmq_$1" > "$work/out" 2>&1; echo $?; }
    check 'rabbitmq: off until enabled' "off=$rn" "$(rjobs_on)"
    out=$(vigil pack enable rabbitmq 2>&1)
    check 'rabbitmq: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check "rabbitmq: it says its VM is the beam pack's" yes "$(printf '%s\n' "$out" | tr '\n' ' ' | tr -s ' ' | grep -q 'the beam pack, not this one' && echo yes || echo no)"
    check 'rabbitmq: its jobs are on' "on=$rn" "$(rjobs_on)"
    set_env RABBITMQ_TARGETS "$VIGIL_IT_RABBITMQ_TARGETS"
    check 'rabbitmq: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    failed=''
    for j in $rjobs; do
        [ "$(rrun "$j")" = 0 ] || failed="$failed $j"
    done
    check 'rabbitmq: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/rabbitmq_$j"/*.log | tail -n 4; done
    for j in $rjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/rabbitmq_$j"/*.log | wc -l | tr -d ' ')"
    done
    for t in $(printf '%s\n' "$VIGIL_IT_RABBITMQ_TARGETS" | tr ';' '\n' | sed -n 's/^ *\([^=]*\)=.*/\1/p'); do
        check "rabbitmq: $t answers" 1 "$(rval status up "node=$t\$")"
    done
    check 'rabbitmq: a queue read' yes "$([ "$(rval queues queues)" -ge 0 ] 2> /dev/null && grep -qh ' out metric messages ' "$root/logs/jobs/rabbitmq_queues"/*.log && echo yes || echo no)"
    # A node that does not answer is a reading; a page that is not
    # RabbitMQ's fails the run and says why.
    set_env RABBITMQ_TARGETS 'gone=http://127.0.0.1:1'
    check 'rabbitmq: a node that does not answer still runs' 0 "$(rrun status)"
    check 'rabbitmq: and reads as up 0' 0 "$(rval status up 'node=gone')"
    first=$(printf '%s' "$VIGIL_IT_RABBITMQ_TARGETS" | cut -d';' -f1 | sed 's/^ *[^=]*=//')
    set_env RABBITMQ_TARGETS "wrong=$first/nothing-here"
    check 'rabbitmq: a page that is not there fails the run' 2 "$(rrun status)"
    check 'rabbitmq: and says why' yes "$(rsaid status 'did not give a page')"
    set_env RABBITMQ_TARGETS "$VIGIL_IT_RABBITMQ_TARGETS"
    [ "$(rrun status)" = 0 ] || true
fi

# --- beam -------------------------------------------------------------------
# Erlang VMs, through Vigil, as scripts/run-beam.sh sets them up:
# VIGIL_IT_BEAM_DIST its nodes (name=node;...), VIGIL_IT_BEAM_COOKIE their
# cookie, VIGIL_IT_BEAM_ERLANG where Erlang is, VIGIL_IT_BEAM_PROMETHEUS
# Prometheus pages (name=url;...), VIGIL_IT_BEAM_DUMPS a folder of crash
# dumps, and VIGIL_IT_BEAM_TROUBLE the node in trouble (trouble.erl: a
# mailbox nobody reads, a cache that never evicts).
if [ -z "${VIGIL_IT_BEAM_DIST-}" ] || [ -z "${VIGIL_IT_BEAM_COOKIE-}" ]; then
    printf '  SKIP  beam: set VIGIL_IT_BEAM_DIST and VIGIL_IT_BEAM_COOKIE (scripts/run-beam.sh sets them up)\n'
else
    # The jobs have their settings and cookie from Vigil: never from this
    # test's own environment.
    unset BEAM_DIST BEAM_COOKIE BEAM_PROMETHEUS BEAM_ERLANG BEAM_EPMD BEAM_CRASH_DUMPS
    printf 'beam: %s; %s\n' "$VIGIL_IT_BEAM_DIST" "${VIGIL_IT_BEAM_PROMETHEUS-}"
    cookie_file_before=$([ -e "$HOME/.erlang.cookie" ] && echo yes || echo no)
    bjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/beam/pack.config")
    bn=$(printf '%s\n' $bjobs | wc -l | tr -d ' ')
    bjobs_on() { vigil pack list | awk '$1 ~ /^beam_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    bval() { grep -h " out metric $2 " "$root/logs/jobs/beam_$1"/*.log 2> /dev/null | grep -- "${3-}" | tail -n 1 | awk '{ print $6 }'; }
    bsaid() {
        local f rid
        f=$(ls "$root/logs/jobs/beam_$1"/*.log | tail -n 1)
        rid=$(tail -n 1 "$f" | awk '{ print $2 }')
        grep " $rid " "$f" | grep -q -- "$2" && echo yes || echo no
    }
    brun() { vigil run "beam_$1" > "$work/out" 2>&1; echo $?; }
    check 'beam: off until enabled' "off=$bn" "$(bjobs_on)"
    out=$(vigil pack enable beam 2>&1)
    check 'beam: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'beam: it warns what the cookie allows' yes "$(printf '%s\n' "$out" | tr '\n' ' ' | tr -s ' ' | grep -q 'WARNING: the cookie lets whoever holds it run anything on the node; this pack only reads' && echo yes || echo no)"
    check 'beam: its jobs are on' "on=$bn" "$(bjobs_on)"
    check 'beam: no secret line until the cookie is asked for' 0 "$(grep -c '^secret *= BEAM_COOKIE=' "$root/config/vigil.config")"
    # The cookie: a secret line on the jobs that read it (those with
    # BEAM_ERLANG), as the pack's page says.
    awk -v s='secret      = BEAM_COOKIE=secret:BEAM_COOKIE' '{ print } /^env *= BEAM_ERLANG=/ { print s }' \
        "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    check 'beam: the cookie is a secret reference, on the five jobs that read it' 5 "$(grep -c '^secret *= BEAM_COOKIE=secret:BEAM_COOKIE' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_BEAM_COOKIE" | vigil secret set BEAM_COOKIE --stdin > /dev/null
    set_env BEAM_DIST "$VIGIL_IT_BEAM_DIST"
    set_env BEAM_ERLANG "${VIGIL_IT_BEAM_ERLANG-}"
    set_env BEAM_PROMETHEUS "${VIGIL_IT_BEAM_PROMETHEUS-}"
    set_env BEAM_CRASH_DUMPS "${VIGIL_IT_BEAM_DUMPS-}"
    check 'beam: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"

    failed=''
    for j in $bjobs; do
        [ "$(brun "$j")" = 0 ] || failed="$failed $j"
    done
    check 'beam: every job runs' '' "$failed"
    for j in $failed; do sed 's/^/        /' "$root/logs/jobs/beam_$j"/*.log | tail -n 4; done
    for j in $bjobs; do
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$root/logs/jobs/beam_$j"/*.log | wc -l | tr -d ' ')"
    done
    check 'beam: process: the VMs are seen' yes "$([ "$(bval process beams)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'beam: epmd answers' 1 "$(bval epmd epmd_up)"
    for t in $(printf '%s\n' "$VIGIL_IT_BEAM_DIST" | tr ';' '\n' | sed -n 's/^ *\([^=]*\)=.*/\1/p'); do
        check "beam: $t answers with the cookie" 1 "$(bval vm up "node=$t source=dist")"
        check "beam: $t says its version" 1 "$(bval vm version "node=$t source=dist")"
    done
    for t in $(printf '%s\n' "${VIGIL_IT_BEAM_PROMETHEUS-}" | tr ';' '\n' | sed -n 's/^ *\([^=]*\)=.*/\1/p'); do
        check "beam: $t answers on Prometheus" 1 "$(bval vm up "node=$t source=prometheus")"
        check "beam: $t's atoms are counted" yes "$([ "$(bval vm atoms "node=$t source=prometheus")" -ge 1000 ] 2> /dev/null && echo yes || echo no)"
    done
    if [ -n "${VIGIL_IT_BEAM_TROUBLE-}" ]; then
        tr_=$VIGIL_IT_BEAM_TROUBLE
        check 'beam: the mailbox nobody reads is the longest' yes "$([ "$(bval processes mailbox "node=$tr_ source=dist process=slow_consumer")" -ge 100 ] 2> /dev/null && echo yes || echo no)"
        check 'beam: and over 1,000 waiting, once it has run a minute' yes "$([ "$(bval processes mailboxes_over_1000 "node=$tr_ ")" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'beam: the cache that never evicts is the largest table' yes "$(grep -h ' out metric table_memory_bytes ' "$root/logs/jobs/beam_tables"/*.log | grep "node=$tr_ " | head -1 | grep -q 'table=leaky_cache owner=trouble:cache/1' && echo yes || echo no)"
        check 'beam: the busy loop is the busiest process' yes "$(grep -h ' out metric process_reductions_count ' "$root/logs/jobs/beam_processes"/*.log | grep "node=$tr_ " | head -1 | grep -q 'process=spinner' && echo yes || echo no)"
        check 'beam: its applications are listed' 1 "$(bval apps app "node=$tr_ source=dist app=kernel ")"
    fi
    if [ -n "${VIGIL_IT_BEAM_DUMPS-}" ]; then
        check 'beam: the crash dumps are found' yes "$([ "$(bval crashdumps dumps)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
        check 'beam: and why the VM died' yes "$(grep -h ' out metric dump 1 ' "$root/logs/jobs/beam_crashdumps"/*.log | grep -q 'slogan=no_more_index_entries_in_atom_tab' && echo yes || echo no)"
    fi
    # A wrong cookie fails the run and says why; a node that is down is a
    # reading.
    printf 'not-the-cookie' | vigil secret set BEAM_COOKIE --stdin > /dev/null
    check 'beam: a wrong cookie fails the run' 2 "$(brun vm)"
    check 'beam: and says the cookie, or the name, is not the node'"'"'s' yes "$(bsaid vm 'is not its cookie, or')"
    printf '%s' "$VIGIL_IT_BEAM_COOKIE" | vigil secret set BEAM_COOKIE --stdin > /dev/null
    set_env BEAM_DIST 'gone=vigil_gone@127.0.0.1'
    check 'beam: a node that is down still runs' 0 "$(brun dist)"
    check 'beam: and reads as up 0' 0 "$(bval dist up 'node=gone ')"
    set_env BEAM_DIST "$VIGIL_IT_BEAM_DIST"
    check 'beam: the cookie is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_BEAM_COOKIE" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
    check 'beam: and Erlang wrote no cookie file into this home' "$cookie_file_before" "$([ -e "$HOME/.erlang.cookie" ] && echo yes || echo no)"
    check 'beam: no home of a run is left behind' 0 "$(ls -d "${TMPDIR:-/tmp}"/vigil-beam.* 2> /dev/null | wc -l | tr -d ' ')"
fi

# --- nginx ------------------------------------------------------------------
if [ -z "${VIGIL_IT_NGINX_URL-}" ]; then
    printf '  SKIP  nginx: set VIGIL_IT_NGINX_URL\n'
else
    printf 'nginx at %s\n' "$VIGIL_IT_NGINX_URL"
    vigil pack enable nginx > "$work/out" 2>&1
    check 'nginx: enabled' 0 "$?"
    set_env NGINX_STATUS_URL "$VIGIL_IT_NGINX_URL"
    # Requests for it to count.
    base=${VIGIL_IT_NGINX_URL%/*}
    for _ in 1 2 3 4 5; do curl -s -o /dev/null "$base/"; done
    vigil run nginx_status > "$work/out" 2>&1
    check 'nginx: status runs' 0 "$?"
    grep -h ' out metric ' "$root/logs/jobs/nginx_status"/*.log | sed 's/^[^ ]* [^ ]* out /        /'
    check 'nginx: up' 1 "$(printed nginx_status up)"
    check 'nginx: requests counted' yes "$([ "$(printed nginx_status requests_count)" -ge 5 ] 2> /dev/null && echo yes || echo no)"
    check 'nginx: connections seen' yes "$([ "$(printed nginx_status active_connections)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'nginx: none dropped' 0 "$(printed nginx_status dropped_count)"
    set_env NGINX_STATUS_URL 'http://127.0.0.1:1/nginx_status'
    vigil run nginx_status > "$work/out" 2>&1
    check 'nginx: a server that is down still runs' 0 "$?"
    check 'nginx: and reads as up 0' 0 "$(printed nginx_status up)"
fi

# --- the web packs: nginx, httpd, caddy, haproxy, phpfpm -------------------
# web_pack <pack> <its first job> <settings> <a setting where nothing answers>:
# the settings are NAME=value, separated by |.
web_pack() {
    local p=$1 first=$2 settings=$3 down=$4 wjobs wn kv j failed=''
    printf '%s: %s\n' "$p" "$settings"
    wjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/$p/pack.config")
    wn=$(printf '%s\n' $wjobs | wc -l | tr -d ' ')
    won() { vigil pack list | awk -v p="$p" 'index($1, p "_") == 1 { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    check "$p: off until enabled" "off=$wn" "$(won)"
    out=$(vigil pack enable "$p" 2>&1)
    check "$p: enabled" 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check "$p: it says CPU and memory are the base pack's" yes "$(printf '%s\n' "$out" | grep -q "the base pack's processes job" && echo yes || echo no)"
    check "$p: its jobs are on" "on=$wn" "$(won)"
    printf '%s\n' "$settings" | tr '|' '\n' > "$work/settings"
    while IFS= read -r kv; do [ -n "$kv" ] && set_env "${kv%%=*}" "${kv#*=}"; done < "$work/settings"
    check "$p: precheck is happy" 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    for j in $wjobs; do
        vigil run "${p}_$j" > "$work/out" 2>&1 || failed="$failed $j"
        printf '        %s: %s lines\n' "$j" "$(grep -h ' out metric ' "$(ls "$root/logs/jobs/${p}_$j"/*.log | tail -n 1)" | wc -l | tr -d ' ')"
    done
    check "$p: every job runs" '' "$failed"
    check "$p: answers" yes "$(grep -h ' out metric up 1' "$root/logs/jobs/${p}_$first"/*.log > /dev/null 2>&1 && echo yes || echo no)"
    set_env "${down%%=*}" "${down#*=}"
    vigil run "${p}_$first" > "$work/out" 2>&1
    check "$p: a server that does not answer still runs" 0 "$?"
    check "$p: and reads as up 0" 0 "$(printed "${p}_$first" up)"
}
for wp in nginx:status httpd:status caddy:status haproxy:info phpfpm:pools; do
    w=${wp%%:*}
    W=$(printf '%s' "$w" | tr '[:lower:]' '[:upper:]')
    eval "ws=\${VIGIL_IT_WEB_$W-}; wd=\${VIGIL_IT_WEB_${W}_DOWN-}"
    if [ -z "$ws" ]; then
        printf '  SKIP  %s: set VIGIL_IT_WEB_%s (scripts/run-web.sh sets it up)\n' "$w" "$W"
    elif [ "$w" = nginx ] && [ -n "${VIGIL_IT_NGINX_URL-}" ]; then
        printf '  SKIP  nginx: tested above, with VIGIL_IT_NGINX_URL\n'
    else
        web_pack "$w" "${wp#*:}" "$ws" "$wd"
    fi
done

# --- the packs that watch a monitoring stack --------------------------------
# Each reads a service's own metrics page: the same checks as the web packs.
# Grafana's datasources job needs a token, kept as a secret, before precheck
# is happy.
for o in $obs_packs; do
    O=$(printf '%s' "$o" | tr '[:lower:]' '[:upper:]')
    eval "os_=\${VIGIL_IT_OBS_$O-}; od=\${VIGIL_IT_OBS_${O}_DOWN-}"
    if [ -z "$os_" ]; then
        printf '  SKIP  %s: set VIGIL_IT_OBS_%s (scripts/run-obs.sh sets it up)\n' "$o" "$O"
    elif [ "$o" = grafana ] && [ -z "${VIGIL_IT_OBS_GRAFANA_TOKEN-}" ]; then
        printf '  SKIP  grafana: set VIGIL_IT_OBS_GRAFANA_TOKEN, a token for its data sources\n'
    elif [ "$o" = grafana ] && ! command -v jq > /dev/null 2>&1; then
        printf '  SKIP  grafana: jq is not installed here\n'
    elif [ "$o" = openbao ] && [ -z "${VIGIL_IT_OBS_OPENBAO_TOKEN-}" ]; then
        printf '  SKIP  openbao: set VIGIL_IT_OBS_OPENBAO_TOKEN, a token that may read sys/metrics\n'
    else
        if [ "$o" = grafana ]; then
            printf '%s' "$VIGIL_IT_OBS_GRAFANA_TOKEN" | vigil secret set GRAFANA_TOKEN --stdin > /dev/null
        fi
        if [ "$o" = openbao ]; then
            printf '%s' "$VIGIL_IT_OBS_OPENBAO_TOKEN" | vigil secret set OPENBAO_TOKEN --stdin > /dev/null
        fi
        web_pack "$o" status "$os_" "$od"
        if [ "$o" = grafana ]; then
            set_env GRAFANA_URL "${os_#*=}"
            vigil run grafana_datasources > "$work/out" 2>&1
            check 'grafana: its data sources are read with the token' '1 yes' "$(printed grafana_datasources login_ok) $([ "$(printed grafana_datasources datasources)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
            check 'grafana: the token is a secret reference, on the job that needs it' 1 "$(grep -c '^secret *= GRAFANA_TOKEN=secret:GRAFANA_TOKEN' "$root/config/vigil.config")"
            check 'grafana: the token is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_OBS_GRAFANA_TOKEN" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
        fi
        if [ "$o" = openbao ]; then
            check 'openbao: the token is a secret reference, on the jobs that need it' 3 "$(grep -c '^secret *= OPENBAO_TOKEN=secret:OPENBAO_TOKEN' "$root/config/vigil.config")"
            check 'openbao: the token is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_OBS_OPENBAO_TOKEN" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
        fi
    fi
done

# --- the container engines --------------------------------------------------
# docker and podman, against the engine of this machine holding the
# containers scripts/run-containers.sh makes: the same checks as the web
# packs, then that the containers are named.
for o in docker podman; do
    O=$(printf '%s' "$o" | tr '[:lower:]' '[:upper:]')
    eval "os_=\${VIGIL_IT_$O-}; od=\${VIGIL_IT_${O}_DOWN-}"
    if [ -z "$os_" ]; then
        printf '  SKIP  %s: set VIGIL_IT_%s (scripts/run-containers.sh %s sets it up)\n' "$o" "$O" "$o"
    elif ! command -v jq > /dev/null 2>&1; then
        printf '  SKIP  %s: jq is not installed here\n' "$o"
    else
        web_pack "$o" status "$os_" "$od"
        set_env "${os_%%=*}" "${os_#*=}"
        vigil run "${o}_containers" > "$work/out" 2>&1
        check "$o: its containers are read, and named" 'yes yes' "$([ "$(printed "${o}_containers" containers)" -ge 1 ] 2> /dev/null && echo yes || echo no) $(grep -h ' out metric running [01] name=' "$root/logs/jobs/${o}_containers"/*.log > /dev/null 2>&1 && echo yes || echo no)"
    fi
done

# --- sqlite -----------------------------------------------------------------
# Databases scripts/run-sqlite.sh made, the last one not there: enabled,
# precheck, both jobs, the check turned on, and what each read.
if [ -z "${VIGIL_IT_SQLITE-}" ]; then
    printf '  SKIP  sqlite: set VIGIL_IT_SQLITE (scripts/run-sqlite.sh sets it up)\n'
else
    printf 'sqlite: %s\n' "$VIGIL_IT_SQLITE"
    sn=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/sqlite/pack.config" | wc -l | tr -d ' ')
    check 'sqlite: off until enabled' "off=$sn" "$(vigil pack list | awk 'index($1, "sqlite_") == 1 { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }')"
    out=$(vigil pack enable sqlite 2>&1)
    check 'sqlite: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'sqlite: it says what it needs: the databases, read access, the check' yes "$(printf '%s\n' "$out" | grep -q 'SQLITE_FILES=' && printf '%s\n' "$out" | grep -q 'read access' && printf '%s\n' "$out" | grep -q 'SQLITE_CHECK=quick' && echo yes || echo no)"
    set_env SQLITE_FILES "$VIGIL_IT_SQLITE"
    check 'sqlite: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run sqlite_status > "$work/out" 2>&1
    check 'sqlite: status runs' 0 "$?"
    sd=$(printf '%s' "$VIGIL_IT_SQLITE" | tr ';' '\n' | grep -c .)
    check 'sqlite: status: every database counted, the one not there missing' "$sd 1" "$(printed sqlite_status databases) $(printed sqlite_status missing)"
    vigil run sqlite_check > "$work/out" 2>&1
    check 'sqlite: the check is off until asked' '0 0' "$? $(printed sqlite_check checked)"
    if command -v sqlite3 > /dev/null 2>&1; then
        set_env SQLITE_CHECK quick
        vigil run sqlite_check > "$work/out" 2>&1
        check 'sqlite: asked, it checks each database there, and finds the damaged one' "0 $((sd - 1)) 1" "$? $(printed sqlite_check checked) $(printed sqlite_check not_ok)"
    else
        printf '  SKIP  sqlite: the check: sqlite3 is not installed here\n'
    fi
fi

# --- tls --------------------------------------------------------------------
# Targets scripts/run-tls.sh serves, some failing a check on purpose:
# enabled, precheck, the job, and what it read.
if [ -z "${VIGIL_IT_TLS-}" ]; then
    printf '  SKIP  tls: set VIGIL_IT_TLS (scripts/run-tls.sh sets it up)\n'
else
    printf 'tls: %s\n' "$VIGIL_IT_TLS"
    check 'tls: off until enabled' off "$(vigil pack list | awk '$1 == "tls_certs" { print $2 }')"
    out=$(vigil pack enable tls 2>&1)
    check 'tls: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'tls: it says what it needs: the targets, a private CA' yes "$(printf '%s\n' "$out" | grep -q 'TLS_TARGETS=' && printf '%s\n' "$out" | grep -q 'TLS_CACERT=' && echo yes || echo no)"
    set_env TLS_TARGETS "$VIGIL_IT_TLS"
    set_env TLS_CACERT "${VIGIL_IT_TLS_CACERT-}"
    set_env TLS_TIMEOUT 5
    check 'tls: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run tls_certs > "$work/out" 2>&1
    check 'tls: certs runs' 0 "$?"
    tn=$(printf '%s\n' $VIGIL_IT_TLS | grep -c .)
    check 'tls: every target counted, those failing a check counted' "$tn ${VIGIL_IT_TLS_FAILED-}" "$(printed tls_certs targets) $(printed tls_certs targets_failed)"
fi

# --- http -------------------------------------------------------------------
# URLs scripts/run-http.sh serves, some down on purpose: enabled, precheck,
# the job, and what it read.
if [ -z "${VIGIL_IT_HTTP-}" ]; then
    printf '  SKIP  http: set VIGIL_IT_HTTP (scripts/run-http.sh sets it up)\n'
else
    check 'http: off until enabled' off "$(vigil pack list | awk '$1 == "http_urls" { print $2 }')"
    out=$(vigil pack enable http 2>&1)
    check 'http: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'http: it says what it needs: the URLs, a private CA' yes "$(printf '%s\n' "$out" | grep -q 'HTTP_TARGETS=' && printf '%s\n' "$out" | grep -q 'HTTP_CACERT=' && echo yes || echo no)"
    set_env HTTP_TARGETS "$VIGIL_IT_HTTP"
    set_env HTTP_CACERT "${VIGIL_IT_HTTP_CACERT-}"
    set_env HTTP_TIMEOUT 5
    check 'http: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run http_urls > "$work/out" 2>&1
    check 'http: urls runs' 0 "$?"
    hn=$(printf '%s\n' $VIGIL_IT_HTTP | grep -c .)
    check 'http: every URL counted, those down counted' "$hn ${VIGIL_IT_HTTP_DOWN-}" "$(printed http_urls targets) $(printed http_urls targets_down)"
fi

# --- tcp --------------------------------------------------------------------
# Ports scripts/run-http.sh serves, some down on purpose.
if [ -z "${VIGIL_IT_TCP-}" ]; then
    printf '  SKIP  tcp: set VIGIL_IT_TCP (scripts/run-http.sh sets it up)\n'
else
    check 'tcp: off until enabled' off "$(vigil pack list | awk '$1 == "tcp_ports" { print $2 }')"
    out=$(vigil pack enable tcp 2>&1)
    check 'tcp: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'tcp: it says what it needs: the ports' yes "$(printf '%s\n' "$out" | grep -q 'TCP_TARGETS=' && echo yes || echo no)"
    set_env TCP_TARGETS "$VIGIL_IT_TCP"
    set_env TCP_TIMEOUT 3
    check 'tcp: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run tcp_ports > "$work/out" 2>&1
    check 'tcp: ports runs' 0 "$?"
    pn=$(printf '%s\n' $VIGIL_IT_TCP | grep -c .)
    check 'tcp: every port counted, those down counted' "$pn ${VIGIL_IT_TCP_DOWN-}" "$(printed tcp_ports targets) $(printed tcp_ports targets_down)"
fi

# --- dns --------------------------------------------------------------------
# Names scripts/run-dns.sh serves, some failing on purpose.
if [ -z "${VIGIL_IT_DNS-}" ]; then
    printf '  SKIP  dns: set VIGIL_IT_DNS (scripts/run-dns.sh sets it up)\n'
else
    check 'dns: off until enabled' off "$(vigil pack list | awk '$1 == "dns_names" { print $2 }')"
    out=$(vigil pack enable dns 2>&1)
    check 'dns: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'dns: it says what it needs: the names' yes "$(printf '%s\n' "$out" | grep -q 'DNS_TARGETS=' && echo yes || echo no)"
    set_env DNS_TARGETS "$VIGIL_IT_DNS"
    set_env DNS_TIMEOUT 3
    set_env DNS_TCP "${VIGIL_IT_DNS_TCP:-0}"
    check 'dns: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run dns_names > "$work/out" 2>&1
    check 'dns: names runs' 0 "$?"
    dn=$(printf '%s\n' $VIGIL_IT_DNS | grep -c .)
    check 'dns: every name counted, those failing counted' "$dn ${VIGIL_IT_DNS_FAILED-}" "$(printed dns_names targets) $(printed dns_names targets_failed)"
fi

# --- ntp --------------------------------------------------------------------
# NTP servers scripts/run-ntp.sh serves, some down on purpose.
if [ -z "${VIGIL_IT_NTP-}" ]; then
    printf '  SKIP  ntp: set VIGIL_IT_NTP (scripts/run-ntp.sh sets it up)\n'
else
    check 'ntp: off until enabled' off "$(vigil pack list | awk '$1 == "ntp_clock" { print $2 }')"
    out=$(vigil pack enable ntp 2>&1)
    check 'ntp: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'ntp: it says what it needs: the servers' yes "$(printf '%s\n' "$out" | grep -q 'NTP_TARGETS=' && echo yes || echo no)"
    set_env NTP_TARGETS "$VIGIL_IT_NTP"
    set_env NTP_TIMEOUT 2
    check 'ntp: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run ntp_clock > "$work/out" 2>&1
    check 'ntp: clock runs' 0 "$?"
    nn=$(printf '%s\n' $VIGIL_IT_NTP | grep -c .)
    check 'ntp: every server counted, those down counted' "$nn ${VIGIL_IT_NTP_DOWN-}" "$(printed ntp_clock targets) $(printed ntp_clock targets_down)"
fi

# --- systemd ----------------------------------------------------------------
# Units of the machine scripts/run-systemd.sh starts, some down on purpose.
if [ -z "${VIGIL_IT_SYSTEMD-}" ]; then
    printf '  SKIP  systemd: set VIGIL_IT_SYSTEMD (scripts/run-systemd.sh runs it in its machine)\n'
else
    check 'systemd: off until enabled' off "$(vigil pack list | awk '$1 == "systemd_units" { print $2 }')"
    out=$(vigil pack enable systemd 2>&1)
    check 'systemd: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'systemd: it says what it needs: the units, and that the base pack counts the failed' yes "$(printf '%s\n' "$out" | grep -q 'SYSTEMD_UNITS=' && printf '%s\n' "$out" | grep -q 'system.services.failed' && echo yes || echo no)"
    set_env SYSTEMD_UNITS "$VIGIL_IT_SYSTEMD"
    check 'systemd: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run systemd_units > "$work/out" 2>&1
    check 'systemd: units runs' 0 "$?"
    sn=$(printf '%s\n' $VIGIL_IT_SYSTEMD | grep -c .)
    check 'systemd: every unit counted, some down' "$sn yes" "$(printed systemd_units units) $(awk -v d="$(printed systemd_units units_down)" 'BEGIN { print (d > 0) ? "yes" : "no" }')"
    if [ -n "${VIGIL_IT_SYSTEMD_FAILED-}" ]; then
        check 'systemd: the failed unit named' yes "$(grep -h ' out metric failed_unit 1 ' "$root"/logs/jobs/systemd_units/*.log | grep -q "unit=$VIGIL_IT_SYSTEMD_FAILED" && echo yes || echo no)"
    fi
fi

# --- sybase -----------------------------------------------------------------
# SAP ASE in trouble on purpose (a session blocked, a log full), through
# Vigil, as scripts/run-sybase.sh sets it up, in its container.
if [ -z "${VIGIL_IT_SYBASE_SERVER-}" ] || [ -z "${VIGIL_IT_SYBASE_PASSWORD-}" ]; then
    printf '  SKIP  sybase: set VIGIL_IT_SYBASE_SERVER and VIGIL_IT_SYBASE_PASSWORD (scripts/run-sybase.sh runs it in its container)\n'
else
    unset SYBASE_SERVER SYBASE_USER SYBASE_PASSWORD SYBASE_ISQL
    yjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/sybase/pack.config")
    yn=$(printf '%s\n' $yjobs | wc -l | tr -d ' ')
    yjobs_on() { vigil pack list | awk '$1 ~ /^sybase_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    check 'sybase: off until enabled' "off=$yn" "$(yjobs_on)"
    out=$(vigil pack enable sybase 2>&1)
    check 'sybase: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'sybase: its jobs are on' "on=$yn" "$(yjobs_on)"
    check 'sybase: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:SYBASE_MONITOR_PASSWORD: not set' && echo yes || echo no)"
    check 'sybase: the password is a secret reference, on every job' "$yn" "$(grep -c '^secret *= SYBASE_PASSWORD=secret:SYBASE_MONITOR_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_SYBASE_PASSWORD" | vigil secret set SYBASE_MONITOR_PASSWORD --stdin > /dev/null
    set_env SYBASE_SERVER "$VIGIL_IT_SYBASE_SERVER"
    # SYBASE_ISQL is not in the pack's env lines: one for each job.
    if [ -n "${VIGIL_IT_SYBASE_ISQL-}" ]; then
        awk -v c="$VIGIL_IT_SYBASE_ISQL" '{ print } /^env *= SYBASE_SERVER=/ { print "env         = SYBASE_ISQL=" c }' \
            "$root/config/vigil.config" > "$work/vigil.config" && cp "$work/vigil.config" "$root/config/vigil.config"
    fi
    check 'sybase: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $yjobs; do vigil run "sybase_$j" > "$work/out" 2>&1 || failed="$failed $j"; done
    check 'sybase: every job runs' '' "$failed"
    check 'sybase: up, by name and version' 1 "$(printed sybase_status up)"
    check 'sybase: a session blocked' yes "$(awk -v b="$(printed sybase_status blocked)" 'BEGIN { print (b > 0) ? "yes" : "no" }')"
    check 'sybase: a database whose log is full' 1 "$(printed sybase_databases log_full db=fill)"
    check 'sybase: the password in no log, no metric, no state file' no "$(grep -rlF -- "$VIGIL_IT_SYBASE_PASSWORD" "$root/logs" "$root/metrics" "$root/state" 2> /dev/null | grep -q . && echo yes || echo no)"
fi

# --- db2 --------------------------------------------------------------------
# IBM Db2 in trouble on purpose (a session waiting for a lock, the log
# full), through Vigil, as scripts/run-db2.sh sets it up, in its client.
if [ -z "${VIGIL_IT_DB2_HOST-}" ] || [ -z "${VIGIL_IT_DB2_PASSWORD-}" ] || [ -z "${VIGIL_IT_DB2_DATABASE-}" ]; then
    printf '  SKIP  db2: set VIGIL_IT_DB2_HOST, VIGIL_IT_DB2_DATABASE and VIGIL_IT_DB2_PASSWORD (scripts/run-db2.sh runs it in its client)\n'
else
    unset DB2_HOST DB2_PORT DB2_DATABASE DB2_USER DB2_PASSWORD DB2_CLIDRIVER
    djobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/db2/pack.config")
    dn=$(printf '%s\n' $djobs | wc -l | tr -d ' ')
    djobs_on() { vigil pack list | awk '$1 ~ /^db2_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    check 'db2: off until enabled' "off=$dn" "$(djobs_on)"
    out=$(vigil pack enable db2 2>&1)
    check 'db2: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'db2: its jobs are on' "on=$dn" "$(djobs_on)"
    check 'db2: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:DB2_MONITOR_PASSWORD: not set' && echo yes || echo no)"
    check 'db2: the password is a secret reference, on every job' "$dn" "$(grep -c '^secret *= DB2_PASSWORD=secret:DB2_MONITOR_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_DB2_PASSWORD" | vigil secret set DB2_MONITOR_PASSWORD --stdin > /dev/null
    set_env DB2_HOST "$VIGIL_IT_DB2_HOST"
    set_env DB2_DATABASE "$VIGIL_IT_DB2_DATABASE"
    # DB2_CLIDRIVER is not in the pack's env lines: one for each job.
    if [ -n "${VIGIL_IT_DB2_CLIDRIVER-}" ]; then
        awk -v c="$VIGIL_IT_DB2_CLIDRIVER" '{ print } /^env *= DB2_HOST=/ { print "env         = DB2_CLIDRIVER=" c }' \
            "$root/config/vigil.config" > "$work/vigil.config" && cp "$work/vigil.config" "$root/config/vigil.config"
    fi
    check 'db2: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $djobs; do vigil run "db2_$j" > "$work/out" 2>&1 || failed="$failed $j"; done
    check 'db2: every job runs' '' "$failed"
    check 'db2: up' 1 "$(printed db2_status up)"
    check 'db2: an application waiting for a lock' yes "$(awk -v b="$(printed db2_status lock_waiting)" 'BEGIN { print (b > 0) ? "yes" : "no" }')"
    check 'db2: the log nearly full' yes "$(awk -v b="$(printed db2_storage log_used_pct)" 'BEGIN { print (b > 80) ? "yes" : "no" }')"
    check 'db2: the password in no log, no metric, no state file' no "$(grep -rlF -- "$VIGIL_IT_DB2_PASSWORD" "$root/logs" "$root/metrics" "$root/state" 2> /dev/null | grep -q . && echo yes || echo no)"
fi

# --- borg -------------------------------------------------------------------
# A BorgBackup repository over SSH, and its folder on this machine, through
# Vigil, as scripts/run-borg.sh sets it up, on its server.
if [ -z "${VIGIL_IT_BORG_REPO-}" ] || [ -z "${VIGIL_IT_BORG_PASSPHRASE-}" ] || [ -z "${VIGIL_IT_BORG_REPO_PATH-}" ]; then
    printf '  SKIP  borg: set VIGIL_IT_BORG_REPO, VIGIL_IT_BORG_PASSPHRASE and VIGIL_IT_BORG_REPO_PATH (scripts/run-borg.sh runs it on its server)\n'
elif ! command -v borg > /dev/null 2>&1; then
    printf '  SKIP  borg: borg is not installed here\n'
else
    unset BORG_REPO BORG_RSH BORG_PASSPHRASE BORG_REPO_PATH BORG_ARCHIVES_GLOB BORG_MONITOR_DIR
    bjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/borg/pack.config")
    bn=$(printf '%s\n' $bjobs | wc -l | tr -d ' ')
    bjobs_on() { vigil pack list | awk '$1 ~ /^borg_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    check 'borg: off until enabled' "off=$bn" "$(bjobs_on)"
    out=$(vigil pack enable borg 2>&1)
    check 'borg: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'borg: its jobs are on' "on=$bn" "$(bjobs_on)"
    check 'borg: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:BORG_PASSPHRASE: not set' && echo yes || echo no)"
    check 'borg: the passphrase is a secret reference, on the jobs that read the repository' 2 "$(grep -c '^secret *= BORG_PASSPHRASE=secret:BORG_PASSPHRASE' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_BORG_PASSPHRASE" | vigil secret set BORG_PASSPHRASE --stdin > /dev/null
    set_env BORG_REPO "$VIGIL_IT_BORG_REPO"
    set_env BORG_RSH "${VIGIL_IT_BORG_RSH-}"
    set_env BORG_REPO_PATH "$VIGIL_IT_BORG_REPO_PATH"
    set_env BORG_MONITOR_DIR "$work/borg-monitor"
    check 'borg: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $bjobs; do vigil run "borg_$j" > "$work/out" 2>&1 || { failed="$failed $j"; sed 's/^/        /' "$work/out"; }; done
    check 'borg: every job runs' '' "$failed"
    check 'borg: the repository answers, its archives listed' 'yes yes' "$([ "$(printed borg_archives up)" = 1 ] && echo yes || echo no) $([ "$(printed borg_archives archives)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'borg: the last archive'"'"'s files read' yes "$([ "$(printed borg_stats last_files)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'borg: its folder read, where it lives' 'yes yes' "$([ "$(printed borg_repository up)" = 1 ] && echo yes || echo no) $([ "$(printed borg_repository disk_bytes)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'borg: the passphrase in no log, no metric, no state file' no "$(grep -rlF -- "$VIGIL_IT_BORG_PASSPHRASE" "$root/logs" "$root/metrics" "$root/state" 2> /dev/null | grep -q . && echo yes || echo no)"
fi

# --- memcached --------------------------------------------------------------
# A Memcached server, through Vigil; with TLS, against the CA given; and a
# port nothing listens on, read as up 0 (scripts/run-memcached.sh).
if [ -z "${VIGIL_IT_MEMCACHED_HOST-}" ]; then
    printf '  SKIP  memcached: set VIGIL_IT_MEMCACHED_HOST (scripts/run-memcached.sh starts its servers)\n'
else
    unset MEMCACHED_HOST MEMCACHED_PORT MEMCACHED_TLS MEMCACHED_CACERT
    mjobs_on() { vigil pack list | awk '$1 ~ /^memcached_/ { print $2 }' | tr '\n' ' ' | sed 's/ $//'; }
    # The jobs' TLS lines: MEMCACHED_TLS=$1 and MEMCACHED_CACERT=$2, each left
    # out when empty, as an operator adds them under MEMCACHED_PORT.
    mc_tls_env() {
        awk -v tls="$1" -v ca="$2" '
            /^env *= MEMCACHED_(TLS|CACERT)=/ { next }
            { print }
            /^env *= MEMCACHED_PORT=/ {
                if (tls != "") print "env         = MEMCACHED_TLS=" tls
                if (ca != "") print "env         = MEMCACHED_CACERT=" ca
            }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    }
    printf 'memcached at %s:%s\n' "$VIGIL_IT_MEMCACHED_HOST" "${VIGIL_IT_MEMCACHED_PORT:-11211}"
    check 'memcached: off until enabled' 'off off' "$(mjobs_on)"
    out=$(vigil pack enable memcached 2>&1)
    check 'memcached: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'memcached: its jobs are on' 'on on' "$(mjobs_on)"
    set_env MEMCACHED_HOST "$VIGIL_IT_MEMCACHED_HOST"
    set_env MEMCACHED_PORT "${VIGIL_IT_MEMCACHED_PORT:-11211}"
    check 'memcached: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in status memory; do vigil run "memcached_$j" > "$work/out" 2>&1 || { failed="$failed $j"; sed 's/^/        /' "$work/out"; }; done
    check 'memcached: every job runs' '' "$failed"
    check 'memcached: up, its gets counted, its limit read' 'yes yes yes' "$([ "$(printed memcached_status up)" = 1 ] && echo yes || echo no) $([ "$(printed memcached_status gets_count)" -ge 1 ] 2> /dev/null && echo yes || echo no) $([ "$(printed memcached_memory max_bytes)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    if [ -n "${VIGIL_IT_MEMCACHED_TLS_HOST-}" ]; then
        set_env MEMCACHED_HOST "$VIGIL_IT_MEMCACHED_TLS_HOST"
        set_env MEMCACHED_PORT "$VIGIL_IT_MEMCACHED_TLS_PORT"
        mc_tls_env 1 "${VIGIL_IT_MEMCACHED_CACERT-}"
        vigil run memcached_status > "$work/out" 2>&1
        check 'memcached, TLS: runs, and reads it up' '0 1' "$? $(printed memcached_status up)"
        vigil run memcached_memory > "$work/out" 2>&1
        check 'memcached, TLS: memory runs' 0 "$?"
        mc_tls_env '' ''
    fi
    if [ -n "${VIGIL_IT_MEMCACHED_DOWN_PORT-}" ]; then
        set_env MEMCACHED_HOST "$VIGIL_IT_MEMCACHED_HOST"
        set_env MEMCACHED_PORT "$VIGIL_IT_MEMCACHED_DOWN_PORT"
        vigil run memcached_status > "$work/out" 2>&1
        check 'memcached, nothing listening: the run succeeds, up 0' '0 0' "$? $(printed memcached_status up)"
    fi
fi

# --- restic -----------------------------------------------------------------
# A restic repository on a REST server, through Vigil, its login added as an
# operator adds it, as scripts/run-restic.sh sets it up, in its client.
if [ -z "${VIGIL_IT_RESTIC_REPOSITORY-}" ] || [ -z "${VIGIL_IT_RESTIC_PASSWORD-}" ]; then
    printf '  SKIP  restic: set VIGIL_IT_RESTIC_REPOSITORY and VIGIL_IT_RESTIC_PASSWORD (scripts/run-restic.sh runs it in its client)\n'
elif ! command -v restic > /dev/null 2>&1; then
    printf '  SKIP  restic: restic is not installed here\n'
else
    unset RESTIC_REPOSITORY RESTIC_PASSWORD RESTIC_REST_USERNAME RESTIC_REST_PASSWORD RESTIC_BIN
    tjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/restic/pack.config")
    tn=$(printf '%s\n' $tjobs | wc -l | tr -d ' ')
    tjobs_on() { vigil pack list | awk '$1 ~ /^restic_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    check 'restic: off until enabled' "off=$tn" "$(tjobs_on)"
    out=$(vigil pack enable restic 2>&1)
    check 'restic: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'restic: its jobs are on' "on=$tn" "$(tjobs_on)"
    check 'restic: it names the secret it needs, not set' yes "$(printf '%s\n' "$out" | grep -q 'needs secret:RESTIC_PASSWORD: not set' && echo yes || echo no)"
    check 'restic: the password is a secret reference, on every job' "$tn" "$(grep -c '^secret *= RESTIC_PASSWORD=secret:RESTIC_PASSWORD' "$root/config/vigil.config")"
    printf '%s' "$VIGIL_IT_RESTIC_PASSWORD" | vigil secret set RESTIC_PASSWORD --stdin > /dev/null
    set_env RESTIC_REPOSITORY "$VIGIL_IT_RESTIC_REPOSITORY"
    # A REST server's login, under each job's RESTIC_REPOSITORY: its user in
    # an env line, its password a secret, as packs/restic/README.md says.
    if [ -n "${VIGIL_IT_RESTIC_REST_USERNAME-}" ]; then
        printf '%s' "$VIGIL_IT_RESTIC_REST_PASSWORD" | vigil secret set RESTIC_REST_PASSWORD --stdin > /dev/null
        awk -v u="$VIGIL_IT_RESTIC_REST_USERNAME" '{ print } /^env *= RESTIC_REPOSITORY=/ { print "env         = RESTIC_REST_USERNAME=" u; print "secret      = RESTIC_REST_PASSWORD=secret:RESTIC_REST_PASSWORD" }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    fi
    check 'restic: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $tjobs; do vigil run "restic_$j" > "$work/out" 2>&1 || { failed="$failed $j"; sed 's/^/        /' "$work/out"; }; done
    check 'restic: every job runs' '' "$failed"
    check 'restic: the repository answers, its snapshots listed, its size read' 'yes yes yes' "$([ "$(printed restic_snapshots up)" = 1 ] && echo yes || echo no) $([ "$(printed restic_snapshots snapshots)" -ge 1 ] 2> /dev/null && echo yes || echo no) $([ "$(printed restic_stats stored_bytes)" -ge 1 ] 2> /dev/null && echo yes || echo no)"
    check 'restic: its locks read' yes "$([ -n "$(printed restic_locks locks)" ] && echo yes || echo no)"
    check 'restic: the passwords in no log, no metric, no state file' no "$(grep -rlF -e "$VIGIL_IT_RESTIC_PASSWORD" ${VIGIL_IT_RESTIC_REST_PASSWORD:+-e "$VIGIL_IT_RESTIC_REST_PASSWORD"} "$root/logs" "$root/metrics" "$root/state" 2> /dev/null | grep -q . && echo yes || echo no)"
fi

# --- ibmmq ------------------------------------------------------------------
# An IBM MQ queue manager through Vigil: in bindings, as scripts/run-ibmmq.sh
# sets it up in QM1's container, or as a client (VIGIL_IT_IBMMQ_SERVER, its
# MQSERVER, with _USER and _PASSWORD), its lines added as an operator adds
# them; and a queue manager made and not started, read as up 0.
if [ -z "${VIGIL_IT_IBMMQ_QMGR-}" ]; then
    printf '  SKIP  ibmmq: set VIGIL_IT_IBMMQ_QMGR (scripts/run-ibmmq.sh runs it in QM1'"'"'s container)\n'
elif ! command -v runmqsc > /dev/null 2>&1 && [ ! -x "${MQ_INSTALLATION_PATH:-/opt/mqm}/bin/runmqsc" ]; then
    printf '  SKIP  ibmmq: runmqsc is not installed here\n'
else
    unset MQ_QMGR MQ_QUEUES MQSERVER MQCHLLIB MQCCDTURL MQ_USER MQ_PASSWORD
    mqjobs=$(sed -n 's/^\[job\.\(.*\)\]$/\1/p' "$repo/packs/ibmmq/pack.config")
    mqn=$(printf '%s\n' $mqjobs | wc -l | tr -d ' ')
    mqjobs_on() { vigil pack list | awk '$1 ~ /^ibmmq_/ { print $2 }' | sort | uniq -c | awk '{ print $2 "=" $1 }' | tr '\n' ' ' | sed 's/ $//'; }
    printf 'ibmmq: %s%s\n' "$VIGIL_IT_IBMMQ_QMGR" "${VIGIL_IT_IBMMQ_SERVER:+, a client through $VIGIL_IT_IBMMQ_SERVER}"
    check 'ibmmq: off until enabled' "off=$mqn" "$(mqjobs_on)"
    out=$(vigil pack enable ibmmq 2>&1)
    check 'ibmmq: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'ibmmq: its jobs are on' "on=$mqn" "$(mqjobs_on)"
    set_env MQ_QMGR "$VIGIL_IT_IBMMQ_QMGR"
    # As a client: MQSERVER and MQ_USER in env lines, the password a secret,
    # under each job's MQ_QMGR, as packs/ibmmq/README.md says.
    if [ -n "${VIGIL_IT_IBMMQ_SERVER-}" ]; then
        printf '%s' "$VIGIL_IT_IBMMQ_PASSWORD" | vigil secret set MQ_PASSWORD --stdin > /dev/null
        awk -v s="$VIGIL_IT_IBMMQ_SERVER" -v u="$VIGIL_IT_IBMMQ_USER" '{ print } /^env *= MQ_QMGR=/ { print "env         = MQSERVER=" s; print "env         = MQ_USER=" u; print "secret      = MQ_PASSWORD=secret:MQ_PASSWORD" }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    fi
    [ -n "${VIGIL_IT_IBMMQ_PATH-}" ] && awk -v p="$VIGIL_IT_IBMMQ_PATH" '{ print } /^env *= MQ_QMGR=/ { print "env         = MQ_INSTALLATION_PATH=" p }' "$root/config/vigil.config" > "$work/cfg" && cat "$work/cfg" > "$root/config/vigil.config"
    check 'ibmmq: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    [ "$(grep -c FAIL "$work/precheck")" -eq 0 ] || sed 's/^/        /' "$work/precheck"
    failed=''
    for j in $mqjobs; do vigil run "ibmmq_$j" > "$work/out" 2>&1 || { failed="$failed $j"; sed 's/^/        /' "$work/out"; }; done
    check 'ibmmq: every job runs' '' "$failed"
    check 'ibmmq: the queue manager up, its command server running' '1 1' "$(printed ibmmq_status up) $(printed ibmmq_status command_server)"
    check 'ibmmq: its queues and channels read' 'yes yes' "$([ "$(printed ibmmq_queues queues)" -ge 1 ] 2> /dev/null && echo yes || echo no) $([ -n "$(printed ibmmq_channels channels)" ] && echo yes || echo no)"
    if [ -n "${VIGIL_IT_IBMMQ_PASSWORD-}" ]; then
        check 'ibmmq: the password in no log, no metric, no state file' no "$(grep -rlF -- "$VIGIL_IT_IBMMQ_PASSWORD" "$root/logs" "$root/metrics" "$root/state" 2> /dev/null | grep -q . && echo yes || echo no)"
    fi
    if [ -n "${VIGIL_IT_IBMMQ_DOWN_QMGR-}" ]; then
        set_env MQ_QMGR "$VIGIL_IT_IBMMQ_DOWN_QMGR"
        vigil run ibmmq_status > "$work/out" 2>&1
        check 'ibmmq: a queue manager not running: the run succeeds, up 0' '0 0' "$? $(printed ibmmq_status up)"
    fi
fi

# --- wireguard --------------------------------------------------------------
# Where WireGuard runs and this account has the pack's sudoers rule (the hub
# of scripts/run-wireguard.sh): enabled, precheck, the job, what it read.
if [ "${VIGIL_IT_WIREGUARD-}" != 1 ]; then
    printf '  SKIP  wireguard: set VIGIL_IT_WIREGUARD (scripts/run-wireguard.sh runs it in its hub)\n'
else
    check 'wireguard: off until enabled' off "$(vigil pack list | awk '$1 == "wireguard_peers" { print $2 }')"
    out=$(vigil pack enable wireguard 2>&1)
    check 'wireguard: enabled' 0 "$?"
    printf '%s\n' "$out" | sed 's/^/        /'
    check 'wireguard: it says what it needs: the sudoers rule, and that it reads no key' yes "$(printf '%s\n' "$out" | grep -q 'NOPASSWD: /usr/bin/wg show interfaces' && printf '%s\n' "$out" | grep -q 'none of which prints a key' && echo yes || echo no)"
    check 'wireguard: precheck is happy' 0 "$(vigil precheck > "$work/precheck" 2>&1; echo $?)"
    vigil run wireguard_peers > "$work/out" 2>&1
    check 'wireguard: peers runs' 0 "$?"
    check 'wireguard: its interfaces and peers read' 'yes yes' "$(awk -v v="$(printed wireguard_peers interfaces)" 'BEGIN { print (v >= 1) ? "yes" : "no" }') $(awk -v v="$(printed wireguard_peers peers)" 'BEGIN { print (v >= 1) ? "yes" : "no" }')"
fi

# What ran reaches the backend.
vigil supervise --once > /dev/null 2>&1
sleep 3
vigil supervise --once > /dev/null 2>&1
if [ "${VIGIL_IT_WIREGUARD-}" = 1 ]; then
    for _ in $(seq 1 20); do grep -q '^wireguard_handshake_seconds{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'wireguard: metrics reach the backend, each peer by its public key' yes "$(grep -q '^wireguard_peers{' "$root/metrics/vigil.prom" && grep -q '^wireguard_handshake_seconds{.*peer=' "$root/metrics/vigil.prom" && echo yes || echo no)"
    if [ -n "${VIGIL_IT_WIREGUARD_SECRETS-}" ]; then
        check 'wireguard: no key, private or preshared, anywhere Vigil wrote' '' "$(grep -rlF -f "$VIGIL_IT_WIREGUARD_SECRETS" "$root" 2> /dev/null)"
    fi
fi
if [ -n "${VIGIL_IT_HTTP-}" ]; then
    for _ in $(seq 1 20); do grep -q '^http_status_code{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'http: metrics reach the backend, each URL by name' yes "$(grep -q '^http_targets{' "$root/metrics/vigil.prom" && grep -q '^http_up{.*target=' "$root/metrics/vigil.prom" && echo yes || echo no)"
    if [ -n "${VIGIL_IT_HTTP_SECRETS-}" ]; then
        check 'http: no password or token from a URL anywhere Vigil wrote (but the configuration it was given, and its copy)' '' "$(for x in $VIGIL_IT_HTTP_SECRETS; do grep -rlF --exclude=config.valid -- "$x" "$root/logs" "$root/state" "$root/spool" "$root/metrics" 2> /dev/null; done)"
    fi
fi
if [ -n "${VIGIL_IT_TCP-}" ]; then
    for _ in $(seq 1 20); do grep -q '^tcp_up{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'tcp: metrics reach the backend, each port by name' yes "$(grep -q '^tcp_targets{' "$root/metrics/vigil.prom" && grep -q '^tcp_up{.*target=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_DNS-}" ]; then
    for _ in $(seq 1 20); do grep -q '^dns_up{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'dns: metrics reach the backend, each name by target' yes "$(grep -q '^dns_targets{' "$root/metrics/vigil.prom" && grep -q '^dns_up{.*target=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_NTP-}" ]; then
    for _ in $(seq 1 20); do grep -q '^ntp_offset_ms{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'ntp: metrics reach the backend, each server by target' yes "$(grep -q '^ntp_max_offset_ms{' "$root/metrics/vigil.prom" && grep -q '^ntp_offset_ms{.*target=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_DB2_HOST-}" ] && [ -n "${VIGIL_IT_DB2_PASSWORD-}" ] && [ -n "${VIGIL_IT_DB2_DATABASE-}" ]; then
    for _ in $(seq 1 20); do grep -q '^db2_storage_tablespace_normal{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'db2: metrics reach the backend, each tablespace by name' yes "$(grep -q '^db2_up{' "$root/metrics/vigil.prom" && grep -q '^db2_storage_tablespace_normal{.*tablespace=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_SYBASE_SERVER-}" ] && [ -n "${VIGIL_IT_SYBASE_PASSWORD-}" ]; then
    for _ in $(seq 1 20); do grep -q '^sybase_database_log_full{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'sybase: metrics reach the backend, each database by name' yes "$(grep -q '^sybase_up{' "$root/metrics/vigil.prom" && grep -q '^sybase_database_log_full{.*db=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_SYSTEMD-}" ]; then
    for _ in $(seq 1 20); do grep -q '^systemd_up{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'systemd: metrics reach the backend, each unit by name, the failed ones too' yes "$(grep -q '^systemd_units{' "$root/metrics/vigil.prom" && grep -q '^systemd_up{.*unit=' "$root/metrics/vigil.prom" && grep -q '^systemd_failed_unit{.*unit=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_TLS-}" ]; then
    for _ in $(seq 1 20); do grep -q '^tls_cert_expires_days{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'tls: metrics reach the backend, each target by name' yes "$(grep -q '^tls_targets{' "$root/metrics/vigil.prom" && grep -q '^tls_cert_expires_days{.*target=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_PG_HOST-}" ] && [ -n "${VIGIL_IT_PG_PASSWORD-}" ] && command -v psql > /dev/null 2>&1; then
    check 'postgres: metrics reach the backend' yes "$(grep -q '^postgres_connections{' "$root/metrics/vigil.prom" && echo yes || echo no)"
    check 'postgres: the 1.2.0 jobs reach it too' yes "$(grep -q '^postgres_activity_blocked{' "$root/metrics/vigil.prom" && grep -q '^postgres_wraparound_xid_pct{.*database="postgres"' "$root/metrics/vigil.prom" && echo yes || echo no)"
    check 'postgres: sizes reach the backend' yes "$(grep -q '^postgres_database_size_bytes{.*database="postgres"' "$root/metrics/vigil.prom" && echo yes || echo no)"
    check 'postgres: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_PG_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi
if [ -n "${VIGIL_IT_MYSQL_HOST-}" ] && [ -n "${VIGIL_IT_MYSQL_PASSWORD-}" ] && { command -v mysql || command -v mariadb; } > /dev/null 2>&1; then
    check 'mysql: metrics reach the backend' yes "$(grep -q '^mysql_connections{' "$root/metrics/vigil.prom" && grep -q '^mysql_activity_waiting{' "$root/metrics/vigil.prom" && echo yes || echo no)"
    check 'mysql: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_MYSQL_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi
if [ -n "${VIGIL_IT_REDIS_HOST-}" ] && [ -n "${VIGIL_IT_REDIS_PASSWORD-}" ] && { command -v redis-cli || command -v valkey-cli; } > /dev/null 2>&1; then
    check 'redis: metrics reach the backend' yes "$(grep -q '^redis_up{' "$root/metrics/vigil.prom" && grep -q '^redis_memory_used_bytes{' "$root/metrics/vigil.prom" && grep -q '^redis_keyspace_keys{.*db="db0"' "$root/metrics/vigil.prom" && echo yes || echo no)"
    check 'redis: the password is written nowhere' '' "$(grep -rlF -- "$VIGIL_IT_REDIS_PASSWORD" "$root/logs" "$root/state" "$root/spool" "$root/metrics" "$root/config/vigil.config" 2> /dev/null)"
fi
if [ -n "${VIGIL_IT_KAFKA_BOOTSTRAP-}" ] && [ -n "${VIGIL_IT_KAFKA_PASSWORD-}" ] && [ -n "${VIGIL_IT_KAFKA_HOME-}" ]; then
    check 'kafka: metrics reach the backend' yes "$(grep -q '^kafka_up{' "$root/metrics/vigil.prom" && grep -q '^kafka_consumer_total_lag{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_JVM_TARGETS-}" ] && [ -n "${VIGIL_IT_JVM_PASSWORD-}" ]; then
    # Forty-one jobs for eight JVMs are a lot of events: the sender may still be
    # merging them, in the background.
    for _ in $(seq 1 40); do grep -q '^jvm_deadlocks_deadlocked{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'jvm: metrics reach the backend' yes "$(grep -q '^jvm_heap_used_bytes{' "$root/metrics/vigil.prom" && grep -q '^jvm_deadlocks_deadlocked{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_PROBE_PACK-}" ] && [ -n "${VIGIL_IT_PROBE_EXPECT-}" ]; then
    for _ in $(seq 1 20); do grep -q "^${VIGIL_IT_PROBE_EXPECT}{" "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check "$VIGIL_IT_PROBE_PACK: metrics reach the backend" yes "$(grep -q "^${VIGIL_IT_PROBE_EXPECT}{" "$root/metrics/vigil.prom" && grep -q "^${VIGIL_IT_PROBE_PACK}_jmx_up{" "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_BEAM_DIST-}" ] && [ -n "${VIGIL_IT_BEAM_COOKIE-}" ]; then
    for _ in $(seq 1 20); do grep -q '^beam_vm_up{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'beam: metrics reach the backend' yes "$(grep -q '^beam_vm_up{' "$root/metrics/vigil.prom" && grep -q '^beam_processes_mailbox_messages{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_RABBITMQ_TARGETS-}" ]; then
    for _ in $(seq 1 20); do grep -q '^rabbitmq_queues_messages{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'rabbitmq: metrics reach the backend' yes "$(grep -q '^rabbitmq_up{' "$root/metrics/vigil.prom" && grep -q '^rabbitmq_queues_messages{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_JENKINS_URL-}" ] && [ -n "${VIGIL_IT_JENKINS_TOKEN-}" ] && command -v jq > /dev/null 2>&1; then
    for _ in $(seq 1 20); do grep -q '^jenkins_jobs_failing{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'jenkins: metrics reach the backend' yes "$(grep -q '^jenkins_up{' "$root/metrics/vigil.prom" && grep -q '^jenkins_jobs_failing{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
for s in elasticsearch:ES opensearch:OS; do
    p=${s%%:*} k=${s#*:}
    eval "u=\${VIGIL_IT_${k}_URL-} pw=\${VIGIL_IT_${k}_PASSWORD-}"
    if [ -n "$u" ] && [ -n "$pw" ] && command -v jq > /dev/null 2>&1; then
        for _ in $(seq 1 20); do grep -q "^${p}_shards_unassigned{" "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
        check "$p: metrics reach the backend" yes "$(grep -q "^${p}_up{" "$root/metrics/vigil.prom" && grep -q "^${p}_shards_unassigned{" "$root/metrics/vigil.prom" && echo yes || echo no)"
    fi
done
if [ -n "${VIGIL_IT_NGINX_URL-}" ]; then
    check 'nginx: metrics reach the backend' yes "$(grep -q '^nginx_requests_count{' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
# The web packs: each job's metrics, under its own name.
for wp in nginx:nginx_up:nginx_server_workers httpd:httpd_up:httpd_log_requests caddy:caddy_up:caddy_upstreams_upstreams \
          haproxy:haproxy_up:haproxy_servers_state phpfpm:phpfpm_up:phpfpm_listen_queue; do
    w=${wp%%:*} r=${wp#*:}
    W=$(printf '%s' "$w" | tr '[:lower:]' '[:upper:]')
    eval "ws=\${VIGIL_IT_WEB_$W-}"
    [ -n "$ws" ] || continue
    [ "$w" = nginx ] && [ -n "${VIGIL_IT_NGINX_URL-}" ] && continue
    check "$w: metrics reach the backend" yes "$(grep -q "^${r%%:*}{" "$root/metrics/vigil.prom" && grep -q "^${r#*:}{" "$root/metrics/vigil.prom" && echo yes || echo no)"
done
# The packs that watch a monitoring stack: each pack's first reading.
for o in $obs_packs; do
    O=$(printf '%s' "$o" | tr '[:lower:]' '[:upper:]')
    eval "os_=\${VIGIL_IT_OBS_$O-}"
    [ -n "$os_" ] || continue
    [ "$o" = grafana ] && [ -z "${VIGIL_IT_OBS_GRAFANA_TOKEN-}" ] && continue
    for _ in $(seq 1 20); do grep -q "^${o}_up{" "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check "$o: metrics reach the backend" yes "$(grep -q "^${o}_up{" "$root/metrics/vigil.prom" && echo yes || echo no)"
done
# The container engines: each pack's first reading, and a container's.
for o in docker podman; do
    O=$(printf '%s' "$o" | tr '[:lower:]' '[:upper:]')
    eval "os_=\${VIGIL_IT_$O-}"
    [ -n "$os_" ] || continue
    command -v jq > /dev/null 2>&1 || continue
    for _ in $(seq 1 20); do grep -q "^${o}_containers_running{" "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check "$o: metrics reach the backend, each container's too" 'yes yes' "$(grep -q "^${o}_up{" "$root/metrics/vigil.prom" && echo yes || echo no) $(grep -q "^${o}_containers_running{.*name=" "$root/metrics/vigil.prom" && echo yes || echo no)"
done

if [ -n "${VIGIL_IT_CLICKHOUSE_URL-}" ] && [ -n "${VIGIL_IT_CLICKHOUSE_PASSWORD-}" ] && command -v jq > /dev/null 2>&1; then
    for _ in $(seq 1 20); do grep -q '^clickhouse_tables_table_parts{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'clickhouse: metrics reach the backend, each table by its name' 'yes yes' "$(grep -q '^clickhouse_up{' "$root/metrics/vigil.prom" && echo yes || echo no) $(grep -q '^clickhouse_tables_table_parts{.*table=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_MONGODB_URL-}" ] && [ -n "${VIGIL_IT_MONGODB_PASSWORD-}" ] && command -v "${VIGIL_IT_MONGOSH:-mongosh}" > /dev/null 2>&1; then
    for _ in $(seq 1 20); do grep -q '^mongodb_databases_db_size_bytes{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'mongodb: metrics reach the backend, each database by its name' 'yes yes' "$(grep -q '^mongodb_up{' "$root/metrics/vigil.prom" && echo yes || echo no) $(grep -q '^mongodb_databases_db_size_bytes{.*db=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_ZOOKEEPER_SERVERS-}" ]; then
    for _ in $(seq 1 20); do grep -q '^zookeeper_up{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'zookeeper: metrics reach the backend, each server by its address' 'yes yes' "$(grep -q '^zookeeper_leaders{' "$root/metrics/vigil.prom" && echo yes || echo no) $(grep -q '^zookeeper_up{.*server=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
if [ -n "${VIGIL_IT_SQLITE-}" ]; then
    for _ in $(seq 1 20); do grep -q '^sqlite_size_bytes{' "$root/metrics/vigil.prom" 2> /dev/null && break; sleep 3; vigil supervise --once > /dev/null 2>&1; done
    check 'sqlite: metrics reach the backend, each database by its path' 'yes yes' "$(grep -q '^sqlite_databases{' "$root/metrics/vigil.prom" && echo yes || echo no) $(grep -q '^sqlite_size_bytes{.*db=' "$root/metrics/vigil.prom" && echo yes || echo no)"
fi
printf '%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
