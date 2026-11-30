#Requires -Version 5.1

<#
.SYNOPSIS
    status.ps1 - an IBM MQ queue manager's health: running, its command
    server and channel initiator, connections, its log and file systems, and
    its dead-letter queue, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks the queue manager MQ_QMGR, through IBM's runmqsc, for its status
    (DISPLAY QMSTATUS) and its dead-letter queue's depth, and reports whether
    it runs, its version, how long it has run, whether its command server and
    channel initiator run, its connections, how much of its log is in use,
    the file systems under its data and its log, whether queue monitoring is
    on (the oldest message's age needs it), and the messages on its
    dead-letter queue: those MQ could not deliver.

    On the queue manager's machine, runmqsc connects in bindings, as the
    account Vigil runs as, which needs display authority and no more
    (packs/ibmmq/README.md says how). From anywhere else, it connects as a
    client when the job gives MQSERVER (CHANNEL/TCP/host(port)) or a channel
    table (MQCHLLIB, MQCCDTURL), as MQ_USER, its password in MQ_PASSWORD,
    which runmqsc reads as its first line of input: never on a command line.
    runmqsc.exe is found in MQ_INSTALLATION_PATH, on the PATH, or in
    Program Files\IBM\MQ. It sends DISPLAY commands only.

    Metrics:
      up                        1 when the queue manager runs, else 0, tagged
                                reason=<stopped (or not available to a
                                client), missing (no queue manager of that
                                name here), unreachable, or unset: no MQ_QMGR>
      info                      always 1, tagged version=<its version> and
                                qmgr=<its name>
      uptime_seconds            since it started
      command_server            1 when its command server runs (clients'
                                runmqsc and monitoring need it)
      channel_initiator         1 when its channel initiator runs (channels
                                need it)
      connections               connections to it now
      log_in_use_pct            its primary log in use, of its size: past 100,
                                it uses secondary logs
      log_utilization_pct       the log it needs, of its primary log: what a
                                long transaction, or one left open, makes grow
      filesystem_used_pct       the file system under its data, used (when it
                                is its own: SHARED otherwise, and left out)
      log_filesystem_used_pct   the file system under its log, used (likewise)
      queue_monitoring          1 when queue monitoring (MONQ) is on, for the
                                oldest message's age
      dead_letter_messages      messages on its dead-letter queue, tagged
                                queue=<it> (when it has one)
      dead_letter_pct           of the queue's maximum depth

    Example output (the rest are in the same form):
      metric up 1
      metric info 1 version=9.4.5.0 qmgr=QM1
      metric command_server 1
      metric connections 24
      metric log_in_use_pct 2
      metric dead_letter_messages 3 queue=DEV.DEAD.LETTER.QUEUE

    Reading the results (starting points: tune them to the queue manager):
      Healthy  up 1; command_server 1 and channel_initiator 1;
               log_in_use_pct below 100; dead_letter_messages 0.
      Watch    log_in_use_pct past 100: secondary logs in use;
               log_utilization_pct climbing: a transaction held open;
               filesystem_used_pct past 80; connections far above usual.
      Act      up 0; command_server 0 or channel_initiator 0;
               dead_letter_messages rising: messages MQ could not deliver
               (amqsdlq or runmqdlq says why); log_utilization_pct near 100:
               the log fills, and transactions are backed out.

    When the queue manager is not running, not there, or cannot be reached,
    it prints up 0 and succeeds: that is a reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7, and runmqsc.exe (IBM MQ
      server or client)
    Exit code: 0 on success, or when the queue manager does not run, is not
      there, or cannot be reached (up 0); 1 if runmqsc is missing, or the
      queue manager refuses the login or the commands, and MQ says why

#>

$job = 'status'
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

$objs = ConvertFrom-Mqsc (Invoke-Mqsc @('DISPLAY QMSTATUS ALL', 'DISPLAY QMGR VERSION DEADQ MONQ'))
$st = $objs | Where-Object { $_.Kind -eq 'AMQ8705I' } | Select-Object -First 1
$qmgr = $objs | Where-Object { $_.Kind -eq 'AMQ8408I' } | Select-Object -First 1
if (-not $st) { $st = @{} }
if (-not $qmgr) { $qmgr = @{} }
# The dead-letter queue's depth, when there is one.
$dlq = $null
if ($qmgr['DEADQ']) {
    $dlq = ConvertFrom-Mqsc (Invoke-Mqsc @("DISPLAY QLOCAL($($qmgr['DEADQ'])) CURDEPTH MAXDEPTH")) | Where-Object { $_.Kind -eq 'AMQ8409I' } | Select-Object -First 1
}
$s = "$($st['STATUS'])"
if ($s -eq 'RUNNING') { Write-Output 'metric up 1' } else { Write-Output "metric up 0 reason=$((ConvertTo-Tag $s).ToLower())" }
# 09040500: 9.4.5.0
$ver = "$($qmgr['VERSION'])"
if ($ver -match '^(\d\d)(\d\d)(\d\d)(\d\d)$') { $ver = '{0}.{1}.{2}.{3}' -f [int]$Matches[1], [int]$Matches[2], [int]$Matches[3], [int]$Matches[4] }
Write-Output "metric info 1 version=$(ConvertTo-Tag $ver) qmgr=$(ConvertTo-Tag $st['QMNAME'])"
if ($st['STARTDA']) { Write-Output "metric uptime_seconds $($now - (ConvertTo-Epoch $st['STARTDA'] $st['STARTTI']))" }
Write-Output "metric command_server $([int]($st['CMDSERV'] -eq 'RUNNING'))"
if ($st['CHINIT']) { Write-Output "metric channel_initiator $([int]($st['CHINIT'] -eq 'RUNNING'))" }
foreach ($m in @(@('connections', 'CONNS'), @('log_in_use_pct', 'LOGINUSE'), @('log_utilization_pct', 'LOGUTIL'), @('filesystem_used_pct', 'QMFSUSE'), @('log_filesystem_used_pct', 'LOGFSUSE'))) {
    if (Test-Number $st[$m[1]]) { Write-Output "metric $($m[0]) $($st[$m[1]])" }
}
if ($qmgr['MONQ']) { Write-Output "metric queue_monitoring $([int](-not ($qmgr['MONQ'] -eq 'OFF' -or $qmgr['MONQ'] -eq 'NONE')))" }
if ($dlq -and (Test-Number $dlq['CURDEPTH'])) {
    Write-Output "metric dead_letter_messages $($dlq['CURDEPTH']) queue=$(ConvertTo-Tag $dlq['QUEUE'])"
    if ((Test-Number $dlq['MAXDEPTH']) -and [double]$dlq['MAXDEPTH'] -gt 0) { Write-Output "metric dead_letter_pct $(Format-Pct (100 * [double]$dlq['CURDEPTH'] / [double]$dlq['MAXDEPTH']))" }
}
exit 0
