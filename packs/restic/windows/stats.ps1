#Requires -Version 5.1

<#
.SYNOPSIS
    stats.ps1 - a restic repository's size: what it stores, and how well it
    compresses, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks restic for the statistics of the repository RESTIC_REPOSITORY's data
    (restic stats --mode raw-data), with its password in RESTIC_PASSWORD, and
    reports what it stores, what that was before compression, and how many
    blobs (pieces of files and folders) it holds.

    It reads the repository's index, which takes longer the larger the
    repository: hence once an hour. It reads without a lock (--no-lock), and
    changes nothing. The password, and anything else the repository's place
    needs, are given by the job, in the environment. RESTIC_BIN names restic,
    when it is not on the PATH.

    Metrics:
      up                  1 when the repository answers, else 0, tagged
                          reason=<unreachable, missing, or unset>
      stored_bytes        the data it stores, compressed, deduplicated
      uncompressed_bytes  that data before compression (repository version 2)
      compression_ratio   uncompressed_bytes over stored_bytes (version 2)
      blobs               the blobs it holds
      snapshots           snapshots in it

    Example output:
      metric up 1
      metric stored_bytes 301661
      metric uncompressed_bytes 303440
      metric compression_ratio 1.01
      metric blobs 7
      metric snapshots 2

    Reading the results (starting points: tune them to the repository):
      Healthy  stored_bytes growing with your data, and falling after each
               prune.
      Watch    stored_bytes growing faster than the data backed up: snapshots
               kept longer than meant, or prunes that do not run (a lock left
               behind fails them: restic_locks).
      Act      stored_bytes near the space under the repository: backups fail
               when it is full.

    When the repository cannot be reached, or is not there, it prints up 0 and
    succeeds: that is a reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7, and restic.exe (0.16 on)
    Exit code: 0 on success, or when the repository cannot be reached or is
      not there (up 0); 1 if restic is missing, the password is wrong, or the
      repository's place refuses the login, and restic says why

#>

$job = 'stats'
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

$s = ConvertFrom-ResticJson (Invoke-Restic @('stats', '--mode', 'raw-data', '--json'))
Write-Output 'metric up 1'
if ($null -ne $s.total_size) { Write-Output "metric stored_bytes $($s.total_size)" }
if ($null -ne $s.total_uncompressed_size) { Write-Output "metric uncompressed_bytes $($s.total_uncompressed_size)" }
if ($null -ne $s.compression_ratio) { Write-Output ('metric compression_ratio {0}' -f ([double]$s.compression_ratio).ToString('0.00', [Globalization.CultureInfo]::InvariantCulture)) }
if ($null -ne $s.total_blob_count) { Write-Output "metric blobs $($s.total_blob_count)" }
if ($null -ne $s.snapshots_count) { Write-Output "metric snapshots $($s.snapshots_count)" }
exit 0
