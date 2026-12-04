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
    Integration test: vigil init (SPECIFICATION.md 19) and vigil uninstall
    (18.8) on Windows.
.DESCRIPTION
    init writes a configuration that passes pre-flight and whose base pack job
    runs, and never overwrites one. uninstall ends only the workers proven
    to be the root's - an unrelated process stays - and removes the root, or
    all but config, scripts and packs. The twin of init-uninstall.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$shell = (Get-Process -Id $PID).Path
$work = Join-Path ([System.IO.Path]::GetTempPath()) "vigil init.$PID"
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

function New-Root {
    param([string]$Root)
    [void](New-Item -ItemType Directory -Force -Path $Root)
    Copy-Item -Recurse -LiteralPath (Join-Path $repo 'app') -Destination $Root
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $Root 'packs\base'))
    Copy-Item -LiteralPath (Join-Path $repo 'packs\base\pack.config') -Destination (Join-Path $Root 'packs\base')
    Get-ChildItem -LiteralPath (Join-Path $repo 'packs\base\windows') -File | Copy-Item -Destination (Join-Path $Root 'packs\base')
}

# Runs vigil with stdin redirected, as deployment tooling would. -Held is a
# file a check holds open while uninstall runs: it is let go when uninstall
# says that the last files go once it has exited, which is when it starts
# the cleanup that removes them, three seconds on. Let go only once vigil
# had exited, the file was still open when that cleanup ran wherever
# PowerShell took longer than those seconds to exit (backlog 85).
function Invoke-Vigil {
    param([string]$Root, [string[]]$Arguments, $Held)
    $out = '' | & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'app\vigil.ps1') -Root $Root @Arguments 2>&1 | ForEach-Object {
        if ($Held -and "$_".Contains('the last files go in a few seconds')) { $Held.Dispose() }
        $_
    }
    $script:lastOut = ($out | ForEach-Object { "$_" }) -join "`n"
    return $LASTEXITCODE
}

function Get-StateValue {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

function Test-Alive { param([string]$Id) return "$([bool](Get-Process -Id ([int]$Id) -ErrorAction SilentlyContinue))" }

Write-Host "PowerShell $($PSVersionTable.PSVersion)"

# --- init -----------------------------------------------------------------

$r = Join-Path $work 'init'
New-Root $r
$cfg = Join-Path $r 'config\vigil.config'
Test-Equal 'init succeeds' '0' "$(Invoke-Vigil $r @('init', '--instance', 'it-host', '--backend', 'file,datadog'))"
Test-Equal 'init writes the configuration' 'True' "$(Test-Path -LiteralPath $cfg)"
Test-Equal 'init turns on the base pack' '1' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -ceq '[job.base_disk]' }).Count)"
Test-Equal 'init names the variables to set' '1' "$(@($script:lastOut -split "`n" | Where-Object { $_ -ceq '  DATADOG_API_KEY' }).Count)"
Test-Equal 'every credential is a reference' '0' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -match '^api_key' -and $_ -notmatch '= *(env|secret|store):' }).Count)"
$env:DATADOG_API_KEY = 'x'
Test-Equal 'the configuration passes pre-flight' '0' "$(Invoke-Vigil $r @('precheck'))"
Remove-Item Env:\DATADOG_API_KEY
Test-Equal 'a base pack job succeeds' '0' "$(Invoke-Vigil $r @('run', 'base_disk'))"
$before = [System.IO.File]::ReadAllText($cfg)
Test-Equal 'init again is refused' '1' "$(Invoke-Vigil $r @('init'))"
Test-Equal 'and leaves the configuration alone' 'True' "$($before -ceq [System.IO.File]::ReadAllText($cfg))"

$r = Join-Path $work 'init2'
New-Root $r
$cfg = Join-Path $r 'config\vigil.config'
Test-Equal 'an unknown backend is refused' '1' "$(Invoke-Vigil $r @('init', '--backend', 'splunk'))"
Test-Equal 'a bad instance name is refused' '1' "$(Invoke-Vigil $r @('init', '--instance', 'a b'))"
Test-Equal 'and nothing is written' 'False' "$(Test-Path -LiteralPath $cfg)"
Test-Equal 'init --no-pack succeeds' '0' "$(Invoke-Vigil $r @('init', '--no-pack'))"
Test-Equal 'with no job' '0' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -match '^\[job\.' }).Count)"
Test-Equal 'defaults to the file backend' '1' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -ceq '[backend.file]' }).Count)"

$r = Join-Path $work 'empty'
New-Root $r
$cfg = Join-Path $r 'config\vigil.config'
Test-Equal 'init empty succeeds' '0' "$(Invoke-Vigil $r @('init', 'empty'))"
Test-Equal 'no job' '0' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -match '^\[job\.' }).Count)"
Test-Equal 'no backend' '0' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -match '^\[backend\.' }).Count)"
Test-Equal 'runners, for your own scripts' '1' "$(@([System.IO.File]::ReadAllLines($cfg) | Where-Object { $_ -ceq '[runner.ps]' }).Count)"
Test-Equal 'scripts\ is ready' 'True' "$(Test-Path -LiteralPath (Join-Path $r 'scripts'))"
Test-Equal 'it passes pre-flight' '0' "$(Invoke-Vigil $r @('precheck'))"
Test-Equal 'which says no backend' 'True' "$($script:lastOut.Contains('no metrics backend'))"
[void](Invoke-Vigil $r @('status'))
Test-Equal 'status says so too' 'True' "$($script:lastOut.Contains('no backend'))"
[System.IO.File]::WriteAllText((Join-Path $r 'scripts\mine.ps1'), "Write-Output 'metric mine 1'`n")
[System.IO.File]::AppendAllText($cfg, "`n[job.mine]`nfile = scripts/mine.ps1`nrun_every = 1h`n")
Test-Equal 'and your own script runs' '0' "$(Invoke-Vigil $r @('run', 'mine'))"

