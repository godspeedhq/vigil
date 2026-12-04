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
    Integration test: service registration (SPECIFICATION.md 18) on Windows.
.DESCRIPTION
    System mode (needs an elevated prompt, as on CI runners): the NSSM
    service, with Windows PowerShell 5.1 and, when installed, PowerShell 7
    as the host. User mode: the per-user Run entry. Registers for real,
    checks that a running job outlives "vigil stop" and "vigil service
    remove", and that failing pre-flight checks register nothing. The twin
    of service.sh.

    It changes the machine: run it on a CI runner or a throwaway VM.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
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

# Runs vigil, giving up after two minutes with what can explain a hang.
function Invoke-Vigil {
    param([string]$Root, [string[]]$Arguments)
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $Root 'app\vigil.ps1'), '-Root', $Root) + $Arguments
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $shell
    $psi.Arguments = ($argv | ForEach-Object { if ($_ -match '[ "]' -or $_ -eq '') { '"' + $_ + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $o = $p.StandardOutput.ReadToEndAsync()
    $e = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(120000)) {
        Write-Host "  vigil $($Arguments -join ' ') did not finish within 120s"
        Write-Host '  --- services'
        Get-CimInstance Win32_Service -Filter "Name='Vigil'" | Format-List Name, State, ProcessId, StartName | Out-String | Write-Host
        Write-Host '  --- processes'
        Get-CimInstance Win32_Process | Where-Object { $_.Name -match 'nssm|powershell|pwsh|cmd|ping' } |
            Format-Table ProcessId, ParentProcessId, Name, CommandLine -AutoSize -Wrap | Out-String -Width 300 | Write-Host
        Write-Host '  --- logs'
        Get-ChildItem -LiteralPath (Join-Path $Root 'logs\supervisor') -File -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host "  [$($_.Name)]"; Get-Content -LiteralPath $_.FullName -Tail 30 | Write-Host }
        Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'nssm' } -MaxEvents 15 -ErrorAction SilentlyContinue |
            Format-List TimeCreated, Message | Out-String | Write-Host
        $p.Kill()
        $script:lastOut = 'timed out'
        return 124
    }
    $script:lastOut = ($o.Result + $e.Result).TrimEnd()
    return $p.ExitCode
}

# active, inactive or not registered, from the first line of vigil status.
function Get-SvcState {
    param([string]$Root)
    [void](Invoke-Vigil $Root @('status'))
    $first = ($script:lastOut -split "`n")[0]
    if ($first -cmatch '^service: ([a-z ]*)') { return $Matches[1].TrimEnd() }
    return $first
}

# The supervisor's pid, from the first line of vigil status, or ''.
function Get-SupervisorPid {
    param([string]$Root)
    [void](Invoke-Vigil $Root @('status'))
    $first = ($script:lastOut -split "`n")[0]
    if ($first -cmatch ', pid (\d+)') { return $Matches[1] }
    return ''
}

function Get-StateValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

function Test-Alive {
    param([string]$ProcessId)
    if (-not $ProcessId) { return 'no pid' }
    return "$([bool](Get-Process -Id ([int]$ProcessId) -ErrorAction SilentlyContinue))"
}

# An install root: the app, NSSM, a job that holds on for fifteen minutes and
# a configuration.
function New-Root {
    param([string]$Root)
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $Root 'config'), (Join-Path $Root 'scripts'))
    Copy-Item -Recurse -LiteralPath (Join-Path $repo 'app') -Destination $Root
    Copy-Item -Recurse -LiteralPath (Join-Path $repo 'vendor') -Destination $Root
    [System.IO.File]::WriteAllText((Join-Path $Root 'scripts\hold.cmd'), "@echo off`r`nping -n 900 127.0.0.1 > nul`r`n")
    [System.IO.File]::WriteAllText((Join-Path $Root 'config\vigil.config'), @"
[vigil]
instance = service-it

[scheduler]
tick = 1s

[job.hold]
file      = scripts\hold.cmd
run_every = 2s
"@)
}

