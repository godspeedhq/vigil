#Requires -Version 5.1

<#
.SYNOPSIS
    writes.ps1 - the points an InfluxDB writes, and those it fails or drops, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Reports the points written, those that failed and those dropped (outside
    their retention, or past a series limit: InfluxDB keeps no error for them
    but the writer's), the write requests and those refused, the bytes, and
    writes to its shards that failed or timed out. A writer that sends to a
    database or a bucket that is not there, a token that may not write, lines
    that do not parse: each is a request refused here. It only reads: every
    request is a GET, and it changes nothing.

    Reads INFLUXDB_URL (default http://localhost:8086): InfluxDB 1's
    /debug/vars, or InfluxDB 2's and 3's /metrics, with INFLUXDB_TOKEN when it
    is set.
    What the scripts share is in _influxdb.ps1, beside this one.

    Metrics:
      up                           1 when InfluxDB answered, else 0 (and nothing
                                   more is read)
      points_written_count         points (InfluxDB 3: lines) written and kept
                                   (a running total)
      points_failed_count          points it failed to write, or (InfluxDB 3)
                                   lines it rejected (a running total)
      points_dropped_count         points dropped: outside their retention, or
                                   past a series limit (InfluxDB 1 and 2; a
                                   running total)
      write_requests_count         write requests (a running total)
      write_bytes_count            bytes written to it (a running total)
      write_requests_active        InfluxDB 1: write requests being handled now
      write_errors_count           InfluxDB 1: writes to its shards that failed
                                   (a running total)
      write_timeouts_count         writes to its shards that timed out (InfluxDB
                                   1 and 2; a running total)
      write_requests_failed_count  InfluxDB 2 and 3: write requests refused or
                                   failed, any status but success (a running
                                   total; a token refused is not among them)

    Example output (the rest are in the same form):
      metric up 1
      metric points_written_count 400
      metric points_failed_count 0
      metric points_dropped_count 151
      metric write_requests_count 9
      metric write_bytes_count 9265
      metric write_requests_active 0
      metric write_errors_count 1
      metric write_timeouts_count 0

    Reading the results (starting points: tune them to your own):
      Healthy  points_written_count moving at the rate your writers send;
               points_failed_count, points_dropped_count and the failed requests
               flat.
      Watch    points_dropped_count moving: points older than their retention (a
               writer's clock, or a backfill), or a series limit reached
               (InfluxDB 1: max-series-per-database);
               write_requests_failed_count moving: a writer refused (a database
               or bucket not there, a token that may not write, lines that do
               not parse).
      Act      points_written_count flat while writers send: nothing is kept;
               points_failed_count or write_errors_count moving: writes to its
               shards fail (disk full, or a shard that cannot be opened);
               write_timeouts_count moving.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
      the reading); 1 when it answers wrong (a login refused, not HTTP), said on
      stderr
#>

$Job = 'writes'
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
$r['points_written_count'] = [double]($(V1Sum 'httpd:*' 'pointsWrittenOK'))
Write-Output "metric points_written_count $(Fmt $r['points_written_count'])"
$r['points_failed_count'] = [double]($(V1Sum 'httpd:*' 'pointsWrittenFail'))
Write-Output "metric points_failed_count $(Fmt $r['points_failed_count'])"
$r['points_dropped_count'] = [double]($(V1Sum 'httpd:*' 'pointsWrittenDropped'))
Write-Output "metric points_dropped_count $(Fmt $r['points_dropped_count'])"
$r['write_requests_count'] = [double]($(V1Sum 'httpd:*' 'writeReq'))
Write-Output "metric write_requests_count $(Fmt $r['write_requests_count'])"
$r['write_bytes_count'] = [double]($(V1Sum 'httpd:*' 'writeReqBytes'))
Write-Output "metric write_bytes_count $(Fmt $r['write_bytes_count'])"
$r['write_requests_active'] = [double]($(V1Sum 'httpd:*' 'writeReqActive'))
Write-Output "metric write_requests_active $(Fmt $r['write_requests_active'])"
$r['write_errors_count'] = [double]($(V1Sum 'write' 'writeError'))
Write-Output "metric write_errors_count $(Fmt $r['write_errors_count'])"
$r['write_timeouts_count'] = [double]($(V1Sum 'write' 'writeTimeout'))
Write-Output "metric write_timeouts_count $(Fmt $r['write_timeouts_count'])"
exit 0
}
Read-Page '/metrics'
Get-Readings @'
_ok2|sum|storage_writer_ok_points_sum
_ok3|sum|influxdb3_write_lines_total
points_written_count|add|_ok2|_ok3
_err2|sum|storage_writer_err_points_sum
_err3|sum|influxdb3_write_lines_rejected_total
points_failed_count|add|_err2|_err3
points_dropped_count|sum?|storage_writer_dropped_points_sum
_rq2|sum|http_write_request_count
_rq3|sum|http_requests_total|path~write
write_requests_count|add|_rq2|_rq3
_rf2|sum|http_write_request_count|status!~^2
_rf3|sum|http_requests_total|path~write,status!=ok
write_requests_failed_count|add|_rf2|_rf3
_b2|sum|http_write_request_bytes
_b3|sum|influxdb3_write_bytes_total
write_bytes_count|add|_b2|_b3
write_timeouts_count|sum?|storage_writer_timeouts
'@
exit 0
