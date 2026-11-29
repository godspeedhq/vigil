# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
"""The influxdb pack's jobs (tools/obs/DESIGN.md): InfluxDB 1, 2 and 3.

InfluxDB 2 and 3 say what they count at /metrics, in Prometheus' text
format, under names of their own: a job's table reads both, and a reading
that has a name in each is the sum of the two, of which a server has one.
InfluxDB 1's /metrics has only its process; it says what it counts at
/debug/vars, in JSON, one entry a line. Each job reads that first, with the
code V1 writes below, and stops there when it is answered; else it goes on
to /metrics."""
from jobs import job, page, table, code

PACK = dict(
    P='InfluxDB', E='INFLUXDB', url='http://localhost:8086', version='1.0.0',
    description='InfluxDB 1, 2 and 3: up, healthy and ready, its version; points written, failed and dropped '
                '(outside retention, past a series limit), requests refused; queries and those that failed; series, '
                'shards, disk, the WAL and cache, compactions that failed; tasks and continuous queries that failed, '
                'subscriptions that cannot deliver',
    works='InfluxDB OSS 1.8 and later, InfluxDB OSS 2.x, InfluxDB 3 Core and Enterprise (tested: 1.11.8, 2.10.1, '
          '3 Core 3.12.3)',
    head=['influxdb - an InfluxDB 1, 2 or 3 server, from what it says about itself:',
          'is it up, healthy and ready, are its writes kept or dropped, do its',
          'queries fail, how many series has it, and do its tasks and continuous',
          'queries run.'],
    needs=['its address, where it is not http://localhost:8086 (InfluxDB 3 listens on 8181): env = INFLUXDB_URL=... '
           'on each job (https, and INFLUXDB_CACERT when its CA is not one the system trusts)',
           'InfluxDB 3: a token (secret = INFLUXDB_TOKEN=secret:INFLUXDB_TOKEN), as every page of it asks one, unless '
           'it is started with --disable-authz health,ping,metrics (packs/influxdb/README.md says which to choose); '
           'InfluxDB 1 and 2 need none: their health and metrics pages answer anyone',
           "on each server: each reports itself; for its CPU and memory: the base pack's processes job"])

READS = ("Reads @E@_URL (default @URL@): InfluxDB 1's /debug/vars, or InfluxDB 2's and 3's /metrics, with "
         "@E@_TOKEN when it is set.")


# ---------------------------------------------------------------------------
# InfluxDB 1: /debug/vars. One entry a line:
#   "httpd::8086": {"name":"httpd","tags":{...},"values":{"req":21,...}},
# A reading is written as one of:
#   f <key> <field>     the field's sum over the entries whose key is <key>
#                       (exact) or starts with it (<key> ends with *)
#   m <key> <field>     its largest
#   n <key>             how many entries
#   add|sub <a> <b>     of two readings above
#   div <a> <b> <k>     k*a/b, 0 when b is 0
# A name starting with _ is worked out and not printed.

def _awk_key(k):
    return '"\\"%s"' % (k[:-1] if k.endswith('*') else k + '\\":')


def _v1_sh(rows):
    keys, fields = [], []
    for _n, op, *a in rows:
        if op in ('f', 'm', 'n') and a[0] not in keys:
            keys.append(a[0])
        if op in ('f', 'm') and (a[0], a[1]) not in fields:
            fields.append((a[0], a[1]))
    prog = ['function val(f,   s, i) {',
            '    i = index($0, "\\"values\\":{"); if (!i) return 0',
            '    s = substr($0, i + 10); i = index(s, "\\"" f "\\":"); if (!i) return 0',
            '    s = substr(s, i + length(f) + 3); sub(/[,}].*/, "", s); return s + 0',
            '}',
            'function fmt(v,   s, a, d) {',
            '    a = (v < 0 ? -v : v)',
            '    if (v == int(v)) return sprintf("%.0f", v)',
            '    d = 15 - length(sprintf("%.0f", int(a))); if (d > 6) d = 6',
            '    s = sprintf("%." d "f", v); sub(/0+$/, "", s); sub(/\\.$/, "", s); return s',
            '}']
    for i, k in enumerate(keys):
        body = ['n%d++' % i]
        for j, (fk, f) in enumerate(fields):
            if fk == k:
                body.append('x = val("%s"); s%d += x; if (n%d == 1 || x > m%d) m%d = x' % (f, j, i, j, j))
        prog.append('index($0, %s) == 1 { %s }' % (_awk_key(k), '; '.join(body)))
    end = []
    for n, op, *a in rows:
        if op == 'f':
            e = 's%d' % fields.index((a[0], a[1]))
        elif op == 'm':
            e = 'm%d' % fields.index((a[0], a[1]))
        elif op == 'n':
            e = 'n%d' % keys.index(a[0])
        elif op in ('add', 'sub'):
            e = 'r["%s"] %s r["%s"]' % (a[0], '+' if op == 'add' else '-', a[1])
        elif op == 'div':
            e = '(r["%s"] == 0 ? 0 : %s * r["%s"] / r["%s"])' % (a[1], a[2], a[0], a[1])
        end.append('r["%s"] = %s + 0' % (n, e))
        if not n.startswith('_'):
            end.append('print "metric %s " fmt(r["%s"])' % (n, n))
    prog.append('END {')
    prog += ['    ' + x for x in end]
    prog.append('}')
    return '\n'.join(prog)


