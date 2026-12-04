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
    Vigil doctor - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    What vigil doctor prints (SPECIFICATION.md 16.7): how well Vigil runs on
    this machine. Reads only; changes and fixes nothing, except
    Invoke-VigilDoctorFix (vigil doctor --fix). The twin of doctor.sh.

    Invoke-VigilDoctor -Root <dir>
        Returns @{ Code; Lines }: Code is 1 when any line is WARN, else 0.
    Get-VigilDoctorOpen -Root <dir>
        The files and folders Vigil runs or reads its jobs from that a group
        of everyone may write: @{ Open; Hidden }.
    Test-VigilNativeImages
        Whether Windows PowerShell starts with .NET's native images (NGEN).
        Returns @{ Ok; Text }. Used by doctor, doctor --fix, precheck,
        vigil status and the supervisor.
    Get-VigilRunsSince -Dir <job log dir> -Since <ISO 8601 UTC>
        The runs a job log records as ended since then: @{ Runs; Measured;
        Cpu; Wall; Unreadable }, Cpu summed over the Measured runs that
        recorded it, Unreadable the log files that could not be read.
    Get-VigilCpuNeed -Runs <hashtable> -JobLogs <dir> -Tick <seconds>
        What the configuration's runs would keep busy (16.4), for precheck:
        @{ Cores; Machine }, or $null when no job's run was measured in
        the last hour.
    Invoke-VigilDoctorFix [-Yes]
        vigil doctor --fix (16.7): builds the native images .NET has queued.
        Prints as it goes; returns the exit code.

    Requires Config.ps1, Effective.ps1, Command.ps1, Worker.ps1 and Fetch.ps1.
#>

$Script:VigilDoctorShells = @('powershell', 'pwsh', 'cmd', 'bash', 'sh')

