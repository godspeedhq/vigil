#Requires -Version 5.1

<#
.SYNOPSIS
    backups.ps1 - IBM Db2: since the last full backup and the last of any kind, whether the last failed, and the transaction logs archived, from the database's own history, on Windows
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
    packs/db2/README.md grants) and reads the database's recovery history
    (SYSIBMADM.DB_HISTORY), which every backup and every archived log is
    written to, success or not: how long since the last full backup that
    succeeded (online or offline), and since the last backup of any kind
    (incremental and delta too); whether the last backup failed, and how many
    failed in the last 24 hours; whether logs are archived (LOGARCHMETH1); and
    how long since a log was last archived, and how many archives failed in
    the last 24 hours. A database whose logs are archived and whose archiving
    stops keeps its logs, until the log path fills.

    DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
    job's secret line) as status.ps1 says; the password on no command line.

    Metrics:
      last_full_backup_seconds   since the last full backup that succeeded
                                 ended (none in the history: no reading)
      last_backup_seconds        since the last backup of any kind that
                                 succeeded ended
      backup_failed              1 when the last backup failed, else 0;
                                 tagged sqlcode=<its SQLCODE>
      backups_failed_24h         backups that failed in the last 24 hours
      archive_logging            1 when logs are archived (LOGARCHMETH1 not
                                 OFF), else 0
      last_log_archive_seconds   since a log was last archived
      log_archives_failed_24h    archives that failed in the last 24 hours
      up                         0, with reason=unreachable, when the database
                                 does not answer (and nothing else is printed)

    Example output:
      metric last_full_backup_seconds 41200
      metric last_backup_seconds 3300
      metric backup_failed 0 sqlcode=0
      metric backups_failed_24h 0
      metric archive_logging 1
      metric last_log_archive_seconds 120
      metric log_archives_failed_24h 0

    Reading the results (starting points: tune them to your schedule):
      Healthy  last_full_backup_seconds within your schedule (a day, a week);
               backup_failed 0; archive_logging 1 where you recover to a
               point in time; last_log_archive_seconds near your log's pace.
      Watch    last_full_backup_seconds past your schedule;
               backups_failed_24h above 0; last_log_archive_seconds far past
               your log's pace (archiving may have stopped).
      Act      backup_failed 1; log_archives_failed_24h above 0;
               last_full_backup_seconds far past your schedule.

    Requires: Windows PowerShell 5.1 or PowerShell 7, IBM Data Server Driver for ODBC and
      CLI (db2cli.exe), and a user with the role packs/db2/README.md grants
    Exit code: 0 on success, database up or down; 1 if the database refuses
      the login or the query, or db2cli is missing
#>

$ErrorActionPreference = 'Stop'
$me = 'backups'

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>..., which
# the footer turns into a metric line: the same query as Linux's and macOS's.
$sql = @'
SELECT 'm|last_full_backup_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND OPERATIONTYPE IN ('F', 'N') AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|last_backup_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|backup_failed|' || CASE WHEN SQLCODE < 0 THEN '1' ELSE '0' END || '|sqlcode=' || COALESCE(VARCHAR(SQLCODE), '0') FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' ORDER BY START_TIME DESC FETCH FIRST 1 ROW ONLY;
SELECT 'm|backups_failed_24h|' || VARCHAR(COUNT(*)) FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'B' AND SQLCODE < 0 AND TIMESTAMP_FORMAT(START_TIME, 'YYYYMMDDHH24MISS') > CURRENT TIMESTAMP - 24 HOURS;
SELECT 'm|archive_logging|' || CASE WHEN VALUE = 'OFF' THEN '0' ELSE '1' END FROM SYSIBMADM.DBCFG WHERE NAME = 'logarchmeth1';
SELECT 'm|last_log_archive_seconds|' || VARCHAR(MIN((DAYS(CURRENT TIMESTAMP) - DAYS(T)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(T))) FROM (SELECT TIMESTAMP_FORMAT(END_TIME, 'YYYYMMDDHH24MISS') T FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'X' AND (SQLCODE IS NULL OR SQLCODE >= 0) AND END_TIME IS NOT NULL) X HAVING COUNT(*) > 0;
SELECT 'm|log_archives_failed_24h|' || VARCHAR(COUNT(*)) FROM SYSIBMADM.DB_HISTORY WHERE OPERATION = 'X' AND SQLCODE < 0 AND TIMESTAMP_FORMAT(START_TIME, 'YYYYMMDDHH24MISS') > CURRENT TIMESTAMP - 24 HOURS;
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
    [System.IO.File]::WriteAllText((Join-Path $work 'q.sql'), $sql)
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
