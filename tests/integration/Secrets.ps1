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
    Integration test: secrets at run time (SPECIFICATION.md 6.5) on Windows.
.DESCRIPTION
    Sets secrets with vigil secret, runs a job that receives them from
    Vigil's DPAPI store, a helper store and the environment, rotates them and
    sees the very next run use the new values with no restart, and checks the
    failure cases. The env: reference is set in the user's registry only, so
    the run proves it is read fresh rather than inherited. No value may ever
    appear in a log, state or spool file. The twin of secrets.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-sec.$PID"
$shell = (Get-Process -Id $PID).Path
$envName = "VIGIL_IT_REGION_$PID"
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

function Invoke-Vigil {
    param([string[]]$Arguments, [string]$InputText)
    $ErrorActionPreference = 'Continue'
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $out = $InputText | & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1
    }
    else { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1 }
    return @{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
}

# The value of metric $Name in job $Job's latest events.
function Get-Metric {
    param([string]$Job, [string]$Name)
    $f = Get-ChildItem -LiteralPath (Join-Path $root 'spool\incoming') -Filter "*-$Job-*.events" -ErrorAction SilentlyContinue |
        Sort-Object Name | Select-Object -Last 1
    if (-not $f) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($f.FullName)) {
        $m = [regex]::Match($l, "^[0-9]+ $Job\.$Name ([^ ]+) ")
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return ''
}

function Get-Reason { param([string]$Job) return Get-StateValue (Join-Path $root "state\jobs\$Job.state") 'reason' }

