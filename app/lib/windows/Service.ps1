# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.
#
# Service.ps1 - registering the supervisor with Windows (SPECIFICATION.md 18).
#
# System mode (admin): an NSSM service named Vigil, running as LocalSystem.
# User mode (no admin): a per-user Run entry starting the supervisor hidden
# at logon; no automatic restart (18.1).
#
#   Install-VigilService -Root -App -Mode -HostName -Start
#   Remove-VigilService -Root
#   Invoke-VigilServiceControl -Root -Action start|stop|restart
#   Get-VigilServiceStatus -Root
#
# The host is a choice, never assumed: powershell (Windows PowerShell 5.1,
# the default) or pwsh (PowerShell 7). The supervisor starts its workers
# with its own host, so the choice covers them too.
#
# NSSM is told how to run the supervisor through its registry parameters,
# written here directly, so no path is ever quoted through its command
# line. Stopping the service stops only the supervisor (18.3):
# AppKillProcessTree = 0.

$Script:VigilServiceName = 'Vigil'
$Script:VigilServiceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\Vigil'
$Script:VigilRunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'

# Starts or stops the service and waits for it, at most 60 seconds: a
# service that does not get there is reported, never waited on forever.
function Set-VigilServiceState {
    param([string]$Want)
    $sc = Get-Service -Name $Script:VigilServiceName -ErrorAction Stop
    if ($sc.Status -eq $Want) { return }
    if ($Want -ceq 'Running') { $sc.Start() } else { $sc.Stop() }
    try { $sc.WaitForStatus($Want, [TimeSpan]::FromSeconds(60)) }
    catch { throw "the Vigil service did not reach $Want within 60s (it is $($sc.Status)); see logs\supervisor\service.log" }
}

function Test-VigilAdmin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# The full path of the host executable, or throws.
function Get-VigilHostPath {
    param([string]$HostName)
    switch ($HostName) {
        'powershell' {
            $p = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            if (-not [System.IO.File]::Exists($p)) { throw "Windows PowerShell 5.1 was not found at $p; use --host pwsh" }
            return $p
        }
        'pwsh' {
            $c = @(Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)
            if ($c.Count -eq 0) { throw 'PowerShell 7 (pwsh) is not installed, or not on the PATH; install it, or use --host powershell' }
            return $c[0].Source
        }
        default { throw "unknown host '$HostName': use powershell or pwsh" }
    }
}

# The supervisor's command line, after the host.
function Get-VigilSupervisorArgs {
    param([string]$Root, [string]$App, [switch]$Hidden)
    $a = @('-NoProfile', '-NonInteractive')
    if ($Hidden) { $a += @('-WindowStyle', 'Hidden') }
    $a += @('-ExecutionPolicy', 'Bypass', '-File', (Join-Path $App 'vigil.ps1'), '-Root', $Root, 'supervise')
    return ($a | ForEach-Object { ConvertTo-VigilQuotedArg -Arg $_ -Always $false }) -join ' '
}

# Which registration belongs to this root: 'system', 'user' or ''. Other
# is set to a description of a registration that belongs to another root.
function Find-VigilService {
    param([string]$Root)
    $r = @{ Mode = ''; Other = '' }
    $svc = Get-ItemProperty -LiteralPath "$Script:VigilServiceKey\Parameters" -ErrorAction SilentlyContinue
    if ($svc) {
        if ([string]$svc.AppDirectory -ieq $Root) { $r.Mode = 'system'; return $r }
        $r.Other = "the Vigil service for $($svc.AppDirectory)"
    }
    $run = Get-ItemProperty -LiteralPath $Script:VigilRunKey -Name 'Vigil' -ErrorAction SilentlyContinue
    if ($run) {
        if (([string]$run.Vigil).Contains((ConvertTo-VigilQuotedArg -Arg $Root -Always $false) + ' supervise')) { $r.Mode = 'user'; return $r }
        if (-not $r.Other) { $r.Other = 'the Vigil Run entry of another install' }
    }
    return $r
}

