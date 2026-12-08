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
    Integration test: the supervisor and the sender (SPECIFICATION.md 4.1,
    4.5, 7, 8, 11.3) on Windows.
.DESCRIPTION
    Runs a real supervisor with a one-second tick against real jobs, then
    checks what it did through the file backend's Prometheus file: runs
    started, jobs running together with no ceiling, overlaps skipped, a
    crashed run and an abandoned launch recorded, events for a backend type
    not implemented yet counted as dropped, a second supervisor refused, and
    the faults of 22.4 tests 1, 2, 13, 17 and 24 (a corrupt or missing state
    file, a reboot, a launch from the previous boot), and a queue_one run
    held across a restart; then what the core verification found (V-02,
    V-03, V-04, V-07, V-08), a run stopped at its max_runtime when its
    timeout marker cannot be written, the sender waiting for a batch, and
    no events and no sender when there is no backend; then what the second
    verification found (backlog 82; 22.4 tests 30 to 34): a file of its own
    that the supervisor cannot write (a cursor, jobs.log, its events) is
    that step's alone, and the tick goes on; a run whose outcome cannot be
    written is not concluded, and keeps its token and its events; two
    launchers of one job never start two runs; and the spool stays bounded
    while the configuration waits for its first fetch; then what fixing
    those found (backlog 83; 22.4 tests 39 and 40): nothing is started
    beside an uncertain run whose record cannot be written, and a program
    that reads the supervisor's lock file is not another supervisor; then
    what fixing those found in its turn (backlog 84; 22.4 test 43): a file
    of Vigil's own events is never written over, when two ticks are in one
    second. The twin of supervise.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8); precheck refuses it, so it is left out of precheck.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-sup.$PID"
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
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    # A worker replaces its state file as it goes: for an instant Windows
    # refuses a reader ("being used by another process"). Read again.
    $lines = $null
    for ($try = 1; $null -eq $lines; $try++) {
        try { $lines = [System.IO.File]::ReadAllLines($Path) }
        catch [System.IO.FileNotFoundException] { return '' }
        catch { if ($try -ge 20) { throw }; Start-Sleep -Milliseconds 100 }
    }
    foreach ($l in $lines) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

function Invoke-Once {
    & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root supervise --once *> $null
    return $LASTEXITCODE
}

# One supervisor tick, then wait (up to 60s) for the sender it may have
# started, so the Prometheus file is current.
function Invoke-Tick {
    [void](Invoke-Once)
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}

# The value of a series (a name; the first series of that name) in the file.
function Get-Prom {
    param([string]$Name)
    $f = Join-Path $root 'metrics\vigil.prom'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($f)) {
        if ($l.StartsWith("$Name{") -or $l.StartsWith("$Name ")) { return $l.Substring($l.LastIndexOf(' ') + 1) }
    }
    return ''
}

function Get-Section {
    param([string]$Name)
    $text = [System.IO.File]::ReadAllText((Join-Path $root 'logs\supervisor\jobs.log'))
    $m = [regex]::Match($text, "(?ms)^$Name\r?\n(.*?)(\r?\n\r?\n|\z)")
    return $m.Groups[1].Value
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'))
$locks = Join-Path $root 'state\locks'

# Both jobs take the same in-flight marker. Nothing caps how many run at
# once (8), and both start on the same slots, so slow (3s) and fast (2s)
# are in flight together whatever it takes each to start.
# ping -n <n+1> waits about n seconds.
Set-Content -LiteralPath (Join-Path $root 'scripts\work.cmd') -Value @(
    '@echo off',
    'mkdir "%IT_ROOT%\inflight" 2>nul || echo overlap>>"%IT_ROOT%\overlap"',
    'ping -n %1 127.0.0.1 >nul',
    'rmdir "%IT_ROOT%\inflight" 2>nul',
    'echo metric slept %1')

Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[vigil]
instance = sup

[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

# Not implemented yet: its events are counted as dropped.
[backend.newrelic]
api_key = env:NEW_RELIC_KEY

[job.fast]
file      = scripts\work.cmd
arg       = 3
env       = IT_ROOT=$root
run_every = 2s

[job.slow]
file      = scripts\work.cmd
arg       = 4
env       = IT_ROOT=$root
run_every = 2s

[job.off]
file      = scripts\work.cmd
run_every = 2s
enabled   = false
"@

# Run a real supervisor for a while, then stop it.
$supOut = Join-Path $root 'supervise.out'
$supErr = Join-Path $root 'supervise.err'
$sup = Start-Process -FilePath $shell -PassThru -NoNewWindow -RedirectStandardOutput $supOut -RedirectStandardError $supErr -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
Start-Sleep -Seconds 25
# A loaded machine gives fast fewer chances: wait up to 40s more for a second run.
for ($i = 0; $i -lt 40 -and [int]('0' + (Get-Prom 'fast_runs_total')) -lt 2; $i++) { Start-Sleep -Seconds 1 }
Test-Equal 'supervisor still running' 'False' "$($sup.HasExited)"
if ($sup.HasExited) {
    Write-Host "  supervisor exited with $($sup.ExitCode); its output:"
    Get-Content -LiteralPath $supOut, $supErr -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "    $_" }
}
Test-Equal 'a second supervisor is refused' '1' "$(Invoke-Once)"
if (-not $sup.HasExited) { Stop-Process -Id $sup.Id -Force }
$sup.WaitForExit()

# From here on nothing new may start: 3650-day slots (the next one in
# 2029) are never due before the 2-second cursors. An hour would be crossed
# by a run at hh:59. Let the last workers finish; one more tick reconciles them.
$cfg = Join-Path $root 'config\vigil.config'
# A run still waiting for a slot is kept across a restart (8), and would start.
Remove-Item -LiteralPath (Join-Path $root 'state\pending') -ErrorAction SilentlyContinue
[System.IO.File]::WriteAllText($cfg, ([System.IO.File]::ReadAllText($cfg) -replace 'run_every = 2s', 'run_every = 3650d'))
Start-Sleep -Seconds 7
Invoke-Tick
Invoke-Tick
# Stop-Process can land between a launch record and its worker's claim. No
# worker ever holds that record, and Vigil abandons it once it is older than
# the 30-second grace (11.3). The test ages it rather than waiting, and the
# tick below must then abandon it.
$orphans = @(Get-ChildItem -LiteralPath $locks -Filter '*.launch' -File -ErrorAction SilentlyContinue)
if ($orphans.Count -gt 0) {
    Write-Host "  note  the stop left an unclaimed launch: $(($orphans | ForEach-Object Name) -join ' '); aged past the grace"
    foreach ($o in $orphans) {
        [System.IO.File]::WriteAllText($o.FullName, ([System.IO.File]::ReadAllText($o.FullName) -replace '(?m)^(launch_epoch *= *)\d+', '${1}1'))
    }
    Invoke-Tick
}

Test-Equal 'jobs run together: no ceiling' 'True' "$(Test-Path -LiteralPath (Join-Path $root 'overlap'))"
Test-Equal 'fast ran and succeeded' 'succeeded' (Get-StateValue (Join-Path $root 'state\jobs\fast.state') 'status')
Test-Equal 'slow ran and succeeded' 'succeeded' (Get-StateValue (Join-Path $root 'state\jobs\slow.state') 'status')
Test-Equal 'sender ran and succeeded' 'succeeded' (Get-StateValue (Join-Path $root 'state\jobs\vigil_sender.state') 'status')
$runs = Get-Prom 'fast_runs_total'
Test-Equal 'fast ran more than once' 'True' "$([int]('0' + $runs) -ge 2)"
Test-Equal 'fast succeeded counted' $runs (Get-Prom 'fast_succeeded_total')
Test-Equal 'job metric delivered' '3' (Get-Prom 'fast_slept')
Test-Equal 'slow overlaps were skipped' 'True' "$((Get-Prom 'slow_skipped_total') -ne '')"
Test-Equal 'heartbeat delivered' '1' (Get-Prom 'vigil_supervisor_up')
$promText = [System.IO.File]::ReadAllText((Join-Path $root 'metrics\vigil.prom'))
Test-Equal 'unimplemented backend counted as dropped' 'True' "$($promText -cmatch '(?m)^vigil_spool_dropped_total\{backend="newrelic".*reason="not_implemented"')"
Test-Equal 'disabled job never ran' 'False' "$(Test-Path -LiteralPath (Join-Path $root 'state\jobs\off.state'))"
Test-Equal 'disabled job listed' 'True' "$((Get-Section 'DISABLED') -match '  off')"
Test-Equal 'no locks left' '0' "$(@(Get-ChildItem -LiteralPath $locks -File).Count)"
Test-Equal 'cursors kept' 'fast.cursor slow.cursor' ((Get-ChildItem -LiteralPath (Join-Path $root 'state\schedule') | Sort-Object Name | ForEach-Object Name) -join ' ')
Test-Equal 'file backend queue drained' '0' "$(@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\backends\file') -File -ErrorAction SilentlyContinue).Count)"
Test-Equal 'no fan-out left over' '0' "$(@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\fanout') -File -ErrorAction SilentlyContinue).Count)"

# A run whose worker vanished without an outcome is recorded as crashed.
$boot = Get-StateValue (Join-Path $root 'state\jobs\fast.state') 'boot_id'
$rid = '20260101T000000Z-1-1'
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\fast.state'),
    "[state]`nschema_version = 1`njob = fast`nrun_id = $rid`nstatus = running`nboot_id = $boot`nstarted_epoch = 1`n")
[System.IO.File]::WriteAllText((Join-Path $locks "fast.$rid.token"), '')
Invoke-Tick
Invoke-Tick
Test-Equal 'vanished worker recorded as crashed' 'crashed' (Get-StateValue (Join-Path $root 'state\jobs\fast.state') 'status')
Test-Equal 'crash delivered' '1' (Get-Prom 'fast_crashes_total')
Test-Equal 'stale token removed' '0' "$(@(Get-ChildItem -LiteralPath $locks -File).Count)"

# A run whose worker went before its final state, while the sender was
# copying its events: they are in fanout, and still prove it finished.
$rid = '20260101T000000Z-1-4'
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\fast.state'),
    "[state]`nschema_version = 1`njob = fast`nrun_id = $rid`nstatus = running`nboot_id = $boot`nstarted_epoch = 1`n")
[System.IO.File]::WriteAllText((Join-Path $locks "fast.$rid.token"), '')
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'spool\fanout'))
# A blank line and one with no name in it are passed over, not a failed tick.
[System.IO.File]::WriteAllText((Join-Path $root "spool\fanout\1-fast-$rid.events"), "`n1`n1 fast.duration_seconds 0 gauge host=it`n1 fast.runs 1 count host=it`n1 fast.succeeded 1 count host=it`n")
Invoke-Tick
$st = Join-Path $root 'state\jobs\fast.state'
Test-Equal 'run reconciled from its events in the fan-out' 'succeeded|reconciled from the spool file' "$(Get-StateValue $st 'status')|$(Get-StateValue $st 'reason')"

# A launch never claimed within the grace is abandoned; the job did not run.
$rid = '20260101T000000Z-1-2'
[System.IO.File]::WriteAllText((Join-Path $locks "slow.$rid.launch"),
    "[launch]`njob           = slow`nrun_id        = $rid`nboot_id       = $boot`nlaunch_epoch  = 1`n")
Invoke-Tick
Invoke-Tick
Test-Equal 'old unclaimed launch abandoned' 'False' "$(Test-Path -LiteralPath (Join-Path $locks "slow.$rid.launch"))"
Test-Equal 'abandonment delivered' '1' (Get-Prom 'slow_abandoned_launches_total')

# A young launch is held: nothing else starts for the job.
$rid = '20260101T000000Z-1-3'
$now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
[System.IO.File]::WriteAllText((Join-Path $locks "slow.$rid.launch"),
    "[launch]`njob           = slow`nrun_id        = $rid`nboot_id       = $boot`nlaunch_epoch  = $now`n")
[void](Invoke-Once)
Test-Equal 'young launch kept' "slow.$rid.launch" ((Get-ChildItem -LiteralPath $locks -Filter 'slow.*' | ForEach-Object Name) -join ' ')
Test-Equal 'job with a young launch is running' 'True' "$((Get-Section 'RUNNING') -match '  slow')"

