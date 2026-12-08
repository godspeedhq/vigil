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
    Vigil sender - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    The body of the vigil_sender worker (SPECIFICATION.md 4.5): fans spool
    files out to one queue per backend with the write-ahead protocol, keeps
    the spool within max_mb, and delivers each backend's queue in batches,
    backing off a failing backend without delaying the others. The twin of
    sender.sh, which documents the rules.

    Invoke-VigilSend -Ctx <worker context> -HostName <host> -Root <dir>
    returns @{ Ok; Reason }.

    Requires Config.ps1, Effective.ps1, Schedule.ps1, Worker.ps1, Prom.ps1
    and Backends.ps1.

    Core: the spool's limits, what is kept and what is dropped (4.5), are
    modelled in verification/vigil-lean/Vigil/Spool.lean. A change to them is
    checked against the model by hand; a change to what they promise changes
    the model in the same pull request (CONTRIBUTING.md, "The core").
#>

$Script:VigilSendBatch = 500
$Script:VigilSendTypes = @('file', 'datadog', 'otel', 'splunk', 'webhook', 'feed')
# An HTTP backend's request: at most this many bytes of events, so the body
# stays within Datadog's 500 KB, and at most this many requests per run.
$Script:VigilSendHttpBytes = 160000
$Script:VigilSendHttpRequests = 10

