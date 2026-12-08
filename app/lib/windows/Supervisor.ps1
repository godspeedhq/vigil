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
    Vigil supervisor - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    The long-running tick loop the service manager runs (SPECIFICATION.md
    4.1). Each tick it reloads the configuration when it changed, accounts
    for every job's latest run (11.3), reaches each job's schedule decision
    (7.9), starts every due run (8) as a detached worker (4.3), and writes
    jobs.log (13.2) and its own events.

    Invoke-VigilSupervisor -Root <dir> -App <app dir> [-Once]
        Returns 1 when another supervisor owns the state directory or the
        configuration cannot be loaded at startup; $Script:VigilReloadCode
        when app\ holds a new version to reload into (18.7); else 0.

    Windows only; supervisor.sh is the Linux and macOS supervisor. The
    supervisor lock is held open exclusively for its whole life (12.4).

    Requires Config.ps1, Validate.ps1, Effective.ps1, Command.ps1,
    Schedule.ps1, Outcome.ps1, Metrics.ps1, Events.ps1, Recovery.ps1,
    Worker.ps1, Precheck.ps1, Fetch.ps1, Logs.ps1, Format.ps1 and
    SelfUpdate.ps1.

    Core: three decisions here are modelled in verification/vigil-lean:
    admitting a held run (8, 9) in Vigil/Overlap.lean, which configuration is
    in force (16.1, 16.3, 16.5) in Vigil/Reload.lean, and the launch, which
    gives way to another launcher (8), in Vigil/Launch.lean. A change to them
    is checked against the model by hand; a change to what they promise
    changes the model in the same pull request (CONTRIBUTING.md, "The core").
#>

# How long, in seconds, a launch record may wait for its worker to claim it
# before the supervisor goes looking for the worker's process (11.3). A worker
# carries its run id from the moment it starts, so this only has to cover
# starting the process; one that is slow to claim is found and kept. A
# worker that could not start (app\ was being swapped by an update) holds
# its job no longer than this.
$Script:VigilLaunchGrace = 30

# Whether another process holds a file open: Windows refuses an exclusive
# open while it does. Returns yes, no or error.
function Test-VigilFileHeld {
    param([string]$Path)
    try {
        $s = [System.IO.File]::Open($Path, 'Open', 'Read', 'None')
        $s.Dispose()
        return 'no'
    }
    catch [System.IO.FileNotFoundException] { return 'no' }
    # A sharing violation is how Windows says another process has it open. A
    # moment's lock by an antivirus scan reads as held too, which errs towards
    # leaving a run alone.
    catch [System.IO.IOException] { return 'yes' }
    catch { return 'error' }
}

# Whether a process carries a run id on its command line: yes, no or error.
function Test-VigilRunProcess {
    param([string]$RunId)
    # No run id, no evidence: "--run-id " alone would match every worker.
    if (-not $RunId) { return 'no' }
    if (-not $Script:VigilWmiRefused) {
        try {
            # Run ids hold only digits, letters and hyphens, so none of them is a LIKE
            # wildcard. LIKE finds the candidates; the run id must then be a whole
            # argument, or run ...-1 would be held alive by a live ...-10.
            $whole = '--run-id ' + [regex]::Escape($RunId) + '(\s|"|$)'
            $p = @(Get-CimInstance -ClassName Win32_Process -Filter "CommandLine LIKE '%--run-id $RunId%'" -ErrorAction Stop |
                Where-Object { $_.ProcessId -ne $PID -and [string]$_.CommandLine -cmatch $whole })
            if ($p.Count -gt 0) { return 'yes' }
            return 'no'
        }
        catch { $Script:VigilWmiRefused = $true }
    }
    # WMI refused (see Initialize-VigilNative): the kernel is asked instead. Like WMI, it cannot read another user's command lines, and a
    # worker always runs as the supervisor's own user.
    try {
        Initialize-VigilNative
        if ([VigilNative]::AnyCommandLine("--run-id $RunId", $PID)) { return 'yes' }
        return 'no'
    }
    catch { return 'error' }
}

# Whether $Value is a whole number as Vigil writes one: digits, no leading
# zero, at most $Digits of them (18, or 9 for a pid), so it fits [long] (a pid,
# [int]). Anything else read from a file is damage, and must never reach a
# cast, which throws and fails the tick (44). The same rule as
# _vigil_sup_isnum.
function Test-VigilNumber {
    param([string]$Value, [int]$Digits = 18)
    return $Value -cmatch ('^(0|[1-9][0-9]{0,' + ($Digits - 1) + '})$')
}

# Reads a state file: @{ Kind (missing, unreadable, running, final);
# Status; RunId; Boot; Started; Deadline; JobPid; JobName; JobStart;
# WorkerPid; Ended; Duration }.
function Read-VigilRunState {
    param([string]$Path)
    $r = @{ Kind = 'missing'; Status = ''; RunId = ''; Boot = ''; Started = ''; Deadline = ''; JobPid = ''; JobName = ''; JobStart = ''; WorkerPid = ''
        Ended = ''; Duration = ''
    }
    if (-not [System.IO.File]::Exists($Path)) { return $r }
    $r.Kind = 'unreadable'
    try { $lines = [System.IO.File]::ReadAllLines($Path) } catch { return $r }
    if ($lines.Count -eq 0 -or $lines[0].TrimEnd() -cne '[state]') { return $r }
    foreach ($l in $lines) {
        $eq = $l.IndexOf('=')
        if ($eq -lt 1) { continue }
        $k = $l.Substring(0, $eq).Trim()
        $v = $l.Substring($eq + 1).Trim()
        switch -CaseSensitive ($k) {
            'schema_version' { if ($v -cne '1') { return $r } }
            'status' { $r.Status = $v }
            'run_id' { $r.RunId = $v }
            'boot_id' { $r.Boot = $v }
            'started_epoch' { $r.Started = $v }
            'deadline_epoch' { $r.Deadline = $v }
            'job_pid' { $r.JobPid = $v }
            'job_name' { $r.JobName = $v }
            'job_start' { $r.JobStart = $v }
            'worker_pid' { $r.WorkerPid = $v }
            'ended_at' { $r.Ended = $v }
            'duration_seconds' { $r.Duration = $v }
        }
    }
    # A number that is not one makes the record unreadable, like any other
    # damage (11.3); none of its numbers is used.
    if (($r.Started -and -not (Test-VigilNumber $r.Started)) -or ($r.Deadline -and -not (Test-VigilNumber $r.Deadline)) -or
        ($r.JobStart -and -not (Test-VigilNumber $r.JobStart)) -or ($r.JobPid -and -not (Test-VigilNumber $r.JobPid 9)) -or
        ($r.WorkerPid -and -not (Test-VigilNumber $r.WorkerPid 9))) {
        $r.Started = ''; $r.Deadline = ''; $r.JobStart = ''; $r.JobPid = ''; $r.WorkerPid = ''
        return $r
    }
    if ($r.Status -ceq 'running') { $r.Kind = 'running' }
    elseif (@('succeeded', 'warning', 'failed', 'unknown', 'timed_out', 'crashed') -ccontains $r.Status) { $r.Kind = 'final' }
    return $r
}

# The outcome in a run's spool file, if any: @{ Found; Outcome; File }.
function Find-VigilSpoolOutcome {
    param([string]$Spool, [string]$Job, [string]$RunId)
    $r = @{ Found = $false; Outcome = ''; File = '' }
    # In fanout too: the sender keeps a file there while it copies it to
    # each backend's queue.
    $dirs = @((Join-Path $Spool 'incoming'), (Join-Path $Spool 'fanout'))
    $backends = Join-Path $Spool 'backends'
    if ([System.IO.Directory]::Exists($backends)) { $dirs += [System.IO.Directory]::GetDirectories($backends) }
    foreach ($d in $dirs) {
        if (-not [System.IO.Directory]::Exists($d)) { continue }
        foreach ($f in [System.IO.Directory]::GetFiles($d, "*-$Job-$RunId.events")) {
            # The sender may move the file on between listing and reading.
            try { $lines = [System.IO.File]::ReadAllLines($f) } catch { continue }
            # The outcome is the worker's own line, the one straight after the
            # run's "runs" line (Events.ps1 writes them together). Nothing
            # after it is read: what follows is what the job printed, and a
            # metric of its own called steps.succeeded is not how the run
            # ended (V-01).
            $afterRuns = $false
            foreach ($l in $lines) {
                # A line without a name says nothing, and must not end the
                # tick: it would end every tick while the file is there.
                $name = "$(($l.Split(' '))[1])"
                if ($afterRuns) {
                    if ($name.EndsWith('.succeeded', [System.StringComparison]::Ordinal)) { $r.Outcome = 'succeeded' }
                    elseif ($name.EndsWith('.warnings', [System.StringComparison]::Ordinal)) { $r.Outcome = 'warning' }
                    elseif ($name.EndsWith('.failures', [System.StringComparison]::Ordinal)) { $r.Outcome = 'failed' }
                    break
                }
                if ($name.EndsWith('.runs', [System.StringComparison]::Ordinal)) { $afterRuns = $true }
            }
            if ($r.Outcome) { $r.Found = $true; $r.File = [System.IO.Path]::GetFileName($f); return $r }
        }
    }
    return $r
}

# Reads a job's recovery record (11.4) and any resolution vigil resolve left
# beside it: @{ RunId (empty when none); Conclusion; Reason; First; Policy;
# ResolvedBy; ResolvedAt }.
function Read-VigilRecoveryRecord {
    param([string]$State, [string]$Job)
    $r = @{ RunId = ''; Conclusion = ''; Reason = ''; First = ''; Policy = ''; ResolvedBy = ''; ResolvedAt = '' }
    foreach ($f in @((Join-Path $State "recovery\$Job.recovery"), (Join-Path $State "recovery\$Job.resolved"))) {
        if (-not [System.IO.File]::Exists($f)) { continue }
        try { $lines = [System.IO.File]::ReadAllLines($f) } catch { continue }
        foreach ($l in $lines) {
            $eq = $l.IndexOf('=')
            if ($eq -lt 1) { continue }
            $v = $l.Substring($eq + 1).Trim()
            switch -CaseSensitive ($l.Substring(0, $eq).Trim()) {
                'run_id' { $r.RunId = $v }
                'conclusion' { $r.Conclusion = $v }
                'reason' { $r.Reason = $v }
                'first_seen' { $r.First = $v }
                'policy' { $r.Policy = $v }
                'resolved_by' { $r.ResolvedBy = $v }
                'resolved_at' { $r.ResolvedAt = $v }
            }
        }
    }
    return $r
}

# Writes a job's recovery record, keeping first_seen and any resolution.
function Write-VigilRecoveryRecord {
    param([string]$State, [string]$Job, [string]$RunId, [string]$Conclusion, [string]$Reason, [string]$Policy, $Rec, [long]$Epoch)
    $dir = Join-Path $State 'recovery'
    [void](New-Item -ItemType Directory -Force -Path $dir)
    $first = if ($Rec.First) { $Rec.First } else { "$Epoch" }
    Write-VigilFileAtomic -Path (Join-Path $dir "$Job.recovery") -Text (
        "[recovery]`njob          = $Job`nrun_id       = $RunId`nconclusion   = $Conclusion`nreason       = $Reason`n" +
        "first_seen   = $first`nlast_checked = $Epoch`npolicy       = $Policy`nresolved_by  = $($Rec.ResolvedBy)`nresolved_at  = $($Rec.ResolvedAt)`n")
}

$Script:VigilReloadCheck = 3
# The exit code that tells vigil.ps1 to start the new version in this same
# process.
$Script:VigilReloadCode = 75

