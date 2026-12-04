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
    Integration test: uncertain runs (SPECIFICATION.md 11.4, 11.5; fault
    injection 22.4 cases 10, 11, 12, 18, 19, and 35 to 38) on Windows.
.DESCRIPTION
    Each of three jobs gets a run that is alive (a process holds its run
    token) and past its deadline, but whose recorded job process is an
    unrelated one: ownership cannot be proven, so nothing may be killed.
    The jobs differ only in on_uncertain:
      w  wait     held while uncertain; released when the evidence clears
      r  replace  scheduling goes on, posting possible_duplicates
      m  manual   still held after the evidence clears, until vigil resolve
    v is resolved by hand while its worker still holds its token, and is
    concluded once. p, e and q each record a job process with the right
    name that is not the run's: a start time that differs (p), none (e),
    or the right one but another parent than its live worker (q).
    Five more, all replace and in a root of their own, show what follows
    the first run started beside an uncertain one (backlog 83):
      k  the job goes on, each run a possible duplicate, until the
         uncertain run's process has gone
      o  the operator resolves a run that was replaced
      d  a second run becomes uncertain while the first still is: held
      l  the run started beside it has not written its state yet
      g  a real run, its worker alive, is replaced, and ends by itself
    Every tick is a fresh supervisor process, so holds must survive
    restarts. The twin of uncertain.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-unc.$PID"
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
    & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root supervise --once *>> (Join-Path $root 'once.out')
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

function Get-Section {
    param([string]$Name)
    $text = [System.IO.File]::ReadAllText((Join-Path $root 'logs\supervisor\jobs.log'))
    return [regex]::Match($text, "(?ms)^$Name\r?\n(.*?)(\r?\n\r?\n|\z)").Groups[1].Value
}

function Get-SupervisorLog {
    return (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join ''
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$locks = Join-Path $root 'state\locks'
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'), (Join-Path $root 'state\jobs'), $locks)
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'ping -n 2 127.0.0.1 >nul')
Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

[job.w]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = wait

[job.r]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = replace

[job.m]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = manual

[job.v]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = wait

[job.p]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = wait

[job.e]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = wait

[job.q]
file         = scripts\quick.cmd
run_every    = 2s
on_uncertain = wait
"@

. (Join-Path $repo 'app\lib\windows\Worker.ps1')
$boot = Get-VigilBootId

# An unrelated process: the recorded "job process" of every fake run. It
# must never be killed.
$unrelated = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '3600', '127.0.0.1' -PassThru -WindowStyle Hidden
$now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
$holders = @{}
# A run of a job that is alive and past its deadline, with a job process
# that is not provably its own: a token, held exclusively by a stand-in
# worker, which is returned, and a state file with -State.
function New-FakeRun {
    param([string]$Job, [string]$RunId, [switch]$State)
    $token = Join-Path $locks "$Job.$RunId.token"
    [System.IO.File]::WriteAllText($token, '')
    # It tries until it has the token: something else may have the new file
    # open for a moment.
    $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "while (`$true) { try { `$f = [System.IO.File]::Open('$token', 'Open', 'Read', 'None'); break } catch { Start-Sleep -Milliseconds 100 } }; Start-Sleep -Seconds 3600")
    if ($State) {
        [System.IO.File]::WriteAllText((Join-Path $root "state\jobs\$Job.state"),
            "[state]`nschema_version = 1`njob = $Job`nrun_id = $RunId`nstatus = running`nboot_id = $boot`nstarted_epoch = $now`n" +
            "deadline_epoch = 1`njob_pid = $($unrelated.Id)`njob_name = cmd.exe`n")
    }
    return $p
}
# The recovery record of a run that is uncertain under replace.
function Set-ReplacedRecord {
    param([string]$Job, [string]$RunId)
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'state\recovery'))
    [System.IO.File]::WriteAllText((Join-Path $root "state\recovery\$Job.recovery"),
        "[recovery]`njob          = $Job`nrun_id       = $RunId`nconclusion   = uncertain`n" +
        "reason       = past max_runtime, but its job process cannot be proven to be the run's`nfirst_seen   = $now`nlast_checked = $now`n" +
        "policy       = replace`nresolved_by  =`nresolved_at  =`n")
}
foreach ($j in @('w', 'r', 'm', 'v')) { $holders[$j] = New-FakeRun $j "20260101T000000Z-9-$j" -State }
# A process with the recorded name that is not the run's: Windows reuses pids
# quickly, so a name proves nothing alone (11.5, backlog 58). p's recorded
# start time is another process's; e has none recorded at all. Its worker
# gone, so its parent cannot be checked either: the start time is all that
# is left, and a missing one proves nothing.
$samename = @{}
# The worker's pid: a process that has ended.
$gone = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit' -PassThru -WindowStyle Hidden
$gone.WaitForExit()
foreach ($j in @('p', 'e')) {
    $samename[$j] = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '3600', '127.0.0.1' -PassThru -WindowStyle Hidden
    $start = if ($j -ceq 'p') { [string]([DateTimeOffset]::new($samename[$j].StartTime).ToUnixTimeSeconds() - 100) } else { '' }
    $rid = "20260101T000000Z-9-$j"
    $token = Join-Path $locks "$j.$rid.token"
    [System.IO.File]::WriteAllText($token, '')
    $holders[$j] = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
        "`$f = [System.IO.File]::Open('$token', 'Open', 'Read', 'None'); Start-Sleep -Seconds 300")
    [System.IO.File]::WriteAllText((Join-Path $root "state\jobs\$j.state"),
        "[state]`nschema_version = 1`njob = $j`nrun_id = $rid`nstatus = running`nboot_id = $boot`nstarted_epoch = $now`n" +
        "deadline_epoch = 1`nworker_pid = $($gone.Id)`njob_pid = $($samename[$j].Id)`njob_name = PING.EXE`njob_start = $start`n")
}
# q's recorded job process has the name and the start time recorded, and its
# worker is alive and this run's (its command line carries the run id), but
# it is not that worker's child: only the parent check tells them apart
# (11.5, backlog 58).
$rid = '20260101T000000Z-9-q'
$token = Join-Path $locks "q.$rid.token"
[System.IO.File]::WriteAllText($token, '')
$holders['q'] = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
    "`$f = [System.IO.File]::Open('$token', 'Open', 'Read', 'None'); Start-Sleep -Seconds 300 # --run-id $rid")
