#Requires -Version 5.1

<#
.SYNOPSIS
    storage.ps1 - IBM Db2: each tablespace, normal or why not, and its space, the file systems under it, the transaction log and what holds it, and a database left pending, on Windows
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
    packs/db2/README.md grants) and reads, for each tablespace: its state
    (NORMAL, or what it is instead: BACKUP_PENDING, OFFLINE, QUIESCED ...);
    for one whose space Db2 manages (DMS, automatic storage): the share of it
    in use and what is free; for one that grows by itself (auto-resize), how
    near it is to the most it may grow to, when that is set; and the file
    system under its containers, which is what an auto-resizing tablespace
    fills in the end. Then: containers Db2 cannot reach; the transaction log
    in use against what it may use (primary and secondary logs), the
    secondary logs taken, and how long the transaction that holds the oldest
    log has been open (the log cannot be reused past it); and whether the
    database waits for a backup, a restore or a rollforward.

    DB2_DATABASE, DB2_HOST, DB2_PORT, DB2_USER and DB2_PASSWORD (from the
    job's secret line) as status.ps1 says; the password on no command line.

    Metrics:
      tablespaces               in the database
      tablespace_normal         1 when the tablespace is NORMAL, else 0;
                                tagged tablespace=<its name> and state=<its
                                state>
      tablespace_used_pct       of its usable space, in use (DMS and
                                automatic storage); tagged auto_resize=<yes,
                                no>: one that grows by itself will be near 100
                                between growths
      tablespace_free_bytes     its usable space free
      tablespace_max_used_pct   for one that grows by itself and has a most
                                (MAXSIZE): the share of that in use
      containers_inaccessible   containers Db2 cannot reach
      filesystem_used_pct       the fullest file system under a tablespace's
                                containers
      log_used_pct              of the transaction log it may use (primary and
                                secondary), in use
      log_used_bytes            in use
      log_available_bytes       still free
      secondary_logs            secondary log files taken (the primary ones
                                were not enough)
      log_holder_seconds        how long the transaction that holds the oldest
                                log has been open; tagged application=<its
                                name>
      backup_pending            1 when the database waits for a backup before
                                it can be used, else 0
      restore_pending           the same, for a restore
      rollfwd_pending           the same, for a rollforward
      up                        0, with reason=unreachable, when the database
                                does not answer (and nothing else is printed)

    Example output:
      metric tablespaces 6
      metric tablespace_normal 1 tablespace=USERSPACE1 state=NORMAL
      metric tablespace_used_pct 41.20 tablespace=USERSPACE1 auto_resize=yes
      metric tablespace_free_bytes 6291456000 tablespace=USERSPACE1
      metric tablespace_max_used_pct 22.10 tablespace=USERSPACE1
      metric containers_inaccessible 0
      metric filesystem_used_pct 63.40 tablespace=USERSPACE1
      metric log_used_pct 12.50
      metric log_used_bytes 41943040
      metric log_available_bytes 293601280
      metric secondary_logs 0
      metric log_holder_seconds 35 application=db2bp
      metric backup_pending 0
      metric restore_pending 0
      metric rollfwd_pending 0

    Reading the results (starting points: tune them to your database):
      Healthy  tablespace_normal 1; tablespace_used_pct below 80 (for one that
               does not grow by itself); filesystem_used_pct below 80;
               log_used_pct below 50; secondary_logs 0; no pending.
      Watch    tablespace_used_pct above 80 where auto_resize=no;
               tablespace_max_used_pct above 80; filesystem_used_pct above 80;
               log_used_pct above 50; secondary_logs above 0;
               log_holder_seconds in minutes.
      Act      tablespace_normal 0; containers_inaccessible above 0;
               tablespace_used_pct above 95 where auto_resize=no;
               filesystem_used_pct above 95; log_used_pct above 85 (SQL0964C,
               the log is full, comes next); any pending 1.

    Requires: Windows PowerShell 5.1 or PowerShell 7, IBM Data Server Driver for ODBC and
      CLI (db2cli.exe), and a user with the role packs/db2/README.md grants
    Exit code: 0 on success, database up or down; 1 if the database refuses
      the login or the query, or db2cli is missing
#>

$ErrorActionPreference = 'Stop'
$me = 'storage'

# The query. Each reading is a row m|<metric>|<value>|<tag>=<value>..., which
# the footer turns into a metric line: the same query as Linux's and macOS's.
$sql = @'
SELECT 'm|tablespaces|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_TABLESPACE(NULL, -2));
SELECT 'm|tablespace_normal|' || CASE WHEN TBSP_STATE = 'NORMAL' THEN '1' ELSE '0' END || '|tablespace=' || TBSP_NAME || '|state=' || TBSP_STATE FROM TABLE(MON_GET_TABLESPACE(NULL, -2));
SELECT 'm|tablespace_used_pct|' || VARCHAR(DECIMAL(100.0 * TBSP_USED_PAGES / TBSP_USABLE_PAGES, 12, 2)) || '|tablespace=' || TBSP_NAME || '|auto_resize=' || CASE WHEN TBSP_AUTO_RESIZE_ENABLED = 1 THEN 'yes' ELSE 'no' END FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_TYPE = 'DMS' AND TBSP_USABLE_PAGES > 0;
SELECT 'm|tablespace_free_bytes|' || VARCHAR((TBSP_USABLE_PAGES - TBSP_USED_PAGES) * TBSP_PAGE_SIZE) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_TYPE = 'DMS';
SELECT 'm|tablespace_max_used_pct|' || VARCHAR(DECIMAL(100.0 * TBSP_USED_PAGES * TBSP_PAGE_SIZE / TBSP_MAX_SIZE, 12, 2)) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_TABLESPACE(NULL, -2)) WHERE TBSP_AUTO_RESIZE_ENABLED = 1 AND TBSP_MAX_SIZE > 0;
SELECT 'm|containers_inaccessible|' || VARCHAR(COUNT(*)) FROM TABLE(MON_GET_CONTAINER(NULL, -2)) WHERE ACCESSIBLE = 0;
SELECT 'm|filesystem_used_pct|' || VARCHAR(DECIMAL(MAX(100.0 * FS_USED_SIZE / FS_TOTAL_SIZE), 12, 2)) || '|tablespace=' || TBSP_NAME FROM TABLE(MON_GET_CONTAINER(NULL, -2)) WHERE FS_TOTAL_SIZE > 0 GROUP BY TBSP_NAME;
SELECT 'm|log_used_pct|' || VARCHAR(DECIMAL(100.0 * TOTAL_LOG_USED / (TOTAL_LOG_USED + TOTAL_LOG_AVAILABLE), 12, 2)) FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) WHERE TOTAL_LOG_AVAILABLE >= 0;
SELECT 'm|log_used_bytes|' || VARCHAR(TOTAL_LOG_USED) FROM TABLE(MON_GET_TRANSACTION_LOG(-2));
SELECT 'm|log_available_bytes|' || VARCHAR(TOTAL_LOG_AVAILABLE) FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) WHERE TOTAL_LOG_AVAILABLE >= 0;
SELECT 'm|secondary_logs|' || VARCHAR(SEC_LOGS_ALLOCATED) FROM TABLE(MON_GET_TRANSACTION_LOG(-2));
SELECT 'm|log_holder_seconds|' || VARCHAR((DAYS(CURRENT TIMESTAMP) - DAYS(U.UOW_START_TIME)) * 86400 + MIDNIGHT_SECONDS(CURRENT TIMESTAMP) - MIDNIGHT_SECONDS(U.UOW_START_TIME)) || '|application=' || U.APPLICATION_NAME FROM TABLE(MON_GET_TRANSACTION_LOG(-2)) L, TABLE(MON_GET_UNIT_OF_WORK(NULL, -2)) U WHERE U.APPLICATION_HANDLE = L.APPLID_HOLDING_OLDEST_XACT AND U.UOW_START_TIME IS NOT NULL;
SELECT 'm|' || NAME || '|' || CASE WHEN VALUE = 'YES' THEN '1' ELSE '0' END FROM SYSIBMADM.DBCFG WHERE NAME IN ('backup_pending', 'rollfwd_pending', 'restore_pending');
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
