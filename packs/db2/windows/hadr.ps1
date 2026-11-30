#Requires -Version 5.1

<#
.SYNOPSIS
    hadr.ps1 - IBM Db2 HADR: the database's role, and for each standby whether it is connected and in peer state, how far behind it receives and replays, and how long the primary's commits wait for it, on Windows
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
    packs/db2/README.md grants) to the HADR primary, and reads MON_GET_HADR:
    its role (standard: no HADR; primary; standby), and for each standby:
    connected or not, and its state (PEER, or REMOTE_CATCHUP, DISCONNECTED
    ...) with the sync mode; the log the standby has not received yet
    (bytes); the log it has received and not replayed; how far, in time, the
    log it has received and the log it has replayed trail the primary's; the
    heartbeats it missed; how full its log spool is; and how long the
    primary's commits have waited for it (a running total).

    A standby takes no connection unless reads on standby are on (SQL1776N):
    point the job at the primary. Pointed at a standby, it reads
    role 1 role=standby, and nothing more.

    DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
    job's secret line) as status.ps1 says; the password on no command line.

    Metrics:
      role                  1, tagged role=<standard, primary, standby>
      standbys              the standbys the primary has (0: no HADR)
      connected             1 when the standby is connected, else 0; tagged
                            standby=<its host> and status=<CONNECTED,
                            DISCONNECTED, CONGESTED>
      peer                  1 when it is in PEER state, else 0; tagged
                            state=<PEER, REMOTE_CATCHUP, DISCONNECTED ...>
                            and syncmode=<SYNC, NEARSYNC, ASYNC, SUPERASYNC>
      log_gap_bytes         the log the standby has not received yet
      replay_gap_bytes      the log it has received and not replayed
      log_lag_seconds       how far the log it has received trails the
                            primary's, in time (0 once it has caught up:
                            just after it starts, the times can differ
                            while the log does not)
      replay_lag_seconds    how far the log it has replayed trails the
                            primary's: what a takeover now would not have
      heartbeats_missed     heartbeats it missed (a running total)
      spool_used_pct        of its log spool, in use (when it spools)
      commit_wait_ms_count  how long the primary's commits have waited for it
                            (a running total)
      up                    0, with reason=unreachable, when the database
                            does not answer (and nothing else is printed)

    Example output:
      metric role 1 role=primary
      metric standbys 1
      metric connected 1 standby=db2b status=CONNECTED
      metric peer 1 standby=db2b state=PEER syncmode=NEARSYNC
      metric log_gap_bytes 0 standby=db2b
      metric replay_gap_bytes 0 standby=db2b
      metric log_lag_seconds 0 standby=db2b
      metric replay_lag_seconds 0 standby=db2b
      metric heartbeats_missed 0 standby=db2b
      metric commit_wait_ms_count 412 standby=db2b

    Reading the results (starting points: tune them to your sync mode):
      Healthy  connected 1; peer 1 (in SYNC and NEARSYNC); gaps near 0;
               replay_lag_seconds in seconds.
      Watch    peer 0 with state=REMOTE_CATCHUP (catching up: commits do not
               wait for it meanwhile); replay_lag_seconds in minutes;
               commit_wait_ms_count rising fast (the standby slows the
               primary); heartbeats_missed rising.
      Act      connected 0 (the primary runs with no standby); log_gap_bytes
               growing; replay_lag_seconds growing without end.

    Requires: Windows PowerShell 5.1 or PowerShell 7, IBM Data Server Driver for ODBC and
      CLI (db2cli.exe), and a user with the role packs/db2/README.md grants
    Exit code: 0 on success, database up or down; 1 if the database refuses
      the login or the query, or db2cli is missing
#>

$ErrorActionPreference = 'Stop'
$me = 'hadr'

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>..., which
# the footer turns into a metric line: the same query as Linux's and macOS's.
$sql = @'
SELECT 'm|role|1|role=' || LCASE(VALUE) FROM SYSIBMADM.DBCFG WHERE NAME = 'hadr_db_role';
SELECT 'm|standbys|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|connected|' || CASE WHEN HADR_CONNECT_STATUS = 'CONNECTED' THEN '1' ELSE '0' END || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) || '|status=' || HADR_CONNECT_STATUS FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|peer|' || CASE WHEN HADR_STATE = 'PEER' THEN '1' ELSE '0' END || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) || '|state=' || HADR_STATE || '|syncmode=' || HADR_SYNCMODE FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|log_gap_bytes|' || VARCHAR(HADR_LOG_GAP) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|replay_gap_bytes|' || VARCHAR(STANDBY_RECV_REPLAY_GAP) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE STANDBY_RECV_REPLAY_GAP IS NOT NULL;
SELECT 'm|log_lag_seconds|' || VARCHAR(CASE WHEN STANDBY_LOG_POS >= PRIMARY_LOG_POS THEN 0 ELSE (DAYS(PRIMARY_LOG_TIME) - DAYS(STANDBY_LOG_TIME)) * 86400 + MIDNIGHT_SECONDS(PRIMARY_LOG_TIME) - MIDNIGHT_SECONDS(STANDBY_LOG_TIME) END) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE PRIMARY_LOG_TIME IS NOT NULL AND STANDBY_LOG_TIME IS NOT NULL;
SELECT 'm|replay_lag_seconds|' || VARCHAR(CASE WHEN STANDBY_REPLAY_LOG_POS >= PRIMARY_LOG_POS THEN 0 ELSE (DAYS(PRIMARY_LOG_TIME) - DAYS(STANDBY_REPLAY_LOG_TIME)) * 86400 + MIDNIGHT_SECONDS(PRIMARY_LOG_TIME) - MIDNIGHT_SECONDS(STANDBY_REPLAY_LOG_TIME) END) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE PRIMARY_LOG_TIME IS NOT NULL AND STANDBY_REPLAY_LOG_TIME IS NOT NULL;
SELECT 'm|heartbeats_missed|' || VARCHAR(HEARTBEAT_MISSED) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
SELECT 'm|spool_used_pct|' || VARCHAR(DECIMAL(STANDBY_SPOOL_PERCENT, 12, 2)) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2)) WHERE STANDBY_SPOOL_PERCENT IS NOT NULL AND STANDBY_SPOOL_PERCENT >= 0;
SELECT 'm|commit_wait_ms_count|' || VARCHAR(LOG_HADR_WAIT_TIME) || '|standby=' || COALESCE(STANDBY_MEMBER_HOST, VARCHAR(STANDBY_ID)) FROM TABLE(MON_GET_HADR(-2));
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
# A standby takes no connection (SQL1776N): a reading, not a failure.
if ($out -match 'SQL1776N') { Write-Output 'metric role 1 role=standby'; exit 0 }
if ($out -match 'SQL30081N|SQL1336N') { Write-Output 'metric up 0 reason=unreachable'; exit 0 }
[Console]::Error.WriteLine("${me}: the query failed: $why")
exit 1
