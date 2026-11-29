#Requires -Version 5.1

<#
.SYNOPSIS
    memory.ps1 - a Memcached server's memory: how full, and what it evicts,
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
    Asks the server for its stats, its settings, and its items' and slabs'
    stats, and reports the memory its items take against its limit (-m), the
    memory it has taken for them, its items, and what it throws out: items
    evicted to make room (and those evicted never read), stores refused for
    want of memory, and how recently the last item evicted had been used.

    Connects to MEMCACHED_HOST and MEMCACHED_PORT, set by the job, and speaks
    the server's text protocol itself, with .NET: there is nothing to
    install. MEMCACHED_TLS=1 connects with TLS (Memcached 1.6 started with
    -Z), the server's certificate checked against Windows' trusted CAs or
    MEMCACHED_CACERT, a CA file, and its name against MEMCACHED_HOST. It
    sends "stats" requests and nothing that reads or changes an item.

    Metrics:
        up                         1 when the server answers, else 0
        used_bytes                 memory its items take
        max_bytes                  its limit (-m), tagged evictions=<on, or
                                   off: -M, stores are refused when it is
                                   full>
        used_pct                   used_bytes as a percent of the limit
        allocated_bytes            memory it has taken for items (it takes it
                                   a page at a time, and keeps it)
        allocated_pct              allocated_bytes as a percent of the limit:
                                   at 100, every new item takes an old one's
                                   place
        items                      items it holds
        evictions_count            items thrown out to make room, before their
                                   time (a running total)
        evicted_unfetched_count    of those, items never read once (a running
                                   total)
        expired_unfetched_count    items that ran out their time never read (a
                                   running total)
        reclaimed_count            new items stored in an expired item's place
                                   (a running total)
        outofmemory_count          stores that found no memory to take, of
                                   every item size (a running total)
        last_evicted_idle_seconds  how long the last item evicted had gone
                                   unread; left out before the first eviction
        oldest_item_seconds        how long ago the least recently used item
                                   it holds was last used

    Example output (the rest are in the same form):
      metric up 1
      metric used_bytes 7059456
      metric max_bytes 8388608 evictions=on
      metric used_pct 84
      metric allocated_pct 100
      metric evictions_count 1696
      metric last_evicted_idle_seconds 0

    Reading the results (starting points: tune them to the cache):
      Healthy  allocated_pct below 100, or at 100 with evictions_count flat
               or slow; last_evicted_idle_seconds long (hours): what it
               throws out had gone unused; oldest_item_seconds longer than
               the items' time to live.
      Watch    evictions_count rising steadily; last_evicted_idle_seconds
               falling to minutes: items still in use are thrown out, and
               become misses (memcached_status's hit_pct);
               evicted_unfetched_count rising with evictions_count: items
               stored and never read, a waste of the cache.
      Act      last_evicted_idle_seconds near 0 with evictions_count rising
               fast: the cache is too small for what it is given (raise -m,
               or add servers); outofmemory_count rising, or evictions=off
               and allocated_pct at 100: stores fail. The _count totals
               restart with the server: graph them as a rate.

    When the server cannot be reached, it prints up 0 and succeeds: that is a
    reading. At its limit of connections, it prints up 1 and nothing else.

    Requires: Windows PowerShell 5.1 or PowerShell 7
    Exit code: 0 on success, or when the server cannot be reached; 1 if what
      answers is not Memcached, or refuses stats (a server that asks for a
      login, -Y), or the TLS handshake fails
#>

$ErrorActionPreference = 'Stop'
$job = 'memory'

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

$r = Get-McStats @('stats', 'stats settings', 'stats items', 'stats slabs')
# Not reached at all: a reading, not a failure.
if ($r.State -eq 'down') { Write-Output 'metric up 0'; exit 0 }
# At its limit (-c): up, and nothing else read (memcached_status reports it,
# as accepting 0).
if ($r.State -eq 'full') {
    Write-Output 'metric up 1'
    [Console]::Error.WriteLine("${job}: the server turned this connection away: it is at its limit of connections (-c)")
    exit 0
}
if ($r.State -ne 'up') {
    [Console]::Error.WriteLine("${job}: $($r.Why)")
    exit 1
}
$v = $r.Sections[0]
$settings = $r.Sections[1]
$items = $r.Sections[2]
$slabs = $r.Sections[3]
function Test-Number { param($X) return ("$X" -match '^-?[0-9]+(\.[0-9]+)?$') }
function Write-Metric {
    param([string]$Name, [hashtable]$T, [string]$Key)
    if ($T.ContainsKey($Key) -and (Test-Number $T[$Key])) { Write-Output "metric $Name $($T[$Key])" }
}
function Write-Pct {
    param([string]$Name, $A, $B)
    if ((Test-Number $A) -and (Test-Number $B) -and [double]$B -gt 0) {
        Write-Output "metric $Name $([long][Math]::Floor(100 * [double]$A / [double]$B))"
    }
}
Write-Output 'metric up 1'
Write-Metric used_bytes $v bytes
if (Test-Number $v['limit_maxbytes']) {
    $evict = if ($settings['evictions'] -eq 'off') { 'off' } else { 'on' }
    Write-Output "metric max_bytes $($v['limit_maxbytes']) evictions=$evict"
}
Write-Pct used_pct $v['bytes'] $v['limit_maxbytes']
Write-Metric allocated_bytes $slabs total_malloced
Write-Pct allocated_pct $slabs['total_malloced'] $v['limit_maxbytes']
Write-Metric items $v curr_items
Write-Metric evictions_count $v evictions
Write-Metric evicted_unfetched_count $v evicted_unfetched
Write-Metric expired_unfetched_count $v expired_unfetched
Write-Metric reclaimed_count $v reclaimed
# Per item size (slab class): items:<class>:<name>.
$oom = $null
$oldest = $null
$best = $null
foreach ($k in $items.Keys) {
    $p = $k.Split(':')
    if ($p.Count -ne 3 -or -not (Test-Number $items[$k])) { continue }
    $n = [double]$items[$k]
    switch ($p[2]) {
        'outofmemory' { if ($null -eq $oom) { $oom = 0 }; $oom += $n }
        'age' { if ($null -eq $oldest -or $n -gt $oldest) { $oldest = $n } }
        'evicted_time' {
            # The most recent eviction of all: the class whose evicted item
            # had gone unread the least.
            $e = $items["items:$($p[1]):evicted"]
            if ((Test-Number $e) -and [double]$e -gt 0 -and ($null -eq $best -or $n -lt $best)) { $best = $n }
        }
    }
}
if ($null -ne $oom) { Write-Output "metric outofmemory_count $oom" }
if ($null -ne $best) { Write-Output "metric last_evicted_idle_seconds $best" }
if ($null -ne $oldest) { Write-Output "metric oldest_item_seconds $oldest" }
exit 0