$samename['q'] = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '3600', '127.0.0.1' -PassThru -WindowStyle Hidden
$qStart = [DateTimeOffset]::new($samename['q'].StartTime).ToUnixTimeSeconds()
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\q.state'),
    "[state]`nschema_version = 1`njob = q`nrun_id = $rid`nstatus = running`nboot_id = $boot`nstarted_epoch = $now`n" +
    "deadline_epoch = 1`nworker_pid = $($holders['q'].Id)`njob_pid = $($samename['q'].Id)`njob_name = PING.EXE`njob_start = $qStart`n")
Start-Sleep -Seconds 3

Invoke-Tick
Start-Sleep -Seconds 3
Invoke-Tick

foreach ($j in @('w', 'r', 'm')) {
    Test-Equal "${j}: recovery record written" 'uncertain' (Get-StateValue (Join-Path $root "state\recovery\$j.recovery") 'conclusion')
    Test-Equal "${j}: listed as uncertain" 'True' "$((Get-Section 'UNCERTAIN') -match "  ${j}: past max_runtime, but its job process cannot be proven")"
}
Test-Equal 'w: policy recorded' 'wait' (Get-StateValue (Join-Path $root 'state\recovery\w.recovery') 'policy')
Test-Equal 'unrelated process never killed' 'False' "$($unrelated.HasExited)"
Test-Equal 'p: same name, started at another time: uncertain' 'uncertain' (Get-StateValue (Join-Path $root 'state\recovery\p.recovery') 'conclusion')
Test-Equal 'p: and never killed' 'False' "$($samename['p'].HasExited)"
Test-Equal 'e: same name, no start time recorded: uncertain' 'uncertain' (Get-StateValue (Join-Path $root 'state\recovery\e.recovery') 'conclusion')
Test-Equal 'e: and never killed' 'False' "$($samename['e'].HasExited)"
Test-Equal 'q: same name and start time, not its live worker''s child: uncertain' 'uncertain' (Get-StateValue (Join-Path $root 'state\recovery\q.recovery') 'conclusion')
Test-Equal 'q: and never killed' 'False' "$($samename['q'].HasExited)"
Test-Equal 'w: held, no new run' '0' "$(@(Get-ChildItem -LiteralPath $locks -Filter 'w.*' | Where-Object { $_.Name -notlike '*-9-w*' }).Count)"
Test-Equal 'm: held, no new run' '0' "$(@(Get-ChildItem -LiteralPath $locks -Filter 'm.*' | Where-Object { $_.Name -notlike '*-9-m*' }).Count)"
Test-Equal 'r: replaced, a new run started' 'True' "$((Get-SupervisorLog) -match 'job r: run .* started beside an uncertain run')"
Invoke-Tick
Test-Equal 'uncertain gauge delivered' '1' (Get-Prom 'w_uncertain')
Test-Equal 'possible duplicates counted' 'True' "$((Get-Prom 'r_possible_duplicates_total') -ne '')"
& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root resolve nosuch *> $null
Test-Equal 'resolve refuses a job that is not held' '1' "$LASTEXITCODE"

