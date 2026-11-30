#Requires -Version 5.1

<#
.SYNOPSIS
    snapshots.ps1 - a restic repository's snapshots: how long since the last,
    for each host, and what the last backup did, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Lists the snapshots of the restic repository RESTIC_REPOSITORY (a folder,
    sftp:, rest:, s3: and the rest restic reaches), with its password in
    RESTIC_PASSWORD, and reports whether it answers, its snapshots and hosts,
    how long since the last snapshot of all and of each host, and what the
    last backup did: how long it took, the files and bytes it read, the files
    new and changed, and the data it added.

    A backup that fails or is cut short makes no snapshot: the time since the
    last one is what says backups have stopped.

    It reads without a lock (--no-lock), so it never waits on a backup, nor
    holds up a prune; it changes nothing. The password stays in the
    environment, and anything else the repository's place needs
    (RESTIC_REST_USERNAME and RESTIC_REST_PASSWORD, AWS_ACCESS_KEY_ID and
    AWS_SECRET_ACCESS_KEY, ...) is given the same way, by the job.
    RESTIC_BIN names restic, when it is not on the PATH.

    Metrics:
      up                          1 when the repository answers, else 0, tagged
                                  reason=<unreachable, missing (no repository
                                  there), or unset: no RESTIC_REPOSITORY>
      info                        always 1, tagged restic=<this restic's
                                  version>
      snapshots                   snapshots in the repository
      hosts                       hosts with snapshots in it
      last_snapshot_seconds       since the last snapshot, of any host
      last_duration_seconds       how long the last backup took (restic 0.17 on)
      last_files                  files the last backup read (0.17 on)
      last_bytes                  bytes it read (0.17 on)
      last_files_new              files it found new (0.17 on)
      last_files_changed          files it found changed (0.17 on)
      last_added_bytes            data it added to the repository (0.17 on)
      host_snapshots              snapshots of each host, tagged host=<it>
      host_last_snapshot_seconds  since each host's last snapshot, tagged
                                  host=<it>

    Example output (the rest are in the same form):
      metric up 1
      metric info 1 restic=0.20.0
      metric snapshots 42
      metric last_snapshot_seconds 3120
      metric last_added_bytes 18320
      metric host_last_snapshot_seconds 172800 host=web02

    Reading the results (starting points: tune them to your schedule):
      Healthy  host_last_snapshot_seconds under each host's interval (daily:
               26 hours); last_files and last_bytes steady from day to day;
               last_added_bytes small beside last_bytes.
      Watch    a host past its interval; last_duration_seconds growing;
               last_added_bytes jumping: something large and new, or not
               excluded.
      Act      up 0; a host past twice its interval: its backups have stopped
               (failed, cut short, or not run); last_files near 0: the source
               is empty or not mounted; hosts falling: a machine no longer
               backs up here.

    When the repository cannot be reached, or is not there, it prints up 0 and
    succeeds: that is a reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7, and restic.exe (0.16 on;
      0.17 on for the last backup's figures)
    Exit code: 0 on success, or when the repository cannot be reached or is
      not there (up 0); 1 if restic is missing, the password is wrong, or the
      repository's place refuses the login, and restic says why

#>

$job = 'snapshots'
$ErrorActionPreference = 'Stop'

$restic = if ($env:RESTIC_BIN) { $env:RESTIC_BIN } else { 'restic.exe' }
$cmd = Get-Command $restic -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $cmd) {
    [Console]::Error.WriteLine("${job}: $restic not found: install restic (packs/restic/README.md), or name it in RESTIC_BIN")
    exit 1
}
$restic = $cmd.Source
if (-not $env:RESTIC_REPOSITORY -and -not $env:RESTIC_REPOSITORY_FILE) {
    Write-Output 'metric up 0 reason=unset'
    [Console]::Error.WriteLine("${job}: RESTIC_REPOSITORY is not set: the repository, in the job's env line")
    exit 0
}

