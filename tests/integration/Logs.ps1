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
    Integration test: forwarding Vigil's own logs (SPECIFICATION.md 13.4) on
    Windows.
.DESCRIPTION
    Runs against mock-backend.py as an OTLP/HTTP receiver on this host. What
    is forwarded and what stays local, checkpoints that move only on
    acceptance, every failure the destination can give, and every kind of
    gap. The twin of logs.sh.

    Needs Python.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8); precheck refuses it, so it is left out of precheck.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-logs.$PID"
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
    param([string[]]$Arguments)
    # precheck refuses VIGIL_TEST_SENDER_BATCH (22.4.8).
    $batch = $env:VIGIL_TEST_SENDER_BATCH
    if ($Arguments[0] -ceq 'precheck') { $env:VIGIL_TEST_SENDER_BATCH = $null }
    try { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1; $code = $LASTEXITCODE }
    finally { $env:VIGIL_TEST_SENDER_BATCH = $batch }
    return @{ Code = $code; Output = @($out | ForEach-Object { "$_" }) }
}

# One supervisor tick, then wait (up to 60s) for the workers it started.
function Invoke-Tick {
    [void](Invoke-Vigil @('supervise', '--once'))
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^vigil_(logs|sender)\.' })) { return }
        Start-Sleep -Milliseconds 500
    }
}

# A forwarder run now: its schedule and any backoff are forgotten.
function Invoke-Forward {
    $p = Join-Path $root 'state\logs\forwarder.state'
    if (Test-Path -LiteralPath $p) {
        $t = [System.IO.File]::ReadAllText($p)
        $t = $t -replace '(?m)^checked_epoch = .*$', 'checked_epoch = 0' -replace '(?m)^next_try = .*$', 'next_try = 0' -replace '(?m)^total = .*$', 'total = 0'
        [System.IO.File]::WriteAllText($p, $t)
    }
    Invoke-Tick
}