# vigil status from an account that cannot read the install (backlog 40).
function Invoke-Vigil {
    # precheck refuses VIGIL_TEST_SENDER_BATCH (22.4.8).
    $batch = $env:VIGIL_TEST_SENDER_BATCH
    if ($args[0] -ceq 'precheck') { $env:VIGIL_TEST_SENDER_BATCH = $null }
    try { $out = @(& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @args 2>&1 | ForEach-Object { [string]$_ }); $code = $LASTEXITCODE }
    finally { $env:VIGIL_TEST_SENDER_BATCH = $batch }
    return @{ Code = $code; Text = ($out -join "`n") }
}
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$r = Invoke-Vigil status
Test-Equal 'status shows jobs.log' '0|True' "$($r.Code)|$($r.Text -cmatch '(?m)^Vigil .* at ')"
# vigil status --watch (backlog 57), given 5 seconds from its first frame:
# how it ended, 'running' when it was still going and was stopped (it is
# this test's own process), else its exit code; and what it printed.
# PowerShell alone can take seconds to start on a busy machine, so the
# 5 seconds start at the first frame, or it ends, within a minute.
function Read-Shared {
    param([string]$Path)
    try {
        $s = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try { (New-Object System.IO.StreamReader($s)).ReadToEnd() } finally { $s.Dispose() }
    }
    catch { '' }
}
function Invoke-Watch {
    $out = "$root.watch"
    $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -RedirectStandardOutput $out -RedirectStandardError "$out.err" -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'status', '--watch')
    [void]$p.Handle
    for ($i = 0; $i -lt 120 -and -not $p.HasExited -and -not ((Read-Shared $out) -cmatch '(?m)^every 2 s'); $i++) { Start-Sleep -Milliseconds 500 }
    $how = if ($p.WaitForExit(5000)) { [string]$p.ExitCode } else { $p.Kill(); [void]$p.WaitForExit(5000); 'running' }
    $text = [System.IO.File]::ReadAllText($out) + [System.IO.File]::ReadAllText("$out.err")
    Remove-Item -LiteralPath $out, "$out.err" -ErrorAction SilentlyContinue
    return @{ How = $how; Text = $text }
}
$w = Invoke-Watch
Test-Equal 'status --watch keeps going' 'running' $w.How
$frames = ([regex]::Matches($w.Text, '(?m)^every 2 s, Ctrl\+C to stop: ')).Count
Test-Equal 'a frame every 2 seconds' 'True' ([string]($frames -ge 2))
Test-Equal 'each with jobs.log' ([string]$frames) ([string]([regex]::Matches($w.Text, '(?m)^Vigil .* at ')).Count)
$r = Invoke-Vigil status --watch now
Test-Equal 'status --watch with more: usage' '64' ([string]$r.Code)
$sup = Join-Path $root 'logs\supervisor'
[void](& icacls.exe $sup /deny "${me}:(OI)(CI)(R)" 2>&1)
try {
    $r = Invoke-Vigil status
    Test-Equal 'status with logs it cannot read: refused' '1' ([string]$r.Code)
    Test-Equal 'saying why, not that there is no jobs.log yet' "vigil: cannot read $sup from this account: run vigil status from an elevated prompt for a system install" $r.Text.Split("`n")[-1]
    Test-Equal 'and no PowerShell error' 'False' ([string]($r.Text -match 'Test-Path|no jobs.log yet'))
    $w = Invoke-Watch
    Test-Equal 'status --watch with logs it cannot read: refused, once' '1|1' "$($w.How)|$(([regex]::Matches($w.Text, 'cannot read')).Count)"
}
finally { [void](& icacls.exe $sup /remove:d $me 2>&1) }
$cfgDir = Join-Path $root 'config'
[void](& icacls.exe $cfgDir /deny "${me}:(OI)(CI)(R)" 2>&1)
try {
    $r = Invoke-Vigil precheck
    Test-Equal 'a configuration it cannot read: E_FILE_UNREADABLE' 'True' ([string]($r.Text -cmatch 'config file not readable'))
    Test-Equal 'not a PowerShell error' 'False' ([string]($r.Text -match 'Test-Path'))
    $r = Invoke-Vigil status
    Test-Equal 'status still shows jobs.log, quietly' '0|True|False' "$($r.Code)|$($r.Text -cmatch '(?m)^Vigil .* at ')|$($r.Text -match 'Test-Path')"
}
finally { [void](& icacls.exe $cfgDir /remove:d $me 2>&1) }

# A failing tick is survived, but must never happen here.
$supLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'no tick failed' '' (([regex]::Matches($supLog, '(?m)^.* ERROR supervisor tick failed.*$') | Select-Object -First 1).Value)

if ($script:fail -gt 0) {
    Write-Host "`nsupervisor log:"
    Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { Get-Content -LiteralPath $_.FullName -Tail 40 }
    Write-Host "`nsupervisor stderr:"
    Get-Content -LiteralPath $supErr -ErrorAction SilentlyContinue | Select-Object -First 30 | ForEach-Object { Write-Host "    $_" }
    Write-Host "`nsender log:"
    Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\vigil_sender') -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { Get-Content -LiteralPath $_.FullName -Tail 20 }
}
# Orphaned (11.3, §22 item 14): kill a run's worker while its job keeps
# running. The job holds the run, so no second run starts beside it, and
# jobs.log says ORPHANED; once the job ends, the run is concluded.
$mainRoot = $root
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-orphan.$PID"
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'))
# One tick, waiting for that process alone: "& ... *> $null" would also wait
# for the long job, which ends up holding the output pipe.
function Invoke-OnceAlone {
    $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise', '--once')
    $p.WaitForExit()
}
# The job runs until the test has checked it, not for a time a slow machine
# may outlast before the checks (49): it ends when long.stop appears, or after
# five minutes, so it never outlives a failed run.
$stop = Join-Path $root 'scripts\long.stop'
Set-Content -LiteralPath (Join-Path $root 'scripts\long.cmd') -Value @('@echo off', 'set n=0', ':w', "if exist ""$stop"" goto e", 'set /a n+=1', 'if %n% geq 300 goto e', 'ping -n 2 127.0.0.1 >nul', 'goto w', ':e', 'echo metric done 1')
Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[vigil]
instance = orphan

[job.long]
file      = scripts\long.cmd
run_every = 1s
"@
$st = Join-Path $root 'state\jobs\long.state'
# The first tick may only schedule the job: tick until its run has started.
for ($i = 0; $i -lt 30 -and -not (Get-StateValue $st 'job_pid'); $i++) { Invoke-OnceAlone; Start-Sleep -Seconds 1 }
$rid = Get-StateValue $st 'run_id'
$wpid = Get-StateValue $st 'worker_pid'
$jpid = Get-StateValue $st 'job_pid'
Test-Equal 'orphan: the run started' 'True' ([string]([bool]$wpid -and [bool]$jpid))

# While that run is alive (22.4, 17, 1 and 2). The job is due every second,
# so a supervisor that lost track of the run would start another.
$locksDir = Join-Path $root 'state\locks'
function Get-Others { (@(Get-ChildItem -LiteralPath $locksDir -Filter 'long.*' | Where-Object { -not $_.Name.StartsWith("long.$rid.") } | ForEach-Object Name)) -join ' ' }
function Test-BothAlive { [string]([bool](Get-Process -Id ([int]$jpid) -ErrorAction SilentlyContinue) -and [bool](Get-Process -Id ([int]$wpid) -ErrorAction SilentlyContinue)) }
# 17. The supervisor never writes a live run's state file.
$sum = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($st))
Invoke-OnceAlone
Invoke-OnceAlone
Test-Equal "17: a live run's state file is never written" $sum ([Convert]::ToBase64String([System.IO.File]::ReadAllBytes($st)))
# 1. Its state file corrupted: the run is found by its token and run id.
$good = [System.IO.File]::ReadAllBytes($st)
[System.IO.File]::WriteAllText($st, "not a state file`n")
Invoke-OnceAlone
Invoke-OnceAlone
Test-Equal '1: corrupt state: the job still runs' 'True' (Test-BothAlive)
Test-Equal '1: no run started beside it' '' (Get-Others)
Test-Equal '1: and its state file left as it is' "not a state file`n" ([System.IO.File]::ReadAllText($st))
# 2. Its state file deleted: the same.
[System.IO.File]::Delete($st)
Invoke-OnceAlone
Invoke-OnceAlone
Test-Equal '2: deleted state: the job still runs' 'True' (Test-BothAlive)
Test-Equal '2: no run started beside it' '' (Get-Others)
Test-Equal '2: and nothing writes it' 'False' ([string][System.IO.File]::Exists($st))
[System.IO.File]::WriteAllBytes($st, $good)

Stop-Process -Id ([int]$wpid) -Force -ErrorAction SilentlyContinue
for ($i = 0; $i -lt 20 -and (Get-Process -Id ([int]$wpid) -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 250 }
Invoke-OnceAlone
Invoke-OnceAlone
$jobsLog = [System.IO.File]::ReadAllText((Join-Path $root 'logs\supervisor\jobs.log'))
Test-Equal 'orphan: its job still runs' 'True' ([string][bool](Get-Process -Id ([int]$jpid) -ErrorAction SilentlyContinue))
Test-Equal 'orphan: no second run is started' '' ((@(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'long.*.launch' | ForEach-Object Name)) -join ' ')
Test-Equal 'orphan: still the same run' $rid (Get-StateValue $st 'run_id')
Test-Equal 'orphan: jobs.log says ORPHANED' 'True' ([string]($jobsLog -cmatch "(?m)^ORPHANED\r?\n  long: run $rid, its worker \(pid $wpid\) is gone"))
[System.IO.File]::WriteAllText($stop, '')
for ($i = 0; $i -lt 40 -and (Get-Process -Id ([int]$jpid) -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
Invoke-OnceAlone
# Read from the supervisor's log: that tick may already have started the next
# run, whose worker rewrites the state file.
$supLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'orphan: once the job ends, the run is concluded' 'True' ([string]$supLog.Contains("job long: run $rid crashed"))
Test-Equal 'orphan: and its token is gone' '' ((@(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter "long.$rid.*" | ForEach-Object Name)) -join ' ')
# Let the next run end before cleaning up.
for ($i = 0; $i -lt 40 -and (Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'long.*' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# A reboot (22.4, 13 and 24), as a boot id that is not this boot's: every
# run recorded as running then is concluded, and a launch record from then is
# abandoned at once, however young. Neither job is ever due, so no run of
# theirs rewrites what this checks.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-reboot.$PID"
foreach ($d in 'config', 'scripts', 'state\locks', 'state\jobs') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'echo metric done 1')
$cfg = "[vigil]`ninstance = reboot`n`n"
foreach ($j in 'one', 'two', 'three') { $cfg += "[job.$j]`nfile      = scripts\quick.cmd`nrun_every = 3650d`n`n" }
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), $cfg)
# The processes of before the reboot: one that has ended.
$gone = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden
$gone.WaitForExit()
foreach ($j in 'one', 'two') {
    [System.IO.File]::WriteAllText((Join-Path $root "state\jobs\$j.state"),
        "[state]`nschema_version = 1`njob = $j`nrun_id = 20260101T000000Z-1-$j`nstatus = running`nboot_id = before-the-reboot`nstarted_epoch = 1`njob_pid = $($gone.Id)`nworker_pid = $($gone.Id)`n")
    [System.IO.File]::WriteAllText((Join-Path $root "state\locks\$j.20260101T000000Z-1-$j.token"), '')
}
[System.IO.File]::WriteAllText((Join-Path $root 'state\locks\three.20260101T000000Z-1-three.launch'),
    "[launch]`njob           = three`nrun_id        = 20260101T000000Z-1-three`nboot_id       = before-the-reboot`nlaunch_epoch  = $([DateTimeOffset]::Now.ToUnixTimeSeconds())`n")
Invoke-OnceAlone
$rebootLocks = (@(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -File | ForEach-Object Name)) -join ' '
Test-Equal '13: after a reboot, every run recorded as running is concluded' 'crashed crashed' "$(Get-StateValue (Join-Path $root 'state\jobs\one.state') 'status') $(Get-StateValue (Join-Path $root 'state\jobs\two.state') 'status')"
Test-Equal '13: and their tokens are gone' 'False' ([string]($rebootLocks -match '(^| )(one|two)\.'))
Test-Equal '24: a launch from before the reboot is abandoned at once' 'False' ([string]($rebootLocks -match '(^| )three\.'))
$supLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal '24: and logged' 'True' ([string]$supLog.Contains('job three: launch 20260101T000000Z-1-three abandoned'))
Test-Equal '24: never run' 'False' ([string][System.IO.File]::Exists((Join-Path $root 'state\jobs\three.state')))
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# queue_one end to end (9, 8): a slot that comes due while a run is active
# is held, one only, and kept in state\pending across a supervisor restart.
# With no supervisor it never starts; after the restart it starts once the
# active run has ended, never beside it. A run lasts 15 s: a tick here can
# take a few.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-queue.$PID"
foreach ($d in 'config', 'scripts') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
Set-Content -LiteralPath (Join-Path $root 'scripts\slow.cmd') -Value @(
    '@echo off',
    'mkdir "%IT_ROOT%\inflight" 2>nul || echo overlap>>"%IT_ROOT%\overlap"',
    'echo %VIGIL_RUN_ID%>>"%IT_ROOT%\runs"',
    'ping -n 16 127.0.0.1 >nul',
    'rmdir "%IT_ROOT%\inflight" 2>nul')
function Set-QueueConfig {
    param([string]$Every)
    [System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'),
        "[vigil]`ninstance = queue`n`n[scheduler]`ntick = 1s`n`n[job.slow]`nfile      = scripts\slow.cmd`nenv       = IT_ROOT=$root`noverlap   = queue_one`nrun_every = $Every`n")
}
function Test-Held { $f = Join-Path $root 'state\pending'; (Test-Path -LiteralPath $f) -and ([System.IO.File]::ReadAllText($f) -cmatch '(?m)^queued=(.* )?slow( |\r?$)') }
function Get-Runs { $f = Join-Path $root 'runs'; if (Test-Path -LiteralPath $f) { @([System.IO.File]::ReadAllLines($f) | Where-Object { $_.Trim() }).Count } else { 0 } }
function Test-SlowIdle { -not (Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'slow.*' -ErrorAction SilentlyContinue) }
function Test-Skipped { [bool]((Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { Read-Shared $_.FullName }) -join '' -match 'job slow: slot \S+ skipped: a run is still active') }
Set-QueueConfig '2s'
$qSup = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
for ($i = 0; $i -lt 120 -and -not (Test-Held); $i++) { Start-Sleep -Milliseconds 500 }
# A later slot of the active run is skipped, not held too. Then nothing
# more comes due, and the supervisor stops while the run is still active.
for ($i = 0; $i -lt 60 -and -not (Test-Skipped); $i++) { Start-Sleep -Milliseconds 500 }
Set-QueueConfig '3650d'
if (-not $qSup.HasExited) { Stop-Process -Id $qSup.Id -Force }
$qSup.WaitForExit()
# A run is active from its launch; its cmd.exe can take a few seconds more
# to write its line.
for ($i = 0; $i -lt 60 -and (Get-Runs) -lt 1; $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'queue_one: a slot due while a run is active is held' 'True' "$(Test-Held)"
Test-Equal 'queue_one: one run active, one held' '1' "$(Get-Runs)"
for ($i = 0; $i -lt 60 -and -not (Test-SlowIdle); $i++) { Start-Sleep -Milliseconds 500 }
Start-Sleep -Seconds 2
Test-Equal 'queue_one: with no supervisor, the held run never starts' '1 True' "$(Get-Runs) $(Test-Held)"
for ($i = 0; $i -lt 30 -and (Get-Runs) -lt 2; $i++) { Invoke-OnceAlone; Start-Sleep -Seconds 1 }
Test-Equal 'queue_one: after a restart, the held run starts' '2' "$(Get-Runs)"
Test-Equal 'queue_one: and is no longer held' 'False' "$(Test-Held)"
for ($i = 0; $i -lt 40 -and -not (Test-SlowIdle); $i++) { Invoke-OnceAlone; Start-Sleep -Seconds 1 }
Invoke-OnceAlone
Test-Equal 'queue_one: one held run only, the others skipped' '2 True' "$(Get-Runs) $(Test-Skipped)"
Test-Equal 'queue_one: no run ever met another' 'False' "$(Test-Path -LiteralPath (Join-Path $root 'overlap'))"
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# jobs.log (13.2): each section a job can be in, saying what 13.2 says it
# does. busy runs (its PID, how long, how long to max_runtime), quick has
# run (its outcome, when it ended, how long it took), later waits (its next
# time), broken is INVALID (why), and gone is a run whose worker vanished:
# CRASHED in the tick that concludes it.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-status.$PID"
foreach ($d in 'config', 'scripts', 'state\jobs', 'state\locks') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
Set-Content -LiteralPath (Join-Path $root 'scripts\busy.cmd') -Value @('@echo off', 'ping -n 31 127.0.0.1 >nul')
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'echo metric done 1')
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), ("[vigil]`ninstance = status`n`n[job.busy]`nfile        = scripts\busy.cmd`nrun_every   = 3650d`nmax_runtime = 10m`n`n" +
        "[job.quick]`nfile      = scripts\quick.cmd`nrun_every = 3650d`n`n[job.later]`nfile      = scripts\quick.cmd`nrun_every = 1h`n`n" +
        "[job.broken]`nfile = scripts\quick.cmd`n`n[job.gone]`nfile      = scripts\quick.cmd`nrun_every = 3650d`n"))