function Set-Expect {
    param([string]$Name, [string]$Value)
    [System.IO.File]::WriteAllText((Join-Path $root "expect\$Name"), $Value)
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$scripts = Join-Path $root 'scripts'
[void](New-Item -ItemType Directory -Force -Path (Join-Path $root 'config'), $scripts, (Join-Path $root 'expect'))

# The job reports, for each secret, whether it received exactly the value
# the test expects - never the value itself.
Set-Content -LiteralPath (Join-Path $scripts 'show.ps1') -Value @(
    'function Same($v, $f) { $e = [IO.File]::ReadAllText((Join-Path $env:IT_ROOT "expect\$f")); if ($v -ceq $e) { 1 } else { 0 } }',
    'Write-Output "metric pg_ok $(Same $env:PGPASSWORD pg)"',
    'Write-Output "metric api_ok $(Same $env:API_TOKEN api)"',
    'Write-Output "metric region_ok $(Same $env:REGION_KEY region)"')
# A helper store: prints the value of "api-token" from a file it can rotate.
# A batch file, which starts in milliseconds: the store timeout is short.
Set-Content -LiteralPath (Join-Path $scripts 'helper.cmd') -Value @(
    '@echo off',
    'if not "%1"=="get" exit /b 64',
    'if "%2"=="api-token" type "%~dp0..\helper-value" & exit /b 0',
    'if "%2"=="slow" ping -n 31 127.0.0.1 >nul & exit /b 0',
    'exit /b 2')

Set-Content -LiteralPath (Join-Path $root 'config\vigil.config') -Value @"
[runner.ps]
command = $shell
arg     = -NoProfile
arg     = -ExecutionPolicy
arg     = Bypass
arg     = -File

[runners]
.ps1 = ps

[secret_store.ext]
type    = helper
command = $scripts\helper.cmd
timeout = 2s

[job.show]
file        = scripts\show.ps1
run_every   = 1h
env         = IT_ROOT=$root
secret      = PGPASSWORD=secret:PGPASSWORD
secret      = API_TOKEN=store:ext/api-token
secret      = REGION_KEY=env:$envName
require_env = PGPASSWORD

[job.missing_secret]
file      = scripts\show.ps1
run_every = 1h
secret    = X=secret:NO_SUCH_SECRET

[job.helper_fails]
file      = scripts\show.ps1
run_every = 1h
secret    = X=store:ext/unknown

[job.helper_slow]
file      = scripts\show.ps1
run_every = 1h
secret    = X=store:ext/slow
"@

try {
    # 1. Set secrets; the store is encrypted and owner-only; list shows
    #    names, never values.
    $r = Invoke-Vigil @('secret', 'set', 'PGPASSWORD', '--stdin') "first pg value"
    Test-Equal 'secret set' '0' "$($r.Code)"
    # An empty value is a pipe that failed, not a secret: refused, and the
    # one stored is kept (the runs below still get it).
    $r = Invoke-Vigil @('secret', 'set', 'PGPASSWORD', '--stdin') ''
    Test-Equal 'an empty value is refused, and it is said' '1|True' "$($r.Code)|$($r.Output.Contains('the value for PGPASSWORD is empty: nothing was stored'))"
    Set-Expect pg 'first pg value'
    [System.IO.File]::WriteAllText((Join-Path $root 'helper-value'), "api-1 $PID")
    Set-Expect api "api-1 $PID"
    Set-Expect region 'eu-west'
    $stored = [System.IO.File]::ReadAllText((Join-Path $root 'config\secrets\PGPASSWORD'))
    Test-Equal 'secret file is encrypted' 'False' "$($stored.Contains('first pg value'))"
    $acl = Get-Acl -LiteralPath (Join-Path $root 'config\secrets')
    Test-Equal 'store folder inherits no access' 'True' "$($acl.AreAccessRulesProtected)"
    Test-Equal 'store folder grants only this account' "$([Security.Principal.WindowsIdentity]::GetCurrent().Name)" `
        (($acl.Access | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) -join ',')
    $list = (Invoke-Vigil @('secret', 'list')).Output
    Test-Equal 'list shows the name' 'True' "$($list -cmatch '(?m)^PGPASSWORD ')"
    Test-Equal 'list never shows the value' 'False' "$($list.Contains('first pg value'))"

    # 2. A run receives all three, each exactly. The env: variable is only in
    #    the user's registry, set after this process started.
    [Environment]::SetEnvironmentVariable($envName, 'eu-west', 'User')
    $r = Invoke-Vigil @('run', 'show')
    Test-Equal 'run with secrets succeeds' '0' "$($r.Code)"
    Test-Equal 'secret: delivered exactly' '1' (Get-Metric show pg_ok)
    Test-Equal 'store: (helper) delivered exactly' '1' (Get-Metric show api_ok)
    Test-Equal 'env: read fresh from the registry' '1' (Get-Metric show region_ok)

    # 3. Rotate all three: the very next run uses the new values.
    $r = Invoke-Vigil @('secret', 'set', 'PGPASSWORD', '--stdin') 'second, longer pg value'
    # Once the store exists, setting again says only that (48: Set-Acl printed an error).
    Test-Equal 'a second set says nothing else' 'PGPASSWORD set; runs started from now on use it' $r.Output.Trim()
    Set-Expect pg 'second, longer pg value'
    [System.IO.File]::WriteAllText((Join-Path $root 'helper-value'), "api-2 $PID")
    Set-Expect api "api-2 $PID"
    [Environment]::SetEnvironmentVariable($envName, 'eu-north', 'User')
    Set-Expect region 'eu-north'
    [void](Invoke-Vigil @('run', 'show'))
    Test-Equal 'rotated secret: used by the next run' '1' (Get-Metric show pg_ok)
    Test-Equal 'rotated store: secret used by the next run' '1' (Get-Metric show api_ok)
    Test-Equal 'rotated env: used by the next run, no restart' '1' (Get-Metric show region_ok)

    # 4. Failures fail the run before it starts, naming the reference only.
    [void](Invoke-Vigil @('run', 'missing_secret'))
    Test-Equal 'missing secret fails the run' 'failed' (Get-StateValue (Join-Path $root 'state\jobs\missing_secret.state') 'status')
    Test-Equal 'missing secret reason' "secret secret:NO_SUCH_SECRET unavailable: not found in Vigil's secret store (vigil secret set NO_SUCH_SECRET)" (Get-Reason missing_secret)
    [void](Invoke-Vigil @('run', 'helper_fails'))
    Test-Equal 'failing helper reason' 'secret store:ext/unknown unavailable: the helper failed (exit code 2)' (Get-Reason helper_fails)
    [void](Invoke-Vigil @('run', 'helper_slow'))
    Test-Equal 'slow helper stopped at its timeout' 'secret store:ext/slow unavailable: the helper was stopped after 2s' (Get-Reason helper_slow)
    [Environment]::SetEnvironmentVariable($envName, [NullString]::Value, 'User')
    [void](Invoke-Vigil @('run', 'show'))
    Test-Equal 'unset env: reference reason' "secret env:$envName unavailable: not set in the environment" (Get-Reason show)

    # 5. A secret this account cannot decrypt is refused, not used.
    [Environment]::SetEnvironmentVariable($envName, 'eu-north', 'User')
    $path = Join-Path $root 'config\secrets\PGPASSWORD'
    $good = [System.IO.File]::ReadAllText($path)
    [System.IO.File]::WriteAllText($path, '01000000d08c9ddf0115d1118c7a00c04fc297eb0100000000')
    [void](Invoke-Vigil @('run', 'show'))
    Test-Equal 'undecryptable secret: refused' 'secret secret:PGPASSWORD unavailable: cannot be decrypted by this account on this machine; set it again with vigil secret set as the service account (an elevated prompt for a system install)' (Get-Reason show)
    [System.IO.File]::WriteAllText($path, $good)

    # 5b. A logon without a password (an SSH key), where Windows refuses DPAPI:
    # stood in for by VIGIL_TEST_DPAPI_REFUSED (22.4.5). Both setting and
    # reading say why, rather than "Access is denied" or "set it again" (48).
    $dpapiWhy = 'Windows refuses its data protection to this logon, which has no password (an SSH key, or a task without a stored password): set and check secrets from a console or remote desktop session as this account, or use env: or store:'
    $env:VIGIL_TEST_DPAPI_REFUSED = '1'
    try {
        # Its stderr read raw: Windows PowerShell 5.1 would wrap it in its own
        # error formatting.
        $in = Join-Path $root 'dpapi.in'; $err = Join-Path $root 'dpapi.err'
        [System.IO.File]::WriteAllText($in, 'x')
        $p = Start-Process -FilePath $shell -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'secret', 'set', 'OTHER', '--stdin') -RedirectStandardInput $in -RedirectStandardError $err -RedirectStandardOutput (Join-Path $root 'dpapi.out') -NoNewWindow -Wait -PassThru
        Test-Equal 'no DPAPI: set refused' '1' "$($p.ExitCode)"
        Test-Equal 'no DPAPI: set says why' "vigil: $dpapiWhy" ([System.IO.File]::ReadAllText($err).Trim())
        Test-Equal 'no DPAPI: nothing stored' 'False' "$([System.IO.File]::Exists((Join-Path $root 'config\secrets\OTHER')))"
        [void](Invoke-Vigil @('run', 'show'))
        Test-Equal 'no DPAPI: reading says why' "secret secret:PGPASSWORD unavailable: $dpapiWhy" (Get-Reason show)
    }
    finally { Remove-Item Env:\VIGIL_TEST_DPAPI_REFUSED }

    # 5c. Windows PowerShell started with PowerShell 7's module folders ahead
    # of its own, as a terminal, an editor or Git Bash started by PowerShell 7
    # starts it: it would load PowerShell 7's Microsoft.PowerShell.Security,
    # which it cannot, and every secret would fail (62). Vigil drops those
    # folders, as PowerShell 7 does when it starts Windows PowerShell itself.
    # Started by .NET, not by this shell: PowerShell 7 would clean the path.
    $pwshCmd = @(Get-Command pwsh.exe -CommandType Application -ErrorAction SilentlyContinue)
    if ($pwshCmd.Count -eq 0) { Write-Host 'SKIP PowerShell 7 module folders: pwsh is not installed' }
    else {
        $ps7Modules = Join-Path (Split-Path -Parent $pwshCmd[0].Source) 'Modules'
        function Invoke-Vigil51 {
            param([string]$Arguments, [string]$InputText)
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$vigil`" -Root `"$root`" $Arguments"
            $psi.UseShellExecute = $false
            $psi.RedirectStandardInput = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.EnvironmentVariables['PSModulePath'] = "$ps7Modules;$env:PSModulePath"
            $p = [System.Diagnostics.Process]::Start($psi)
            $o = $p.StandardOutput.ReadToEndAsync()
            $e = $p.StandardError.ReadToEndAsync()
            if ($InputText) { $p.StandardInput.Write($InputText) }
            $p.StandardInput.Close()
            $p.WaitForExit()
            return @{ Code = $p.ExitCode; Output = "$($o.Result)$($e.Result)" }
        }
        $r = Invoke-Vigil51 'secret set PS7PATHS --stdin' 'from Windows PowerShell'
        Test-Equal 'PowerShell 7 module folders: secret set works' '0' "$($r.Code)"
        if ($r.Code -ne 0) { Write-Host "        $($r.Output.Trim())" }
        Test-Equal 'PowerShell 7 module folders: the secret is stored' 'True' "$([System.IO.File]::Exists((Join-Path $root 'config\secrets\PS7PATHS')))"
        # The step before left this job failed: succeeded is this run's.
        $r = Invoke-Vigil51 'run show'
        Test-Equal 'PowerShell 7 module folders: a run reads its secrets' 'succeeded' (Get-StateValue (Join-Path $root 'state\jobs\show.state') 'status')
        if ($r.Code -ne 0) { Write-Host "        $($r.Output.Trim())" }
        [void](Invoke-Vigil @('secret', 'delete', 'PS7PATHS'))
    }

    # 6. delete removes it.
    [void](Invoke-Vigil @('secret', 'delete', 'PGPASSWORD'))
    Test-Equal 'delete' 'False' "$((Invoke-Vigil @('secret', 'list')).Output -cmatch '(?m)^PGPASSWORD ')"

    # 7. A system install (42): its root SYSTEM's and Administrators' only, as
    # service install --system leaves it. A secret set from an elevated prompt
    # is the machine's, and the service, as SYSTEM, reads it: a run started
    # by a scheduled task as SYSTEM, as the service would start it.
    $admin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $admin) { Write-Host 'SKIP system install: needs an elevated prompt' }
    else {
        $sys = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-sec-sys.$PID"
        $sysValue = "system value $PID"
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $sys 'config'), (Join-Path $sys 'scripts'))
        Set-Content -LiteralPath (Join-Path $sys 'scripts\pg.ps1') -Value @(
            '$e = [IO.File]::ReadAllText((Join-Path $env:IT_ROOT "expect"))',
            'Write-Output "metric pg_ok $(if ($env:PGPASSWORD -ceq $e) { 1 } else { 0 })"',
            'Write-Output "metric as_system $(if ([Security.Principal.WindowsIdentity]::GetCurrent().User.Value -ceq ''S-1-5-18'') { 1 } else { 0 })"')
        [System.IO.File]::WriteAllText((Join-Path $sys 'expect'), $sysValue)
        Set-Content -LiteralPath (Join-Path $sys 'config\vigil.config') -Value @"
[runner.ps]
command = $shell
arg     = -NoProfile
arg     = -ExecutionPolicy
arg     = Bypass
arg     = -File

[runners]
.ps1 = ps

[job.pg]
file      = scripts\pg.ps1
run_every = 1h
env       = IT_ROOT=$sys
secret    = PGPASSWORD=secret:PGPASSWORD
"@
        $acl = New-Object System.Security.AccessControl.DirectorySecurity
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($sid in @('S-1-5-18', 'S-1-5-32-544')) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        (New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
        }
        Set-Acl -LiteralPath $sys -AclObject $acl
        $task = "VigilSecretsTest$PID"
        try {
            $out = $sysValue | & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $sys secret set PGPASSWORD --stdin 2>&1
            Test-Equal 'system: secret set' '0' "$LASTEXITCODE"
            Test-Equal 'system: encrypted for the machine' 'True' "$([System.IO.File]::ReadAllText((Join-Path $sys 'config\secrets\PGPASSWORD')).StartsWith('machine:'))"
            $sacl = Get-Acl -LiteralPath (Join-Path $sys 'config\secrets')
            $who = @($sacl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value } | Sort-Object -Unique) -join ','
            Test-Equal 'system: the store is SYSTEM''s and Administrators'' only' 'True,S-1-5-18,S-1-5-32-544' "$($sacl.AreAccessRulesProtected),$who"

            # The run, as SYSTEM.
            $action = New-ScheduledTaskAction -Execute $shell -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$vigil`" -Root `"$sys`" run pg"
            $principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
            [void](Register-ScheduledTask -TaskName $task -Action $action -Principal $principal -Force)
            Start-ScheduledTask -TaskName $task
            $deadline = (Get-Date).AddSeconds(120)
            do { Start-Sleep -Milliseconds 500 } while ((Get-ScheduledTask -TaskName $task).State -ne 'Ready' -and (Get-Date) -lt $deadline)
            Start-Sleep -Milliseconds 500
            $events = Get-ChildItem -LiteralPath (Join-Path $sys 'spool\incoming') -Filter '*-pg-*.events' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
            $got = @{}
            if ($events) { foreach ($l in [System.IO.File]::ReadAllLines($events.FullName)) { if ($l -cmatch '^[0-9]+ pg\.(pg_ok|as_system) ([^ ]+) ') { $got[$Matches[1]] = $Matches[2] } } }
            Test-Equal 'system: the run was SYSTEM''s' '1' "$($got['as_system'])"
            Test-Equal 'system: SYSTEM read the secret exactly' '1' "$($got['pg_ok'])"
            if ($got['pg_ok'] -ne '1') { Write-Host "        reason: $(Get-StateValue (Join-Path $sys 'state\jobs\pg.state') 'reason')" }
            $leak = @(Get-ChildItem -LiteralPath $sys -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'expect' -and [System.IO.File]::ReadAllText($_.FullName).Contains($sysValue) })
            Test-Equal 'system: no value in any file but the test''s own' '' (($leak | ForEach-Object { $_.FullName }) -join ' ')
        }
        finally {
            Unregister-ScheduledTask -TaskName $task -Confirm:$false -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $sys -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # No value ever reached a log, state or spool file.
    $leaks = @(foreach ($d in @('logs', 'state', 'spool')) {
            Get-ChildItem -LiteralPath (Join-Path $root $d) -Recurse -File -ErrorAction SilentlyContinue | Where-Object {
                $t = [System.IO.File]::ReadAllText($_.FullName)
                $t.Contains('first pg value') -or $t.Contains('second, longer pg value') -or $t.Contains("api-1 $PID") -or $t.Contains("api-2 $PID")
            } | ForEach-Object { $_.FullName }
        })
    Test-Equal 'no value in any log, state or spool file' '' ($leaks -join ' ')
}
finally {
    [Environment]::SetEnvironmentVariable($envName, [NullString]::Value, 'User')
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$script:pass passed, $script:fail failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
