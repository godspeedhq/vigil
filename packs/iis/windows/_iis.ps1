<#
.SYNOPSIS
    _iis.ps1 - what the iis pack's scripts share on Windows: IIS's performance counters, the tags and numbers, and the certificates. Each job's script dot-sources it; it is never run as a job.
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
#>

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:Inv = [Globalization.CultureInfo]::InvariantCulture
$script:Now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

function Get-InnerMessage($E) {
    while ($E.InnerException) { $E = $E.InnerException }
    return $E.Message
}
# Stop the run, saying why.
function Stop-Run([string]$why) {
    [Console]::Error.WriteLine("${Job}: $why")
    exit 1
}

# A tag's value: no spaces, quotes or control characters, never empty, at
# most 120 characters.
function Safe($s) {
    $s = ([string]$s) -replace '[^A-Za-z0-9@._:/+-]', '_'
    if (-not $s) { return 'none' }
    if ($s.Length -gt 120) { return $s.Substring(0, 120) }
    return $s
}
# A number from anything: nothing is 0, true is 1, '45.3%' is 45.3.
function N($v) {
    if ($null -eq $v) { return [double]0 }
    if ($v -is [bool]) { if ($v) { return [double]1 } else { return [double]0 } }
    if ($v -is [string]) {
        $d = [double]0
        if ([double]::TryParse($v.Trim().TrimEnd('%'), [Globalization.NumberStyles]::Float, $script:Inv, [ref]$d)) { return $d }
        return [double]0
    }
    return [double]$v
}
# metric <name> <value> [tags]
function M([string]$name, $v, [string]$tags) {
    $t = if ($tags) { ' ' + $tags } else { '' }
    "metric $name $((N $v).ToString('0.##', $script:Inv))$t"
}

