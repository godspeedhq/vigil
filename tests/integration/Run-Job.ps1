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
    Integration test: "vigil run <job>" end to end on Windows
    (SPECIFICATION.md 4.3).
.DESCRIPTION
    Builds a throwaway install root, runs real jobs through the real
    command, and checks the exit code, state file, spool events, job log and
    lock files of each run. The twin of run-job.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-it.$PID"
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

function Get-StateValue {
    param([string]$Path, [string]$Key)
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return $null
}

function Invoke-Vigil {
    param([string[]]$Arguments)
    # Expected messages on stderr must not stop the test (CI runs with Stop).
    $ErrorActionPreference = 'Continue'
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1
    return @{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'))
$scripts = Join-Path $root 'scripts'
Set-Content -LiteralPath (Join-Path $scripts 'ok.ps1') -Value @(
    'Write-Output "starting"', 'Write-Output "metric rows 5 table=orders"', 'Write-Output "metric bad"',
    '[Console]::Error.WriteLine("to stderr")', 'exit 0')
# A lot of output, an empty line in the middle, and a metric only at the end.
Set-Content -LiteralPath (Join-Path $scripts 'noisy.ps1') -Value @(
    '1..30000 | ForEach-Object { "line $_" }', "''", 'Write-Output "metric last 1"', '[Console]::Error.WriteLine("err one")')
Set-Content -LiteralPath (Join-Path $scripts 'check_disk.ps1') -Value @(
    'Write-Output "DISK WARNING - C: 85% | C:=11700MB;15600;17550;0;19500"', 'exit 1')
Set-Content -LiteralPath (Join-Path $scripts 'fail.ps1') -Value @('Write-Output "metric partial 1"', 'exit 2')
Set-Content -LiteralPath (Join-Path $scripts 'env.ps1') -Value @(
    'Write-Output "metric greeting_len $($env:GREETING.Length)"',
    'Write-Output "metric run_id_set $(if ($env:VIGIL_RUN_ID) { 1 } else { 0 })"',
    'Write-Output "metric args $($args.Count)"')
# {file} (6.4): the path goes inside the runner's argument, and is not
# appended. If it were, -Command would end in a stray path, and fail.
# (cmd.exe /c would not do: it splits its command line by its own rules,
# 24.)
Set-Content -LiteralPath (Join-Path $scripts 'sourced.txt') -Value @('metric sourced 1')
# Empty lines at the end of the output are the job's too (13.1), ended by LF
# alone, as most programs other than PowerShell's host end them.
Set-Content -LiteralPath (Join-Path $scripts 'trailing.ps1') -Value @('[Console]::Out.Write("last`n`n`n")')
# Of a line's trailing carriage returns only the last is removed (13.1).
Set-Content -LiteralPath (Join-Path $scripts 'cr.ps1') -Value @('[Console]::Out.Write("cr`r`r`n")')

Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[vigil]
instance = it

[tags]
env = test

[runner.ps]
command = $shell
arg     = -NoProfile
arg     = -ExecutionPolicy
arg     = Bypass
arg     = -File

[runner.typed]
command = $shell
arg     = -NoProfile
arg     = -Command
arg     = Get-Content -LiteralPath '{file}'

[runner.nosuch]
command = C:\nonexistent\vigil-runner.exe

[runners]
.ps1 = ps

[job.gone]
file      = scripts\gone.ps1
runner    = nosuch
run_every = 5m

[job.norunner]
file      = scripts\fail.ps1
runner    = nosuch
run_every = 5m

[job.trailing]
file      = scripts\trailing.ps1
run_every = 5m

[job.cr]
file      = scripts\cr.ps1
run_every = 5m

[job.sourced]
file      = scripts\sourced.txt
runner    = typed
run_every = 5m

[job.ok]
file      = scripts\ok.ps1
run_every = 5m

[job.noisy]
file      = scripts\noisy.ps1
run_every = 5m

[job.disk]
metric_name = os.disk
file        = scripts\check_disk.ps1
run_every   = 5m
exit_codes  = nagios

[job.fail]
file      = scripts\fail.ps1
run_every = 5m

[job.env]
file        = scripts\env.ps1
arg         = one
arg         = two words
env         = GREETING=hello
require_env = PATH
run_every   = 5m

[job.needs_env]
file        = scripts\env.ps1
require_env = VIGIL_IT_SURELY_UNSET
run_every   = 5m

[job.missing]
file      = scripts\missing.ps1
run_every = 5m

[job.leaver]
file      = scripts\leave.cmd
run_every = 5m
"@

function Test-Run {
    param([string]$Job, [int]$Code, [string]$Status, [string]$Reason)
    $r = Invoke-Vigil @('run', $Job)
    Test-Equal "$Job exit code" "$Code" "$($r.Code)"
    $st = Join-Path $root "state\jobs\$Job.state"
    Test-Equal "$Job status" $Status (Get-StateValue $st 'status')
    Test-Equal "$Job reason" $Reason (Get-StateValue $st 'reason')
    $left = @(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -File | Where-Object { $_.Name.StartsWith("$Job.") })
    Test-Equal "$Job no locks left" '0' "$($left.Count)"
    Test-Equal "$Job summary line" "${Job}: $Status" ([regex]::Match($r.Output, "^${Job}: [a-z_]+", 'Multiline').Value)
}

# The events of a job's latest run, without epoch and host.
function Get-Events {
    param([string]$Job)
    $f = Get-ChildItem -LiteralPath (Join-Path $root 'spool\incoming') -Filter "*-$Job-*.events" | Sort-Object Name | Select-Object -Last 1
    $lines = foreach ($l in [System.IO.File]::ReadAllLines($f.FullName)) {
        ($l -replace '^[0-9]+ ', '' -replace ' host=[^ ]*', '' -replace ' os=[^ ]*', '')
    }
    return ($lines -join "`n")
}

Test-Run 'ok' 0 'succeeded' ''

Test-Run 'sourced' 0 'succeeded' ''
Test-Equal "{file}: the path inside the runner's argument" '1' "$(@((Get-Events 'sourced') -split "`n" | Where-Object { $_ -clike 'sourced.sourced 1 gauge *' }).Count)"
$sourcedLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\sourced') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal '{file}: and not appended: the file printed once' '1' "$(([regex]::Matches($sourcedLog, ' out metric sourced 1\r?$', 'Multiline')).Count)"
Test-Equal 'ok events' ("ok.duration_seconds 0 gauge instance=it job=ok env=test`n" +
    "ok.runs 1 count instance=it job=ok env=test`n" +
    "ok.succeeded 1 count instance=it job=ok env=test`n" +
    "ok.rows 5 gauge instance=it job=ok env=test table=orders`n" +
    "ok.invalid_metric_lines 1 count instance=it job=ok env=test") ((Get-Events 'ok') -replace 'duration_seconds [0-9]+', 'duration_seconds 0')
$st = Join-Path $root 'state\jobs\ok.state'
Test-Equal 'ok state summary' '1 1 0' "$(Get-StateValue $st 'metric_lines') $(Get-StateValue $st 'invalid_lines') $(Get-StateValue $st 'dropped_lines')"
$log = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\ok') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'ok log has stdout' '1' "$(([regex]::Matches($log, ' out metric rows 5 table=orders\r?$', 'Multiline')).Count)"
Test-Equal 'ok log has stderr' '1' "$(([regex]::Matches($log, ' err to stderr\r?$', 'Multiline')).Count)"
Test-Equal 'ok log has end' '1' "$(([regex]::Matches($log, ' run end succeeded in ')).Count)"

# Output is copied to files as it comes, not held in memory, and the job log
# is written from them exactly as before.
Test-Run 'noisy' 0 'succeeded' ''
$log = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\noisy') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'noisy log has every line' '30000' "$(([regex]::Matches($log, ' out line [0-9]+\r?$', 'Multiline')).Count)"
Test-Equal 'noisy log keeps the empty line' '1' "$(([regex]::Matches($log, ' out \r?$', 'Multiline')).Count)"
Test-Equal 'noisy log has stderr' '1' "$(([regex]::Matches($log, ' err err one\r?$', 'Multiline')).Count)"
Test-Equal 'noisy metric after all that output' 'True' "$((Get-Events 'noisy') -match '(?m)^noisy\.last 1 gauge')"
Test-Equal 'noisy leaves no output files' '0' "$(@(Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\noisy') -File | Where-Object { $_.Extension -cne '.log' }).Count)"

Test-Run 'disk' 1 'warning' 'exit code 1'
Test-Equal 'disk perf event' 'os.disk.perf 12268339200 gauge instance=it job=disk env=test label=C:' (((Get-Events 'disk') -split "`n") | Where-Object { $_.StartsWith('os.disk.perf ') })

Test-Run 'fail' 2 'failed' 'exit code 2'
Test-Equal 'fail failures event' 'fail.failures 1 count instance=it job=fail env=test exit_code=2' (((Get-Events 'fail') -split "`n") | Where-Object { $_ -match 'failures' })

Test-Run 'env' 0 'succeeded' ''
Test-Equal 'env passes env, run id and arguments' "env.greeting_len 5`nenv.run_id_set 1`nenv.args 2" `
    ((((Get-Events 'env') -split "`n") | Where-Object { $_ -match 'greeting_len|run_id_set|\.args ' } | ForEach-Object { $_ -replace ' gauge.*', '' }) -join "`n")

Test-Run 'needs_env' 2 'failed' 'missing environment variable VIGIL_IT_SURELY_UNSET'
Test-Run 'missing' 2 'failed' "file not found: $root\scripts\missing.ps1"
Test-Equal 'missing failures event has no exit code' 'missing.failures 1 count instance=it job=missing env=test' (((Get-Events 'missing') -split "`n") | Where-Object { $_ -match 'failures' })
# The job's file is checked before the program that would run it, so a
# pack's job names the pack that is missing (backlog 67).
Test-Run 'gone' 2 'failed' "file not found: $root\scripts\gone.ps1"
Test-Run 'norunner' 2 'failed' 'not found: C:\nonexistent\vigil-runner.exe'

Test-Run 'trailing' 0 'succeeded' ''
$trailingLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\trailing') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) })
Test-Equal 'trailing: the empty lines at the end are logged' 'last||' ((@($trailingLog | Where-Object { $_ -cmatch '^\S+ \S+ out( |$)' } | ForEach-Object { $_ -creplace '^\S+ \S+ out ?', '' })) -join '|')
Test-Run 'cr' 0 'succeeded' ''
$crLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\cr') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'cr: one of the two carriage returns is kept' '1' "$(([regex]::Matches($crLog, ' out cr\r\r\n')).Count)"

# A run of a job that is in progress is refused.
$fake = Join-Path $root 'state\locks\ok.20260101T000000Z-1.token'
[System.IO.File]::WriteAllText($fake, '')
Test-Equal 'run refused while a token exists' '4' "$((Invoke-Vigil @('run', 'ok')).Code)"
[System.IO.File]::Delete($fake)

# A worker whose launch record is gone does not run the job.
Test-Equal 'abandoned launch is not run' '4' "$((Invoke-Vigil @('worker', 'ok', '--run-id', '20260101T000000Z-2')).Code)"
Test-Equal 'unknown job is not run' '4' "$((Invoke-Vigil @('run', 'nosuchjob')).Code)"

# A job that starts a program and leaves it running (backlog 85): start /b,
# a service started by hand. The program has what the job had: its output
# and the run's token. The run is the job's own process all the same, as on
# Linux and macOS: it is recorded when that ends, not when the program
# does, with what the job itself printed; the job can be run again beside
# the program; and the program is left alone, its output too. The job's
# output was two pipes. The worker waited for them to end, so the run
# stayed "running" for as long as the program lived, and counted its time.
# And a pipe whose reader has gone fails whoever still writes to it, which
# ends a batch file at its next line: so the output is two files now, as on
# Linux and macOS. The program here is a batch file that writes a line to
# its output every two seconds and then notes that it has, in a file named
# by its run, until stay.stop appears, five minutes at most. vigil run's own
# output goes to files here: a caller that reads it through a pipe waits
# for that pipe to end, and the program has it too.
Set-Content -LiteralPath (Join-Path $scripts 'leave.cmd') -Value @(
    '@echo off', 'echo metric before 1', 'start "" /b cmd /c "%~dp0stay.cmd"', 'echo metric after 1')
Set-Content -LiteralPath (Join-Path $scripts 'stay.cmd') -Value @(
    '@echo off', 'set n=0', ':w', 'if exist "%~dp0stay.stop" exit /b 0', 'set /a n+=1', 'echo still here %n%',
    '>"%~dp0stay.%VIGIL_RUN_ID%.wrote" echo %n%', 'if %n% geq 150 exit /b 0', 'ping -n 3 127.0.0.1 >nul', 'goto w')
function Invoke-RunAlone {
    $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $root 'run.out') -RedirectStandardError (Join-Path $root 'run.err') `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'leaver')
    # Its exit code is read from this handle once it has ended.
    [void]$p.Handle
    if ($p.WaitForExit(90000)) { return "$($p.ExitCode)" }
    return 'still running'
}
# How many lines the program a run left has written to its output so far:
# what its note says, 0 while there is none.
function Get-Wrote {
    param([string]$RunId)
    try { return [int]([System.IO.File]::ReadAllText((Join-Path $scripts "stay.$RunId.wrote")).Trim()) } catch { return 0 }
}
# Waits, 20 seconds at most, for that program to have written more than
# $Than lines; returns how many it has.
function Wait-Wrote {
    param([string]$RunId, [int]$Than)
    for ($i = 0; $i -lt 40 -and (Get-Wrote $RunId) -le $Than; $i++) { Start-Sleep -Milliseconds 500 }
    return (Get-Wrote $RunId)
}
$leaverState = Join-Path $root 'state\jobs\leaver.state'
try {
    $code = Invoke-RunAlone
    $rid1 = Get-StateValue $leaverState 'run_id'
    $took = Get-StateValue $leaverState 'duration_seconds'
    Test-Equal "left running: the run is recorded when the job's own process ends" '0|succeeded|True|2' "$code|$(Get-StateValue $leaverState 'status')|$("$took" -cmatch '^[0-9]+$' -and [long]$took -le 10)|$(Get-StateValue $leaverState 'metric_lines')"
    $leaverEvents = if ($code -ceq '0') { (Get-Events 'leaver') -split "`n" } else { @() }
    Test-Equal "left running: what the job printed before and after starting it is the run's" '1|1' "$(@($leaverEvents | Where-Object { $_ -clike 'leaver.before 1 gauge *' }).Count)|$(@($leaverEvents | Where-Object { $_ -clike 'leaver.after 1 gauge *' }).Count)"
    # The worker has gone by now, where the run was recorded: the program
    # writes on, to the output it was given.
    $wrote1 = Wait-Wrote $rid1 0
    $wrote2 = Wait-Wrote $rid1 ($wrote1 + 1)
    Test-Equal 'left running: the program goes on, and what it writes to its output still has somewhere to go' 'True|True' "$($code -ceq '0')|$($wrote1 -ge 1 -and $wrote2 -gt ($wrote1 + 1))"
    Test-Equal 'left running: the token it holds is marked concluded' 'True|True' "$(Test-Path -LiteralPath "$root\state\locks\leaver.$rid1.token")|$(Test-Path -LiteralPath "$root\state\locks\leaver.$rid1.resolved")"
    $code = Invoke-RunAlone
    $rid2 = Get-StateValue $leaverState 'run_id'
    Test-Equal 'left running: the job is run again beside it' '0|succeeded|True' "$code|$(Get-StateValue $leaverState 'status')|$([bool]$rid2 -and $rid2 -cne $rid1)"
    Test-Equal 'left running: and the first program is still at it' 'True' "$((Wait-Wrote $rid1 $wrote2) -gt $wrote2)"
    # A caller that reads vigil run's output through a pipe (backlog 86).
    # The program had every handle the worker could pass on, the caller's
    # pipe among them, and the caller's read ended only when the program
    # did. It ends with the run now, on PowerShell 7. On Windows
    # PowerShell another copy of that pipe, one the worker cannot see,
    # still reaches the program, and the caller waits as before (24).
    # The program here goes on for minutes.
    $psi = New-Object System.Diagnostics.ProcessStartInfo $shell
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$vigil`" -Root `"$root`" run leaver"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $pp = [System.Diagnostics.Process]::Start($psi)
    $readOut = $pp.StandardOutput.ReadToEndAsync()
    $readErr = $pp.StandardError.ReadToEndAsync()
    $done = $readOut.Wait(60000) -and $readErr.Wait(5000)
    if ($PSVersionTable.PSVersion.Major -ge 6) {
        Test-Equal 'left running: a caller reading vigil run through a pipe has all of it when the run ends, not when the program does' 'True|True' "$done|$($done -and $readOut.Result -cmatch 'leaver: succeeded')"
    }
    else { Write-Host '  SKIP  left running, read through a pipe: on Windows PowerShell the caller waits for the program (24)' }
}
finally {
    # The programs end by themselves at their next look for this file. A
    # worker that was still waiting for one of them ends its run then.
    [System.IO.File]::WriteAllText((Join-Path $scripts 'stay.stop'), '')
    Start-Sleep -Seconds 6
}