# --- uninstall ----------------------------------------------------------------

# A root whose job holds on, started by a real supervisor that is then
# stopped, as a service stop would: the worker and its job carry on.
$r = Join-Path $work 'un'
New-Root $r
[void](New-Item -ItemType Directory -Force -Path (Join-Path $r 'config'), (Join-Path $r 'scripts'))
[System.IO.File]::WriteAllText((Join-Path $r 'scripts\hold.cmd'), "@echo off`r`nping -n 300 127.0.0.1 > nul`r`n")
[System.IO.File]::WriteAllText((Join-Path $r 'config\vigil.config'), "[vigil]`ninstance = un`n`n[scheduler]`ntick = 1s`n`n[job.hold]`nfile      = scripts\hold.cmd`nrun_every = 2s`n")
$sup = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$(Join-Path $r 'app\vigil.ps1')`"", '-Root', "`"$r`"", 'supervise') -WindowStyle Hidden -PassThru
$st = Join-Path $r 'state\jobs\hold.state'
for ($i = 0; $i -lt 120 -and -not (Get-StateValue $st 'job_pid'); $i++) { Start-Sleep -Milliseconds 500 }
# Test cleanup of the test's own supervisor; its workers carry on.
Stop-Process -Id $sup.Id -Force
$wpid = Get-StateValue $st 'worker_pid'
$jpid = Get-StateValue $st 'job_pid'
Test-Equal 'the job is running' 'True' (Test-Alive $jpid)
# An unrelated process naming the root: never Vigil's to end.
$decoy = Start-Process -FilePath 'cmd.exe' -ArgumentList @('/d', '/c', "ping -n 300 127.0.0.1 > nul & rem `"$r`"") -WindowStyle Hidden -PassThru

Test-Equal 'uninstall without --yes off a console is refused' '1' "$(Invoke-Vigil $r @('uninstall'))"
Test-Equal 'and removes nothing' 'True' "$(Test-Path -LiteralPath (Join-Path $r 'app'))"

Test-Equal 'uninstall --yes succeeds' '0' "$(Invoke-Vigil $r @('uninstall', '--yes'))"
Test-Equal 'it listed the processes it would end' 'True' "$($script:lastOut -match "running Vigil processes:.*\b$jpid\b")"
for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $r); $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'the root is gone' 'False' "$(Test-Path -LiteralPath $r)"
for ($i = 0; $i -lt 20 -and (Test-Alive $jpid) -eq 'True'; $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'the job was ended' 'False' (Test-Alive $jpid)
Test-Equal 'the worker was ended' 'False' (Test-Alive $wpid)
Test-Equal 'the unrelated process was not' 'True' (Test-Alive $decoy.Id)
& taskkill.exe /T /F /PID $decoy.Id 2>&1 | Out-Null

$r = Join-Path $work 'keep'
New-Root $r
[void](New-Item -ItemType Directory -Force -Path (Join-Path $r 'scripts'), (Join-Path $r 'state\jobs'), (Join-Path $r 'logs'))
[System.IO.File]::WriteAllText((Join-Path $r 'scripts\a.ps1'), 'x')
[void](Invoke-Vigil $r @('init', '--no-pack'))
Test-Equal 'uninstall --keep-config succeeds' '0' "$(Invoke-Vigil $r @('uninstall', '--yes', '--keep-config'))"
Test-Equal 'it says it will keep the packs too' 'True' "$($script:lastOut.Split("`n") -ccontains "  $r, except config, scripts and packs (1 script kept)")"
for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath (Join-Path $r 'app')); $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'keeps config, scripts and packs' 'config packs scripts' ((@(Get-ChildItem -LiteralPath $r -Force | ForEach-Object { $_.Name } | Sort-Object)) -join ' ')
Test-Equal 'keeps the configuration itself' 'True' "$(Test-Path -LiteralPath (Join-Path $r 'config\vigil.config'))"

