#Requires -Version 5.1

<#
.SYNOPSIS
    status.ps1 - is this InfluxDB up, healthy and ready, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Reports whether the server answers, its version and line (1.x, 2.x, 3-core,
    3-enterprise), whether it says it is healthy, and how many of its checks
    fail; whether InfluxDB 2 is ready (it says it is healthy while it is still
    starting, and refuses every write until it is ready); and since it started.
    It only reads: every request is a GET, and it changes nothing.

    Reads INFLUXDB_URL (default http://localhost:8086): /health, then InfluxDB
    1's /debug/vars, InfluxDB 2's /ready, or InfluxDB 3's /ping and /metrics,
    with INFLUXDB_TOKEN when it is set.
    What the scripts share is in _influxdb.ps1, beside this one.

    Metrics:
      up                    1 when the server answered, else 0
      info                  always 1, tagged version= and line=<1.x, 2.x, 3-core
                            or 3-enterprise>
      health                1 when it says it is healthy (InfluxDB 1 and 2:
                            "pass"; 3: "OK")
      health_checks_failed  InfluxDB 2: its checks that fail (bolt, sqlite,
                            query, shards, task-scheduler ...)
      ready                 InfluxDB 2: 1 when it is ready; 0 while it starts
                            (it refuses writes and queries then)
      uptime_seconds        since it started

    Example output (the rest are in the same form):
      metric up 1
      metric info 1 version=2.10.1 line=2.x
      metric health 1
      metric health_checks_failed 0
      metric ready 1
      metric uptime_seconds 38

    Reading the results (starting points: tune them to your own):
      Healthy  up 1; health 1; ready 1 on InfluxDB 2; uptime_seconds growing.
      Watch    uptime_seconds small more than once a day: it restarts (out of
               memory, often: the base pack's processes job shows it).
      Act      up 0; health 0, or health_checks_failed above 0 (InfluxDB 2 names
               the check in its /health); ready 0 for more than a few minutes: a
               large server reads its shards at start, and refuses writes until
               it has.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0, whatever it reads, and when InfluxDB does not answer (up 0 is
      the reading); 1 when it answers wrong (a login refused, not HTTP), said on
      stderr
#>

$Job = 'status'
. (Join-Path $PSScriptRoot '_influxdb.ps1')

# Its health page answers with no token on InfluxDB 1 and 2 (JSON, with
# its version), and InfluxDB 3 says "OK" there; its version is then at
# /ping. InfluxDB 2 says at /ready whether it is ready: its health says
# "pass" while it is still starting, and refuses everything else.
$r = Get-Answer '/health'
switch ($r.State) {
    'ok' { Write-Output 'metric up 1' }
    'down' { Write-Output 'metric up 0'; exit 0 }
    'notready' { Write-Output 'metric up 0'; exit 0 }
    'missing' { Write-Output 'metric up 0'; [Console]::Error.WriteLine("${Job}: $($script:Url)/health: no such page (HTTP 404): is INFLUXDB_URL InfluxDB's address?"); exit 0 }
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
exit 0
