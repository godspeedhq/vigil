#Requires -Version 5.1

# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.

<#
.SYNOPSIS
    Integration test: the Datadog and OTLP backends (SPECIFICATION.md 15.3)
    on Windows.
.DESCRIPTION
    Runs against mock-backend.py on this host. A run's metrics reach both
    with their credentials in headers, a failing backend keeps its events
    and backs off until it recovers, a rejected batch is dropped and
    counted, the spool size cap drops the oldest queued files and counts
    them, and no credential ever reaches a log, state, spool or metrics
    file. The twin of backends.sh.

    Needs Python.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8). Precheck would refuse it, and none runs here.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-backends.$PID"
$shell = (Get-Process -Id $PID).Path
$script:pass = 0
$script:fail = 0
# An error the suite did not expect is a failure. It ends the statement it
# is in, the whole try below among them: the suite went on to its summary,
# which counted the checks run until then, and exited 0 (backlog 86).
trap {
    $script:fail++
    Write-Host "  FAIL  an error the suite did not expect, at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    continue
}

function Test-Equal {
    param([string]$Name, [string]$Expected, [string]$Actual)
    if ($Expected -ceq $Actual) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  ${Name}: expected [$Expected] actual [$Actual]" }
}

function Invoke-Vigil {
    param([string[]]$Arguments, [string]$InputText)
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $out = $InputText | & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1
    }
    else { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1 }
    return @{ Code = $LASTEXITCODE; Output = @($out | ForEach-Object { "$_" }) }
}

# One supervisor tick, then wait (up to 60s) for the sender it may have
# started.
function Invoke-Tick {
    [void](Invoke-Vigil @('supervise', '--once'))
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}

# Whether the mock's request log has a line containing every argument.
function Test-Received {
    param([string[]]$Parts)
    foreach ($l in [System.IO.File]::ReadAllLines((Join-Path $root 'mock\requests.log'))) {
        $ok = $true
        foreach ($p in $Parts) { if ($l.IndexOf($p, [System.StringComparison]::Ordinal) -lt 0) { $ok = $false; break } }
        if ($ok) { return 'yes' }
    }
    return 'no'
}

function Get-Queued {
    param([string]$Backend)
    $q = Join-Path $root "spool\backends\$Backend"
    if (-not (Test-Path -LiteralPath $q)) { return '0' }
    return [string]@(Get-ChildItem -LiteralPath $q -Filter '*.events').Count
}

function Get-StateValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

# A file read as the jobs still running write it: a log being written
# refuses a plain read, and failed the suite.
function Read-VShared {
    param([string]$Path)
    $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
}