def _v1_ps(rows):
    out = ['$v1 = $vars.Body | ConvertFrom-Json',
           '$r = @{}',
           'function V1Sum([string]$k, [string]$f, [switch]$Max, [switch]$Count) {',
           '    $s = 0.0; $m = $null; $c = 0',
           '    foreach ($p in $v1.PSObject.Properties) {',
           '        if ($p.Name -notlike $k) { continue }',
           '        $c++',
           '        if ($Count) { continue }',
           '        $x = 0.0',
           '        if ($p.Value.values -and $null -ne $p.Value.values.$f) { $x = [double]$p.Value.values.$f }',
           '        $s += $x',
           '        if ($null -eq $m -or $x -gt $m) { $m = $x }',
           '    }',
           '    if ($Count) { return [double]$c }',
           '    if ($Max) { if ($null -eq $m) { return 0.0 } else { return $m } }',
           '    return $s',
           '}']
    for n, op, *a in rows:
        if op == 'f':
            e = "V1Sum '%s' '%s'" % (a[0], a[1])
        elif op == 'm':
            e = "V1Sum '%s' '%s' -Max" % (a[0], a[1])
        elif op == 'n':
            e = "V1Sum '%s' '' -Count" % a[0]
        elif op in ('add', 'sub'):
            e = "$r['%s'] %s $r['%s']" % (a[0], '+' if op == 'add' else '-', a[1])
        elif op == 'div':
            e = "$(if ($r['%s'] -eq 0) { 0.0 } else { %s * $r['%s'] / $r['%s'] })" % (a[1], a[2], a[0], a[1])
        out.append("$r['%s'] = [double]($(%s))" % (n, e))
        if not n.startswith('_'):
            out.append("Write-Output \"metric %s $(Fmt $r['%s'])\"" % (n, n))
    return '\n'.join(out)


V1_HEAD_SH = '''# InfluxDB 1: what it counts is at /debug/vars (its /metrics has only its
# process). InfluxDB 2 and 3 have no such page: they go on to /metrics.
get '/debug/vars' vars 2> /dev/null
case $? in
    2) echo "metric up 0"; exit 0 ;;
esac
if [ -s "$work/vars" ] && grep -q '^"system": ' "$work/vars"; then
echo "metric up 1"
awk -f "$work/v1.awk" "$work/vars" || exit 1
exit 0
fi'''

V1_HEAD_PS = '''# InfluxDB 1: what it counts is at /debug/vars (its /metrics has only its
# process). InfluxDB 2 and 3 have no such page: they go on to /metrics.
$vars = Get-Answer '/debug/vars'
if ($vars.State -eq 'down') { Write-Output 'metric up 0'; exit 0 }
if ($vars.State -eq 'ok' -and $vars.Body -match '(?m)^"system": ') {
Write-Output 'metric up 1'
@V1@
exit 0
}'''


def v1(rows, metrics):
    """The step that reads InfluxDB 1, and stops there when it answers."""
    sh = "cat > \"$work/v1.awk\" <<'A'\n" + _v1_sh(rows) + "\nA\n" + V1_HEAD_SH
    ps = V1_HEAD_PS.replace('@V1@', _v1_ps(rows))
    return code(sh, ps, [('up', '1 when @P@ answered, else 0 (and nothing more is read)')] + list(metrics))


# ---------------------------------------------------------------------------
# status: code on every version.

