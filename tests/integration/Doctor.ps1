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
    Integration test: what a run costs (cpu_seconds, SPECIFICATION.md 12.2)
    and "vigil doctor" (16.7) on Windows.
.DESCRIPTION
    Builds a throwaway install root, runs a job that does work, and checks
    its state and what doctor reports: its cost, the cores its runs keep busy
    (ok, and WARN from a made-up history), the shell start, a script that
    others may change, also one too far down for a plain path (backlog
    85), a log folder no one may read, a root with no runs, and the
    Windows checks. .NET's
    native images are present on CI's runners, so their absence is tested
    with the stand-in of 22.4.6, in doctor (WARN), precheck (a note),
    status and the supervisor's log; and vigil doctor --fix, with an
    ngen.exe stand-in (22.4.9).
    The twin of doctor.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-doctor.$PID"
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

# Whether the text has a line matching the regular expression.
# Doctor's exit code, but for a warning that a shell starts slowly: that
# says how fast this machine is, and not what a check is about. On a
# slow one, checks that expect no warning failed (backlog 86).
$slowShell = '^  WARN  (powershell|pwsh)\.exe: .*, above 1 s: every run starts it$'
function Get-SlowShells { param($R) @($R.Output -split "`r?`n" | Where-Object { $_ -cmatch $slowShell }).Count }
function Get-Code {
    param($R)
    $others = @($R.Output -split "`r?`n" | Where-Object { $_ -cmatch '^  WARN  ' -and $_ -cnotmatch $slowShell }).Count
    if ($R.Code -eq 1 -and $others -eq 0 -and (Get-SlowShells $R) -gt 0) { return '0' }
    return "$($R.Code)"
}

function Test-Line {
    param([string]$Name, [string]$Text, [string]$Pattern)
    $hit = @($Text -split "`r?`n" | Where-Object { $_ -cmatch $Pattern }).Count -gt 0
    if ($hit) { Test-Equal $Name 'yes' 'yes' } else { Test-Equal $Name "a line matching $Pattern" $Text }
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
    $ErrorActionPreference = 'Continue'
    $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1
    return @{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$scripts = Join-Path $root 'scripts'
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), $scripts)
Set-Content -LiteralPath (Join-Path $scripts 'burn.ps1') -Value @(
    '$i = 0; while ($i -lt 300000) { $i++ }', 'Write-Output "metric loops $i"')
Set-Content -LiteralPath (Join-Path $scripts 'idle.ps1') -Value 'exit 0'
Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @'
[vigil]
instance = doctor

[runner.ps]
command = powershell.exe
arg     = -NoProfile
arg     = -NonInteractive
arg     = -ExecutionPolicy
arg     = Bypass
arg     = -File

[runners]
.ps1 = ps

[job.burn]
file      = scripts/burn.ps1
run_every = 5m

[job.idle]
file      = scripts/idle.ps1
run_every = 5m
'@
$inv = [System.Globalization.CultureInfo]::InvariantCulture

Write-Host '== no runs yet'
$r = Invoke-Vigil @('doctor')
Test-Equal 'no runs: exit code' '0' (Get-Code $r)
Test-Line 'no runs: said so' $r.Output '^  note  no runs in the last hour$'
Test-Line 'no runs: the shell start' $r.Output '^  (ok    (powershell|pwsh)\.exe: [0-9]+\.[0-9]{2} CPU s, [0-9]+\.[0-9]{2} s|WARN  (powershell|pwsh)\.exe: [0-9]+\.[0-9]{2} CPU s, [0-9]+\.[0-9]{2} s, above 1 s: every run starts it)$'

Write-Host '== cpu_seconds'
[void](Invoke-Vigil @('run', 'burn'))
[void](Invoke-Vigil @('run', 'burn'))
[void](Invoke-Vigil @('run', 'idle'))
$cpu = Get-StateValue (Join-Path $root 'state\jobs\burn.state') 'cpu_seconds'
Test-Equal 'burn: cpu_seconds is a number' 'yes' $(if ($cpu -cmatch '^[0-9]+\.[0-9]{2}$') { 'yes' } else { "$cpu" })
Test-Equal 'burn: cpu_seconds is not zero' 'yes' $(if ([double]::Parse($cpu, $inv) -gt 0) { 'yes' } else { 'no' })
$last = @([System.IO.File]::ReadAllLines(@(Get-ChildItem (Join-Path $root 'logs\jobs\burn\*.log'))[0].FullName))[-1]
Test-Line 'burn: its run end line has it' $last " run end succeeded in [0-9]+s, cpu $([regex]::Escape($cpu))s$"
Test-Equal 'idle: cpu_seconds recorded' 'yes' $(if ((Get-StateValue (Join-Path $root 'state\jobs\idle.state') 'cpu_seconds') -cmatch '^[0-9]+\.[0-9]{2}$') { 'yes' } else { 'no' })