# The lifecycle in one mode and host.
function Test-Lifecycle {
    param([string]$Mode, [string]$Root, [string]$HostName, [string]$HostExe)
    $tag = "$Mode/$HostName"
    Write-Host "$tag, root $Root"
    # Two lifecycles share a root: the state may still describe the last
    # one's run, whose processes are gone and whose pids Windows may have
    # given to something else (backlog 19). Only a run of this service counts.
    $st = Join-Path $Root 'state\jobs\hold.state'
    $before = Get-StateValue $st 'run_id'
    $rc = Invoke-Vigil $Root @('service', 'install', "--$Mode", '--host', $HostName)
    Test-Equal "${tag}: service install succeeds" '0' "$rc"
    if ($rc -ne 0) { $script:lastOut.Split("`n") | ForEach-Object { Write-Host "        $_" } }
    Test-Equal "${tag}: the service is active" 'active' (Get-SvcState $Root)

    for ($i = 0; $i -lt 120 -and -not ((Get-StateValue $st 'job_pid') -and (Get-StateValue $st 'run_id') -cne $before); $i++) { Start-Sleep -Milliseconds 500 }
    $worker = Get-StateValue $st 'worker_pid'
    $job = Get-StateValue $st 'job_pid'
    if ((Get-StateValue $st 'run_id') -ceq $before) { $worker = ''; $job = '' }
    Test-Equal "${tag}: the supervisor started the job" 'True' "$([bool]$job)"
    if (-not $job) {
        [void](Invoke-Vigil $Root @('status')); Write-Host $script:lastOut
        Get-Content -LiteralPath (Join-Path $Root 'logs\supervisor\service.log') -ErrorAction SilentlyContinue
        [void](Invoke-Vigil $Root @('service', 'remove'))
        return
    }
    $wp = Get-Process -Id ([int]$worker) -ErrorAction SilentlyContinue
    Test-Equal "${tag}: the worker runs on the chosen host" $HostExe "$(if ($wp) { $wp.Path })"
    # Backlog 19: once in a while the worker is already gone here. All that
    # is known about it, to find out why.
    if (-not $wp) {
        Write-Host "        worker $worker gone; job $job alive: $(Test-Alive $job)"
        Get-Content -LiteralPath $st -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "        state: $_" }
        foreach ($d in 'logs\jobs\hold', 'logs\supervisor') {
            Get-ChildItem -LiteralPath (Join-Path $Root $d) -File -ErrorAction SilentlyContinue | ForEach-Object {
                Write-Host "        [$d\$($_.Name)]"
                Get-Content -LiteralPath $_.FullName -Tail 25 | ForEach-Object { Write-Host "        $_" }
            }
        }
        Get-Process -Name powershell, pwsh, cmd, PING -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Host "        process $($_.Id) $($_.ProcessName) started $($_.StartTime.ToString('HH:mm:ss.fff'))" }
    }

    Test-Equal "${tag}: stop succeeds" '0' "$(Invoke-Vigil $Root @('stop'))"
    Test-Equal "${tag}: the service is inactive after stop" 'inactive' (Get-SvcState $Root)
    Test-Equal "${tag}: the worker outlives stop" 'True' (Test-Alive $worker)
    Test-Equal "${tag}: the job outlives stop" 'True' (Test-Alive $job)
    $log = Join-Path $Root 'logs\supervisor'
    $stopped = @(Get-ChildItem -LiteralPath $log -Filter '*.log' | Where-Object { $_.Name -match '^\d{4}-' } |
            Select-String -SimpleMatch 'supervisor stopped; running workers continue').Count
    if ($Mode -ceq 'system') { Test-Equal "${tag}: the supervisor stopped gracefully" 'True' "$($stopped -gt 0)" }

    Test-Equal "${tag}: start succeeds" '0' "$(Invoke-Vigil $Root @('start'))"
    if ($script:lastOut -cnotmatch 'started vigil') {
        Write-Host "        start said: $script:lastOut"
        Get-ChildItem -LiteralPath $log -File | ForEach-Object { Write-Host "        [$($_.Name)]"; Get-Content -LiteralPath $_.FullName -Tail 12 | ForEach-Object { Write-Host "        $_" } }
    }
    Test-Equal "${tag}: the service is active after start" 'active' (Get-SvcState $Root)
    # Backlog 59: a restart that saw the supervisor it had just killed as
    # still running started none. Each restart must leave a new one.
    $restarts = if ($Mode -ceq 'user') { 3 } else { 1 }
    $newPid = 'True'
    for ($r = 1; $r -le $restarts; $r++) {
        $old = Get-SupervisorPid $Root
        $rc = Invoke-Vigil $Root @('restart')
        $restartSaid = $script:lastOut
        $afterRestart = Get-SvcState $Root
        $new = Get-SupervisorPid $Root
        if ($rc -ne 0 -or $afterRestart -cne 'active') { break }
        if (-not $new -or $new -eq $old) { $newPid = "restart $r left pid [$new], before [$old]"; break }
    }
    Test-Equal "${tag}: restart succeeds" '0' "$rc"
    Test-Equal "${tag}: the service is active after restart" 'active' $afterRestart
    Test-Equal "${tag}: each restart leaves a new supervisor" 'True' $newPid
    # Seen once in CI (user mode, PowerShell 7, run 44361165213): restart
    # succeeded and status then said inactive. All that is known, to find out
    # why if it comes back.
    if ($afterRestart -cne 'active') {
        Write-Host "        restart said: $restartSaid"
        Write-Host "        status said: $script:lastOut"
        $lockFile = Join-Path $Root 'state\supervisor.lock'
        try {
            $fs = [System.IO.File]::Open($lockFile, 'Open', 'Read', 'ReadWrite')
            try { Write-Host "        lock: $((New-Object System.IO.StreamReader($fs)).ReadToEnd().Trim())" } finally { $fs.Dispose() }
        }
        catch { Write-Host "        lock: $($_.Exception.Message)" }
        Get-ChildItem -LiteralPath $log -File -ErrorAction SilentlyContinue | ForEach-Object {
            Write-Host "        [$($_.Name)]"
            Get-Content -LiteralPath $_.FullName -Tail 12 | ForEach-Object { Write-Host "        $_" }
        }
        Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe' OR Name = 'pwsh.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -match 'supervise' } |
            ForEach-Object { Write-Host "        process $($_.ProcessId) $($_.CreationDate): $($_.CommandLine)" }
    }

    Test-Equal "${tag}: service remove succeeds" '0' "$(Invoke-Vigil $Root @('service', 'remove'))"
    Test-Equal "${tag}: the service is gone" 'not registered' (Get-SvcState $Root)
    Test-Equal "${tag}: the job outlives remove" 'True' (Test-Alive $job)
    Test-Equal "${tag}: removing again changes nothing" '0' "$(Invoke-Vigil $Root @('service', 'remove'))"

    # Test cleanup: these are the test's own processes. The job's whole tree:
    # its ping holds the run token too (backlog 43), and would keep the run
    # alive, and the next lifecycle waiting, for its fifteen minutes.
    [void](& taskkill.exe /T /F /PID $job 2>&1)
    foreach ($p in @($job, $worker)) { Stop-Process -Id ([int]$p) -Force -ErrorAction SilentlyContinue }
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$admin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
$tmp = [System.IO.Path]::GetTempPath()
$ps51 = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

