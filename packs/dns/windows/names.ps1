#Requires -Version 5.1

<#
.SYNOPSIS
    names.ps1 - DNS names: whether each resolves, why not, how many answers, whether one is the value expected, and how long the server took, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks a DNS server for each name in DNS_TARGETS, as a client would, and
    reads the answer: whether the name resolved, and if not why (no such
    name, no record of that type, the server failing or refusing, no answer
    at all), how many records came back, how long the server took, and,
    when a value is given, whether it is among them. It asks the server
    given, or the first this machine is set to use, directly, with a DNS
    client of its own (Resolve-DnsName takes neither a port nor a time
    limit): what Windows' own cache or hosts file says is not read.

    DNS_TARGETS lists the names, separated by spaces, each
      name[/type][@server[:port]][=value]
    type: A (when none is given), AAAA, CNAME, MX, NS, TXT, SOA, SRV or PTR;
    server: an address or a name ([::1] in brackets); value: an address, or
    a name for CNAME, MX, NS, SOA, SRV and PTR, or a TXT string without
    spaces. Each has DNS_TIMEOUT seconds (5 by default); DNS_TCP=1 asks over
    TCP.

    Metrics:
      targets              the names in DNS_TARGETS
      targets_failed       of those, how many did not resolve, or not to the
                           value given
      up                   1 when the server answered with records of that
                           type, else 0; tagged target=<as listed> and
                           reason=<ok, nxdomain, no_answer, servfail,
                           refused, timeout, unreachable, failed,
                           bad_target>. nxdomain: no such name; no_answer:
                           the name, but no record of that type; refused:
                           the server refused to answer; timeout: no
                           answer; unreachable: nothing to ask at that
                           address; failed: any other error; bad_target: a
                           type this job does not ask for, or not a name
      query_ms             the time the server took, when it answered
      answers              the records of that type it answered with
      matches              1 when the value given is among them, else 0;
                           only when a value is given
      targets_not_shown    names past the first 50, left out

    Example output:
      metric up 1 target=www.example.com reason=ok
      metric query_ms 12 target=www.example.com
      metric answers 2 target=www.example.com
      metric up 1 target=example.com/MX@10.0.0.53_mail.example.com reason=ok
      metric query_ms 1 target=example.com/MX@10.0.0.53_mail.example.com
      metric answers 1 target=example.com/MX@10.0.0.53_mail.example.com
      metric matches 1 target=example.com/MX@10.0.0.53_mail.example.com
      metric up 0 target=old.example.com reason=nxdomain
      metric query_ms 14 target=old.example.com
      metric answers 0 target=old.example.com
      metric targets 3
      metric targets_failed 1

    Reading the results (starting points: tune them to your zones):
      Healthy  up 1 and matches 1 for every name; targets_failed 0.
      Watch    query_ms well above its usual (a server, or what it asks,
               under strain); answers lower than usual (a record gone from
               a round robin).
      Act      up 0 (reason says why: nxdomain or no_answer, a record gone;
               servfail, the server cannot resolve it, a zone broken or
               DNSSEC failing; refused or timeout, the server is not
               answering clients); matches 0 (the name points somewhere
               else now); targets_failed above 0.

    Requires: PowerShell 5.1 or later, nothing else
    Exit code: 0, whatever the names

    Example (vigil.config):
      [job.dns_names]
      file        = packs\dns\names.ps1
      metric_name = dns
      run_every   = 1m
      env         = DNS_TARGETS=www.example.com example.com/MX@10.0.0.53=mail.example.com
#>

$ErrorActionPreference = 'Stop'
$Limit = 5
if ($env:DNS_TIMEOUT -match '^[0-9]+$') { $Limit = [int]$env:DNS_TIMEOUT }
$Tcp = $env:DNS_TCP -eq '1'
$Types = @{ A = 1; NS = 2; CNAME = 5; SOA = 6; PTR = 12; MX = 15; TXT = 16; AAAA = 28; SRV = 33 }

function Safe($s) {
    $s = ([string]$s) -replace '[^A-Za-z0-9@._:/+-]', '_'
    if (-not $s) { return 'none' }
    if ($s.Length -gt 120) { return $s.Substring(0, 120) }
    return $s
}