STATUS_SH = r'''# Its health page answers with no token on InfluxDB 1 and 2 (JSON, with
# its version), and InfluxDB 3 says "OK" there; its version is then at
# /ping. InfluxDB 2 says at /ready whether it is ready: its health says
# "pass" while it is still starting, and refuses everything else.
first() { grep -o "\"$2\": *\"[^\"]*\"" "$1" | head -n 1 | sed 's/.*: *"\(.*\)"/\1/'; }
num() { grep -o "\"$2\": *[0-9.]*" "$1" | head -n 1 | sed 's/.*: *//'; }
get '/health' health
case $? in
    0) echo "metric up 1" ;;
    2 | 5) echo "metric up 0"; exit 0 ;;
    3) echo "metric up 0"; echo "$job: $url/health: no such page (HTTP 404): is @E@_URL @P@'s address?" >&2; exit 0 ;;
    *) echo "metric up 0"; exit 1 ;;
esac
h=$work/health
if grep -q '"version"' "$h"; then
    v=$(first "$h" version)
    v=${v#v}
    line=${v%%.*}.x
    st=$(first "$h" status)
    fails=$(grep -o '"status": *"fail"' "$h" | wc -l | tr -d ' ')
    [ "$st" = pass ] && health=1 || { health=0; fails=$((fails - 1)); }
    echo "metric info 1 version=$(tag "$v") line=$(tag "$line")"
    echo "metric health $health"
    if [ "$line" = 1.x ]; then
        get '/debug/vars' vars 2> /dev/null && grep '^"system": ' "$work/vars" > "$work/system"
        [ -s "$work/system" ] && echo "metric uptime_seconds $(num "$work/system" uptime)"
    else
        echo "metric health_checks_failed $fails"
        get '/ready' ready
        case $? in
            0) echo "metric ready 1"
               u=$(num "$work/ready" value)
               [ -n "$u" ] && echo "metric uptime_seconds ${u%%.*}" ;;
            5) echo "metric ready 0" ;;
        esac
    fi
else
    get '/ping' ping
    product=$(first "$work/ping" product_name)
    case $product in
        *Enterprise*) line=3-enterprise ;;
        *) line=3-core ;;
    esac
    echo "metric info 1 version=$(tag "$(first "$work/ping" version)") line=$line"
    grep -q '^OK' "$h" && echo "metric health 1" || echo "metric health 0"
    if get '/metrics' metrics; then
        s=$(awk '/^process_start_time_seconds[{ ]/ { print $NF; exit }' "$work/metrics")
        [ -n "$s" ] && echo "metric uptime_seconds $((now - ${s%%.*}))"
    fi
fi
'''

STATUS_PS = r'''# Its health page answers with no token on InfluxDB 1 and 2 (JSON, with
# its version), and InfluxDB 3 says "OK" there; its version is then at
# /ping. InfluxDB 2 says at /ready whether it is ready: its health says
# "pass" while it is still starting, and refuses everything else.
$r = Get-Answer '/health'
switch ($r.State) {
    'ok' { Write-Output 'metric up 1' }
    'down' { Write-Output 'metric up 0'; exit 0 }
    'notready' { Write-Output 'metric up 0'; exit 0 }
    'missing' { Write-Output 'metric up 0'; [Console]::Error.WriteLine("${Job}: $($script:Url)/health: no such page (HTTP 404): is @E@_URL @P@'s address?"); exit 0 }
    default { Write-Output 'metric up 0'; [Console]::Error.WriteLine("${Job}: $($r.Why)"); exit 1 }
}
if ($r.Body -match '"version"') {
    $h = $r.Body | ConvertFrom-Json
    $v = ([string]$h.version) -replace '^v', ''
    $line = ($v -split '\.')[0] + '.x'
    $fails = @($h.checks | Where-Object { $_.status -eq 'fail' }).Count
    Write-Output "metric info 1 version=$(Safe $v) line=$(Safe $line)"
    Write-Output "metric health $(if ($h.status -eq 'pass') { 1 } else { 0 })"
    if ($line -eq '1.x') {
        $vr = Get-Answer '/debug/vars'
        if ($vr.State -eq 'ok' -and $vr.Body -match '(?m)^"system": .*"uptime":(\d+)') { Write-Output "metric uptime_seconds $($Matches[1])" }
    } else {
        Write-Output "metric health_checks_failed $fails"
        $rr = Get-Answer '/ready'
        if ($rr.State -eq 'ok') {
            Write-Output 'metric ready 1'
            $u = ($rr.Body | ConvertFrom-Json).uptime.value
            if ($null -ne $u) { Write-Output "metric uptime_seconds $([long][Math]::Floor([double]$u))" }
        } elseif ($rr.State -eq 'notready') {
            Write-Output 'metric ready 0'
        }
    }
} else {
    $p = $null
    $pr = Get-Answer '/ping'
    if ($pr.State -eq 'ok') { $p = $pr.Body | ConvertFrom-Json }
    $line = if ($p -and ([string]$p.product_name) -match 'Enterprise') { '3-enterprise' } else { '3-core' }
    Write-Output "metric info 1 version=$(Safe $(if ($p) { $p.version })) line=$line"
    Write-Output "metric health $(if ($r.Body -match '^OK') { 1 } else { 0 })"
    $mr = Get-Answer '/metrics'
    if ($mr.State -eq 'ok' -and $mr.Body -match '(?m)^process_start_time_seconds[{ ].* ([0-9.e+]+)\s*$') {
        $s = [long][Math]::Floor([double]$Matches[1])
        $now = [long][Math]::Floor(([DateTimeOffset]::UtcNow).ToUnixTimeSeconds())
        Write-Output "metric uptime_seconds $($now - $s)"
    }
}
'''