function Invoke-VigilSupervisor {
    param([string]$Root, [string]$App, [switch]$Once)

    $sv = @{
        Root = $Root; Prev = '-'; Pending = New-Object 'System.Collections.Generic.List[string]'
        Queued = New-Object 'System.Collections.Generic.HashSet[string]'; Seq = 0; Sum = ''
        ReloadFailed = 0; Valid = ''; ValidSha = ''; ActiveSha = ''; First = $false; Parsed = $null; Records = $null; Index = $null; Report = @()
        HostName = $env:COMPUTERNAME.ToLowerInvariant(); Boot = Get-VigilBootId
        Raised = New-Object 'System.Collections.Generic.HashSet[string]'; RaisedLast = $null
        TooSaid = New-Object 'System.Collections.Generic.HashSet[string]'
    }
    $shell = (Get-Process -Id $PID).Path

    $log = {
        param([string]$Level, [string]$Message)
        try {
            $dir = Join-Path $sv.Logs 'supervisor'
            [void](New-Item -ItemType Directory -Force -Path $dir)
            $file = if ($sv.LogFile) { $sv.LogFile } else { Join-Path $dir "$($sv.Date).log" }
            [System.IO.File]::AppendAllText($file, "$($sv.Iso) $Level supervisor $Message`r`n")
        }
        catch { }
    }

    # The settings of the active configuration; the state directory is
    # always the local file's.
    $apply = {
        param($Parsed, $Records)
        $sv.Parsed = $Parsed
        $sv.Records = $Records
        $sv.Index = New-VigilConfigIndex -Parsed $Parsed
        $dir = {
            param($Section, $Key, $Default)
            $v = Get-VigilConfigValue $Parsed $Section $Key $Default
            if ([System.IO.Path]::IsPathRooted($v)) { return $v }
            return Join-Path $sv.Root $v
        }
        $sv.Logs = & $dir 'log' 'dir' 'logs'
        $sv.Spool = & $dir 'spool' 'dir' 'spool'
        $sv.Instance = Get-VigilConfigValue $Parsed 'vigil' 'instance' 'vigil'
        $tick = Get-VigilConfigValue $Parsed 'scheduler' 'tick' '60s'
        $n = [int]$tick.Substring(0, $tick.Length - 1)
        $sv.Tick = switch ($tick[-1]) { 's' { $n } 'm' { $n * 60 } 'h' { $n * 3600 } default { $n * 86400 } }
        $tags = "host=$($sv.HostName) os=windows instance=$($sv.Instance)"
        foreach ($e in $Parsed.Entries) { if ($e.Section -ceq 'tags') { $tags += " $($e.Key)=$($e.Value)" } }
        $sv.Tags = $tags
    }

    # Loads the configuration when it changed. An invalid one is rejected
    # and the last valid one stays active (16.3): kept in state\config.valid,
    # or with sources, the one state\config.active names (16.5).
    $loadConfig = {
        $path = Join-Path $sv.Root 'config\vigil.config'
        $sum = ''
        try { $sum = Get-VigilFileSha $path } catch { }
        if ($sum -cne $sv.Sum -or -not $sv.Mode) {
            $sv.Sum = $sum
            $parsed = ConvertFrom-VigilConfig -Path $path
            $records = Test-VigilConfig -Parsed $parsed
            if ($parsed.Errors.Count -gt 0 -or @($records | Where-Object { $_.Kind -ceq 'ERROR' }).Count -gt 0) {
                $err = 'the configuration has errors; run vigil precheck'
                $sv.Error = $err
                # Every problem, each on its own line (16.3).
                $sv.Report = @((Format-VigilConfigReport -Parsed $parsed -Records $records).Split("`n") | Where-Object { $_ })
                if (-not $sv.Mode) { return $false }
                & $log 'ERROR' "configuration rejected, the last valid one stays active: $err"
                foreach ($l in $sv.Report) { & $log 'ERROR' "  $l" }
                $sv.ReloadFailed = 1
                return $true
            }
            $sv.ReloadFailed = 0
            # The state directory is the one the supervisor started with: its
            # lock is there (12.4), and so are the tokens of the runs in
            # progress. Moving to another while it runs would lose sight of
            # them and start their jobs again beside them, so a state_dir
            # changed in the configuration waits for the next start, and is
            # said once (V-07).
            $stateDir = Get-VigilConfigValue $parsed 'vigil' 'state_dir' 'state'
            if (-not [System.IO.Path]::IsPathRooted($stateDir)) { $stateDir = Join-Path $sv.Root $stateDir }
            if (-not $sv.State) {
                $sv.State = $stateDir
                [void](New-Item -ItemType Directory -Force -Path $sv.State)
            }
            elseif ($stateDir -cne $sv.State -and $stateDir -cne $sv.StateSaid) {
                $sv.StateSaid = $stateDir
                & $log 'WARN' "state_dir is now $stateDir in the configuration: it takes effect when Vigil is next started; until then the state stays in $($sv.State)"
            }
            if (Test-VigilFetchMode -Parsed $parsed) {
                # What the fetcher last saw of this file tells whether it
                # must look again.
                $sv.Mode = 'fetch'
                $sv.LocalParsed = $parsed
                $sv.LocalRecords = $records
                $sv.ActSum = '-'
            }
            else {
                $sv.Mode = 'local'
                $sv.Waiting = $false
                $sv.First = $false
                # This copy is the newest valid configuration again: nothing
                # fetched has been in force since it was made (see below).
                try { [System.IO.File]::Delete((Join-Path $sv.State 'config.fetched')) } catch { }
                # Nor is anything fetched in force any more, and the
                # activation records go too. They stayed, and a source
                # added again later brought back the configuration last
                # fetched, however old, until its first fetch, where the
                # local one that was in force stays (16.5, backlog 86).
                foreach ($r in @('config.active', 'config.previous')) { try { [System.IO.File]::Delete((Join-Path $sv.State $r)) } catch { } }
                # A purely local configuration has a revision too (16.5).
                $sv.Revision = (Get-VigilTextSha "config $sum`n").Substring(0, 12)
                & $apply $parsed $records
                # Kept only when it is still what was validated, so a run
                # trusting it (4.3) never gets a file saved in between: then
                # the next tick loads that one, and runs launched meanwhile
                # validate the local file themselves.
                $sv.ValidSha = ''
                $valid = Join-Path $sv.State 'config.valid'
                $bytes = [System.IO.File]::ReadAllBytes($path)
                $h = [System.Security.Cryptography.SHA256]::Create()
                try { $now = ([System.BitConverter]::ToString($h.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() }
                finally { $h.Dispose() }
                if ($now -ceq $sum) {
                    Write-VigilFileAtomic -Path $valid -Text ([System.Text.Encoding]::UTF8.GetString($bytes))
                    try { $sv.ValidSha = Get-VigilFileSha $valid } catch { }
                }
                else { $sv.Sum = '' }
                Add-VigilConfigHistory -State $sv.State -Revision $sv.Revision -Parsed $parsed
                & $log 'INFO' 'configuration loaded'
                return $true
            }
        }
        if ($sv.Mode -cne 'fetch') { return $true }
        $asum = ''
        try { $asum = Get-VigilFileSha (Join-Path $sv.State 'config.active') } catch { }
        # The same record as at the last tick. The stored copy it names is
        # looked at all the same: it can be damaged after it was loaded, and
        # every worker reads it (16.5, backlog 83). One that is no longer
        # what was loaded is read again below, where it is checked against
        # its name.
        if ($asum -ceq $sv.ActSum) {
            if (-not $sv.Active -or -not $sv.ActiveSha) { return $true }
            $now = ''
            try { $now = Get-VigilFileSha $sv.Active.Config } catch { }
            if ($now -ceq $sv.ActiveSha) { return $true }
        }
        $sv.ActSum = $asum
        $sv.Why = ''
        $active = Read-VigilActive -Root $sv.Root -State $sv.State
        $damaged = $Script:VigilActiveDamaged
        $ok = $false
        if ($active) {
            $p = ConvertFrom-VigilConfig -Path $active.Config
            $r = Test-VigilConfig -Parsed $p
            $ok = $p.Errors.Count -eq 0 -and @($r | Where-Object { $_.Kind -ceq 'ERROR' }).Count -eq 0
        }
        $sv.ActiveSha = ''
        if ($ok) {
            $sv.Active = $active
            $sv.Waiting = $false
            $sv.First = $false
            $sv.Damaged = ''
            # A fetched configuration has been in force: the last valid local
            # one is from before it, and is never gone back to (below).
            $fetched = Join-Path $sv.State 'config.fetched'
            if (-not [System.IO.File]::Exists($fetched)) { try { [System.IO.File]::WriteAllText($fetched, '') } catch { } }
            try { $sv.ActiveSha = Get-VigilFileSha $active.Config } catch { }
            & $apply $p $r
            if ($active.Revision -cne $sv.Revision) {
                $sv.Revision = $active.Revision
                & $log 'INFO' "configuration revision $($sv.Revision) loaded ($($active.Origin))"
                Add-VigilConfigHistory -State $sv.State -Revision $sv.Revision -Parsed $p
            }
        }
        else {
            $sv.Active = $null
            # A stored configuration that is gone, or is not the one its record
            # names (a power cut can leave it empty or cut short, 24), is
            # never loaded: the record is as unusable as a lost one (16.5).
            # It is looked at again at every tick, so a copy written again,
            # or one that was only misread, is loaded at the next. The first
            # time, and again when the local file changes (what follows
            # depends on it), it is said, below, where the log's directory is
            # known, and a fetch is made due now, not at a source's next
            # check: the fetcher writes the copy again. Its revision is
            # logged again when it is loaded.
            $said = ''
            if ($damaged) {
                $sv.ActSum = '-'
                $sv.Why = $damaged.Why
                $key = "$($sv.Sum) $($damaged.Config) $($damaged.Why)"
                if ($sv.Damaged -ceq $key) { return $true }
                $sv.Damaged = $key
                $said = "the stored configuration $($damaged.Config) is $($damaged.Why): nothing of it runs until a fetch has written it again"
                try { [System.IO.File]::Delete((Join-Path $sv.State 'fetch.next')) } catch { }
                $sv.Revision = ''
            }
            else { $sv.Damaged = '' }
            # Nothing fetched yet. Where a local configuration was valid and
            # in force before a source was added, it stays in force until the
            # first fetch has brought everything the new one needs: a source
            # that cannot be reached must not stop what was running (16.5,
            # VIGIL-010). Not once a fetched configuration has been in force:
            # the local copy is then from before it, however old, and nothing
            # runs until the sources answer.
            $valid = Join-Path $sv.State 'config.valid'
            $kept = $null
            $keptRecords = @()
            $keptSha = ''
            if (-not [System.IO.File]::Exists((Join-Path $sv.State 'config.fetched')) -and [System.IO.File]::Exists($valid)) {
                try {
                    $vp = ConvertFrom-VigilConfig -Path $valid
                    $keptRecords = Test-VigilConfig -Parsed $vp
                    $keptSha = Get-VigilFileSha $valid
                    if ($vp.Errors.Count -eq 0 -and @($keptRecords | Where-Object { $_.Kind -ceq 'ERROR' }).Count -eq 0 -and
                        -not (Test-VigilFetchMode -Parsed $vp)) { $kept = $vp }
                }
                catch { $kept = $null }
            }
            if ($kept) {
                $sv.Waiting = $false
                $sv.First = $true
                $sv.ValidSha = $keptSha
                $sv.Revision = (Get-VigilTextSha "config $keptSha`n").Substring(0, 12)
                & $apply $kept $keptRecords
                if ($said) { & $log 'ERROR' $said }
                & $log 'INFO' 'waiting for the first fetch from the configuration''s sources: the last valid configuration stays active until then'
            }
            else {
                # No such configuration: no job runs until everything it needs
                # is present and verified.
                $sv.Waiting = $true
                $sv.First = $false
                & $apply $sv.LocalParsed $sv.LocalRecords
                # A copy that cannot be used is not a first fetch awaited:
                # what is said of it says what is awaited too.
                if ($said) { & $log 'ERROR' $said }
                else { & $log 'INFO' 'waiting for the first fetch from the configuration''s sources' }
            }
        }
        return $true
    }

    # A job's script: its cached copy when its file comes from a source, else
    # its local file. @{ Ok; Path }: Ok false when it is missing, Path empty
    # for a local file.
    $scriptOf = {
        param([string]$Job)
        $file = Get-VigilConfigValue $sv.Parsed "job.$Job" 'file' ''
        if ($sv.Mode -ceq 'fetch') {
            $src = Get-VigilConfigValue $sv.Parsed "job.$Job" 'source' ''
            if ($src) {
                $p = Get-VigilActiveScript -Root $sv.Root -Active $sv.Active -Source $src -File $file
                if ($p -and [System.IO.File]::Exists($p)) { return @{ Ok = $true; Path = $p } }
                return @{ Ok = $false; Path = '' }
            }
        }
        # A local file, resolved against the root as the worker resolves it
        # (6.4): missing, the job is FILE MISSING until it returns (16.3).
        if ($file -and -not [System.IO.File]::Exists((Resolve-VigilPath -Path $file -Platform 'windows' -Root $sv.Root))) { return @{ Ok = $false; Path = '' } }
        return @{ Ok = $true; Path = '' }
    }

    # Whether the fetcher should run: when no fetch has been made, when the
    # local file changed since the last, or when a source is due (16.5).
    $fetchDue = {
        $p = Join-Path $sv.State 'fetch.next'
        if (-not [System.IO.File]::Exists($p)) { return $true }
        $next = ''; $local = ''
        foreach ($l in [System.IO.File]::ReadAllLines($p)) {
            if ($l -cmatch '^next_epoch = (.*)$') { $next = $Matches[1] }
            elseif ($l -cmatch '^local = (.*)$') { $local = $Matches[1] }
        }
        if ($local -cne $sv.Sum) { return $true }
        return (-not (Test-VigilNumber $next)) -or $sv.Epoch -ge [long]$next
    }

    # Whether the forwarder should run: at each check_every, once any
    # backoff is over, when a log has grown since its last run (13.4.3).
    $logsDue = {
        $checked = [long]0; $next = [long]0; $total = ''
        $p = Join-Path $sv.State 'logs\forwarder.state'
        if ([System.IO.File]::Exists($p)) {
            foreach ($l in [System.IO.File]::ReadAllLines($p)) {
                if ($l -cmatch '^checked_epoch = (0|[1-9][0-9]{0,17})$') { $checked = [long]$Matches[1] }
                elseif ($l -cmatch '^next_try = (0|[1-9][0-9]{0,17})$') { $next = [long]$Matches[1] }
                elseif ($l -cmatch '^total = ([0-9]+)$') { $total = $Matches[1] }
            }
        }
        $every = ConvertTo-VigilSeconds (Get-VigilConfigValue $sv.Parsed 'log_forward' 'check_every' '30s')
        if ($sv.Epoch -lt $checked + $every -or $sv.Epoch -lt $next) { return $false }
        return [string](Get-VigilLogsTotal -LogDir $sv.Logs) -cne $total
    }

    $event = {
        param([string]$Job, [string]$Name, [string]$Value, [string]$Type)
        if ($Job) {
            $m = (Get-VigilIndexValue -Index $sv.Index -Section "job.$Job" -Key 'metric_name').Value
            if (-not $m) { $m = $Job }
            $sv.Events.Add("$($sv.Epoch) $m.$Name $Value $Type $($sv.Tags) job=$Job")
            # A job's state gauges, raised this tick: lowered with a 0 once
            # they are not ($lower).
            if ($Type -ceq 'gauge' -and $Value -cne '0' -and $Name -cmatch '^(running|uncertain|file_missing|invalid_config)$') { [void]$sv.Raised.Add("${Name}:$Job") }
        }
        else { $sv.Events.Add("$($sv.Epoch) vigil.supervisor.$Name $Value $Type $($sv.Tags)") }
    }

    # Records a concluded run whose worker can no longer write (12.3).
    # Returns $false when the state could not be written (a full disk): the
    # run is then not concluded (21). Nothing is counted or said of its
    # outcome, an unreadable state file is put back, and the caller keeps
    # the run's token, marker and events, so the next tick finds the same
    # evidence and concludes it again (backlog 82).
    # With -Apart, the run was set aside (11.4): the state file is a later
    # run's by now, and is neither written nor quarantined; the rest is
    # the same.
    $record = {
        param([string]$Job, [string]$RunId, [string]$Conclusion, $St, $Spool, [string]$Why, [switch]$Apart)
        $path = Join-Path $sv.State "jobs\$Job.state"
        $quarantined = ''
        if (-not $Apart -and $St.Kind -ceq 'unreadable') {
            $q = Join-Path $sv.State 'quarantine'
            try {
                [void](New-Item -ItemType Directory -Force -Path $q)
                [System.IO.File]::Move($path, (Join-Path $q "$Job.$($sv.Epoch).state"))
                $quarantined = Join-Path $q "$Job.$($sv.Epoch).state"
            }
            catch { }
        }
        $fields = [ordered]@{ schema_version = 1; job = $Job; run_id = $RunId; instance = $sv.Instance }
        if ($Conclusion -ceq 'finished') {
            $kind = 'finished'
            $fields.status = $Spool.Outcome
            $fields.reason = 'reconciled from the spool file'
            $fields.spool_file = $Spool.File
        }
        elseif ([System.IO.File]::Exists((Join-Path $sv.State "locks\$Job.$RunId.timeout"))) {
            # Stopped for max_runtime, and its worker went too.
            $kind = 'timed_out'
            $fields.status = 'timed_out'
            $fields.reason = 'stopped after max_runtime; its worker exited without a final state'
        }
        else {
            $kind = 'crashed'
            $fields.status = 'crashed'
            $fields.reason = $(if ($Why) { $Why } else { 'worker vanished' })
        }
        $fields.boot_id = $St.Boot
        $fields.started_epoch = $St.Started
        $fields.ended_epoch = $sv.Epoch
        try {
            [void](New-Item -ItemType Directory -Force -Path (Join-Path $sv.State 'jobs'))
            if (-not $Apart) { Write-VigilStateFile -Path $path -Fields $fields }
        }
        catch {
            if ($quarantined) { try { [System.IO.File]::Move($quarantined, $path) } catch { } }
            & $log 'WARN' "job ${Job}: run ${RunId}: its outcome ($kind) could not be written (a full disk?); it is concluded again at the next tick"
            return $false
        }
        if ($quarantined) {
            & $event $Job 'state_corrupt' '1' 'count'
            & $log 'WARN' "job ${Job}: unreadable state file quarantined"
        }
        # A run whose outcome the supervisor records was a run all the same:
        # its worker, which would have counted it, never got that far (14.2).
        if ($kind -cne 'finished') { & $event $Job 'runs' '1' 'count' }
        if ($kind -ceq 'finished') { & $log 'INFO' "job ${Job}: run $RunId finished ($($Spool.Outcome)), reconciled from its spool file" }
        elseif ($kind -ceq 'timed_out') {
            & $event $Job 'timeouts' '1' 'count'
            & $log 'WARN' "job ${Job}: run $RunId timed out"
        }
        else {
            & $event $Job 'crashes' '1' 'count'
            & $log 'WARN' "job ${Job}: run $RunId crashed: worker vanished without an outcome"
            $sv.Crashed.Add($Job)
        }
        return $true
    }

    # A run is over, and its outcome could not be written (21): the job is
    # held, as for an uncertain run, until a tick can write it. A new run
    # started meanwhile would write the job's one state file over the
    # outcome that is still to be recorded. What $account returns for it.
    $unwritten = {
        param([string]$Job, [string]$RunId, $St)
        $sv.Uncertain.Add("${Job}: run $RunId is over, but its outcome could not be written; held until it can be")
        & $event $Job 'uncertain' '1' 'gauge'
        return @{ Active = 'running'; State = $St; Held = $true; Unwritten = $true }
    }

    # A job's recovery record (11.4). Not written, the hold is still made,
    # from the evidence, at every tick: only what the record keeps between
    # ticks is lost (first_seen). Returns whether it was written: under
    # replace, nothing is started beside a run with no record.
    $recWrite = {
        param([string]$Job, [string]$RunId, [string]$Conclusion, [string]$Reason, [string]$Policy, $Rec)
        try { Write-VigilRecoveryRecord $sv.State $Job $RunId $Conclusion $Reason $Policy $Rec $sv.Epoch; return $true }
        catch { & $log 'WARN' "job ${Job}: its recovery record could not be written (a full disk?): $(Join-Path $sv.State "recovery\$Job.recovery")" }
        return $false
    }

    # A run was uncertain, and under on_uncertain = replace a run has been
    # started beside it since (11.4): it is set aside. The job's state file
    # is the later run's, so nothing of this one is derived again: it stays
    # uncertain, and is reported at every tick, for as long as its token is
    # held or a process carries its run id, or either cannot be told. Then
    # it is over, and is concluded without the state file. vigil resolve
    # concludes it sooner. Nothing is killed. $Rec is its record and $St the
    # job's state, as just read. Returns $true while it stays set aside,
    # $false once it has been concluded. The job's on_uncertain is read at
    # every tick, as for any uncertain run: no longer replace, it holds the
    # job while this run is uncertain ($sv.AsideHeld), and manual keeps it
    # held once the run is over, until vigil resolve.
    $asideRun = {
        param([string]$Job, [string]$RunId, $Rec, $St)
        $token = Join-Path $sv.State "locks\$Job.$RunId.token"
        $policy = 'wait'
        foreach ($row in (Get-VigilEffectiveJob -Index $sv.Index -Id $Job)) { if ($row.Key -ceq 'on_uncertain') { $policy = $row.Value } }
        $over = ''
        # Its worker ended the run, and marked the token it could not delete
        # as concluded: a program the job left running holds it (4.3). What
        # holds a marked token is no evidence of the run, so it is over as
        # soon as its worker has gone, as it is on Linux and macOS, where the
        # token is deleted (backlog 85).
        $marked = [System.IO.File]::Exists(($token -replace '\.token$', '.resolved'))
        if ($Rec.ResolvedAt) { $over = 'resolved' }
        elseif (($marked -or (Test-VigilFileHeld $token) -ceq 'no') -and (Test-VigilRunProcess $RunId) -ceq 'no') { $over = 'evidence' }
        # The state file can still be this run's for a moment: the run
        # started beside it has not written its own yet. Nothing is
        # concluded then, or the conclusion and that run's first write would
        # cross in the one file: the next tick finds the later run's state,
        # or, that run never having started, this one as the job's latest
        # again.
        if ($St.Kind -ceq 'running' -and $St.RunId -ceq $RunId) { $over = '' }
        if (-not $over) {
            # The record keeps saying replace: that is what says this run
            # was set aside, whatever the job's setting is by now.
            [void](& $recWrite $Job $RunId 'uncertain' $Rec.Reason 'replace' $Rec)
            $sv.Uncertain.Add("${Job}: $($Rec.Reason)")
            & $event $Job 'uncertain' '1' 'gauge'
            if ($policy -ceq 'replace') { [void]$sv.Replacing.Add($Job); $sv.Asides[$Job] = $RunId } else { $sv.AsideHeld = $true }
            return $true
        }
        $spool = Find-VigilSpoolOutcome $sv.Spool $Job $RunId
        $marker = Join-Path $sv.State "locks\$Job.$RunId.timeout"
        if ($St.Kind -ceq 'final' -and $St.RunId -ceq $RunId) { $how = $St.Status }
        elseif ($marked -or -not [System.IO.File]::Exists($token)) {
            # A worker removes its token as the last thing it does (4.3), or
            # marks one it cannot remove: this one ended its run itself, and
            # counted it in its own events. It did not write its state over
            # the later run's (12.3).
            $how = 'ended by its worker'
        }
        # Its token is still there, so its events are too (4.5).
        elseif ($spool.Found) { $how = "$($spool.Outcome), by its events" }
        else {
            # No outcome anywhere: crashed, or timed out, counted and said
            # as for any run, and not written.
            $how = if ([System.IO.File]::Exists($marker)) { 'timed out' } else { 'crashed' }
            [void](& $record $Job $RunId 'crashed' $St $spool '' -Apart)
        }
        # A process still alive holds its token, which cannot be deleted
        # then: marked concluded instead, as vigil resolve's is, and deleted
        # with its mark once let go.
        if ([System.IO.File]::Exists($token)) {
            try { [System.IO.File]::Delete($token) }
            catch { try { [System.IO.File]::WriteAllText(($token -replace '\.token$', '.resolved'), '') } catch { } }
        }
        $gone = @($marker, (Join-Path $sv.State "recovery\$Job.resolved"))
        if ($over -ceq 'resolved' -or $policy -cne 'manual') { $gone += Join-Path $sv.State "recovery\$Job.recovery" }
        foreach ($f in $gone) {
            if ([System.IO.File]::Exists($f)) { try { [System.IO.File]::Delete($f) } catch { } }
        }
        if ($over -ceq 'resolved') { & $log 'INFO' "job ${Job}: uncertain run $RunId concluded, resolved by $($Rec.ResolvedBy)" }
        elseif ($policy -ceq 'manual') {
            # The job is manual by now: its record stays, as a manual one,
            # and holds the job from here until vigil resolve.
            $how = if ($how -ceq 'crashed' -or $how -ceq 'timed out') { 'crashed' } else { 'finished' }
            [void](& $recWrite $Job $RunId $how $Rec.Reason 'manual' $Rec)
            & $log 'INFO' "job ${Job}: uncertain run $RunId is over ($how); the job is held until vigil resolve (on_uncertain = manual)"
        }
        else { & $log 'INFO' "job ${Job}: uncertain run $RunId is over ($how); the job's runs are no longer possible duplicates" }
        return $false
    }

    # Accounts for a job (11.3). Returns @{ Active; State; Held }, Held when
    # the job is held (11.4). A run set aside can hold its job whatever its
    # latest run is doing: once the job's on_uncertain is no longer replace.
    $account = {
        param([string]$Job)
        $sv.AsideHeld = $false
        $acc = & $accountLatest $Job
        if ($sv.AsideHeld) { $acc.Active = 'running'; $acc.Held = $true }
        return $acc
    }

    # Accounts for a job's latest run, and before it for a run set aside.
    $accountLatest = {
        param([string]$Job)
        $locks = Join-Path $sv.State 'locks'
        $launch = $null; $token = $null; $own = $null
        # A run that was uncertain under on_uncertain = replace, and beside
        # which another has been started since, is not the job's latest run
        # any more: it is set aside (11.4), accounted for apart, and its
        # token is not the one looked at here.
        $rec = Read-VigilRecoveryRecord $sv.State $Job
        $aside = ''
        if ($rec.Policy -ceq 'replace' -and $rec.Conclusion -ceq 'uncertain') { $aside = $rec.RunId }
        if ([System.IO.Directory]::Exists($locks)) {
            $launch = @([System.IO.Directory]::GetFiles($locks, "$Job.*.launch"))[0]
            $fin = $null
            foreach ($t in [System.IO.Directory]::GetFiles($locks, "$Job.*.token")) {
                # A held token its worker did not mark: the worker was ended
                # between its final state and the mark, or could not write the
                # mark. Its run's final state is there and no process carries
                # its run id: it is marked here, as its worker would have, and
                # is then a concluded run's (4.3). It held the run for as long
                # as the program that has it lived (backlog 86).
                if (-not [System.IO.File]::Exists(($t -replace '\.token$', '.resolved'))) {
                    if ($null -eq $fin) { $fin = Read-VigilRunState (Join-Path $sv.State "jobs\$Job.state") }
                    $trid = [System.IO.Path]::GetFileName($t).Substring($Job.Length + 1) -replace '\.token$', ''
                    if ($fin.Kind -ceq 'final' -and $fin.RunId -ceq $trid -and (Test-VigilRunProcess $trid) -ceq 'no' -and (Test-VigilFileHeld $t) -ceq 'yes') {
                        try { [System.IO.File]::WriteAllText(($t -replace '\.token$', '.resolved'), '') } catch { }
                    }
                }
                # The token of a run vigil resolve concluded while its worker
                # still held it (11.4): never concluded again, and deleted with
                # its mark once let go.
                $done = $t -replace '\.token$', '.resolved'
                if ([System.IO.File]::Exists($done)) {
                    try { [System.IO.File]::Delete($t); [System.IO.File]::Delete($done) } catch { }
                    continue
                }
                if ($aside -and [System.IO.Path]::GetFileName($t) -ceq "$Job.$aside.token") { $own = $t; continue }
                if (-not $token) { $token = $t }
            }
            # A mark whose token went another way is nobody's, and goes: vigil
            # resolve marked a token its worker then deleted itself, or a
            # worker's delete failed on a moment's open of the token, which
            # the supervisor then deleted by its ordinary path. Such a mark
            # stayed for good (backlog 86). A mark is written only beside a
            # token that is there.
            foreach ($m in [System.IO.Directory]::GetFiles($locks, "$Job.*.resolved")) {
                if (-not [System.IO.File]::Exists(($m -replace '\.resolved$', '.token'))) { try { [System.IO.File]::Delete($m) } catch { } }
            }
        }
        $st = Read-VigilRunState (Join-Path $sv.State "jobs\$Job.state")
        if ($aside) {
            # A later run is there when the job has a launch record or a
            # token of another run, or its state file names another.
            if (($launch -and [System.IO.Path]::GetFileName($launch) -cne "$Job.$aside.launch") -or $token -or
                (($st.Kind -ceq 'running' -or $st.Kind -ceq 'final') -and $st.RunId -cne $aside)) {
                if (-not (& $asideRun $Job $aside $rec $st)) { $aside = '' }
            }
            else {
                # No run since: it is still the job's latest, and looked at
                # as one.
                if ($own) { $token = $own }
                $aside = ''
            }
        }
        $lstate = 'none'; $tstate = 'none'; $boot = 'same'; $proc = '-'; $rid = ''
        if ($launch) {
            $rid = [System.IO.Path]::GetFileName($launch).Substring($Job.Length + 1) -replace '\.launch$', ''
            $epoch = ''; $lboot = ''; $unread = $false
            # A worker holds the record exclusively while it claims it, then
            # deletes it: either makes the read fail, and both mean held.
            try { $llines = [System.IO.File]::ReadAllLines($launch) } catch { $llines = @(); $unread = $true }
            foreach ($l in $llines) {
                if ($l -cmatch '^launch_epoch *= *(\S*)') { $epoch = $Matches[1] }
                elseif ($l -cmatch '^boot_id *= *(\S*)') { $lboot = $Matches[1] }
            }
            # An age that cannot be read is treated as past the grace: the run id is
            # looked for, and the launch is held while anything carries it.
            if (-not (Test-VigilNumber $epoch)) { $epoch = '' }
            if ($unread) { $lstate = 'held' }
            elseif ($lboot -and $lboot -cne $sv.Boot) { $lstate = 'prevboot' }
            elseif ($epoch -and ($sv.Epoch - [long]$epoch) -lt $Script:VigilLaunchGrace) {
                # A young launch is never opened: probing it could make a
                # claiming worker's exclusive open fail.
                $lstate = 'young'
            }
            elseif ((Test-VigilFileHeld $launch) -ceq 'yes') { $lstate = 'held' }
            else { $lstate = 'old'; $proc = Test-VigilRunProcess $rid }
        }
        else {
            if ($token) {
                $rid = [System.IO.Path]::GetFileName($token).Substring($Job.Length + 1) -replace '\.token$', ''
                $h = Test-VigilFileHeld $token
                if ($h -ceq 'yes') { $tstate = 'held' } elseif ($h -ceq 'no') { $tstate = 'free' } else { $tstate = 'free'; $proc = 'error' }
                # A worker writes its final state, then lets go of the token:
                # read after, or a run ending just now looks crashed.
                if ($tstate -cne 'held') { $st = Read-VigilRunState (Join-Path $sv.State "jobs\$Job.state") }
            }
            else { $rid = $st.RunId }
            # A readable state of an earlier run says nothing about this one.
            if (($st.Kind -ceq 'running' -or $st.Kind -ceq 'final') -and $st.RunId -cne $rid) { $st.Kind = 'missing' }
            if ($st.Boot -and $st.Boot -cne $sv.Boot -and $st.Kind -cne 'missing') { $boot = 'changed' }
            if ($proc -ceq '-' -and $tstate -cne 'held' -and $boot -ceq 'same' -and
                ($tstate -cne 'none' -or $st.Kind -ceq 'running' -or $st.Kind -ceq 'unreadable')) {
                $proc = Test-VigilRunProcess $rid
            }
        }
        $spool = Find-VigilSpoolOutcome $sv.Spool $Job $rid
        $c = Get-VigilRecoveryConclusion -Launch $lstate -Token $tstate -Process $proc -Boot $boot -State $st.Kind `
            -Spool $(if ($spool.Found) { 'yes' } else { 'no' })
        $active = '-'
        $reason = ''
        if ($c -ceq 'alive' -and $st.Kind -ceq 'running' -and $st.Deadline -and $sv.Epoch -ge [long]$st.Deadline) {
            # The run may have ended since this tick looked: its worker sent the
            # kill, recorded the run and let go of the token. Then it is left
            # alone, and the next tick concludes it from its final state (backlog
            # 60). Otherwise: never kill what cannot be proven to be the run's
            # (VIGIL-007).
            if (-not (& $timeout $Job $rid $st) -and (Test-VigilFileHeld $token) -cne 'no') {
                $c = 'uncertain'
                $reason = "past max_runtime, but its job process cannot be proven to be the run's"
            }
        }
        if ($c -ceq 'uncertain' -and -not $reason) { $reason = 'its liveness cannot be established: a probe failed or the evidence conflicts' }

        # Uncertain runs (11.4): a supervisor-owned recovery record holds the
        # job, survives restarts, and is resolved by the evidence or by
        # vigil resolve.
        $recPath = Join-Path $sv.State "recovery\$Job.recovery"
        $rec = Read-VigilRecoveryRecord $sv.State $Job
        # The record of a run set aside is that run's, not this one's.
        if ($aside) { $rec = @{ RunId = ''; Conclusion = ''; Reason = ''; First = ''; Policy = ''; ResolvedBy = ''; ResolvedAt = '' } }
        $hold = $false
        if ($c -ceq 'uncertain' -and $aside) {
            # One run is started beside an uncertain one, never a third
            # beside two: this one holds the job, as wait does, until the
            # run set aside is over or resolved (11.4). The record stays
            # that run's, so this hold is made from the evidence at every
            # tick, and said once by each supervisor process.
            if ($sv.TooSaid.Add("$Job.$rid")) {
                & $log 'WARN' "job ${Job}: run $rid is uncertain too ($reason), while run $aside, replaced before it, still is: the job is held until that one is over or resolved (on_uncertain = replace starts one run beside an uncertain one, not a third)"
            }
            $sv.Uncertain.Add("${Job}: run $rid is uncertain too ($reason); held until run $aside, replaced before it, is over or resolved")
            return @{ Active = 'running'; State = $st; Held = $true }
        }
        if ($c -ceq 'uncertain') {
            if ($rec.ResolvedAt -and $rec.RunId -ceq $rid) {
                # An operator confirmed the run is over. Nothing is killed.
                if ($st.Kind -cne 'final') {
                    $written = if ($spool.Found) { & $record $Job $rid 'finished' $st $spool }
                    else { & $record $Job $rid 'crashed' $st $spool "concluded by vigil resolve ($($rec.ResolvedBy))" }
                    # Not written, not concluded: everything is left as it was.
                    if (-not $written) { return (& $unwritten $Job $rid $st) }
                }
                # A worker still alive holds its token, which cannot be deleted
                # then: marked concluded instead, so it is never concluded again.
                if ($token) {
                    try { [System.IO.File]::Delete($token) }
                    catch { try { [System.IO.File]::WriteAllText(($token -replace '\.token$', '.resolved'), '') } catch { } }
                }
                foreach ($f in @((Join-Path $sv.State "locks\$Job.$rid.timeout"), $recPath, (Join-Path $sv.State "recovery\$Job.resolved"))) {
                    if ([System.IO.File]::Exists($f)) { try { [System.IO.File]::Delete($f) } catch { } }
                }
                & $log 'INFO' "job ${Job}: uncertain run $rid concluded, resolved by $($rec.ResolvedBy)"
                return @{ Active = '-'; State = $st }
            }
            $policy = 'wait'
            foreach ($row in (Get-VigilEffectiveJob -Index $sv.Index -Id $Job)) { if ($row.Key -ceq 'on_uncertain') { $policy = $row.Value } }
            if ($rec.RunId -cne $rid) { $rec.First = '' }
            if (-not $rec.First) { & $log 'WARN' "job ${Job}: run $rid is uncertain ($reason); holding it, killing nothing (on_uncertain = $policy)" }
            $recorded = & $recWrite $Job $rid 'uncertain' $reason $policy $rec
            $sv.Uncertain.Add("${Job}: $reason")
            & $event $Job 'uncertain' '1' 'gauge'
            # Not recorded, not replaced (21): once a run has been started
            # beside this one, the record is all that tells the two apart.
            $replace = $policy -ceq 'replace' -and $recorded
            if ($replace) { [void]$sv.Replacing.Add($Job); $sv.Asides[$Job] = $rid } else { $active = 'running' }
            return @{ Active = $active; State = $st; Held = (-not $replace) }
        }
        if ($rec.RunId) {
            if ($rec.Policy -ceq 'manual' -and -not $rec.ResolvedAt) {
                # The evidence cleared; the run is concluded below, but the job
                # stays held until an operator confirms it (11.4).
                $hold = $true
            }
            else {
                if ($rec.ResolvedAt) { & $log 'INFO' "job ${Job}: hold on run $($rec.RunId) released, resolved by $($rec.ResolvedBy)" }
                foreach ($f in @($recPath, (Join-Path $sv.State "recovery\$Job.resolved"))) {
                    if ([System.IO.File]::Exists($f)) { try { [System.IO.File]::Delete($f) } catch { } }
                }
            }
        }

        switch ($c) {
            { $_ -ceq 'alive' -or $_ -ceq 'launching' } {
                $active = 'running'
                # Orphaned (11.3): the token is held, so the run lives, but its
                # worker is gone: its job, which inherited the token, still runs.
                # No replacement while it does; when it ends, the run is
                # concluded like any whose worker vanished. A worker's process
                # id taken by another process since only hides this report.
                if ($c -ceq 'alive' -and $tstate -ceq 'held' -and $st.Kind -ceq 'running' -and $st.WorkerPid -cmatch '^[0-9]+$' -and
                    -not (Get-Process -Id ([int]$st.WorkerPid) -ErrorAction SilentlyContinue)) {
                    if ($st.WorkerPid -ceq $st.JobPid) {
                        # Vigil's own worker is its own job: what lives on is
                        # something it started.
                        $sv.Orphaned.Add("${Job}: run $rid, its worker (pid $($st.WorkerPid)) is gone, but processes it started still hold the run, so it is not started again until they end")
                    } else {
                        $sv.Orphaned.Add("${Job}: run $rid, its worker (pid $($st.WorkerPid)) is gone; its job (pid $($st.JobPid)) still runs, so it is not started again until it ends")
                    }
                }
            }
            'abandon' {
                # Abandon by taking the launch record as a worker takes it: an
                # open that shares it with nobody, and here deletes it on close.
                # Windows refuses it while a worker holds the record, and there is
                # nothing to open once a worker has claimed it and removed it, so
                # only one of the two can win (11.2). A plain delete would succeed
                # on a record a worker had just claimed, and call a run that is
                # starting abandoned (R-2).
                try {
                    $taken = New-Object System.IO.FileStream -ArgumentList $launch, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]::None), 1, ([System.IO.FileOptions]::DeleteOnClose)
                    $taken.Dispose()
                    & $event $Job 'abandoned_launches' '1' 'count'
                    & $log 'WARN' "job ${Job}: launch $rid abandoned: its worker never claimed it"
                }
                catch { $active = 'running' }
            }
            { $_ -ceq 'finished' -or $_ -ceq 'crashed' } {
                # Not written, not concluded (21): its token and marker stay,
                # and with them its events (4.5), so the next tick finds
                # what this one found.
                if ($st.Kind -cne 'final' -and -not (& $record $Job $rid $c $st $spool)) { return (& $unwritten $Job $rid $st) }
                if ($token) { try { [System.IO.File]::Delete($token) } catch { } }
                $marker = Join-Path $sv.State "locks\$Job.$rid.timeout"
                if ([System.IO.File]::Exists($marker)) { try { [System.IO.File]::Delete($marker) } catch { } }
            }
        }
        $held = $false
        if ($hold) {
            # The run the job is held for is the one just accounted for, or
            # one that was set aside and has been concluded (11.4): that one
            # keeps how it ended, whatever the job's latest run is doing.
            $how = if ($rec.RunId -ceq $rid) { $c } else { $rec.Conclusion }
            if ($how -cne 'alive' -and $how -cne 'launching') {
                [void](& $recWrite $Job $rec.RunId $how $rec.Reason 'manual' $rec)
                $held = $true
            }
            $active = 'running'
            $sv.Uncertain.Add("${Job}: run $($rec.RunId) $how; held until vigil resolve (on_uncertain = manual)")
            & $event $Job 'uncertain' '1' 'gauge'
        }
        return @{ Active = $active; State = $st; Held = $held }
    }

    # Stops a run past its deadline (10.3, 11.5, 11.6), only once its job
    # process is proven to be the run's: its PID, name and start time match
    # the state file and, while the worker lives, its parent is the worker.
    # A marker written first tells the worker its job timed out. Windows has
    # no TERM for console programs: the process tree is ended at once.
    $timeout = {
        param([string]$Job, [string]$RunId, $St)
        $proven = $false
        try {
            $p = Get-VigilProcessInfo ([int]$St.JobPid)
            if ($p -and $St.JobName -and $p.Name -ieq $St.JobName) {
                # Pid, name and start time together: Windows reuses pids quickly, so a pid on
                # its own could belong to something else by now. A second either way allows
                # for rounding. No start time recorded proves nothing (backlog 58).
                $startOk = [bool]$St.JobStart -and ([Math]::Abs((ConvertTo-VigilEpoch $p.Created) - [long]$St.JobStart) -le 1)
                $w = Get-VigilProcessInfo ([int]$St.WorkerPid)
                # The parent is only checked while the worker is still this run's worker: once
                # it has gone, its pid may belong to anything. A command line that cannot be
                # read proves nothing either way, so then the parent must match.
                # The sender is its own job process (4.5): it has no parent to
                # check, only its name and start time, as above.
                $parentOk = (-not $w) -or ($w.CommandLine -and $w.CommandLine -notlike "*--run-id $RunId*") -or ($p.Parent -eq [int]$St.WorkerPid) -or
                    ([int]$St.JobPid -eq [int]$St.WorkerPid)
                $proven = $startOk -and $parentOk
            }
        }
        catch { $proven = $false }
        # Unproven: the caller holds the run as uncertain.
        if (-not $proven) { return $false }
        $marker = Join-Path $sv.State "locks\$Job.$RunId.timeout"
        if (-not [System.IO.File]::Exists($marker)) {
            # The run is ended whether or not its marker can be written: without
            # one its worker records how the job ended, not that it timed out,
            # and the tree is ended again each tick, as supervisor.sh does.
            try { Write-VigilFileAtomic -Path $marker -Text "term_epoch = $($sv.Epoch)`n" }
            catch { & $log 'WARN' "job ${Job}: run ${RunId}: its timeout marker could not be written (a full disk?); its process tree is ended all the same" }
            & $log 'WARN' "job ${Job}: run $RunId passed max_runtime; ending its process tree"
        }
        # Repeated on every tick past the deadline, each time only after the proof
        # above, until the run ends. The proof was of a pid some milliseconds ago:
        # the start time proven goes with it, and is checked again on the
        # process once it is held open, so a pid that has changed hands since is
        # left alone (R-1).
        Stop-VigilProcessTree ([int]$St.JobPid) -Started ([long]$St.JobStart)
        # Every way is tried until the tree is gone; when the first did not
        # end it, why, so a run that outlives its limit says so (backlog 19).
        if ($Script:VigilKillReport) { & $log 'WARN' "job ${Job}: run ${RunId}: $Script:VigilKillReport" }
        return $true
    }

    # Starts a launched run as a detached worker. Throws when its launch
    # record cannot be written. Sets $sv.GaveWay, and starts nothing, when
    # another run of the job was being started at the same moment (8).
    $start = {
        param([string]$Job, [string]$Script)
        $sv.GaveWay = $false
        # Between the tick's look at the job and its launch record: where a
        # run vigil run starts meanwhile is seen only by the launch (8).
        if (-not $Job.StartsWith('vigil_', [System.StringComparison]::Ordinal)) { Invoke-VigilFault 'launch.before_record' }
        $sv.Seq++
        $rid = "$([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ', [System.Globalization.CultureInfo]::InvariantCulture))-$PID-$($sv.Seq)"
        $locks = Join-Path $sv.State 'locks'
        [void](New-Item -ItemType Directory -Force -Path $locks)
        $text = "[launch]`njob           = $Job`nrun_id        = $rid`nboot_id       = $($sv.Boot)`nlaunch_epoch  = $($sv.Epoch)`n"
        # The configuration and script the run uses (16.3, 16.5), whatever is
        # saved or activated while it runs, and the digest it was validated
        # with, so the worker need not validate it again (4.3).
        if ($sv.Mode -ceq 'fetch' -and $sv.First -and $Job -cne 'vigil_fetch') {
            # The last valid local configuration, until the first fetch.
            $text += "config        = $(Join-Path $sv.State 'config.valid')`n"
            if ($sv.ValidSha) { $text += "config_sha256 = $($sv.ValidSha)`n" }
        }
        elseif ($sv.Mode -ceq 'fetch' -and $Job -cne 'vigil_fetch') {
            $text += "config        = $($sv.Active.Config)`n"
            if ($sv.ActiveSha) { $text += "config_sha256 = $($sv.ActiveSha)`n" }
            if ($Script) { $text += "script        = $Script`n" }
        }
        elseif ($sv.Mode -ceq 'local' -and $sv.ValidSha) {
            $text += "config        = $(Join-Path $sv.State 'config.valid')`nconfig_sha256 = $($sv.ValidSha)`n"
        }
        Write-VigilFileAtomic -Path (Join-Path $locks "$Job.$rid.launch") -Text $text
        # Written, then looked for (8): vigil run takes no part in the tick,
        # and may have started a run of the job since this tick accounted
        # for it. Whoever writes second sees the first, and gives way.
        # Vigil's own workers are started by the supervisor alone.
        if (-not $Job.StartsWith('vigil_', [System.StringComparison]::Ordinal) -and
            -not (Test-VigilLaunchAlone -StateDir $sv.State -Job $Job -RunId $rid -Aside $(if ($sv.Replacing.Contains($Job)) { [string]$sv.Asides[$Job] } else { '' }))) {
            try { [System.IO.File]::Delete((Join-Path $locks "$Job.$rid.launch")) } catch { }
            $sv.GaveWay = $true
            return
        }
        Invoke-VigilFault 'launch.after_record'
        $argv = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $App 'vigil.ps1'),
            '-Root', $sv.Root, 'worker', $Job, '--run-id', $rid, '--state-dir', $sv.State)
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $shell
        $psi.Arguments = ($argv | ForEach-Object { ConvertTo-VigilQuotedArg -Arg $_ -Always $false }) -join ' '
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        # Not waited for or tracked: the worker owns the run from here, and later
        # ticks learn how it is doing from the files it writes.
        [void][System.Diagnostics.Process]::Start($psi)
        Invoke-VigilFault 'launch.after_spawn'
        $sv.Running++
        # The forwarder's own starts are not logged: each would give it
        # something new to forward.
        if (@('vigil_sender', 'vigil_logs') -cnotcontains $Job) { & $log 'INFO' "job ${Job}: run $rid started" }
        # Started beside an uncertain run under on_uncertain = replace (11.4).
        if ($sv.Replacing.Contains($Job)) {
            & $event $Job 'possible_duplicates' '1' 'count'
            & $log 'WARN' "job ${Job}: run $rid started beside an uncertain run (on_uncertain = replace)"
        }
    }

    # state\update.state, the last update the configuration asked for.
    $updateRead = {
        $r = @{ Version = ''; Result = ''; Epoch = [long]0; Reason = '' }
        $f = Join-Path $sv.State 'update.state'
        try { $lines = [System.IO.File]::ReadAllLines($f) } catch { return $r }
        foreach ($l in $lines) {
            if ($l -cnotmatch '^(\w+) *= ?(.*)$') { continue }
            switch -CaseSensitive ($Matches[1]) {
                'version' { $r.Version = $Matches[2] }
                'result' { $r.Result = $Matches[2] }
                'epoch' { $e = [long]0; if ([long]::TryParse($Matches[2], [ref]$e)) { $r.Epoch = $e } }
                'reason' { $r.Reason = $Matches[2] }
            }
        }
        return $r
    }

    # Whether vigil_update should run (18.11): [vigil] version names another
    # release than app\VERSION, and that release has not failed, nor failed to
    # download in the last VigilUpdateRetry seconds. @{ Want; Cur }, or $null.
    $updateDue = {
        $want = [string](Get-VigilConfigValue $sv.Parsed 'vigil' 'version' '')
        if (-not $want) { return $null }
        $f = Join-Path $App 'VERSION'
        $cur = if ([System.IO.File]::Exists($f)) { [System.IO.File]::ReadAllText($f).Trim() } else { '' }
        if ($want -ceq $cur) { return $null }
        $r = & $updateRead
        if ($r.Version -ceq $want) {
            if ($r.Result -ceq 'failed') { return $null }
            if ($r.Result -ceq 'unavailable' -and ($sv.Epoch - $r.Epoch) -lt $Script:VigilUpdateRetry) { return $null }
        }
        return @{ Want = $want; Cur = $cur }
    }

    # Logs the outcome of an update once, when vigil_update has written it.
    # What was reported is kept on disk: a successful update is written after
    # the supervisor has reloaded, so by a process that did not start it. An
    # outcome is its epoch, version and result: two can share a second, as a
    # release that fails just after one that succeeded. Before 0.5.1 it was
    # the epoch alone, still taken as seen.
    $updateReport = {
        $r = & $updateRead
        if ($r.Epoch -eq 0) { return }
        $key = "$($r.Epoch) $($r.Version) $($r.Result)"
        $seenFile = Join-Path $sv.State 'update.reported'
        $seen = ''
        try { $seen = [System.IO.File]::ReadAllText($seenFile).Trim() } catch { }
        if ($key -ceq $seen -or "$($r.Epoch)" -ceq $seen) { return }
        Write-VigilFileAtomic -Path $seenFile -Text "$key`n"
        $on = if ($version) { $version } else { 'this version' }
        switch -CaseSensitive ($r.Result) {
            'succeeded' { & $log 'INFO' "Vigil is now $($r.Version), as the configuration asks" }
            'unavailable' { & $log 'WARN' "Vigil $($r.Version), which the configuration asks for, could not be downloaded: $($r.Reason); staying on $on, trying again in $([int]($Script:VigilUpdateRetry / 60)) minutes" }
            'failed' { & $log 'ERROR' "Vigil $($r.Version), which the configuration asks for, could not be installed: $($r.Reason); staying on $on until the configuration names another version" }
        }
    }

    # jobs.log's line (13.2) for a job whose run is accounted active ($Acc):
    # its PID, how long it has run, and how long until max_runtime; a run
    # whose worker has not written its state yet is starting. A job held
    # after its run ended, for vigil resolve, is shown under UNCERTAIN only,
    # and is not a worker.
    $showRunning = {
        param([string]$Job, $Acc, $Status, [string]$Note)
        if ($Acc.Held -and $Acc.State.Kind -cne 'running') { return }
        # A run that is over, whose outcome is still to be written: not a
        # worker either, whatever its state file still says.
        if ($Acc.Unwritten) { return }
        $sv.Running++
        $line = "${Job}: starting"
        if ($Acc.State.Kind -ceq 'running' -and $Acc.State.Started) {
            # The tick's time is read once, at its start, and a run
            # launched by the last tick can start after it: never below 0.
            $for = [Math]::Max([long]0, $sv.Epoch - [long]$Acc.State.Started)
            & $event $Job 'running' "$for" 'gauge'
            $line = "${Job}:"
            if ($Acc.State.JobPid) { $line += " pid $($Acc.State.JobPid)," }
            $line += " running for ${for}s"
            if ($Acc.State.Deadline) {
                $left = [long]$Acc.State.Deadline - $sv.Epoch
                $line += $(if ($left -gt 0) { ", max_runtime in ${left}s" } else { ', past max_runtime' })
            }
        }
        $Status.Running += "$line$Note"
    }

    # The jobs with a run Vigil still answers for, but which this tick did
    # not account for ($Accounted): removed from the configuration, or
    # invalid in it, since the run started. Each is accounted for until its
    # run ends, so it is still held to its max_runtime, and its outcome
    # recorded. Vigil's own workers are accounted for apart.
    $leftover = {
        param($Accounted)
        $found = New-Object 'System.Collections.Generic.List[string]'
        $seen = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($d in @(@('locks', '*.launch'), @('locks', '*.token'), @('recovery', '*.recovery'), @('jobs', '*.state'))) {
            $dir = Join-Path $sv.State $d[0]
            if (-not [System.IO.Directory]::Exists($dir)) { continue }
            foreach ($f in [System.IO.Directory]::GetFiles($dir, $d[1])) {
                $j = [System.IO.Path]::GetFileName($f).Split('.')[0]
                if (-not $j -or $j.StartsWith('vigil_', [System.StringComparison]::Ordinal) -or $Accounted.Contains($j) -or $seen.Contains($j)) { continue }
                if ($d[0] -ceq 'jobs') {
                    $isRunning = $false
                    try { $isRunning = @([System.IO.File]::ReadAllLines($f) | Where-Object { $_ -cmatch '^status *= *running *$' }).Count -gt 0 } catch { }
                    if (-not $isRunning) { continue }
                }
                [void]$seen.Add($j)
                $found.Add($j)
            }
        }
        return , $found
    }

    # A job's state gauges (running, uncertain, file_missing, invalid_config)
    # raised last tick and not this one are sent once as 0, so a backend that
    # keeps a gauge's last value, as the file does, does not keep the 1
    # (14.2). Those raised are kept in state\gauges.raised, so a supervisor
    # that restarts still lowers them; with none kept, the first tick lowers
    # every configured job's.
    $lower = {
        $f = Join-Path $sv.State 'gauges.raised'
        if ($null -eq $sv.RaisedLast) {
            $sv.RaisedLast = New-Object 'System.Collections.Generic.HashSet[string]'
            if ([System.IO.File]::Exists($f)) {
                # -split, not String.Split: its overloads differ between
                # Windows PowerShell and PowerShell 7.
                foreach ($w in ([System.IO.File]::ReadAllText($f) -split '\s+')) { if ($w.Contains(':')) { [void]$sv.RaisedLast.Add($w) } }
            }
            else {
                foreach ($sec in $sv.Parsed.Sections) {
                    if (-not $sec.Name.StartsWith('job.', [System.StringComparison]::Ordinal)) { continue }
                    foreach ($g in 'running', 'uncertain', 'file_missing', 'invalid_config') { [void]$sv.RaisedLast.Add("${g}:$($sec.Name.Substring(4))") }
                }
            }
        }
        foreach ($w in @($sv.RaisedLast | Sort-Object)) {
            if ($sv.Raised.Contains($w)) { continue }
            $i = $w.IndexOf(':')
            & $event $w.Substring($i + 1) $w.Substring(0, $i) '0' 'gauge'
        }
        if (-not $sv.RaisedLast.SetEquals($sv.Raised) -or -not [System.IO.File]::Exists($f)) {
            # Not written, a supervisor that restarts lowers every job's again.
            try { Write-VigilFileAtomic -Path $f -Text ((@($sv.Raised | Sort-Object) -join ' ') + "`n") } catch { }
        }
        $sv.RaisedLast = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($w in $sv.Raised) { [void]$sv.RaisedLast.Add($w) }
    }

    $tick = {
        $now = [DateTimeOffset]::Now
        $sv.Epoch = $now.ToUnixTimeSeconds()
        $sv.Now = $now.ToString('yyyy-MM-ddTHH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) + $now.ToString('zzz').Replace(':', '')
        $sv.Date = $now.ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
        $sv.LogFile = ''
        $sv.Iso = $now.UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        $sv.Events = New-Object 'System.Collections.Generic.List[string]'
        $sv.Raised = New-Object 'System.Collections.Generic.HashSet[string]'
        $sv.Running = 0
        $sv.Uncertain = New-Object 'System.Collections.Generic.List[string]'
        $sv.Replacing = New-Object 'System.Collections.Generic.HashSet[string]'
        # The uncertain run each of those is started beside: its token, and
        # only its, is passed over at the launch (8).
        $sv.Asides = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        $sv.Crashed = New-Object 'System.Collections.Generic.List[string]'
        $sv.Orphaned = New-Object 'System.Collections.Generic.List[string]'
        $status = @{ Running = @(); Waiting = @(); Disabled = @(); Invalid = @(); Last = @(); Missing = @() }
        $accounted = New-Object 'System.Collections.Generic.HashSet[string]'

        [void](& $loadConfig)
        $sv.LogFile = Get-VigilLogFile -Parsed $sv.Parsed -Dir (Join-Path $sv.Logs 'supervisor') -Day $sv.Date

        # Runs waiting for a slot survive a restart (8): a job's cursor has
        # already moved past them, so nothing else would bring them back.
        # Keeps only jobs the active configuration still names.
        $queueFile = Join-Path $sv.State 'pending'
        if (-not $sv.Waiting -and -not $sv.Restored) {
            $sv.Restored = $true
            if ([System.IO.File]::Exists($queueFile)) {
                foreach ($l in [System.IO.File]::ReadAllLines($queueFile)) {
                    if ($l -cnotmatch '^(pending|queued)=(.*)$') { continue }
                    $kind = $Matches[1]
                    foreach ($j in $Matches[2].Split(' ')) {
                        if (-not $j -or -not ($sv.Parsed.Sections | Where-Object { $_.Name -ceq "job.$j" })) { continue }
                        if ($kind -ceq 'queued') { [void]$sv.Queued.Add($j) }
                        elseif (-not $sv.Pending.Contains($j)) { $sv.Pending.Add($j) }
                    }
                }
            }
        }

        # One job's part of the tick: its latest run accounted for, its next
        # slot decided. A scriptblock of its own, so that whatever throws in
        # it is that job's alone (11.3, 21): the tick was one try, and a
        # cursor, a state or a record that could not be written ended it
        # there, for every job after it and for every run's max_runtime
        # (backlog 82).
        $perJob = {
            param([string]$job)
            $inv = @($sv.Records | Where-Object { $_.Kind -ceq 'INVALID' -and $_.Job -ceq $job })
            if ($inv.Count -gt 0) {
                & $event $job 'invalid_config' '1' 'gauge'
                $status.Invalid += "${job}: $($inv[0].Message)"
                return
            }

            [void]$accounted.Add($job)
            $acc = & $account $job
            $active = $acc.Active
            if ($active -ceq 'running') { & $showRunning $job $acc $status '' }
            else {
                # A run held by queue_one is admitted once the active run ends.
                if ($sv.Queued.Remove($job)) { $sv.Pending.Add($job) }
                if ($acc.State.Kind -ceq 'final') {
                    # jobs.log (13.2): its outcome, when it ended, how long it took.
                    $line = "${job}: $($acc.State.Status)"
                    if ($acc.State.Ended) { $line += " at $($acc.State.Ended)" }
                    if ($acc.State.Duration) { $line += ", took $($acc.State.Duration)s" }
                    $status.Last += $line
                }
            }
            if ($sv.Queued.Contains($job)) { $active = 'queued' }
            if ($sv.Pending.Contains($job)) { $active = 'running' }

            # A script from a source that is not cached: FILE MISSING until
            # it is fetched again (16.3, 16.5).
            if (-not (& $scriptOf $job).Ok) {
                & $event $job 'file_missing' '1' 'gauge'
                $status.Missing += $job
                return
            }

            $cfile = Join-Path $sv.State "schedule\$job.cursor"
            $cursor = '-'
            if ([System.IO.File]::Exists($cfile)) { $cursor = ([System.IO.File]::ReadAllText($cfile)).Trim() }
            $d = Get-VigilScheduleDecision -Index $sv.Index -Id $job -Now $sv.Now -Prev $sv.Prev -Cursor $cursor -Active $active
            if ($d.Decision -ceq 'error' -and $cursor -cne '-') {
                # A cursor of the other kind (run_every changed to run_at): new.
                $cursor = '-'
                $d = Get-VigilScheduleDecision -Index $sv.Index -Id $job -Now $sv.Now -Prev $sv.Prev -Cursor $cursor -Active $active
            }
            if ($d.Decision -ceq 'disabled') {
                if ([System.IO.File]::Exists($cfile)) { [System.IO.File]::Delete($cfile) }
                $status.Disabled += $job
                # A run queue_one held for it is not started once the job is
                # disabled: the change applies from the next run (16.1,
                # V-08).
                $wasHeld = $sv.Queued.Remove($job)
                while ($sv.Pending.Remove($job)) { $wasHeld = $true }
                if ($wasHeld) { & $log 'INFO' "job ${job}: the run held for it is dropped: the job is disabled" }
                return
            }
            if ($d.Decision -ceq 'error') { return }
            # The cursor first (7.9): it is what makes a slot dealt with
            # once. A slot whose cursor could not be moved is not dealt with
            # (21): nothing is started, counted or said of it, and the next
            # tick decides it again.
            $dealt = $true
            if ($d.Cursor -cne $cursor) {
                try {
                    [void](New-Item -ItemType Directory -Force -Path (Join-Path $sv.State 'schedule'))
                    Write-VigilFileAtomic -Path $cfile -Text "$($d.Cursor)`n"
                }
                catch {
                    $dealt = $false
                    if (-not $d.Slot -or $d.Slot -ceq '-') { & $log 'WARN' "job ${job}: its schedule cursor could not be written (a full disk?): the next tick looks at the job again" }
                    else { & $log 'WARN' "job ${job}: its schedule cursor could not be written (a full disk?), so slot $($d.Slot) is not dealt with: nothing is started, and the next tick looks at it again" }
                }
            }
            if ($dealt) {
                switch ($d.Decision) {
                    'missed' {
                        & $event $job 'missed' '1' 'count'
                        & $log 'INFO' "job ${job}: slot $($d.Slot) missed"
                    }
                    'skip' {
                        & $event $job 'skipped' '1' 'count'
                        & $log 'INFO' "job ${job}: slot $($d.Slot) skipped: a run is still active"
                    }
                    'run' { $sv.Pending.Add($job) }
                    'queue' { [void]$sv.Queued.Add($job) }
                }
            }
            if ($d.Next -cne '-') { $status.Waiting += "${job}: next $($d.Next)" }
        }
        foreach ($sec in $sv.Parsed.Sections) {
            if (-not $sec.Name.StartsWith('job.', [System.StringComparison]::Ordinal)) { continue }
            if ($sv.Waiting) { break }
            $job = $sec.Name.Substring(4)
            try { & $perJob $job }
            catch { & $log 'WARN' "job ${job}: this tick could not deal with it ($($_.Exception.Message -replace '\s+', ' ')); the tick goes on, and the next looks at it again" }
        }

        # A held run is its job's next run: one whose job has left the
        # configuration, or is invalid in it, is dropped, not started when
        # the active run ends, nor kept for the day the job comes back
        # (16.1, V-08).
        if (-not $sv.Waiting) {
            foreach ($job in @(@($sv.Queued) + @($sv.Pending) | Select-Object -Unique)) {
                if ($accounted.Contains($job)) { continue }
                [void]$sv.Queued.Remove($job)
                while ($sv.Pending.Remove($job)) { }
                & $log 'INFO' "job ${job}: the run held for it is dropped: the job is no longer in the configuration, or invalid in it"
            }
        }

        # Runs of jobs removed from the configuration, or now invalid in it,
        # are still Vigil's: accounted for until they end (11.3), never
        # started again.
        # While the configuration waits for its first fetch no job is
        # scheduled, but a run that was already in progress is Vigil's too:
        # it is accounted for in the same way, each tick, and held to its
        # max_runtime (V-04).
        $why = if ($sv.Waiting) { ' (started before the configuration came to wait for its first fetch)' }
        else { ' (no longer in the configuration, or invalid in it)' }
        foreach ($job in (& $leftover $accounted)) {
            try {
                $acc = & $account $job
                if ($acc.Active -ceq 'running') { & $showRunning $job $acc $status $why }
            }
            catch { & $log 'WARN' "job ${job}: this tick could not deal with it ($($_.Exception.Message -replace '\s+', ' ')); the tick goes on, and the next looks at it again" }
        }

        # Saved before this tick's runs start, so it never names one of them:
        # a crash after a launch then cannot start a held run a second time
        # (backlog 58). The runs about to start are not saved: one a crash
        # stops before its launch is lost, never run twice. The pending= line
        # stays for files written before.
        # Not written, the held runs are still started by this supervisor;
        # one that restarts meanwhile does not know of them.
        try {
            if ($sv.Queued.Count -gt 0) {
                Write-VigilFileAtomic -Path $queueFile -Text "pending=`nqueued=$(@($sv.Queued) -join ' ')`n"
            }
            elseif ([System.IO.File]::Exists($queueFile)) { [System.IO.File]::Delete($queueFile) }
        }
        catch { & $log 'WARN' "the runs held for a slot could not be written (a full disk?): $queueFile" }

        # Admission (8): every due run starts now, oldest first. Vigil sets no
        # limit on how many run at once: the machine is its operator's.
        # The list is emptied before anything starts, and a launch that throws
        # (a disk filling as its record is flushed, a process that cannot be
        # started) is that job's alone: a job already started must never be
        # found in the list by the next tick and started again beside its
        # own run, every tick (V-02). The run that could not be launched is
        # lost, not retried: its slot is dealt with (8).
        $due = $sv.Pending
        $sv.Pending = New-Object 'System.Collections.Generic.List[string]'
        foreach ($job in $due) {
            $sc = & $scriptOf $job
            # A held run admitted while its file is missing (FILE
            # MISSING, above) is dropped. It went without a word
            # (Vigil-Lean, Overlap.lean).
            if (-not $sc.Ok) {
                & $log 'INFO' "job ${job}: its run is not started: its file is missing"
                continue
            }
            try { & $start $job $sc.Path }
            catch {
                & $log 'ERROR' "job ${job}: could not be launched: $($_.Exception.Message -replace '\s+', ' ')"
                continue
            }
            if ($sv.GaveWay) {
                # A run of the job started by vigil run since this tick
                # accounted for it: this slot's run gives way to it (8).
                & $event $job 'skipped' '1' 'count'
                & $log 'INFO' "job ${job}: not started: another run of it is being started (vigil run); this slot's run gives way"
                continue
            }
            $status.Running += "${job}: starting"
        }

        & $event '' 'up' '1' 'gauge'
        & $event '' 'workers' "$($sv.Running)" 'gauge'
        & $event '' 'config_reload_failed' "$($sv.ReloadFailed)" 'gauge'
        # The active revision, and how long since each source was last
        # checked successfully (14.5).
        if (-not $sv.Waiting) {
            $sv.Events.Add("$($sv.Epoch) vigil.config.info 1 gauge $($sv.Tags) revision=$($sv.Revision)")
            if (Test-VigilLogsEnabled -Parsed $sv.Parsed) { $sv.Events.Add("$($sv.Epoch) vigil.logs.enabled 1 gauge $($sv.Tags)") }
        }
        $srcDir = Join-Path $sv.State 'sources'
        if ($sv.Mode -ceq 'fetch' -and [System.IO.Directory]::Exists($srcDir)) {
            foreach ($p in [System.IO.Directory]::GetFiles($srcDir, '*.state')) {
                # One the fetcher is writing at this moment is read at the
                # next tick.
                try {
                    $okAt = @([System.IO.File]::ReadAllLines($p) | Where-Object { $_ -cmatch '^ok_epoch += (0|[1-9][0-9]{0,17})$' } | ForEach-Object { $_ -creplace '^ok_epoch += ', '' })[0]
                    if ($okAt) { $sv.Events.Add("$($sv.Epoch) vigil.source.check_age $($sv.Epoch - [long]$okAt) gauge $($sv.Tags) source=$([System.IO.Path]::GetFileNameWithoutExtension($p))") }
                }
                catch { }
            }
        }
        if (-not $sv.Waiting) { try { & $lower } catch { & $log 'WARN' "the gauges to lower could not be worked out: $($_.Exception.Message -replace '\s+', ' ')" } }
        # With no backend enabled nothing would receive events (4.5): the
        # supervisor writes none of its own, and starts no sender below. Not
        # while it waits for the first fetch (16.5): the configuration that
        # decides is not here yet.
        $toSend = $sv.Waiting -or (Test-VigilBackendEnabled -Parsed $sv.Parsed)
        $incoming = Join-Path $sv.Spool 'incoming'
        [void](New-Item -ItemType Directory -Force -Path $incoming)
        # A spool that cannot be written costs this tick's own metrics, and
        # nothing else (VIGIL-009).
        if ($toSend) {
            $own = Get-VigilOwnEventsPath -Dir $incoming -Epoch $sv.Epoch -Name 'vigil_supervisor'
            try { Write-VigilFileAtomic -Path $own -Text (Get-VigilOwnEventsText -Path $own -Epoch $sv.Epoch -Events $sv.Events) }
            catch { & $log 'WARN' "the supervisor's own events could not be written (a full disk?): $own" }
        }

        # The sender (4.5): one at a time, started once a file in the spool
        # has waited 30 seconds or three ticks, whichever is less, so what
        # arrives meanwhile goes in the same run. It is Vigil's own worker.
        # A file's name starts with its epoch; one whose epoch is in the
        # future (a clock set back) or unreadable has waited long enough.
        # VIGIL_TEST_SENDER_BATCH takes the wait's place in the tests (22.4.8).
        try {
            $acc = & $account 'vigil_sender'
            if ($acc.Active -ceq '-' -and -not $toSend) {
                # Nothing would receive them: what a sender would take is deleted
                # instead, a run's events once the run is concluded (until then
                # its file may be the only record of how it ended, 4.3, 11.3), and
                # what a backend since removed left queued.
                foreach ($f in [System.IO.Directory]::GetFiles($incoming, '*.events')) {
                    $stem = [System.IO.Path]::GetFileNameWithoutExtension($f)
                    $stem = $stem.Substring($stem.IndexOf('-') + 1)
                    $dash = $stem.IndexOf('-')
                    if ($dash -gt 0 -and (Test-VigilRunUnconcluded -StateDir $sv.State -Job $stem.Substring(0, $dash) -RunId $stem.Substring($dash + 1))) { continue }
                    try { [System.IO.File]::Delete($f) } catch { }
                }
                foreach ($d in @((Join-Path $sv.Spool 'fanout'), (Join-Path $sv.Spool 'backends'))) {
                    if (-not [System.IO.Directory]::Exists($d)) { continue }
                    foreach ($e in [System.IO.Directory]::GetFileSystemEntries($d)) {
                        try { if ([System.IO.Directory]::Exists($e)) { [System.IO.Directory]::Delete($e, $true) } else { [System.IO.File]::Delete($e) } } catch { }
                    }
                }
            }
            elseif ($acc.Active -ceq '-' -and $sv.Waiting) {
                # Waiting for the first fetch, no sender is started (16.5), and
                # only a sender keeps the spool within its limits. What has
                # waited longer than max_age (4.5) is dropped here instead, so
                # the spool is bounded however long the sources stay away
                # (VIGIL-014). A run's events stay while the run is not
                # concluded, as above. A file's name starts with its epoch; one
                # that cannot be read is left for the sender, which counts what
                # it drops.
                $maxAgeText = [string](Get-VigilConfigValue $sv.Parsed 'spool' 'max_age' '6h')
                $maxAge = ConvertFrom-VigilDuration $maxAgeText
                if ($maxAge -gt 0) {
                    $aged = 0
                    foreach ($f in [System.IO.Directory]::GetFiles($incoming, '*.events')) {
                        $stem = [System.IO.Path]::GetFileNameWithoutExtension($f)
                        $dash = $stem.IndexOf('-')
                        if ($dash -lt 1 -or $stem.Substring(0, $dash) -cnotmatch '^(0|[1-9][0-9]{0,17})\z') { continue }
                        if ([long]$stem.Substring(0, $dash) -ge $sv.Epoch - $maxAge) { continue }
                        $stem = $stem.Substring($dash + 1)
                        $dash = $stem.IndexOf('-')
                        if ($dash -gt 0 -and (Test-VigilRunUnconcluded -StateDir $sv.State -Job $stem.Substring(0, $dash) -RunId $stem.Substring($dash + 1))) { continue }
                        try { [System.IO.File]::Delete($f); $aged++ } catch { }
                    }
                    if ($aged -gt 0 -and -not $sv.AgedSaid) {
                        $sv.AgedSaid = $true
                        & $log 'INFO' "waiting for the first fetch: events older than max_age ($maxAgeText) are dropped from the spool until a sender can run"
                    }
                }
            }
            elseif ($acc.Active -ceq '-' -and -not $sv.Waiting) {
                $batch = [Math]::Min(30, 3 * $sv.Tick)
                if ($env:VIGIL_TEST_SENDER_BATCH -cmatch '^[0-9]+$') { $batch = [long]$env:VIGIL_TEST_SENDER_BATCH }
                $dirs = New-Object 'System.Collections.Generic.List[string]'
                $dirs.Add((Join-Path $sv.Spool 'incoming'))
                $dirs.Add((Join-Path $sv.Spool 'fanout'))
                $be = Join-Path $sv.Spool 'backends'
                if ([System.IO.Directory]::Exists($be)) { foreach ($d in [System.IO.Directory]::GetDirectories($be)) { $dirs.Add($d) } }
                $due = $false
                foreach ($d in $dirs) {
                    if (-not [System.IO.Directory]::Exists($d)) { continue }
                    foreach ($f in [System.IO.Directory]::GetFiles($d, '*.events')) {
                        $name = [System.IO.Path]::GetFileName($f)
                        $dash = $name.IndexOf('-')
                        # As supervisor.sh reads it: digits, no leading zero, at
                        # most 18 of them, or it is unreadable.
                        if ($dash -lt 1 -or $name.Substring(0, $dash) -cnotmatch '^(0|[1-9][0-9]{0,17})\z') { $due = $true; break }
                        $e = [long]$name.Substring(0, $dash)
                        if ($e -gt $sv.Epoch -or $sv.Epoch - $e -ge $batch) { $due = $true; break }
                    }
                    if ($due) { break }
                }
                if ($due) { & $start 'vigil_sender' }
            }
        }
        catch { & $log 'WARN' "the sender could not be started: $($_.Exception.Message -replace '\s+', ' ')" }

        # The fetcher (16.5): like the sender, one at a time, started apart
        # from the jobs, so a slow source never delays a tick.
        try {
            # Where the configuration is local again, for as long as
            # anything is left of the sources it no longer has: the
            # fetcher forgets them. It was not started any more, and the
            # last source taken out left its cache and its state for good
            # (16.5, backlog 86).
            $leftOver = $false
            if ($sv.Mode -cne 'fetch') {
                $srcDir = Join-Path $sv.State 'sources'
                $cacheDir = Join-Path $Root 'cache'
                $leftOver = ([System.IO.Directory]::Exists($srcDir) -and @([System.IO.Directory]::GetFiles($srcDir, '*.state')).Count -gt 0) -or
                    ([System.IO.Directory]::Exists($cacheDir) -and @([System.IO.Directory]::GetFileSystemEntries($cacheDir)).Count -gt 0)
            }
            if ($sv.Mode -ceq 'fetch' -or $leftOver) {
                $acc = & $account 'vigil_fetch'
                if ($acc.Active -ceq '-' -and (& $fetchDue)) { & $start 'vigil_fetch' }
            }
        }
        catch { & $log 'WARN' "the fetcher could not be started: $($_.Exception.Message -replace '\s+', ' ')" }

        # Vigil's own version (18.11): the same again, when the configuration
        # names another release than the one installed.
        try {
            & $updateReport
            if (-not $sv.Waiting) {
                $u = & $updateDue
                if ($u) {
                    $acc = & $account 'vigil_update'
                    if ($acc.Active -ceq '-') {
                        $from = if ($u.Cur) { $u.Cur } else { '(no release)' }
                        & $log 'INFO' "updating Vigil $from to $($u.Want), as the configuration asks"
                        & $start 'vigil_update'
                    }
                }
            }
        }
        catch { & $log 'WARN' "Vigil's own update could not be looked at: $($_.Exception.Message -replace '\s+', ' ')" }

        # Retention (13.1): at the start, then once a day.
        try {
            $day = [long][Math]::Floor($sv.Epoch / 86400)
            if (-not $sv.Waiting -and $sv.Retained -ne $day) {
                $sv.Retained = $day
                $n = Remove-VigilOldLogs -Parsed $sv.Parsed -LogDir $sv.Logs -Epoch $sv.Epoch -StateDir $sv.State
                if ($n -gt 0) { & $log 'INFO' "retention: deleted $n old log files" }
            }
        }
        catch { & $log 'WARN' "retention could not be made: $($_.Exception.Message -replace '\s+', ' ')" }

        # The log forwarder (13.4.3): the same again, on its own schedule.
        try {
            if (-not $sv.Waiting -and (Test-VigilLogsEnabled -Parsed $sv.Parsed)) {
                $acc = & $account 'vigil_logs'
                if ($acc.Active -ceq '-' -and (& $logsDue)) { & $start 'vigil_logs' }
            }
        }
        catch { & $log 'WARN' "the log forwarder could not be started: $($_.Exception.Message -replace '\s+', ' ')" }

        # jobs.log (13.2), rewritten every tick. One that cannot be written
        # leaves the last one there, and it is said (21).
        try {
            $sb = New-Object System.Text.StringBuilder
            [void]$sb.Append("Vigil $($sv.Instance) at $($sv.Iso)`r`n")
            if ($sv.ReloadFailed) { [void]$sb.Append("`r`nCONFIGURATION REJECTED - the last valid configuration is active`r`n") }
            if ($sv.Mode -ceq 'fetch') {
                [void]$sb.Append("`r`nSOURCES`r`n")
                # A configuration was active, and its stored copy cannot
                # be used: not a first fetch, and said as what it is.
                if ($sv.Waiting -and $sv.Why) { [void]$sb.Append("  waiting for a fetch: the stored configuration is $($sv.Why)`r`n") }
                elseif ($sv.Waiting) { [void]$sb.Append("  waiting for the first fetch`r`n") }
                elseif ($sv.First) { [void]$sb.Append("  waiting for the first fetch: the last valid configuration stays active`r`n") }
                else { [void]$sb.Append("  revision $($sv.Revision) ($($sv.Active.Origin))`r`n") }
                $fst = Join-Path $sv.State 'jobs\vigil_fetch.state'
                if ([System.IO.File]::Exists($fst)) {
                    $fl = [System.IO.File]::ReadAllLines($fst)
                    if (@($fl | Where-Object { $_ -cmatch '^status +=( failed)$' }).Count -gt 0) {
                        $why = @($fl | Where-Object { $_ -cmatch '^reason +=' } | ForEach-Object { $_ -creplace '^reason +=\s?', '' })[0]
                        [void]$sb.Append("  last fetch failed: $why`r`n")
                    }
                }
            }
            # Only while this is not the release the configuration asks for (18.11).
            $uw = [string](Get-VigilConfigValue $sv.Parsed 'vigil' 'version' '')
            $uc = if ([System.IO.File]::Exists((Join-Path $App 'VERSION'))) { [System.IO.File]::ReadAllText((Join-Path $App 'VERSION')).Trim() } else { '' }
            if ($uw -and $uw -cne $uc) {
                $shown = if ($uc) { $uc } else { 'a copy from the repository' }
                [void]$sb.Append("`r`nVERSION`r`n  the configuration asks for $uw; this is $shown`r`n")
                $ur = & $updateRead
                if ($ur.Version -ceq $uw) {
                    if ($ur.Result -ceq 'failed') { [void]$sb.Append("  could not be installed: $($ur.Reason); not tried again until the version changes`r`n") }
                    elseif ($ur.Result -ceq 'unavailable') { [void]$sb.Append("  could not be downloaded: $($ur.Reason); trying again`r`n") }
                }
            }
            foreach ($s in @(@('FILE MISSING', $status.Missing), @('UNCERTAIN', $sv.Uncertain), @('CRASHED', $sv.Crashed), @('ORPHANED', $sv.Orphaned), @('INVALID', $status.Invalid),
                    @('RUNNING', $status.Running), @('WAITING', $status.Waiting),
                    @('DISABLED', $status.Disabled), @('LAST RUN', $status.Last))) {
                if (@($s[1]).Count -eq 0) { continue }
                [void]$sb.Append("`r`n$($s[0])`r`n")
                foreach ($item in $s[1]) { [void]$sb.Append("  $item`r`n") }
            }
            $dir = Join-Path $sv.Logs 'supervisor'
            [void](New-Item -ItemType Directory -Force -Path $dir)
            Write-VigilFileAtomic -Path (Join-Path $dir 'jobs.log') -Text $sb.ToString()
        }
        catch { & $log 'WARN' "jobs.log could not be written (a full disk?): $(Join-Path $sv.Logs 'supervisor\jobs.log'): $($_.Exception.Message -replace '\s+', ' ')" }
    }

    $sv.Iso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $sv.Date = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    if (-not (& $loadConfig)) {
        [Console]::Error.WriteLine("vigil: $($sv.Error)")
        foreach ($l in $sv.Report) { [Console]::Error.WriteLine("  $l") }
        return 1
    }

    # One supervisor per state directory (12.4).
    try {
        # Share mode Read: anyone can read the pid inside, but no second supervisor
        # can open it for writing. The check and the claim are one step.
        $lock = [System.IO.File]::Open((Join-Path $sv.State 'supervisor.lock'), 'OpenOrCreate', 'ReadWrite', 'Read')
    }
    catch {
        [Console]::Error.WriteLine("vigil: another supervisor owns $($sv.State)")
        return 1
    }
    try {
        $lock.SetLength(0)
        $bytes = [System.Text.Encoding]::ASCII.GetBytes("pid = $PID`r`n")
        $lock.Write($bytes, 0, $bytes.Length)
        $lock.Flush()
        # Temporary files a killed supervisor left mid-write (12.3). The
        # supervisor writes these, and it now holds the lock. A launch
        # record's may also be vigil run's, which takes no lock, so one in
        # flight could go with them.
        foreach ($p in @(@((Join-Path $sv.State 'schedule'), '*.tmp.*'), @($sv.State, 'config.valid.tmp.*'),
                @((Join-Path $sv.State 'locks'), '*.launch.tmp.*'),
                @((Join-Path $sv.Logs 'supervisor'), 'jobs.log.tmp.*'), @((Join-Path $sv.Spool 'incoming'), '*-vigil_supervisor.events.tmp.*'))) {
            if ([System.IO.Directory]::Exists($p[0])) {
                foreach ($f in [System.IO.Directory]::GetFiles($p[0], $p[1])) { try { [System.IO.File]::Delete($f) } catch { } }
            }
        }
        $m = Invoke-VigilFormatMigrate -App $App -State $sv.State -Spool $sv.Spool -Logs $sv.Logs
        if (-not $m.Ok) {
            [Console]::Error.WriteLine("vigil: $($m.Error)")
            & $log 'ERROR' "cannot start: $($m.Error)"
            return 1
        }
        # What is running, for vigil self update to wait for (18.7).
        $verFile = Join-Path $App 'VERSION'
        $version = ''
        if ([System.IO.File]::Exists($verFile)) { $version = [System.IO.File]::ReadAllText($verFile).Trim() }
        Write-VigilFileAtomic -Path (Join-Path $sv.State 'supervisor.version') -Text "$version`n"
        # Whether app\ now holds another version than the one running. An
        # update swaps app\ by renaming it, so VERSION is absent for a
        # moment, never partial.
        $newVersion = {
            try {
                if (-not [System.IO.File]::Exists($verFile)) { return '' }
                $v = [System.IO.File]::ReadAllText($verFile).Trim()
                if ($v -ceq $version) { $sv.Refused = '' }
                elseif ($v -and $v -cne $sv.Refused) { return $v }
            }
            catch { }
            return ''
        }
        & $log 'INFO' "supervisor started, pid $PID"
        # Without .NET's native images every Windows PowerShell start
        # compiles .NET itself, and every run starts one: said here, once a
        # start, where it is read, as doctor and precheck say it (16.7).
        $ni = Test-VigilNativeImages
        if (-not $ni.Ok) { & $log 'WARN' $ni.Text }
        # Crash points are for the tests only (22.4.1).
        if ($env:VIGIL_FAULT) { & $log 'WARN' "VIGIL_FAULT is set ($($env:VIGIL_FAULT)): crash points are for tests only" }
        while ($true) {
            # A failing tick is logged, never fatal: the supervisor keeps
            # ticking (13.3).
            try { & $tick }
            catch { & $log 'ERROR' "tick failed: $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage -replace '\s+', ' ')" }
            # Whatever the tick managed, it was a tick. The next one decides
            # its slots against this one's time (7.9): left as it was, every
            # slot after a tick that failed was late, or missed. And a run a
            # tick decided and did not come to start is lost with the tick,
            # as one whose launch failed is (8): kept, it was started by
            # whichever tick next got that far, however late.
            $sv.Prev = $sv.Now
            if ($sv.Pending.Count -gt 0) {
                & $log 'WARN' "not started, their tick failed: $(@($sv.Pending) -join ', ')"
                $sv.Pending.Clear()
            }
            if ($Once) { break }
            # Slept in slices, so a new version is picked up within seconds
            # whatever the tick.
            $next = ''
            while ($true) {
                $next = & $newVersion
                if ($next) { break }
                $wait = $sv.Epoch + $sv.Tick - [DateTimeOffset]::Now.ToUnixTimeSeconds()
                if ($wait -le 0) { break }
                Start-Sleep -Seconds ([Math]::Min($wait, $Script:VigilReloadCheck))
            }
            if ($next) {
                # The new version's migrations run first, so if they cannot,
                # this version carries on and the installer puts it back. 64
                # is a version from before formats, which has nothing to
                # migrate.
                $m = Invoke-VigilChild -Arguments @((Join-Path $App 'vigil.ps1'), '-Root', $Root, 'format-migrate', $sv.State, $sv.Spool, $sv.Logs)
                if ($m.Code -ne 0 -and $m.Code -ne 64) {
                    $sv.Refused = $next
                    & $log 'ERROR' "staying on Vigil $version, not reloading to ${next}: $($m.Error)"
                    continue
                }
                # Hot reload (18.7): vigil.ps1 runs the new version in this
                # same process, so the service manager sees nothing and no
                # admin right is needed. Everything else is on disk.
                & $log 'INFO' "reloading: Vigil $version to $next"
                # The finally below lets go of the lock before the new version takes it.
                return $Script:VigilReloadCode
            }
        }
    }
    finally {
        & $log 'INFO' 'supervisor stopped; running workers continue'
        $lock.Dispose()
    }
    return 0
}
