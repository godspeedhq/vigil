#Requires -Version 5.1

<#
.SYNOPSIS
    queues.ps1 - an IBM MQ queue manager's local queues: how full, read or
    not, the oldest message, and the dead-letter and transmission queues, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its local
    queues (DISPLAY QLOCAL) and their status (DISPLAY QSTATUS), and reports
    for each: its depth against its maximum, the applications reading and
    writing it, the age of its oldest message, how long since a message was
    last got from it, its file's use of its maximum size, messages not yet
    committed, and whether gets and puts are allowed.

    MQ_QUEUES names the queues, as MQSC does (PAYROLL.*); by default every
    local queue but SYSTEM.*, with the dead-letter queue and the transmission
    queues whatever their names (tagged kind=deadletter, kind=xmit). The
    oldest message's age needs queue monitoring on, for the queue or the
    queue manager (MONQ: packs/ibmmq/README.md). It connects as status.ps1
    does, and sends DISPLAY commands only.

    Metrics (each tagged queue=<its name>, and kind=<deadletter or xmit> for
    those):
      depth                   messages on it
      max_depth               its maximum (MAXDEPTH): puts fail past it
      depth_pct               depth, of max_depth
      readers                 handles open to get from it (IPPROCS)
      writers                 handles open to put to it (OPPROCS)
      oldest_message_seconds  the age of its oldest message (with MONQ on)
      last_get_seconds        since a message was last got from it (left out
                              before the first)
      file_used_pct           its file, of the largest it may grow to
                              (CURFSIZE of CURMAXFS): puts fail at 100
      uncommitted             messages put or got, not yet committed
      get_enabled             1 when gets are allowed
      put_enabled             1 when puts are allowed
      queues                  (no queue tag) the queues read
      queues_nearly_full      (no queue tag) those 90% full or more

    Example output (the rest are in the same form):
      metric up 1
      metric depth 95 queue=APP.ORDERS
      metric depth_pct 95.00 queue=APP.ORDERS
      metric readers 0 queue=APP.ORDERS
      metric oldest_message_seconds 3600 queue=APP.ORDERS
      metric queues 6

    Reading the results (starting points: tune them to the queues):
      Healthy  depth low and falling back, at the rate messages arrive;
               readers 1 or more where an application should be reading;
               oldest_message_seconds in seconds.
      Watch    depth_pct past 70; oldest_message_seconds climbing:
               messages wait longer than they should; depth on a
               transmission queue (kind=xmit) growing: its channel is not
               sending (ibmmq_channels).
      Act      depth_pct past 90: puts fail at 100 (MQRC 2053, queue full);
               readers 0 with depth rising: the application that reads it
               has stopped; get_enabled or put_enabled 0 where it should be
               1; depth on the dead-letter queue (kind=deadletter);
               file_used_pct near 100.

    When the queue manager is not running, not there, or cannot be reached,
    it prints up 0 and succeeds: that is a reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7, and runmqsc.exe (IBM MQ
      server or client)
    Exit code: 0 on success, or when the queue manager does not run, is not
      there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
      queue manager refuses the login or the commands, and MQ says why

#>

$job = 'queues'
$ErrorActionPreference = 'Stop'

$qm = $env:MQ_QMGR
if (-not $qm) {
    Write-Output 'metric up 0 reason=unset'
    [Console]::Error.WriteLine("${job}: MQ_QMGR is not set: the queue manager's name, in the job's env line")
    exit 0
}
# runmqsc.exe: in MQ_INSTALLATION_PATH (bin64, then bin), on the PATH, or
# where IBM MQ installs by default.
$mqsc = $null
$places = @()
if ($env:MQ_INSTALLATION_PATH) { $places += (Join-Path $env:MQ_INSTALLATION_PATH 'bin64\runmqsc.exe'), (Join-Path $env:MQ_INSTALLATION_PATH 'bin\runmqsc.exe') }
$onPath = Get-Command runmqsc.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($onPath) { $places += $onPath.Source }
$places += (Join-Path $env:ProgramFiles 'IBM\MQ\bin64\runmqsc.exe'), (Join-Path $env:ProgramFiles 'IBM\MQ\bin\runmqsc.exe')
foreach ($p in $places) { if ($p -and (Test-Path -LiteralPath $p)) { $mqsc = $p; break } }
if (-not $mqsc) {
    [Console]::Error.WriteLine("${job}: runmqsc.exe not found: install the IBM MQ server or client, or name its installation in MQ_INSTALLATION_PATH (packs/ibmmq/README.md)")
    exit 1
}
# As a client (-c) when the job says where (MQSERVER, or a channel table).
$client = [bool]("$env:MQSERVER$env:MQCHLLIB$env:MQCCDTURL")
$mqArgs = @('-e')
if ($client) { $mqArgs += '-c' }
if ($env:MQ_USER) { $mqArgs += @('-u', $env:MQ_USER) }
$mqArgs += $qm