# Reported every tick (11.4), not once: jobs.log lists it and the gauge is
# posted at each, while the log says so only when it first became uncertain.
$listed = 0
foreach ($n in 1, 2, 3) {
    Invoke-Tick
    if ((Get-Section 'UNCERTAIN') -match '  v: past max_runtime') { $listed++ }
}
Test-Equal 'v: listed as uncertain at every tick' '3' "$listed"
Test-Equal 'v: still posted as uncertain' '1' (Get-Prom 'v_uncertain')
Test-Equal 'v: logged once, when it became uncertain' '1' "$(([regex]::Matches((Get-SupervisorLog), 'job v: run 20260101T000000Z-9-v is uncertain')).Count)"

# vigil resolve on a run still uncertain: the operator's word concludes it.
# Its stand-in worker still holds the token, and nothing is killed.
& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root resolve v *> $null
Test-Equal 'v: resolve while still uncertain' '0' "$LASTEXITCODE"
Invoke-Tick
# Released at once, v may already have run again: its conclusion is in the log.
Test-Equal 'v: concluded, resolved by the operator' 'True' "$((Get-SupervisorLog) -match 'job v: uncertain run 20260101T000000Z-9-v concluded, resolved by \S+')"
Test-Equal 'v: as crashed' 'True' "$((Get-SupervisorLog) -match 'job v: run 20260101T000000Z-9-v crashed')"
Test-Equal 'v: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $root 'state\recovery\v.recovery'))"
Test-Equal 'v: its worker never killed' 'False' "$($holders['v'].HasExited)"
Test-Equal 'v: nor the unrelated process' 'False' "$($unrelated.HasExited)"
Test-Equal 'v: its token, still held, marked concluded' 'True' "$(Test-Path -LiteralPath (Join-Path $locks 'v.20260101T000000Z-9-v.resolved'))"
Stop-Process -Id $holders['v'].Id -Force
# Its worker lets go at last: the run was concluded already, so it is not
# concluded again, and the job's state stays its later runs'.
Start-Sleep -Seconds 1
Invoke-Tick
Invoke-Tick
# Two ticks can both come before v's next slot (2s apart) on a fast
# machine: ticked until a later run has written its state, 10 at most.
for ($i = 0; $i -lt 10 -and (Get-StateValue (Join-Path $root 'state\jobs\v.state') 'run_id') -like '*9-v'; $i++) { Start-Sleep -Seconds 1; Invoke-Tick }
Test-Equal 'v: concluded once, not again when its worker lets go' '1' "$(([regex]::Matches((Get-SupervisorLog), 'job v: run 20260101T000000Z-9-v crashed')).Count)"
Test-Equal 'v: its state is a later run''s' 'False' "$((Get-StateValue (Join-Path $root 'state\jobs\v.state') 'run_id') -like '*9-v')"
Test-Equal 'v: the token and its mark gone once let go' '' ((@(Get-ChildItem -LiteralPath $locks -Filter 'v.20260101T000000Z-9-v.*' | ForEach-Object Name)) -join ' ')

# The evidence clears: the stand-in workers exit, releasing their tokens.
Stop-Process -Id $holders['w'].Id, $holders['m'].Id -Force
Start-Sleep -Seconds 1
Invoke-Tick
# Released at once, w may already have run again: its conclusion is in the log.
Test-Equal 'w: concluded crashed' 'True' "$((Get-SupervisorLog) -match 'job w: run 20260101T000000Z-9-w crashed')"
Test-Equal 'w: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $root 'state\recovery\w.recovery'))"
Test-Equal 'm: concluded crashed' 'crashed' (Get-StateValue (Join-Path $root 'state\jobs\m.state') 'status')
Test-Equal 'm: still held after the evidence cleared' 'crashed' (Get-StateValue (Join-Path $root 'state\recovery\m.recovery') 'conclusion')
Test-Equal 'm: listed as held until resolved' 'True' "$((Get-Section 'UNCERTAIN') -match '  m: run .* crashed; held until vigil resolve')"
Invoke-Tick
Test-Equal 'm: held across another restart' 'True' "$(Test-Path -LiteralPath (Join-Path $root 'state\recovery\m.recovery'))"

& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root resolve m *> $null
Test-Equal 'resolve succeeds for a held job' '0' "$LASTEXITCODE"
Invoke-Tick
Test-Equal 'm: released after resolve' 'False' "$(Test-Path -LiteralPath (Join-Path $root 'state\recovery\m.recovery'))"
Test-Equal 'release logged with who resolved it' 'True' "$((Get-SupervisorLog) -match 'job m: hold on run 20260101T000000Z-9-m released, resolved by')"
Test-Equal 'unrelated process still never killed' 'False' "$($unrelated.HasExited)"
Test-Equal 'no tick failed' 'False' "$((Get-SupervisorLog) -match 'tick failed')"