job(pack='influxdb', job='status', metric='', when='run_every   = 1m', runtime='30s',
    title='is this InfluxDB up, healthy and ready',
    what="Reports whether the server answers, its version and line (1.x, 2.x, 3-core, 3-enterprise), whether it "
         "says it is healthy, and how many of its checks fail; whether InfluxDB 2 is ready (it says it is healthy "
         "while it is still starting, and refuses every write until it is ready); and since it started.",
    reads="Reads @E@_URL (default @URL@): /health, then InfluxDB 1's /debug/vars, InfluxDB 2's /ready, or "
          "InfluxDB 3's /ping and /metrics, with @E@_TOKEN when it is set.",
    steps=[code(STATUS_SH, STATUS_PS, [
        ('up', '1 when the server answered, else 0'),
        ('info', 'always 1, tagged version= and line=<1.x, 2.x, 3-core or 3-enterprise>'),
        ('health', '1 when it says it is healthy (InfluxDB 1 and 2: "pass"; 3: "OK")'),
        ('health_checks_failed', 'InfluxDB 2: its checks that fail (bolt, sqlite, query, shards, task-scheduler ...)'),
        ('ready', 'InfluxDB 2: 1 when it is ready; 0 while it starts (it refuses writes and queries then)'),
        ('uptime_seconds', 'since it started'),
    ])],
    healthy='up 1; health 1; ready 1 on InfluxDB 2; uptime_seconds growing.',
    watch='uptime_seconds small more than once a day: it restarts (out of memory, often: the base pack\'s processes '
          'job shows it).',
    act='up 0; health 0, or health_checks_failed above 0 (InfluxDB 2 names the check in its /health); ready 0 for '
        'more than a few minutes: a large server reads its shards at start, and refuses writes until it has.')


# ---------------------------------------------------------------------------
# writes

WRITES_V1 = [
    ('points_written_count', 'f', 'httpd:*', 'pointsWrittenOK'),
    ('points_failed_count', 'f', 'httpd:*', 'pointsWrittenFail'),
    ('points_dropped_count', 'f', 'httpd:*', 'pointsWrittenDropped'),
    ('write_requests_count', 'f', 'httpd:*', 'writeReq'),
    ('write_bytes_count', 'f', 'httpd:*', 'writeReqBytes'),
    ('write_requests_active', 'f', 'httpd:*', 'writeReqActive'),
    ('write_errors_count', 'f', 'write', 'writeError'),
    ('write_timeouts_count', 'f', 'write', 'writeTimeout'),
]

W_DOCS = [
    ('points_written_count', 'points (InfluxDB 3: lines) written and kept (a running total)'),
    ('points_failed_count', 'points it failed to write, or (InfluxDB 3) lines it rejected (a running total)'),
    ('points_dropped_count', 'points dropped: outside their retention, or past a series limit (InfluxDB 1 and 2; a running total)'),
    ('write_requests_count', 'write requests (a running total)'),
    ('write_bytes_count', 'bytes written to it (a running total)'),
    ('write_requests_active', 'InfluxDB 1: write requests being handled now'),
    ('write_errors_count', 'InfluxDB 1: writes to its shards that failed (a running total)'),
    ('write_timeouts_count', 'writes to its shards that timed out (InfluxDB 1 and 2; a running total)'),
    ('write_requests_failed_count', 'InfluxDB 2 and 3: write requests refused or failed, any status but success (a running total; a token refused is not among them)'),
]
D = dict(W_DOCS)

