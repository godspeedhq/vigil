#Requires -Version 5.1

<#
.SYNOPSIS
    clock.ps1 - this machine's clock against NTP servers: how far it is from each, how far the server is from the source of time, and whether it answered, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks each NTP server in NTP_TARGETS for the time, once (SNTP, as any
    client does), and reports how far this machine's clock is from it, the
    round trip, and the server's stratum (1: it has a clock of its own, a
    GPS or an atomic one; each server it learns from adds one). A server
    that answers that it is not synchronised itself, or that tells clients
    to go away (a kiss of death), is not up: its time is not to be trusted.

    It reads the clock; it never sets it. It runs alongside whatever keeps
    this machine's time (Windows Time, or another), and says whether that
    is working: a clock that drifts away from every server is one nothing
    is keeping right.

    NTP_TARGETS lists the servers, separated by spaces: host or host:port
    (123 when none is given; an IPv6 address in brackets, [::1]:123). Each
    has NTP_TIMEOUT seconds (3 by default) to answer.

    Metrics:
      targets              the servers in NTP_TARGETS
      targets_down         of those, how many were not up
      max_offset_ms        the largest offset (either way) from a server
                           that is up; none when none is
      up                   1 when the server answered with time it trusts,
                           else 0; tagged target=<as listed> and
                           reason=<ok, unsynchronised, kiss_of_death,
                           timeout, unreachable, no_such_host, bad_answer,
                           bad_target>. unsynchronised: the server says it
                           is not synchronised itself; kiss_of_death: it
                           told this client to stop asking (tagged
                           code=<its four letters>); bad_answer: not NTP
      offset_ms            this clock minus the server's: above 0, this
                           clock is ahead; below 0, behind; to a
                           millisecond or so
      rtt_ms               the round trip to the server and back, its own
                           time inside left out
      stratum              the server's distance from the source of time
                           (when it answered)
      targets_not_shown    servers past the first 50, left out

    Example output:
      metric up 1 target=time.example.com reason=ok
      metric offset_ms 2.41 target=time.example.com
      metric rtt_ms 18.07 target=time.example.com
      metric stratum 2 target=time.example.com
      metric up 0 target=10.0.0.123 reason=timeout
      metric targets 2
      metric targets_down 1
      metric max_offset_ms 2.41

    Reading the results (starting points: tune them to what needs the time):
      Healthy  max_offset_ms below 100 (most things: logs, schedules);
               below 10 where it matters (databases that order by time,
               Kerberos within its 5 minutes with room to spare); every
               server up.
      Watch    max_offset_ms above 100, or growing run after run: what
               keeps the time is not working; a server's stratum higher
               than it was.
      Act      max_offset_ms above 1000: logs and traces out of order,
               certificates and tokens refused as not yet valid; above
               300000 (5 minutes), Kerberos and Active Directory refuse
               logins; up 0 for every server.

    Requires: PowerShell 5.1 or later, nothing else
    Exit code: 0, whatever the servers

    Example (vigil.config):
      [job.ntp_clock]
      file        = packs\ntp\clock.ps1
      metric_name = ntp
      run_every   = 5m
      env         = NTP_TARGETS=time.example.com 10.0.0.123 pool.ntp.org
#>

$ErrorActionPreference = 'Stop'
$Inv = [Globalization.CultureInfo]::InvariantCulture
$Limit = 3
if ($env:NTP_TIMEOUT -match '^[0-9]+$') { $Limit = [int]$env:NTP_TIMEOUT }
$Epoch = [DateTime]::new(1900, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)

function Safe($s) {
    $s = ([string]$s) -replace '[^A-Za-z0-9@._:/+-]', '_'
    if (-not $s) { return 'none' }
    if ($s.Length -gt 120) { return $s.Substring(0, 120) }
    return $s
}
function Ms([double]$v) { $v.ToString('0.00', $Inv) }

# NTP-Time: an NTP timestamp at $o, as seconds since 1900.
function NTP-Time([byte[]]$m, [int]$o) {
    $s = [double](([uint32]$m[$o] -shl 24) -bor ([uint32]$m[$o + 1] -shl 16) -bor ([uint32]$m[$o + 2] -shl 8) -bor [uint32]$m[$o + 3])
    $f = [double](([uint32]$m[$o + 4] -shl 24) -bor ([uint32]$m[$o + 5] -shl 16) -bor ([uint32]$m[$o + 6] -shl 8) -bor [uint32]$m[$o + 7])
    return $s + $f / 4294967296.0
}

