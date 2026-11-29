#Requires -Version 5.1

<#
.SYNOPSIS
    queries.ps1 - the queries and requests an InfluxDB handles, and those that fail, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Reports the queries run, those that failed and those running, how long one
    takes on average, the HTTP requests and those refused (4xx) or failed (5xx),
    the logins and tokens refused, and the panics it recovered from; for
    InfluxDB 3, its query memory in use and the queries stopped for want of it.
    It only reads: every request is a GET, and it changes nothing.

    Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
    /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
    is set.
    What the scripts share is in _influxdb.ps1, beside this one.

    Metrics:
      up                         1 when InfluxDB answered, else 0 (and nothing
                                 more is read)
      queries_count              queries run (a running total)
      queries_active             queries running now (InfluxDB 1 and 2)
      query_avg_ms               a query, on average since it started, in
                                 milliseconds
      requests_count             InfluxDB 1 and 3: HTTP requests (a running
                                 total; InfluxDB 2 counts only those that
                                 succeed)
      client_errors_count        requests refused, 4xx: lines or queries that do
                                 not parse, a database or bucket not there
                                 (InfluxDB 2: its writes and queries; a running
                                 total)
      server_errors_count        requests that failed, 5xx (InfluxDB 2: its
                                 writes and queries; a running total)
      auth_failed_count          InfluxDB 1: logins refused, 401 (a running
                                 total; InfluxDB 2 and 3 count them nowhere this
                                 pack can read)
      panics_count               InfluxDB 1 and 3: panics it recovered from, or
                                 threads that panicked (a running total)
      queries_failed_count       InfluxDB 2 and 3: queries that failed: did not
                                 compile, failed as they ran, or were refused (a
                                 running total)
      query_memory_used_pct      InfluxDB 3: its query memory pool in use, of
                                 its limit
      query_out_of_memory_count  InfluxDB 3: queries stopped for want of memory
                                 (a running total)

    Example output (the rest are in the same form):
      metric up 1
      metric queries_count 7
      metric queries_failed_count 4
      metric queries_active 0
      metric query_avg_ms 6.183516
      metric client_errors_count 4
      metric server_errors_count 0

    Reading the results (starting points: tune them to your own):
      Healthy  queries_failed_count, server_errors_count and auth_failed_count
               flat; query_avg_ms steady.
      Watch    client_errors_count or queries_failed_count moving: dashboards or
               tasks with queries that no longer work (a measurement renamed, a
               bucket deleted); auth_failed_count moving: a client with a stale
               token or password, or someone guessing; query_avg_ms rising.
      Act      server_errors_count moving; panics_count moving;
               query_out_of_memory_count moving, or query_memory_used_pct near
               100: queries are stopped for want of memory.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
      the reading); 1 when it answers wrong (a login refused, not HTTP), said on
      stderr
#>

$Job = 'queries'
. (Join-Path $PSScriptRoot '_influxdb.ps1')

# InfluxDB 1: what it counts is at /debug/vars (its /metrics has only its
# process). InfluxDB 2 and 3 have no such page: they go on to /metrics.
$vars = Get-Answer '/debug/vars'
if ($vars.State -eq 'down') { Write-Output 'metric up 0'; exit 0 }
if ($vars.State -eq 'ok' -and $vars.Body -match '(?m)^"system": ') {
Write-Output 'metric up 1'
$v1 = $vars.Body | ConvertFrom-Json
$r = @{}
function V1Sum([string]$k, [string]$f, [switch]$Max, [switch]$Count) {
    $s = 0.0; $m = $null; $c = 0
    foreach ($p in $v1.PSObject.Properties) {
        if ($p.Name -notlike $k) { continue }
        $c++
        if ($Count) { continue }
        $x = 0.0
        if ($p.Value.values -and $null -ne $p.Value.values.$f) { $x = [double]$p.Value.values.$f }
        $s += $x
        if ($null -eq $m -or $x -gt $m) { $m = $x }
    }
    if ($Count) { return [double]$c }
    if ($Max) { if ($null -eq $m) { return 0.0 } else { return $m } }
    return $s
}
$r['queries_count'] = [double]($(V1Sum 'queryExecutor' 'queriesExecuted'))
Write-Output "metric queries_count $(Fmt $r['queries_count'])"
$r['queries_active'] = [double]($(V1Sum 'queryExecutor' 'queriesActive'))
Write-Output "metric queries_active $(Fmt $r['queries_active'])"
$r['_qd'] = [double]($(V1Sum 'queryExecutor' 'queryDurationNs'))
$r['_qf'] = [double]($(V1Sum 'queryExecutor' 'queriesFinished'))
$r['query_avg_ms'] = [double]($($(if ($r['_qf'] -eq 0) { 0.0 } else { 0.000001 * $r['_qd'] / $r['_qf'] })))
Write-Output "metric query_avg_ms $(Fmt $r['query_avg_ms'])"
$r['requests_count'] = [double]($(V1Sum 'httpd:*' 'req'))
Write-Output "metric requests_count $(Fmt $r['requests_count'])"
$r['client_errors_count'] = [double]($(V1Sum 'httpd:*' 'clientError'))
Write-Output "metric client_errors_count $(Fmt $r['client_errors_count'])"
$r['server_errors_count'] = [double]($(V1Sum 'httpd:*' 'serverError'))
Write-Output "metric server_errors_count $(Fmt $r['server_errors_count'])"
$r['auth_failed_count'] = [double]($(V1Sum 'httpd:*' 'authFail'))
Write-Output "metric auth_failed_count $(Fmt $r['auth_failed_count'])"
$r['_p1'] = [double]($(V1Sum 'queryExecutor' 'recoveredPanics'))
$r['_p2'] = [double]($(V1Sum 'httpd:*' 'recoveredPanics'))
$r['panics_count'] = [double]($($r['_p1'] + $r['_p2']))
Write-Output "metric panics_count $(Fmt $r['panics_count'])"
exit 0
}
Read-Page '/metrics'
Get-Readings @'
_q2|sum|qc_requests_total
_q3|sum|http_requests_total|path~query
queries_count|add|_q2|_q3
_qf2|sum|qc_requests_total|result!=success
_qf3|sum|http_requests_total|path~query,status!=ok
queries_failed_count|add|_qf2|_qf3
queries_active|sum?|qc_all_active
_qs2|sum|qc_all_duration_seconds_sum
_qn2|sum|qc_all_duration_seconds_count
_qs3|sum|http_request_duration_seconds_sum|path~query
_qn3|sum|http_request_duration_seconds_count|path~query
_qs|add|_qs2|_qs3
_qn|add|_qn2|_qn3
_qa|div|_qs|_qn
query_avg_ms|mul|_qa|1000
requests_count|sum?|http_requests_total
_c2w|sum|http_write_request_count|status~^4
_c2q|sum|http_query_request_count|status~^4
_c3|sum|http_requests_total|status=client_error
_c2|add|_c2w|_c2q
client_errors_count|add|_c2|_c3
_s2w|sum|http_write_request_count|status~^5
_s2q|sum|http_query_request_count|status~^5
_s3|sum|http_requests_total|status=server_error
_s2|add|_s2w|_s2q
server_errors_count|add|_s2|_s3
panics_count|sum?|thread_panic_count_total
_mr|sum?|datafusion_mem_pool_bytes|state=reserved
_ml|sum?|datafusion_mem_pool_bytes|state=limit
query_memory_used_pct|pct|_mr|_ml
query_out_of_memory_count|sum?|query_datafusion_query_execution_ooms_total
'@
exit 0