job(pack='influxdb', job='writes', metric='writes', when='run_every   = 1m', runtime='30s',
    title='the points an InfluxDB writes, and those it fails or drops',
    what="Reports the points written, those that failed and those dropped (outside their retention, or past a "
         "series limit: InfluxDB keeps no error for them but the writer's), the write requests and those refused, "
         "the bytes, and writes to its shards that failed or timed out. A writer that sends to a database or a "
         "bucket that is not there, a token that may not write, lines that do not parse: each is a request refused "
         "here.",
    reads=READS,
    steps=[
        v1(WRITES_V1, [(n, D[n]) for n, *_ in WRITES_V1]),
        page('/metrics'),
        table(
            ('_ok2|sum|storage_writer_ok_points_sum', None),
            ('_ok3|sum|influxdb3_write_lines_total', None),
            ('points_written_count|add|_ok2|_ok3', D['points_written_count']),
            ('_err2|sum|storage_writer_err_points_sum', None),
            ('_err3|sum|influxdb3_write_lines_rejected_total', None),
            ('points_failed_count|add|_err2|_err3', D['points_failed_count']),
            ('points_dropped_count|sum?|storage_writer_dropped_points_sum', D['points_dropped_count']),
            ('_rq2|sum|http_write_request_count', None),
            ('_rq3|sum|http_requests_total|path~write', None),
            ('write_requests_count|add|_rq2|_rq3', D['write_requests_count']),
            ('_rf2|sum|http_write_request_count|status!~^2', None),
            ('_rf3|sum|http_requests_total|path~write,status!=ok', None),
            ('write_requests_failed_count|add|_rf2|_rf3', D['write_requests_failed_count']),
            ('_b2|sum|http_write_request_bytes', None),
            ('_b3|sum|influxdb3_write_bytes_total', None),
            ('write_bytes_count|add|_b2|_b3', D['write_bytes_count']),
            ('write_timeouts_count|sum?|storage_writer_timeouts', D['write_timeouts_count']),
        ),
    ],
    healthy='points_written_count moving at the rate your writers send; points_failed_count, points_dropped_count '
            'and the failed requests flat.',
    watch='points_dropped_count moving: points older than their retention (a writer\'s clock, or a backfill), or a '
          'series limit reached (InfluxDB 1: max-series-per-database); write_requests_failed_count moving: a writer '
          'refused (a database or bucket not there, a token that may not write, lines that do not parse).',
    act='points_written_count flat while writers send: nothing is kept; points_failed_count or write_errors_count '
        'moving: writes to its shards fail (disk full, or a shard that cannot be opened); write_timeouts_count moving.')


# ---------------------------------------------------------------------------
# queries, and the requests overall

QUERIES_V1 = [
    ('queries_count', 'f', 'queryExecutor', 'queriesExecuted'),
    ('queries_active', 'f', 'queryExecutor', 'queriesActive'),
    ('_qd', 'f', 'queryExecutor', 'queryDurationNs'),
    ('_qf', 'f', 'queryExecutor', 'queriesFinished'),
    ('query_avg_ms', 'div', '_qd', '_qf', '0.000001'),
    ('requests_count', 'f', 'httpd:*', 'req'),
    ('client_errors_count', 'f', 'httpd:*', 'clientError'),
    ('server_errors_count', 'f', 'httpd:*', 'serverError'),
    ('auth_failed_count', 'f', 'httpd:*', 'authFail'),
    ('_p1', 'f', 'queryExecutor', 'recoveredPanics'),
    ('_p2', 'f', 'httpd:*', 'recoveredPanics'),
    ('panics_count', 'add', '_p1', '_p2'),
]

Q_DOCS = dict([
    ('queries_count', 'queries run (a running total)'),
    ('queries_failed_count', 'InfluxDB 2 and 3: queries that failed: did not compile, failed as they ran, or were refused (a running total)'),
    ('queries_active', 'queries running now (InfluxDB 1 and 2)'),
    ('query_avg_ms', 'a query, on average since it started, in milliseconds'),
    ('requests_count', 'InfluxDB 1 and 3: HTTP requests (a running total; InfluxDB 2 counts only those that succeed)'),
    ('client_errors_count', 'requests refused, 4xx: lines or queries that do not parse, a database or bucket not there (InfluxDB 2: its writes and queries; a running total)'),
    ('server_errors_count', 'requests that failed, 5xx (InfluxDB 2: its writes and queries; a running total)'),
    ('auth_failed_count', 'InfluxDB 1: logins refused, 401 (a running total; InfluxDB 2 and 3 count them nowhere this pack can read)'),
    ('panics_count', 'InfluxDB 1 and 3: panics it recovered from, or threads that panicked (a running total)'),
    ('query_memory_used_pct', "InfluxDB 3: its query memory pool in use, of its limit"),
    ('query_out_of_memory_count', 'InfluxDB 3: queries stopped for want of memory (a running total)'),
])