# --- What follows the first run started beside an uncertain one (backlog 83)
# on_uncertain = replace goes on replacing (11.4). The run started beside an
# uncertain one takes the job's state file, and the uncertain run is
# accounted for apart from then on, by its token and its record: listed and
# posted at every tick, each later run a possible duplicate, until its
# process has gone or vigil resolve says it is over. Five jobs, all replace,
# in a root of their own.
# A tick that does not wait for the workers it starts. Invoke-Tick's call
# returns only once they have ended, since they hold its output: here a
# run must be able to outlast the tick that started it, as g's does.
function Invoke-TickAlone {
    $p = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise', '--once')
    $p.WaitForExit()
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}
$root1 = $root
$root = "$root1.2"
# A sender at every tick with anything in the spool (22.4.8), so that what a
# check reads in the file backend is what the last tick left.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$locks = Join-Path $root 'state\locks'
$recovery = Join-Path $root 'state\recovery'
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), (Join-Path $root 'scripts'), (Join-Path $root 'state\jobs'), $locks)
Set-Content -LiteralPath (Join-Path $root 'scripts\quick.cmd') -Value @('@echo off', 'ping -n 2 127.0.0.1 >nul')
# g's script: its first run takes three quarters of a minute, and the ones
# after it a second. Long enough for a slow machine to tick while it runs.
Set-Content -LiteralPath (Join-Path $root 'scripts\first.cmd') -Value @('@echo off', "if exist `"$root\g.first`" (", '  ping -n 2 127.0.0.1 >nul', '  exit /b 0', ')',
    "echo x>`"$root\g.first`"", 'ping -n 46 127.0.0.1 >nul', 'echo metric first 1')
Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[scheduler]
tick = 1s

[backend.file]
path = metrics\vigil.prom

[job.k]
file         = scripts\quick.cmd
run_every    = 3s
on_uncertain = replace

[job.o]
file         = scripts\quick.cmd
run_every    = 3s
on_uncertain = replace

[job.d]
file         = scripts\quick.cmd
run_every    = 3s
on_uncertain = replace

[job.l]
file         = scripts\quick.cmd
run_every    = 3650d
on_uncertain = replace

[job.g]
file         = scripts\first.cmd
run_every    = 3s
on_uncertain = replace

[job.x]
file         = scripts\quick.cmd
run_every    = 3650d
on_uncertain = replace
"@
function Get-LogCount { param([string]$Pattern) return ([regex]::Matches((Get-SupervisorLog), $Pattern)).Count }
function Get-Beside { param([string]$Job) return (Get-LogCount "job ${Job}: run \S+ started beside an uncertain run") }
function Get-Started { param([string]$Job) return (Get-LogCount "(?m)job ${Job}: run \S+ started\r?$") }
function Get-RunId { param([string]$Job) return (Get-StateValue (Join-Path $root "state\jobs\$Job.state") 'run_id') }
$now = [DateTimeOffset]::Now.ToUnixTimeSeconds()
foreach ($j in @('k', 'o')) { $holders[$j] = New-FakeRun $j "20260101T000000Z-9-$j" -State }
# d: an uncertain run that was replaced already (its record, and its token
# still held), and the run started beside it, uncertain too: the state file
# is that one's.
$d1 = '20260101T000000Z-9-d'
$d2 = '20260102T000000Z-9-d'
$holders['d1'] = New-FakeRun 'd' $d1
$holders['d2'] = New-FakeRun 'd' $d2 -State
Set-ReplacedRecord 'd' $d1
# Until each stand-in has its token: a supervisor that looked first would
# find the runs over. A token that can be opened is not held yet.
for ($i = 0; $i -lt 120; $i++) {
    $free = 0
    foreach ($t in Get-ChildItem -LiteralPath $locks -Filter '*.token') {
        try { $h = [System.IO.File]::Open($t.FullName, 'Open', 'Read', 'ReadWrite'); $h.Dispose(); $free++ } catch { }
    }
    if ($free -eq 0) { break }
    Start-Sleep -Milliseconds 500
}

Invoke-TickAlone
Start-Sleep -Seconds 3
Invoke-TickAlone

# g: a real run, whose worker lives. Once it is under way its state is made
# to say it is past its deadline, with a job process that is not provably
# its own (it started at another time), as a probe that fails would have
# it. So it is taken for uncertain and replaced, while its worker goes on,
# to end it itself.
$gState = Join-Path $root 'state\jobs\g.state'
for ($i = 0; $i -lt 120 -and -not (Get-StateValue $gState 'job_pid'); $i++) { Start-Sleep -Milliseconds 500 }
$g1 = Get-StateValue $gState 'run_id'
$gStart = [long]('0' + (Get-StateValue $gState 'job_start')) - 100
$gLines = @([System.IO.File]::ReadAllLines($gState) | ForEach-Object {
        if ($_ -cmatch '^deadline_epoch ') { 'deadline_epoch = 1' } elseif ($_ -cmatch '^job_start ') { "job_start = $gStart" } else { $_ }
    })
[System.IO.File]::WriteAllText($gState, (($gLines -join "`n") + "`n"))

# k and o are replaced at each slot from here on: ticked until k has been
# twice, and a run beside it has ended and been delivered; thirty times at
# most.
for ($i = 0; $i -lt 30 -and ((Get-Beside 'k') -lt 2 -or (Get-Beside 'o') -lt 1 -or -not (Get-Prom 'k_runs_total')); $i++) { Start-Sleep -Seconds 1; Invoke-TickAlone }
Test-Equal 'k: runs go on beside the uncertain one' 'True' "$((Get-Beside 'k') -ge 2)"
Test-Equal 'k: still listed as uncertain' 'True' "$((Get-Section 'UNCERTAIN') -match '  k: past max_runtime, but its job process cannot be proven')"
Test-Equal 'k: its record is kept' '20260101T000000Z-9-k' (Get-StateValue (Join-Path $recovery 'k.recovery') 'run_id')
Test-Equal 'k: still posted as uncertain' '1' (Get-Prom 'k_uncertain')
Test-Equal 'k: the runs beside it are delivered' 'True' "$((Get-Prom 'k_runs_total') -ne '')"
$first = [regex]::Match((Get-SupervisorLog), 'job k: run (\S+) started beside an uncertain run').Groups[1].Value
Test-Equal 'k: the first of them is concluded like any run, its token gone' 'False' "$(Test-Path -LiteralPath (Join-Path $locks "k.$first.token"))"
Test-Equal 'k: never two beside it at once' 'True' "$(@(Get-ChildItem -LiteralPath $locks -Filter 'k.*.token' | Where-Object { $_.Name -notlike '*-9-k*' }).Count -le 1)"
Test-Equal 'k: the uncertain run''s process never killed' 'False' "$($holders['k'].HasExited)"

# Its process goes at last: the uncertain run is concluded, once, without
# the state file, which is a later run's by now.
Stop-Process -Id $holders['k'].Id -Force
Start-Sleep -Seconds 1
Invoke-TickAlone
Test-Equal 'k: concluded once its process has gone' '1' "$(Get-LogCount 'job k: run 20260101T000000Z-9-k crashed')"
Test-Equal 'k: the job''s state stays its later run''s' 'False' "$((Get-RunId 'k') -like '*9-k')"
Test-Equal 'k: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'k.recovery'))"
Test-Equal 'k: its token gone' '' ((@(Get-ChildItem -LiteralPath $locks -Filter 'k.20260101T000000Z-9-k.*' | ForEach-Object Name)) -join ' ')
$n = Get-Beside 'k'
$s = Get-Started 'k'
Start-Sleep -Seconds 4
Invoke-TickAlone
Invoke-TickAlone
Test-Equal 'k: the job runs on' 'True' "$((Get-Started 'k') -gt $s)"
Test-Equal 'k: and its runs are no longer possible duplicates' "$n" "$(Get-Beside 'k')"
Test-Equal 'k: no longer listed as uncertain' 'False' "$((Get-Section 'UNCERTAIN') -match '  k: ')"
Test-Equal 'k: nor posted as uncertain' '0' (Get-Prom 'k_uncertain')
Test-Equal 'k: concluded once, not again' '1' "$(Get-LogCount 'job k: run 20260101T000000Z-9-k crashed')"

# The job's on_uncertain is read at every tick, for a run that was replaced
# as for any other: set to wait, it holds the job from the next tick on.
Test-Equal 'o: replaced, its record kept' '20260101T000000Z-9-o' (Get-StateValue (Join-Path $recovery 'o.recovery') 'run_id')
$cfg2 = Join-Path $root 'config\vigil.config'
[System.IO.File]::WriteAllText($cfg2, ([System.IO.File]::ReadAllText($cfg2) -replace '(?s)(\[job\.o\].*?on_uncertain = )replace', '${1}wait'))
Invoke-TickAlone
for ($i = 0; $i -lt 60 -and @(Get-ChildItem -LiteralPath $locks -Filter 'o.*' | Where-Object { $_.Name -notlike '*-9-o*' }).Count; $i++) { Start-Sleep -Milliseconds 500 }
$s = Get-Started 'o'
Start-Sleep -Seconds 4
Invoke-TickAlone
Invoke-TickAlone
Test-Equal 'o: its job set to wait since: nothing more is started beside it' "$s" "$(Get-Started 'o')"
Test-Equal 'o: and it is still listed as uncertain' 'True' "$((Get-Section 'UNCERTAIN') -match '  o: past max_runtime')"

# vigil resolve on a run that was replaced: the operator's word concludes
# it, as it does a held one. Its process still holds the token, and nothing
# is killed.
& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root resolve o *> $null
Test-Equal 'o: resolve a run that was replaced' '0' "$LASTEXITCODE"
Invoke-TickAlone
Test-Equal 'o: concluded, resolved by the operator' '1' "$(Get-LogCount 'job o: uncertain run 20260101T000000Z-9-o concluded, resolved by \S+')"
Test-Equal 'o: as crashed' '1' "$(Get-LogCount 'job o: run 20260101T000000Z-9-o crashed')"
Test-Equal 'o: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'o.recovery'))"
Test-Equal 'o: its process never killed' 'False' "$($holders['o'].HasExited)"
Test-Equal 'o: its token, still held, marked concluded' 'True' "$(Test-Path -LiteralPath (Join-Path $locks 'o.20260101T000000Z-9-o.resolved'))"
Test-Equal 'o: the job''s state stays its later run''s' 'False' "$((Get-RunId 'o') -like '*9-o')"
Stop-Process -Id $holders['o'].Id -Force
Start-Sleep -Seconds 1
Invoke-TickAlone
Invoke-TickAlone
Test-Equal 'o: concluded once, not again when its process lets go' '1' "$(Get-LogCount 'job o: run 20260101T000000Z-9-o crashed')"
Test-Equal 'o: the token and its mark gone once let go' '' ((@(Get-ChildItem -LiteralPath $locks -Filter 'o.20260101T000000Z-9-o.*' | ForEach-Object Name)) -join ' ')

# One at a time. replace starts one run beside an uncertain one, never a
# third beside two: while a replaced run is still uncertain, a later run
# that becomes uncertain too holds the job, as wait does. d has been in that
# state since this root's first tick.
Test-Equal 'd: the replaced run''s record is kept' $d1 (Get-StateValue (Join-Path $recovery 'd.recovery') 'run_id')
Test-Equal 'd: both runs are listed as uncertain' '2' "$(([regex]::Matches((Get-Section 'UNCERTAIN'), '(?m)^  d: ')).Count)"
Test-Equal 'd: the later one says what it waits for' 'True' "$((Get-Section 'UNCERTAIN') -match "  d: run $d2 is uncertain too \(past max_runtime, .*\); held until run $d1, replaced before it, is over or resolved")"
Test-Equal 'd: held, no third run' '0' "$(Get-Started 'd')"
Test-Equal 'd: neither process killed' 'False' "$($holders['d1'].HasExited -or $holders['d2'].HasExited)"
# The first goes: it is concluded, and the second is replaced in its turn.
Stop-Process -Id $holders['d1'].Id -Force
Start-Sleep -Seconds 1
Invoke-TickAlone
Start-Sleep -Seconds 4
Invoke-TickAlone
Invoke-TickAlone
Test-Equal 'd: the first concluded once its process has gone' '1' "$(Get-LogCount "job d: run $d1 crashed")"
Test-Equal 'd: the record is now the second''s' $d2 (Get-StateValue (Join-Path $recovery 'd.recovery') 'run_id')
Test-Equal 'd: which is replaced in its turn' 'True' "$((Get-Beside 'd') -ge 1)"
Stop-Process -Id $holders['d2'].Id -Force
Start-Sleep -Seconds 1
Invoke-TickAlone
Invoke-TickAlone
Test-Equal 'd: the second concluded once its process has gone' '1' "$(Get-LogCount "job d: run $d2 crashed")"
Test-Equal 'd: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'd.recovery'))"
Test-Equal 'd: no token of either left' '' ((@(Get-ChildItem -LiteralPath $locks -Filter 'd.*9-d.*' | ForEach-Object Name)) -join ' ')

# The run started beside an uncertain one has not written its state yet:
# the state file is still the uncertain run's. Should that run be over at
# that very moment, nothing is concluded yet, or the conclusion and the
# later run's first write would cross in the one file. l's uncertain run is
# over (nothing holds its token), and a launch record is all there is of
# the later run.
$l1 = '20260101T000000Z-9-l'
$l2 = '20260103T000000Z-9-l'
[System.IO.File]::WriteAllText((Join-Path $locks "l.$l1.token"), '')
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\l.state'),
    "[state]`nschema_version = 1`njob = l`nrun_id = $l1`nstatus = running`nboot_id = $boot`nstarted_epoch = $now`n" +
    "deadline_epoch = 1`njob_pid = $($unrelated.Id)`njob_name = cmd.exe`n")
