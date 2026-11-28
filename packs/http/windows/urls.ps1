#Requires -Version 5.1

<#
.SYNOPSIS
    urls.ps1 - HTTP and HTTPS URLs: whether each answers, its status code, why not, and how long the answer took, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Sends a GET to each URL in HTTP_TARGETS, as a client would, and reads
    the answer: its status code, and how long the whole answer took. A URL
    is up when it answers with a status below 400 (a redirect is an answer:
    it is not followed). One that does not answer says why: refused, no
    such host, unreachable, timeout, a TLS certificate it cannot trust or a
    handshake that failed, or an answer that is not HTTP. The answer's body
    is read and dropped. Each URL has HTTP_TIMEOUT seconds (10 by default).

    HTTP_TARGETS lists the URLs, separated by spaces: http:// or https://.
    A URL with a login in it (user:password@) is not checked: it would put
    the password where others read it. A URL's tag leaves out its query
    (after ?), which can hold a token. HTTPS is checked against the CAs
    Windows trusts: for certificates from a private CA, trust the CA in
    Windows. For a certificate's days to expiry, the tls pack reads them.

    Metrics:
      targets              the URLs in HTTP_TARGETS
      targets_down         of those, how many were not up
      up                   1 when it answered with a status below 400, else
                           0; tagged target=<the URL, without its query or a
                           login> and reason=<ok, http_error, refused,
                           no_such_host, unreachable, timeout, tls_failed,
                           bad_answer, bad_target>. http_error: a status of
                           400 or more; tls_failed: a certificate not
                           trusted or not for the name, or a handshake that
                           failed; bad_answer: not HTTP, or closed before
                           answering; bad_target: not an http:// or https://
                           URL, or one with a login
      status_code          the status it answered with, when it answered
      response_ms          the time from the start to the end of the answer,
                           when it answered
      targets_not_shown    URLs past the first 50, left out

    Example output:
      metric up 1 target=https://example.com/ reason=ok
      metric status_code 200 target=https://example.com/
      metric response_ms 84 target=https://example.com/
      metric up 0 target=https://shop.example.com/health reason=http_error
      metric status_code 503 target=https://shop.example.com/health
      metric response_ms 12 target=https://shop.example.com/health
      metric up 0 target=http://10.0.0.9:8080/ reason=refused
      metric targets 3
      metric targets_down 2

    Reading the results (starting points: tune them to your sites):
      Healthy  up 1, with the status_code you expect (a 200 from a health
               endpoint; a 301 or 302 from a page that sends you on);
               targets_down 0.
      Watch    response_ms well above its usual; a status_code that changed
               (a 200 that is now a 302 to a login page).
      Act      up 0 (reason says why: http_error with its status_code, 5xx
               a server broken, 4xx a page gone or refused; refused or
               timeout, nothing answering; tls_failed, clients refusing it
               too); targets_down above 0.

    Requires: PowerShell 5.1 or later, nothing else
    Exit code: 0, whatever the URLs

    Example (vigil.config):
      [job.http_urls]
      file        = packs\http\urls.ps1
      metric_name = http
      run_every   = 1m
      env         = HTTP_TARGETS=https://example.com/ https://shop.example.com/health http://10.0.0.9:8080/
#>

$ErrorActionPreference = 'Stop'
$Limit = 10
if ($env:HTTP_TIMEOUT -match '^[0-9]+$') { $Limit = [int]$env:HTTP_TIMEOUT }

function Safe($s) {
    $s = ([string]$s) -replace '[^A-Za-z0-9@._:/+-]', '_'
    if (-not $s) { return 'none' }
    if ($s.Length -gt 120) { return $s.Substring(0, 120) }
    return $s
}

# Windows PowerShell offers old TLS versions alone unless told: the TLS
# versions Windows allows, as PowerShell 7 does (TLS 1.2 where this .NET
# cannot be told that).
if ($PSVersionTable.PSEdition -ne 'Core') {
    $P = [Net.SecurityProtocolType]
    if ([enum]::IsDefined($P, 'SystemDefault')) { [Net.ServicePointManager]::SecurityProtocol = $P::SystemDefault }
    else { [Net.ServicePointManager]::SecurityProtocol = $P::Tls12 }
}