job(pack='influxdb', job='queries', metric='queries', when='run_every   = 1m', runtime='30s',
    title='the queries and requests an InfluxDB handles, and those that fail',
    what="Reports the queries run, those that failed and those running, how long one takes on average, the HTTP "
         "requests and those refused (4xx) or failed (5xx), the logins and tokens refused, and the panics it "
         "recovered from; for InfluxDB 3, its query memory in use and the queries stopped for want of it.",
    reads=READS,
    steps=[
        v1(QUERIES_V1, [(n, Q_DOCS[n]) for n, op, *_ in QUERIES_V1 if not n.startswith('_')]),
        page('/metrics'),
        table(
            ('_q2|sum|qc_requests_total', None),
            ('_q3|sum|http_requests_total|path~query', None),
            ('queries_count|add|_q2|_q3', Q_DOCS['queries_count']),
            ('_qf2|sum|qc_requests_total|result!=success', None),
            ('_qf3|sum|http_requests_total|path~query,status!=ok', None),
            ('queries_failed_count|add|_qf2|_qf3', Q_DOCS['queries_failed_count']),
            ('queries_active|sum?|qc_all_active', Q_DOCS['queries_active']),
            ('_qs2|sum|qc_all_duration_seconds_sum', None),
            ('_qn2|sum|qc_all_duration_seconds_count', None),
            ('_qs3|sum|http_request_duration_seconds_sum|path~query', None),
            ('_qn3|sum|http_request_duration_seconds_count|path~query', None),
            ('_qs|add|_qs2|_qs3', None),
            ('_qn|add|_qn2|_qn3', None),
            ('_qa|div|_qs|_qn', None),
            ('query_avg_ms|mul|_qa|1000', Q_DOCS['query_avg_ms']),
            ('requests_count|sum?|http_requests_total', Q_DOCS['requests_count']),
            ('_c2w|sum|http_write_request_count|status~^4', None),
            ('_c2q|sum|http_query_request_count|status~^4', None),
            ('_c3|sum|http_requests_total|status=client_error', None),
            ('_c2|add|_c2w|_c2q', None),
            ('client_errors_count|add|_c2|_c3', Q_DOCS['client_errors_count']),
            ('_s2w|sum|http_write_request_count|status~^5', None),
            ('_s2q|sum|http_query_request_count|status~^5', None),
            ('_s3|sum|http_requests_total|status=server_error', None),
            ('_s2|add|_s2w|_s2q', None),
            ('server_errors_count|add|_s2|_s3', Q_DOCS['server_errors_count']),
            ('panics_count|sum?|thread_panic_count_total', Q_DOCS['panics_count']),
            ('_mr|sum?|datafusion_mem_pool_bytes|state=reserved', None),
            ('_ml|sum?|datafusion_mem_pool_bytes|state=limit', None),
            ('query_memory_used_pct|pct|_mr|_ml', Q_DOCS['query_memory_used_pct']),
            ('query_out_of_memory_count|sum?|query_datafusion_query_execution_ooms_total', Q_DOCS['query_out_of_memory_count']),
        ),
    ],
    healthy='queries_failed_count, server_errors_count and auth_failed_count flat; query_avg_ms steady.',
    watch='client_errors_count or queries_failed_count moving: dashboards or tasks with queries that no longer work '
          '(a measurement renamed, a bucket deleted); auth_failed_count moving: a client with a stale token or '
          'password, or someone guessing; query_avg_ms rising.',
    act='server_errors_count moving; panics_count moving; query_out_of_memory_count moving, or query_memory_used_pct '
        'near 100: queries are stopped for want of memory.')


# ---------------------------------------------------------------------------
# storage

STORAGE_V1 = [
    ('databases', 'n', 'database:*'),
    ('series', 'f', 'database:*', 'numSeries'),
    ('series_max_database', 'm', 'database:*', 'numSeries'),
    ('measurements', 'f', 'database:*', 'numMeasurements'),
    ('shards', 'n', 'shard:*'),
    ('disk_bytes', 'f', 'shard:*', 'diskBytes'),
    ('_w1', 'f', 'tsm1_wal:*', 'currentSegmentDiskBytes'),
    ('_w2', 'f', 'tsm1_wal:*', 'oldSegmentsDiskBytes'),
    ('wal_bytes', 'add', '_w1', '_w2'),
    ('cache_bytes', 'f', 'tsm1_cache:*', 'memBytes'),
    ('_ce1', 'f', 'tsm1_cache:*', 'writeErr'),
    ('_ce2', 'f', 'tsm1_cache:*', 'writeDropped'),
    ('cache_writes_failed_count', 'add', '_ce1', '_ce2'),
    ('wal_writes_failed_count', 'f', 'tsm1_wal:*', 'writeErr'),
    ('_k1', 'f', 'tsm1_engine:*', 'cacheCompactionErr'),
    ('_k2', 'f', 'tsm1_engine:*', 'tsmLevel1CompactionErr'),
    ('_k3', 'f', 'tsm1_engine:*', 'tsmLevel2CompactionErr'),
    ('_k4', 'f', 'tsm1_engine:*', 'tsmLevel3CompactionErr'),
    ('_k5', 'f', 'tsm1_engine:*', 'tsmFullCompactionErr'),
    ('_k6', 'f', 'tsm1_engine:*', 'tsmOptimizeCompactionErr'),
    ('_k12', 'add', '_k1', '_k2'),
    ('_k34', 'add', '_k3', '_k4'),
    ('_k56', 'add', '_k5', '_k6'),
    ('_k1234', 'add', '_k12', '_k34'),
    ('compactions_failed_count', 'add', '_k1234', '_k56'),
]