Set-ReplacedRecord 'l' $l1
[System.IO.File]::WriteAllText((Join-Path $locks "l.$l2.launch"),
    "[launch]`njob           = l`nrun_id        = $l2`nboot_id       = $boot`nlaunch_epoch  = $([DateTimeOffset]::Now.ToUnixTimeSeconds())`n")
Invoke-TickAlone
Test-Equal 'l: nothing concluded while the later run has no state' '0' "$(Get-LogCount "job l: run $l1 crashed")"
Test-Equal 'l: its record kept meanwhile' $l1 (Get-StateValue (Join-Path $recovery 'l.recovery') 'run_id')
Test-Equal 'l: and still listed as uncertain' 'True' "$((Get-Section 'UNCERTAIN') -match '  l: past max_runtime')"
# The later run never starts: its launch record goes, as an abandoned one
# does, and the uncertain run is the job's latest again, concluded as one.
[System.IO.File]::Delete((Join-Path $locks "l.$l2.launch"))
Invoke-TickAlone
Test-Equal 'l: then concluded as the job''s latest run' "$l1 crashed" "$(Get-RunId 'l') $(Get-StateValue (Join-Path $root 'state\jobs\l.state') 'status')"
Test-Equal 'l: once' '1' "$(Get-LogCount "job l: run $l1 crashed")"
Test-Equal 'l: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'l.recovery'))"

