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
    Integration test: vigil precheck (SPECIFICATION.md 16.3, 16.4) on
    Windows, and the supervisor refusing to start with the full list of
    problems. The twin of precheck.sh.
.DESCRIPTION
    Precheck must change nothing and never print a secret's value.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-pre.$PID"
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
    $ErrorActionPreference = 'Continue'
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $o = $InputText | & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1
    }
    else { $o = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1 }
    $script:lines = @($o | ForEach-Object { "$_" })
    return $LASTEXITCODE
}

# Whether the last output has the line $Line exactly.
function Test-Has { param([string]$Line) return "$(@($script:lines | Where-Object { $_ -ceq $Line }).Count -gt 0)" }

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$scripts = Join-Path $root 'scripts'
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), $scripts)
$root = (Resolve-Path -LiteralPath $root).ProviderPath
Set-Content -LiteralPath (Join-Path $scripts 'ok.ps1') -Value 'Write-Output "metric ok 1"'
$cfg = Join-Path $root 'config\vigil.config'

Set-Content -LiteralPath $cfg -Value @"
[runner.ps]
command = $shell
arg     = -NoProfile
arg     = -File

[runners]
.ps1 = ps

[secret_store.vault]
type  = hashicorp_vault
url   = https://vault.example.com
auth  = token
token = secret:VAULT_TOKEN

[job.show]
file        = scripts\ok.ps1
run_every   = 1h
secret      = PGPASSWORD=secret:PGPASSWORD
require_env = PGPASSWORD
require_env = PATH
"@