# Where the two kernel calls that give a job its files cannot be built
# (dynamic code is not allowed everywhere), its output goes through pipes,
# as it always had (22.4.11): a job runs the same, and its output is the
# run's.
$env:VIGIL_TEST_NO_DYNAMIC_CODE = '1'
try { $r = Invoke-Vigil @('run', 'ok') } finally { Remove-Item Env:\VIGIL_TEST_NO_DYNAMIC_CODE }
$pipedRun = Get-StateValue (Join-Path $root 'state\jobs\ok.state') 'run_id'
$pipedLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\ok') -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'through pipes: the job runs, and succeeds' '0|succeeded' "$($r.Code)|$(Get-StateValue (Join-Path $root 'state\jobs\ok.state') 'status')"
Test-Equal 'through pipes: its output and its error output are in its log' '1|1' "$(([regex]::Matches($pipedLog, "$pipedRun out metric rows 5 table=orders\r?`n")).Count)|$(([regex]::Matches($pipedLog, "$pipedRun err to stderr\r?`n")).Count)"
Test-Equal 'through pipes: and its metric is in its events' 'True' "$((Get-Events 'ok') -match '(?m)^ok\.rows 5 gauge ')"
# And a job that leaves a program running, through pipes (24; backlog 86):
# the run lasts as long as the program, as it did before 1.5.13, and is
# then recorded. Only an ordinary job was run this way.
Remove-Item -LiteralPath (Join-Path $scripts 'stay.stop') -ErrorAction SilentlyContinue
$env:VIGIL_TEST_NO_DYNAMIC_CODE = '1'
try {
    $pp = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $root 'piped.out') -RedirectStandardError (Join-Path $root 'piped.err') `
        -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'leaver')
    $waited = -not $pp.WaitForExit(10000)
    [System.IO.File]::WriteAllText((Join-Path $scripts 'stay.stop'), '')
    $ended = $pp.WaitForExit(30000)
}
finally { Remove-Item Env:\VIGIL_TEST_NO_DYNAMIC_CODE }
Test-Equal 'through pipes, a program left running: the run lasts as long as the program, and is then recorded' 'True|True|succeeded' "$waited|$ended|$(Get-StateValue $leaverState 'status')"

# Events that cannot be written to the spool do not cost the run its
# outcome: the final state is written, and the job's log says it (V-06).
$incoming = Join-Path $root 'spool\incoming'
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
[void](icacls $incoming /deny "${me}:(WD,AD)" 2>&1)
[void](Invoke-Vigil @('run', 'ok'))
[void](icacls $incoming /remove:d $me 2>&1)
Test-Equal "spool not writable: the run's outcome is still recorded" 'succeeded' "$(Get-StateValue "$root\state\jobs\ok.state" 'status')"
$okLog = (Get-ChildItem -LiteralPath "$root\logs\jobs\ok" -Filter '2*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal "spool not writable: the job's log says its events were lost" '1' ([string]([regex]::Matches($okLog, 'events not written to the spool')).Count)

# A state that cannot be written does not stop the run: it goes on, its
# events are spooled, and the job's log says so, at its start and its end
# (12.3).
$jobsDir = Join-Path $root 'state\jobs'
Get-ChildItem -LiteralPath $incoming -Filter '*-fail-*.events' | Remove-Item -Force
[void](icacls $jobsDir /deny "${me}:(WD,AD)" 2>&1)
$r = Invoke-Vigil @('run', 'fail')
[void](icacls $jobsDir /remove:d $me 2>&1)
Test-Equal "state not writable: the run's outcome is its exit code" '2' "$($r.Code)"
Test-Equal 'state not writable: its events are spooled' 'fail.failures 1 count instance=it job=fail env=test exit_code=2' (((Get-Events 'fail') -split "`n") | Where-Object { $_ -match 'failures' })
$failLog = (Get-ChildItem -LiteralPath "$root\logs\jobs\fail" -Filter '2*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal "state not writable: the job's log says so, at its start and its end" '1 1' ("$(([regex]::Matches($failLog, ' state not written \(a full disk\?\): the run goes on')).Count) " +
    "$(([regex]::Matches($failLog, ' final state not written \(a full disk\?\)')).Count)")

Remove-Item -Recurse -Force -LiteralPath $root
Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
