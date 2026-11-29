#Requires -Version 5.1

<#
.SYNOPSIS
    status.ps1 - a Memcached server's health: up, connections, and lookups,
    on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Asks the server for its stats, and reports whether it answers and what it
    is, its connections against its limit, connections it refused at the
    limit, and running totals of gets, sets, the gets that found their item
    and those that did not, and stores it refused.

    Connects to MEMCACHED_HOST and MEMCACHED_PORT, set by the job, and speaks
    the server's text protocol itself, with .NET: there is nothing to
    install. MEMCACHED_TLS=1 connects with TLS (Memcached 1.6 started with
    -Z), the server's certificate checked against Windows' trusted CAs or
    MEMCACHED_CACERT, a CA file, and its name against MEMCACHED_HOST. It
    sends "stats" and nothing that reads or changes an item.

    Metrics:
        up                            1 when the server answers, else 0
        info                          always 1, tagged version=<its version>
        uptime_seconds                how long it has run
        accepting                     1 while it accepts connections; 0 when it
                                      has stopped listening at its limit, or
                                      turned this run's connection away there
        connections                   connections open now (its own listening
                                      sockets among them)
        max_connections               its limit (-c, maxconns)
        connections_pct               connections as a percent of the limit
        rejected_connections_count    connections refused at the limit (a
                                      running total; 1.6 on: 1.5 counts every
                                      connection that closes)
        listen_disabled_count         times it stopped listening at the limit
                                      (a running total)
        connections_total_count       connections accepted (a running total)
        threads                       its worker threads
        gets_count                    get requests, each key counted (a running
                                      total)
        sets_count                    set requests (a running total)
        hits_count                    gets that found their item (a running
                                      total)
        misses_count                  gets that did not (a running total)
        expired_gets_count            misses for an item found but past its
                                      time (a running total)
        hit_pct                       hits as a percent of gets since the
                                      server started; left out before the first
        store_no_memory_count         stores refused, out of memory (evictions
                                      off, -M) (a running total; 1.6 on)
        store_too_large_count         stores refused, the item bigger than its
                                      largest (-I) (a running total; 1.6 on)
        read_bytes_count              bytes read from clients (a running total)
        written_bytes_count           bytes sent to them (a running total)

    Example output (the rest are in the same form):
      metric up 1
      metric info 1 version=1.6.45
      metric connections 12
      metric max_connections 1024
      metric connections_pct 1
      metric hit_pct 93

    Reading the results (starting points: tune them to the server):
      Healthy  up 1; connections_pct below 70; rejected_connections_count
               flat; hit_pct steady, at what the application expects.
      Watch    connections_pct 70 to 90: raise -c before clients are turned
               away; hit_pct falling: the cache holds less of what is asked
               for (memcached_memory says if it is full); misses_count rising
               faster than usual: an application restart, a flush, or keys
               that changed.
      Act      up 0; accepting 0, or rejected_connections_count or
               listen_disabled_count rising: clients are turned away at -c;
               store_no_memory_count rising: sets fail (evictions are off, and
               the memory is full); store_too_large_count rising: items larger
               than -I are not cached. The _count totals restart with the
               server: graph them as a rate.

    When the server cannot be reached, it prints up 0 and succeeds: that is a
    reading.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0 on success, server up or down; 1 if what answers is not
      Memcached, or refuses stats (a server that asks for a login, -Y), or
      the TLS handshake fails
#>

$ErrorActionPreference = 'Stop'
$job = 'status'

