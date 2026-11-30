#Requires -Version 5.1

<#
.SYNOPSIS
    diag.ps1 - IBM Db2: its diagnostic log, through SQL: the records of the last minutes by level, and the administration notifications, by message, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Connects as status.ps1 does (db2cli, a db2cli.ini of its own, the role
    packs/db2/README.md grants) and reads the instance's diagnostic log
    (db2diag.log) and its administration notifications through
    PD_GET_DIAG_HIST: no file is read, so the job runs from any machine. Of
    the last DB2_DIAG_SECONDS (300: the job's 5 minutes): the records, and
    those at each level (critical, severe, error, warning); the
    administration notifications (ADM messages: what Db2 writes for its
    administrators, such as a full log, a failed archive, a tablespace full)
    at warning and above; and each message, how often, at its highest level.

    Db2 writes many records at level error that are its own (an internal
    return code on the way, a configuration file it could not open): count
    them, but alert on the notifications, and on severe and critical.

    DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
    job's secret line) as status.ps1 says; the password on no command line.

    Metrics:
      records              of the last DB2_DIAG_SECONDS, in the diagnostic log
      critical             of those, critical
      severe               of those, severe
      errors               of those, at level error (many are Db2's own)
      warnings             of those, warnings
      notifications        administration notifications (ADM) at warning and
                           above
      notification_count   of each message (ADM, and others with a number),
                           how many, tagged message=<ADM1823 ...> and
                           level=<critical, severe, error, warning>; the 20
                           most frequent
      up                   0, with reason=unreachable, when the database
                           does not answer (and nothing else is printed)

    Example output:
      metric records 41
      metric critical 0
      metric severe 0
      metric errors 6
      metric warnings 3
      metric notifications 2
      metric notification_count 2 message=ADM1823 level=error

    Reading the results (starting points: tune them to your database):
      Healthy  critical 0; severe 0; notifications 0.
      Watch    notifications above 0: notification_count says which (look
               the message up: db2 ? ADM1823); warnings rising.
      Act      critical above 0; severe above 0; a notification at level
               error or above.

    Requires: Windows PowerShell 5.1 or PowerShell 7, IBM Data Server Driver for ODBC and
      CLI (db2cli.exe), and a user with the role packs/db2/README.md grants
    Exit code: 0 on success, database up or down; 1 if the database refuses
      the login or the query, or db2cli is missing
#>

$ErrorActionPreference = 'Stop'
$me = 'diag'

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>..., which
# the footer turns into a metric line: the same query as Linux's and macOS's.
$sql = @'
SELECT 'm|records|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL));
SELECT 'm|critical|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'C';
SELECT 'm|severe|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'S';
SELECT 'm|errors|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'E';
SELECT 'm|warnings|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE LEVEL = 'W';
SELECT 'm|notifications|' || VARCHAR(COUNT(*)) FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE MSGTYPE = 'ADM' AND LEVEL IN ('C', 'S', 'E', 'W');
SELECT 'm|notification_count|' || VARCHAR(COUNT(*)) || '|message=' || MSGTYPE || VARCHAR(MSGNUM) || '|level=' || CASE MIN(CASE LEVEL WHEN 'C' THEN 1 WHEN 'S' THEN 2 WHEN 'E' THEN 3 ELSE 4 END) WHEN 1 THEN 'critical' WHEN 2 THEN 'severe' WHEN 3 THEN 'error' ELSE 'warning' END FROM TABLE(PD_GET_DIAG_HIST(NULL, NULL, NULL, CURRENT TIMESTAMP - WINDOW SECONDS, NULL)) WHERE MSGNUM IS NOT NULL AND LEVEL IN ('C', 'S', 'E', 'W') GROUP BY MSGTYPE, MSGNUM ORDER BY COUNT(*) DESC FETCH FIRST 20 ROWS ONLY;
'@

# db2cli: DB2_CLIDRIVER's, else IBM_DB_HOME's, else the one on the PATH.
$client = $null
foreach ($d in @($env:DB2_CLIDRIVER, $env:IBM_DB_HOME)) {
    if ($d -and (Test-Path -LiteralPath (Join-Path $d 'bin\db2cli.exe'))) { $client = Join-Path $d 'bin\db2cli.exe'; break }
}
if (-not $client) { $c = Get-Command db2cli.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1; if ($c) { $client = $c.Source } }
if (-not $client) { [Console]::Error.WriteLine("${me}: db2cli not found: install IBM Data Server Driver for ODBC and CLI, and set DB2_CLIDRIVER to its folder (or put its bin on the PATH)"); exit 1 }
if (-not $env:DB2_PASSWORD) { [Console]::Error.WriteLine("${me}: no password: the job's secret line gives DB2_PASSWORD"); exit 1 }
if (-not $env:DB2_DATABASE) { [Console]::Error.WriteLine("${me}: no DB2_DATABASE: set it to the database's name"); exit 1 }
if ($env:DB2_PASSWORD -match "[`r`n]") { [Console]::Error.WriteLine("${me}: the password holds a line break, which db2cli.ini cannot"); exit 1 }
$window = if ($env:DB2_DIAG_SECONDS) { $env:DB2_DIAG_SECONDS } else { '300' }
if ($window -notmatch '^[0-9]+$') { [Console]::Error.WriteLine("${me}: DB2_DIAG_SECONDS is not a number of seconds: $window"); exit 1 }
$dbHost = if ($env:DB2_HOST) { $env:DB2_HOST } else { 'localhost' }
$port = if ($env:DB2_PORT) { $env:DB2_PORT } else { '50000' }
$user = if ($env:DB2_USER) { $env:DB2_USER } else { 'vigilmon' }

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('vigil-db2.' + [System.Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    # The folder, this account's alone, before the password goes in it.
    # Through .NET, not Get-Acl: a job started from PowerShell 7 into 5.1
    # inherits 7's module path, and 5.1 cannot load Get-Acl's module then.
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $sec.SetAccessRuleProtection($true, $false)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule([System.Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
    $di = New-Object System.IO.DirectoryInfo $work
    if ($di.PSObject.Methods['SetAccessControl']) { $di.SetAccessControl($sec) } else { [System.IO.FileSystemAclExtensions]::SetAccessControl($di, $sec) }
    # The connection, in a db2cli.ini of this job's own: the password in it,
    # never on a command line. How it is sent is the server's to say.
    $ini = "[VIGIL]`r`nDatabase=$($env:DB2_DATABASE)`r`nHostname=$dbHost`r`nPort=$port`r`nProtocol=TCPIP`r`nUID=$user`r`nPWD=$($env:DB2_PASSWORD)`r`nConnectTimeout=10`r`nQueryTimeout=30`r`n"
    if ($env:DB2_AUTHENTICATION) { $ini += "Authentication=$($env:DB2_AUTHENTICATION)`r`n" }
    if ($env:DB2_SSL_CERT) { $ini += "Security=SSL`r`nSSLServerCertificate=$($env:DB2_SSL_CERT)`r`n" }
    [System.IO.File]::WriteAllText((Join-Path $work 'db2cli.ini'), $ini)
    [System.IO.File]::WriteAllText((Join-Path $work 'q.sql'), $sql.Replace('WINDOW', $window))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $client
    $psi.Arguments = 'execsql -dsn VIGIL -inputsql "' + (Join-Path $work 'q.sql') + '"'
    $psi.WorkingDirectory = $work
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['DB2CLIINIPATH'] = $work
    # The driver's DLLs are in its bin folder.
    $psi.EnvironmentVariables['PATH'] = (Split-Path -Parent $client) + ';' + $env:PATH
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.WaitForExit()
    $out = $outTask.Result + $errTask.Result
    $rc = $p.ExitCode
}
finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

$lines = $out -split "`r?`n"
# db2cli carries on past a statement that fails, and exits 0: what failed is
# in its SQLState lines. Warnings (01...) and no rows (02000) are not
# failures.
$states = @($lines | ForEach-Object { if ($_ -match 'SQLState\s*:\s*([0-9A-Z]{5})') { $Matches[1] } } | Where-Object { $_ -notmatch '^(01|02)' })
$read = @($lines | Where-Object { $_ -match '^\s*m\|' })
if ($rc -eq 0 -and $states.Count -eq 0 -and $read.Count -gt 0) {
    # The readings as metric lines: a tag's value keeps A-Z, a-z, 0-9, _, .
    # and -, has anything else as _, at most 120 characters. A value gets the
    # 0 Db2 leaves out before a decimal point (.05).
    foreach ($l in $read) {
        $f = $l.Trim().Split('|')
        if ($f.Count -lt 3 -or $f[2] -eq '') { continue }
        $v = $f[2] -replace '^\.', '0.' -replace '^-\.', '-0.'
        $line = 'metric ' + $f[1] + ' ' + $v
        for ($i = 3; $i -lt $f.Count; $i++) {
            $e = $f[$i].IndexOf('=')
            if ($e -lt 1) { continue }
            $t = ($f[$i].Substring($e + 1).Trim() -replace '[^A-Za-z0-9_.-]', '_')
            if ($t -eq '') { $t = 'none' }
            if ($t.Length -gt 120) { $t = $t.Substring(0, 120) }
            $line += ' ' + $f[$i].Substring(0, $e) + '=' + $t
        }
        Write-Output $line
    }
    exit 0
}
$why = (($lines | ForEach-Object { if ($_ -match '(SQL\d+[NC] .*)') { $Matches[1] } }) | Select-Object -First 2) -join ' '
if (-not $why) { $why = (($out -replace '\s+', ' ').Trim()) }
if ($why.Length -gt 300) { $why = $why.Substring(0, 300) }
# It could not be reached: a reading, not a failure (SQL30081N). A refused
# login and a failed query are failures.
if ($out -match 'SQL30082N') { [Console]::Error.WriteLine("${me}: the database refused the login: $why"); exit 1 }
if ($out -match 'SQL30081N|SQL1336N') { Write-Output 'metric up 0 reason=unreachable'; exit 0 }
[Console]::Error.WriteLine("${me}: the query failed: $why")
exit 1