# The live supervisor of this root, proven: it holds supervisor.lock, the
# lock names its pid, and that process runs vigil.ps1 supervise for this
# root. $null when there is none.
function Get-VigilSupervisorProcess {
    param([string]$Root)
    $ctx = Get-VigilWorkerContext -Root $Root -Job 'vigil_sender'
    $state = if ($ctx.Error) { Join-Path $Root 'state' } else { $ctx.State }
    $lock = Join-Path $state 'supervisor.lock'
    if (-not [System.IO.File]::Exists($lock)) { return $null }
    try {
        $f = [System.IO.File]::Open($lock, 'Open', 'ReadWrite', 'None')
        $f.Dispose()
        return $null
    }
    catch { }
    try {
        $fs = [System.IO.File]::Open($lock, 'Open', 'Read', 'ReadWrite')
        try { $text = (New-Object System.IO.StreamReader($fs)).ReadToEnd() } finally { $fs.Dispose() }
    }
    catch { return $null }
    if ($text -notmatch 'pid = (\d+)') { return $null }
    try { $p = Get-VigilProcessInfo ([int]$Matches[1]) } catch { return $null }
    if (-not $p) { return $null }
    $cl = [string]$p.CommandLine
    if ($cl.IndexOf('vigil.ps1', [System.StringComparison]::OrdinalIgnoreCase) -lt 0 -or
        -not $cl.EndsWith((ConvertTo-VigilQuotedArg -Arg $Root -Always $false) + ' supervise', [System.StringComparison]::OrdinalIgnoreCase)) { return $null }
    return $p
}