S_DOCS = dict([
    ('databases', 'InfluxDB 1: databases (with _internal)'),
    ('buckets', 'InfluxDB 2: buckets (with _monitoring and _tasks)'),
    ('series', 'series, over every database or bucket (InfluxDB 1 and 2)'),
    ('series_max_database', 'InfluxDB 1: the series of the database with the most: what max-series-per-database limits'),
    ('measurements', 'InfluxDB 1: measurements'),
    ('shards', 'shards (InfluxDB 1 and 2)'),
    ('disk_bytes', 'bytes its shards take on disk, their write-ahead logs included (InfluxDB 1 and 2)'),
    ('wal_bytes', 'bytes its write-ahead logs take on disk (InfluxDB 1 and 2)'),
    ('cache_bytes', 'bytes of points in memory, not yet written to its shards (InfluxDB 1 and 2)'),
    ('cache_writes_failed_count', 'writes to its cache that failed or were dropped (InfluxDB 1 and 2; a running total)'),
    ('wal_writes_failed_count', 'writes to its write-ahead log that failed (InfluxDB 1 and 2; a running total)'),
    ('compactions_failed_count', 'compactions that failed (InfluxDB 1 and 2; a running total)'),
    ('compactions_queued', 'InfluxDB 2: compactions waiting'),
    ('parquet_cache_bytes', 'InfluxDB 3: bytes of Parquet files it keeps in memory'),
    ('object_store_errors_count', 'InfluxDB 3: requests to its object store that failed (a running total)'),
])

job(pack='influxdb', job='storage', metric='storage', when='cron        = 3/5 * * * *', runtime='1m',
    title="an InfluxDB's series, shards, disk, write-ahead log and cache",
    what="Reports the databases (InfluxDB 1) or buckets (2), the series, and for InfluxDB 1 the database with the "
         "most, which its series limit counts; the shards and the bytes they take on disk, the write-ahead log and "
         "the cache; writes to the cache and the log that failed, and compactions that failed or wait; for "
         "InfluxDB 3, the Parquet files it keeps in memory and its object store's errors. Series that grow without "
         "end are InfluxDB 1's and 2's most common trouble: memory grows with them, and so does every restart.",
    reads=READS,
    steps=[
        v1(STORAGE_V1, [(n, S_DOCS[n]) for n, op, *_ in STORAGE_V1 if not n.startswith('_')]),
        page('/metrics'),
        table(
            ('buckets|sum?|influxdb_buckets_total', S_DOCS['buckets']),
            ('series|sum?|storage_shard_series', S_DOCS['series']),
            ('shards|count?|storage_shard_disk_size', S_DOCS['shards']),
            ('disk_bytes|sum?|storage_shard_disk_size', S_DOCS['disk_bytes']),
            ('wal_bytes|sum?|storage_wal_size', S_DOCS['wal_bytes']),
            ('cache_bytes|sum?|storage_cache_inuse_bytes', S_DOCS['cache_bytes']),
            ('_ce1|sum?|storage_cache_writes_err', None),
            ('_ce2|sum?|storage_cache_writes_dropped', None),
            ('cache_writes_failed_count|add|_ce1|_ce2', S_DOCS['cache_writes_failed_count']),
            ('wal_writes_failed_count|sum?|storage_wal_writes_err', S_DOCS['wal_writes_failed_count']),
            ('compactions_failed_count|sum?|storage_compactions_failed', S_DOCS['compactions_failed_count']),
            ('compactions_queued|sum?|storage_compactions_queued', S_DOCS['compactions_queued']),
            ('parquet_cache_bytes|sum?|influxdb3_parquet_cache_size_bytes', S_DOCS['parquet_cache_bytes']),
            ('object_store_errors_count|sum?|object_store_op_duration_seconds_count|result=error', S_DOCS['object_store_errors_count']),
        ),
    ],
    healthy='series steady, or growing with your fleet; the failed counts flat; wal_bytes and cache_bytes rising '
            'and falling as the cache is written out.',
    watch='series growing without end: a tag with values that never repeat (a request ID, a timestamp, a container '
          'ID); series_max_database near max-series-per-database (InfluxDB 1: writes past it are dropped); '
          'compactions_queued staying up.',
    act='compactions_failed_count, wal_writes_failed_count or cache_writes_failed_count moving: a disk full or '
        'failing; cache_bytes near cache-max-memory-size (InfluxDB 1 and 2 refuse writes past it); '
        'object_store_errors_count moving (InfluxDB 3).')