if (-not $admin) {
    Write-Host 'SKIP system mode: needs an elevated prompt'
}
else {
    # Failing pre-flight checks register nothing.
    $bad = Join-Path $tmp "vigil-svc-bad.$PID"
    New-Root $bad
    [System.IO.File]::AppendAllText((Join-Path $bad 'config\vigil.config'), "`n[job.broken]`nrun_every = 1h`n")
    Test-Equal 'system: install with failing pre-flight checks is refused' '1' "$(Invoke-Vigil $bad @('service', 'install', '--system'))"
    Test-Equal 'system: and registers nothing' 'not registered' (Get-SvcState $bad)
    Remove-Item -Recurse -Force -LiteralPath $bad

    $root = Join-Path $tmp "vigil-svc.$PID"
    New-Root $root
    Test-Lifecycle 'system' $root 'powershell' $ps51
    $acl = Get-Acl -LiteralPath $root
    Test-Equal 'system: the root does not inherit access' 'True' "$($acl.AreAccessRulesProtected)"
    $who = @($acl.Access | ForEach-Object { $_.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } | Sort-Object -Unique) -join ','
    Test-Equal 'system: only SYSTEM and Administrators have access' 'S-1-5-18,S-1-5-32-544' $who

    $pwsh = @(Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)
    if ($pwsh.Count -gt 0) { Test-Lifecycle 'system' $root 'pwsh' $pwsh[0].Source }
    else { Write-Host 'SKIP system/pwsh: PowerShell 7 is not installed' }
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
}

Test-Equal 'an unknown host is refused' '1' "$(Invoke-Vigil $repo @('service', 'install', '--user', '--host', 'cmd'))"

# A new profile may have no Run key. Only on CI: it holds other programs' entries.
if ($env:CI) { Remove-Item -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Recurse -ErrorAction SilentlyContinue }

$root = Join-Path $tmp "vigil svc user.$PID"
New-Root $root
Test-Lifecycle 'user' $root 'powershell' $ps51
$pwsh = @(Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)
if ($pwsh.Count -gt 0) { Test-Lifecycle 'user' $root 'pwsh' $pwsh[0].Source }
Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue

Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