# Whether a SID may own a system root: SYSTEM, Administrators,
# TrustedInstaller, the account running this, or a member of the local
# Administrators group. An owner can always rewrite an ACL, so anyone else
# owning the root could change what the service runs as SYSTEM (backlog 54).
function Test-VigilTrustedOwner {
    param([System.Security.Principal.SecurityIdentifier]$Sid)
    $trusted = @('S-1-5-18', 'S-1-5-32-544', 'S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464',
        [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    if ($trusted -contains $Sid.Value) { return $true }
    try {
        $name = (New-Object System.Security.Principal.SecurityIdentifier 'S-1-5-32-544').Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
        $group = [ADSI]"WinNT://./$name,group"
        foreach ($m in @($group.psbase.Invoke('Members'))) {
            $bytes = [byte[]]$m.GetType().InvokeMember('objectSid', 'GetProperty', $null, $m, $null)
            if ((New-Object System.Security.Principal.SecurityIdentifier($bytes, 0)).Value -ceq $Sid.Value) { return $true }
        }
    }
    catch { }
    return $false
}

# Only SYSTEM and Administrators may change the root (17); the service runs
# as LocalSystem. Its owner must be one Vigil can trust, or nothing is
# changed. Read-only entries on the root itself (the -UpdateBy account's)
# are kept, and nothing that could write; entries set on purpose below the
# root, such as the secret store's owner-only ACL, are kept.
function Set-VigilRootAcl {
    param([string]$Root)
    # A root whose ACL even an administrator may not read was not made by
    # Vigil: the same answer as a stranger's.
    try { $current = Get-Acl -LiteralPath $Root -ErrorAction Stop }
    catch [System.UnauthorizedAccessException] { throw "cannot read the permissions of ${Root}: it was not made by an administrator. Remove it, unless you know who made it and what is in it" }
    catch { throw "cannot read the permissions of ${Root}: $($_.Exception.Message)" }
    $owner = $current.GetOwner([System.Security.Principal.SecurityIdentifier])
    if (-not (Test-VigilTrustedOwner $owner)) {
        $who = $owner.Value
        try { $who = $owner.Translate([System.Security.Principal.NTAccount]).Value } catch { }
        throw "$Root is owned by $who, not by SYSTEM or an administrator: whoever owns it can change what Vigil runs as SYSTEM. Remove it, unless you know who made it and what is in it; then make Administrators its owner (icacls `"$Root`" /setowner *S-1-5-32-544 /T /C, elevated) and run this again"
    }
    $admins = @('S-1-5-18', 'S-1-5-32-544')
    $acl = New-Object System.Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in $admins) {
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    (New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    $readOnly = [int][System.Security.AccessControl.FileSystemRights]'ReadAndExecute, Synchronize'
    foreach ($r in $current.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier])) {
        if ($r.AccessControlType -ne 'Allow' -or $admins -contains $r.IdentityReference.Value) { continue }
        if (([int]$r.FileSystemRights -band -bnot $readOnly) -eq 0) { $acl.AddAccessRule($r) }
    }
    Set-Acl -LiteralPath $Root -AclObject $acl
}

# install -UpdateBy (18.7): a scheduled task, running as SYSTEM, that one
# account or group may start and nothing more. It always runs the same
# command, so nobody can choose a version. That account gets read access to
# app\, to run vigil at all, and to update\, where the task writes its output.
function Install-VigilUpdateTask {
    param([string]$Root, [string]$App, [string]$Who)
    if (-not (Test-VigilAdmin)) { throw '-UpdateBy needs an elevated (administrator) prompt' }
    if ($Root.Contains('"')) { throw "the install root $Root may not contain a double quote" }
    $sid = (New-Object Security.Principal.NTAccount($Who)).Translate([Security.Principal.SecurityIdentifier])
    $exe = Get-VigilHostPath -HostName 'powershell'

    # SYSTEM runs what is here on an ordinary account's request, so nobody
    # else may change it, with or without a service.
    $update = Join-Path $Root 'update'
    [void](New-Item -ItemType Directory -Force -Path $update)
    Set-VigilRootAcl -Root $Root
    foreach ($p in @(@($Root, 'None'), @((Join-Path $Root 'app'), 'ContainerInherit, ObjectInherit'), @($update, 'ContainerInherit, ObjectInherit'))) {
        $acl = Get-Acl -LiteralPath $p[0]
        if ($p[1] -cne 'None') {
            foreach ($r in @($acl.Access | Where-Object { -not $_.IsInherited })) { [void]$acl.RemoveAccessRuleSpecific($r) }
        }
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'ReadAndExecute', $p[1], 'None', 'Allow')))
        Set-Acl -LiteralPath $p[0] -AclObject $acl
    }

    $s = New-Object -ComObject Schedule.Service
    $s.Connect()
    $def = $s.NewTask(0)
    $def.RegistrationInfo.Description = 'Updates Vigil to the latest release, when asked by vigil self update'
    $def.Settings.MultipleInstances = 2
    $def.Settings.ExecutionTimeLimit = 'PT15M'
    $def.Settings.DisallowStartIfOnBatteries = $false
    $def.Settings.StopIfGoingOnBatteries = $false
    $a = $def.Actions.Create(0)
    $a.Path = $exe
    $argv = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $App 'vigil.ps1'), '-Root', $Root, 'self', 'update', '--task')
    $a.Arguments = ($argv | ForEach-Object { ConvertTo-VigilQuotedArg -Arg $_ -Always $false }) -join ' '
    $a.WorkingDirectory = $env:SystemRoot
    $t = $s.GetFolder('\').RegisterTaskDefinition($Script:VigilUpdateTask, $def, 6, 'SYSTEM', $null, 5)
    $t.SetSecurityDescriptor("D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FRFX;;;$($sid.Value))", 0)
    Write-Output "$Who can now run: vigil self update"
}

# The task, if it is this root's.
function Remove-VigilUpdateTask {
    param([string]$Root)
    if (-not (Get-VigilUpdateTask -Root $Root)) { return }
    $s = New-Object -ComObject Schedule.Service
    $s.Connect()
    $s.GetFolder('\').DeleteTask($Script:VigilUpdateTask, 0)
}

function Install-VigilService {
    param([string]$Root, [string]$App, [string]$Mode, [string]$HostName, [bool]$Start)
    # A package that runs the service itself says how in PACKAGED (18.6).
    $pkg = Get-VigilPackaged -App $App
    if ($pkg -and $pkg.Service) { throw "Vigil was installed by $($pkg.Manager), which runs its service: $($pkg.Service)" }
    $admin = Test-VigilAdmin
    if (-not $Mode) { $Mode = if ($admin) { 'system' } else { 'user' } }
    if ($Mode -ceq 'system' -and -not $admin) { throw 'system mode needs an elevated (administrator) prompt; or use --user' }
    if ($Root.Contains('"')) { throw "the install root $Root may not contain a double quote" }
    $exe = Get-VigilHostPath -HostName $HostName

    $found = Find-VigilService -Root $Root
    if ($found.Mode -and $found.Mode -cne $Mode) { throw "this root is already registered in $($found.Mode) mode: run vigil service remove first" }
    if (-not $found.Mode -and $found.Other -and
        (($Mode -ceq 'system' -and $found.Other.StartsWith('the Vigil service')) -or ($Mode -ceq 'user' -and $found.Other.StartsWith('the Vigil Run')))) {
        throw "$($found.Other) is registered: remove that one first"
    }

    foreach ($d in @('config', 'scripts', 'state', 'spool', 'logs', 'logs\supervisor', 'cache', 'metrics')) {
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $Root $d))
    }

    # Nothing is registered unless pre-flight passes (18.7).
    Write-Output 'pre-flight checks:'
    $r = Invoke-VigilPrecheck -Root $Root -Job ''
    foreach ($l in $r.Lines) { Write-Output $l }
    if ($r.Code -ne 0) { throw 'pre-flight checks failed; the service was not registered' }

    $cl = Get-VigilSupervisorArgs -Root $Root -App $App -Hidden:($Mode -ceq 'user')
    if ($Mode -ceq 'system') {
        $arch = if ([Environment]::Is64BitOperatingSystem) { 'win64' } else { 'win32' }
        $nssm = Join-Path (Split-Path -Parent $App) "vendor\nssm\$arch\nssm.exe"
        if (-not [System.IO.File]::Exists($nssm)) { throw "NSSM was not found at $nssm" }
        Set-VigilRootAcl -Root $Root
        $svc = Get-Service -Name $Script:VigilServiceName -ErrorAction SilentlyContinue
        if ($svc) {
            if ($svc.Status -ne 'Stopped') { Set-VigilServiceState 'Stopped' }
            Set-ItemProperty -LiteralPath $Script:VigilServiceKey -Name 'ImagePath' -Value "`"$nssm`""
        }
        else {
            [void](New-Service -Name $Script:VigilServiceName -BinaryPathName "`"$nssm`"" -DisplayName 'Vigil' -StartupType Automatic `
                    -Description 'Vigil job scheduler and supervisor' -ErrorAction Stop)
        }
        $k = "$Script:VigilServiceKey\Parameters"
        [void](New-Item -Path $k -Force)
        $log = Join-Path $Root 'logs\supervisor\service.log'
        foreach ($v in @(
                @('Application', $exe, 'ExpandString'), @('AppParameters', $cl, 'ExpandString'), @('AppDirectory', $Root, 'ExpandString'),
                @('AppStdout', $log, 'ExpandString'), @('AppStderr', $log, 'ExpandString'),
                # Append (OPEN_ALWAYS); rotated when the service starts, once over
                # 10 MB. Never online: NSSM would then read the output through a
                # pipe and, on stop, wait for it to close - which the workers,
                # holding it open, never do.
                @('AppStdoutCreationDisposition', 4, 'DWord'), @('AppStderrCreationDisposition', 4, 'DWord'),
                @('AppRotateFiles', 1, 'DWord'), @('AppRotateOnline', 0, 'DWord'), @('AppRotateBytes', 10485760, 'DWord'),
                # Restart on failure, throttled (18.4).
                @('AppThrottle', 10000, 'DWord'), @('AppRestartDelay', 10000, 'DWord'),
                # Graceful stop: Ctrl+C, up to 15s to finish the tick.
                @('AppStopMethodSkip', 0, 'DWord'), @('AppStopMethodConsole', 15000, 'DWord'),
                # Stop only the supervisor; workers survive (18.3).
                @('AppKillProcessTree', 0, 'DWord'))) {
            New-ItemProperty -Path $k -Name $v[0] -Value $v[1] -PropertyType $v[2] -Force | Out-Null
        }
        [void](New-Item -Path "$k\AppExit" -Force)
        Set-ItemProperty -LiteralPath "$k\AppExit" -Name '(Default)' -Value 'Restart'
        Write-Output "registered the Vigil service (NSSM, LocalSystem, $exe)"
        if ($Start) {
            Set-VigilServiceState 'Running'
            Write-Output 'started vigil'
        }
    }
    else {
        # A new profile may not have the key yet.
        if (-not (Test-Path -LiteralPath $Script:VigilRunKey)) { [void](New-Item -Path $Script:VigilRunKey -ErrorAction Stop) }
        New-ItemProperty -Path $Script:VigilRunKey -Name 'Vigil' -Value "$(ConvertTo-VigilQuotedArg -Arg $exe -Always $true) $cl" -PropertyType String -Force -ErrorAction Stop | Out-Null
        Write-Output "registered the Vigil Run entry ($exe)"
        if ($Start) {
            Invoke-VigilServiceControl -Root $Root -Action 'restart'
        }
        Write-Output 'note: user mode starts Vigil at logon and does not restart it if it stops; an administrator install (--system) does'
    }
}

function Remove-VigilService {
    param([string]$Root)
    $found = Find-VigilService -Root $Root
    switch ($found.Mode) {
        'system' {
            if (-not (Test-VigilAdmin)) { throw 'the service is registered in system mode: run it from an elevated prompt' }
            $svc = Get-Service -Name $Script:VigilServiceName -ErrorAction SilentlyContinue
            if ($svc -and $svc.Status -ne 'Stopped') { Set-VigilServiceState 'Stopped' }
            $out = & sc.exe delete $Script:VigilServiceName 2>&1
            if ($LASTEXITCODE -ne 0) { throw "sc.exe delete Vigil failed: $out" }
            Write-Output 'removed the Vigil service; running workers continue'
        }
        'user' {
            $p = Get-VigilSupervisorProcess -Root $Root
            if ($p) { Stop-VigilUserSupervisor -Root $Root -Process $p }
            Remove-ItemProperty -LiteralPath $Script:VigilRunKey -Name 'Vigil'
            Write-Output 'removed the Vigil Run entry; running workers continue'
        }
        default { Write-Output "vigil is not registered as a service for $Root; nothing to do" }
    }
}

# Stops the user-mode supervisor $Process, proven by Get-VigilSupervisorProcess,
# and returns once it no longer counts as the supervisor. A killed process
# can be gone from the process list while its handles, the lock among them,
# are still being closed, and WMI can still list it: until then it would
# pass for a live supervisor, and a restart would start nothing (backlog
# 59). Its workers are separate processes and carry on (18.3).
function Stop-VigilUserSupervisor {
    param([string]$Root, $Process)
    Stop-Process -Id $Process.ProcessId -Force -ErrorAction SilentlyContinue
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (($q = Get-VigilSupervisorProcess -Root $Root) -and $q.ProcessId -eq $Process.ProcessId) {
        if ([DateTime]::UtcNow -gt $deadline) { throw "the supervisor (pid $($Process.ProcessId)) did not stop within 30s" }
        Start-Sleep -Milliseconds 100
    }
}

function Invoke-VigilServiceControl {
    param([string]$Root, [string]$Action)
    $found = Find-VigilService -Root $Root
    if (-not $found.Mode) { throw "vigil is not registered as a service for ${Root}: run vigil service install" }
    if ($found.Mode -ceq 'system') {
        if (-not (Test-VigilAdmin)) { throw 'the service runs in system mode: run it from an elevated prompt' }
        switch ($Action) {
            'start' { Set-VigilServiceState 'Running' }
            'stop' { Set-VigilServiceState 'Stopped' }
            'restart' { Set-VigilServiceState 'Stopped'; Set-VigilServiceState 'Running' }
        }
    }
    else {
        if ($Action -cne 'start') {
            # Stopping the proven supervisor process only; its workers are
            # separate processes and carry on (18.3).
            $p = Get-VigilSupervisorProcess -Root $Root
            # A restart of nothing is a start, and says so.
            if (-not $p -and $Action -ceq 'restart') { $Action = 'start' }
            if ($p) { Stop-VigilUserSupervisor -Root $Root -Process $p }
        }
        if ($Action -cne 'stop' -and -not (Get-VigilSupervisorProcess -Root $Root)) {
            # Started as logon would: detached from this process, holding
            # none of its handles, hidden, outliving this logon.
            $run = [string](Get-ItemProperty -LiteralPath $Script:VigilRunKey -Name 'Vigil').Vigil
            try { Start-VigilDetached -CommandLine $run -Directory $Root }
            catch { throw "could not start the supervisor ($($_.Exception.Message)); it starts at your next logon" }
            # Started once it holds the lock.
            $deadline = [DateTime]::UtcNow.AddSeconds(30)
            while (-not (Get-VigilSupervisorProcess -Root $Root)) {
                if ([DateTime]::UtcNow -gt $deadline) { throw 'the supervisor did not start within 30s; see logs\supervisor' }
                Start-Sleep -Milliseconds 250
            }
        }
    }
    switch ($Action) {
        'start' { Write-Output 'started vigil' }
        'stop' { Write-Output 'stopped vigil; running workers continue' }
        'restart' { Write-Output 'restarted vigil; running workers continue' }
    }
}

# The service's state, then jobs.log (13.2).
function Get-VigilServiceStatus {
    param([string]$Root)
    $found = Find-VigilService -Root $Root
    $state = 'not registered'
    if ($found.Mode -ceq 'system') {
        $svc = Get-Service -Name $Script:VigilServiceName -ErrorAction SilentlyContinue
        $state = if (-not $svc) { 'unknown' } elseif ($svc.Status -eq 'Running') { 'active' } elseif ($svc.Status -eq 'Stopped') { 'inactive' } else { ([string]$svc.Status).ToLowerInvariant() }
        $p = Get-VigilSupervisorProcess -Root $Root
        if ($state -ceq 'active' -and $p) { $state += ", pid $($p.ProcessId)" }
        $state += ' (NSSM, system mode)'
    }
    elseif ($found.Mode -ceq 'user') {
        $p = Get-VigilSupervisorProcess -Root $Root
        $state = if ($p) { "active, pid $($p.ProcessId)" } else { 'inactive' }
        $state += ' (Run entry, user mode)'
    }
    Write-Output "service: $state"
    $cfgFile = Join-Path $Root 'config\vigil.config'
    if ([System.IO.File]::Exists($cfgFile)) {
        $cp = ConvertFrom-VigilConfig -Path $cfgFile
        # The backends of the configuration in effect: the active one when it
        # is fetched (6.8, 16.5). Before the first fetch there is nothing to say.
        if ($cp.Errors.Count -eq 0 -and (Test-VigilFetchMode $cp)) {
            $sd = Get-VigilConfigValue $cp 'vigil' 'state_dir' 'state'
            if (-not [System.IO.Path]::IsPathRooted($sd)) { $sd = Join-Path $Root $sd }
            $act = Read-VigilActive -Root $Root -State $sd
            $cp = if ($act) { ConvertFrom-VigilConfig -Path $act.Config } else { $null }
        }
        if ($cp -and $cp.Errors.Count -eq 0 -and -not ($cp.Sections | Where-Object { $_.Name.StartsWith('backend.', [System.StringComparison]::Ordinal) })) {
            Write-Output 'metrics: no backend, so they go nowhere until you add one'
        }
    }
    $ctx = Get-VigilWorkerContext -Root $Root -Job 'vigil_sender'
    $logs = if ($ctx.Error) { Join-Path $Root 'logs' } else { $ctx.Logs }
    $jl = Join-Path $logs 'supervisor\jobs.log'
    # A system install's root is closed to all but SYSTEM and Administrators,
    # and .NET calls what it cannot see missing: never say "no jobs.log yet"
    # for that (backlog 40).
    $denied = Get-VigilUnreadable @($Root, $logs, (Join-Path $logs 'supervisor'), $jl)
    if ($denied) { throw "cannot read $denied from this account: run vigil status from an elevated prompt for a system install" }
    Write-Output ''
    if ([System.IO.File]::Exists($jl)) { foreach ($l in [System.IO.File]::ReadAllLines($jl)) { Write-Output $l } }
    else { Write-Output 'no jobs.log yet: the supervisor writes it every tick' }
}

# vigil status --watch (backlog 57): vigil status again every 2 seconds,
# until Ctrl+C. Each frame is made in full before it is shown, so the screen
# is never half drawn; at a console it is cleared first. The time is UTC, as
# on jobs.log's first line, which says when the supervisor last wrote it. A
# jobs.log this account cannot read throws, once, as for vigil status.
function Watch-VigilServiceStatus {
    param([string]$Root)
    $console = -not [Console]::IsOutputRedirected
    while ($true) {
        $frame = @(Get-VigilServiceStatus -Root $Root) -join [Environment]::NewLine
        if ($console) { [Console]::Clear() }
        [Console]::Out.Write("every 2 s, Ctrl+C to stop: $([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))$([Environment]::NewLine)$([Environment]::NewLine)$frame$([Environment]::NewLine)")
        Start-Sleep -Seconds 2
    }
}

# The first of these folders and files this account may not look into or
# read, or ''. Each folder is listed, from the top down, so that one inside a
# closed folder is not taken for missing.
function Get-VigilUnreadable {
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        try {
            if ([System.IO.Directory]::Exists($p)) { [void][System.IO.Directory]::GetFileSystemEntries($p) }
            elseif ([System.IO.File]::Exists($p)) { [System.IO.File]::OpenRead($p).Dispose() }
        }
        catch { return $p }
    }
    return ''
}