# Read-Certs <endpoint>...: each endpoint's certificate, from a TLS
# handshake (host:port, or host:port/name to ask for another name). Nothing
# is sent but the handshake. IIS_CACERT, a CA file, checks a private CA.
$script:Ca = $null
if ($env:IIS_CACERT) {
    try { $script:Ca = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $env:IIS_CACERT }
    catch { Stop-Run "IIS_CACERT: cannot read $($env:IIS_CACERT): $(Get-InnerMessage $_.Exception)" }
}
$script:Seen = $null
$script:SeenErrors = $null
$script:Keep = [System.Net.Security.RemoteCertificateValidationCallback] {
    param($Sender, $Cert, $Chain, $Errors)
    $script:Seen = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList $Cert
    $script:SeenErrors = $Errors
    if ($Errors -eq [System.Net.Security.SslPolicyErrors]::RemoteCertificateChainErrors -and $script:Ca) {
        $c = New-Object System.Security.Cryptography.X509Certificates.X509Chain
        $c.ChainPolicy.RevocationMode = [System.Security.Cryptography.X509Certificates.X509RevocationMode]::NoCheck
        $c.ChainPolicy.VerificationFlags = [System.Security.Cryptography.X509Certificates.X509VerificationFlags]::AllowUnknownCertificateAuthority
        [void]$c.ChainPolicy.ExtraStore.Add($script:Ca)
        # The intermediates the server sent (Caddy's local CA has one): .NET
        # Framework has them in the chain's elements, PowerShell 7's .NET in
        # its extra store.
        if ($Chain) {
            foreach ($e in @($Chain.ChainElements)) { if ($e.Certificate.Thumbprint -ne $script:Seen.Thumbprint) { [void]$c.ChainPolicy.ExtraStore.Add($e.Certificate) } }
            foreach ($x in @($Chain.ChainPolicy.ExtraStore)) { if ($x) { [void]$c.ChainPolicy.ExtraStore.Add($x) } }
        }
        if ($c.Build($script:Seen) -and $c.ChainElements[$c.ChainElements.Count - 1].Certificate.Thumbprint -eq $script:Ca.Thumbprint) {
            $script:SeenErrors = [System.Net.Security.SslPolicyErrors]::None
        }
    }
    # Every certificate is let through: the job reads it, and sends nothing.
    return $true
}
function Read-Certs($list) {
    # Caddy's: whether its admin API answered, asked for the site names.
    if ($null -ne $script:CaddyUp) { M 'up' $script:CaddyUp; if (-not $script:CaddyUp) { return } }
    if ($null -ne $script:SitesFound) { M 'sites_found' $script:SitesFound }
    $list = @($list | Where-Object { $_ })
    $i = 0
    foreach ($e in $list) {
        if (++$i -gt 50) { M 'certs_not_shown' ($list.Count - 50); return }
        $t = "endpoint=$(Safe $e)"
        $hp, $name = ([string]$e) -split '/', 2
        $h = $hp.Substring(0, $hp.LastIndexOf(':')); $port = [int]$hp.Substring($hp.LastIndexOf(':') + 1)
        if (-not $name) { $name = $h }
        $script:Seen = $null
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $wait = $tcp.BeginConnect($h, $port, $null, $null)
            if (-not $wait.AsyncWaitHandle.WaitOne(10000)) { M 'tls_up' 0 $t; continue }
            $tcp.EndConnect($wait)
            $s = $tcp.GetStream(); $s.ReadTimeout = 10000; $s.WriteTimeout = 10000
            $ssl = New-Object System.Net.Security.SslStream($s, $false, $script:Keep)
            $protocols = [System.Security.Authentication.SslProtocols]::Tls12
            if ($PSVersionTable.PSEdition -eq 'Core') { $protocols = [System.Security.Authentication.SslProtocols]::None }
            $ssl.AuthenticateAsClient($name, $null, $protocols, $false)
            $proto = [string]$ssl.SslProtocol
        } catch {
            if (-not $script:Seen) { M 'tls_up' 0 $t; continue }
            $proto = 'unknown'
        } finally { $tcp.Close() }
        $c = $script:Seen
        M 'tls_up' 1 $t
        $end = ([DateTimeOffset]$c.NotAfter.ToUniversalTime()).ToUnixTimeSeconds()
        $begin = ([DateTimeOffset]$c.NotBefore.ToUniversalTime()).ToUnixTimeSeconds()
        M 'cert_expires_days' ([Math]::Floor(($end - $script:Now) / 86400)) $t
        M 'cert_valid' $(if ($script:Now -lt $end -and $begin -le $script:Now) { 1 } else { 0 }) $t
        $ok = $script:SeenErrors -eq [System.Net.Security.SslPolicyErrors]::None
        $why = if ($ok) { 'ok' } else { ([string]$script:SeenErrors) -replace ', ', '+' }
        M 'cert_verified' $(if ($ok) { 1 } else { 0 }) "$t reason=$(Safe $why)"
        $issuer = if ($c.Issuer -match 'CN=([^,]+)') { $Matches[1] } else { $c.Issuer }
        Write-Output "metric cert_info 1 $t issuer=$(Safe $issuer) protocol=$(Safe $proto)"
    }
}

# Get-Set <counter set>: every instance's counters, @{ <instance> =
# @{ <counter> = <value> } }, the names as IIS wrote them (Get-Counter
# lowercases them); $null when the set is not there (IIS not installed, or
# its service stopped).
function Get-Set([string]$set) {
    try { $list = Get-Counter -ListSet $set -ErrorAction Stop } catch { return $null }
    $names = @{}
    foreach ($p in @($list.PathsWithInstances)) {
        $m = [regex]::Match($p, '^\\[^(]+\((.*)\)\\([^\\]+)$')
        if ($m.Success) { $names[$m.Groups[1].Value.ToLowerInvariant()] = $m.Groups[1].Value; $names['#' + $m.Groups[2].Value.ToLowerInvariant()] = $m.Groups[2].Value }
    }
    try { $samples = (Get-Counter -Counter "\$set(*)\*" -ErrorAction Stop).CounterSamples } catch { return $null }
    $r = @{}
    foreach ($x in $samples) {
        $i = [string]$x.InstanceName
        if ($names.ContainsKey($i)) { $i = $names[$i] }
        $c = $x.Path.Substring($x.Path.LastIndexOf([char]92) + 1)
        if (-not $r.ContainsKey($i)) { $r[$i] = @{} }
        $r[$i][$c.ToLowerInvariant()] = $x.CookedValue
    }
    return $r
}
# The instances of a set, _Total left out, sorted.
function Get-Instances($set) { return @($set.Keys | Where-Object { $_ -ne '_Total' -and $_ -ne '_total' } | Sort-Object) }