# Its job set to manual since it was replaced: a run that was replaced is
# concluded when it is over, and the job is then held until vigil resolve,
# as manual holds any job. l has such a run again: over, with a record that
# says it was replaced, and the state file another run's.
$l3 = '20260104T000000Z-9-l'
[System.IO.File]::WriteAllText((Join-Path $locks "l.$l3.token"), '')
Set-ReplacedRecord 'l' $l3
[System.IO.File]::WriteAllText($cfg2, ([System.IO.File]::ReadAllText($cfg2) -replace '(?s)(\[job\.l\].*?on_uncertain = )replace', '${1}manual'))
Invoke-TickAlone
Test-Equal 'l: manual since: concluded when it is over' '1' "$(Get-LogCount "job l: uncertain run $l3 is over \(crashed\); the job is held until vigil resolve \(on_uncertain = manual\)")"
Test-Equal 'l: its record is a manual one now' "$l3 manual" "$(Get-StateValue (Join-Path $recovery 'l.recovery') 'run_id') $(Get-StateValue (Join-Path $recovery 'l.recovery') 'policy')"
Test-Equal 'l: listed as held until resolved, with how it ended' 'True' "$((Get-Section 'UNCERTAIN') -match "  l: run $l3 crashed; held until vigil resolve \(on_uncertain = manual\)")"
& $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root resolve l *> $null
Test-Equal 'l: resolve releases it' '0' "$LASTEXITCODE"
Invoke-TickAlone
Test-Equal 'l: released after resolve' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'l.recovery'))"

