#Requires -Version 5.1

<#
.SYNOPSIS
    ports.ps1 - TCP ports: whether each target takes a connection, why not, and how long it took, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Opens a TCP connection to each target in TCP_TARGETS, as a client would,
    and closes it: nothing is sent. It reports whether the connection was
    taken, and if not why (refused, no such host, unreachable, timeout), and
    how long connecting took. A port that takes the connection is up,
    whatever answers there: the http and tls packs read what answers.

    TCP_TARGETS lists the targets, separated by spaces: host:port (an IPv6
    address in brackets, [::1]:22). Each has TCP_TIMEOUT seconds (5 by
    default) to connect.

    Metrics:
      targets              the targets in TCP_TARGETS
      targets_down         of those, how many did not take the connection
      up                   1 when the connection was taken, else 0; tagged
                           target=<as listed> and reason=<ok, refused,
                           no_such_host, unreachable, timeout, bad_target,
                           failed>. bad_target: not host:port; failed: any
                           other error
      connect_ms           the time to look up the name and connect, when
                           it did
      targets_not_shown    targets past the first 50, left out

    Example output:
      metric up 1 target=db.example.com:5432 reason=ok
      metric connect_ms 3 target=db.example.com:5432
      metric up 0 target=10.0.0.7:6379 reason=refused
      metric up 0 target=old.example.com:22 reason=no_such_host
      metric targets 3
      metric targets_down 2

    Reading the results (starting points: tune them to your network):
      Healthy  up 1 for every target; targets_down 0.
      Watch    connect_ms well above its usual: a host, or the network to
               it, under strain.
      Act      up 0 (reason says why: refused, nothing listens; timeout,
               nothing answers, or a firewall drops it; no_such_host, DNS);
               targets_down above 0.

    Requires: PowerShell 5.1 or later, nothing else
    Exit code: 0, whatever the targets

    Example (vigil.config):
      [job.tcp_ports]
      file        = packs\tcp\ports.ps1
      metric_name = tcp
      run_every   = 1m
      env         = TCP_TARGETS=db.example.com:5432 10.0.0.7:6379 [2001:db8::5]:22
#>

$ErrorActionPreference = 'Stop'
$Limit = 5
if ($env:TCP_TIMEOUT -match '^[0-9]+$') { $Limit = [int]$env:TCP_TIMEOUT }

function Safe($s) {
    $s = ([string]$s) -replace '[^A-Za-z0-9@._:/+-]', '_'
    if (-not $s) { return 'none' }
    if ($s.Length -gt 120) { return $s.Substring(0, 120) }
    return $s
}

# Connect-Target: one connection, closed at once; why it failed, or ''.
function Connect-Target([string]$HostName, [int]$Port) {
    $tcp = $null
    try {
        try {
            # An address as given; a name resolved first, so that a name
            # that does not resolve says so.
            $ip = $null
            if (-not [System.Net.IPAddress]::TryParse($HostName, [ref]$ip)) {
                $ip = @([System.Net.Dns]::GetHostAddresses($HostName))[0]
            }
            $tcp = New-Object System.Net.Sockets.TcpClient($ip.AddressFamily)
            $wait = $tcp.BeginConnect($ip, $Port, $null, $null)
            if (-not $wait.AsyncWaitHandle.WaitOne($Limit * 1000)) { return 'timeout' }
            $tcp.EndConnect($wait)
            return ''
        } catch {
            $x = $_.Exception
            while ($x -and -not ($x -is [System.Net.Sockets.SocketException])) { $x = $x.InnerException }
            if (-not $x) { return 'failed' }
            switch ([string]$x.SocketErrorCode) {
                'ConnectionRefused' { return 'refused' }
                { $_ -in 'HostNotFound', 'NoData', 'TryAgain' } { return 'no_such_host' }
                { $_ -in 'HostUnreachable', 'NetworkUnreachable', 'HostDown', 'NetworkDown' } { return 'unreachable' }
                'TimedOut' { return 'timeout' }
                default { return 'failed' }
            }
        }
    } finally { if ($tcp) { $tcp.Close() } }
}

$list = @(([string]$env:TCP_TARGETS) -split '\s+' | Where-Object { $_ })
$n = 0
$down = 0
foreach ($e in $list) {
    if (++$n -gt 50) { continue }
    $t = "target=$(Safe $e)"
    $hostName = $null; $port = 0
    if ($e -match '^\[(.+)\]:([0-9]{1,5})$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
    elseif ($e -match '^([^:\[\]]+):([0-9]{1,5})$') { $hostName = $Matches[1]; $port = [int]$Matches[2] }
    if (-not $hostName -or $port -lt 1 -or $port -gt 65535) {
        "metric up 0 $t reason=bad_target"
        $down++
        continue
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $why = Connect-Target $hostName $port
    $clock.Stop()
    if (-not $why) {
        "metric up 1 $t reason=ok"
        "metric connect_ms $($clock.ElapsedMilliseconds) $t"
    } else {
        "metric up 0 $t reason=$why"
        $down++
    }
}
"metric targets $n"
"metric targets_down $down"
if ($n -gt 50) { "metric targets_not_shown $($n - 50)" }
exit 0