function Invoke-VigilSend {
    param($Ctx, [string]$HostName, [string]$Root)

    $parsed = $Ctx.Parsed
    $index = New-VigilConfigIndex -Parsed $parsed
    $in = Join-Path $Ctx.Spool 'incoming'
    $fan = Join-Path $Ctx.Spool 'fanout'
    $be = Join-Path $Ctx.Spool 'backends'
    foreach ($d in @($in, $fan, $be)) { [void](New-Item -ItemType Directory -Force -Path $d) }
    $epoch = [DateTimeOffset]::Now.ToUnixTimeSeconds()
    $events = New-Object 'System.Collections.Generic.List[string]'
    $drops = New-Object 'System.Collections.Specialized.OrderedDictionary'
    $failed = New-Object 'System.Collections.Generic.List[string]'
    $tags = "host=$HostName os=windows instance=$(Get-VigilConfigValue $parsed 'vigil' 'instance' 'vigil')"
    foreach ($e in $parsed.Entries) { if ($e.Section -ceq 'tags') { $tags += " $($e.Key)=$($e.Value)" } }

    # Enabled backends: implemented, and not yet.
    $ok = New-Object 'System.Collections.Generic.List[string]'
    $todo = New-Object 'System.Collections.Generic.List[string]'
    foreach ($sec in $parsed.Sections) {
        if (-not $sec.Name.StartsWith('backend.', [System.StringComparison]::Ordinal)) { continue }
        $name = $sec.Name.Substring(8)
        if ((Get-VigilConfigValue $parsed $sec.Name 'enabled' 'true') -ceq 'false') { continue }
        if ($Script:VigilSendTypes -ccontains (Get-VigilConfigValue $parsed $sec.Name 'type' $name)) { $ok.Add($name) } else { $todo.Add($name) }
    }

    $dropn = {
        param([string]$Backend, [string]$Reason, [long]$N)
        if ($N -le 0) { return }
        $key = "backend=$Backend reason=$Reason"
        if ($drops.Contains($key)) { $drops[$key] += $N } else { $drops[$key] = $N }
    }
    $drop = {
        param([string]$Backend, [string]$Reason, [string[]]$Files)
        $n = 0
        foreach ($f in $Files) { if ([System.IO.File]::Exists($f)) { $n += @([System.IO.File]::ReadAllLines($f)).Count } }
        & $dropn $Backend $Reason $n
    }

    $targets = {
        param([string]$Path)
        $file = [System.IO.Path]::GetFileName($Path)
        $job = $file.Substring($file.IndexOf('-') + 1)
        $dash = $job.IndexOf('-')
        if ($dash -ge 0) { $job = $job.Substring(0, $dash) } else { $job = $job -replace '\.events$', '' }
        $list = @()
        if ($parsed.Sections | Where-Object { $_.Name -ceq "job.$job" }) {
            foreach ($row in (Get-VigilEffectiveJob -Index $index -Id $job)) {
                if ($row.Key -ceq 'backends') { $list = @($row.Value.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            }
        }
        else { $list = @($ok) + @($todo) }
        $out = @()
        foreach ($b in $list) {
            if ($ok.Contains($b)) { $out += $b }
            elseif ($todo.Contains($b)) { & $drop $b 'not_implemented' @($Path) }
        }
        return , $out
    }

    $place = {
        param([string]$F)
        $base = [System.IO.Path]::GetFileName($F)
        $failed = $false
        foreach ($b in [System.IO.File]::ReadAllLines("$F.targets")) {
            if (-not $b) { continue }
            if ([System.IO.File]::Exists("$F.$b.done")) { continue }
            if (-not $ok.Contains($b)) {
                # The backend was removed or disabled since the targets were fixed.
                & $drop $b 'backend_removed' @($F)
                [System.IO.File]::WriteAllText("$F.$b.done", '')
                continue
            }
            $q = Join-Path $be $b
            # Each copy is written under a temporary name, renamed into the queue, and
            # only then marked done. A sender stopped at any point picks up here next
            # run: a copy is never lost, and at worst is placed again under the same
            # name, replacing itself.
            $tmp = Join-Path $q ".$base.tmp.$PID"
            try {
                [void][System.IO.Directory]::CreateDirectory($q)
                [System.IO.File]::Copy($F, $tmp, $true)
                if ([System.IO.File]::Exists((Join-Path $q $base))) { [System.IO.File]::Delete((Join-Path $q $base)) }
                [System.IO.File]::Move($tmp, (Join-Path $q $base))
                [System.IO.File]::WriteAllText("$F.$b.done", '')
            }
            catch {
                # A copy that failed (a full disk): the fan-out stays for the next
                # sender, and the other targets carry on (22.4, test 28).
                try { [System.IO.File]::Delete($tmp) } catch { }
                $failed = $true
                continue
            }
            Invoke-VigilFault 'fanout.after_place'
        }
        if ($failed) { return }
        Invoke-VigilFault 'fanout.before_retire'
        [System.IO.File]::Delete($F)
        [System.IO.File]::Delete("$F.targets")
        foreach ($d in [System.IO.Directory]::GetFiles($fan, "$base.*.done")) { [System.IO.File]::Delete($d) }
    }

    $sorted = {
        param([string]$Dir, [string]$Pattern)
        if (-not [System.IO.Directory]::Exists($Dir)) { return , @() }
        $f = [System.IO.Directory]::GetFiles($Dir, $Pattern)
        [Array]::Sort($f, [System.StringComparer]::Ordinal)
        return , $f
    }

    # Unfinished fan-outs first, then new files (4.5).
    foreach ($f in (& $sorted $fan '*.events')) {
        if (-not [System.IO.File]::Exists("$f.targets")) {
            $t = & $targets $f
            Write-VigilFileAtomic -Path "$f.targets" -Text (($t -join "`n") + "`n")
            Invoke-VigilFault 'fanout.after_targets'
        }
        & $place $f
    }
    # A run that still has its token is not done with its events. A worker
    # writes them, then its final state, then removes the token (4.3). If it
    # died between the first two, they are the only record of how the run
    # ended, and the supervisor reads them at its next tick (11.3): a sender
    # already running must not deliver and delete them first, or a run that
    # succeeded is recorded crashed. So <epoch>-<job>-<run id>.events waits
    # here while locks\<job>.<run id>.token exists: until the worker has
    # finished, or the supervisor has concluded the run. And while the job's
    # state still says running under that run id: a worker that could not
    # write its final state lets go of its token all the same, and the
    # supervisor has still to conclude the run from these events (4.3).
    foreach ($f in (& $sorted $in '*.events')) {
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($f)
        $stem = $stem.Substring($stem.IndexOf('-') + 1)
        $dash = $stem.IndexOf('-')
        if ($dash -gt 0 -and (Test-VigilRunUnconcluded -StateDir $Ctx.State -Job $stem.Substring(0, $dash) -RunId $stem.Substring($dash + 1))) { continue }
        $dest = Join-Path $fan ([System.IO.Path]::GetFileName($f))
        try { [System.IO.File]::Move($f, $dest) } catch { continue }
        Invoke-VigilFault 'fanout.after_claim'
        $t = & $targets $dest
        Write-VigilFileAtomic -Path "$dest.targets" -Text (($t -join "`n") + "`n")
        Invoke-VigilFault 'fanout.after_targets'
        & $place $dest
    }

    # Queues of removed or disabled backends are discarded.
    foreach ($d in [System.IO.Directory]::GetDirectories($be)) {
        $b = [System.IO.Path]::GetFileName($d)
        if ($ok.Contains($b)) { continue }
        & $drop $b 'backend_removed' ([System.IO.Directory]::GetFiles($d, '*.events'))
        [System.IO.Directory]::Delete($d, $true)
    }

    # The age limit: queued files older than max_age are dropped (4.5). Most
    # backends refuse old samples anyway, so after a long outage the sender
    # does not spend hours on them before current metrics. 0s is no limit.
    $maxAge = ConvertFrom-VigilDuration (Get-VigilConfigValue $parsed 'spool' 'max_age' '6h')
    if ($maxAge -gt 0) {
        $cutoff = $epoch - $maxAge
        foreach ($d in [System.IO.Directory]::GetDirectories($be)) {
            foreach ($f in [System.IO.Directory]::GetFiles($d, '*.events')) {
                # Queue file names start with their epoch.
                $name = [System.IO.Path]::GetFileName($f)
                $dash = $name.IndexOf('-')
                if ($dash -lt 1) { continue }
                $t = [long]0
                if (-not [long]::TryParse($name.Substring(0, $dash), [ref]$t) -or $t -ge $cutoff) { continue }
                & $drop ([System.IO.Path]::GetFileName($d)) 'too_old' @($f)
                [System.IO.File]::Delete($f)
            }
        }
    }

    # The spool size cap: drop the oldest (or newest) queued files until the
    # queues fit in max_mb (4.5).
    $max = [long](Get-VigilConfigValue $parsed 'spool' 'max_mb' '100') * 1048576
    $when = Get-VigilConfigValue $parsed 'spool' 'when_full' 'drop_oldest'
    $queued = @(foreach ($d in [System.IO.Directory]::GetDirectories($be)) {
            foreach ($f in [System.IO.Directory]::GetFiles($d, '*.events')) {
                [pscustomobject]@{ Name = [System.IO.Path]::GetFileName($f); Path = $f; Size = (New-Object System.IO.FileInfo $f).Length
                    Backend = [System.IO.Path]::GetFileName($d) }
            }
        })
    $total = [long]0
    foreach ($q in $queued) { $total += $q.Size }
    if ($total -gt $max) {
        # Queue file names start with their epoch, so a name sort is oldest first.
        [string[]]$names = @($queued | ForEach-Object { "$($_.Name)`t$($_.Backend)" })
        $objs = [object[]]$queued
        # As [Array] and IComparer: given a string[] and an object[], PowerShell
        # binds the generic Sort<TKey,TValue>, which sorts copies, and the
        # files were dropped backend by backend, not oldest first.
        [Array]::Sort([Array]$names, [Array]$objs, [System.Collections.IComparer][System.StringComparer]::Ordinal)
        if ($when -ceq 'drop_newest') { [Array]::Reverse($objs) }
        foreach ($q in $objs) {
            if ($total -le $max) { break }
            & $drop $q.Backend 'spool_full' @($q.Path)
            [System.IO.File]::Delete($q.Path)
            $total -= $q.Size
        }
    }

    # Records a backend's failure and backs it off.
    $backoff = {
        param([string]$Backend, [string]$Why)
        $sfile = Join-Path $Ctx.State "backends\$Backend.state"
        $failures = 0
        if ([System.IO.File]::Exists($sfile)) {
            foreach ($l in [System.IO.File]::ReadAllLines($sfile)) { if ($l -cmatch '^failures = (\d+)') { $failures = [int]$Matches[1] } }
        }
        $failures++
        # Exponential backoff, capped at 5 minutes (4.5).
        $wait = [Math]::Min(300, 5 * [Math]::Pow(2, [Math]::Min($failures, 30) - 1))
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $Ctx.State 'backends'))
        Write-VigilFileAtomic -Path $sfile -Text "[backend]`nfailures = $failures`nnext_try = $($epoch + [long]$wait)`n"
        $events.Add("$epoch vigil.backend.failures 1 count $tags backend=$Backend")
        $failed.Add("$Backend ($Why)")
    }

    foreach ($b in $ok) {
        $q = Join-Path $be $b
        if (-not [System.IO.Directory]::Exists($q)) { continue }
        $sfile = Join-Path $Ctx.State "backends\$b.state"
        $next = [long]0
        if ([System.IO.File]::Exists($sfile)) {
            foreach ($l in [System.IO.File]::ReadAllLines($sfile)) { if ($l -cmatch '^next_try = (\d+)') { $next = [long]$Matches[1] } }
        }
        # A backend in its backoff is passed over without delaying the others: each
        # has its own queue and its own state file.
        if ($epoch -lt $next) { continue }
        $type = Get-VigilConfigValue $parsed "backend.$b" 'type' $b

        if ($type -ceq 'webhook' -or $type -ceq 'feed') {
            # A post, or a feed entry, on each job's change of outcome (15.3):
            # batches of the oldest files, until the queue is empty, a post or
            # the feed's file fails, or VigilSendHttpRequests batches were read.
            $feedDir = if ($type -ceq 'feed') { $Ctx.State } else { '' }
            for ($n = 0; $n -lt $Script:VigilSendHttpRequests; $n++) {
                # Assigned first: piping the call would pass its array as one item.
                $all = & $sorted $q '*.events'
                $batch = @($all | Select-Object -First $Script:VigilSendBatch)
                if ($batch.Count -eq 0) { break }
                $r = Send-VigilWebhook -Root $Root -Parsed $parsed -Name $b -Events $batch -StateFile (Join-Path $Ctx.State "backends\$b.jobs") -FeedDir $feedDir -HostName $HostName
                foreach ($d in $r.Drops) { $sp = $d.IndexOf(' '); & $dropn $b $d.Substring(0, $sp) ([long]$d.Substring($sp + 1)) }
                if (-not $r.Ok) { & $backoff $b $r.Why; break }
                Invoke-VigilFault 'sender.after_send'
                foreach ($f in $batch) { [System.IO.File]::Delete($f) }
                if ([System.IO.File]::Exists($sfile)) { [System.IO.File]::Delete($sfile) }
            }
            continue
        }
        if ($type -cne 'file') {
            # HTTP: batches of at most VigilSendHttpBytes, oldest first, until
            # the queue is empty, a request fails or VigilSendHttpRequests
            # were made.
            for ($n = 0; $n -lt $Script:VigilSendHttpRequests; $n++) {
                $all = & $sorted $q '*.events'
                $batch = New-Object System.Collections.Generic.List[string]
                $total = [long]0
                foreach ($f in ($all | Select-Object -First $Script:VigilSendBatch)) {
                    $size = (New-Object System.IO.FileInfo $f).Length
                    # The first file always goes, even one larger than the limit on its own, so
                    # an oversized file can never hold up the queue behind it.
                    if ($batch.Count -gt 0 -and $total + $size -gt $Script:VigilSendHttpBytes) { break }
                    $batch.Add($f)
                    $total += $size
                }
                if ($batch.Count -eq 0) { break }
                # OTLP counts are running totals, kept per backend (15.3).
                $tfile = Join-Path $Ctx.State "backends\$b.totals"
                $totals = ''
                if ($type -ceq 'otel' -and [System.IO.File]::Exists($tfile)) { $totals = [System.IO.File]::ReadAllText($tfile) }
                $r = Send-VigilBackend -Root $Root -Parsed $parsed -Name $b -Type $type -Events $batch.ToArray() -Totals $totals
                # Files leave the queue only once the backend accepted them. A failure keeps
                # them for the next try, so delivery is at least once: a batch the backend
                # stored but did not confirm in time is sent again.
                if (-not $r.Ok) { & $backoff $b $r.Why; break }
                # The new totals are kept before the batch leaves the queue: if they cannot
                # be, the batch is sent again, counted twice rather than lost.
                if ($type -ceq 'otel') {
                    try {
                        [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $tfile))
                        Write-VigilFileAtomic -Path $tfile -Text "$($r.TotalsNew)`n"
                    }
                    catch { & $backoff $b "cannot write $tfile"; break }
                }
                foreach ($d in $r.Drops) { $sp = $d.IndexOf(' '); & $dropn $b $d.Substring(0, $sp) ([long]$d.Substring($sp + 1)) }
                Invoke-VigilFault 'sender.after_send'
                foreach ($f in $batch) { [System.IO.File]::Delete($f) }
                if ([System.IO.File]::Exists($sfile)) { [System.IO.File]::Delete($sfile) }
            }
            continue
        }

        # Assigned first: piping the call would pass its array as one item.
        $all = & $sorted $q '*.events'
        $batch = @($all | Select-Object -First $Script:VigilSendBatch)
        if ($batch.Count -eq 0) { continue }

        # file: merge the batch into the Prometheus text file, atomically.
        $path = Get-VigilConfigValue $parsed "backend.$b" 'path' 'metrics\vigil.prom'
        if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path $Root $path }
        try {
            [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path))
            Write-VigilFileAtomic -Path $path -Text (Merge-VigilProm -Old $path -Events $batch)
            Invoke-VigilFault 'sender.after_send'
            foreach ($f in $batch) { [System.IO.File]::Delete($f) }
            if ([System.IO.File]::Exists($sfile)) { [System.IO.File]::Delete($sfile) }
        }
        catch { & $backoff $b "cannot write $path" }
    }

    # The spool's own size, after delivery, and the sender's events: they are
    # delivered by the next run.
    $size = [long]0
    foreach ($d in @(@($in) + [System.IO.Directory]::GetDirectories($be))) {
        foreach ($f in [System.IO.Directory]::GetFiles($d, '*.events')) { $size += (New-Object System.IO.FileInfo $f).Length }
    }
    $events.Add("$epoch vigil.spool.bytes $size gauge $tags")
    foreach ($k in $drops.Keys) { $events.Add("$epoch vigil.spool.dropped $($drops[$k]) count $tags $k") }
    $own = Get-VigilOwnEventsPath -Dir $in -Epoch $epoch -Name 'vigil_sender'
    Write-VigilFileAtomic -Path $own -Text (Get-VigilOwnEventsText -Path $own -Epoch $epoch -Events $events)

    if ($failed.Count -gt 0) { return @{ Ok = $false; Reason = "delivery failed: $($failed -join ', ')" } }
    return @{ Ok = $true; Reason = '' }
}