function Get-InnerMessage {
    param($E)
    while ($E.InnerException) { $E = $E.InnerException }
    return $E.Message
}
# MEMCACHED_CACERT: the server's certificate must chain to this CA, and name
# the server. Called by .NET during the handshake, on this thread.
$script:McCa = $null
$script:CheckCert = [System.Net.Security.RemoteCertificateValidationCallback] {
    param($Sender, $Cert, $Chain, $Errors)
    if ($Errors -eq [System.Net.Security.SslPolicyErrors]::None) { return $true }
    if ($Errors -ne [System.Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors) { return $false }
    $c = New-Object System.Security.Cryptography.X509Certificates.X509Chain
    $c.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
    $c.ChainPolicy.VerificationFlags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority
    [void]$c.ChainPolicy.ExtraStore.Add($script:McCa)
    if (-not $c.Build((New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $Cert))) { return $false }
    $top = $c.ChainElements[$c.ChainElements.Count - 1].Certificate
    if ($top.Thumbprint -ne $script:McCa.Thumbprint) { return $false }
    foreach ($s in $c.ChainStatus) {
        if ($s.Status -ne [System.Security.Cryptography.X509Certificates.X509ChainStatusFlags]::UntrustedRoot) { return $false }
    }
    return $true
}
# Each request in turn, read to its END. Returns State: up, with Sections
# (one name -> value table for each request); down, when the server could
# not be reached at all; full, when it turned the connection away at its
# limit; or failed, with Why.
function Get-McStats {
    param([string[]]$Requests)
    $server = if ($env:MEMCACHED_HOST) { $env:MEMCACHED_HOST } else { '127.0.0.1' }
    $port = 11211
    if ($env:MEMCACHED_PORT -and -not [int]::TryParse($env:MEMCACHED_PORT, [ref]$port)) {
        return @{ State = 'failed'; Why = "MEMCACHED_PORT is '$($env:MEMCACHED_PORT)', not a port" }
    }
    $tls = $false
    switch -regex ("$env:MEMCACHED_TLS") {
        '^(1|yes|true)$' { $tls = $true }
        '^(|0|no|false)$' { }
        default { return @{ State = 'failed'; Why = "MEMCACHED_TLS is '$($env:MEMCACHED_TLS)': set it to 1 for TLS, or 0" } }
    }
    if ($tls -and $env:MEMCACHED_CACERT) {
        try { $script:McCa = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $env:MEMCACHED_CACERT }
        catch { return @{ State = 'failed'; Why = "MEMCACHED_CACERT: cannot read $($env:MEMCACHED_CACERT): $(Get-InnerMessage $_.Exception)" } }
    }
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        # Not reached at all, within 15 seconds: down, a reading.
        try {
            $wait = $tcp.BeginConnect($server, $port, $null, $null)
            if (-not $wait.AsyncWaitHandle.WaitOne(15000)) { return @{ State = 'down'; Why = "no answer in 15 seconds" } }
            $tcp.EndConnect($wait)
        } catch {
            return @{ State = 'down'; Why = (Get-InnerMessage $_.Exception) }
        }
        $sections = New-Object System.Collections.ArrayList
        try {
            $stream = $tcp.GetStream()
            $stream.ReadTimeout = 10000
            $stream.WriteTimeout = 10000
            if ($tls) {
                if ($script:McCa) { $ssl = New-Object System.Net.Security.SslStream($stream, $false, $script:CheckCert) }
                else { $ssl = New-Object System.Net.Security.SslStream($stream, $false) }
                # Windows PowerShell's .NET offers TLS 1.2 only when asked;
                # PowerShell 7 takes what the system allows.
                $protocols = [System.Security.Authentication.SslProtocols]::Tls12
                if ($PSVersionTable.PSEdition -eq 'Core') { $protocols = [System.Security.Authentication.SslProtocols]::None }
                try { $ssl.AuthenticateAsClient($server, $null, $protocols, $false) }
                catch { return @{ State = 'failed'; Why = "the TLS handshake failed: $(Get-InnerMessage $_.Exception)" } }
                $stream = $ssl
            }
            $enc = New-Object System.Text.ASCIIEncoding
            $reader = New-Object System.IO.StreamReader($stream, $enc)
            foreach ($r in $Requests) {
                $b = $enc.GetBytes("$r`r`n")
                $stream.Write($b, 0, $b.Length)
                $stream.Flush()
                $t = @{}
                while ($true) {
                    $line = $reader.ReadLine()
                    if ($null -eq $line) {
                        if ($sections.Count -eq 0 -and $t.Count -eq 0) { return @{ State = 'failed'; Why = "${server}:$port did not answer stats" } }
                        return @{ State = 'failed'; Why = "${server}:$port closed the connection during '$r'" }
                    }
                    if ($line -eq 'END') { break }
                    if ($line.StartsWith('STAT ')) {
                        $w = $line.Split(' ')
                        if ($w.Count -ge 3) { $t[$w[1]] = $w[2] }
                        continue
                    }
                    # At its limit (-c), it answers a new connection with
                    # this, and closes it: up, but turning clients away.
                    if ($line.StartsWith('ERROR Too many open connections')) { return @{ State = 'full' } }
                    if ($line -eq 'ERROR' -or $line.StartsWith('CLIENT_ERROR') -or $line.StartsWith('SERVER_ERROR')) {
                        return @{ State = 'failed'; Why = "${server}:$port refused stats: $line (a server that asks for a login, -Y, is not read by this pack)" }
                    }
                    $shown = if ($line.Length -gt 80) { $line.Substring(0, 80) } else { $line }
                    return @{ State = 'failed'; Why = "${server}:$port is not Memcached: it answered '$shown'" }
                }
                [void]$sections.Add($t)
            }
            $b = $enc.GetBytes("quit`r`n")
            try { $stream.Write($b, 0, $b.Length) } catch { }
        } catch {
            return @{ State = 'failed'; Why = "${server}:$port did not answer stats: $(Get-InnerMessage $_.Exception)" }
        }
        return @{ State = 'up'; Sections = $sections }
    } finally {
        $tcp.Close()
    }
}