# How many requests the mock received holding the text.
function Get-Received {
    param([string]$Text)
    $n = 0
    foreach ($l in [System.IO.File]::ReadAllLines("$root\mock\requests.log")) { if ($l.Contains($Text)) { $n++ } }
    return [string]$n
}
function Clear-Requests { [System.IO.File]::WriteAllText("$root\mock\requests.log", '') }
function Get-Field {
    param([string]$Key)
    $p = Join-Path $root 'state\jobs\vigil_logs.state'
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($p)) { if ($l -cmatch "^$Key +=( (.*))?$") { return $Matches[2] } }
    return ''
}
# What a log holds, read beside whatever has it open: a worker of a job
# that is still running opens the job's log to write to it.
function Read-Shared {
    param([string]$Path)
    $fs = New-Object System.IO.FileStream -ArgumentList $Path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]'ReadWrite, Delete')
    try { return (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
}
function Test-Prom {
    param([string]$Pattern)
    return [string]([System.IO.File]::ReadAllText("$root\metrics\vigil.prom") -cmatch "(?m)$Pattern")
}
function Get-JobLog {
    param([string]$Job)
    return @(Get-ChildItem -LiteralPath "$root\logs\jobs\$Job" -Filter '*.log' | Sort-Object Name)[-1].FullName
}
function Get-Checkpoint {
    return @(Get-ChildItem -LiteralPath "$root\state\logs" -Filter '*chatty*.checkpoint')[0].FullName
}
function Write-Text {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text.Replace("`r`n", "`n"))
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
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
    for ($i = 0; $i -lt 600 -and -not (Test-Path -LiteralPath $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    $port = if (Test-Path -LiteralPath $portFile) { [System.IO.File]::ReadAllText($portFile).Trim() } else { '' }
    Test-Equal 'mock started' 'True' ([string][bool]$port)
    if (-not $port) { Get-Content -LiteralPath "$root\mock\stderr"; throw 'the mock did not start' }
    Clear-Requests

    $token = "logs-token-$PID"
    $env:VIGIL_IT_LOGS_AUTH = "Bearer $token"
    Set-Content -LiteralPath "$root\scripts\chatty.cmd" -Value @('@echo off', 'echo hello from chatty', 'echo chatty on stderr 1>&2')
    Set-Content -LiteralPath "$root\scripts\quiet.cmd" -Value @('@echo off', 'echo private output of quiet')

    $config = {
        param([string]$Dest, [string]$Extra)
        return @"
[vigil]
instance = lg

[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

[log_forward]
destination = $Dest
include     = supervisor, run, stdout
check_every = 1s
$Extra

[log_destination.ops]
type         = otel
endpoint     = http://127.0.0.1:$port/v1/logs
header_name  = Authorization
header_value = env:VIGIL_IT_LOGS_AUTH
timeout      = 5s

[log_destination.other]
type     = otel
endpoint = http://127.0.0.1:$port/other/v1/logs

[log_destination.hec]
type     = splunk
endpoint = http://127.0.0.1:$port
token    = env:VIGIL_IT_HEC_TOKEN
timeout  = 5s

[log_destination.dd]
type     = datadog
endpoint = http://127.0.0.1:$port
api_key  = env:VIGIL_IT_DD_KEY
timeout  = 5s

[job.chatty]
file      = scripts\chatty.cmd
run_every = 3650d

[job.quiet]
file           = scripts\quiet.cmd
run_every      = 3650d
forward_output = false
"@
    }
    $cfg = Join-Path $root 'config\vigil.config'
    $env:VIGIL_IT_HEC_TOKEN = "hec-it-$PID"
    $env:VIGIL_IT_DD_KEY = "dd-it-$PID"
    Write-Text $cfg (& $config 'ops' '')

    Test-Equal 'precheck' '0' ([string](Invoke-Vigil @('precheck')).Code)
    [void](Invoke-Vigil @('run', 'chatty'))
    [void](Invoke-Vigil @('run', 'quiet'))
    Invoke-Tick
    Invoke-Tick

    # What reaches the destination.
    $sent = [System.IO.File]::ReadAllText("$root\mock\requests.log")
    Test-Equal 'delivered' 'succeeded' (Get-Field 'status')
    Test-Equal 'the OTLP logs path' 'True' ([string]$sent.Contains('"path": "/v1/logs"'))
    Test-Equal 'the credential in its header' 'True' ([string]$sent.Contains("`"Authorization`": `"Bearer $token`""))
    Test-Equal 'stdout, as asked' '1' (Get-Received 'hello from chatty')
    Test-Equal 'the job and run named' 'True' ([string]$sent.Contains('\"key\":\"job\",\"value\":{\"stringValue\":\"chatty\"}'))
    Test-Equal 'run lines' 'True' ([string]$sent.Contains('\"stringValue\":\"end succeeded in'))
    Test-Equal 'supervisor lines' 'True' ([string]$sent.Contains('\"category\",\"value\":{\"stringValue\":\"supervisor\"}'))
    Test-Equal 'the resource' 'True' ([string]$sent.Contains('\"key\":\"instance\",\"value\":{\"stringValue\":\"lg\"}'))
    Test-Equal 'the revision' 'True' ([string]$sent.Contains('\"key\":\"config.revision\"'))
    Test-Equal 'one stream per instance: service.instance.id = host/instance' 'True' ([string]($sent -cmatch 'service\.instance\.id\\",\\"value\\":\{\\"stringValue\\":\\"[a-z0-9._-]+/lg\\"'))
    Test-Equal 'stderr stays local: not in include' '0' (Get-Received 'chatty on stderr')
    Test-Equal 'forward_output = false stays local' '0' (Get-Received 'private output of quiet')
    Test-Equal 'but the job''s run lines go' 'True' ([string]$sent.Contains('\"key\":\"job\",\"value\":{\"stringValue\":\"quiet\"}'))
    Test-Equal 'local logs untouched' 'True' ([string][System.IO.File]::ReadAllText((Get-JobLog 'quiet')).Contains('private output of quiet'))
    Test-Equal 'a checkpoint per file' 'True' ([string][bool](Get-Checkpoint))
    # The forwarder's own count reaches the metrics by a sender after it.
    # Once in the checks it was not there after the two ticks above, and
    # never again in 108 rounds (backlog 86): a count lost would never be
    # there; one a sender started just before the forwarder ended missed
    # is there a tick later. Up to three more ticks, and how many it took
    # is said.
    $more = 0
    while ($more -lt 3 -and (Test-Prom '^vigil_logs_records_sent_total') -cne 'True') { Invoke-Tick; $more++ }
    if ($more -gt 0) { Write-Host "        metrics: the forwarder's count came $more tick(s) late" }
    Test-Equal 'metrics: records sent' 'True' (Test-Prom '^vigil_logs_records_sent_total')
    Test-Equal 'metrics: enabled' 'True' (Test-Prom '^vigil_logs_enabled')

    # Nothing is sent twice.
    Invoke-Forward
    Test-Equal 'not sent twice' '1' (Get-Received 'hello from chatty')

    # The forwarder's own log is never forwarded.
    Test-Equal 'its own log stays local' '0' (Get-Received 'vigil_logs/')

    # A failing destination keeps what it has not taken, and backs off.
    $log = Get-JobLog 'chatty'
    $line = '2026-10-30T15:07:35Z 20261030T150733Z-1 out'
    [System.IO.File]::WriteAllText("$root\mock\status", '503')
    [System.IO.File]::AppendAllText($log, "$line after the outage`n")
    Invoke-Forward
    Test-Equal '503: fetch failed' 'failed' (Get-Field 'status')
    Test-Equal '503: reason' 'True' ([string](Get-Field 'reason').Contains('HTTP 503'))
    Test-Equal '503: backoff recorded' 'False' ([string]([System.IO.File]::ReadAllText("$root\state\logs\forwarder.state") -cmatch '(?m)^next_try = 0$'))
    Invoke-Tick
    Invoke-Tick
    Test-Equal '503: counted' 'True' (Test-Prom '^vigil_logs_failures_total.*reason="unreachable"')
    Test-Equal '503: pending' 'True' (Test-Prom '^vigil_logs_pending_bytes')
    Remove-Item -LiteralPath "$root\mock\status"
    Clear-Requests
    Invoke-Forward
    Test-Equal 'recovered: resent' '1' (Get-Received 'after the outage')

    # A line goes with the revision and tags active when it was written, not
    # when it is sent (13.4.2): one written before a change and one after,
    # held back together by an outage, arrive in two requests, each with its own.
    $cfg = "$root\config\vigil.config"
    $iso = { [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }
    [System.IO.File]::AppendAllText($cfg, "`n[tags]`nwave = first`n")
    Invoke-Tick
    Start-Sleep -Seconds 2
    [System.IO.File]::WriteAllText("$root\mock\status", '503')
    [System.IO.File]::AppendAllText($log, "$(& $iso) 20261030T150733Z-1 out written under the first`n")
    Invoke-Forward
    Start-Sleep -Seconds 2
    [System.IO.File]::WriteAllText($cfg, ([System.IO.File]::ReadAllText($cfg) -creplace '(?m)^wave = first$', 'wave = second'))
    Invoke-Tick
    Start-Sleep -Seconds 2
    [System.IO.File]::AppendAllText($log, "$(& $iso) 20261030T150733Z-1 out written under the second`n")
    Remove-Item -LiteralPath "$root\mock\status"
    Clear-Requests
    Invoke-Forward
    $hl = @([System.IO.File]::ReadAllLines("$root\state\config.history") | Where-Object { $_ })
    $rev1 = if ($hl.Count -ge 2) { $hl[$hl.Count - 2].Split(' ')[1] } else { '' }
    $rev2 = if ($hl.Count -ge 1) { $hl[$hl.Count - 1].Split(' ')[1] } else { '' }
    $reqs = [System.IO.File]::ReadAllLines("$root\mock\requests.log")
    $with = { param([string]$A, [string]$B) [string]@($reqs | Where-Object { $_.Contains($A) -and $_.Contains($B) }).Count }
    Test-Equal 'revision at writing: the change is in the history' 'True' ([string]($rev1 -and $rev2 -and $rev1 -cne $rev2))
    Test-Equal 'revision at writing: the first line has the first tags' '1' (& $with 'written under the first' '\"stringValue\":\"first\"')
    Test-Equal 'revision at writing: and the first revision' '1' (& $with 'written under the first' $rev1)
    Test-Equal 'revision at writing: the second line has the second tags' '1' (& $with 'written under the second' '\"stringValue\":\"second\"')
    Test-Equal 'revision at writing: and the second revision' '1' (& $with 'written under the second' $rev2)
    Test-Equal 'revision at writing: in separate requests' '0' (& $with 'written under the first' 'written under the second')

    # A destination that hangs never holds the jobs back, and a forwarder
    # killed mid-send loses nothing (13.4): the next one sends from the
    # checkpoint. A real supervisor runs a 1-second job meanwhile; a run here
    # takes seconds, as each starts PowerShell (10.3).
    [System.IO.File]::WriteAllText("$root\mock\delay", '60')
    [System.IO.File]::AppendAllText($log, "2026-10-30T15:07:36Z 20261030T150733Z-1 out while it hangs`n")
    Write-Text $cfg (& $config 'ops' '')
    [System.IO.File]::AppendAllText($cfg, "`n[job.beat]`nfile      = scripts\quiet.cmd`nrun_every = 1s`n")
    $lsup = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
    $started = [DateTime]::UtcNow
    for ($i = 0; $i -lt 120 -and -not (Get-ChildItem -LiteralPath "$root\state\locks" -Filter 'vigil_logs.*' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
    for ($i = 0; $i -lt 40 -and -not ((Get-Field 'status') -ceq 'running' -and (Get-Field 'worker_pid')); $i++) { Start-Sleep -Milliseconds 250 }
    Start-Sleep -Seconds 1
    $fwd = Get-Field 'worker_pid'
    if ($fwd) { Stop-Process -Id ([int]$fwd) -Force -ErrorAction SilentlyContinue }
    Test-Equal 'hung: the forwarder was killed mid-send' 'True' "$([bool]$fwd)"
    while (([DateTime]::UtcNow - $started).TotalSeconds -lt 30) { Start-Sleep -Seconds 1 }
    if (-not $lsup.HasExited) { Stop-Process -Id $lsup.Id -Force }
    $lsup.WaitForExit()
    # The job's workers go on when the supervisor stops, and one may be
    # writing to the job's log at this moment: a plain open of the log
    # then fails, "being used by another process", and no check after it
    # is run. One round of the suite's repeats on the runners ended on
    # those words, and did not say where (backlog 86, 17); here is where
    # a worker is at work.
    $beatRuns = ([regex]::Matches(((Get-ChildItem -LiteralPath "$root\logs\jobs\beat" -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { Read-Shared $_.FullName }) -join ''), ' run start')).Count
    $hungLog = (Get-ChildItem -LiteralPath "$root\logs\supervisor" -Filter '2*.log' | ForEach-Object { Read-Shared $_.FullName }) -join ''
    $beatSlots = ([regex]::Matches($hungLog, 'job beat: (slot \S+ skipped|run \S+ started)')).Count
    Write-Host "        hung: $beatRuns runs, $beatSlots slots decided in 30 s"
    Test-Equal 'hung: jobs still run' 'True' "$($beatRuns -ge 1)"
    Test-Equal 'hung: scheduling goes on, a slot decided about every second' 'True' "$($beatSlots -ge 15)"
    Test-Equal 'hung: on time, no slot missed' 'False' "$($hungLog -match 'job beat: slot \S+ missed')"
    Remove-Item -LiteralPath "$root\mock\delay"
    Clear-Requests
    for ($i = 0; $i -lt 10 -and [int](Get-Received 'while it hangs') -lt 1; $i++) { Invoke-Forward; Start-Sleep -Seconds 1 }
    Test-Equal 'killed: nothing lost, sent from the checkpoint' 'True' "$([int](Get-Received 'while it hangs') -ge 1)"
    Write-Text $cfg (& $config 'ops' '')

    # A rejected login is reported as such.
    [System.IO.File]::WriteAllText("$root\mock\status", '401')
    Invoke-Forward
    Test-Equal '401: reported' 'True' ([string](Get-Field 'reason').Contains('permission denied'))
    Remove-Item -LiteralPath "$root\mock\status"
    Invoke-Forward

    # Accepted in part: only the leading records count.
    [System.IO.File]::AppendAllText($log, "$line part one`n$line part two`n")
    [System.IO.File]::WriteAllText("$root\mock\reply", '{"partialSuccess":{"rejectedLogRecords":1}}')
    Clear-Requests
    Invoke-Forward
    Test-Equal 'partial: reported' 'True' ([string](Get-Field 'reason').Contains('rejected 1 of'))
    Remove-Item -LiteralPath "$root\mock\reply"
    Clear-Requests
    Invoke-Forward
    Test-Equal 'partial: the rest retried' '0' (Get-Received 'part one')
    Test-Equal 'partial: the last record resent' '1' (Get-Received 'part two')

    # An answer Vigil cannot interpret is a failure, never a success.
    [System.IO.File]::AppendAllText($log, "$line not understood`n")
    [System.IO.File]::WriteAllText("$root\mock\reply", '<html>ok</html>')
    Invoke-Forward
    Test-Equal 'invalid response: failed' 'True' ([string](Get-Field 'reason').Contains('not OTLP'))
    Remove-Item -LiteralPath "$root\mock\reply"
    Clear-Requests
    Invoke-Forward
    Test-Equal 'invalid response: resent' '1' (Get-Received 'not understood')

    # An incomplete last line waits for its newline.
    [System.IO.File]::AppendAllText($log, "$line half a")
    Clear-Requests
    Invoke-Forward
    Test-Equal 'incomplete line: held back' '0' (Get-Received 'half a')
    [System.IO.File]::AppendAllText($log, " line`n")
    Invoke-Forward
    Test-Equal 'incomplete line: sent whole' '1' (Get-Received 'half a line')

    # Gaps: an unreadable checkpoint sends the file again.
    Clear-Requests
    [System.IO.File]::WriteAllText((Get-Checkpoint), "garbage`n")
    Invoke-Forward
    Test-Equal 'checkpoint reset: sent again' 'True' ([string]((Get-Received 'hello from chatty') -cne '0'))
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'checkpoint reset: reported' 'True' (Test-Prom '^vigil_logs_gaps_total.*reason="checkpoint_reset"')

    # A checkpoint that cannot be read at all: the same, from the start (13.4.4).
    Clear-Requests
    $ck = Get-Checkpoint
    [void](& icacls.exe $ck /deny "$([Environment]::UserName):(RD)" 2>&1)
    Invoke-Forward
    Test-Equal 'checkpoint unreadable: sent again' 'True' ([string]((Get-Received 'hello from chatty') -cne '0'))
    # Written anew, not over the old one: File.Replace would have kept its
    # ACL, and the file would be sent from its start on every run (backlog 76).
    $readable = try { [void][System.IO.File]::ReadAllText($ck); $true } catch { $false }
    Test-Equal 'checkpoint unreadable: written anew' 'True' ([string]$readable)
    # Given back all the same, so a failure here does not spill into the rest.
    [void](& icacls.exe $ck /reset 2>&1)

    # A forwarder state with failures and next_try that are not numbers: read
    # as none, and the run goes ahead (13.4.3).
    [System.IO.File]::AppendAllText($log, "$line after a damaged state`n")
    Write-Text "$root\state\logs\forwarder.state" "[forwarder]`ndestination = ops`nfailures = many`nnext_try = soon`nchecked_epoch = 0`ntotal = 0`n"
    Clear-Requests
    Invoke-Tick
    $fs = [System.IO.File]::ReadAllText("$root\state\logs\forwarder.state")
    Test-Equal 'damaged state: sent' '1' (Get-Received 'after a damaged state')
    Test-Equal 'damaged state: no failures' 'True' ([string]($fs -cmatch '(?m)^failures = 0$'))
    Test-Equal 'damaged state: no backoff' 'True' ([string]($fs -cmatch '(?m)^next_try = 0$'))

    # A file replaced under its checkpoint.
    Clear-Requests
    [System.IO.File]::WriteAllText($log, "$line a new first line`n")
    Invoke-Forward
    Test-Equal 'replaced: sent from the start' '1' (Get-Received 'a new first line')
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'replaced: reported' 'True' (Test-Prom '^vigil_logs_gaps_total.*reason="replaced"')

    # A file deleted before it was all delivered.
    [System.IO.File]::WriteAllText("$root\mock\status", '503')
    [System.IO.File]::AppendAllText($log, "$line never delivered`n")
    Invoke-Forward
    $ck = Get-Checkpoint
    [System.IO.File]::WriteAllText($ck, ([System.IO.File]::ReadAllText($ck) -replace '(?m)^size .*$', 'size        = 999999'))
    Remove-Item -LiteralPath $log, "$root\mock\status"
    Invoke-Forward
    Test-Equal 'deleted: checkpoint removed' 'False' ([string](Test-Path -LiteralPath $ck))
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'deleted: reported' 'True' (Test-Prom '^vigil_logs_gaps_total.*reason="deleted"')

    # A new destination starts at the end of every file.
    [void](Invoke-Vigil @('run', 'chatty'))
    Write-Text $cfg (& $config 'other' '')
    Clear-Requests
    Invoke-Tick
    Invoke-Forward
    Test-Equal 'destination changed: no history' '0' (Get-Received 'hello from chatty')
    Invoke-Tick
    Test-Equal 'destination changed: reported' 'True' (Test-Prom '^vigil_logs_gaps_total.*reason="destination_changed"')
    [void](Invoke-Vigil @('run', 'chatty'))
    Invoke-Forward
    Test-Equal 'destination changed: new lines go there' 'True' ([string]([System.IO.File]::ReadAllText("$root\mock\requests.log").Contains('"path": "/other/v1/logs"')))

    # Splunk's HEC, with each answer it can give.
    Write-Text $cfg (& $config 'hec' '')
    Invoke-Tick
    Invoke-Forward
    [void](Invoke-Vigil @('run', 'chatty'))
    Clear-Requests
    Invoke-Forward
    Test-Equal 'splunk: delivered' 'succeeded' (Get-Field 'status')
    Test-Equal 'splunk: the HEC path' 'True' ([string]((Get-Received '"path": "/services/collector/event"') -cne '0'))
    Test-Equal 'splunk: the token in its header' 'True' ([string]((Get-Received "`"Authorization`": `"Splunk $env:VIGIL_IT_HEC_TOKEN`"") -cne '0'))
    Test-Equal 'splunk: the record' 'True' ([string]((Get-Received '\"sourcetype\":\"vigil:log\"') -cne '0'))
    Test-Equal 'splunk: the job named' 'True' ([string]((Get-Received '\"job\":\"chatty\"') -cne '0'))
    Test-Equal 'splunk: tags as fields' 'True' ([string]((Get-Received '\"instance\":\"lg\"') -cne '0'))
    Test-Equal 'splunk: events one after another' '0' (Get-Received '}},{')

    [void](Invoke-Vigil @('run', 'chatty'))
    [System.IO.File]::WriteAllText("$root\mock\status", '400')
    [System.IO.File]::WriteAllText("$root\mock\reply", '{"text":"Invalid data format","code":6,"invalid-event-number":1}')
    Invoke-Forward
    Test-Equal 'splunk: refused' 'True' ([string](Get-Field 'reason').Contains('HTTP 400'))
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'splunk: refusal reported' 'True' (Test-Prom '^vigil_logs_failures_total.*reason="rejected"')
    [System.IO.File]::WriteAllText("$root\mock\status", '200')
    [System.IO.File]::WriteAllText("$root\mock\reply", '{"text":"Server is busy","code":9}')
    Invoke-Forward
    Test-Equal 'splunk: 200 without code 0 is not accepted' 'True' ([string](Get-Field 'reason').Contains('not HEC'))
    [System.IO.File]::WriteAllText("$root\mock\status", '403')
    [System.IO.File]::WriteAllText("$root\mock\reply", '{"text":"Token disabled","code":1}')
    Invoke-Forward
    Test-Equal 'splunk: a bad token' 'True' ([string](Get-Field 'reason').Contains('permission denied'))
    Remove-Item -LiteralPath "$root\mock\status", "$root\mock\reply"
    Clear-Requests
    Invoke-Forward
    Test-Equal 'splunk: nothing refused is lost' 'succeeded' (Get-Field 'status')
    Test-Equal 'splunk: resent whole' 'True' ([string]((Get-Received 'hello from chatty') -cne '0'))

    # Datadog's logs intake.
    Write-Text $cfg (& $config 'dd' '')
    Invoke-Tick
    Invoke-Forward
    [void](Invoke-Vigil @('run', 'chatty'))
    Clear-Requests
    Invoke-Forward
    Test-Equal 'datadog: delivered' 'succeeded' (Get-Field 'status')
    Test-Equal 'datadog: the intake path' 'True' ([string]((Get-Received '"path": "/api/v2/logs"') -cne '0'))
    Test-Equal 'datadog: the key in its header' 'True' ([string]((Get-Received "`"DD-API-KEY`": `"$env:VIGIL_IT_DD_KEY`"") -cne '0'))
    Test-Equal 'datadog: the record' 'True' ([string]((Get-Received '\"ddsource\":\"vigil\"') -cne '0'))
    Test-Equal 'datadog: tags' 'True' ([string]((Get-Received 'instance:lg,') -cne '0'))
    Test-Equal 'datadog: the revision' 'True' ([string]((Get-Received 'config.revision:') -cne '0'))
    [void](Invoke-Vigil @('run', 'chatty'))
    [System.IO.File]::WriteAllText("$root\mock\status", '413')
    Invoke-Forward
    Test-Equal 'datadog: too large is refused' 'True' ([string](Get-Field 'reason').Contains('HTTP 413'))
    Remove-Item -LiteralPath "$root\mock\status"

    # Turned off, nothing more is forwarded.
    Write-Text $cfg (& $config 'ops' 'enabled     = false')
    Invoke-Tick
    [void](Invoke-Vigil @('run', 'chatty'))
    Clear-Requests
    Invoke-Forward
    Test-Equal 'disabled: nothing sent' '0' ([string]@([System.IO.File]::ReadAllLines("$root\mock\requests.log")).Count)

    # Retention: old files go, whole, by the job's own setting if it has one.
    [System.IO.File]::AppendAllText($cfg, "`nlog_retain_days = 99999`n`n[log]`nretain_days = 3`n")
    [void](New-Item -ItemType Directory -Force -Path "$root\logs\jobs\gone")
    foreach ($f in @('supervisor\2020-01-01.log', 'supervisor\2020-01-01.1.log', 'jobs\chatty\2020-01-01.log', 'jobs\quiet\2020-01-01.log', 'jobs\gone\2020-01-01.log')) {
        [System.IO.File]::WriteAllText("$root\logs\$f", "old`n")
    }
    Invoke-Tick
    Test-Equal 'retention: old supervisor log' 'False' ([string](Test-Path -LiteralPath "$root\logs\supervisor\2020-01-01.log"))
    Test-Equal 'retention: its numbered part' 'False' ([string](Test-Path -LiteralPath "$root\logs\supervisor\2020-01-01.1.log"))
    Test-Equal 'retention: old job log' 'False' ([string](Test-Path -LiteralPath "$root\logs\jobs\chatty\2020-01-01.log"))
    Test-Equal 'retention: a job no longer configured' 'False' ([string](Test-Path -LiteralPath "$root\logs\jobs\gone\2020-01-01.log"))
    Test-Equal 'retention: log_retain_days wins' 'True' ([string](Test-Path -LiteralPath "$root\logs\jobs\quiet\2020-01-01.log"))
    Test-Equal 'retention: today''s log stays' 'True' ([string](Test-Path -LiteralPath "$root\logs\supervisor\$((Get-Date).ToString('yyyy-MM-dd')).log"))
    Test-Equal 'retention: the status file stays' 'True' ([string](Test-Path -LiteralPath "$root\logs\supervisor\jobs.log"))

    # The size cap: writing continues in the next file, and nothing is cut.
    [System.IO.File]::WriteAllText($cfg, [System.IO.File]::ReadAllText($cfg).Replace("retain_days = 3`n", "retain_days = 3`nmax_file_mb = 1`n"))
    $today = (Get-Date).ToString('yyyy-MM-dd')
    $log = "$root\logs\jobs\chatty\$today.log"
    [System.IO.File]::AppendAllText($log, (New-Object string 'x', 1100000))
    $size = (Get-Item -LiteralPath $log).Length
    [void](Invoke-Vigil @('run', 'chatty'))
    Test-Equal 'size cap: a full file is left alone' ([string]$size) ([string](Get-Item -LiteralPath $log).Length)
    Test-Equal 'size cap: the run went to the next file' 'True' ([string][System.IO.File]::ReadAllText("$root\logs\jobs\chatty\$today.1.log").Contains('run start'))
    $slog = "$root\logs\supervisor\$today.log"
    [System.IO.File]::AppendAllText($slog, (New-Object string 'x', 1100000) + "`n")
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'size cap: the supervisor moves on too' 'True' ([string]((Test-Path -LiteralPath "$root\logs\supervisor\$today.1.log") -and (Get-Item -LiteralPath "$root\logs\supervisor\$today.1.log").Length -gt 0))

    # The credential is only ever in a header.
    $leaks = foreach ($d in @('logs', 'state', 'spool', 'metrics')) {
        Get-ChildItem -LiteralPath (Join-Path $root $d) -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
            [System.IO.File]::ReadAllText($_.FullName).Contains($token)
        } | ForEach-Object { $_.FullName }
    }
    Test-Equal 'no credential in logs, state, spool or metrics' '' ($leaks -join ' ')

    if ($script:fail -gt 0) {
        Write-Host "`nforwarder log:"
        Get-ChildItem -LiteralPath "$root\logs\jobs\vigil_logs" -Filter '*.log' -ErrorAction SilentlyContinue |
            ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Select-Object -Last 30
        Write-Host "`nforwarder state:"
        Get-Content -LiteralPath "$root\state\logs\forwarder.state", "$root\state\jobs\vigil_logs.state" -ErrorAction SilentlyContinue
    }
}
finally {
    if ($mock) { try { Stop-Process -Id $mock.Id -Force -ErrorAction Stop } catch { } }
    Remove-Item Env:\VIGIL_IT_LOGS_AUTH -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
}

Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