# A value from a state file, or ''.
function Read-VigilServiceStateValue {
    param([string]$Path, [string]$Key)
    if (-not [System.IO.File]::Exists($Path)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) {
        if ($l -cmatch "^$Key *=( (.*))?$") { return $Matches[2] }
    }
    return ''
}

# The runs in progress, proven to be this root's (11.5): for each token in
# locks\, the worker whose command line names the run and this root, and
# the job process whose PID, name and start time match the state file and
# whose parent is that worker. Proven and Unproven list process ids;
# Started gives, for each proven one, the start time it was proven with,
# which goes with the pid to whatever ends it (Stop-VigilProcessTree).
function Get-VigilServiceRuns {
    param([string]$Root, [string]$State)
    $r = @{ Proven = New-Object System.Collections.Generic.List[int]; Unproven = New-Object System.Collections.Generic.List[int]; Started = @{} }
    $locks = Join-Path $State 'locks'
    if (-not [System.IO.Directory]::Exists($locks)) { return $r }
    $rootArg = ConvertTo-VigilQuotedArg -Arg $Root -Always $false
    foreach ($t in [System.IO.Directory]::GetFiles($locks, '*.token')) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($t)
        $i = $base.LastIndexOf('.')
        if ($i -lt 1) { continue }
        $job = $base.Substring(0, $i)
        $rid = $base.Substring($i + 1)
        # A token with its mark beside it is a concluded run's (4.3, 11.4):
        # its worker and its job have gone, unless vigil resolve overtook a
        # worker that lives on, which is proven as any is. A process that
        # only has one of the run's recorded pids by now was never the
        # run's, and is not listed as one that cannot be proven.
        $marked = [System.IO.File]::Exists(($t -replace '\.token$', '.resolved'))
        $st = Join-Path $State "jobs\$job.state"
        if ((Read-VigilServiceStateValue $st 'run_id') -cne $rid) { continue }
        $wpid = Read-VigilServiceStateValue $st 'worker_pid'
        $jpid = Read-VigilServiceStateValue $st 'job_pid'
        # A number that is not one is damage: nothing of it is used (44).
        if ($wpid -and -not (Test-VigilNumber $wpid 9)) { $wpid = '' }
        if ($jpid -and -not (Test-VigilNumber $jpid 9)) { $jpid = '' }
        # A process that cannot be read is left out, as one that has gone.
        $w = if ($wpid) { try { Get-VigilProcessInfo ([int]$wpid) } catch { $null } }
        $wOk = $w -and ([string]$w.CommandLine).Contains("$rootArg worker $job --run-id $rid")
        # A start time that cannot be read leaves nothing to check the pid
        # against when it is ended: not proven.
        $wStart = if ($wOk) { try { ConvertTo-VigilEpoch $w.Created } catch { 0 } } else { 0 }
        if ($w) { if ($wOk -and $wStart -gt 0) { $r.Proven.Add([int]$wpid); $r.Started[[int]$wpid] = [long]$wStart } elseif (-not $marked) { $r.Unproven.Add([int]$wpid) } }
        if ($jpid) {
            $p = try { Get-VigilProcessInfo ([int]$jpid) } catch { $null }
            if ($p) {
                $name = Read-VigilServiceStateValue $st 'job_name'
                $start = Read-VigilServiceStateValue $st 'job_start'
                if (-not (Test-VigilNumber $start)) { $start = '' }
                # No start time recorded proves nothing (backlog 58): a pid and
                # a name alone could be another program by now.
                $ok = $wOk -and $name -and $p.Name -ieq $name -and $p.Parent -eq [int]$wpid -and
                    $start -and [Math]::Abs((ConvertTo-VigilEpoch $p.Created) - [long]$start) -le 1
                if ($ok) { $r.Proven.Add([int]$jpid); $r.Started[[int]$jpid] = [long]$start } elseif (-not $marked) { $r.Unproven.Add([int]$jpid) }
            }
        }
    }
    return $r
}