# Who may change what Vigil runs (16.7): the root's own folder, and app\,
# vendor\, packs\, scripts\ and config\ with all they hold, with an access
# rule that lets a group of everyone write: Everyone, Authenticated Users,
# Users, Interactive, Guests or Domain Users. @{ Open, "<path>: <who>" each;
# Hidden, the folders this account could not look into }.
function Get-VigilDoctorOpen {
    param([string]$Root)
    $r = @{ Open = (New-Object 'System.Collections.Generic.List[string]'); Hidden = (New-Object 'System.Collections.Generic.List[string]') }
    $broad = @('S-1-1-0', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-4', 'S-1-5-32-546')
    $rights = [System.Security.AccessControl.FileSystemRights]
    $write = [int]($rights::WriteData -bor $rights::AppendData -bor $rights::WriteExtendedAttributes -bor $rights::WriteAttributes -bor
        $rights::Delete -bor $rights::DeleteSubdirectoriesAndFiles -bor $rights::ChangePermissions -bor $rights::TakeOwnership)
    $items = New-Object 'System.Collections.Generic.List[string]'
    if ([System.IO.Directory]::Exists($Root)) { $items.Add($Root) }
    foreach ($d in 'app', 'vendor', 'packs', 'scripts', 'config') {
        $p = Join-Path $Root $d
        if (-not [System.IO.Directory]::Exists($p)) { continue }
        $items.Add($p)
        # Listed by its \\?\ path, as the fetcher lists a copy (Fetch.ps1).
        # By a plain one Windows PowerShell leaves out what is in a folder
        # past 260 characters, and says nothing: a script there that others
        # may change was not counted (backlog 85). Each is kept by its
        # plain path, which is what doctor shows.
        $long = ConvertTo-VigilLongPath $p
        try { foreach ($e in [System.IO.Directory]::GetFileSystemEntries($long, '*', 'AllDirectories')) { $items.Add($p + $e.Substring($long.Length)) } }
        catch { $r.Hidden.Add($p) }
    }
    foreach ($i in $items) {
        # Read by its \\?\ path too: by a plain one Windows PowerShell finds
        # no file past 260 characters, and passed it over.
        try { $acl = Get-Acl -LiteralPath (ConvertTo-VigilLongPath $i) -ErrorAction Stop }
        catch { continue }
        $who = @()
        foreach ($a in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
            if ($a.AccessControlType -ne 'Allow' -or -not ([int]$a.FileSystemRights -band $write)) { continue }
            # A folder's rule for what it holds only says nothing of the folder itself.
            if ($a.PropagationFlags -band [System.Security.AccessControl.PropagationFlags]::InheritOnly) { continue }
            $sid = $a.IdentityReference.Value
            if ($broad -notcontains $sid -and $sid -notmatch '^S-1-5-21-.+-513$') { continue }
            $name = $sid
            try { $name = $a.IdentityReference.Translate([System.Security.Principal.NTAccount]).Value } catch { }
            if ($who -notcontains $name) { $who += $name }
        }
        if ($who.Count) { $r.Open.Add("${i}: $($who -join ', ')") }
    }
    return $r
}

function Test-VigilNativeImages {
    $fix = 'every start compiles .NET itself; from an elevated prompt run ngen.exe executeQueuedItems in %WINDIR%\Microsoft.NET\Framework64\v4.0.30319 and Framework\v4.0.30319'
    # A stand-in for a machine whose native images are missing or not yet
    # compiled, for the tests (22.4.6). It can only make the check fail.
    if ($env:VIGIL_TEST_NGEN_MISSING) { return @{ Ok = $false; Text = "Windows PowerShell starts without .NET's native images: $fix" } }
    $names = @()
    if ($PSVersionTable.PSEdition -ne 'Core') {
        try { $names = @([System.Diagnostics.Process]::GetCurrentProcess().Modules | ForEach-Object { $_.ModuleName }) } catch { }
    }
    else {
        # PowerShell 7 has no NGEN: ask a fresh Windows PowerShell.
        $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        if (-not [System.IO.File]::Exists($ps)) { return @{ Ok = $true; Text = '.NET native images: no Windows PowerShell here' } }
        try { $names = @(& $ps -NoProfile -NonInteractive -Command '[System.Diagnostics.Process]::GetCurrentProcess().Modules | ForEach-Object { $_.ModuleName }' 2>$null) } catch { }
    }
    if ($names.Count -eq 0) { return @{ Ok = $true; Text = ".NET native images: cannot tell from this session" } }
    if ($names -contains 'System.Management.Automation.ni.dll') { return @{ Ok = $true; Text = '.NET native images: Windows PowerShell loads them' } }
    return @{ Ok = $false; Text = "Windows PowerShell starts without .NET's native images: $fix" }
}

function Get-VigilRunsSince {
    param([string]$Dir, [string]$Since)
    $r = @{ Runs = 0; Measured = 0; Cpu = 0.0; Wall = 0; Unreadable = @() }
    if (-not [System.IO.Directory]::Exists($Dir)) { return $r }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $cutoff = [DateTime]::UtcNow.AddHours(-2)
    foreach ($f in [System.IO.Directory]::GetFiles($Dir, '*.log')) {
        if ([System.IO.File]::GetLastWriteTimeUtc($f) -lt $cutoff) { continue }
        # Shared for writing and deleting, as the log forwarder reads: a
        # reader allowing only reading would make a worker appending its
        # lines at that moment fail to write them (backlog 54).
        $reader = $null
        try {
            $reader = New-Object System.IO.StreamReader -ArgumentList (New-Object System.IO.FileStream -ArgumentList $f, 'Open', 'Read', ([System.IO.FileShare]'ReadWrite, Delete'))
            while ($null -ne ($l = $reader.ReadLine())) {
                # "<ISO> <run id> run end <outcome> ... in <n>s, cpu <s>s"
                # (13.1): the ISO times compare as text.
                if ($l -notmatch '^(\S+) \S+ run end .* in ([0-9]+)s(, cpu ([0-9]+\.[0-9]+)s)?$' -or [string]::CompareOrdinal($Matches[1], $Since) -lt 0) { continue }
                $r.Runs++
                $r.Wall += [int]$Matches[2]
                if ($Matches[4]) { $r.Measured++; $r.Cpu += [double]::Parse($Matches[4], $inv) }
            }
        }
        catch { $r.Unreadable += $f }
        finally { if ($reader) { $reader.Dispose() } }
    }
    return $r
}

# What the configuration's runs would keep busy, in cores (16.4): each
# enabled job's runs in the next 24 hours ($Runs, from
# Get-VigilScheduleBusiest) at what its runs took in the last hour, or the
# average of the jobs measured for one with none, plus a sender each batch (4.5):
# every 30 seconds or three ticks, whichever is less, or every tick if a
# tick is longer, at what its runs took. $null when no job's run was measured in the hour.
function Get-VigilCpuNeed {
    param([hashtable]$Runs, [string]$JobLogs, [long]$Tick)
    $since = [DateTime]::UtcNow.AddHours(-1).ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $per = @{}
    $sum = 0.0
    $n = 0
    foreach ($job in @(@($Runs.Keys) + 'vigil_sender')) {
        $r = Get-VigilRunsSince -Dir (Join-Path $JobLogs $job) -Since $since
        if ($r.Measured -eq 0) { continue }
        $per[$job] = $r.Cpu / $r.Measured
        if ($job -cne 'vigil_sender') { $sum += $per[$job]; $n++ }
    }
    if ($n -eq 0) { return $null }
    $cpu = 0.0
    foreach ($job in $Runs.Keys) { $cpu += $Runs[$job] * $(if ($per.ContainsKey($job)) { $per[$job] } else { $sum / $n }) }
    if ($per.ContainsKey('vigil_sender') -and $Tick -gt 0) { $cpu += [Math]::Floor(86400 / [Math]::Max($Tick, [Math]::Min(30, 3 * $Tick))) * $per['vigil_sender'] }
    return @{ Cores = $cpu / 86400; Machine = [Environment]::ProcessorCount }
}

# When the supervisor last started, from its log of today or yesterday
# ("<ISO> INFO supervisor supervisor started, pid <n>", 13.1): the ISO
# time, or '' when no log says.
function Get-VigilSupervisorStart {
    param([string]$Dir)
    $last = ''
    if (-not [System.IO.Directory]::Exists($Dir)) { return $last }
    $cutoff = [DateTime]::UtcNow.AddDays(-2)
    foreach ($f in [System.IO.Directory]::GetFiles($Dir, '*.log')) {
        if ([System.IO.File]::GetLastWriteTimeUtc($f) -lt $cutoff) { continue }
        $reader = $null
        try {
            $reader = New-Object System.IO.StreamReader -ArgumentList (New-Object System.IO.FileStream -ArgumentList $f, 'Open', 'Read', ([System.IO.FileShare]'ReadWrite, Delete'))
            while ($null -ne ($l = $reader.ReadLine())) {
                if ($l -cmatch '^(\S+) INFO supervisor supervisor started, pid ' -and [string]::CompareOrdinal($Matches[1], $last) -gt 0) { $last = $Matches[1] }
            }
        }
        catch { }
        finally { if ($reader) { $reader.Dispose() } }
    }
    return $last
}

# One bare start of a shell: @{ Cpu; Wall } in seconds, or $null.
function Measure-VigilShellStart {
    param([string]$Program)
    $name = [System.IO.Path]::GetFileNameWithoutExtension($Program).ToLowerInvariant()
    $argLine = if (@('powershell', 'pwsh') -ccontains $name) { '-NoProfile -NonInteractive -Command exit' } elseif ($name -ceq 'cmd') { '/d /c exit' } else { '-c exit' }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo $Program, $argLine
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        [void]$p.StandardOutput.ReadToEnd()
        [void]$p.StandardError.ReadToEnd()
        $p.WaitForExit()
        $clock.Stop()
        return @{ Cpu = $p.TotalProcessorTime.TotalSeconds; Wall = $clock.Elapsed.TotalSeconds }
    }
    catch { return $null }
}