# Invoke-Mqsc <commands>: the commands, through runmqsc, its output as
# lines. With MQ_USER, the password (MQ_PASSWORD) is its first line of
# input, as runmqsc -u reads it: never on a command line. A queue manager
# that is not running, not there, or cannot be reached is a reading: up 0,
# and the run ends. A login or an authority refused fails the run, with
# MQ's own words.
function Invoke-Mqsc {
    param([string[]]$Commands)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $mqsc
    $psi.Arguments = ($mqArgs | ForEach-Object { if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ } }) -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if ($env:MQ_USER) { $p.StandardInput.WriteLine("$env:MQ_PASSWORD") }
    foreach ($c in $Commands) { $p.StandardInput.WriteLine($c) }
    $p.StandardInput.Close()
    # No answer within 20 seconds (a client connection to a host that drops
    # the packets): down.
    if (-not $p.WaitForExit(20000)) {
        try { $p.Kill() } catch { }
        [Console]::Out.WriteLine('metric up 0 reason=unreachable')
        [Console]::Error.WriteLine("${job}: no answer from queue manager $qm in 20 seconds")
        exit 0
    }
    $p.WaitForExit()
    $lines = @(($outTask.Result + "`n" + $errTask.Result) -split "`r?`n")
    $rc = $p.ExitCode
    $bad = @($lines | Where-Object { $_ -match '^AMQ(8135|8146|8118)E' })
    # 0: every command worked; 10: some did not (one found nothing). 20:
    # runmqsc could not run them at all.
    if (($rc -eq 0 -or $rc -eq 10) -and $bad.Count -eq 0) { return $lines }
    $why = @($lines | Where-Object { $_ -match '^AMQ\d+E' } | Select-Object -First 1)
    $why = if ($why.Count) { $why[0] } else { '' }
    # A client that reaches nothing: runmqsc says no more than that no
    # command was answered.
    if (-not $why -and $client) {
        [Console]::Out.WriteLine('metric up 0 reason=unreachable')
        [Console]::Error.WriteLine("${job}: queue manager $qm did not answer, as a client")
        exit 0
    }
    if (-not $why) { $why = @($lines | Where-Object { $_ -match '\S' -and $_ -notmatch '^5724-H72|^Starting MQSC|Enter password' } | Select-Object -Last 1) -join '' }
    if ($why -match '^AMQ8146E|2059|MQRC_Q_MGR_NOT_AVAILABLE') {
        [Console]::Out.WriteLine('metric up 0 reason=stopped'); [Console]::Error.WriteLine("${job}: $why"); exit 0
    }
    if ($why -match '^AMQ8118E') {
        [Console]::Out.WriteLine('metric up 0 reason=missing'); [Console]::Error.WriteLine("${job}: $why"); exit 0
    }
    # A host that cannot be reached, refuses, or has no such name.
    if ($why -match '^AMQ920[245]E|2538|MQRC_HOST_NOT_AVAILABLE') {
        [Console]::Out.WriteLine('metric up 0 reason=unreachable'); [Console]::Error.WriteLine("${job}: $why"); exit 0
    }
    [Console]::Error.WriteLine("${job}: runmqsc failed (exit $rc): $why")
    exit 1
}

# ConvertFrom-Mqsc: runmqsc's output as objects: each starts at an AMQnnnnI
# line (its Kind), its attributes KEY(value) pairs.
function ConvertFrom-Mqsc {
    param([string[]]$Lines)
    $objs = New-Object System.Collections.Generic.List[object]
    $cur = $null
    foreach ($l in $Lines) {
        if ($l -match '^(AMQ\d+[IEW]):') {
            if ($cur) { $objs.Add($cur) }
            $cur = @{ Kind = $Matches[1] }
            continue
        }
        if (-not $cur) { continue }
        foreach ($m in [regex]::Matches($l, '([A-Z][A-Z0-9]*)\(([^)]*)\)')) { $cur[$m.Groups[1].Value] = $m.Groups[2].Value.Trim() }
    }
    if ($cur) { $objs.Add($cur) }
    return $objs
}
function Test-Number { param($X) return ("$X" -match '^-?[0-9]+(\.[0-9]+)?$') }
function ConvertTo-Tag {
    param([string]$X)
    $X = $X -replace '[^A-Za-z0-9_.-]', '_'
    if ($X) { return $X } else { return 'unknown' }
}
# A local date and time (2026-11-30, 00.16.40) to seconds since 1970.
function ConvertTo-Epoch {
    param([string]$D, [string]$T)
    $dt = [DateTime]::ParseExact("$D $T", 'yyyy-MM-dd HH.mm.ss', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal)
    return ([DateTimeOffset]$dt).ToUnixTimeSeconds()
}
$now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
function Format-Pct { param([double]$X) return $X.ToString('0.00', [Globalization.CultureInfo]::InvariantCulture) }