function Get-StatusSection { param([string]$Name) $m = [regex]::Match((Read-Shared (Join-Path $root 'logs\supervisor\jobs.log')), "(?ms)^$Name\r?\n(.*?)(\r?\n\r?\n|\z)"); $m.Groups[1].Value }
function Start-Run {
    param([string]$Job)
    Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', $Job)
}
(Start-Run 'quick').WaitForExit()
[void](Start-Run 'busy')
$busyState = Join-Path $root 'state\jobs\busy.state'
for ($i = 0; $i -lt 60 -and -not ((Get-StateValue $busyState 'status') -ceq 'running' -and (Get-StateValue $busyState 'job_pid')); $i++) { Start-Sleep -Milliseconds 500 }
# gone: a run of this boot whose worker and job have both exited, its
# token left behind.
$gone = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden
$gone.WaitForExit()
$boot = Get-StateValue (Join-Path $root 'state\jobs\quick.state') 'boot_id'
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\gone.state'),
    "[state]`nschema_version = 1`njob = gone`nrun_id = 20260101T000000Z-1-gone`nstatus = running`nboot_id = $boot`nstarted_epoch = 1`njob_pid = $($gone.Id)`nworker_pid = $($gone.Id)`n")
[System.IO.File]::WriteAllText((Join-Path $root 'state\locks\gone.20260101T000000Z-1-gone.token'), '')
Invoke-OnceAlone
Test-Equal 'jobs.log: RUNNING gives the PID, how long, and the time to max_runtime' 'True' "$((Get-StatusSection 'RUNNING') -cmatch '(?m)^  busy: pid \d+, running for \d+s, max_runtime in \d+s\r?$')"
Test-Equal 'jobs.log: LAST RUN gives the outcome, when it ended, and how long it took' 'True' "$((Get-StatusSection 'LAST RUN') -cmatch '(?m)^  quick: succeeded at [0-9T:Z-]+, took \d+s\r?$')"
Test-Equal 'jobs.log: WAITING gives the next time' 'True' "$((Get-StatusSection 'WAITING') -cmatch '(?m)^  later: next ')"
Test-Equal 'jobs.log: INVALID gives why' 'True' "$((Get-StatusSection 'INVALID') -cmatch '(?m)^  broken: .*run_every, run_at or cron')"
Test-Equal 'jobs.log: CRASHED names the run that just crashed' 'True' "$((Get-StatusSection 'CRASHED') -cmatch '(?m)^  gone\r?$')"
Invoke-OnceAlone
Test-Equal 'jobs.log: and only in the tick that concluded it' 'False' "$((Get-StatusSection 'CRASHED') -cmatch 'gone')"
Test-Equal 'jobs.log: then its LAST RUN says crashed' 'True' "$((Get-StatusSection 'LAST RUN') -cmatch '(?m)^  gone: crashed')"
if ($script:fail -gt 0) { Write-Host (Read-Shared (Join-Path $root 'logs\supervisor\jobs.log')) }
$busyPid = Get-StateValue $busyState 'job_pid'
if ($busyPid) { Stop-Process -Id ([int]$busyPid) -Force -ErrorAction SilentlyContinue }
for ($i = 0; $i -lt 60 -and (Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'busy.*' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# The revision (16.5): the same file gives the same revision on every
# platform. This one, byte for byte, is 746a566b1e8b, computed with Python's
# hashlib from 16.5's definition; supervise.sh expects the same.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-revision.$PID"
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'))
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), "[vigil]`ninstance = revision`n`n[backend.file]`npath = metrics/vigil.prom`n")
Invoke-Tick
Invoke-Tick
$revProm = Join-Path $root 'metrics\vigil.prom'
Test-Equal 'revision: the same as on every platform' '746a566b1e8b' ([regex]::Match($(if (Test-Path -LiteralPath $revProm) { Read-Shared $revProm }), '(?m)^vigil_config_info\{.*revision="([0-9a-f]+)"').Groups[1].Value)
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# Damaged numbers (11.3, backlog 44): a launch record whose epoch is not a
# number, a state file whose numbers are not, and an empty state file, next
# to a healthy job. Each is read as damage, never cast: the tick carries on,
# the healthy job runs, the launch is abandoned, and both state files are
# quarantined and reported as state_corrupt.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-damaged.$PID"
foreach ($d in 'config', 'scripts', 'state\locks', 'state\jobs') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'echo metric done 1')
$cfg = "[vigil]`ninstance = damaged`n`n[backend.file]`npath = metrics\vigil.prom`n`n"
foreach ($j in 'ok', 'launch', 'nums', 'empty') { $cfg += "[job.$j]`nfile      = scripts\quick.cmd`nrun_every = 1s`n`n" }
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), $cfg)
[System.IO.File]::WriteAllText((Join-Path $root 'state\locks\launch.20260101T000000Z-1-1.launch'), "[launch]`njob           = launch`nrun_id        = 20260101T000000Z-1-1`nlaunch_epoch  = 17x`n")
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\nums.state'), "[state]`nschema_version = 1`nstatus = running`nrun_id = 20260101T000000Z-1-2`nstarted_epoch = abc`ndeadline_epoch = 1`njob_pid = 08`nworker_pid = 99999999999`n")
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\empty.state'), '')
# The first tick only schedules a new job (7.6): tick until ok has run.
$okState = Join-Path $root 'state\jobs\ok.state'
for ($i = 0; $i -lt 30 -and (Get-StateValue $okState 'status') -cne 'succeeded'; $i++) { Invoke-Tick; Start-Sleep -Seconds 1 }
$supLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'damaged: no tick failed' 'False' ([string]$supLog.Contains('tick failed'))
Test-Equal 'damaged: the healthy job ran' 'succeeded' (Get-StateValue $okState 'status')
Test-Equal 'damaged: the launch with a bad epoch was abandoned' '' ((@(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter 'launch.20260101T000000Z-1-1.*' | ForEach-Object Name)) -join ' ')
$quarantine = Join-Path $root 'state\quarantine'
Test-Equal 'damaged: bad numbers quarantined' 'True' ([string][bool](Get-ChildItem -LiteralPath $quarantine -Filter 'nums.*' -ErrorAction SilentlyContinue))
Test-Equal 'damaged: an empty state file quarantined' 'True' ([string][bool](Get-ChildItem -LiteralPath $quarantine -Filter 'empty.*' -ErrorAction SilentlyContinue))
Invoke-Tick
Test-Equal 'damaged: state_corrupt reported for bad numbers' '1' (Get-Prom 'nums_state_corrupt_total')
Test-Equal 'damaged: state_corrupt reported for an empty file' '1' (Get-Prom 'empty_state_corrupt_total')
Test-Equal 'damaged: the abandoned launch reported' '1' (Get-Prom 'launch_abandoned_launches_total')
if ($script:fail -gt 0) { Write-Host $supLog.Substring([Math]::Max(0, $supLog.Length - 2000)) }
for ($i = 0; $i -lt 40 -and (Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Exclude '*.abandoned' -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

# A rejected edit (16.3): the last valid configuration stays active, and so
# the runs it launches use it, not the file that was rejected.
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-rejected.$PID"
foreach ($d in 'config', 'scripts') { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'echo metric done 1')
$good = "[vigil]`ninstance = rejected`n`n[scheduler]`ntick = 1s`n`n[job.kept]`nfile      = scripts\quick.cmd`nrun_every = 1s`n"
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), $good)
$keptState = Join-Path $root 'state\jobs\kept.state'
$rejOut = Join-Path $root 'supervise.out'
$rejErr = Join-Path $root 'supervise.err'
$rejSup = Start-Process -FilePath $shell -PassThru -NoNewWindow -RedirectStandardOutput $rejOut -RedirectStandardError $rejErr -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
for ($i = 0; $i -lt 60 -and (Get-StateValue $keptState 'status') -cne 'succeeded'; $i++) { Start-Sleep -Seconds 1 }
$before = Get-StateValue $keptState 'run_id'
Test-Equal 'rejected edit: the job ran before it' 'True' ([string][bool]$before)
# An unknown section rejects the whole file.
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), "$good`n[weird]`n")
$supDir = Join-Path $root 'logs\supervisor'
$rejLog = ''
for ($i = 0; $i -lt 30 -and -not $rejLog.Contains('configuration rejected'); $i++) {
    Start-Sleep -Seconds 1
    $rejLog = (Get-ChildItem -LiteralPath $supDir -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
}
Test-Equal 'rejected edit: the supervisor rejects it' 'True' ([string]$rejLog.Contains('configuration rejected'))
$jobsLog = Join-Path $supDir 'jobs.log'
for ($i = 0; $i -lt 10 -and (Read-Shared $jobsLog) -cnotmatch '(?m)^CONFIGURATION REJECTED - the last valid configuration is active\r?$'; $i++) { Start-Sleep -Seconds 1 }
Test-Equal 'rejected edit: jobs.log says so first' 'CONFIGURATION REJECTED - the last valid configuration is active' (((Read-Shared $jobsLog) -split "`r?`n")[2])
# A run launched after the rejection must still run, with the last valid
# configuration.
$rejected = Get-StateValue $keptState 'run_id'
for ($i = 0; $i -lt 60; $i++) {
    $now = Get-StateValue $keptState 'run_id'
    if ($now -cne $rejected -and $now -cne $before -and (Get-StateValue $keptState 'status') -ceq 'succeeded') { break }
    Start-Sleep -Seconds 1
}
Test-Equal 'rejected edit: later runs still run' 'True' ([string]((Get-StateValue $keptState 'run_id') -cne $rejected -and (Get-StateValue $keptState 'status') -ceq 'succeeded'))

# A valid edit activates at once (16.3): a job added is scheduled without a
# restart, and a run in progress across the activation finishes untouched,
# under the configuration it started with.
Set-Content -LiteralPath (Join-Path $root 'scripts\span.cmd') -Value @('@echo off', 'ping -n 9 127.0.0.1 >nul', 'echo metric done 1')
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'), "$good`n[job.span]`nfile      = scripts\span.cmd`nrun_every = 1s`n")
$spanState = Join-Path $root 'state\jobs\span.state'
for ($i = 0; $i -lt 120 -and (Get-StateValue $spanState 'status') -cne 'running'; $i++) { Start-Sleep -Milliseconds 500 }
$spanRid = Get-StateValue $spanState 'run_id'
Test-Equal 'live edit: a run in progress' 'running' (Get-StateValue $spanState 'status')
[System.IO.File]::WriteAllText((Join-Path $root 'config\vigil.config'),
    "$good`n[job.span]`nfile      = scripts\span.cmd`nrun_every = 3650d`n`n[job.added]`nfile      = scripts\quick.cmd`nrun_every = 1s`n")
$addedState = Join-Path $root 'state\jobs\added.state'
for ($i = 0; $i -lt 120 -and (Get-StateValue $addedState 'status') -cne 'succeeded'; $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'live edit: a job added runs, without a restart' 'succeeded False' "$(Get-StateValue $addedState 'status') $($rejSup.HasExited)"
for ($i = 0; $i -lt 60 -and (Get-StateValue $spanState 'status') -ceq 'running'; $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'live edit: the run across the activation finished untouched' "succeeded $spanRid" "$(Get-StateValue $spanState 'status') $(Get-StateValue $spanState 'run_id')"
$liveLog = (Get-ChildItem -LiteralPath $supDir -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { Read-Shared $_.FullName }) -join ''
Test-Equal 'live edit: nothing was stopped' 'False' "$($liveLog -match 'ending its process tree|crashed')"
if (-not $rejSup.HasExited) { Stop-Process -Id $rejSup.Id -Force }
$rejSup.WaitForExit()
if ($script:fail -gt 0) {
    $rejLog = (Get-ChildItem -LiteralPath $supDir -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
    Write-Host $rejLog.Substring([Math]::Max(0, $rejLog.Length - 1500))
}
for ($i = 0; $i -lt 40 -and @(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(kept|span|added)\.' }).Count; $i++) { Start-Sleep -Milliseconds 500 }
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
$root = $mainRoot

# --- What the core verification found (V-02, V-03, V-04, V-07, V-08) -------
# Each in a root of its own, with nothing of the tests above in it.
$mainRoot = $root
# A root of its own for each test: what one leaves running or logged is
# never counted by the next.
function New-VRoot {
    param([string]$Name, [string]$Tick)
    $script:root = "$mainRoot.v-$Name"
    $script:vcfg = Join-Path $root 'config\vigil.config'
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'))
    [System.IO.File]::WriteAllText($vcfg, "[vigil]`ninstance = v`n`n[scheduler]`ntick = $Tick`n")
}
function Add-VConfig { param([string]$Text) [System.IO.File]::AppendAllText($vcfg, $Text) }
function Set-VScript { param([string]$Name, [string[]]$Lines) Set-Content -LiteralPath (Join-Path $root "scripts\$Name") -Value (@('@echo off') + $Lines) }
# A job that runs until Stop-VLoop, not for a time a slow machine may
# outlast before the checks; ten minutes at most, so it never outlives a
# failed run. While one runs, a tick is Invoke-OnceAlone: Invoke-Once waits
# for the worker the tick started, which holds its output.
function Set-VLoop { param([string]$Name) Set-VScript "$Name.cmd" @('set n=0', ':w', "if exist `"%~dp0$Name.stop`" exit /b 0", 'set /a n+=1', 'if %n% geq 600 exit /b 0', 'ping -n 2 127.0.0.1 >nul', 'goto w') }
function Stop-VLoop { param([string]$Name) [System.IO.File]::WriteAllText((Join-Path $root "scripts\$Name.stop"), '') }
# The lines of the day's logs in a directory under the root. A log may be
# open for writing by the supervisor or a worker while it is read here.
function Read-VLog {
    param([string]$Dir)
    $d = Join-Path $root $Dir
    if (-not (Test-Path -LiteralPath $d)) { return }
    foreach ($f in @(Get-ChildItem -LiteralPath $d -Filter '2*.log')) {
        try {
            $fs = New-Object System.IO.FileStream($f.FullName, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
            try { $rd = New-Object System.IO.StreamReader($fs); $rd.ReadToEnd() -split "`r?`n" } finally { $fs.Dispose() }
        }
        catch { }
    }
}
function Get-VCount { param([string]$Pattern) @(Read-VLog 'logs\supervisor' | Where-Object { $_ -match $Pattern }).Count }
function Get-VStatus { param([string]$Job) Get-StateValue (Join-Path $root "state\jobs\$Job.state") 'status' }
function Get-VLocks { param([string]$Filter) @(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -Filter $Filter -ErrorAction SilentlyContinue).Count }
# Ticks, a second apart, until $Until holds; at most $Tries.
function Invoke-TickUntil { param([scriptblock]$Until, [int]$Tries = 40) for ($i = 0; $i -lt $Tries; $i++) { if (& $Until) { return }; Invoke-OnceAlone; Start-Sleep -Seconds 1 } }
function Wait-Until { param([scriptblock]$Until, [int]$Tries = 80) for ($i = 0; $i -lt $Tries; $i++) { if (& $Until) { return }; Start-Sleep -Milliseconds 500 } }
# What a root holds of a job, for a check that failed and whose reason is
# only there: the supervisor's log, the job's log, its state, its locks and
# recovery record, and what still runs under the root.
function Show-VRoot {
    param([string]$Job)
    Write-Host "    the supervisor's log:"
    Read-VLog 'logs\supervisor' | Select-Object -Last 40 | ForEach-Object { Write-Host "      $_" }
    Write-Host "    the log of ${Job}:"
    Read-VLog "logs\jobs\$Job" | Select-Object -Last 12 | ForEach-Object { Write-Host "      $_" }
    Write-Host '    its state, its locks and its recovery record:'
    $f = Join-Path $root "state\jobs\$Job.state"
    if (Test-Path -LiteralPath $f) { (Read-Shared $f) -split "`r?`n" | ForEach-Object { Write-Host "      $_" } }
    foreach ($d in 'state\locks', 'state\recovery') {
        Get-ChildItem -LiteralPath (Join-Path $root $d) -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "      $d\$($_.Name)" }
    }
    Write-Host '    still running under the root:'
    try {
        Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { "$($_.CommandLine)" -like "*$root*" } |
            ForEach-Object { Write-Host "      pid $($_.ProcessId), parent $($_.ParentProcessId), $($_.Name)" }
    }
    catch { Write-Host "      (not listed: $($_.Exception.Message))" }
}
function Start-VSupervisor {
    Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
}
# Ends the supervisor this test started, lets its looping jobs go, and ends
# what else was started under this root (where the account may list it).
function Stop-VRoot {
    param($Supervisor)
    if ($Supervisor) { Stop-Process -Id $Supervisor.Id -Force -ErrorAction SilentlyContinue }
    Get-ChildItem -LiteralPath (Join-Path $root 'scripts') -Filter '*.cmd' | ForEach-Object { Stop-VLoop $_.BaseName }
    try {
        Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($root) -and $_.ProcessId -ne $PID } |
            ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    }
    catch { }
}

Write-Host 'Numbers with a leading zero (V-03)'
New-VRoot 'zero' '08s'
Set-VScript 'ok.cmd' @('exit /b 0')
Add-VConfig "`n[log]`nmax_file_mb = 08`nretain_days = 08`n`n[spool]`nmax_mb = 08`n`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 08m`nmax_runtime = 08s`n"
Test-Equal 'a supervisor reads 08 as eight, and runs' '0' ([string](Invoke-Once))
& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root run ok *> $null
Test-Equal 'so does a worker' '0' "$LASTEXITCODE"

Write-Host 'A launch that throws, after another job''s succeeded (V-02)'
New-VRoot 'launch' '1s'
Set-VLoop 'a'
Set-VScript 'b.cmd' @('exit /b 0')
$vsup = Start-VSupervisor
# The temporary name of every launch record b could get in the next minutes
# is taken by a directory: b's launch throws, a's does not. Before the jobs
# exist, so that their first slot finds it there.
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'state\locks'))
$t0 = [DateTime]::UtcNow
for ($s = 0; $s -lt 150; $s++) {
    $ts = $t0.AddSeconds($s).ToString('yyyyMMddTHHmmssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    foreach ($seq in 1..40) { [void][System.IO.Directory]::CreateDirectory((Join-Path $root "state\locks\b.$ts-$($vsup.Id)-$seq.launch.tmp.$($vsup.Id)")) }
}
Add-VConfig "`n[job.a]`nfile = scripts\a.cmd`nrun_every = 2s`n`n[job.b]`nfile = scripts\b.cmd`nrun_every = 2s`n"
Wait-Until { (Get-VCount 'job b: could not be launched') -ge 2 } 300
Test-Equal 'the job whose launch throws is said, each time' 'True' ([string]((Get-VCount 'job b: could not be launched') -ge 2))
Test-Equal 'the job started before it is started once, not again every tick' '1' ([string](Get-VCount 'job a: run .* started'))
# Its worker may still be starting: the token is its claim of the launch.
# The launch record goes a moment after the token is there: it is deleted
# while it is still held (11.2), and Windows lists it until it is let go.
Wait-Until { (Get-VLocks 'a.*.token') -ge 1 } 240
Wait-Until { (Get-VLocks 'a.*.launch') -eq 0 } 20
Test-Equal 'one worker, one token' '1 0' "$(Get-VLocks 'a.*.token') $(Get-VLocks 'a.*.launch')"
Test-Equal 'and the tick did not fail for it' '0' ([string](Get-VCount 'tick failed'))
Stop-VLoop 'a'
Stop-VRoot $vsup

Write-Host 'A run held by queue_one, and its job then disabled (V-08)'
New-VRoot 'held' '1s'
Set-VLoop 'q'
Add-VConfig "`n[job.q]`nfile = scripts\q.cmd`nrun_every = 2s`noverlap = queue_one`n"
Invoke-TickUntil { (Get-VCount 'job q: run .* started') -ge 1 }
$vpending = Join-Path $root 'state\pending'
$vheld = { (Test-Path -LiteralPath $vpending) -and ([System.IO.File]::ReadAllText($vpending) -match '(?m)^queued=\s*q\s*$') }
Invoke-TickUntil $vheld
Test-Equal 'queue_one holds the next run' 'True' ([string](& $vheld))
Add-VConfig "enabled = false`n"
Invoke-OnceAlone
Test-Equal 'disabled: the held run is dropped, and it is said' '1' ([string](Get-VCount 'job q: the run held for it is dropped: the job is disabled'))
# The active run ends; nothing must start in its place.
Stop-VLoop 'q'
Wait-Until { (Get-VLocks 'q.*.token') -eq 0 } 120
Invoke-OnceAlone; Start-Sleep -Seconds 1; Invoke-OnceAlone
Test-Equal 'and it is never started' '1' ([string](Get-VCount 'job q: run .* started'))
Stop-VRoot $null

Write-Host 'A run held by queue_one, whose file then goes missing'
# The held run was admitted when the active run ended, and not started,
# its file being missing: dropped, and nothing said (Vigil-Lean,
# Overlap.lean). FILE MISSING is reported; the run lost is said now.
New-VRoot 'heldmissing' '1s'
Set-VLoop 'q'
Add-VConfig "`n[job.q]`nfile = scripts\q.cmd`nrun_every = 2s`noverlap = queue_one`n"
Invoke-TickUntil { (Get-VCount 'job q: run .* started') -ge 1 }
$vpending = Join-Path $root 'state\pending'
$vheld = { (Test-Path -LiteralPath $vpending) -and ([System.IO.File]::ReadAllText($vpending) -match '(?m)^queued=\s*q\s*$') }
Invoke-TickUntil $vheld
Test-Equal 'file missing: queue_one holds the next run' 'True' ([string](& $vheld))
Stop-VLoop 'q'
Wait-Until { (Get-VLocks 'q.*.token') -eq 0 } 120
Remove-Item -LiteralPath (Join-Path $root 'scripts\q.cmd')
Invoke-OnceAlone; Start-Sleep -Seconds 1; Invoke-OnceAlone
Test-Equal 'file missing: the held run is not started, and it is said' '1' ([string](Get-VCount 'job q: its run is not started: its file is missing'))
Test-Equal 'file missing: and nothing else started' '1' ([string](Get-VCount 'job q: run .* started'))
Stop-VRoot $null

Write-Host 'Waiting for a first fetch, with a run in progress (V-04)'
New-VRoot 'waiting' '1s'
Set-VLoop 'long'
Add-VConfig "`n[job.long]`nfile = scripts\long.cmd`nrun_every = 2s`nmax_runtime = 20s`n"
Invoke-TickUntil { (Get-VCount 'job long: run .* started') -ge 1 }
# No tick until its worker has recorded it, then at once: a source that
# cannot be fetched, and a job that needs it.
Wait-Until { (Get-VStatus 'long') -ceq 'running' } 240
# As on a host where a fetched configuration has been in force: there is no
# local one to stay with, and nothing runs until its sources answer.
[System.IO.File]::WriteAllText((Join-Path $root 'state\config.fetched'), '')
Add-VConfig "`n[source.extra]`ntype = local`npath = $root\nowhere`n`n[job.fromsource]`nsource = extra`nfile = check.cmd`nrun_every = 1h`n"
Invoke-TickUntil { (Get-VStatus 'long') -cne 'running' } 60
$vjobs = Join-Path $root 'logs\supervisor\jobs.log'
Test-Equal 'the configuration waits for its first fetch' 'True' ([string]((Test-Path -LiteralPath $vjobs) -and ([System.IO.File]::ReadAllText($vjobs) -match '(?m)^  waiting for the first fetch\r?$')))
Test-Equal 'a run in progress is still held to its max_runtime' 'timed_out' (Get-VStatus 'long')
Test-Equal 'by the supervisor, while it waited' 'True' ([string]((Get-VCount 'job long: run .* passed max_runtime') -ge 1))
Stop-VLoop 'long'
Stop-VRoot $null

Write-Host 'A timeout marker that cannot be written: the run is stopped all the same'
New-VRoot 'nomarker' '1s'
Set-VLoop 'long'
Add-VConfig "`n[job.long]`nfile = scripts\long.cmd`nrun_every = 2s`nmax_runtime = 3s`n"
Invoke-TickUntil { (Get-VCount 'job long: run .* started') -ge 1 }
Wait-Until { (Get-VStatus 'long') -ceq 'running' } 240
$vlocks = Join-Path $root 'state\locks'
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
[void](& icacls.exe $vlocks /deny "${me}:(WD,AD)" 2>&1)
try { Invoke-TickUntil { (Get-VStatus 'long') -cne 'running' } 30 }
finally { [void](& icacls.exe $vlocks /remove:d $me 2>&1) }
Test-Equal 'marker not writable: it is said' 'True' ([string]((Get-VCount 'job long: run .*: its timeout marker could not be written') -ge 1))
Test-Equal 'and the run is stopped all the same' 'True' ([string]((Get-VStatus 'long') -cne 'running'))
# Failed once in the checks of #332, on PowerShell 7, and passed when run
# again on the same commit, and eight times here: shown, should it recur.
if ((Get-VStatus 'long') -ceq 'running') { Show-VRoot 'long' }
Stop-VLoop 'long'
Stop-VRoot $null

Write-Host 'A source added that cannot be fetched yet: what was running goes on'
New-VRoot 'first' '1s'
Set-VScript 'ok.cmd' @('exit /b 0')
Add-VConfig "`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 2s`n"
Invoke-TickUntil { (Get-VCount 'job ok: run .* started') -ge 1 }
$vjobs = Join-Path $root 'logs\supervisor\jobs.log'
$vbefore = Get-VCount 'job ok: run .* started'
Add-VConfig "`n[source.extra]`ntype = local`npath = $root\later`ncheck_every = 1s`n`n[job.fromsource]`nsource = extra`nfile = check.cmd`nrun_every = 2s`n"
$vsaid = { (Test-Path -LiteralPath $vjobs) -and ([System.IO.File]::ReadAllText($vjobs) -match '(?m)^  waiting for the first fetch: the last valid configuration stays active\r?$') }
Invoke-TickUntil { (& $vsaid) -and (Get-VCount 'job ok: run .* started') -gt $vbefore } 30
Test-Equal 'jobs.log says which configuration is in force' 'True' ([string](& $vsaid))
Test-Equal 'the job that was running still runs' 'True' ([string]((Get-VCount 'job ok: run .* started') -gt $vbefore))
# The last tick may have just launched a run: until its worker has written
# its state, the file still shows the run before. So the run is waited for
# by its launch record and token, which are there from the launch to the end.
Wait-Until { (Get-VLocks 'ok.*') -eq 0 } 240
Test-Equal 'and succeeds' 'succeeded' (Get-VStatus 'ok')
Test-Equal 'the job that needs the source does not run yet' '0' ([string](Get-VCount 'job fromsource: run .* started'))
# The source can be fetched now: the configuration that names it takes over.
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'later'))
Set-Content -LiteralPath (Join-Path $root 'later\check.cmd') -Value @('@echo off', 'exit /b 0')
$vrev = { (Test-Path -LiteralPath $vjobs) -and ([System.IO.File]::ReadAllText($vjobs) -match '(?m)^  revision ') }
Invoke-TickUntil $vrev 60
Test-Equal 'once fetched, the configuration that names the source is in force' 'True' ([string](& $vrev))
Invoke-TickUntil { (Get-VCount 'job fromsource: run .* started') -ge 1 } 30
Test-Equal 'and the job that needed it runs' 'True' ([string]((Get-VCount 'job fromsource: run .* started') -ge 1))
Stop-VRoot $null

Write-Host 'state_dir changed while a run is in progress (V-07)'
New-VRoot 'statedir' '1s'
Set-VLoop 'long'
Add-VConfig "`n[job.long]`nfile = scripts\long.cmd`nrun_every = 2s`n"
$vsup = Start-VSupervisor
Wait-Until { (Get-VLocks 'long.*.token') -ge 1 } 300
Test-Equal 'a run is in progress' '1' ([string](Get-VLocks 'long.*.token'))
[System.IO.File]::WriteAllText($vcfg, ([System.IO.File]::ReadAllText($vcfg) -replace '(?m)^instance = v$', "instance = v`nstate_dir = state2"))
Wait-Until { (Get-VCount 'state_dir is now .* takes effect when Vigil is next started') -ge 1 } 240
Test-Equal 'the supervisor says the change waits for the next start' '1' ([string](Get-VCount 'state_dir is now .* takes effect when Vigil is next started'))
Test-Equal 'it keeps the state directory it started with' 'False' ([string](Test-Path -LiteralPath (Join-Path $root 'state2\locks')))
Test-Equal 'and starts no second run beside the first' '1' ([string](Get-VCount 'job long: run .* started'))
# The first run is let go, and every later one ends at once. A worker
# started after the edit must find its launch record in the supervisor's
# directory, whatever the file says now: one that does not never runs the
# job, and writes no "run start".
Stop-VLoop 'long'
$vran = { @(Read-VLog 'logs\jobs\long' | Where-Object { $_ -match ' run start$' }).Count }
Wait-Until { (& $vran) -ge 2 } 480
Test-Equal 'a run started after the edit claims its launch there, and runs' 'True' ([string]((& $vran) -ge 2))
Test-Equal 'and nothing was ever put in the other directory' 'False' ([string](Test-Path -LiteralPath (Join-Path $root 'state2\locks')))
Stop-VRoot $vsup
Start-Sleep -Seconds 2

Write-Host 'The sender waits for a batch (4.5)'
# Without VIGIL_TEST_SENDER_BATCH: a sender starts once a file in the spool
# has waited 30 seconds or three ticks, whichever is less.
function Invoke-VBatchTick {
    $env:VIGIL_TEST_SENDER_BATCH = $null
    try { [void](Invoke-Once) } finally { $env:VIGIL_TEST_SENDER_BATCH = '0' }
}
function Test-VSender { [string]((Get-VLocks 'vigil_sender.*') -gt 0 -or (Test-Path -LiteralPath (Join-Path $root 'state\jobs\vigil_sender.state'))) }
function Wait-VSender {
    Wait-Until { (Get-VLocks 'vigil_sender.*') -eq 0 } 120
    Remove-Item -LiteralPath (Join-Path $root 'state\jobs\vigil_sender.state') -ErrorAction SilentlyContinue
}
$vin = { Join-Path $root 'spool\incoming' }
$vepoch = { [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
New-VRoot 'batch' '10s'
Add-VConfig "`n[backend.file]`npath = metrics\vigil.prom`n"
Invoke-VBatchTick
Test-Equal 'a 10s tick: the supervisor has its own events in the spool' 'True' ([string](@(Get-ChildItem -LiteralPath (& $vin) -Filter '*-vigil_supervisor.events').Count -gt 0))
Test-Equal 'but no sender for events that have just arrived' 'False' (Test-VSender)
[System.IO.File]::WriteAllText((Join-Path (& $vin) "$((& $vepoch) - 31)-vigil_supervisor.events"), '')
Invoke-VBatchTick
Test-Equal 'one that has waited 30 seconds starts one' 'True' (Test-VSender)
Wait-VSender
[System.IO.File]::WriteAllText((Join-Path (& $vin) "$((& $vepoch) + 3600)-vigil_supervisor.events"), '')
Invoke-VBatchTick
Test-Equal 'so does one from the future (a clock set back)' 'True' (Test-VSender)
Wait-VSender
# An epoch with a leading zero is not one Vigil writes: unreadable.
[System.IO.File]::WriteAllText((Join-Path (& $vin) "0$(& $vepoch)-vigil_supervisor.events"), '')
Invoke-VBatchTick
Test-Equal 'and one whose epoch has a leading zero (unreadable)' 'True' (Test-VSender)
Wait-VSender
New-VRoot 'batch1' '1s'
Add-VConfig "`n[backend.file]`npath = metrics\vigil.prom`n"
Invoke-VBatchTick
Test-Equal 'a 1s tick: no sender at once' 'False' (Test-VSender)
Start-Sleep -Seconds 4
Invoke-VBatchTick
Test-Equal 'one once a file has waited three ticks' 'True' (Test-VSender)
Wait-VSender

Write-Host 'With no backend, no events and no sender (4.5)'
# Nothing would receive them: the supervisor writes none of its own and
# starts no sender, and what a sender would take is deleted instead.
New-VRoot 'nobackend' '1s'
Set-VScript 'ok.cmd' @('echo metric ok 1')
# Hourly, so no run starts during the test: one is run by hand, and leaves
# its events in the spool.
Add-VConfig "`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 1h`n"
$gone = Join-Path $root 'spool\backends\gone'
[void](New-Item -ItemType Directory -Force -Path $gone)
[System.IO.File]::WriteAllText((Join-Path $gone '1-x.events'), '')
[void](Invoke-Once)
Test-Equal 'no backend: a run succeeds all the same' '0' "$((Invoke-Vigil run ok).Code)"
Test-Equal 'no backend: its events are in the spool' '1' "$(@(Get-ChildItem -LiteralPath (& $vin) -Filter '*-ok-*.events' -ErrorAction SilentlyContinue).Count)"
[void](Invoke-Once)
Test-Equal 'no backend: no sender is started' 'False' (Test-VSender)
Test-Equal 'no backend: the supervisor writes no events' '0' "$(@(Get-ChildItem -LiteralPath (& $vin) -Filter '*vigil_supervisor*' -ErrorAction SilentlyContinue).Count)"
Test-Equal "no backend: a run's events go once it has ended" '0' "$(@(Get-ChildItem -LiteralPath (& $vin) -Filter '*-ok-*.events' -ErrorAction SilentlyContinue).Count)"
Test-Equal 'no backend: a removed backend left nothing queued' 'False' "$(Test-Path -LiteralPath $gone)"
Add-VConfig "`n[backend.file]`npath = metrics\vigil.prom`n"
Invoke-TickUntil { (Test-VSender) -ceq 'True' } 10
Test-Equal 'a backend added: a sender delivers again' 'True' (Test-VSender)
Wait-VSender
# --- What the second core verification found (backlog 82) -----------------
# A write is made to fail by VIGIL_TEST_WRITE_FAIL (22.4.10): a file of
# patterns, read at each write, so each test says which file cannot be
# written, and for how long. Precheck refuses it, and none runs here.
$vfail = "$mainRoot.fail"
$env:VIGIL_TEST_WRITE_FAIL = $vfail
# Vigil reads this file at every write it makes (22.4.10): one of its
# processes may have it open at this instant, and Windows then refuses to
# write it. Tried again, for two seconds.
function Write-VRefused {
    param([string]$Text)
    for ($try = 1; ; $try++) {
        try { [System.IO.File]::WriteAllText($vfail, $Text); return }
        catch [System.IO.IOException] { if ($try -ge 40) { throw }; Start-Sleep -Milliseconds 50 }
    }
}
function Set-VRefused { param([string[]]$Patterns) Write-VRefused (($Patterns -join "`r`n") + "`r`n") }
function Clear-VRefused { Write-VRefused '' }
function Get-VEvents { param([string]$Job) @(Get-ChildItem -LiteralPath (& $vin) -Filter "*-$Job-*.events" -ErrorAction SilentlyContinue).Count }
function Get-VJobsLog { $f = Join-Path $root 'logs\supervisor\jobs.log'; if (Test-Path -LiteralPath $f) { Read-Shared $f } else { '' } }
# vigil run with a crash point (22.4.1): its worker dies there.
function Invoke-VFaultRun {
    param([string]$Point, [string]$Job)
    $env:VIGIL_FAULT = $Point
    try { [void](Invoke-Vigil run $Job) } finally { Remove-Item Env:\VIGIL_FAULT }
}
Clear-VRefused

Write-Host 'A rejected edit while waiting for a first fetch: none of its settings apply'
# Nothing runs until the source answers, under the settings of the last
# valid local file. bash read the file again for them, and it was the one
# just rejected: its log directory was taken (Vigil-Lean, Reload.lean).
New-VRoot 'rejectwait' '1s'
Add-VConfig "`n[source.extra]`ntype = local`npath = $root\nowhere`n`n[job.fromsource]`nsource = extra`nfile = check.cmd`nrun_every = 1h`n"
$vsup = Start-VSupervisor
$vwait = { (Get-VJobsLog) -match '(?m)^  waiting for the first fetch\r?$' }
Wait-Until $vwait 240
Test-Equal 'rejected while waiting: the configuration waits for its first fetch' 'True' ([string](& $vwait))
Add-VConfig "`n[log]`ndir = $root\moved`nnot a line`n"
Wait-Until { (Get-VCount 'configuration rejected') -ge 1 } 240
Start-Sleep -Seconds 3
Test-Equal 'rejected while waiting: it is said' '1' ([string](Get-VCount 'configuration rejected'))
Test-Equal "rejected while waiting: the rejected file's log directory is not taken" 'False' ([string](Test-Path -LiteralPath (Join-Path $root 'moved')))
Test-Equal 'rejected while waiting: jobs.log still says so where it was' 'True' ([string]((Get-VJobsLog) -match '(?m)^CONFIGURATION REJECTED'))
Stop-VRoot $vsup
Start-Sleep -Seconds 2

Write-Host 'A file of its own that the supervisor cannot write: the tick goes on (backlog 82)'
# Four jobs, in this order in the configuration. The cursor of the second
# cannot be written, nor jobs.log, nor the supervisor's own events. The
# jobs before and after it are started all the same, and the run of the
# last, started by hand so that there is one run of it, is still stopped
# at its max_runtime. (Its schedule never comes due: with run_every = 1h a
# slot did, when the suite ran across the top of an hour.) The tick was one
# try: the first write that threw ended it there.
New-VRoot 'writes' '1s'
Set-VScript 'ok.cmd' @('exit /b 0')
Set-VLoop 'long'
Add-VConfig "`n[backend.file]`npath = metrics\vigil.prom`n"
foreach ($j in 'first', 'a', 'last') { Add-VConfig "`n[job.$j]`nfile = scripts\ok.cmd`nrun_every = 5s`n" }
Add-VConfig "`n[job.long]`nfile = scripts\long.cmd`nrun_every = 3650d`nmax_runtime = 2s`n"
$vstarted = { param([string]$Job) Get-VCount "job ${Job}: run .* started" }
Invoke-TickUntil { (& $vstarted 'first') -ge 1 -and (& $vstarted 'a') -ge 1 -and (& $vstarted 'last') -ge 1 } 60
Wait-Until { (Get-VLocks 'a.*') -eq 0 } 120
$vlong = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'long')
Wait-Until { (Get-VStatus 'long') -ceq 'running' } 240
$nFirst = & $vstarted 'first'; $nA = & $vstarted 'a'; $nLast = & $vstarted 'last'
Test-Equal 'each job has run' 'True' ([string]($nFirst -ge 1 -and $nA -ge 1 -and $nLast -ge 1))
$line0 = @((Get-VJobsLog) -split "`r?`n")[0]
Set-VRefused '*\schedule\a.cursor', '*\logs\supervisor\jobs.log', '*\spool\incoming\*-vigil_supervisor.events'
# The next slot of each passes, and long is past its max_runtime.
Start-Sleep -Seconds 5
Invoke-TickUntil { (& $vstarted 'first') -gt $nFirst -and (& $vstarted 'last') -gt $nLast -and (Get-VStatus 'long') -cne 'running' } 30
Test-Equal 'a cursor that cannot be written: it is said' 'True' ([string]((Get-VCount 'job a: its schedule cursor could not be written') -ge 1))
Test-Equal 'and nothing is started for the slot, at that tick or the next' "$nA" ([string](& $vstarted 'a'))
Test-Equal 'the job before it in the configuration is started all the same' 'True' ([string]((& $vstarted 'first') -gt $nFirst))
Test-Equal 'and the job after it' 'True' ([string]((& $vstarted 'last') -gt $nLast))
Test-Equal 'a run past its max_runtime is stopped all the same' 'timed_out' (Get-VStatus 'long')
Test-Equal 'jobs.log cannot be written: it is said' 'True' ([string]((Get-VCount 'jobs\.log could not be written') -ge 1))
Test-Equal 'and the last one written stays' $line0 (@((Get-VJobsLog) -split "`r?`n")[0])
Test-Equal "the supervisor's own events cannot be written: it is said" 'True' ([string]((Get-VCount "the supervisor's own events could not be written") -ge 1))
Test-Equal 'and no tick failed for any of it' '0' ([string](Get-VCount 'tick failed'))
Stop-VLoop 'long'
$vlong.WaitForExit()
Clear-VRefused
Invoke-OnceAlone
$c1 = [System.IO.File]::ReadAllText((Join-Path $root 'state\schedule\a.cursor'))
Test-Equal 'once its cursor can be written, the slot is dealt with' "$($nA + 1)" ([string](& $vstarted 'a'))
Test-Equal 'and jobs.log is written again' 'False' ([string](@((Get-VJobsLog) -split "`r?`n")[0] -ceq $line0))
Wait-Until { (Get-VLocks 'a.*') -eq 0 } 120
Invoke-OnceAlone
# A run for each slot, and no more: the last tick started one only if a
# new slot had come, and then the cursor moved.
$n = & $vstarted 'a'
Test-Equal 'a run is started only when the cursor moves' 'True' ([string]($n -eq $nA + 1 -or ($n -eq $nA + 2 -and [System.IO.File]::ReadAllText((Join-Path $root 'state\schedule\a.cursor')) -cne $c1)))
Stop-VRoot $null

Write-Host "A run's outcome that the supervisor cannot write, with no backend (backlog 82)"
# The worker dies after writing its events and before its final state: the
# events are what proves how the run ended (4.3). The supervisor reads
# them, and then cannot write the state. The run is not concluded: nothing
# is said or counted of its outcome, and its token and its events stay
# until a tick can write it.
New-VRoot 'outcome' '1s'
Set-VScript 'ok.cmd' @('echo metric ok 1')
Add-VConfig "`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 1h`n"
[void](Invoke-Once)
Invoke-VFaultRun 'worker.after_spool' 'ok'
Test-Equal 'a worker died before its final state: events, a token, and a state that says running' '1 1 running' "$(Get-VEvents 'ok') $(Get-VLocks 'ok.*.token') $(Get-VStatus 'ok')"
Set-VRefused '*\jobs\ok.state'
[void](Invoke-Once)
$vunwritten = 'job ok: run .*: its outcome \(finished\) could not be written'
Test-Equal 'the outcome cannot be written: it is said' '1' ([string](Get-VCount $vunwritten))
Test-Equal 'and nothing is said of an outcome that is not recorded' '0' ([string](Get-VCount 'job ok: run .* finished'))
Test-Equal 'its events are kept: the only record of how it ended' '1' ([string](Get-VEvents 'ok'))
Test-Equal 'and its token' '1' ([string](Get-VLocks 'ok.*.token'))
Test-Equal 'jobs.log says the job is held, and why' 'True' ([string]((Get-VJobsLog) -match '(?m)^  ok: run .* is over, but its outcome could not be written'))
[void](Invoke-Once)
Test-Equal 'the next tick finds the same, and says it again' '2' ([string](Get-VCount $vunwritten))
Clear-VRefused
[void](Invoke-Once)
Test-Equal 'once it can be written, the run is recorded as it ended' 'succeeded' (Get-VStatus 'ok')
Test-Equal 'said once' '1' ([string](Get-VCount 'job ok: run .* finished \(succeeded\), reconciled from its spool file'))
Test-Equal 'its token goes' '0' ([string](Get-VLocks 'ok.*.token'))
Test-Equal 'and its events, as they do with no backend' '0' ([string](Get-VEvents 'ok'))
Test-Equal 'the job is no longer held' 'False' ([string]((Get-VJobsLog) -match 'its outcome could not be written'))

Write-Host 'A worker that cannot write its own final state (backlog 82)'
# The job itself makes its state file unwritable, so the write that fails
# is its worker's last one. The worker lets go of its token all the same:
# the state still says running, under that run id, and that is what keeps
# the events until the supervisor has concluded the run from them.
New-VRoot 'final' '1s'
Set-VScript 'ok.cmd' @("echo *\jobs\ok.state> `"$vfail`"", 'echo metric ok 1')
Add-VConfig "`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 1h`n"
[void](Invoke-Once)
[void](Invoke-Vigil run ok)
Test-Equal 'the worker could not write how its run ended, and let go of its token' 'running 0 1' "$(Get-VStatus 'ok') $(Get-VLocks 'ok.*.token') $(Get-VEvents 'ok')"
[void](Invoke-Once)
Test-Equal 'no backend: its events are kept though its token is gone' '1' ([string](Get-VEvents 'ok'))
Clear-VRefused
[void](Invoke-Once)
Test-Equal 'and the run is recorded as it ended, not as crashed' 'succeeded' (Get-VStatus 'ok')
# The same with a backend: a sender must not take the events either.
New-VRoot 'finalsent' '1s'
Set-VScript 'ok.cmd' @("echo *\jobs\ok.state> `"$vfail`"", 'echo metric ok 1')
Add-VConfig "`n[backend.file]`npath = metrics\vigil.prom`n`n[job.ok]`nfile = scripts\ok.cmd`nrun_every = 1h`n"
[void](Invoke-Once)
Wait-VSender
[void](Invoke-Vigil run ok)
[void](Invoke-Once)
Wait-VSender
Test-Equal 'a backend: a sender leaves the events of a run that is not concluded' '1' ([string](Get-VEvents 'ok'))
Clear-VRefused
[void](Invoke-Once)
Wait-VSender
Test-Equal 'the run is recorded as it ended' 'succeeded' (Get-VStatus 'ok')
for ($i = 0; $i -lt 10 -and (Get-VEvents 'ok') -gt 0; $i++) { [void](Invoke-Once); Wait-VSender }
$vprom = Join-Path $root 'metrics\vigil.prom'
Test-Equal 'and its events are then delivered' 'True' ([string]((Get-VEvents 'ok') -eq 0 -and (Test-Path -LiteralPath $vprom) -and ([System.IO.File]::ReadAllText($vprom) -match '(?m)^ok')))

Write-Host 'A crashed run whose outcome cannot be written is counted once (backlog 82)'
New-VRoot 'crashed' '1s'
Set-VScript 'ok.cmd' @('exit /b 0')
Add-VConfig "`n[job.x]`nfile = scripts\ok.cmd`nrun_every = 1h`n"
[void](Invoke-Once)
Invoke-VFaultRun 'worker.after_claim' 'x'
Set-VRefused '*\jobs\x.state'
[void](Invoke-Once); [void](Invoke-Once)
Test-Equal 'not written: nothing is said of a crash yet' '0' ([string](Get-VCount 'job x: run .* crashed'))
Test-Equal 'and its token stays' '1' ([string](Get-VLocks 'x.*.token'))
Clear-VRefused
[void](Invoke-Once); [void](Invoke-Once)
Test-Equal 'written: recorded crashed' 'crashed' (Get-VStatus 'x')
Test-Equal 'and said once' '1' ([string](Get-VCount 'job x: run .* crashed'))

Write-Host 'Two launchers of one job (backlog 82)'
# vigil run looked for a run of the job, then launched: of six started
# together, several ran at once. Each launcher now writes its launch
# record, then looks, and gives way to another it sees. The job marks a run
# that finds another in progress.
New-VRoot 'six' '1s'
Set-VScript 'slow.cmd' @('mkdir "%~dp0..\running" 2>nul || echo overlap>> "%~dp0..\marks"', 'echo s>> "%~dp0..\marks"', 'ping -n 9 127.0.0.1 >nul', 'rmdir "%~dp0..\running" 2>nul')
Add-VConfig "`n[job.slow]`nfile = scripts\slow.cmd`nrun_every = 1h`n"
[void](Invoke-Once)
# Three times: on Windows the race needs its timing, and does not show at
# every attempt.
$voverlap = 0; $vidle = 0; $vunsaid = 0
foreach ($round in 1..3) {
    Remove-Item -LiteralPath (Join-Path $root 'marks') -ErrorAction SilentlyContinue
    $vruns = @(foreach ($i in 1..6) {
            Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -RedirectStandardError (Join-Path $root "run.$i.err") -RedirectStandardOutput (Join-Path $root "run.$i.out") -ArgumentList @(
                '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'slow')
        })
    foreach ($p in $vruns) { $p.WaitForExit() }
    $vmarks = @(if (Test-Path -LiteralPath (Join-Path $root 'marks')) { [System.IO.File]::ReadAllLines((Join-Path $root 'marks')) | ForEach-Object { $_.Trim() } })
    $vran = @($vmarks | Where-Object { $_ -ceq 's' }).Count
    $voverlap += @($vmarks | Where-Object { $_ -ceq 'overlap' }).Count
    if ($vran -lt 1) { $vidle++ }
    $vrefused = @(Get-ChildItem -LiteralPath $root -Filter 'run.*.err' | Where-Object { [System.IO.File]::ReadAllText($_.FullName) -match 'not starting' }).Count
    if ($vrefused -ne 6 - $vran) { $vunsaid++ }
}
Test-Equal 'six vigil run of one job at once, three times: never two runs together' '0' "$voverlap"
Test-Equal 'and one of them runs each time' '0' "$vidle"
Test-Equal 'the others say so, and start nothing' '0' "$vunsaid"
Test-Equal 'nothing is left behind' '0' ([string](Get-VLocks 'slow.*'))
# The supervisor looks too. Here a run started by hand is in progress, and
# beside it lies a launch record that was never claimed. The tick accounts
# for the record (it abandons it), finds the job free, and comes to start
# it: its look, after writing its own launch record, finds the token.
New-VRoot 'look' '1s'
Set-VLoop 'slow'
Add-VConfig "`n[job.slow]`nfile = scripts\slow.cmd`nrun_every = 2s`n"
Invoke-OnceAlone
$vrun = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'slow')
Wait-Until { (Get-VLocks 'slow.*.token') -ge 1 } 240
[System.IO.File]::WriteAllText((Join-Path $root 'state\locks\slow.20200101T000000Z-1.launch'), "[launch]`njob           = slow`nrun_id        = 20200101T000000Z-1`nlaunch_epoch  = 1577836800`n")
Start-Sleep -Seconds 2
Invoke-OnceAlone
Test-Equal 'the launch never claimed is abandoned' '1' ([string](Get-VCount 'job slow: launch 20200101T000000Z-1 abandoned'))
Test-Equal 'the supervisor starts no run beside the one in progress' '0' ([string](Get-VCount 'job slow: run .* started'))
Test-Equal 'and says it gave way' '1' ([string](Get-VCount 'job slow: not started: another run of it'))
Test-Equal 'its own launch record is gone, and one token is there' '0 1' "$(Get-VLocks 'slow.*.launch') $(Get-VLocks 'slow.*.token')"
Stop-VLoop 'slow'
$vrun.WaitForExit()
Stop-VRoot $null

Write-Host 'Waiting for a first fetch, the spool is still bounded (backlog 82)'
# No sender runs until the first fetch, and only a sender applied max_age:
# the supervisor's own events, one file a tick, had nothing to bound them.
New-VRoot 'bounded' '1s'
Add-VConfig "`n[spool]`nmax_age = 1h`n"
[void](Invoke-Once)
[System.IO.File]::WriteAllText((Join-Path $root 'state\config.fetched'), '')
Add-VConfig "`n[source.extra]`ntype = local`npath = $root\nowhere`n`n[job.fromsource]`nsource = extra`nfile = check.cmd`nrun_every = 1h`n"
$e = & $vepoch
[void](New-Item -ItemType Directory -Force -Path (& $vin))
foreach ($age in 7200, 1800) { [System.IO.File]::WriteAllText((Join-Path (& $vin) "$($e - $age)-vigil_supervisor.events"), '') }
[void](Invoke-Once)
Test-Equal 'waiting for the first fetch' 'True' ([string]((Get-VJobsLog) -match '(?m)^  waiting for the first fetch\r?$'))
Test-Equal 'no sender is started' 'False' (Test-VSender)
Test-Equal 'events older than max_age are dropped by the supervisor' '0' ([string](@(Get-ChildItem -LiteralPath (& $vin) -Filter "$($e - 7200)-*").Count))
Test-Equal 'younger ones are kept' '1' ([string](@(Get-ChildItem -LiteralPath (& $vin) -Filter "$($e - 1800)-*").Count))
Test-Equal 'and it is said' '1' ([string](Get-VCount 'waiting for the first fetch: events older than max_age'))
[System.IO.File]::WriteAllText($vcfg, ([System.IO.File]::ReadAllText($vcfg) -replace '(?m)^max_age = 1h$', 'max_age = 0s'))
[System.IO.File]::WriteAllText((Join-Path (& $vin) "$($e - 7400)-vigil_supervisor.events"), '')
[void](Invoke-Once)
Test-Equal 'max_age = 0s: nothing is too old' '1' ([string](@(Get-ChildItem -LiteralPath (& $vin) -Filter "$($e - 7400)-*").Count))
Wait-Until { (Get-VLocks 'vigil_fetch.*') -eq 0 } 120

# --- What fixing those found (backlog 83) ----------------------------------
Write-Host 'A run is not replaced while its record cannot be written (backlog 83)'
# Under on_uncertain = replace a run is started beside an uncertain one, and
# takes the job's state file: from then on the recovery record is all that
# tells the uncertain run from the job's latest. So nothing is started
# beside a run whose record could not be written (21). x's run is alive (a
# process holds its token) and past its deadline, with a job process that is
# not provably its own.
New-VRoot 'unrec' '1s'
Set-VScript 'quick.cmd' @('ping -n 2 127.0.0.1 >nul')
Add-VConfig "`n[job.x]`nfile = scripts\quick.cmd`nrun_every = 2s`non_uncertain = replace`n"
$xlocks = Join-Path $root 'state\locks'
[void](New-Item -ItemType Directory -Force -Path $xlocks, (Join-Path $root 'state\jobs'))
. (Join-Path $repo 'app\lib\windows\Worker.ps1')
$xunrelated = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '3600', '127.0.0.1' -PassThru -WindowStyle Hidden
$xrid = '20260101T000000Z-9-x'
$xtoken = Join-Path $xlocks "x.$xrid.token"
[System.IO.File]::WriteAllText($xtoken, '')
$xholder = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
    "`$f = [System.IO.File]::Open('$xtoken', 'Open', 'Read', 'None'); Start-Sleep -Seconds 600")
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\x.state'),
    "[state]`nschema_version = 1`njob = x`nrun_id = $xrid`nstatus = running`nboot_id = $(Get-VigilBootId)`nstarted_epoch = $(& $vepoch)`n" +
    "deadline_epoch = 1`njob_pid = $($xunrelated.Id)`njob_name = cmd.exe`n")
# Until the stand-in has its token open.
Wait-Until { try { $s = [System.IO.File]::Open($xtoken, 'Open', 'Read', 'None'); $s.Dispose(); $false } catch { $true } } 60
Set-VRefused '*\recovery\x.recovery'
[void](Invoke-Once); Start-Sleep -Seconds 3; [void](Invoke-Once); Start-Sleep -Seconds 3; [void](Invoke-Once)
Test-Equal 'a recovery record that cannot be written: it is said' 'True' ([string]((Get-VCount 'job x: its recovery record could not be written') -ge 1))
Test-Equal 'and no run is started beside the uncertain one' '0' ([string](Get-VCount 'job x: run \S+ started'))
Test-Equal 'the job is held, and listed as uncertain' 'True' ([string]((Get-VJobsLog) -match '(?m)^  x: past max_runtime'))
Clear-VRefused
Start-Sleep -Seconds 3; [void](Invoke-Once); Start-Sleep -Seconds 3; [void](Invoke-Once)
Test-Equal 'once it can be written, a run is started beside it' 'True' ([string]((Get-VCount 'job x: run \S+ started beside an uncertain run') -ge 1))
Test-Equal 'and the record names the uncertain run' $xrid (Get-StateValue (Join-Path $root 'state\recovery\x.recovery') 'run_id')
foreach ($xp in @($xholder, $xunrelated)) { if (-not $xp.HasExited) { Stop-Process -Id $xp.Id -Force -ErrorAction SilentlyContinue } }

Write-Host 'Beside an uncertain run, a run started by hand is seen (8)'
# Under on_uncertain = replace the supervisor passes over the uncertain
# run's token, which is there on purpose, and only its: a run vigil run
# started after the tick looked at the job has a token too, and the slot's
# run gives way to it. Before 1.5.18 every token was passed over then, and
# the two ran side by side (Vigil-Lean, Launch.lean). x's uncertain run is
# set up as above, its record refused until a slot of x is due. Then a tick
# pauses before x's launch record (launch.before_record), and a second
# token, held, appears meanwhile: the run by hand.
New-VRoot 'byhand' '1s'
Set-VScript 'quick.cmd' @('ping -n 2 127.0.0.1 >nul')
Add-VConfig "`n[job.x]`nfile = scripts\quick.cmd`nrun_every = 2s`non_uncertain = replace`n"
$xlocks = Join-Path $root 'state\locks'
[void](New-Item -ItemType Directory -Force -Path $xlocks, (Join-Path $root 'state\jobs'))
$xunrelated = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '3600', '127.0.0.1' -PassThru -WindowStyle Hidden
$xrid = '20260101T000000Z-9-x'
$xtoken = Join-Path $xlocks "x.$xrid.token"
$htoken = Join-Path $xlocks 'x.20260101T000001Z-8.token'
$xholders = New-Object System.Collections.Generic.List[object]
function Start-VTokenHolder {
    param([string]$Token)
    [System.IO.File]::WriteAllText($Token, '')
    $xholders.Add((Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
                "`$f = [System.IO.File]::Open('$Token', 'Open', 'Read', 'None'); Start-Sleep -Seconds 600")))
    # Until the stand-in has its token open.
    Wait-Until { try { $s = [System.IO.File]::Open($Token, 'Open', 'Read', 'None'); $s.Dispose(); $false } catch { $true } } 60
}
Start-VTokenHolder $xtoken
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\x.state'),
    "[state]`nschema_version = 1`njob = x`nrun_id = $xrid`nstatus = running`nboot_id = $(Get-VigilBootId)`nstarted_epoch = $(& $vepoch)`n" +
    "deadline_epoch = 1`njob_pid = $($xunrelated.Id)`njob_name = cmd.exe`n")
Set-VRefused '*\recovery\x.recovery'
[void](Invoke-Once); Start-Sleep -Seconds 3; [void](Invoke-Once)
Clear-VRefused
Start-Sleep -Seconds 3
$env:VIGIL_FAULT = 'launch.before_record'
$env:VIGIL_FAULT_SLEEP = '10'
$xtick = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise', '--once')
Remove-Item Env:\VIGIL_FAULT, Env:\VIGIL_FAULT_SLEEP
# Until the tick has looked at x: its recovery record is written then.
Wait-Until { Test-Path -LiteralPath (Join-Path $root 'state\recovery\x.recovery') } 60
Start-VTokenHolder $htoken
$xtick.WaitForExit()
Test-Equal 'beside an uncertain run: the run by hand is seen, and the slot gives way' 'True' ([string]((Get-VCount 'job x: not started: another run of it is being started') -ge 1))
Test-Equal 'beside an uncertain run: nothing is started beside the run by hand' '0' ([string](Get-VCount 'job x: run \S+ started'))
$xholders.Add($xunrelated)
foreach ($xp in $xholders) { if (-not $xp.HasExited) { Stop-Process -Id $xp.Id -Force -ErrorAction SilentlyContinue } }

Remove-Item Env:\VIGIL_TEST_WRITE_FAIL
Remove-Item -LiteralPath $vfail -ErrorAction SilentlyContinue


Write-Host 'A reader of the lock file is not another supervisor (backlog 83)'
# On Linux and macOS a supervisor that started took a program reading
# state\supervisor.lock for another supervisor, and exited (12.4). Windows
# was not affected: the lock is opened for writing and shared for reading,
# so a reader that lets others write, as a scanner does, is no obstacle.
# The same checks here, so that it stays so.
New-VRoot 'reader' '1s'
[void](Invoke-Once)
$xlock = Join-Path $root 'state\supervisor.lock'
$xopen = [System.IO.File]::Open($xlock, 'Open', 'Read', 'ReadWrite')
try { Test-Equal 'a supervisor starts while a process reads the lock file' '0' "$(Invoke-Once)" } finally { $xopen.Dispose() }
$xopen = [System.IO.File]::Open($xlock, 'Open', 'ReadWrite', 'ReadWrite')
try { Test-Equal 'a process that has the lock open for writing is taken for one' '1' "$(Invoke-Once)" } finally { $xopen.Dispose() }
Test-Equal 'once it has gone, a supervisor starts again' '0' "$(Invoke-Once)"

# --- What fixing those found in its turn (backlog 84) ----------------------
Write-Host 'Two ticks in one second: the events of the first are not written over (backlog 84)'
# The supervisor's events for a tick are in a file named by the tick's
# second (4.5). A supervisor that stops and one that starts can tick in the
# same second (a restart, a reload after an update, vigil supervise --once
# twice), and the second wrote its file over the first's where no sender had
# taken it yet: that tick's counts, and the zeros that lower a gauge, which
# are sent once, were lost. Here the name of every second of the next five
# minutes is taken, as a tick in that second leaves it, so the tick below
# finds its own taken whichever second it is in. The root waits for its
# first fetch: the supervisor writes its events and starts no sender (16.5),
# so the spool stays as the ticks leave it. The tick starts a fetcher, whose
# source is not there: its own events, a failure counted, are named by its
# second in the same way, and that name is taken too.
# Twice: with the names taken in incoming\, where a tick leaves its file,
# and then further on, where a sender has put it and a backend that is down
# has not taken it yet (the supervisor's in a backend's queue, the fetcher's
# in fanout\). A file written under such a name would be put over the one
# queued by the next sender.
foreach ($place in 'incoming', 'queued') {
    New-VRoot "second-$place" '1s'
    [void](Invoke-Once)
    [System.IO.File]::WriteAllText((Join-Path $root 'state\config.fetched'), '')
    Add-VConfig "`n[source.extra]`ntype = local`npath = $root\nowhere`n`n[job.fromsource]`nsource = extra`nfile = check.cmd`nrun_every = 1h`n"
    $xin = Join-Path $root 'spool\incoming'
    $xwas = @{ vigil_supervisor = $xin; vigil_fetch = $xin }
    if ($place -ceq 'queued') { $xwas = @{ vigil_supervisor = (Join-Path $root 'spool\backends\gone'); vigil_fetch = (Join-Path $root 'spool\fanout') } }
    [void](New-Item -ItemType Directory -Force -Path $xin, $xwas.vigil_supervisor, $xwas.vigil_fetch)
    $xe = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    foreach ($s in $xe..($xe + 300)) {
        foreach ($who in 'vigil_supervisor', 'vigil_fetch') { [System.IO.File]::WriteAllText((Join-Path $xwas[$who] "$s-$who.events"), "$s vigil.heartbeat 1 gauge instance=v`n") }
    }
    [void](Invoke-Once)
    # The fetcher the tick started has ended.
    Wait-Until { (Get-VLocks 'vigil_fetch.*') -eq 0 } 240
    $xjobs = Join-Path $root 'logs\supervisor\jobs.log'
    Test-Equal "${place}: waiting for the first fetch, and no sender" 'True|False' "$((Test-Path -LiteralPath $xjobs) -and ([System.IO.File]::ReadAllText($xjobs) -match '(?m)^  waiting for the first fetch\r?$'))|$((Get-VLocks 'vigil_sender.*') -gt 0 -or (Test-Path -LiteralPath (Join-Path $root 'state\jobs\vigil_sender.state')))"
    foreach ($who in 'vigil_supervisor', 'vigil_fetch') {
        $xdir = $xwas[$who]
        $xwhole = @($xe..($xe + 300) | Where-Object { $f = Join-Path $xdir "$_-$who.events"; (Test-Path -LiteralPath $f) -and ([System.IO.File]::ReadAllText($f) -ceq "$_ vigil.heartbeat 1 gauge instance=v`n") }).Count
        Test-Equal "$place, ${who}: every file that was there is as it was" '301' "$xwhole"
        # Its own: the one file of that name in incoming\ whose second is
        # none of those taken.
        $xown = @(Get-ChildItem -LiteralPath $xin -Filter "*-$who.events" | Where-Object { $n = [long]($_.Name -replace '-.*$', ''); $n -lt $xe -or $n -gt ($xe + 300) })
        Test-Equal "$place, ${who}: it wrote a file of its own, under a name that was free" '1' "$($xown.Count)"
        # Its events carry the second it is named by, as those of every file
        # in the spool do (backlog 85). They carried the second of the tick,
        # of which the files before it had spoken already: a store that
        # keeps one value for a series at one time kept theirs.
        $xstamps = if ($xown.Count -eq 1) { @([System.IO.File]::ReadAllLines($xown[0].FullName) | ForEach-Object { $_ -replace ' .*$', '' } | Sort-Object -Unique) -join ' ' } else { 'no file' }
        Test-Equal "$place, ${who}: and its events carry the second it is named by" "$(if ($xown.Count -eq 1) { $xown[0].Name -replace '-.*$', '' } else { 'one file' })" $xstamps
    }
}

# --- What fixing those found once more (backlog 85) ------------------------
Write-Host "A file of Vigil's own named by a later second: its events carry that second (backlog 85)"
# The stamping by itself (4.5): the events of the second the file was made
# in are given the second it is named by, and no other line is touched.
. (Join-Path $repo 'app\lib\windows\Worker.ps1')
$xunit = "$mainRoot.v-unit\incoming"
[void](New-Item -ItemType Directory -Force -Path $xunit)
[System.IO.File]::WriteAllText((Join-Path $xunit '100-vigil_logs.events'), '')
$xseen = try {
    $xpath = Get-VigilOwnEventsPath -Dir $xunit -Epoch 100 -Name 'vigil_logs'
    $xtext = Get-VigilOwnEventsText -Path $xpath -Epoch 100 -Events @('100 a 1 gauge x=1', '99 b 2 gauge x=1', '100 c 3 count x=1')
    $xsame = Get-VigilOwnEventsPath -Dir $xunit -Epoch 100 -Name 'vigil_fetch'
    "$([System.IO.Path]::GetFileName($xpath))|$($xtext -replace "`n", ';')|$([System.IO.Path]::GetFileName($xsame))|$((Get-VigilOwnEventsText -Path $xsame -Epoch 100 -Events @('100 a 1 gauge x=1')) -replace "`n", ';')"
}
catch { "it threw: $($_.Exception.Message)" }
Test-Equal "its events of the second it was made in carry the name's, and no other does; a file named by its own second is as it was made" `
    '101-vigil_logs.events|101 a 1 gauge x=1;99 b 2 gauge x=1;101 c 3 count x=1;|100-vigil_fetch.events|100 a 1 gauge x=1;' $xseen

Write-Host 'A job that leaves a program running keeps neither its run nor its job (backlog 85)'
# A job that starts a program and leaves it running (start /b, a service
# started by hand) gives it what it had itself: its output and the run's
# token. The job's output was two pipes, and the worker waited for them to
# end: the run stayed "running" until the program ended, the job was never
# due again meanwhile, and past its max_runtime, its own process long gone,
# nothing could be proven to be the run's any more, so it was held as
# uncertain. On Linux and macOS the output is two files, and the run is
# recorded when the job's own process ends: so it is here now. The job
# leaves a program running the first time it runs, and is due every two
# seconds, with a max_runtime of six. Its first run is recorded and its
# events leave the spool; it runs again beside the program; the program is
# left alone, its output too, well past that max_runtime; nothing is
# uncertain and nothing times out; and the token the program holds, marked
# concluded, goes at a tick after the program has. The program is a batch
# file that writes a line to its output every two seconds and then notes
# that it has, until stay.stop appears, five minutes at most: a batch file
# is ended at the first line it cannot write.
New-VRoot 'left' '1s'
Add-VConfig "`n[job.leaver]`nfile        = scripts\leave.cmd`nrun_every   = 2s`nmax_runtime = 6s`n"
Set-VScript 'leave.cmd' @('echo metric ran 1', 'if exist "%~dp0left.once" exit /b 0', '>"%~dp0left.once" echo %VIGIL_RUN_ID%', 'start "" /b cmd /c "%~dp0stay.cmd"')
Set-VScript 'stay.cmd' @('set n=0', ':w', 'if exist "%~dp0stay.stop" exit /b 0', 'set /a n+=1', 'echo still here %n%',
    '>"%~dp0stay.wrote" echo %n%', 'if %n% geq 150 exit /b 0', 'ping -n 3 127.0.0.1 >nul', 'goto w')
# How many lines the program has written to its output so far: what its
# note says, 0 while there is none.
function Get-VWrote { try { return [int]([System.IO.File]::ReadAllText((Join-Path $root 'scripts\stay.wrote')).Trim()) } catch { return 0 } }
# Waits, 20 seconds at most, for it to have written more than $Than lines;
# returns how many it has.
function Wait-VWrote { param([int]$Than) for ($i = 0; $i -lt 40 -and (Get-VWrote) -le $Than; $i++) { Start-Sleep -Milliseconds 500 }; return (Get-VWrote) }
$xstate = Join-Path $root 'state\jobs\leaver.state'
try {
    Invoke-TickUntil { Test-Path -LiteralPath (Join-Path $root 'scripts\left.once') } 30
    # The run that left the program, by the id the job was given.
    $x1 = ''
    Wait-Until { $script:x1 = try { [System.IO.File]::ReadAllText((Join-Path $root 'scripts\left.once')).Trim() } catch { '' }; [bool]$script:x1 } 20
    $x1 = $script:x1
    Invoke-TickUntil { @(Read-VLog 'logs\jobs\leaver' | Where-Object { $_ -match "$x1 run end " }).Count -gt 0 -or (Get-VCount ' is uncertain ') -gt 0 } 45
    $xw1 = Wait-VWrote 0
    Test-Equal 'left running: the first run is recorded when its own process ends, and the program writes on' '1|True' "$(@(Read-VLog 'logs\jobs\leaver' | Where-Object { $_ -match "$x1 run end succeeded in [0-9]s" }).Count)|$($xw1 -ge 1 -and (Wait-VWrote $xw1) -gt $xw1)"
    # Until a later run has been recorded, and the first run's max_runtime
    # is well behind: what is seen then is kept, since the job runs on.
    $xpast = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 8
    $script:xseen = ''
    Invoke-TickUntil {
        $r = Get-StateValue $xstate 'run_id'
        $s = Get-VStatus 'leaver'
        if ($r -and $r -cne $x1 -and $s -ceq 'succeeded') { $script:xseen = "True|$s" }
        $script:xseen -and [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() -ge $xpast
    } 40
    Test-Equal 'left running: the job runs again beside it' 'True|succeeded' $script:xseen
    $xw2 = Get-VWrote
    Test-Equal 'left running: past its max_runtime nothing is uncertain and nothing has timed out, and the program writes on' '0|0|0|True' "$(Get-VCount ' is uncertain ')|$(@(Get-ChildItem -LiteralPath (Join-Path $root 'state\recovery') -ErrorAction SilentlyContinue).Count)|$(Get-VCount ' passed max_runtime')|$((Wait-VWrote $xw2) -gt $xw2)"
    Test-Equal "left running: the first run's token is still held, and marked concluded" '1|1' "$(Get-VLocks "leaver.$x1.token")|$(Get-VLocks "leaver.$x1.resolved")"
    # No backend here: the supervisor removes a run's events once the run is
    # concluded, as a sender would take them (4.5).
    Test-Equal "left running: the first run's events are not kept for as long as the program lives" '0' "$(@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\incoming') -Filter "*-leaver-$x1.events" -ErrorAction SilentlyContinue).Count)"
    # The program ends by itself at its next look for this file, and lets go
    # of the token.
    [System.IO.File]::WriteAllText((Join-Path $root 'scripts\stay.stop'), '')
    Invoke-TickUntil { (Get-VLocks "leaver.$x1.*") -eq 0 } 15
    Test-Equal 'left running: once the program has gone, the token and its mark go at a tick after' '0' "$(Get-VLocks "leaver.$x1.*")"
}
finally {
    [System.IO.File]::WriteAllText((Join-Path $root 'scripts\stay.stop'), '')
    Stop-VRoot $null
}

Start-Sleep -Seconds 2
$root = $mainRoot
Get-ChildItem -Path "$mainRoot.v-*" -Directory -ErrorAction SilentlyContinue | ForEach-Object { Remove-Item -Recurse -Force -LiteralPath $_.FullName -ErrorAction SilentlyContinue }

# Workers started by the last ticks may still be finishing.
Start-Sleep -Seconds 6
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