$r = Get-McStats @('stats')
if ($r.State -eq 'down') {
    Write-Output 'metric up 0'
    [Console]::Error.WriteLine("${job}: cannot reach the server: $($r.Why)")
    exit 0
}
if ($r.State -eq 'full') {
    Write-Output 'metric up 1'
    Write-Output 'metric accepting 0'
    [Console]::Error.WriteLine("${job}: the server turned this connection away: it is at its limit of connections (-c)")
    exit 0
}
if ($r.State -ne 'up') {
    [Console]::Error.WriteLine("${job}: $($r.Why)")
    exit 1
}
$v = $r.Sections[0]
function Test-Number { param($X) return ("$X" -match '^-?[0-9]+(\.[0-9]+)?$') }
function Write-Metric {
    param([string]$Name, [string]$Key)
    if ($v.ContainsKey($Key) -and (Test-Number $v[$Key])) { Write-Output "metric $Name $($v[$Key])" }
}
function ConvertTo-Tag {
    param([string]$X)
    $X = $X -replace '[^A-Za-z0-9_.-]', '_'
    if ($X) { return $X } else { return 'unknown' }
}
Write-Output 'metric up 1'
Write-Output "metric info 1 version=$(ConvertTo-Tag $v['version'])"
Write-Metric uptime_seconds uptime
Write-Metric accepting accepting_conns
Write-Metric connections curr_connections
Write-Metric max_connections max_connections
if ((Test-Number $v['curr_connections']) -and (Test-Number $v['max_connections']) -and [double]$v['max_connections'] -gt 0) {
    Write-Output "metric connections_pct $([long][Math]::Floor(100 * [double]$v['curr_connections'] / [double]$v['max_connections']))"
}
# Before 1.6, it counts every connection that closes, refused or not
# (1.5.22: 11 of 11 ordinary ones): no reading. Left out there.
$ver = "$($v['version'])".Split('.')
$major = 0; $minor = 0
[void][int]::TryParse($ver[0], [ref]$major)
if ($ver.Count -gt 1) { [void][int]::TryParse($ver[1], [ref]$minor) }
if ($major -gt 1 -or $minor -ge 6) { Write-Metric rejected_connections_count rejected_connections }
Write-Metric listen_disabled_count listen_disabled_num
Write-Metric connections_total_count total_connections
Write-Metric threads threads
Write-Metric gets_count cmd_get
Write-Metric sets_count cmd_set
Write-Metric hits_count get_hits
Write-Metric misses_count get_misses
Write-Metric expired_gets_count get_expired
if ((Test-Number $v['get_hits']) -and (Test-Number $v['get_misses'])) {
    $all = [double]$v['get_hits'] + [double]$v['get_misses']
    if ($all -gt 0) { Write-Output "metric hit_pct $([long][Math]::Floor(100 * [double]$v['get_hits'] / $all))" }
}
Write-Metric store_no_memory_count store_no_memory
Write-Metric store_too_large_count store_too_large
Write-Metric read_bytes_count bytes_read
Write-Metric written_bytes_count bytes_written
exit 0