# vigil doctor --fix (16.7): carries out the fixes doctor knows to be safe.
# Today there is one: building the native images .NET has queued, without
# which every Windows PowerShell start compiles .NET itself. It runs
# Microsoft's own ngen.exe executeQueuedItems, which builds only what is
# queued and changes nothing else; it is never run by the supervisor, since it
# can take minutes at full CPU. Printed as it goes, not returned, so a long
# build shows that it is still going. VIGIL_TEST_NGEN, a program, takes
# ngen.exe's place for the tests (22.4.9). Returns the exit code: 0 when
# there was nothing to fix or every ngen.exe ran and exited 0, 1 otherwise.
function Invoke-VigilDoctorFix {
    param([switch]$Yes)
    $say = { param([string]$Line) [Console]::Out.WriteLine($Line) }
    $ni = Test-VigilNativeImages
    if ($ni.Ok) { & $say "nothing to fix: $($ni.Text)"; return 0 }
    $ngens = @()
    foreach ($fw in 'Framework64', 'Framework') {
        $exe = if ($env:VIGIL_TEST_NGEN) { $env:VIGIL_TEST_NGEN } else { Join-Path $env:WINDIR "Microsoft.NET\$fw\v4.0.30319\ngen.exe" }
        if ([System.IO.File]::Exists($exe)) { $ngens += @{ Name = $fw; Exe = $exe } }
    }
    & $say "Windows PowerShell starts without .NET's native images: every start compiles .NET itself."
    if ($ngens.Count -eq 0) { & $say 'no ngen.exe under %WINDIR%\Microsoft.NET: nothing was changed'; return 1 }
    & $say 'To build the images .NET has queued, vigil doctor --fix runs:'
    foreach ($g in $ngens) { & $say "  $($g.Exe) executeQueuedItems" }
    & $say 'It can take minutes at full CPU (12 on a 4-core server) and changes nothing else.'
    $me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        & $say 'It needs an elevated prompt (Run as administrator): nothing was changed'
        return 1
    }
    if (-not $Yes) {
        if ([Console]::IsInputRedirected) { & $say 'not a console: confirm with vigil doctor --fix --yes; nothing was changed'; return 1 }
        $a = Read-Host -Prompt 'Build them now? [y/N]'
        if ($a -notmatch '^(y|yes)$') { & $say 'nothing was changed'; return 1 }
    }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $start = {
        $m = @(1..3 | ForEach-Object { Measure-VigilShellStart $ps } | Where-Object { $_ })
        if ($m.Count -eq 0) { return 'could not be measured' }
        $cpu = @($m | ForEach-Object { $_.Cpu } | Sort-Object)[[int][math]::Floor(($m.Count - 1) / 2)]
        $wall = @($m | ForEach-Object { $_.Wall } | Sort-Object)[[int][math]::Floor(($m.Count - 1) / 2)]
        return "$($cpu.ToString('0.00', $inv)) CPU s, $($wall.ToString('0.00', $inv)) s"
    }
    & $say "a Windows PowerShell start before (median of 3): $(& $start)"
    $failed = $false
    foreach ($g in $ngens) {
        & $say "== $($g.Name): ngen executeQueuedItems"
        $log = [System.IO.Path]::GetTempFileName()
        $clock = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $p = Start-Process -FilePath $g.Exe -ArgumentList 'executeQueuedItems' -NoNewWindow -PassThru -RedirectStandardOutput $log -RedirectStandardError "$log.err"
            [void]$p.Handle
            while (-not $p.WaitForExit(30000)) { & $say "   still building, $([int]$clock.Elapsed.TotalSeconds) s" }
            $code = $p.ExitCode
        }
        catch { & $say "   could not run it: $($_.Exception.Message)"; $failed = $true; continue }
        finally {
            $lines = @(foreach ($f in @($log, "$log.err")) { if ([System.IO.File]::Exists($f)) { [System.IO.File]::ReadAllLines($f) } })
            foreach ($l in @($lines | Where-Object { $_.Trim() } | Select-Object -Last 3)) { & $say "   $($l.Trim())" }
            foreach ($f in @($log, "$log.err")) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
        }
        & $say "   exit $code after $([int]$clock.Elapsed.TotalSeconds) s"
        if ($code -ne 0) { $failed = $true }
    }
    & $say "a Windows PowerShell start after (median of 3): $(& $start)"
    $ni = Test-VigilNativeImages
    if ($ni.Ok) { & $say "ok: $($ni.Text)" } else { & $say "still: $($ni.Text)" }
    if ($failed) { return 1 }
    return 0
}

