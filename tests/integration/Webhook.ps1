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
    Integration test: the webhook backend (SPECIFICATION.md 15.3) on Windows.
.DESCRIPTION
    Against mock-backend.py on 127.0.0.1: a post when a job's run ends
    differently from its last one, never twice for the same change, nothing
    for a job that has only ever succeeded, and a post that cannot be
    delivered waits in the queue. Twin of webhook.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool (22.4.8); precheck
# refuses it, so it is left out of precheck.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-webhook.$PID"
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
    param([string[]]$Arguments, [string]$At = $root)
    $batch = $env:VIGIL_TEST_SENDER_BATCH
    if ($Arguments[0] -ceq 'precheck') { $env:VIGIL_TEST_SENDER_BATCH = $null }
    try { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $At @Arguments 2>&1; $code = $LASTEXITCODE }
    finally { $env:VIGIL_TEST_SENDER_BATCH = $batch }
    return @{ Code = $code; Output = @($out | ForEach-Object { "$_" }) }
}

# A run of job $Job that exits $Rc, then a tick and its sender.
function Invoke-Run {
    param([string]$Job, [string]$Rc)
    [System.IO.File]::WriteAllText((Join-Path $root "rc.$Job"), "$Rc`r`n")
    [void](Invoke-Vigil @('run', $Job))
    [void](Invoke-Vigil @('supervise', '--once'))
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}

# The webhook's posts: @{ Line; Text; Time }, Line as
# job|outcome|previous|exit code|run id or -|whether content is text|X-Test.
function Get-Posts {
    $log = Join-Path $root 'mock\requests.log'
    foreach ($l in [System.IO.File]::ReadAllLines($log)) {
        if (-not $l.Trim()) { continue }
        $r = $l | ConvertFrom-Json
        if ($r.path -cne '/hook') { continue }
        $b = $r.body | ConvertFrom-Json
        $v = $b.vigil
        $h = ''
        foreach ($p in $r.headers.PSObject.Properties) { if ($p.Name -eq 'X-Test') { $h = $p.Value } }
        @{
            Line = (@($v.job, $v.outcome, $v.previous, $v.exit_code, $(if ($v.run_id) { 'run' } else { '-' }),
                    $(if ($b.content -ceq $b.text) { 'same' } else { 'differs' }), $h) -join '|')
            Text = $b.text
            # From the body as sent: PowerShell 7's ConvertFrom-Json turns an
            # ISO time into a date, which prints in the culture's format.
            Time = $(if ($r.body -cmatch '"time":"([^"]*)"') { $Matches[1] } else { '' })
        }
    }
}
function Get-Last { @(Get-Posts)[-1].Line }
function Get-Count { [string]@(Get-Posts).Count }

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
    [System.IO.File]::WriteAllText("$root\mock\requests.log", '')

    # The URL from the environment, as a chat tool's would be: it holds its secret.
    $env:VIGIL_IT_WEBHOOK = "http://127.0.0.1:$port/hook"
    $env:VIGIL_IT_HOOK_TOKEN = "hook-it-token-$PID"
    Set-Content -LiteralPath (Join-Path $root 'scripts\rc.cmd') -Encoding ASCII -Value @('@echo off', 'set /p rc=<"%~1"', 'exit /b %rc%')
    # The jobs are run by hand, never by their schedule: with run_every = 1h
    # a slot came due when the suite ran across the top of an hour, the tick
    # ran the job itself, with no exit code to read yet, and its "first
    # run" was no longer the first.
    [System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), @"
[vigil]
instance = wh

[scheduler]
tick = 1s

[backend.alerts]
type         = webhook
endpoint     = env:VIGIL_IT_WEBHOOK
header_name  = X-Test
header_value = env:VIGIL_IT_HOOK_TOKEN
timeout      = 5s

[job.flaky]
file      = scripts\rc.cmd
arg       = $root\rc.flaky
run_every = 3650d

