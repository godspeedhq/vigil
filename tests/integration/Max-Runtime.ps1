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
    Integration test: max_runtime (SPECIFICATION.md 10.3, 11.5, 11.6) on
    Windows.
.DESCRIPTION
    A real supervisor stops an overrunning job once its process is proven to
    be the run's, ending its process tree. The run is recorded as timed_out,
    counted as a timeout, and nothing of it lives on. Then the ending of a
    tree on its own: a pid that has changed hands is left alone (R-1), and a
    tree that is still growing while it is read is ended whole (backlog 84).
    The twin of max-runtime.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-mrt.$PID"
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
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

function Invoke-Tick {
    & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root supervise --once *> $null
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}

function Get-Prom {
    param([string]$Name)
    $f = Join-Path $root 'metrics\vigil.prom'
    if (-not (Test-Path -LiteralPath $f)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($f)) {
        if ($l.StartsWith("$Name{") -or $l.StartsWith("$Name ")) { return $l.Substring($l.LastIndexOf(' ') + 1) }
    }
    return ''
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'))

# The job would finish after about 30 seconds and leave a marker; it may not.
# The marker names the run and the time, so a failure shows which run lived on.
# It also starts a child that would leave its own: the whole tree is ended,
# not only the job's cmd.exe.
Set-Content -LiteralPath (Join-Path $root 'scripts\long.cmd') -Value @(
    '@echo off',
    'start "" /b cmd /c "ping -n 31 127.0.0.1 >nul & echo %VIGIL_RUN_ID% at %TIME%>>"%IT_ROOT%\long.child""',
    'ping -n 31 127.0.0.1 >nul',
    'echo %VIGIL_RUN_ID% at %TIME%>>"%IT_ROOT%\long.finished"')

Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[vigil]
instance = mrt

[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

[job.long]
file        = scripts\long.cmd
env         = IT_ROOT=$root
run_every   = 2s
max_runtime = 3s
"@

$sup = Start-Process -FilePath $shell -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $root 'supervise.out') `
    -RedirectStandardError (Join-Path $root 'supervise.err') -ArgumentList @(
    '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
Start-Sleep -Seconds 20
if (-not $sup.HasExited) { Stop-Process -Id $sup.Id -Force }
$sup.WaitForExit()

# No new runs from here on; let everything settle.
$cfg = Join-Path $root 'config\vigil.config'
[System.IO.File]::WriteAllText($cfg, ([System.IO.File]::ReadAllText($cfg) -replace 'run_every   = 2s', 'run_every   = 3650d'))
# Tick until no run is active: a run launched just before the stop may not
# have reached its deadline after a fixed number of ticks, on a slow start,
# and would then finish its wait (backlog 19). Each tick ends overdue trees.
$locks = Join-Path $root 'state\locks'
$deadline = [DateTime]::UtcNow.AddSeconds(120)
do {
    Invoke-Tick
    $active = @(Get-ChildItem -LiteralPath $locks -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'long.*' })
    if ($active.Count -eq 0) { break }
    Start-Sleep -Seconds 1
} while ([DateTime]::UtcNow -lt $deadline)
Test-Equal 'every run concluded' '' (($active | ForEach-Object Name) -join ' ')
Invoke-Tick

$st = Join-Path $root 'state\jobs\long.state'
Test-Equal 'long recorded as timed_out' 'timed_out' (Get-StateValue $st 'status')
Test-Equal 'long reason' 'stopped after max_runtime 3s' (Get-StateValue $st 'reason')
Test-Equal 'deadline recorded' 'True' "$((Get-StateValue $st 'deadline_epoch') -ne '')"
Test-Equal 'job name is the real process' 'cmd.exe' (Get-StateValue $st 'job_name')
Test-Equal 'timeouts counted' 'True' "$((Get-Prom 'long_timeouts_total') -ne '')"
Test-Equal 'timeouts are not failures' '' (Get-Prom 'long_failures_total')
$supLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
Test-Equal 'tree ended and logged' 'True' "$($supLog -match 'job long: run .* passed max_runtime; ending its process tree')"
Test-Equal 'no tick failed' 'False' "$($supLog -match 'tick failed')"
# A kill that needed taskkill after the first way passes, but says why
# (backlog 19): shown whether or not the test passes.
foreach ($l in ($supLog -split "`n" | Where-Object { $_ -match 'the first kill did not end it' })) { Write-Host "  note  $($l.Trim())" }
Test-Equal 'no locks or markers left' '0' "$(@(Get-ChildItem -LiteralPath (Join-Path $root 'state\locks') -File).Count)"

# The job's process tree is gone: nothing lives on to finish its wait. Every
# run started before the ticks above, so one that lived on would have written
# its marker 31 seconds after it started: 35 from now is past that for all.
Start-Sleep -Seconds 35
Test-Equal "long's process did not survive" 'False' "$(Test-Path -LiteralPath (Join-Path $root 'long.finished'))"
Test-Equal "long's child did not survive" 'False' "$(Test-Path -LiteralPath (Join-Path $root 'long.child'))"

if ($script:fail -gt 0) {
    $marker = Join-Path $root 'long.finished'
    if (Test-Path -LiteralPath $marker) {
        Write-Host "`nlong.finished (local time), now $(Get-Date -Format 'HH:mm:ss') local, $([DateTime]::UtcNow.ToString('HH:mm:ss')) UTC:"
        Write-Host ([System.IO.File]::ReadAllText($marker))
    }
    foreach ($f in Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\long') -Filter '*.log' -ErrorAction SilentlyContinue) {
        Write-Host "`njob log $($f.Name):"
        Write-Host ([System.IO.File]::ReadAllText($f.FullName))
    }
    Write-Host "`nsupervisor log:"
    Write-Host ($supLog.Split("`n") | Select-Object -Last 30 | Out-String)
}

# A pid proven a moment ago may be another process's by the time it is
# ended (R-1). The start time that was proven goes with the pid, and is
# checked again on the process itself, once it is held open: one that is
# not the same is left alone, and that is said.
. (Join-Path $repo 'app\lib\windows\Worker.ps1')
$victim = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'ping -n 120 127.0.0.1 >nul' -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 2
$vstart = ConvertTo-VigilEpoch $victim.StartTime
# What it started: its ping, held open here so that the pid stays its own.
# (Its console host is its child too, and goes in its own time.)
$vping = @()
try {
    Initialize-VigilNative
    $vping = @([VigilNative]::Processes() | Where-Object { $_[1] -eq $victim.Id } | ForEach-Object { Get-Process -Id $_[0] -ErrorAction SilentlyContinue } | Where-Object { $_.ProcessName -ieq 'PING' })
}
catch { }
Stop-VigilProcessTree $victim.Id -Started ($vstart + 60)
$victim.Refresh()
Test-Equal 'a pid that is no longer the process proven is not ended, and that is said' 'False|True|1' "$($victim.HasExited)|$($Script:VigilKillReport -like '*no longer the process that was proven*')|$($vping.Count)"
Stop-VigilProcessTree $victim.Id -Started $vstart
$vreport = $Script:VigilKillReport
Test-Equal 'the process proven is ended, and what it started' 'True|True|' "$($victim.WaitForExit(5000))|$(-not @($vping | Where-Object { -not $_.WaitForExit(10000) }).Count)|$vreport"
Stop-VigilProcessTree $victim.Id -Started $vstart
Test-Equal 'a process already gone: nothing is ended, nothing is said' '' "$Script:VigilKillReport"

# A program started while the tree is being read is in no list made before
# (backlog 84). Its parent ended, it lived on, holding the run's token and
# its output, and nothing was left that could be proven the run's: the run
# stayed "running", its worker waiting for its output to end. A script that
# starts one program after another does that within milliseconds. This one
# starts them as fast as it can, 400 at most, each for five minutes, and is
# ended while it is at it.
Set-Content -LiteralPath (Join-Path $root 'scripts\spawn.cmd') -Value @(
    '@echo off',
    'set n=0',
    ':w',
    'set /a n+=1',
    'if %n% gtr 400 goto idle',
    'start "" /b ping -n 300 127.0.0.1 >nul',
    'goto w',
    ':idle',
    'ping -n 300 127.0.0.1 >nul')
$spawner = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$(Join-Path $root 'scripts\spawn.cmd')`"" -PassThru -WindowStyle Hidden
$sstart = ConvertTo-VigilEpoch $spawner.StartTime
# What it started, by its pid, which stays its own while it is held open here.
$started = { @([VigilNative]::Processes() | Where-Object { $_[1] -eq $spawner.Id } | ForEach-Object { Get-Process -Id $_[0] -ErrorAction SilentlyContinue } | Where-Object { $_.ProcessName -ieq 'PING' }) }
$sgone = $false
$left = @()
try {
    for ($i = 0; $i -lt 600 -and @([VigilNative]::Processes() | Where-Object { $_[1] -eq $spawner.Id }).Count -lt 60; $i++) { Start-Sleep -Milliseconds 50 }
    # Ended while it is at it, or the check shows nothing: not yet all 400.
    $sbefore = @([VigilNative]::Processes() | Where-Object { $_[1] -eq $spawner.Id }).Count
    Stop-VigilProcessTree $spawner.Id -Started $sstart
    $sreport = $Script:VigilKillReport
    $sgone = $spawner.WaitForExit(5000)
    Start-Sleep -Seconds 2
    $left = & $started
    Test-Equal 'a tree still growing while it is read is ended whole: its root, and all it started' 'True|True|0|' "$($sbefore -ge 60 -and $sbefore -lt 400)|$sgone|$($left.Count)|$sreport"
}
catch { Test-Equal 'a tree still growing while it is read is ended whole: its root, and all it started' 'ended' "it threw: $($_.Exception.Message)" }
finally {
    # Whatever is left is this test's own: started by the process it started.
    foreach ($l in @(& $started)) { try { $l.Kill() } catch { } }
    if (-not $sgone) { try { $spawner.Kill() } catch { } }
}

Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