# MQ_QUEUES: the queues to read, an MQSC name or generic name (PAYROLL.*);
# by default every local queue, but SYSTEM.* (the dead-letter queue and the
# transmission queues among them are read whatever their names).
$pat = if ($env:MQ_QUEUES) { $env:MQ_QUEUES } else { '*' }
if ($pat -notmatch '^[A-Za-z0-9._/%*]+$') {
    [Console]::Error.WriteLine("${job}: MQ_QUEUES is '$pat': a queue name, or a generic one ending in *")
    exit 1
}
$objs = ConvertFrom-Mqsc (Invoke-Mqsc @("DISPLAY QLOCAL($pat) CURDEPTH MAXDEPTH USAGE GET PUT", "DISPLAY QSTATUS($pat) TYPE(QUEUE) CURDEPTH IPPROCS OPPROCS MSGAGE LGETDATE LGETTIME UNCOM CURFSIZE CURMAXFS", 'DISPLAY QMGR DEADQ'))
$def = @{}
$sts = @{}
$deadq = ''
foreach ($o in $objs) {
    switch ($o.Kind) {
        'AMQ8409I' { if ($o['QUEUE']) { $def[$o['QUEUE']] = $o } }
        'AMQ8450I' { if ($o['QUEUE']) { $sts[$o['QUEUE']] = $o } }
        'AMQ8408I' { $deadq = "$($o['DEADQ'])" }
    }
}
Write-Output 'metric up 1'
$n = 0
$full = 0
foreach ($q in $def.Keys) {
    $d = $def[$q]
    $s = if ($sts.ContainsKey($q)) { $sts[$q] } else { @{} }
    # SYSTEM.* only when it is the dead-letter queue, or a transmission
    # queue, and only when every queue is read.
    $xmit = ($d['USAGE'] -eq 'XMITQ')
    if ($pat -eq '*' -and $q -like 'SYSTEM.*' -and $q -ne $deadq -and -not $xmit) { continue }
    $n++
    $t = "queue=$(ConvertTo-Tag $q)"
    if ($q -eq $deadq) { $t += ' kind=deadletter' } elseif ($xmit) { $t += ' kind=xmit' }
    if (Test-Number $d['CURDEPTH']) { Write-Output "metric depth $($d['CURDEPTH']) $t" }
    if (Test-Number $d['MAXDEPTH']) { Write-Output "metric max_depth $($d['MAXDEPTH']) $t" }
    if ((Test-Number $d['CURDEPTH']) -and (Test-Number $d['MAXDEPTH']) -and [double]$d['MAXDEPTH'] -gt 0) {
        $pct = 100 * [double]$d['CURDEPTH'] / [double]$d['MAXDEPTH']
        Write-Output "metric depth_pct $(Format-Pct $pct) $t"
        if ($pct -ge 90) { $full++ }
    }
    if (Test-Number $s['IPPROCS']) { Write-Output "metric readers $($s['IPPROCS']) $t" }
    if (Test-Number $s['OPPROCS']) { Write-Output "metric writers $($s['OPPROCS']) $t" }
    if (Test-Number $s['MSGAGE']) { Write-Output "metric oldest_message_seconds $($s['MSGAGE']) $t" }
    if ((Test-Number $s['CURFSIZE']) -and (Test-Number $s['CURMAXFS']) -and [double]$s['CURMAXFS'] -gt 0) { Write-Output "metric file_used_pct $(Format-Pct (100 * [double]$s['CURFSIZE'] / [double]$s['CURMAXFS'])) $t" }
    if ("$($s['LGETDATE'])" -match '^\d{4}-') { Write-Output "metric last_get_seconds $($now - (ConvertTo-Epoch $s['LGETDATE'] $s['LGETTIME'])) $t" }
    if ($s['UNCOM']) { $u = if ($s['UNCOM'] -eq 'NO') { 0 } elseif (Test-Number $s['UNCOM']) { $s['UNCOM'] } else { 1 }; Write-Output "metric uncommitted $u $t" }
    if ($d['GET']) { Write-Output "metric get_enabled $([int]($d['GET'] -eq 'ENABLED')) $t" }
    if ($d['PUT']) { Write-Output "metric put_enabled $([int]($d['PUT'] -eq 'ENABLED')) $t" }
}
Write-Output "metric queues $n"
Write-Output "metric queues_nearly_full $full"
exit 0
