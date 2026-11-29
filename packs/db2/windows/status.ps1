#Requires -Version 5.1

<#
.SYNOPSIS
    status.ps1 - IBM Db2: whether the database answers, what it is, how it was started, its connections, locks and who waits on whom, its transactions, and what it has done since it started, on Windows
.NOTES
    Copyright (c) Bankole Ogundero and the Vigil contributors
    SPDX-License-Identifier: Apache-2.0

    Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
    implied. Run it at your own risk: review it first, and test it before you
    rely on it. In no event shall the authors or copyright holders be liable
    for any claim, damages or other liability arising from its use. See the
    LICENSE file for the full terms.
.DESCRIPTION
    Connects to DB2_DATABASE on DB2_HOST:DB2_PORT with db2cli (IBM's Data
    Server Driver for ODBC and CLI, which IBM publishes free) as DB2_USER, a
    user with the role packs/db2/README.md grants (EXECUTE on the monitoring
    functions it reads, nothing more), and reads: the database, its instance
    and version; how long since the instance started; whether the database
    is active, and whether someone activated it (a database nobody activated
    starts with its first connection and stops with its last: a monitor that
    connects every minute starts and stops it every minute); the connections
    and those working now; the applications waiting for a lock, for how
    long, and the heads; the locks held and the lock list in use; the
    transactions open and the oldest; and, since the database started, lock
    waits, lock timeouts, deadlocks, lock escalations, commits, rollbacks,
    sorts and those that overflowed, and the package cache's and each buffer
    pool's hit rate.

    The password is DB2_PASSWORD, from the job's secret line. It goes into a
    db2cli.ini of the job's own (DB2CLIINIPATH), readable by this account
    only and gone when the job ends: on no command line. How it is sent is
    the server's to say (its AUTHENTICATION): SERVER_ENCRYPT encrypts it, and
    DB2_SSL_CERT (the server's CA certificate) encrypts the whole
    connection; DB2_AUTHENTICATION sets the client's to match, if need be.
    db2cli is DB2_CLIDRIVER's (the driver's folder), else IBM_DB_HOME's, else
    the one on the PATH.

    Metrics:
      up                          1 when the database answers; 0, with reason=
                                  unreachable, when it does not
      info                        1, tagged database=<its name>, instance=<its
                                  instance> and version=<DB2 v12.1.6.0, as _>
      uptime_seconds              since the instance started
      active                      1 when the database is active, else 0;
                                  tagged status=<ACTIVE, QUIESCE_PEND,
                                  QUIESCED, ROLLFWD>
      activated                   1 when someone activated the database
                                  (ACTIVATE DATABASE), else 0: it starts with
                                  its first connection, and stops with its
                                  last; tagged activation=<explicit, none>
      connections                 the connections now
      executing                   of those, working now (this job among them)
      lock_waiting                applications waiting for a lock
      longest_lock_wait_seconds   the longest of those waits
      blockers                    applications holding a lock others wait
                                  for, themselves waiting for none (the heads)
      locks_held                  the locks held now
      lock_list_used_pct          of the lock list (locklist), in use; not
                                  read when locklist is AUTOMATIC
      transactions                transactions open now, but this job's
      oldest_transaction_seconds  the oldest of them
      lock_waits_count            since the database started (a running total)
      lock_timeouts_count         the same
      deadlocks_count             the same
      lock_escalations_count      the same: row locks turned into a table's
      commits_count               the same
      rollbacks_count             the same
      sorts_count                 the same
      sort_overflows_count        the same: sorts that ran out of memory
      package_cache_hit_pct       of the package cache's lookups, those found
      bufferpool_hit_pct          of each buffer pool's reads (data and
                                  index), those found in memory; tagged
                                  bufferpool=<its name>

    Example output:
      metric up 1
      metric info 1 database=SALES instance=db2inst1 version=DB2_v12.1.6.0
      metric uptime_seconds 1209600
      metric active 1 status=ACTIVE
      metric activated 1 activation=explicit
      metric connections 212
      metric executing 9
      metric lock_waiting 3
      metric longest_lock_wait_seconds 95
      metric blockers 1
      metric locks_held 4120
      metric lock_list_used_pct 12.40
      metric transactions 31
      metric oldest_transaction_seconds 1840
      metric lock_waits_count 40211
      metric lock_timeouts_count 12
      metric deadlocks_count 3
      metric lock_escalations_count 0
      metric commits_count 91230045
      metric rollbacks_count 2211
      metric sorts_count 880120
      metric sort_overflows_count 1203
      metric package_cache_hit_pct 99.10
      metric bufferpool_hit_pct 98.70 bufferpool=IBMDEFAULTBP

    Reading the results (starting points: tune them to your database):
      Healthy  up 1; active 1; activated 1; lock_waiting 0 or brief;
               oldest_transaction_seconds in minutes; bufferpool_hit_pct above
               95; package_cache_hit_pct above 95; deadlocks_count and
               lock_escalations_count steady.
      Watch    activated 0 (each first connection starts the database, each
               last stops it); longest_lock_wait_seconds above 60;
               oldest_transaction_seconds above 600 (the log cannot be
               reused past it); lock_list_used_pct above 60 (escalations
               come next); deadlocks_count, lock_timeouts_count,
               lock_escalations_count or sort_overflows_count rising;
               bufferpool_hit_pct below 90; uptime_seconds back near 0: the
               instance started again.
      Act      up 0; active 0; longest_lock_wait_seconds above 300;
               oldest_transaction_seconds above 3600 while the log fills
               (db2.storage.log_used_pct).

    Requires: Windows PowerShell 5.1 or PowerShell 7, IBM Data Server Driver for ODBC and
      CLI (db2cli.exe), and a user with the role packs/db2/README.md grants
    Exit code: 0 on success, database up or down; 1 if the database refuses
      the login or the query, or db2cli is missing