Write-Host '== doctor'
$r = Invoke-Vigil @('doctor')
foreach ($l in ($r.Output.TrimEnd() -split "`r?`n")) { Write-Host "    | $l" }
Test-Equal 'doctor: exit code' '0' (Get-Code $r)
Test-Line 'doctor: burn ran twice in the hour' $r.Output '^  burn +2 +[0-9]+\.[0-9]{2} s +[0-9]+\.[0-9]{2} s +[0-9]+\.[0-9] s$'
Test-Line 'doctor: idle ran once' $r.Output '^  idle +1 '
Test-Line 'doctor: the cores' $r.Output "^  (ok    |note  )Vigil's runs keep [0-9]\.[0-9]{2} of a core busy"
Test-Line 'doctor: native images, ok' $r.Output "^  ok    \.NET native images: "
Test-Line 'doctor: Defender, said' $r.Output '^  (ok    |note  )Defender: '
Test-Line 'doctor: logging policies, said' $r.Output '^  (ok    |note  )PowerShell logging polic'
Test-Line 'doctor: who can change what Vigil runs, only its owners' $r.Output '^  ok    only their owners, SYSTEM and Administrators can change app, vendor, packs, scripts and config$'

Write-Host '== a script Users may change (16.7)'
$open = Join-Path $root 'packs\x\a.ps1'
[void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $open))
[System.IO.File]::WriteAllText($open, "'x'`n")
[void](& icacls.exe $open /grant '*S-1-5-32-545:(M)')
$r = Invoke-Vigil @('doctor')
Test-Equal 'open: exit code' '1' "$($r.Code)"
Test-Line 'open: WARN' $r.Output '^  WARN  1 of its files and folders can be written by others than their owner, SYSTEM and Administrators, who can then change what Vigil runs'
Test-Line 'open: names it, and who' $r.Output "^        $([regex]::Escape($open)): .+"
Remove-Item -Recurse -Force (Join-Path $root 'packs')