# The server this machine is set to use: the first DNS server of an
# interface that is up, IPv4 first.
function Get-SystemServer {
    $all = @()
    foreach ($i in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($i.OperationalStatus -ne 'Up' -or $i.NetworkInterfaceType -eq 'Loopback') { continue }
        foreach ($d in $i.GetIPProperties().DnsAddresses) { $all += $d }
    }
    $v4 = @($all | Where-Object { $_.AddressFamily -eq 'InterNetwork' })
    if ($v4) { return $v4[0] }
    if ($all) { return $all[0] }
    return $null
}

# Read-Name: a name at $o in the message, following compression pointers;
# sets $script:Next to the offset after it.
function Read-Name([byte[]]$m, [int]$o) {
    $labels = @()
    $jumped = $false
    $guard = 0
    while ($true) {
        if ($o -ge $m.Length -or ++$guard -gt 128) { throw 'bad name' }
        $len = $m[$o]
        if ($len -eq 0) { if (-not $jumped) { $script:Next = $o + 1 }; break }
        if (($len -band 0xC0) -eq 0xC0) {
            if (-not $jumped) { $script:Next = $o + 2 }
            $jumped = $true
            $o = (($len -band 0x3F) * 256) + $m[$o + 1]
            continue
        }
        $labels += [Text.Encoding]::ASCII.GetString($m, $o + 1, $len)
        $o += 1 + $len
    }
    return ($labels -join '.')
}

# Ask: one query; the answer message, or a reason it has none.
function Ask([string]$Name, [int]$Type, $Server, [int]$Port) {
    $id = Get-Random -Minimum 1 -Maximum 65535
    $q = New-Object System.Collections.Generic.List[byte]
    $q.AddRange([byte[]]@([byte]($id -shr 8), [byte]($id -band 255), 1, 0, 0, 1, 0, 0, 0, 0, 0, 0))
    foreach ($l in $Name.TrimEnd('.').Split('.')) {
        $b = [Text.Encoding]::ASCII.GetBytes($l)
        $q.Add([byte]$b.Length); $q.AddRange($b)
    }
    $q.AddRange([byte[]]@(0, [byte]($Type -shr 8), [byte]($Type -band 255), 0, 1))
    $query = $q.ToArray()
    $ep = New-Object System.Net.IPEndPoint($Server, $Port)
    try {
        if ($Tcp) {
            $c = New-Object System.Net.Sockets.TcpClient($Server.AddressFamily)
            try {
                $w = $c.BeginConnect($Server, $Port, $null, $null)
                if (-not $w.AsyncWaitHandle.WaitOne($Limit * 1000)) { return 'timeout' }
                $c.EndConnect($w)
                $s = $c.GetStream(); $s.ReadTimeout = $Limit * 1000
                $s.Write([byte[]]@([byte]($query.Length -shr 8), [byte]($query.Length -band 255)), 0, 2)
                $s.Write($query, 0, $query.Length)
                $hdr = New-Object byte[] 2
                $got = 0
                while ($got -lt 2) { $r = $s.Read($hdr, $got, 2 - $got); if ($r -le 0) { return 'failed' }; $got += $r }
                $len = $hdr[0] * 256 + $hdr[1]
                $m = New-Object byte[] $len
                $got = 0
                while ($got -lt $len) { $r = $s.Read($m, $got, $len - $got); if ($r -le 0) { return 'failed' }; $got += $r }
                return , $m
            } finally { $c.Close() }
        }
        $u = New-Object System.Net.Sockets.UdpClient($Server.AddressFamily)
        try {
            $u.Client.ReceiveTimeout = $Limit * 1000
            $u.Connect($ep)
            [void]$u.Send($query, $query.Length)
            $from = New-Object System.Net.IPEndPoint([System.Net.IPAddress]::Any, 0)
            while ($true) {
                $m = $u.Receive([ref]$from)
                if ($m.Length -ge 12 -and ($m[0] * 256 + $m[1]) -eq $id) { return , $m }
            }
        } finally { $u.Close() }
    } catch {
        $x = $_.Exception
        while ($x -and -not ($x -is [System.Net.Sockets.SocketException])) { $x = $x.InnerException }
        if (-not $x) { return 'failed' }
        switch ([string]$x.SocketErrorCode) {
            'TimedOut' { return 'timeout' }
            { $_ -in 'ConnectionRefused', 'ConnectionReset', 'HostUnreachable', 'NetworkUnreachable', 'HostDown', 'NetworkDown' } { return 'unreachable' }
            default { return 'failed' }
        }
    }
}