$list = @(([string]$env:NTP_TARGETS) -split '\s+' | Where-Object { $_ })
$n = 0
$down = 0
$worst = $null
foreach ($e in $list) {
    if (++$n -gt 50) { continue }
    $t = "target=$(Safe $e)"
    $hostName = $null; $port = 123
    if ($e -match '^\[(.+)\]:([0-9]{1,5})$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
    elseif ($e -match '^\[(.+)\]$') { $hostName = $Matches[1] }
    elseif ($e -match '^[^:]+:[^:]*:') { $hostName = $e }
    elseif ($e -match '^([^:]+):([0-9]{1,5})$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
    elseif ($e -notmatch ':') { $hostName = $e }
    if (-not $hostName -or $port -lt 1 -or $port -gt 65535) {
        "metric up 0 $t reason=bad_target"
        $down++
        continue
    }
    $m = $null
    $why = ''
    try {
        $ip = $null
        # A name's IPv4 address first, as w32tm and sntp do.
        if (-not [System.Net.IPAddress]::TryParse($hostName, [ref]$ip)) {
            $all = @([System.Net.Dns]::GetHostAddresses($hostName))
            $ip = @($all | Where-Object { $_.AddressFamily -eq 'InterNetwork' }) + $all | Select-Object -First 1
        }
    } catch { $why = 'no_such_host' }
    if (-not $why) {
        $u = New-Object System.Net.Sockets.UdpClient($ip.AddressFamily)
        try {
            $u.Client.ReceiveTimeout = $Limit * 1000
            $u.Connect($ip, $port)
            $req = New-Object byte[] 48
            $req[0] = 0x23
            # The times: the clock when sent, and the time since, by a
            # stopwatch, when received.
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $t1 = [DateTime]::UtcNow
            [void]$u.Send($req, 48)
            $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            $m = $u.Receive([ref]$from)
            $elapsed = $clock.Elapsed.TotalSeconds
        } catch {
            $x = $_.Exception
            while ($x -and -not ($x -is [System.Net.Sockets.SocketException])) { $x = $x.InnerException }
            $why = if ($x -and [string]$x.SocketErrorCode -eq 'TimedOut') { 'timeout' } else { 'unreachable' }
        } finally { $u.Close() }
    }
    if ($why) {
        "metric up 0 $t reason=$why"
        $down++
        continue
    }
    $mode = if ($m.Length -ge 48) { $m[0] -band 7 } else { 0 }
    if ($mode -ne 4 -and $mode -ne 5) {
        "metric up 0 $t reason=bad_answer"
        $down++
        continue
    }
    $li = $m[0] -shr 6
    $st = [int]$m[1]
    if ($st -eq 0) {
        $code = ([Text.Encoding]::ASCII.GetString($m, 12, 4)) -replace '[^A-Za-z0-9]', ''
        "metric up 0 $t reason=kiss_of_death code=$(Safe $code)"
        "metric stratum $st $t"
        $down++
        continue
    }
    if ($li -eq 3 -or $st -ge 16) {
        "metric up 0 $t reason=unsynchronised"
        "metric stratum $st $t"
        $down++
        continue
    }
    $a = ($t1 - $Epoch).TotalSeconds
    $d = $a + $elapsed
    $t2 = NTP-Time $m 32
    $t3 = NTP-Time $m 40
    $off = -((($t2 - $a) + ($t3 - $d)) / 2) * 1000
    $rtt = [Math]::Max(0, (($d - $a) - ($t3 - $t2)) * 1000)
    "metric up 1 $t reason=ok"
    "metric offset_ms $(Ms $off) $t"
    "metric rtt_ms $(Ms $rtt) $t"
    "metric stratum $st $t"
    if ($null -eq $worst -or [Math]::Abs($off) -gt $worst) { $worst = [Math]::Abs($off) }
}
"metric targets $n"
"metric targets_down $down"
if ($null -ne $worst) { "metric max_offset_ms $(Ms $worst)" }
if ($n -gt 50) { "metric targets_not_shown $($n - 50)" }
exit 0