[job.newbad]
file      = scripts\rc.cmd
arg       = $root\rc.newbad
run_every = 3650d
"@)
    $token = "hook-it-token-$PID"

    Write-Host '== the configuration'
    Test-Equal 'precheck passes' '0' "$((Invoke-Vigil @('precheck')).Code)"

    Write-Host '== on a change, never twice'
    Invoke-Run 'flaky' '0'
    Test-Equal 'a first success: nothing posted' '0' (Get-Count)
    Test-Equal 'its outcome is kept' 'flaky succeeded' "$(([System.IO.File]::ReadAllText((Join-Path $root 'state\backends\alerts.jobs'))).Trim())"
    Invoke-Run 'flaky' '0'
    Test-Equal 'a second success: nothing posted' '0' (Get-Count)
    Invoke-Run 'flaky' '2'
    Test-Equal 'a failure after a success: posted' "flaky|failed|succeeded|2|run|same|$token" (Get-Last)
    Test-Equal 'when the run ended, in UTC' 'True' ([string]("$(@(Get-Posts)[-1].Time)" -cmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'))
    Test-Equal 'said for a person' 'True' ([string](@(Get-Posts)[-1].Text -cmatch '^vigil: flaky on \S+ is now failed \(exit code 2\), was succeeded$'))
    Invoke-Run 'flaky' '2'
    Test-Equal 'the same failure again: nothing more' '1' (Get-Count)
    Invoke-Run 'flaky' '0'
    Test-Equal 'the recovery: posted' "flaky|succeeded|failed||run|same|$token" (Get-Last)
    Invoke-Run 'newbad' '3'
    Test-Equal "a job's first run, failing: posted, with no previous" "newbad|failed||3|run|same|$token" (Get-Last)
    Test-Equal 'three posts in all' '3' (Get-Count)

    Write-Host '== a webhook that is down'
    [System.IO.File]::WriteAllText((Join-Path $root 'mock\status'), '500')
    Invoke-Run 'flaky' '2'
    Test-Equal 'the post was tried' '4' (Get-Count)
    Test-Equal 'the backend backs off' 'True' ([string](Test-Path -LiteralPath (Join-Path $root 'state\backends\alerts.state')))
    Test-Equal 'the change waits in the queue' 'True' ([string](@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\backends\alerts') -Filter '*-flaky-*' -ErrorAction SilentlyContinue).Count -gt 0))
    Test-Equal 'and is not taken as said' 'flaky succeeded' "$(@([System.IO.File]::ReadAllLines((Join-Path $root 'state\backends\alerts.jobs')) | Where-Object { $_ -like 'flaky *' })[0])"
    Remove-Item -LiteralPath (Join-Path $root 'mock\status')
    Start-Sleep -Seconds 6
    [void](Invoke-Vigil @('supervise', '--once'))
    for ($i = 0; $i -lt 120 -and (Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'back up: the change is posted' "flaky|failed|succeeded|2|run|same|$token" (Get-Last)
    Test-Equal 'once' '5' (Get-Count)
    Test-Equal 'the queue is empty' '0' ([string]@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\backends\alerts') -ErrorAction SilentlyContinue).Count)
    Test-Equal 'no backoff left' 'False' ([string](Test-Path -LiteralPath (Join-Path $root 'state\backends\alerts.state')))

    Write-Host '== validation'
    $v = Join-Path $root 'v'
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $v 'config'))
    $vcfg = Join-Path $v 'config\vigil.config'
    [System.IO.File]::WriteAllText($vcfg, "[backend.alerts]`ntype = webhook`n")
    Test-Equal "a webhook needs 'endpoint'" 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -match "needs 'endpoint' \(E_KEY_REQUIRED\)" }).Count -gt 0))
    [System.IO.File]::WriteAllText($vcfg, "[backend.alerts]`ntype = webhook`nendpoint = http://example.com/hook`n")
    Test-Equal 'plain http only to this host' 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -match "'endpoint' must start with https:// \(E_URL\)" }).Count -gt 0))
    [System.IO.File]::WriteAllText($vcfg, "[backend.alerts]`ntype = webhook`nendpoint = https://hooks.example.com/abc`n")
    Test-Equal 'an https URL is valid' 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -ceq '  no problems' }).Count -gt 0))
}
finally {
    if ($mock) { try { Stop-Process -Id $mock.Id -Force -ErrorAction Stop } catch { } }
    Remove-Item Env:\VIGIL_IT_WEBHOOK, Env:\VIGIL_IT_HOOK_TOKEN -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