Write-Host '== scripts Users may change, too far down for a plain path (backlog 85)'
# Windows PowerShell lists a tree by a plain path without what is in a
# folder past 260 characters, and finds no file that far down to read its
# permissions: a script there that Users may change was not counted, and
# doctor said that only owners could change what Vigil runs. So the tree is
# listed and read by \\?\ paths, as the fetcher lists a copy. One file here
# is in such a folder, and the other's own name takes it past them.
$far = (('d' * 50) + '\') * 5
$deepOpen = "$root\scripts\${far}far.ps1"
$longOpen = "$root\scripts\$('n' * 250).ps1"
[void][System.IO.Directory]::CreateDirectory("\\?\$root\scripts\$far")
foreach ($f in $deepOpen, $longOpen) {
    [System.IO.File]::WriteAllText("\\?\$f", "'x'`n")
    [void](& icacls.exe "\\?\$f" /grant '*S-1-5-32-545:(M)')
}
$r = Invoke-Vigil @('doctor')
Test-Equal 'open, far down: exit code' '1' "$($r.Code)"
Test-Line 'open, far down: WARN, both counted' $r.Output '^  WARN  2 of its files and folders can be written by others than their owner, SYSTEM and Administrators, who can then change what Vigil runs'
Test-Line 'open, far down: names the one in a folder past 260 characters, and who' $r.Output "^        $([regex]::Escape($deepOpen)): .+"
Test-Line 'open, far down: and the one whose own name takes it past them' $r.Output "^        $([regex]::Escape($longOpen)): .+"
[System.IO.Directory]::Delete("\\?\$root\scripts\$('d' * 50)", $true)
[System.IO.File]::Delete("\\?\$longOpen")

Write-Host '== above half a core'
$hl = Join-Path $root 'logs\jobs\heavy'
[void](New-Item -ItemType Directory -Force -Path $hl)
$now = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
# One before Vigil recorded the CPU (counted, without it), and one outside
# the last hour (not counted).
$lines = @(1..60 | ForEach-Object { "$now r$_ run end succeeded in 41s, cpu 40.50s" }) + "$now r-before run end failed (exit code 2) in 41s" + '2020-01-01T00:00:00Z r-old run end succeeded in 41s, cpu 40.50s'
[System.IO.File]::WriteAllLines((Join-Path $hl 'today.log'), [string[]]$lines)
$r = Invoke-Vigil @('doctor')
Test-Equal 'heavy: exit code' '1' "$($r.Code)"
Test-Line 'heavy: first, 61 runs in the hour' $r.Output '^  heavy +61 +2430\.00 s +40\.50 s +41\.0 s$'
# Heavy alone keeps 0.675 of a core busy; the runs of this suite in the
# last hour add what they took, more on a slow machine (backlog 86).
Test-Line 'heavy: WARN' $r.Output "^  WARN  Vigil's runs keep 0\.(6[7-9]|[7-9][0-9]) of a core busy, above half of one"
Test-Line 'heavy: the run without CPU' $r.Output '^  note  1 run\(s\) show no CPU'
Test-Line 'heavy: the summary' $r.Output "^doctor: $(1 + (Get-SlowShells $r)) warning\(s\)$"
Remove-Item -Recurse -Force $hl

Write-Host '== a supervisor started less than an hour ago (backlog 54)'
$sl = Join-Path $root 'logs\supervisor'
[void](New-Item -ItemType Directory -Force -Path $sl)
$t = [DateTime]::UtcNow.AddSeconds(-600).ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
[System.IO.File]::WriteAllLines((Join-Path $sl 'today.log'), [string[]]@('2020-01-01T00:00:00Z INFO supervisor supervisor started, pid 1', "$t INFO supervisor supervisor started, pid 2"))
$r = Invoke-Vigil @('doctor')
Test-Line 'recent start: said' $r.Output '^  note  the supervisor started 1[01] minute\(s\) ago: the figures above are those minutes of runs, over a full hour$'
[System.IO.File]::WriteAllLines((Join-Path $sl 'today.log'), [string[]]@('2020-01-01T00:00:00Z INFO supervisor supervisor started, pid 1'))
$r = Invoke-Vigil @('doctor')
Test-Equal 'an old start: nothing said' '0' "$(@($r.Output -split "`r?`n" | Where-Object { $_ -cmatch 'the supervisor started' }).Count)"
Remove-Item -Recurse -Force $sl

Write-Host '== without native images (the stand-in, 22.4.6)'
$env:VIGIL_TEST_NGEN_MISSING = '1'
try {
    $r = Invoke-Vigil @('doctor')
    Test-Equal 'ngen: doctor exit code' '1' "$($r.Code)"
    Test-Line 'ngen: doctor WARN, with the command' $r.Output "^  WARN  Windows PowerShell starts without \.NET's native images: .*ngen\.exe executeQueuedItems"
    $r = Invoke-Vigil @('precheck')
    Test-Line 'ngen: precheck note' $r.Output "^  note  Windows PowerShell starts without \.NET's native images"
    Test-Line 'ngen: precheck fails while the stand-in is set' $r.Output '^  FAIL  VIGIL_TEST_NGEN_MISSING is set'
    $r = Invoke-Vigil @('status')
    # On stderr, which Windows PowerShell 5.1 hands back as an error record,
    # prefixed and wrapped: its start matched, anywhere in a line.
    Test-Line 'ngen: status says it too' $r.Output "warning: Windows PowerShell starts without \.NET's native images"
    [void](Invoke-Vigil @('supervise', '--once'))
    $sup = @(Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*.log' -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'jobs.log' } | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
    Test-Line 'ngen: the supervisor logs it when it starts' $sup "(?m)^\S+ WARN supervisor Windows PowerShell starts without \.NET's native images: .*ngen\.exe executeQueuedItems"
}
finally { Remove-Item Env:VIGIL_TEST_NGEN_MISSING }
$r = Invoke-Vigil @('precheck')
Test-Equal 'ngen: no precheck note with native images' '0' "$(@($r.Output -split "`r?`n" | Where-Object { $_ -cmatch 'native images' }).Count)"
$r = Invoke-Vigil @('status')
Test-Equal 'ngen: no status warning with native images' '0' "$(@($r.Output -split "`r?`n" | Where-Object { $_ -cmatch 'native images' }).Count)"

Write-Host '== doctor --fix (backlog 77; the stand-ins, 22.4.6 and 22.4.9)'
$r = Invoke-Vigil @('doctor', '--fix')
Test-Equal 'fix: nothing to fix with native images, exit code' '0' "$($r.Code)"
Test-Line 'fix: nothing to fix with native images' $r.Output "^nothing to fix: \.NET native images: "
$r = Invoke-Vigil @('doctor', '--yes')
Test-Line 'fix: --yes alone is a usage error' $r.Output 'usage: vigil'
# A stand-in for ngen.exe: it notes each call and exits with
# VIGIL_IT_NGEN_EXIT (0 unless set).
$calls = Join-Path $root 'ngen-calls.txt'
$fake = Join-Path $root 'fake-ngen.cmd'
Set-Content -LiteralPath $fake -Encoding ASCII -Value @('@echo off', ">> `"$calls`" echo %*", 'echo fake ngen ran', 'if "%VIGIL_IT_NGEN_EXIT%"=="" exit /b 0', 'exit /b %VIGIL_IT_NGEN_EXIT%')
$ncalls = { if ([System.IO.File]::Exists($calls)) { @([System.IO.File]::ReadAllLines($calls) | Where-Object { $_ -match 'executeQueuedItems' }).Count } else { 0 } }
$env:VIGIL_TEST_NGEN_MISSING = '1'
$env:VIGIL_TEST_NGEN = $fake
try {
    $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) {
        $r = Invoke-Vigil @('doctor', '--fix', '--yes')
        Test-Equal 'fix: not elevated, exit code' '1' "$($r.Code)"
        Test-Line 'fix: not elevated, it says what it would run' $r.Output "(?m)^  .*fake-ngen\.cmd executeQueuedItems"
        Test-Line 'fix: not elevated, refused' $r.Output '(?m)^It needs an elevated prompt \(Run as administrator\): nothing was changed'
        Test-Equal 'fix: not elevated, nothing run' '0' "$(& $ncalls)"
    }
    else {
        # Not a console, no --yes: nothing is run.
        $o = '' | & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root doctor --fix 2>&1 | Out-String
        Test-Equal 'fix: not a console, exit code' '1' "$LASTEXITCODE"
        Test-Line 'fix: not a console, it asks for --yes' $o '(?m)^not a console: confirm with vigil doctor --fix --yes; nothing was changed'
        Test-Equal 'fix: not a console, nothing run' '0' "$(& $ncalls)"
        $r = Invoke-Vigil @('doctor', '--fix', '--yes')
        Test-Equal 'fix: --yes, exit code' '0' "$($r.Code)"
        Test-Equal 'fix: ngen run for 64-bit and 32-bit .NET' '2' "$(& $ncalls)"
        Test-Line 'fix: says 64-bit .NET' $r.Output '^== Framework64: ngen executeQueuedItems$'
        Test-Line 'fix: says 32-bit .NET' $r.Output '^== Framework: ngen executeQueuedItems$'
        Test-Line "fix: shows ngen's last lines" $r.Output '^   fake ngen ran$'
        Test-Line 'fix: and its exit' $r.Output '^   exit 0 after [0-9]+ s$'
        Test-Line 'fix: a start measured before' $r.Output '(?m)^a Windows PowerShell start before \(median of 3\): [0-9.]+ CPU s, [0-9.]+ s'
        Test-Line 'fix: and after' $r.Output '(?m)^a Windows PowerShell start after \(median of 3\): [0-9.]+ CPU s, [0-9.]+ s'
        Test-Line 'fix: and what doctor finds then' $r.Output "(?m)^still: Windows PowerShell starts without \.NET's native images"
        $env:VIGIL_IT_NGEN_EXIT = '3'
        $r = Invoke-Vigil @('doctor', '--fix', '--yes')
        Test-Equal 'fix: an ngen that fails, exit code' '1' "$($r.Code)"
        Test-Line 'fix: an ngen that fails, said' $r.Output '(?m)^   exit 3 after '
    }
    $r = Invoke-Vigil @('precheck')
    Test-Line 'fix: precheck fails while the ngen stand-in is set' $r.Output '(?m)^  FAIL  VIGIL_TEST_NGEN is set'
}
finally { Remove-Item Env:VIGIL_TEST_NGEN_MISSING, Env:VIGIL_TEST_NGEN, Env:VIGIL_IT_NGEN_EXIT -ErrorAction SilentlyContinue }

Write-Host '== doctor reading while runs write (backlog 54)'
# Doctor's reader in a loop, in this process, while runs append to the same
# log: a reader that allowed only reading made some runs lose their lines.
$idleDir = Join-Path $root 'logs\jobs\idle'
# Every day's log: runs that cross midnight write to the next day's, and
# the first day's alone counted too few (backlog 86).
$ends = { @(Get-ChildItem (Join-Path $idleDir '*.log') | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Where-Object { $_ -cmatch ' run end ' }).Count }
$before = & $ends
$stopFile = Join-Path $root 'stop-reading'
$readerPs = [powershell]::Create().AddScript({
    param($Lib, $Dir, $Stop)
    . $Lib
    $n = 0
    while (-not [System.IO.File]::Exists($Stop)) { $r = Get-VigilRunsSince -Dir $Dir -Since '2000-01-01T00:00:00Z'; $n++ }
    $n
}).AddArgument((Join-Path $repo 'app\lib\windows\Doctor.ps1')).AddArgument($idleDir).AddArgument($stopFile)
$reading = $readerPs.BeginInvoke()
$runs = 20
for ($i = 0; $i -lt $runs; $i++) { [void](Invoke-Vigil @('run', 'idle')) }
[System.IO.File]::WriteAllText($stopFile, '')
$reads = @($readerPs.EndInvoke($reading))[0]
$readerPs.Dispose()
Remove-Item -LiteralPath $stopFile
Test-Equal 'concurrent: the reader read' 'yes' $(if ($reads -gt $runs) { 'yes' } else { "$reads reads" })
Test-Equal 'concurrent: every run wrote its run end line' "$($before + $runs)" "$(& $ends)"

Write-Host '== a job log no one may read'
$burnLog = @(Get-ChildItem (Join-Path $root 'logs\jobs\burn\*.log'))[0].FullName
[void](& icacls.exe $burnLog /deny '*S-1-1-0:(R)' 2>&1)
try { $r = Invoke-Vigil @('doctor') }
finally { [void](& icacls.exe $burnLog /remove:d '*S-1-1-0' 2>&1) }
Test-Equal 'log unreadable: exit code' '1' "$($r.Code)"
Test-Line 'log unreadable: names it' $r.Output "^  WARN  cannot read $([regex]::Escape($burnLog)): its runs are not counted above$"
Test-Line 'log unreadable: the other jobs still' $r.Output '^  idle +[0-9]+ '

Write-Host '== a log folder no one may read'
$jobs = Join-Path $root 'logs\jobs'
[void](& icacls.exe $jobs /deny '*S-1-1-0:(OI)(CI)(RD,RA,REA)' 2>&1)
try { $r = Invoke-Vigil @('doctor') }
finally { [void](& icacls.exe $jobs /remove:d '*S-1-1-0' 2>&1) }
Test-Equal 'unreadable: exit code' '1' "$($r.Code)"
Test-Line 'unreadable: says which' $r.Output "^  WARN  cannot read $([regex]::Escape($jobs)) from this account"
Test-Line 'unreadable: the Windows checks still' $r.Output '^Windows$'

Write-Host '== a configuration no one may read'
$cfg = Join-Path $root 'config\vigil.config'
[void](& icacls.exe $cfg /deny '*S-1-1-0:(R)' 2>&1)
try { $r = Invoke-Vigil @('doctor') }
finally { [void](& icacls.exe $cfg /remove:d '*S-1-1-0' 2>&1) }
Test-Equal 'config unreadable: exit code' '1' "$($r.Code)"
Test-Line 'config unreadable: says which' $r.Output "^  WARN  cannot read $([regex]::Escape($cfg)) from this account"
Test-Line 'config unreadable: the shell start still' $r.Output '^  (ok    |WARN  )(powershell|pwsh)\.exe: '
Test-Line 'config unreadable: the Windows checks still' $r.Output '^Windows$'

Remove-Item -Recurse -Force $root
Write-Host ''
Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