# The scripts uninstall says it will remove, or keep, are counted wherever
# they are (18.8; backlog 85). Windows PowerShell lists a tree by a plain
# path without what is in a folder past 260 characters, and counted one
# script here where there are two. Without --yes and away from a console,
# uninstall lists what it would remove, and removes nothing.
$r = Join-Path $work 'count'
New-Root $r
$far = "$r\scripts\" + ((('d' * 50) + '\') * 5)
[void][System.IO.Directory]::CreateDirectory("\\?\$far")
[System.IO.File]::WriteAllText((Join-Path $r 'scripts\a.ps1'), 'x')
[System.IO.File]::WriteAllText("\\?\${far}far.ps1", 'x')
[void](Invoke-Vigil $r @('uninstall'))
Test-Equal 'uninstall counts a script too far down for a plain path' 'True' "$($script:lastOut.Split("`n") -ccontains "  $r, including config and scripts (2 scripts)")"
[void](Invoke-Vigil $r @('uninstall', '--keep-config'))
Test-Equal 'and with --keep-config, among those it keeps' 'True' "$($script:lastOut.Split("`n") -ccontains "  $r, except config, scripts and packs (2 scripts kept)")"

# One script is "1 script": uninstall said "1 scripts" (backlog 86).
$r = Join-Path $work 'one'
New-Root $r
[void](New-Item -ItemType Directory -Force -Path (Join-Path $r 'scripts'))
[System.IO.File]::WriteAllText((Join-Path $r 'scripts\a.ps1'), 'x')
[void](Invoke-Vigil $r @('uninstall'))
Test-Equal 'uninstall says one script as one' 'True' "$($script:lastOut.Split("`n") -ccontains "  $r, including config and scripts (1 script)")"

# A run whose token is marked concluded (4.3, 11.4; backlog 85): its worker
# and its job have gone, and whatever has their recorded pids by now was
# never the run's. uninstall listed it among what it leaves running "since
# they cannot be proven to be Vigil's". Staged: a token and a state that
# names this test's own process as the run's worker and its job, without
# the mark, and then with it.
$r = Join-Path $work 'marked'
New-Root $r
[void](New-Item -ItemType Directory -Force -Path (Join-Path $r 'state\locks'), (Join-Path $r 'state\jobs'))
$rid = '20260101T000000Z-1-1'
[System.IO.File]::WriteAllText((Join-Path $r "state\locks\j.$rid.token"), '')
[System.IO.File]::WriteAllText((Join-Path $r 'state\jobs\j.state'),
    "[state]`nschema_version = 1`njob = j`nrun_id = $rid`nstatus = succeeded`nworker_pid = $PID`njob_pid = $PID`njob_name = other.exe`njob_start = 1`n")
[void](Invoke-Vigil $r @('uninstall'))
Test-Equal 'uninstall, a token with no mark: what has its run''s pids is listed as not proven' 'True' "$($script:lastOut -match "cannot be proven to be Vigil's: .*\b$PID\b")"
[System.IO.File]::WriteAllText((Join-Path $r "state\locks\j.$rid.resolved"), '')
[void](Invoke-Vigil $r @('uninstall'))
Test-Equal 'uninstall, the token marked concluded: it is not listed' 'False' "$($script:lastOut -match 'cannot be proven')"