#>

$ErrorActionPreference = 'Stop'
$me = 'status'

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>..., which
# the footer turns into a metric line: the same query as Linux's and macOS's.
$sql = @'
SELECT 'm|up|1' FROM SYSIBM.SYSDUMMY1;
SELECT 'm|info|1|database=' || CURRENT SERVER || '|instance=' || INST_NAME || '|version=' || SERVICE_LEVEL FROM SYSIBMADM.ENV_INST_INFO;
SELECT 'm|uptime_seconds|' || VARCHAR((DAYS(CURRENT TIMESTAMP) - DAYS(DB2START_TIME)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(DB2START_TIME)) FROM TABLE(MON_GET_INSTANCE(-2));
SELECT 'm|active|' || CASE WHEN DB_STATUS = 'ACTIVE' THEN '1' ELSE '0' END || '|status=' || DB_STATUS FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|activated|' || CASE WHEN DB_ACTIVATION_STATE = 'EXPLICIT' THEN '1' ELSE '0' END || '|activation=' || LCASE(DB_ACTIVATION_STATE) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|connections|' || VARCHAR(APPLS_CUR_CONS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|executing|' || VARCHAR(APPLS_IN_DB2) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|lock_waiting|' || VARCHAR(COUNT(DISTINCT REQ_APPLICATION_HANDLE)) FROM TABLE(MON_GET_APPL_LOCKWAIT(NULL, -2));
SELECT 'm|longest_lock_wait_seconds|' || VARCHAR(COALESCE(MAX((DAYS(CURRENT TIMESTAMP) - DAYS(LOCK_WAIT_START_TIME)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(LOCK_WAIT_START_TIME)), 0)) FROM TABLE(MON_GET_APPL_LOCKWAIT(NULL, -2));
SELECT 'm|blockers|' || VARCHAR(COUNT(DISTINCT W.HLD_APPLICATION_HANDLE)) FROM TABLE(MON_GET_APPL_LOCKWAIT(NULL, -2)) W WHERE W.HLD_APPLICATION_HANDLE NOT IN (SELECT X.REQ_APPLICATION_HANDLE FROM TABLE(MON_GET_APPL_LOCKWAIT(NULL, -2)) X);
SELECT 'm|locks_held|' || VARCHAR(NUM_LOCKS_HELD) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|lock_list_used_pct|' || VARCHAR(DECIMAL(100.0 * D.LOCK_LIST_IN_USE / (BIGINT(C.VALUE) * 4096), 12, 2)) FROM TABLE(MON_GET_DATABASE(-2)) D, SYSIBMADM.DBCFG C WHERE C.NAME = 'locklist' AND TRANSLATE(C.VALUE, '', '0123456789') = '' AND BIGINT(C.VALUE) > 0;
SELECT 'm|transactions|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_UNIT_OF_WORK(NULL, -2)) WHERE UOW_START_TIME IS NOT NULL AND APPLICATION_HANDLE <> MON_GET_APPLICATION_HANDLE();
SELECT 'm|oldest_transaction_seconds|' || VARCHAR(COALESCE(MAX((DAYS(CURRENT TIMESTAMP) - DAYS(UOW_START_TIME)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(UOW_START_TIME)), 0)) FROM TABLE(MON_GET_UNIT_OF_WORK(NULL, -2)) WHERE UOW_START_TIME IS NOT NULL AND APPLICATION_HANDLE <> MON_GET_APPLICATION_HANDLE();
SELECT 'm|lock_waits_count|' || VARCHAR(LOCK_WAITS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|lock_timeouts_count|' || VARCHAR(LOCK_TIMEOUTS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|deadlocks_count|' || VARCHAR(DEADLOCKS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|lock_escalations_count|' || VARCHAR(LOCK_ESCALS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|commits_count|' || VARCHAR(TOTAL_APP_COMMITS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|rollbacks_count|' || VARCHAR(TOTAL_APP_ROLLBACKS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|sorts_count|' || VARCHAR(TOTAL_SORTS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|sort_overflows_count|' || VARCHAR(SORT_OVERFLOWS) FROM TABLE(MON_GET_DATABASE(-2));
SELECT 'm|package_cache_hit_pct|' || VARCHAR(DECIMAL(100.0 - 100.0 * PKG_CACHE_INSERTS / PKG_CACHE_LOOKUPS, 12, 2)) FROM TABLE(MON_GET_DATABASE(-2)) WHERE PKG_CACHE_LOOKUPS > 0;
SELECT 'm|bufferpool_hit_pct|' || VARCHAR(DECIMAL(100.0 - 100.0 * (POOL_DATA_P_READS + POOL_INDEX_P_READS) / (POOL_DATA_L_READS + POOL_INDEX_L_READS), 12, 2)) || '|bufferpool=' || BP_NAME FROM TABLE(MON_GET_BUFFERPOOL(NULL, -2)) WHERE POOL_DATA_L_READS + POOL_INDEX_L_READS > 0;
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