try {
    # 1. Everything in place: passes, and changes nothing.
    [void](Invoke-Vigil @('secret', 'set', 'PGPASSWORD', '--stdin') "pg value $PID")
    [void](Invoke-Vigil @('secret', 'set', 'VAULT_TOKEN', '--stdin') "vault value $PID")
    $rc = Invoke-Vigil @('precheck')
    Test-Equal 'passes: exit code' '0' "$rc"
    Test-Equal 'passes: no configuration problems' 'True' (Test-Has '  no problems')
    Test-Equal 'passes: the job' 'True' (Test-Has '  ok    job.show')
    Test-Equal 'passes: a store credential, by reference' 'True' (Test-Has '  ok    secret_store.vault: token secret:VAULT_TOKEN')
    Test-Equal 'passes: result' 'True' (Test-Has 'precheck passed')
    # In the same order as precheck.sh: jobs, credentials, data format, then
    # the directories.
    $checks = @($script:lines | Select-Object -Skip ([array]::IndexOf($script:lines, 'Checks') + 1) | Where-Object { $_ -cmatch '^  (ok  |note  no metrics)' } | ForEach-Object { ($_ -creplace '^  [a-z]+ +', '').Split(':')[0] })
    Test-Equal 'passes: the checks in order' 'job.show|secret_store.vault|data format|no metrics backend|state directory|log directory|spool directory' ($checks -join '|')
    Test-Equal 'changes nothing' 'config scripts' ((Get-ChildItem -LiteralPath $root | ForEach-Object { $_.Name } | Sort-Object) -join ' ')

    # 2. With a job: its effective settings and their sources.
    $rc = Invoke-Vigil @('precheck', 'show')
    Test-Equal 'job: exit code' '0' "$rc"
    Test-Equal 'job: header' 'True' (Test-Has 'job.show')
    Test-Equal 'job: runner from the extension map' 'True' (Test-Has '  runner            = ps                     (runners)')
    Test-Equal 'job: secret by reference' 'True' (Test-Has '  secret            = PGPASSWORD=secret:PGPASSWORD (job)')
    $rc = Invoke-Vigil @('precheck', 'nosuch')
    Test-Equal 'unknown job: exit code' '1' "$rc"
    Test-Equal 'unknown job: result' 'True' (Test-Has 'precheck failed: no job nosuch in the configuration')

    # 3. What a run would trip on, each reported, nothing else stopped.
    Add-Content -LiteralPath $cfg -Value @"

[runner.gone]
command = C:\nonexistent\bin\tool.exe

[job.broken]
file        = scripts\missing.ps1
runner      = gone
run_every   = 1h
working_dir = no\such\dir
secret      = X=secret:NO_SUCH_SECRET
require_env = VIGIL_IT_SURELY_UNSET
"@
    [void](Invoke-Vigil @('secret', 'delete', 'VAULT_TOKEN'))
    $env:VIGIL_FAULT = 'crash'
    $env:VIGIL_TEST_SENDER_LIMIT = '3'
    $env:VIGIL_TEST_SENDER_BATCH = '0'
    $env:VIGIL_TEST_WRITE_FAIL = Join-Path $root 'none'
    $env:VIGIL_TEST_NO_DYNAMIC_CODE = '1'
    $rc = Invoke-Vigil @('precheck')
    Remove-Item Env:\VIGIL_FAULT, Env:\VIGIL_TEST_SENDER_LIMIT, Env:\VIGIL_TEST_SENDER_BATCH, Env:\VIGIL_TEST_WRITE_FAIL, Env:\VIGIL_TEST_NO_DYNAMIC_CODE
    Test-Equal 'fails: exit code' '1' "$rc"
    Test-Equal 'fails: the good job still passes' 'True' (Test-Has '  ok    job.show')
    Test-Equal 'fails: working directory' 'True' (Test-Has "  FAIL  job.broken: working directory not found: $root\no\such\dir")
    Test-Equal 'fails: runner command' 'True' (Test-Has '  FAIL  job.broken: not found: C:\nonexistent\bin\tool.exe')
    Test-Equal 'fails: job file' 'True' (Test-Has "  FAIL  job.broken: file not found: $root\scripts\missing.ps1")
    Test-Equal 'fails: secret' 'True' (Test-Has "  FAIL  job.broken: secret secret:NO_SUCH_SECRET unavailable: not found in Vigil's secret store (vigil secret set NO_SUCH_SECRET)")
    Test-Equal 'fails: require_env' 'True' (Test-Has '  FAIL  job.broken: missing environment variable VIGIL_IT_SURELY_UNSET')
    Test-Equal 'fails: store credential' 'True' (Test-Has "  FAIL  secret_store.vault: token secret:VAULT_TOKEN unavailable: not found in Vigil's secret store (vigil secret set VAULT_TOKEN)")
    Test-Equal 'fails: VIGIL_FAULT' 'True' (Test-Has '  FAIL  VIGIL_FAULT is set: fault injection is for tests only (22.4.1)')
    Test-Equal 'fails: VIGIL_TEST_SENDER_LIMIT' 'True' (Test-Has "  FAIL  VIGIL_TEST_SENDER_LIMIT is set: the sender's shorter limit is for tests only (22.4.7)")
    Test-Equal 'fails: VIGIL_TEST_SENDER_BATCH' 'True' (Test-Has "  FAIL  VIGIL_TEST_SENDER_BATCH is set: the sender's shorter wait is for tests only (22.4.8)")
    Test-Equal 'fails: VIGIL_TEST_WRITE_FAIL' 'True' (Test-Has '  FAIL  VIGIL_TEST_WRITE_FAIL is set: writes made to fail are for tests only (22.4.10)')
    Test-Equal 'fails: VIGIL_TEST_NO_DYNAMIC_CODE' 'True' (Test-Has '  FAIL  VIGIL_TEST_NO_DYNAMIC_CODE is set: the stand-in for a machine that allows no dynamic code is for tests only (22.4.11)')
    Test-Equal 'fails: result' 'True' (Test-Has 'precheck failed: 11 problem(s)')
    Test-Equal 'no secret value printed' '' (@($script:lines | Where-Object { $_.Contains("pg value $PID") -or $_.Contains("vault value $PID") }) -join ' ')

    # 4. A rejected configuration: every problem, in file order, and nothing else.
    [System.IO.File]::WriteAllText($cfg, "[log]`nretain_days = 0`n`n[job.x]`nfile = a.ps1`n`n[weird]`n")
    $rc = Invoke-Vigil @('precheck')
    Test-Equal 'rejected: exit code' '1' "$rc"
    Test-Equal 'rejected: first problem' 'True' (Test-Has "  ERROR    line 2: 'retain_days' must be at least 1 (E_INTEGER)")
    Test-Equal 'rejected: invalid job' 'True' (Test-Has '  INVALID  job.x, line 4: [job.x] needs run_every, run_at or cron (E_SCHEDULE_NONE)')
    Test-Equal 'rejected: last problem' 'True' (Test-Has '  ERROR    line 7: unknown section [weird] (E_SECTION_UNKNOWN)')
    Test-Equal 'rejected: result' 'True' (Test-Has 'precheck failed: the configuration is rejected; nothing else was checked')

    # 5. The supervisor will not start, and says why, in full.
    $rc = Invoke-Vigil @('supervise', '--once')
    Test-Equal 'supervisor refuses: exit code' '1' "$rc"
    Test-Equal 'supervisor refuses: summary' 'True' (Test-Has 'vigil: the configuration has errors; run vigil precheck')
    Test-Equal 'supervisor refuses: every problem' 'True' (Test-Has "  ERROR    line 2: 'retain_days' must be at least 1 (E_INTEGER)")

    # 6. The busiest minute (8, 16.4): information, never a failure. A
    # disabled job does not count, and each job counts once.
    [System.IO.File]::WriteAllText($cfg, ("[job.a]`nfile   = scripts\ok.ps1`nrun_at = 03:00`n`n" +
        "[job.b]`nfile   = scripts\ok.ps1`nrun_at = 03:00, 15:00`n`n" +
        "[job.c]`nfile   = scripts\ok.ps1`nrun_at = 03:00`n`n" +
        "[job.d]`nfile   = scripts\ok.ps1`nrun_at = 04:00`n`n" +
        "[job.f]`nfile = scripts\ok.ps1`ncron = 0 3 * * *`n`n" +
        "[job.e]`nfile    = scripts\ok.ps1`nrun_at  = 03:00`nenabled = false`n"))
    $rc = Invoke-Vigil @('precheck')
    Test-Equal 'busiest minute: exit code' '0' "$rc"
    Test-Equal 'busiest minute: said' 'True' (Test-Has '  note  busiest minute in the next 24 hours: 03:00, 4 jobs start in it')
    [void](Invoke-Vigil @('precheck', 'a'))
    Test-Equal 'busiest minute: not for one job' 'False' "$(@($script:lines | Where-Object { $_ -match 'busiest minute' }).Count -gt 0)"
    # A job the configuration is refused for is not counted, and none of
    # its settings is read: pre-flight worked the busiest minute out from
    # every job, and for a run_every that is no duration it showed
    # PowerShell's own error above its own message (backlog 86).
    [System.IO.File]::AppendAllText($cfg, ("`n[job.g]`nfile        = scripts\ok.ps1`nrun_at      = 03:00`nmax_runtime = soon`n`n" +
        "[job.h]`nfile      = scripts\ok.ps1`nrun_every = soon`n"))
    $rc = Invoke-Vigil @('precheck')
    $saidG = @($script:lines | Where-Object { $_ -cmatch '^  INVALID  job\.g, line \d+: .*: soon \(E_DURATION\)$' }).Count
    $saidH = @($script:lines | Where-Object { $_ -cmatch "^  INVALID  job\.h, line \d+: 'run_every' must be a duration such as 30s, 5m, 2h or 7d: soon \(E_DURATION\)$" }).Count
    Test-Equal 'busiest minute, jobs refused: pre-flight fails, and says each' '1|1|1' "$rc|$saidG|$saidH"
    Test-Equal 'busiest minute, jobs refused: only the jobs that will run are counted' 'True' (Test-Has '  note  busiest minute in the next 24 hours: 03:00, 4 jobs start in it')
    Test-Equal 'busiest minute, jobs refused: nothing of the shell''s own is shown' '0' "$(@($script:lines | Where-Object { $_ -match 'Cannot convert|^At |CategoryInfo|FullyQualifiedErrorId|^\s*\+ |^Line \|' }).Count)"

    # A local script too far down to be started (16.5; backlog 86): Windows
    # starts a batch file from a path of 259 characters at most. Windows
    # PowerShell said "file not found" of one at 260, and pre-flight
    # failed; PowerShell 7 said "could not start", and pre-flight passed.
    # Both say why now, alike, and so does vigil run.
    # Lengths are counted with a short name in the root written out
    # (C:\Users\RUNNER~1\...), as Windows PowerShell counts them.
    $farDir = Join-Path ([System.IO.Path]::GetFullPath($root)) 'scripts\far'
    $farName = 'f' * (259 - $farDir.Length - 5) + '.cmd'
    $atLimit = Join-Path $farDir $farName
    $past = Join-Path $farDir ('g' + $farName)
    [void][System.IO.Directory]::CreateDirectory($farDir)
    foreach ($f in @($atLimit, $past)) { [System.IO.File]::WriteAllText("\\?\$f", "@echo off`r`necho metric far 1`r`n") }
    [System.IO.File]::WriteAllText($cfg, ("[job.at]`nfile      = scripts\far\$farName`nrun_every = 3650d`n`n" +
        "[job.past]`nfile      = scripts\far\g$farName`nrun_every = 3650d`n"))
    $rc = Invoke-Vigil @('precheck')
    $why = "\\g$([regex]::Escape($farName)) cannot be started: its path is 260 characters long, and on Windows a job's script is started from 259 at most"
    Test-Equal 'script too far down: pre-flight fails, and says why, of that job alone' '1|1|0' "$rc|$(@($script:lines | Where-Object { $_ -cmatch "^  FAIL  job\.past: .*$why$" }).Count)|$(@($script:lines | Where-Object { $_ -match 'FAIL  job\.at' }).Count)"
    [void](Invoke-Vigil @('run', 'past'))
    Test-Equal 'script too far down: vigil run refuses it with the same words' 'True' "$(@($script:lines | Where-Object { $_ -cmatch $why }).Count -gt 0)"
    [void](Invoke-Vigil @('run', 'at'))
    Test-Equal 'script too far down: at 259 characters it runs' 'True' "$(@($script:lines | Where-Object { $_ -cmatch '^at: succeeded' }).Count -gt 0)"

    # 7. The CPU the runs need (8, 16.4): each job's runs in the next 24
    # hours at what its runs took in the last hour, plus a sender each batch
    # (every 30 seconds here), against this machine's cores. A warning above
    # half of them; nothing said before a job's run was measured.
    [System.IO.File]::WriteAllText($cfg, ("[scheduler]`ntick = 10s`n`n" +
        "[job.heavy]`nfile      = scripts\ok.ps1`nrun_every = 1m`n`n" +
        "[job.unmeasured]`nfile   = scripts\ok.ps1`nrun_at = 03:00`n"))
    $cpuSaid = { "$(@($script:lines | Where-Object { $_ -match 'CPU:' }).Count -gt 0)" }
    [void](Invoke-Vigil @('precheck'))
    Test-Equal 'cpu need: nothing before a run is measured' 'False' (& $cpuSaid)
    $cpuLog = {
        param([string]$Job, [string]$Cpu)
        $d = Join-Path $root "logs\jobs\$Job"
        [void](New-Item -ItemType Directory -Force -Path $d)
        $iso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        [System.IO.File]::WriteAllText((Join-Path $d "$((Get-Date).ToString('yyyy-MM-dd')).log"), "$iso 20260101T000000Z-1-1 run end succeeded in 1s, cpu ${Cpu}s`r`n")
    }
    # 1440 runs a day at 5000 CPU s: above half of any machine.
    & $cpuLog 'heavy' '5000.00'
    $rc = Invoke-Vigil @('precheck')
    Test-Equal 'cpu need: exit code' '0' "$rc"
    Test-Equal 'cpu need: a warning above half the cores' 'True' "$(@($script:lines | Where-Object { $_ -cmatch "^  WARN  CPU: the jobs and the sender need about [0-9]+\.[0-9]{2} of this machine's [0-9]+ cores, at what their runs took in the last hour: above half of them" }).Count -gt 0)"
    Test-Equal 'cpu need: counted as a warning' 'True' "$(@($script:lines | Where-Object { $_ -cmatch '^precheck passed with [1-9][0-9]* warning\(s\)$' }).Count -gt 0)"
    # 1440 runs at 0.01 s, one unmeasured at their average, and 2880 senders
    # at 0.01 s (one each 30 seconds): about 0.00 of a core.
    & $cpuLog 'heavy' '0.01'
    & $cpuLog 'vigil_sender' '0.01'
    [void](Invoke-Vigil @('precheck'))
    Test-Equal 'cpu need: ok when light' 'True' "$(@($script:lines | Where-Object { $_ -cmatch "^  ok    CPU: the jobs and the sender need about 0\.0[0-9] of this machine's [0-9]+ cores" }).Count -gt 0)"
    [void](Invoke-Vigil @('precheck', 'heavy'))
    Test-Equal 'cpu need: not for one job' 'False' (& $cpuSaid)
}
finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