# vigil uninstall (18.8): the service, the proven workers, then the root (all
# of it, or all but config\, scripts\ and packs\), and the PATH entries.
function Invoke-VigilUninstall {
    param([string]$Root, [string]$App, [bool]$Yes, [bool]$Keep)
    if (-not [System.IO.File]::Exists((Join-Path $Root 'app\vigil.ps1')) -or $Root.Length -le 3) {
        throw "$Root does not look like a Vigil install root (no app\vigil.ps1); nothing removed"
    }
    $ctx = Get-VigilWorkerContext -Root $Root -Job 'vigil_sender'
    $state = if ($ctx.Error) { Join-Path $Root 'state' } else { $ctx.State }
    $runs = Get-VigilServiceRuns -Root $Root -State $state
    $found = Find-VigilService -Root $Root
    $appDir = Join-Path $Root 'app'
    # app\bin, or app\ where earlier versions put it.
    $ours = { param([string]$e) $e.TrimEnd('\') -ieq $appDir -or $e.TrimEnd('\') -ieq (Join-Path $appDir 'bin') }
    $paths = @(foreach ($scope in @('User', 'Machine')) {
            $v = [Environment]::GetEnvironmentVariable('Path', $scope)
            if ($v -and @($v.Split(';') | Where-Object { & $ours $_ }).Count -gt 0) { $scope }
        })
    $scripts = Join-Path $Root 'scripts'
    # Counted by its \\?\ path, as the fetcher lists a copy (Fetch.ps1): by
    # a plain one Windows PowerShell leaves out the scripts of a folder past
    # 260 characters, and says nothing (backlog 85).
    $n = if ([System.IO.Directory]::Exists($scripts)) { @([System.IO.Directory]::GetFiles((ConvertTo-VigilLongPath $scripts), '*', 'AllDirectories')).Count } else { 0 }

    Write-Output 'vigil uninstall will remove:'
    if ($found.Mode) { Write-Output "  the Vigil $(if ($found.Mode -ceq 'system') { 'service' } else { 'Run entry' }) ($($found.Mode) mode)" }
    if ($runs.Proven.Count -gt 0) { Write-Output "  running Vigil processes: $($runs.Proven -join ' ')" }
    # One is "1 script": it said "1 scripts" (backlog 86).
    $word = if ($n -eq 1) { 'script' } else { 'scripts' }
    if ($Keep) { Write-Output "  $Root, except config, scripts and packs ($n $word kept)" }
    else { Write-Output "  $Root, including config and scripts ($n $word)" }
    foreach ($s in $paths) { Write-Output "  $appDir from the $($s.ToLowerInvariant()) PATH" }
    if ($runs.Unproven.Count -gt 0) { Write-Output "and leave running, since they cannot be proven to be Vigil's: $($runs.Unproven -join ' ')" }
    if (-not $Yes) {
        if ([Console]::IsInputRedirected) { throw 'not a console: confirm with --yes' }
        $a = Read-Host -Prompt 'Remove? [y/N]'
        if ($a -notmatch '^(y|yes)$') { Write-Output 'nothing removed'; return 1 }
    }

    if ($found.Mode -ceq 'system' -and -not (Test-VigilAdmin)) { throw 'the service is registered in system mode: run it from an elevated prompt' }
    if ($found.Mode) { [void](Remove-VigilService -Root $Root) }
    # The task of install -UpdateBy, if it is this install's.
    try { Remove-VigilUpdateTask -Root $Root } catch { Write-Output "  left the $Script:VigilUpdateTask task: removing it needs an elevated prompt" }
    # Windows has no TERM for console programs: each proven tree ends at once.
    # Proven again, now: the list above was made before the question, and the
    # answer may have taken minutes. A pid on it may be another program's by
    # this time, and is not ended on the strength of what it was then (R-1).
    $runs = Get-VigilServiceRuns -Root $Root -State $state
    foreach ($p in $runs.Proven) {
        Stop-VigilProcessTree $p -Started $runs.Started[$p]
        if ($Script:VigilKillReport) { Write-Output "  process ${p}: $Script:VigilKillReport" }
    }
    foreach ($s in $paths) {
        if ($s -ceq 'Machine' -and -not (Test-VigilAdmin)) { Write-Output "  left $appDir in the machine PATH: removing it needs an elevated prompt"; continue }
        $v = [Environment]::GetEnvironmentVariable('Path', $s)
        [Environment]::SetEnvironmentVariable('Path', ((@($v.Split(';') | Where-Object { $_ -and -not (& $ours $_) })) -join ';'), $s)
    }

    # Everything but what is kept; files still held (a process just ended,
    # or this command itself) are retried, then left to a detached cleanup.
    # A tree in the cache can be deeper than a plain path reaches (16.5):
    # Windows PowerShell's Remove-Item removes nothing past 260 characters,
    # and what it leaves of a directory goes by Remove-VigilTree.
    $targets = @(Get-ChildItem -LiteralPath $Root -Force | Where-Object { -not ($Keep -and ($_.Name -ieq 'config' -or $_.Name -ieq 'scripts' -or $_.Name -ieq 'packs')) })
    $left = $targets
    for ($i = 0; $i -lt 10 -and $left.Count -gt 0; $i++) {
        foreach ($t in $left) {
            Remove-Item -LiteralPath $t.FullName -Recurse -Force -ErrorAction SilentlyContinue
            try { Remove-VigilTree $t.FullName } catch { }
        }
        $left = @($targets | Where-Object { Test-Path -LiteralPath $_.FullName })
        if ($left.Count -gt 0) { Start-Sleep -Milliseconds 500 }
    }
    if (-not $Keep -and $left.Count -eq 0) { Remove-Item -LiteralPath $Root -Recurse -Force -ErrorAction SilentlyContinue }
    if ((-not $Keep -and (Test-Path -LiteralPath $Root)) -or $left.Count -gt 0) {
        # This command runs from app\, so app\ may only go once it exits: a
        # short-lived detached cmd.exe finishes the job. It is given \\?\
        # paths: by a plain one rmdir gives up on a tree as deep as a link
        # that loops leaves in the cache.
        $what = if ($Keep) { ($left | ForEach-Object { $p = ConvertTo-VigilLongPath $_.FullName; "rmdir /s /q `"$p`" 2>nul & del /f /q `"$p`" 2>nul" }) -join ' & ' } else { "rmdir /s /q `"$(ConvertTo-VigilLongPath $Root)`"" }
        $cl = "cmd.exe /d /c ping -n 4 127.0.0.1 >nul & $what"
        Start-VigilDetached -CommandLine $cl -Directory $env:SystemRoot
        Write-Output 'removed Vigil; the last files go in a few seconds, once this command exits'
    }
    elseif ($Keep) { Write-Output "removed Vigil; kept $Root\config, $Root\scripts and $Root\packs" }
    else { Write-Output 'removed Vigil' }
    return 0
}