# Why-Failed: why a request had no answer, from the exception and those
# inside it.
function Why-Failed($Err) {
    $all = @()
    $x = $Err
    while ($x) { $all += $x; $x = $x.InnerException }
    $web = $all | Where-Object { $_ -is [Net.WebException] } | Select-Object -First 1
    $sock = $all | Where-Object { $_ -is [Net.Sockets.SocketException] } | Select-Object -First 1
    $st = if ($web) { [string]$web.Status } else { '' }
    if ($st -eq 'Timeout' -or ($all | Where-Object { $_ -is [TimeoutException] -or $_ -is [Threading.Tasks.TaskCanceledException] })) { return 'timeout' }
    if ($st -eq 'NameResolutionFailure') { return 'no_such_host' }
    if ($sock) {
        switch ([string]$sock.SocketErrorCode) {
            'ConnectionRefused' { return 'refused' }
            { $_ -in 'HostNotFound', 'NoData', 'TryAgain' } { return 'no_such_host' }
            { $_ -in 'HostUnreachable', 'NetworkUnreachable', 'HostDown', 'NetworkDown' } { return 'unreachable' }
            'TimedOut' { return 'timeout' }
        }
    }
    if ($st -in 'TrustFailure', 'SecureChannelFailure' -or ($all | Where-Object { $_ -is [Security.Authentication.AuthenticationException] })) { return 'tls_failed' }
    if ($st -eq 'ConnectFailure') { return 'unreachable' }
    return 'bad_answer'
}

$list = @(([string]$env:HTTP_TARGETS) -split '\s+' | Where-Object { $_ })
$n = 0
$down = 0
foreach ($e in $list) {
    if (++$n -gt 50) { continue }
    # The tag: the URL without its query, and without a login, if it has one.
    $u = ($e -split '[?#]', 2)[0] -replace '^([A-Za-z]+://)[^/@]*@', '$1'
    $t = "target=$(Safe $u)"
    if ($e -notmatch '^https?://' -or $e -match '^[A-Za-z]+://[^/?#]*@') {
        "metric up 0 $t reason=bad_target"
        $down++
        continue
    }
    $code = $null
    $why = ''
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $resp = $null
    try {
        $r = [Net.HttpWebRequest]::Create($e)
        $r.Method = 'GET'
        $r.AllowAutoRedirect = $false
        $r.KeepAlive = $false
        $r.Timeout = $Limit * 1000
        $r.ReadWriteTimeout = $Limit * 1000
        $r.UserAgent = 'vigil-http-pack/1.0'
        try { $resp = $r.GetResponse() }
        catch {
            $x = $_.Exception
            while ($x -and -not ($x -is [Net.WebException])) { $x = $x.InnerException }
            if ($x -and $x.Response) { $resp = $x.Response } else { throw }
        }
        $code = [int]$resp.StatusCode
        $s = $resp.GetResponseStream()
        $buf = New-Object byte[] 65536
        while ($s.Read($buf, 0, $buf.Length) -gt 0) { if ($clock.ElapsedMilliseconds -gt $Limit * 1000) { $why = 'timeout'; break } }
    } catch {
        if ($null -eq $code) { $why = Why-Failed $_.Exception } else { $why = 'timeout' }
    } finally { if ($resp) { $resp.Close() } }
    $clock.Stop()
    if (-not $why) { $why = if ($code -lt 400) { 'ok' } else { 'http_error' } }
    if ($why -eq 'ok') { "metric up 1 $t reason=ok" } else { "metric up 0 $t reason=$why"; $down++ }
    if ($null -ne $code) {
        "metric status_code $code $t"
        "metric response_ms $($clock.ElapsedMilliseconds) $t"
    }
}
"metric targets $n"
"metric targets_down $down"
if ($n -gt 50) { "metric targets_not_shown $($n - 50)" }
exit 0