function Invoke-VigilDoctor {
    param([string]$Root)
    $out = New-Object 'System.Collections.Generic.List[string]'
    $n = @{ Warn = 0 }
    $ok = { param($What) $out.Add("  ok    $What") }
    $note = { param($What) $out.Add("  note  $What") }
    $warn = { param($What) $out.Add("  WARN  $What"); $n.Warn++ }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture

    $path = Join-Path $Root 'config\vigil.config'
    # A configuration this account cannot read (a system install, from a
    # standard prompt) is never taken for a missing one (18.5): what it
    # cannot read is said, and the checks that need no configuration run.
    $configDenied = Get-VigilDenied $path
    $parsed = if ($configDenied) { [pscustomobject]@{ Entries = @(); Sections = @(); Errors = @() } } else { ConvertFrom-VigilConfig -Path $path }
    $dir = {
        param($Section, $Key, $Default)
        $v = Get-VigilConfigValue $parsed $Section $Key $Default
        if ([System.IO.Path]::IsPathRooted($v)) { return $v }
        return Join-Path $Root $v
    }
    # The state directory is always the local file's (6.8).
    $stateDir = & $dir 'vigil' 'state_dir' 'state'
    $logDir = & $dir 'log' 'dir' 'logs'
    # With sources, the jobs are the active configuration's.
    $jobsParsed = $parsed
    if (-not $configDenied -and (Test-VigilFetchMode -Parsed $parsed) -and (Get-VigilConfigValue $parsed 'vigil' 'config_source' '')) {
        $active = Read-VigilActive -Root $Root -State $stateDir
        if ($active -and [System.IO.File]::Exists($active.Config)) { $jobsParsed = ConvertFrom-VigilConfig -Path $active.Config }
    }

    # What Vigil's runs cost: what each run used (cpu_seconds, 12.2), from
    # the run end lines of the last hour (13.1).
    $out.Add("What Vigil's runs cost in the last hour")
    $jobLogs = Join-Path $logDir 'jobs'
    $denied = if ($configDenied) { $configDenied } else { Get-VigilDenied $jobLogs }
    if ($denied) { & $warn (Get-VigilDeniedMessage $denied) }
    else {
        $since = [DateTime]::UtcNow.AddHours(-1).ToString('yyyy-MM-ddTHH:mm:ssZ', $inv)
        $rows = New-Object 'System.Collections.Generic.List[object]'
        $dirs = if ([System.IO.Directory]::Exists($jobLogs)) { [System.IO.Directory]::GetDirectories($jobLogs) } else { @() }
        $unreadable = @()
        foreach ($d in $dirs) {
            $r = Get-VigilRunsSince -Dir $d -Since $since
            $unreadable += $r.Unreadable
            if ($r.Runs -eq 0) { continue }
            $rows.Add([pscustomobject]@{ Job = [System.IO.Path]::GetFileName($d); Runs = $r.Runs; Measured = $r.Measured; Cpu = $r.Cpu; Wall = $r.Wall })
        }
        if ($rows.Count -eq 0) { & $note 'no runs in the last hour' }
        else {
            $out.Add(('  {0,-24} {1,6} {2,10} {3,10} {4,10}' -f 'job', 'runs', 'CPU', 'CPU/run', 'time/run'))
            $cores = 0.0
            $unknown = 0
            foreach ($r in ($rows | Sort-Object -Property @{ Expression = 'Cpu'; Descending = $true }, Job)) {
                $cpuText = if ($r.Measured) { $r.Cpu.ToString('0.00', $inv) + ' s' } else { '-' }
                $perRun = if ($r.Measured) { ($r.Cpu / $r.Measured).ToString('0.00', $inv) + ' s' } else { '-' }
                $out.Add(('  {0,-24} {1,6} {2,10} {3,10} {4,10}' -f $r.Job, $r.Runs, $cpuText, $perRun, (($r.Wall / $r.Runs).ToString('0.0', $inv) + ' s')))
                $cores += $r.Cpu / 3600
                $unknown += $r.Runs - $r.Measured
            }
            $busy = "Vigil's runs keep $($cores.ToString('0.00', $inv)) of a core busy"
            if ($cores -gt 0.5) { & $warn "$busy, above half of one: the jobs above cost the most" }
            elseif ($cores -gt 0.25) { & $note "$busy, above a quarter of one" }
            else { & $ok $busy }
            if ($unknown) { & $note "$unknown run(s) show no CPU: they ended before Vigil recorded it" }
        }
        # A log it could not read is not a job with no runs (18.5).
        foreach ($f in $unreadable) { & $warn "cannot read ${f}: its runs are not counted above" }
        # Less than an hour of runs is still shown over an hour: said.
        $started = Get-VigilSupervisorStart -Dir (Join-Path $logDir 'supervisor')
        if ($started -and [string]::CompareOrdinal($started, $since) -gt 0) {
            $minutes = [int][Math]::Floor(([DateTime]::UtcNow - [DateTime]::ParseExact($started, 'yyyy-MM-ddTHH:mm:ssZ', $inv, [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal')).TotalMinutes)
            & $note "the supervisor started $minutes minute(s) ago: the figures above are those minutes of runs, over a full hour"
        }
    }

    # How long a bare start of each shell takes: every run starts one.
    $out.Add('')
    $out.Add('Starting a shell (median of 3)')
    $shells = New-Object 'System.Collections.Generic.List[string]'
    $self = (Get-Process -Id $PID).Path
    $shells.Add($self)
    $index = if ($configDenied) { $null } else { New-VigilConfigIndex -Parsed $jobsParsed }
    foreach ($sec in $jobsParsed.Sections) {
        if (-not $sec.Name.StartsWith('job.', [System.StringComparison]::Ordinal)) { continue }
        try { $cmd = Get-VigilJobCommand -Index $index -Id $sec.Name.Substring(4) -Platform 'windows' -Root $Root } catch { continue }
        if ($cmd.Error -or -not $cmd.Program) { continue }
        $name = [System.IO.Path]::GetFileNameWithoutExtension($cmd.Program).ToLowerInvariant()
        if ($Script:VigilDoctorShells -cnotcontains $name) { continue }
        $prog = $cmd.Program
        if (-not $prog.Contains('\')) {
            $found = Get-Command $prog -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $found) { continue }
            $prog = $found.Source
        }
        if (-not ($shells | Where-Object { $_ -ieq $prog })) { $shells.Add($prog) }
    }
    foreach ($s in $shells) {
        $m = @(1..3 | ForEach-Object { Measure-VigilShellStart $s } | Where-Object { $_ })
        $label = [System.IO.Path]::GetFileName($s).ToLowerInvariant()
        if ($m.Count -eq 0) { & $note "${label}: could not be started"; continue }
        $cpu = @($m | ForEach-Object { $_.Cpu } | Sort-Object)[[int][math]::Floor(($m.Count - 1) / 2)]
        $wall = @($m | ForEach-Object { $_.Wall } | Sort-Object)[[int][math]::Floor(($m.Count - 1) / 2)]
        $text = "${label}: $($cpu.ToString('0.00', $inv)) CPU s, $($wall.ToString('0.00', $inv)) s"
        if ($wall -gt 1) { & $warn "$text, above 1 s: every run starts it" } else { & $ok $text }
    }

    # Who can change what Vigil runs: whoever can write its folders can
    # change what it runs, as the account it runs as.
    $out.Add('')
    $out.Add('Who can change what Vigil runs')
    $o = Get-VigilDoctorOpen -Root $Root
    if ($o.Open.Count) {
        & $warn "$($o.Open.Count) of its files and folders can be written by others than their owner, SYSTEM and Administrators, who can then change what Vigil runs: take those rights away"
        foreach ($l in @($o.Open | Select-Object -First 5)) { $out.Add("        $l") }
        if ($o.Open.Count -gt 5) { $out.Add("        and $($o.Open.Count - 5) more") }
    }
    elseif (-not $o.Hidden.Count) { & $ok 'only their owners, SYSTEM and Administrators can change app, vendor, packs, scripts and config' }
    foreach ($h in $o.Hidden) { & $note "cannot look into $h from this account: run this as the account Vigil runs as, or elevated, to check it" }

    $out.Add('')
    $out.Add('Windows')
    $ni = Test-VigilNativeImages
    if ($ni.Ok) { & $ok $ni.Text } else { & $warn $ni.Text }

    # Defender: what it does, never a recommendation (backlog 51).
    $status = $null
    $why = ''
    try { $status = Get-MpComputerStatus -ErrorAction Stop }
    catch [System.Management.Automation.CommandNotFoundException] { $why = 'not on this machine' }
    catch { $why = "cannot read its status from this session ($($_.Exception.Message.Trim()))" }
    if (-not $status) { & $note "Defender: $why" }
    elseif (-not $status.RealTimeProtectionEnabled) { & $ok 'Defender: real-time protection is off' }
    else {
        $ex = $null
        $exWhy = ''
        try { $ex = @((Get-MpPreference -ErrorAction Stop).ExclusionPath | Where-Object { $_ }) }
        catch { $exWhy = $_.Exception.Message.Trim() }
        $rootSlash = $Root.TrimEnd('\') + '\'
        # Unknown is said as unknown, with why (18.5), never as none.
        if ($exWhy) { $cover = "its exclusions cannot be read from this session ($exWhy)" }
        elseif (@($ex | Where-Object { $_ -like 'N/A*' }).Count) { $cover = 'its exclusions are shown only to administrators' }
        elseif (@($ex | Where-Object { $rootSlash.StartsWith($_.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase) }).Count) { $cover = "an exclusion covers $Root" }
        else { $cover = "no exclusion covers $Root" }
        & $note "Defender: real-time protection is on and scans each script a run loads; $cover"
    }

    # PowerShell logging policies: each logs every script a run executes.
    $set = @()
    $unread = @()
    foreach ($ed in @(@('Windows\PowerShell', 'Windows PowerShell'), @('PowerShellCore', 'PowerShell 7'))) {
        foreach ($p in @(@('ScriptBlockLogging', 'EnableScriptBlockLogging', 'script block logging'), @('ModuleLogging', 'EnableModuleLogging', 'module logging'), @('Transcription', 'EnableTranscripting', 'transcription'))) {
            $v = $null
            try { $v = [Microsoft.Win32.Registry]::GetValue("HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Microsoft\$($ed[0])\$($p[0])", $p[1], $null) }
            catch { $unread += "$($p[2]) ($($ed[1]))" }
            if ("$v" -ceq '1') { $set += "$($p[2]) ($($ed[1]))" }
        }
    }
    if ($set.Count) { & $note "PowerShell logging policies set: $($set -join ', '); each makes every script a run executes cost more" }
    # A policy it could not read is not one that is not set (18.5).
    if ($unread.Count) { & $note "PowerShell logging policies: cannot read $($unread -join ', ') from this session" }
    elseif (-not $set.Count) { & $ok 'PowerShell logging policies: none set' }

    $out.Add('')
    if ($n.Warn) { $out.Add("doctor: $($n.Warn) warning(s)") } else { $out.Add('doctor: no warnings') }
    return @{ Code = $(if ($n.Warn) { 1 } else { 0 }); Lines = $out }
}