$system = $null
$list = @(([string]$env:DNS_TARGETS) -split '\s+' | Where-Object { $_ })
$n = 0
$failed = 0
foreach ($e in $list) {
    if (++$n -gt 50) { continue }
    # name[/type][@server[:port]][=value]
    $q, $want = $e -split '=', 2
    $t = "target=$(Safe $e)"
    $q, $server = $q -split '@', 2
    $name, $type = $q -split '/', 2
    $type = if ($type) { $type.ToUpperInvariant() } else { 'A' }
    if (-not $Types.ContainsKey($type) -or $name -notmatch '^[A-Za-z0-9._-]+$') {
        "metric up 0 $t reason=bad_target"
        $failed++
        continue
    }
    $port = 53
    $addr = $null
    try {
        if ($server) {
            if ($server -match '^\[(.+)\]:([0-9]+)$') { $server = $Matches[1]; $port = [int]$Matches[2] }
            elseif ($server -match '^\[(.+)\]$') { $server = $Matches[1] }
            elseif ($server -match '^([^:]+):([0-9]+)$') { $server = $Matches[1]; $port = [int]$Matches[2] }
            if (-not [System.Net.IPAddress]::TryParse($server, [ref]$addr)) { $addr = @([System.Net.Dns]::GetHostAddresses($server))[0] }
        } else {
            if (-not $system) { $system = Get-SystemServer }
            $addr = $system
        }
    } catch { $addr = $null }
    if (-not $addr) {
        "metric up 0 $t reason=unreachable"
        $failed++
        continue
    }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $m = Ask $name $Types[$type] $addr $port
    $clock.Stop()
    if ($m -is [string]) {
        "metric up 0 $t reason=$m"
        $failed++
        continue
    }
    $values = @()
    $why = 'failed'
    try {
        $rcode = $m[3] -band 15
        $qd = $m[4] * 256 + $m[5]
        $an = $m[6] * 256 + $m[7]
        $o = 12
        for ($i = 0; $i -lt $qd; $i++) { [void](Read-Name $m $o); $o = $script:Next + 4 }
        for ($i = 0; $i -lt $an; $i++) {
            [void](Read-Name $m $o); $o = $script:Next
            $rt = $m[$o] * 256 + $m[$o + 1]
            $rl = $m[$o + 8] * 256 + $m[$o + 9]
            $d = $o + 10
            $o = $d + $rl
            if ($rt -ne $Types[$type]) { continue }
            $v = switch ($type) {
                'A' { ([System.Net.IPAddress]::new([byte[]]$m[$d..($d + 3)])).ToString() }
                'AAAA' { ([System.Net.IPAddress]::new([byte[]]$m[$d..($d + 15)])).ToString() }
                'MX' { Read-Name $m ($d + 2) }
                'SRV' { Read-Name $m ($d + 6) }
                'TXT' {
                    $p = $d; $txt = ''
                    while ($p -lt $d + $rl) { $l = $m[$p]; $txt += [Text.Encoding]::UTF8.GetString($m, $p + 1, $l); $p += 1 + $l }
                    $txt
                }
                default { Read-Name $m $d }
            }
            $values += ([string]$v).TrimEnd('.').ToLowerInvariant()
        }
        $why = switch ($rcode) {
            0 { if ($values.Count -gt 0) { 'ok' } else { 'no_answer' } }
            2 { 'servfail' }
            3 { 'nxdomain' }
            5 { 'refused' }
            default { 'failed' }
        }
    } catch { $why = 'failed' }
    if ($why -eq 'ok') { "metric up 1 $t reason=ok" } else { "metric up 0 $t reason=$why" }
    "metric query_ms $($clock.ElapsedMilliseconds) $t"
    "metric answers $($values.Count) $t"
    $bad = $why -ne 'ok'
    if ($null -ne $want -and $want -ne '') {
        $w = $want.ToLowerInvariant().TrimEnd('.')
        # An IPv6 address in the form .NET writes it.
        $ip = $null
        if ([System.Net.IPAddress]::TryParse($w, [ref]$ip)) { $w = $ip.ToString() }
        if ($values -contains $w) { "metric matches 1 $t" } else { "metric matches 0 $t"; $bad = $true }
    }
    if ($bad) { $failed++ }
}
"metric targets $n"
"metric targets_failed $failed"
if ($n -gt 50) { "metric targets_not_shown $($n - 50)" }
exit 0