# One argument as Windows splits a command line.
function ConvertTo-Arg {
    param([string]$A)
    if ($A -and $A -notmatch '[\s"]') { return $A }
    return '"' + (($A -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}
# Invoke-Restic <args>: restic, reading without a lock (--no-lock), so it
# never waits on a backup nor holds up a prune. Returns what it printed.
# A repository that cannot be reached, or is not there, is a reading: up 0,
# and the run ends. Anything else fails the run, with restic's own words.
function Invoke-Restic {
    param([string[]]$A, [switch]$Soft)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $restic
    $psi.Arguments = ((@('--no-lock') + $A) | ForEach-Object { ConvertTo-Arg $_ }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $err = New-Object System.Collections.Generic.List[string]
    # Restic retries a connection that failed for minutes: once it says it
    # is retrying one, that is the answer. Its errors are read as it writes
    # them, here, on this thread.
    $t = $p.StandardError.ReadLineAsync()
    while ($true) {
        if (-not $t.Wait(200)) { continue }
        $line = $t.Result
        if ($null -eq $line) { break }
        $err.Add($line)
        if ($line -match '(?i)retrying after .*(connection refused|actively refused|no such host|i/o timeout|no route to host|network is unreachable|connection reset|forcibly closed|handshake timeout|server misbehaving|did not properly respond)') {
            try { $p.Kill() } catch { }
            [void]$p.WaitForExit(5000)
            if ($Soft) { return $null }
            [Console]::Out.WriteLine('metric up 0 reason=unreachable')
            [Console]::Error.WriteLine("${job}: cannot reach the repository: $($line -replace '.*retrying after [^:]*: ', '')")
            exit 0
        }
        $t = $p.StandardError.ReadLineAsync()
    }
    $p.WaitForExit()
    $out = $outTask.Result
    $rc = $p.ExitCode
    if ($rc -eq 0) { return $out }
    if ($Soft) { return [pscustomobject]@{ Failed = $true; Err = ($err -join ' ') } }
    # Its last word: with --json, a JSON line from 0.17 on; before that,
    # its lines from the last "Fatal:" on; else its last line.
    $lines = @($err | Where-Object { $_ -match '\S' })
    $msg = if ($lines.Count) { $lines[-1] } else { '' }
    if ($msg -match '"message":"(.*)"}\s*$') {
        $msg = $Matches[1] -replace '\\n', ' ' -replace '\\"', '"' -replace '\\u003c', '<' -replace '\\u003e', '>' -replace '\\u0026', '&' -replace '\\\\', '\'
    } else {
        $f = -1
        for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -like 'Fatal:*') { $f = $i } }
        if ($f -ge 0) { $msg = ($lines[$f..($lines.Count - 1)]) -join ' ' }
    }
    $all = $err -join "`n"
    # 10: there is no repository there (0.17 on; the words before that).
    if ($rc -eq 10 -or $all -match 'repository does not exist|Is there a repository at the following location') {
        [Console]::Out.WriteLine('metric up 0 reason=missing')
        [Console]::Error.WriteLine("${job}: $msg")
        exit 0
    }
    # 12: the password is wrong (0.17 on).
    if ($rc -eq 12 -or $all -match 'wrong password or no key found') {
        [Console]::Error.WriteLine("${job}: restic $($A[0]): the password is wrong (RESTIC_PASSWORD): $msg")
        exit 1
    }
    [Console]::Error.WriteLine("${job}: restic $($A[0]) failed (exit $rc): $msg")
    exit 1
}

# Restic's JSON, its times kept as text: PowerShell 7 would make them
# DateTimes of its own.
function ConvertFrom-ResticJson {
    param([string]$Text)
    return (($Text -replace '(":\s*")(\d{4}-\d\d-\d\dT)', '$1@$2') | ConvertFrom-Json)
}
# Seconds since 1970 from an RFC 3339 time (restic's, to the nanosecond,
# with Z or an offset), with or without the @ above.
function ConvertTo-Epoch {
    param([string]$S)
    $S = $S.TrimStart('@')
    if ($S -notmatch '^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)(\.\d+)?(Z|[+-]\d\d:\d\d)$') { return $null }
    $frac = if ($Matches[2]) { [double]('0' + $Matches[2]) } else { 0 }
    $zone = if ($Matches[3] -eq 'Z') { '+00:00' } else { $Matches[3] }
    $d = [DateTimeOffset]::ParseExact($Matches[1] + $zone, 'yyyy-MM-ddTHH:mm:sszzz', [Globalization.CultureInfo]::InvariantCulture)
    return $d.ToUnixTimeSeconds() + $frac
}
$now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000.0
function ConvertTo-Tag {
    param([string]$X)
    $X = $X -replace '[^A-Za-z0-9_.-]', '_'
    if ($X) { return $X } else { return 'unknown' }
}

$ver = ((Invoke-Restic @('version')) -split '\s+')[1]
$snaps = @(ConvertFrom-ResticJson (Invoke-Restic @('snapshots', '--json')))
# An empty repository's [] reads as one $null.
$snaps = @($snaps | Where-Object { $null -ne $_ })
$hc = @{}
$hl = @{}
$last = $null
$newest = $null
foreach ($s in $snaps) {
    $e = ConvertTo-Epoch "$($s.time)"
    $h = "$($s.hostname)"
    if (-not $hc.ContainsKey($h)) { $hc[$h] = 0 }
    $hc[$h]++
    if (-not $hl.ContainsKey($h) -or $e -gt $hl[$h]) { $hl[$h] = $e }
    if ($null -eq $newest -or $e -gt $newest) { $newest = $e; $last = $s }
}
Write-Output 'metric up 1'
Write-Output "metric info 1 restic=$(ConvertTo-Tag $ver)"
Write-Output "metric snapshots $($snaps.Count)"
Write-Output "metric hosts $($hc.Count)"
if ($snaps.Count -eq 0) { exit 0 }
Write-Output "metric last_snapshot_seconds $([long][Math]::Floor($now - $newest))"
# The last backup, from its summary (restic 0.17 on).
$sum = $last.summary
if ($sum -and $sum.backup_start -and $sum.backup_end) {
    $d = (ConvertTo-Epoch "$($sum.backup_end)") - (ConvertTo-Epoch "$($sum.backup_start)")
    Write-Output ('metric last_duration_seconds {0}' -f $d.ToString('0.0', [Globalization.CultureInfo]::InvariantCulture))
    foreach ($m in @(@('last_files', 'total_files_processed'), @('last_bytes', 'total_bytes_processed'), @('last_files_new', 'files_new'), @('last_files_changed', 'files_changed'), @('last_added_bytes', 'data_added'))) {
        $v = $sum.($m[1])
        if ($null -ne $v) { Write-Output "metric $($m[0]) $v" }
    }
}
foreach ($h in $hc.Keys) {
    Write-Output "metric host_snapshots $($hc[$h]) host=$(ConvertTo-Tag $h)"
    Write-Output "metric host_last_snapshot_seconds $([long][Math]::Floor($now - $hl[$h])) host=$(ConvertTo-Tag $h)"
}
exit 0