# ---------------------------------------------------------------------------
# tasks: InfluxDB 2's tasks, InfluxDB 1's continuous queries and subscriptions

TASKS_V1 = [
    ('continuous_queries_ok_count', 'f', 'cq', 'queryOk'),
    ('continuous_queries_failed_count', 'f', 'cq', 'queryFail'),
    ('_sn', 'n', 'subscriber*'),
    ('_one', 'n', 'subscriber'),
    ('subscriptions', 'sub', '_sn', '_one'),
    ('subscription_points_count', 'f', 'subscriber', 'pointsWritten'),
    ('subscription_failures_count', 'f', 'subscriber', 'writeFailures'),
]

T_DOCS = dict([
    ('continuous_queries_ok_count', 'InfluxDB 1: continuous queries run (a running total)'),
    ('continuous_queries_failed_count', 'InfluxDB 1: continuous queries that failed (a running total)'),
    ('subscriptions', 'InfluxDB 1: subscriptions: where it sends a copy of what is written'),
    ('subscription_points_count', 'InfluxDB 1: points sent to them (a running total)'),
    ('subscription_failures_count', 'InfluxDB 1: sends to them that failed (a running total)'),
    ('task_runs_count', 'InfluxDB 2: task runs finished (a running total)'),
    ('task_runs_failed_count', 'InfluxDB 2: of them, those that failed (a running total)'),
    ('task_runs_active', 'InfluxDB 2: task runs running now'),
    ('task_workers_busy_pct', 'InfluxDB 2: its task workers busy'),
    ('task_queue_used_pct', 'InfluxDB 2: its queue of task runs, full'),
    ('task_schedule_failures_count', 'InfluxDB 2: tasks it failed to schedule (a running total)'),
])

job(pack='influxdb', job='tasks', metric='tasks', when='cron        = 1/5 * * * *', runtime='30s',
    title="an InfluxDB's tasks, continuous queries and subscriptions, and those that fail",
    what="Reports, for InfluxDB 2, the task runs and those that failed, those running, how busy its workers are "
         "and how full its queue; for InfluxDB 1, the continuous queries run and those that failed, and the "
         "subscriptions, the points sent to them and the sends that failed. A task or a continuous query that "
         "fails writes nothing, and says so nowhere but here and its own log: the downsampled data a dashboard "
         "reads simply stops. InfluxDB 3 reads up only.",
    reads=READS,
    steps=[
        v1(TASKS_V1, [(n, T_DOCS[n]) for n, op, *_ in TASKS_V1 if not n.startswith('_')]),
        page('/metrics'),
        table(
            ('task_runs_count|sum?|task_executor_total_runs_complete', T_DOCS['task_runs_count']),
            ('task_runs_failed_count|sum?|task_executor_total_runs_complete|status=failed', T_DOCS['task_runs_failed_count']),
            ('task_runs_active|sum?|task_executor_total_runs_active', T_DOCS['task_runs_active']),
            ('task_workers_busy_pct|max?|task_executor_workers_busy', T_DOCS['task_workers_busy_pct']),
            ('task_queue_used_pct|max?|task_executor_promise_queue_usage', T_DOCS['task_queue_used_pct']),
            ('task_schedule_failures_count|sum?|task_scheduler_total_schedule_fails', T_DOCS['task_schedule_failures_count']),
        ),
    ],
    healthy='task_runs_failed_count and continuous_queries_failed_count flat; subscription_failures_count flat.',
    watch='task_workers_busy_pct or task_queue_used_pct high for long: more tasks than workers; '
          'subscription_points_count flat while points are written: a subscription that delivers nothing.',
    act='task_runs_failed_count or continuous_queries_failed_count moving: downsampled data is no longer written '
        '(a bucket or database renamed or deleted, a query that no longer compiles); subscription_failures_count '
        'moving: a Kapacitor or other subscriber that does not answer.')
