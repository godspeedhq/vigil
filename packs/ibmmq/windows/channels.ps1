#Requires -Version 5.1

<#
.SYNOPSIS
    channels.ps1 - an IBM MQ queue manager's channels: running, retrying,
    stopped, and the clients connected, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its channels'
    status (DISPLAY CHSTATUS), and reports for each channel that moves
    messages between queue managers (sender, receiver, server, requester,
    cluster) whether it runs, retries (it cannot reach the other end, and
    messages wait on its transmission queue) or is stopped (by hand, or after
    it gave up retrying), and the messages it has moved since it started; for
    each client channel (SVRCONN), its instances: the clients connected
    through it. A channel that has not run since the queue manager started
    has no status, and is not listed: inactive, not a fault in itself.

    Channels named SYSTEM.* are left out. It connects as status.ps1 does, and
    sends DISPLAY commands only.

    Metrics (each tagged channel=<its name> and type=<its type, lower case>):
      running            1 when it runs
      retrying           1 when it is trying to start and not getting there:
                         RETRYING, or between its tries BINDING, STARTING,
                         INITIALIZING or REQUESTING
      stopped            1 when it is stopped
      messages           messages it has moved since it started
      instances          a client channel's instances: clients connected
      channels           (no channel tag) the channels with a status
      channels_running   (no channel tag) of those, running
      channels_retrying  (no channel tag) retrying
      channels_stopped   (no channel tag) stopped

    Example output (the rest are in the same form):
      metric up 1
      metric running 0 channel=QM1.TO.QM2 type=sdr
      metric retrying 1 channel=QM1.TO.QM2 type=sdr
      metric instances 12 channel=APP.SVRCONN type=svrconn
      metric channels_retrying 1

    Reading the results (starting points: tune them to the channels):
      Healthy  running 1 for every sender that has messages to send (an idle
               one may end, inactive, after its disconnect interval);
               channels_retrying and channels_stopped 0.
      Watch    retrying 1 for more than a few minutes: the other end cannot
               be reached; messages wait on its transmission queue
               (ibmmq_queues, kind=xmit); instances near the channel's limit
               (MAXINST).
      Act      stopped 1 on a channel that should run: nothing moves until it
               is started; retrying 1 for long: messages pile up, and the
               transmission queue fills.

    When the queue manager is not running, not there, or cannot be reached,
    it prints up 0 and succeeds: that is a reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7, and runmqsc.exe (IBM MQ
      server or client)
    Exit code: 0 on success, or when the queue manager does not run, is not
      there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
      queue manager refuses the login or the commands, and MQ says why

#>

$job = 'channels'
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

# The channels' status alone: a stopped or retrying channel keeps one, and
# DISPLAY CHANNEL(*) took 30 seconds to a client in our tests.
$objs = ConvertFrom-Mqsc (Invoke-Mqsc @('DISPLAY CHSTATUS(*) STATUS CHLTYPE MSGS'))
$type = @{}
$inst = @{}
$worst = @{}
$msgs = @{}
foreach ($o in $objs) {
    if ($o.Kind -ne 'AMQ8417I' -or -not $o['CHANNEL']) { continue }
    $c = $o['CHANNEL']
    $st = "$($o['STATUS'])"
    # Between its tries, a channel that retries reads BINDING, STARTING,
    # INITIALIZING or REQUESTING: trying, like RETRYING.
    if ($st -match '^(BINDING|STARTING|INITIALIZING|REQUESTING)$') { $st = 'RETRYING' }
    $type[$c] = "$($o['CHLTYPE'])"
    $inst[$c] = 1 + [int]$inst[$c]
    # The worst of its instances: stopped, then retrying, then the rest.
    if ($st -eq 'STOPPED' -or ($st -eq 'RETRYING' -and $worst[$c] -ne 'STOPPED') -or -not $worst[$c]) { $worst[$c] = $st }
    if (Test-Number $o['MSGS']) { $msgs[$c] = [double]$msgs[$c] + [double]$o['MSGS'] }
}
Write-Output 'metric up 1'
$n = 0; $nrun = 0; $nretry = 0; $nstop = 0
foreach ($c in $type.Keys) {
    if ($c -like 'SYSTEM.*') { continue }
    $n++
    $tags = "channel=$(ConvertTo-Tag $c) type=$((ConvertTo-Tag $type[$c]).ToLower())"
    if ($type[$c] -eq 'SVRCONN') {
        # Client connections: how many there are now.
        Write-Output "metric instances $($inst[$c]) $tags"
        continue
    }
    $st = $worst[$c]
    Write-Output "metric running $([int]($st -eq 'RUNNING')) $tags"
    Write-Output "metric retrying $([int]($st -eq 'RETRYING')) $tags"
    Write-Output "metric stopped $([int]($st -eq 'STOPPED')) $tags"
    if ($msgs.ContainsKey($c)) { Write-Output "metric messages $($msgs[$c]) $tags" }
    if ($st -eq 'RUNNING') { $nrun++ }
    if ($st -eq 'RETRYING') { $nretry++ }
    if ($st -eq 'STOPPED') { $nstop++ }
}
Write-Output "metric channels $n"
Write-Output "metric channels_running $nrun"
Write-Output "metric channels_retrying $nretry"
Write-Output "metric channels_stopped $nstop"
exit 0