# A real run that was replaced, and whose worker lived: it ends its run
# itself, as any worker does. The state file is a later run's by then, with
# the deadline that run is held to, so the worker leaves it alone (12.3):
# its outcome is in its events and its log. Its token going tells the
# supervisor it ended, and nothing is counted crashed.
for ($i = 0; $i -lt 240 -and (Test-Path -LiteralPath (Join-Path $locks "g.$g1.token")); $i++) { Start-Sleep -Milliseconds 500 }
Invoke-TickAlone
# The job's log may be open for writing by a later run's worker.
$gLog = (Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\g') -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object {
        $fs = [System.IO.File]::Open($_.FullName, 'Open', 'Read', 'ReadWrite')
        try { (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    }) -join ''
Test-Equal 'g: a real run was taken for uncertain' '1' "$(Get-LogCount "job g: run $g1 is uncertain")"
Test-Equal 'g: and replaced' 'True' "$((Get-Beside 'g') -ge 1)"
Test-Equal 'g: its worker ended it, and says how in the job''s log' '1' "$(([regex]::Matches($gLog, "$g1 run end succeeded")).Count)"
Test-Equal 'g: it left the state file to the later run' '1' "$(([regex]::Matches($gLog, "$g1 final state not written: the job's state file is a later run's")).Count)"
Test-Equal 'g: which is the job''s state' 'False' "$((Get-RunId 'g') -ceq $g1)"
Test-Equal 'g: the supervisor says it is over, and how' '1' "$(Get-LogCount "job g: uncertain run $g1 is over \(ended by its worker\)")"
Test-Equal 'g: it is not counted crashed' '0' "$(Get-LogCount "job g: run $g1 crashed")"
Test-Equal 'g: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'g.recovery'))"
Invoke-TickAlone
Test-Equal 'g: what it measured is delivered' '1' (Get-Prom 'g_first')
Test-Equal 'unrelated process never killed by any of it' 'False' "$($unrelated.HasExited)"
Test-Equal 'no tick failed in this root either' 'False' "$((Get-SupervisorLog) -match 'tick failed')"

# x: a run that was replaced, and whose worker has ended it since, as g's
# did, but with a token it could not delete: a program the job left running
# holds it, so the worker marked it concluded (4.3; backlog 85). What holds
# a marked token is no evidence of the run: it is over as soon as its
# worker has gone, as on Linux and macOS, where the token is deleted. It
# stayed uncertain for as long as that program lived. Staged: the record of
# the replaced run, its token held by a stand-in for the program, the mark
# beside it, and the job's state a later run's.
$x1 = '20260101T000000Z-9-x'
$holders['x'] = New-FakeRun 'x' $x1
[System.IO.File]::WriteAllText((Join-Path $locks "x.$x1.resolved"), '')
Set-ReplacedRecord 'x' $x1
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\x.state'),
    "[state]`nschema_version = 1`njob = x`nrun_id = 20260102T000000Z-9-x`nstatus = succeeded`nboot_id = $boot`nstarted_epoch = $now`nended_epoch = $now`nduration_seconds = 0`n")