function Test-Prom {
    param([string]$Pattern)
    $f = Join-Path $root 'metrics\vigil.prom'
    if (-not (Test-Path -LiteralPath $f)) { return 'no' }
    if ([System.IO.File]::ReadAllText($f) -cmatch $Pattern) { return 'yes' }
    return 'no'
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
# The first Python that runs: python3 may be only a placeholder.
$python = $null
foreach ($p in @('python3', 'python', 'py')) {
    if (Get-Command $p -CommandType Application -ErrorAction SilentlyContinue) {
        & $p -c 'import http.server' 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $python = (Get-Command $p -CommandType Application | Select-Object -First 1).Source; break }
    }
}
if (-not $python) { Write-Host 'needs Python'; exit 1 }
foreach ($d in @('config', 'scripts', 'mock')) { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
$root = (Resolve-Path -LiteralPath $root).ProviderPath
$mock = $null

try {
    $mock = Start-Process -FilePath $python -ArgumentList @("`"$here\mock-backend.py`"", "`"$root\mock`"") -PassThru -NoNewWindow -RedirectStandardError "$root\mock\stderr"
    $portFile = Join-Path $root 'mock\port'
    # A cold Python can take a while to start on a busy CI machine.
    for ($i = 0; $i -lt 600 -and -not (Test-Path -LiteralPath $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    $port = if (Test-Path -LiteralPath $portFile) { [System.IO.File]::ReadAllText($portFile).Trim() } else { '' }
    Test-Equal 'mock started' 'True' ([string][bool]$port)
    if (-not $port) {
        Write-Host 'the mock did not start:'
        Get-Content -LiteralPath "$root\mock\stderr"
        throw 'the mock did not start'
    }
    [System.IO.File]::WriteAllText("$root\mock\requests.log", '')

    $ddKey = "dd-it-key-$PID"
    $otelToken = "otel-it-token-$PID"
    $hecToken = "hec-it-token-$PID"
    $env:VIGIL_IT_HEC_TOKEN = $hecToken
    $env:VIGIL_IT_DD_KEY = $ddKey

    Set-Content -LiteralPath (Join-Path $root 'scripts\emit.cmd') -Value @('@echo off', 'echo metric answer 42')
    # A Nagios plugin's output, performance data after the |.
    Set-Content -LiteralPath (Join-Path $root 'scripts\check_disk.cmd') -Value @('@echo off', 'echo DISK WARNING - C: 85%% ^| C:=11700MB;15600;17550;0;19500', 'exit /b 1')
    Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[vigil]
instance = bk

[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

[backend.datadog]
endpoint = http://127.0.0.1:$port
api_key  = env:VIGIL_IT_DD_KEY
timeout  = 5s

[backend.otel]
endpoint = http://127.0.0.1:$port/v1/metrics
api_key  = secret:OTEL_TOKEN
timeout  = 5s

[backend.splunk]
endpoint = http://127.0.0.1:$port
token    = env:VIGIL_IT_HEC_TOKEN
timeout  = 5s

[job.emit]
file      = scripts\emit.cmd
run_every = 3650d

[job.disk]
metric_name = os.disk
file        = scripts\check_disk.cmd
exit_codes  = nagios
run_every   = 3650d
"@
    [void](Invoke-Vigil @('secret', 'set', 'OTEL_TOKEN', '--stdin') $otelToken)

    # Delivered to both, the credential in its header.
    [void](Invoke-Vigil @('run', 'emit'))
    Invoke-Tick
    Test-Equal 'datadog: series API' 'yes' (Test-Received @('"path": "/api/v2/series"', "`"DD-API-KEY`": `"$ddKey`"", '\"metric\":\"emit.answer\",\"type\":3', '\"value\":42'))
    Test-Equal 'datadog: host as a resource' 'yes' (Test-Received @('"path": "/api/v2/series"', '\"type\":\"host\"', '\"instance:bk\"', '\"job:emit\"'))
    Test-Equal 'otel: OTLP receiver' 'yes' (Test-Received @('"path": "/v1/metrics"', "`"Authorization`": `"Bearer $otelToken`"", '\"name\":\"emit.answer\",\"gauge\"', '\"asDouble\":42'))
    Test-Equal 'otel: counts as cumulative sums' 'yes' (Test-Received @('"path": "/v1/metrics"', '\"name\":\"emit.runs\",\"sum\":{\"aggregationTemporality\":2'))
    $tfile = Join-Path $root 'state\backends\otel.totals'
    Test-Equal 'otel: running totals kept' 'yes' $(if ([System.IO.File]::Exists($tfile) -and [System.IO.File]::ReadAllText($tfile) -cmatch "(?m)^emit\.runs .*`t1`t") { 'yes' } else { 'no' })
    Test-Equal 'splunk: HEC' 'yes' (Test-Received @('"path": "/services/collector/event"', "`"Authorization`": `"Splunk $hecToken`"", '\"event\":\"metric\"', '\"metric_name\":\"emit.answer\",\"_value\":42,\"metric_type\":\"gauge\"'))
    Test-Equal 'datadog queue drained' '0' (Get-Queued 'datadog')
    Test-Equal 'otel queue drained' '0' (Get-Queued 'otel')
    Test-Equal 'splunk queue drained' '0' (Get-Queued 'splunk')
    Test-Equal 'sender succeeded' 'succeeded' (Get-StateValue (Join-Path $root 'state\jobs\vigil_sender.state') 'status')

    # Nagios performance data (14.4): parsed, normalised to base units
    # (11700MB is 12268339200 bytes), and delivered like any metric.
    [void](Invoke-Vigil @('run', 'disk'))
    Invoke-Tick
    Test-Equal 'nagios: perfdata delivered to datadog, in bytes' 'yes' (Test-Received @('"path": "/api/v2/series"', '\"metric\":\"os.disk.perf\"', '\"value\":12268339200'))
    Test-Equal 'nagios: and to otel' 'yes' (Test-Received @('"path": "/v1/metrics"', '\"name\":\"os.disk.perf\",\"gauge\"', '12268339200'))
    Test-Equal 'nagios: and its outcome, a warning' 'yes' (Test-Received @('"path": "/v1/metrics"', '\"name\":\"os.disk.warnings\"'))

    # A failing backend keeps its events and backs off.
    [System.IO.File]::WriteAllText("$root\mock\status", '503')
    [void](Invoke-Vigil @('run', 'emit'))
    Invoke-Tick
    Test-Equal 'failing: datadog events kept' 'True' ([string]([int](Get-Queued 'datadog') -gt 0))
    Test-Equal 'failing: otel events kept' 'True' ([string]([int](Get-Queued 'otel') -gt 0))
    Test-Equal 'failing: backoff recorded' 'True' ([string]((Test-Path -LiteralPath "$root\state\backends\datadog.state") -and (Test-Path -LiteralPath "$root\state\backends\otel.state")))
    $log = (Get-ChildItem -LiteralPath "$root\logs\jobs\vigil_sender" -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
    Test-Equal 'failing: reason logged' 'True' ([string]($log.Contains("datadog (HTTP 503 from 127.0.0.1:$port)")))
    Test-Equal 'failing: first failure counted' '1' (Get-StateValue "$root\state\backends\datadog.state" 'failures')

    # Recovered: the kept events go after the backoff, and the failures are counted.
    Remove-Item -LiteralPath "$root\mock\status"
    Start-Sleep -Seconds 6
    Invoke-Tick
    Test-Equal 'recovered: datadog queue drained' '0' (Get-Queued 'datadog')
    Test-Equal 'recovered: otel queue drained' '0' (Get-Queued 'otel')
    Test-Equal 'recovered: backoff cleared' 'False' ([string](Test-Path -LiteralPath "$root\state\backends\datadog.state"))
    Invoke-Tick
    Test-Equal 'recovered: failures counted' 'yes' (Test-Prom '(?m)^vigil_backend_failures_total\{backend="datadog"')

    # Rejected as malformed: dropped and counted, never retried.
    [System.IO.File]::WriteAllText("$root\mock\status", '400')
    [void](Invoke-Vigil @('run', 'emit'))
    Invoke-Tick
    Test-Equal 'rejected: datadog queue drained' '0' (Get-Queued 'datadog')
    Remove-Item -LiteralPath "$root\mock\status"
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'rejected: drop counted' 'yes' (Test-Prom '(?m)^vigil_spool_dropped_total\{backend="datadog".*reason="rejected"')

    # A hung sender is ended at its limit (4.5), recorded timed_out, and what
    # it was sending goes with a later sender: at least once, never lost. The
    # mock answers after 60 s, and each request may wait 30 s for it, as in
    # backends.sh; the test's limit is 3 s (22.4.7), not 5 minutes. With 5 s
    # a request, the sender gave up by itself after 15, and was recorded
    # failed where its ending came later than that. It came 13 seconds or
    # more after it was announced, twice, in the checks: the first ending
    # of a tree in a supervisor process compiles the helper that reads
    # the tree first (11.6), which takes 3.4 to 5.0 seconds on a fresh
    # runner with PowerShell 7 (backlog 85). The ending may be late by a
    # tick and that compile, and the check says how late: a minute at
    # most, where the sender would give up by itself after 90 seconds.
    [System.IO.File]::WriteAllText("$root\mock\delay", '60')
    $cfgPath = Join-Path $root 'config\vigil.config'
    [System.IO.File]::WriteAllText($cfgPath, ([System.IO.File]::ReadAllText($cfgPath) -replace '(?m)^timeout  = 5s(\r?)$', 'timeout  = 30s$1'))
    [void](Invoke-Vigil @('run', 'emit'))
    $senderState = Join-Path $root 'state\jobs\vigil_sender.state'
    $before = Get-StateValue $senderState 'run_id'
    # One tick, waiting for that process alone: capturing its output would
    # also wait for the sender, which inherits the output pipe.
    $tickAlone = {
        $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise', '--once')
        $p.WaitForExit()
    }
    $env:VIGIL_TEST_SENDER_LIMIT = '3'
    try { & $tickAlone }
    finally { Remove-Item Env:\VIGIL_TEST_SENDER_LIMIT }
    # A new sender run, then until it is concluded.
    for ($i = 0; $i -lt 60 -and (Get-StateValue $senderState 'run_id') -ceq $before; $i++) { Start-Sleep -Milliseconds 500 }
    $hungLimit = [long]"0$(Get-StateValue $senderState 'started_epoch')" + 3
    for ($i = 0; $i -lt 30 -and (Get-StateValue $senderState 'status') -ceq 'running'; $i++) {
        Start-Sleep -Seconds 2
        & $tickAlone
    }
    Test-Equal 'hung sender: recorded timed_out' 'timed_out' (Get-StateValue $senderState 'status')
    $hungLate = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $hungLimit
    Test-Equal 'hung sender: over within a minute of its limit' 'True' "$($hungLimit -gt 3 -and $hungLate -le 60)"
    [System.IO.File]::WriteAllText($cfgPath, ([System.IO.File]::ReadAllText($cfgPath) -replace '(?m)^timeout  = 30s(\r?)$', 'timeout  = 5s$1'))
    $supLog =(Get-ChildItem -LiteralPath "$root\logs\supervisor" -Filter '2*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
    Test-Equal 'hung sender: ended for its limit' 'True' ([string]($supLog -match 'job vigil_sender: run \S+ passed max_runtime'))
    if ((Get-StateValue $senderState 'status') -cne 'timed_out') {
        Write-Host "`nsender state:"; Write-Host ([System.IO.File]::ReadAllText($senderState))
        Write-Host 'supervisor log, last 15 lines:'; ($supLog -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 15) | ForEach-Object { Write-Host "  $_" }
        Write-Host 'sender log, last 10 lines:'
        Get-ChildItem -LiteralPath "$root\logs\jobs\vigil_sender" -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Select-Object -Last 10 | ForEach-Object { Write-Host "  $_" }
    }
    Remove-Item -LiteralPath "$root\mock\delay"
    Invoke-Tick
    Test-Equal 'hung sender: a later sender delivers' '0' ([string]([int](Get-Queued 'datadog') + [int](Get-Queued 'otel') + [int](Get-Queued 'splunk')))
    Test-Equal 'hung sender: and succeeds' 'succeeded' (Get-StateValue $senderState 'status')

    # The spool size cap (4.5): the HTTP backends down, three runs' events of
    # about 400 KB each queued for them, max_mb = 1. The oldest files go until
    # the queues fit, each counted as spool_full for its backend; the file
    # backend, still up, takes the count.
    [System.IO.File]::WriteAllText("$root\mock\status", '503')
    [System.IO.File]::AppendAllText("$root\config\vigil.config", "`n[spool]`nmax_mb = 1`n`n[job.fill]`nfile      = scripts\emit.cmd`nrun_every = 3650d`nbackends  = datadog, otel, splunk`n")
    $e = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $pad = 'x' * 900
    foreach ($r in 1, 2, 3) {
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt 400; $i++) { [void]$sb.Append("$e fill.x_$($i % 10) $i gauge host=it pad=$pad`n") }
        $f = "$root\spool\incoming\$($e + $r)-fill-r$r.events"
        [System.IO.File]::WriteAllText("$f.tmp", $sb.ToString())
        [System.IO.File]::Move("$f.tmp", $f)
    }
    Invoke-Tick
    $queuedFiles = @(Get-ChildItem -LiteralPath "$root\spool\backends" -Recurse -File -Filter '*.events')
    $queuedBytes = [long]0
    foreach ($q in $queuedFiles) { $queuedBytes += $q.Length }
    Test-Equal 'spool full: the queues fit in max_mb' 'True' ([string]($queuedBytes -le 1048576))
    Test-Equal 'spool full: the oldest dropped' '0' ([string]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-r1.events' }).Count)
    Test-Equal 'spool full: the newest kept' 'True' ([string]([bool]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-r3.events' }).Count))
    # Oldest first over every backend's queue, not one backend after another:
    # only the newest run's files fit, so no backend keeps the middle one.
    Test-Equal 'spool full: oldest first across the backends, none of the middle run kept' '0' ([string]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-r2.events' }).Count)
    Invoke-Tick
    Test-Equal 'spool full: the drop counted, by backend' 'yes' (Test-Prom '(?m)^vigil_spool_dropped_total\{backend="datadog".*reason="spool_full"\} [1-9]')

    # The age limit (4.5): the HTTP backends still down, max_age = 1h. A
    # run's file two hours old is dropped from every queue and counted as
    # too_old; one half an hour old waits. With max_age = 0s, nothing is too old.
    $cfgText = [System.IO.File]::ReadAllText("$root\config\vigil.config")
    [System.IO.File]::WriteAllText("$root\config\vigil.config", $cfgText.Replace("`nmax_mb = 1`n", "`nmax_mb = 1`nmax_age = 1h`n"))
    $e = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($a in @(@(7200, 'old'), @(1800, 'recent'))) {
        $f = "$root\spool\incoming\$($e - $a[0])-fill-$($a[1]).events"
        [System.IO.File]::WriteAllText("$f.tmp", "$($e - $a[0]) fill.age 1 gauge host=it`n")
        [System.IO.File]::Move("$f.tmp", $f)
    }
    Invoke-Tick
    $queuedFiles = @(Get-ChildItem -LiteralPath "$root\spool\backends" -Recurse -File -Filter '*.events')
    Test-Equal 'age limit: the file older than max_age dropped' '0' ([string]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-old.events' }).Count)
    Test-Equal 'age limit: the younger one kept, in each queue' '3' ([string]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-recent.events' }).Count)
    Invoke-Tick
    Test-Equal 'age limit: the drop counted as too_old, by backend' 'yes' (Test-Prom '(?m)^vigil_spool_dropped_total\{backend="otel".*reason="too_old"\} [1-9]')
    $cfgText = [System.IO.File]::ReadAllText("$root\config\vigil.config")
    [System.IO.File]::WriteAllText("$root\config\vigil.config", $cfgText.Replace("`nmax_age = 1h`n", "`nmax_age = 0s`n"))
    $f = "$root\spool\incoming\$($e - 7200)-fill-kept.events"
    [System.IO.File]::WriteAllText("$f.tmp", "$($e - 7200) fill.age 1 gauge host=it`n")
    [System.IO.File]::Move("$f.tmp", $f)
    Invoke-Tick
    $queuedFiles = @(Get-ChildItem -LiteralPath "$root\spool\backends" -Recurse -File -Filter '*.events')
    Test-Equal 'age limit: max_age = 0s keeps any age' '3' ([string]@($queuedFiles | Where-Object { $_.Name -clike '*-fill-kept.events' }).Count)
    Remove-Item -LiteralPath "$root\mock\status"

    # Backends down or hung never hold jobs back (4.5, VIGIL-009): a real
    # supervisor ticking every second, its sender stuck on backends that
    # answer only after 60 seconds, still starts a 1-second job on time. A
    # run here takes seconds, as each starts PowerShell (10.3): the slots in
    # between are skipped by overlap, never missed.
    [System.IO.File]::WriteAllText("$root\mock\delay", '60')
    [System.IO.File]::AppendAllText("$root\config\vigil.config", "`n[job.beat]`nfile      = scripts\emit.cmd`nrun_every = 1s`n")
    $beatSup = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
    Start-Sleep -Seconds 30
    if (-not $beatSup.HasExited) { Stop-Process -Id $beatSup.Id -Force }
    $beatSup.WaitForExit()
    $beatRuns = ([regex]::Matches(((Get-ChildItem -LiteralPath "$root\logs\jobs\beat" -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { Read-VShared $_.FullName }) -join ''), ' run start')).Count
    $beatLog = (Get-ChildItem -LiteralPath "$root\logs\supervisor" -Filter '2*.log' | ForEach-Object { Read-VShared $_.FullName }) -join ''
    $beatSlots = ([regex]::Matches($beatLog, 'job beat: (slot \S+ skipped|run \S+ started)')).Count
    Write-Host "        outage: $beatRuns runs, $beatSlots slots decided in 30 s"
    Test-Equal 'outage: jobs still run' 'True' "$($beatRuns -ge 1)"
    Test-Equal 'outage: scheduling goes on, a slot decided about every second' 'True' "$($beatSlots -ge 15)"
    Test-Equal 'outage: on time, no slot missed' 'False' "$($beatLog -match 'job beat: slot \S+ missed')"
    Test-Equal 'outage: the sender was held up meanwhile' 'True' "$([int](Get-Queued 'datadog') -gt 0)"
    Remove-Item -LiteralPath "$root\mock\delay"
    # Its last sender waits on the mock for up to its timeout.
    for ($i = 0; $i -lt 120 -and (Get-ChildItem -LiteralPath "$root\state\locks" -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }

    # The credentials are only ever in headers: never on disk outside the
    # secret store, and never in a URL.
    $leaks = foreach ($d in @('logs', 'state', 'spool', 'metrics')) {
        Get-ChildItem -LiteralPath (Join-Path $root $d) -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
            $t = Read-VShared $_.FullName
            $t.Contains($ddKey) -or $t.Contains($otelToken) -or $t.Contains($hecToken)
        } | ForEach-Object { $_.FullName }
    }
    Test-Equal 'no credential in logs, state, spool or metrics' '' ($leaks -join ' ')
    $paths = [regex]::Matches([System.IO.File]::ReadAllText("$root\mock\requests.log"), '"path": "([^"]*)"') | ForEach-Object { $_.Groups[1].Value }
    Test-Equal 'no credential in a URL' '' (@($paths | Where-Object { $_.Contains($ddKey) -or $_.Contains($otelToken) -or $_.Contains($hecToken) }) -join ' ')

    if ($script:fail -gt 0) {
        Write-Host "`nmock stderr:"
        Get-Content -LiteralPath "$root\mock\stderr"
        Write-Host "`nsender log:"
        Write-Host $log
    }
}
finally {
    if ($mock) { try { Stop-Process -Id $mock.Id -Force -ErrorAction Stop } catch { } }
    Remove-Item Env:\VIGIL_IT_DD_KEY -ErrorAction SilentlyContinue
    # Let a sender started by the last tick finish before cleaning up.
    Start-Sleep -Seconds 1
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
}

Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