# A tree too deep for a plain path, as a fetch that is killed while it copies
# a link that loops leaves one in cache\staging (16.5; backlog 84). Windows
# PowerShell's Remove-Item removes nothing past 260 characters, and cmd's
# rmdir, which finishes the job once this command has exited, gives up on a
# tree this deep whichever PowerShell started it: the root stayed, after
# uninstall had said it was removed. Both go by the \\?\ path, which takes a
# tree of any depth.
$r = Join-Path $work 'deep'
New-Root $r
$deep = "$r\cache\staging\tree\" + ('v1\up\' * 50)
[void][System.IO.Directory]::CreateDirectory("\\?\$deep")
[System.IO.File]::WriteAllText("\\?\${deep}far.txt", 'x')
Test-Equal 'uninstall of a root with a tree too deep for a plain path succeeds' '0' "$(Invoke-Vigil $r @('uninstall', '--yes'))"
for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $r); $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'the root is gone, that tree with it' 'False' "$(Test-Path -LiteralPath $r)"

# The same with a file of that tree open elsewhere while uninstall runs: the
# tree is left to the cleanup that follows, and the file is let go here when
# uninstall says so, which is before that cleanup removes anything
# (Invoke-Vigil). The cleanup is then waited for, two minutes at most.
$r = Join-Path $work 'held'
New-Root $r
$deep = "$r\cache\staging\tree\" + ('v1\up\' * 50)
[void][System.IO.Directory]::CreateDirectory("\\?\$deep")
$held = [System.IO.File]::Open("\\?\${deep}far.txt", 'Create', 'ReadWrite', 'None')
try { $code = Invoke-Vigil $r @('uninstall', '--yes') -Held $held } finally { $held.Dispose() }
Test-Equal 'uninstall with a file of such a tree held open succeeds, and says the rest goes later' '0 True' "$code $($script:lastOut.Contains('the last files go in a few seconds'))"
for ($i = 0; $i -lt 240 -and (Test-Path -LiteralPath $r); $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'the root is gone once the file is let go, that tree with it' 'False' "$(Test-Path -LiteralPath $r)"

# And with --keep-config, where the cleanup is told of each thing left, not
# of the root: the tree goes, and what is kept stays.
$r = Join-Path $work 'heldkeep'
New-Root $r
[void](New-Item -ItemType Directory -Force -Path (Join-Path $r 'scripts'))
[void](Invoke-Vigil $r @('init', '--no-pack'))
$deep = "$r\cache\staging\tree\" + ('v1\up\' * 50)
[void][System.IO.Directory]::CreateDirectory("\\?\$deep")
$held = [System.IO.File]::Open("\\?\${deep}far.txt", 'Create', 'ReadWrite', 'None')
try { $code = Invoke-Vigil $r @('uninstall', '--yes', '--keep-config') -Held $held } finally { $held.Dispose() }
Test-Equal 'uninstall --keep-config with a file of such a tree held open succeeds' '0' "$code"
for ($i = 0; $i -lt 240 -and (Test-Path -LiteralPath (Join-Path $r 'cache')); $i++) { Start-Sleep -Milliseconds 500 }
Test-Equal 'that tree is gone once the file is let go, and config, scripts and packs are kept' 'config packs scripts' ((@(Get-ChildItem -LiteralPath $r -Force | ForEach-Object { $_.Name } | Sort-Object)) -join ' ')

$nr = Join-Path $work 'notroot'
[void](New-Item -ItemType Directory -Force -Path $nr)
$out = '' | & $shell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'app\vigil.ps1') -Root $nr uninstall --yes 2>&1
Test-Equal 'a folder without app\vigil.ps1 is refused' '1' "$LASTEXITCODE"
Test-Equal 'and left alone' 'True' "$(Test-Path -LiteralPath $nr)"

Remove-Item -Recurse -Force -LiteralPath $work -ErrorAction SilentlyContinue
# By a \\?\ path where the plain one did not remove it all: the deep tree of
# a check that failed.
if ([System.IO.Directory]::Exists($work)) { try { [System.IO.Directory]::Delete("\\?\$work", $true) } catch { } }
Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