# Until the stand-in has the token: one that can be opened is not held yet.
for ($i = 0; $i -lt 120; $i++) {
    try { $h = [System.IO.File]::Open((Join-Path $locks "x.$x1.token"), 'Open', 'Read', 'ReadWrite'); $h.Dispose() } catch { break }
    Start-Sleep -Milliseconds 500
}
Invoke-TickAlone
Test-Equal 'x: a replaced run whose worker ended it, its token marked and still held: it is over' '1' "$(Get-LogCount "job x: uncertain run $x1 is over \(ended by its worker\)")"
Test-Equal 'x: released, record gone' 'False' "$(Test-Path -LiteralPath (Join-Path $recovery 'x.recovery'))"
Test-Equal 'x: not counted crashed, and its token still there, held' '0|True' "$(Get-LogCount "job x: run $x1 crashed")|$(Test-Path -LiteralPath (Join-Path $locks "x.$x1.token"))"
# A mark whose token went another way (backlog 86): vigil resolve marked
# it, and its worker then deleted its own token; or the worker's delete
# failed on a moment's open of the token, and the supervisor then deleted
# the token by its ordinary path. The mark stayed for good. A mark of the
# job with no token beside it goes at a tick.
$x2 = '20260103T000000Z-9-x'
[System.IO.File]::WriteAllText((Join-Path $locks "x.$x2.resolved"), '')
Invoke-TickAlone
Test-Equal 'x: a mark with no token beside it goes, and the held one stays' 'False|True' "$(Test-Path -LiteralPath (Join-Path $locks "x.$x2.resolved"))|$(Test-Path -LiteralPath (Join-Path $locks "x.$x1.resolved"))"
# A held token its worker did not mark (backlog 86): the worker was ended
# between its final state and the mark, or the mark could not be written.
# The token was then held and not marked, and the run was alive for as
# long as the program that holds it lived. Its final state is there and no
# process carries its run id: the supervisor marks it, as its worker
# would have.
$x3 = '20260104T000000Z-9-x'
$holders['x3'] = New-FakeRun 'x' $x3
[System.IO.File]::WriteAllText((Join-Path $root 'state\jobs\x.state'),
    "[state]`nschema_version = 1`njob = x`nrun_id = $x3`nstatus = succeeded`nboot_id = $boot`nstarted_epoch = $now`nended_epoch = $now`nduration_seconds = 0`n")
for ($i = 0; $i -lt 120; $i++) {
    try { $h = [System.IO.File]::Open((Join-Path $locks "x.$x3.token"), 'Open', 'Read', 'ReadWrite'); $h.Dispose() } catch { break }
    Start-Sleep -Milliseconds 500
}
Invoke-TickAlone
Test-Equal 'x: a held token whose final state is there, its worker gone, is marked by the supervisor, and the run stays as it ended' 'True|succeeded' "$(Test-Path -LiteralPath (Join-Path $locks "x.$x3.resolved"))|$(Get-StateValue (Join-Path $root 'state\jobs\x.state') 'status')"
Remove-Item Env:\VIGIL_TEST_SENDER_BATCH

# A state file another process is reading, as the supervisor does for a
# moment each tick: the write waits for it rather than being lost, which
# left a run with no job process to prove and so never stopped.
$held = Join-Path $root 'state\jobs\held.state'
[System.IO.File]::WriteAllText($held, "[state]`nstatus = running`n")
$reader = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command',
    "`$f = [System.IO.File]::Open('$held', 'Open', 'Read', 'Read'); Start-Sleep -Seconds 2")
$heldNow = $false
for ($i = 0; $i -lt 100 -and -not $heldNow; $i++) {
    try { $s = [System.IO.File]::Open($held, 'Open', 'Read', 'None'); $s.Dispose(); Start-Sleep -Milliseconds 100 } catch { $heldNow = $true }
}
Test-Equal 'a reader holds the state file' 'True' "$heldNow"
$err = ''
try { Write-VigilFileAtomic -Path $held -Text "[state]`nstatus = succeeded`n" } catch { $err = $_.Exception.Message }
Test-Equal 'a write waits for a reader instead of failing' '' $err
Test-Equal 'and the new state is there' 'succeeded' (Get-StateValue $held 'status')
$reader.WaitForExit()

if ($script:fail -gt 0) {
    Write-Host "`nsupervisor log:"
    Write-Host (((Get-SupervisorLog).Split("`n") | Select-Object -Last 40) -join "`n")
}
foreach ($p in @($unrelated) + @($holders.Values) + @($samename.Values)) { if (-not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
Start-Sleep -Seconds 4
Remove-Item -Recurse -Force -LiteralPath $root1, $root -ErrorAction SilentlyContinue
Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
