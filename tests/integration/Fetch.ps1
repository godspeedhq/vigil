#Requires -Version 5.1

# Copyright (c) Bankole Ogundero and the Vigil contributors
# SPDX-License-Identifier: Apache-2.0
#
# Provided "AS IS", WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, express or
# implied. Run it at your own risk: review it first, and test it before you
# rely on it. In no event shall the authors or copyright holders be liable
# for any claim, damages or other liability arising from its use. See the
# LICENSE file for the full terms.

<#
.SYNOPSIS
    Integration test: sources and the fetcher (SPECIFICATION.md 6.8, 6.9,
    16.5) on Windows.
.DESCRIPTION
    Scripts come from a Git repository and an HTTPS file server
    (mock-files.py, plain http on this host), a local directory and, when an
    OpenSSH server is installed, an SFTP server run as this user. Each is
    fetched, verified and run from the cache; a remote configuration is
    fetched and followed; and whatever fails, the last valid configuration
    keeps running. A stored configuration that is damaged, when it is
    loaded or after, is never run from (22.4 test 41), and a link that
    loops in a local source leaves nothing behind (test 42). Every file of
    a copy counts, and what the fetcher made it can remove (backlog 84;
    tests 45, 46 and 48): a file too deep for a plain path is in the
    entry's digest, a local source that holds read-only files is fetched
    at every check, a forgotten git source's mirror goes, and a link that
    stops a copy is named however deep it is. And (backlog 85): a job's
    script too far down in the cache to be started is refused, with its
    length and the limit; what a copy that failed left in staging is not
    in the next source's entry; a forgotten source whose cache cannot be
    removed is forgotten by a later fetch; and a fetcher that throws
    still leaves fetch.next. The twin of fetch.sh.

    Needs git and Python; sshd for the sftp part.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
# Empty arguments reach native programs the same way on both editions.
$PSNativeCommandArgumentPassing = 'Legacy'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool, as these tests expect
# (22.4.8); precheck refuses it, so it is left out of precheck.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-fetch.$PID"
$shell = (Get-Process -Id $PID).Path
$script:pass = 0
$script:fail = 0
# An error the suite did not expect is a failure. It ends the statement it
# is in, the whole try below among them: the suite went on to its summary,
# which counted the checks run until then, and exited 0 (backlog 86).
trap {
    $script:fail++
    Write-Host "  FAIL  an error the suite did not expect, at line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)"
    continue
}

function Test-Equal {
    param([string]$Name, [string]$Expected, [string]$Actual)
    if ($Expected -ceq $Actual) { $script:pass++; Write-Host "  PASS  $Name" }
    else { $script:fail++; Write-Host "  FAIL  ${Name}: expected [$Expected] actual [$Actual]" }
}

function Invoke-Vigil {
    param([string[]]$Arguments)
    # precheck refuses VIGIL_TEST_SENDER_BATCH (22.4.8).
    $batch = $env:VIGIL_TEST_SENDER_BATCH
    if ($Arguments[0] -ceq 'precheck') { $env:VIGIL_TEST_SENDER_BATCH = $null }
    try { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $root @Arguments 2>&1; $code = $LASTEXITCODE }
    finally { $env:VIGIL_TEST_SENDER_BATCH = $batch }
    return @{ Code = $code; Output = @($out | ForEach-Object { "$_" }) }
}

# Waits (up to 60s) for a fetcher and a sender to finish.
function Wait-Workers {
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^vigil_(fetch|sender)\.' })) { return }
        Start-Sleep -Milliseconds 500
    }
}

# One supervisor tick, then wait for the fetcher and sender it may have
# started.
function Invoke-Tick {
    [void](Invoke-Vigil @('supervise', '--once'))
    Wait-Workers
}

# A fetch now, whatever is due, then a tick that loads what it activated.
function Invoke-Fetch {
    Remove-Item -LiteralPath (Join-Path $root 'state\fetch.next') -ErrorAction SilentlyContinue
    Invoke-Tick
    Invoke-Tick
}

# A fetch now, whatever is due, and no more: for checks that read what the
# fetcher left, or run a job (vigil run reads the activation record itself).
function Invoke-FetchOnly {
    Remove-Item -LiteralPath (Join-Path $root 'state\fetch.next') -ErrorAction SilentlyContinue
    Invoke-Tick
}

function Get-Field {
    param([string]$Path, [string]$Key)
    if (-not (Test-Path -LiteralPath $Path)) { return '' }
    foreach ($l in [System.IO.File]::ReadAllLines($Path)) { if ($l -cmatch "^$Key +=( (.*))?$") { return $Matches[2] } }
    return ''
}
# A log as it is now, or '' while it is not there or is being replaced.
function Read-Log {
    param([string]$Path)
    try { return [System.IO.File]::ReadAllText($Path) } catch { return '' }
}
function Get-JobsLog { Read-Log (Join-Path $root 'logs\supervisor\jobs.log') }
# Waits (up to 60s) for jobs.log to match; whether it does.
function Wait-JobsLog {
    param([string]$Pattern)
    for ($i = 0; $i -lt 120 -and (Get-JobsLog) -cnotmatch $Pattern; $i++) { Start-Sleep -Milliseconds 500 }
    return [string]((Get-JobsLog) -cmatch $Pattern)
}
function Get-SupervisorLog { (Get-ChildItem -LiteralPath (Join-Path $root 'logs\supervisor') -Filter '*-*.log' -ErrorAction SilentlyContinue | ForEach-Object { Read-Log $_.FullName }) -join '' }
# How many times the supervisor has said a copy is damaged.
function Get-Said { [string]([regex]::Matches((Get-SupervisorLog), 'is damaged \(its content does not match its name\)')).Count }
# How many times the fetcher has run.
function Get-Fetches {
    @(Get-ChildItem -LiteralPath (Join-Path $root 'logs\jobs\vigil_fetch') -Filter '*.log' -ErrorAction SilentlyContinue |
            ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Where-Object { $_.EndsWith(' run start') }).Count
}

# Makes a link at Path to Target, an absolute path: for a directory a
# junction, which any account may make; for a file a symbolic link, which
# needs a privilege or developer mode. False when it could not be made.
function New-TestLink {
    param([string]$Path, [string]$Target, [switch]$Directory)
    if ($Directory) { cmd /c mklink /J $Path $Target 2>&1 | Out-Null }
    else { cmd /c mklink $Path $Target 2>&1 | Out-Null }
    return $LASTEXITCODE -eq 0
}

# Stops a supervisor started here. Stop-Process can land between a launch
# record and its worker's claim: no worker ever holds that record, and Vigil
# abandons it once it is older than the 30-second grace (11.3). It is aged
# here rather than waited for, and a tick abandons it (as in Supervise.ps1).
function Stop-Supervisor {
    param($Process)
    if (-not $Process.HasExited) { Stop-Process -Id $Process.Id -Force }
    $Process.WaitForExit()
    $locks = Join-Path $root 'state\locks'
    # A worker that did start claims its record within moments.
    for ($i = 0; $i -lt 20 -and @(Get-ChildItem -LiteralPath $locks -Filter '*.launch' -File -ErrorAction SilentlyContinue).Count -gt 0; $i++) { Start-Sleep -Milliseconds 500 }
    $orphans = @(Get-ChildItem -LiteralPath $locks -Filter '*.launch' -File -ErrorAction SilentlyContinue)
    if ($orphans.Count -gt 0) {
        Write-Host "  note  the stop left an unclaimed launch: $(($orphans | ForEach-Object Name) -join ' '); aged past the grace"
        foreach ($o in $orphans) {
            [System.IO.File]::WriteAllText($o.FullName, ([System.IO.File]::ReadAllText($o.FullName) -replace '(?m)^(launch_epoch *= *)\d+', '${1}1'))
        }
        Invoke-Tick
    }
    Wait-Workers
}

function Get-Revision { Get-Field (Join-Path $root 'state\config.active') 'revision' }
function Get-FetchStatus { Get-Field (Join-Path $root 'state\jobs\vigil_fetch.state') 'status' }
function Get-FetchReason { Get-Field (Join-Path $root 'state\jobs\vigil_fetch.state') 'reason' }
function Test-InFiles {
    param([string]$Dir, [string]$Text)
    if (-not (Test-Path -LiteralPath $Dir)) { return 'no' }
    foreach ($f in Get-ChildItem -LiteralPath $Dir -Recurse -File) {
        if ([System.IO.File]::ReadAllText($f.FullName).Contains($Text)) { return 'yes' }
    }
    return 'no'
}

# Runs a job now; returns its outcome and the metric line its script wrote.
function Invoke-Run {
    param([string]$Job)
    $r = Invoke-Vigil @('run', $Job)
    $line = ($r.Output -join ' ')
    $line = $line.Substring(0, [Math]::Max(0, $line.IndexOf(' in ')))
    $metric = ''
    $logs = Join-Path $root "logs\jobs\$Job"
    if (Test-Path -LiteralPath $logs) {
        $m = @(Get-ChildItem -LiteralPath $logs -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Where-Object { $_ -match ' out metric ' })
        if ($m.Count -gt 0) { $metric = $m[-1] -replace '^.* out ', '' }
    }
    return "$line|$metric"
}

function Invoke-Git {
    param([string[]]$Arguments)
    $out = & git -c user.name=vigil -c user.email=vigil@example.com @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host "git $($Arguments -join ' '): $out" }
    return ($out | ForEach-Object { "$_" }) -join "`n"
}

# Commits everything in the work tree and publishes it to the mock.
function Publish-Work {
    param([string]$Message, [string]$Tag)
    $work = Join-Path $root 'work'
    [void](Invoke-Git @('-C', $work, 'add', '-A'))
    [void](Invoke-Git @('-C', $work, 'commit', '-q', '-m', $Message))
    if ($Tag) { [void](Invoke-Git @('-C', $work, 'tag', $Tag)) }
    Send-Work
}
function Send-Work {
    $work = Join-Path $root 'work'
    $bare = Join-Path $root 'mock\www\ops.git'
    [void](Invoke-Git @('-C', $work, 'push', '-q', '--tags', $bare, 'HEAD:main'))
    [void](Invoke-Git @("--git-dir=$bare", 'update-server-info'))
}

function Get-Sha {
    param([string]$Path)
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Write-Text {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text.Replace("`r`n", "`n"))
}

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
$python = $null
foreach ($p in @('python3', 'python', 'py')) {
    if (Get-Command $p -CommandType Application -ErrorAction SilentlyContinue) {
        & $p -c 'import http.server' 2>$null | Out-Null
        if ($LASTEXITCODE -eq 0) { $python = (Get-Command $p -CommandType Application | Select-Object -First 1).Source; break }
    }
}
if (-not $python) { Write-Host 'needs Python'; exit 1 }
if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { Write-Host 'needs git'; exit 1 }
foreach ($d in @('config', 'mock\www\files', 'work\checks', 'work\hosts', 'share')) { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
$root = (Resolve-Path -LiteralPath $root).ProviderPath
$mock = $null
$sshd = $null
$sup = $null
$run = $null

try {
    $mock = Start-Process -FilePath $python -ArgumentList @("`"$here\mock-files.py`"", "`"$root\mock`"") -PassThru -NoNewWindow -RedirectStandardError "$root\mock\stderr"
    $portFile = Join-Path $root 'mock\port'
    for ($i = 0; $i -lt 600 -and -not (Test-Path -LiteralPath $portFile); $i++) { Start-Sleep -Milliseconds 100 }
    $port = if (Test-Path -LiteralPath $portFile) { [System.IO.File]::ReadAllText($portFile).Trim() } else { '' }
    Test-Equal 'mock started' 'True' ([string][bool]$port)
    if (-not $port) { Get-Content -LiteralPath "$root\mock\stderr"; throw 'the mock did not start' }
    $url = "http://127.0.0.1:$port"
    $work = Join-Path $root 'work'

    # The repository: a tag v1, served by Git's dumb HTTP protocol.
    [void](Invoke-Git @('-C', $work, 'init', '-q'))
    [void](Invoke-Git @('-C', $work, 'symbolic-ref', 'HEAD', 'refs/heads/main'))
    [void](Invoke-Git @('-C', $work, 'config', 'core.autocrlf', 'false'))
    Write-Text "$work\checks\hello.cmd" "@echo off`necho metric hello 1`n"
    [void](Invoke-Git @('-C', $work, 'add', '-A'))
    [void](Invoke-Git @('-C', $work, 'commit', '-q', '-m', 'one'))
    [void](Invoke-Git @('-C', $work, 'tag', 'v1'))
    [void](Invoke-Git @('clone', '-q', '--bare', $work, "$root\mock\www\ops.git"))
    [void](Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'update-server-info'))

    # The file server, which wants a token, and the local directory.
    $token = "files-token-$PID"
    $env:VIGIL_IT_TOKEN = $token
    Write-Text "$root\mock\require" "/files/ X-Token: $token"
    Write-Text "$root\mock\www\files\single.cmd" "@echo off`necho metric single 2`n"
    Write-Text "$root\share\local.cmd" "@echo off`necho metric local 3`n"
    $singleSha = Get-Sha "$root\mock\www\files\single.cmd"
    $localSha = Get-Sha "$root\share\local.cmd"

    $base = "[vigil]`ninstance = fe`n`n[scheduler]`ntick = 1s`n`n[backend.file]`npath = metrics\vigil.prom`n`n"
    $localConfig = {
        param([string]$GitUrl, [string]$Ref, [string]$Every, [string]$Limit)
        if (-not $GitUrl) { $GitUrl = "$url/ops.git" }
        if (-not $Ref) { $Ref = 'v1' }
        $everyLine = if ($Every) { "check_every = $Every" } else { '' }
        $limitLine = if ($Limit) { "timeout = $Limit" } else { '' }
        return $base + @"
[source.ops]
type = git
url  = $GitUrl
ref  = $Ref
$everyLine
$limitLine

[source.files]
type         = https
url          = $url/files/
header_name  = X-Token
header_value = env:VIGIL_IT_TOKEN

[source.share]
type        = local
path        = share
check_every = 1s

[job.from_git]
source    = ops
file      = checks/hello.cmd
run_every = 3650d

[job.from_https]
source    = files
file      = single.cmd
sha256    = $singleSha
run_every = 3650d

[job.from_local]
source    = share
file      = local.cmd
sha256    = $localSha
run_every = 3650d
"@
    }
    $cfg = Join-Path $root 'config\vigil.config'
    Write-Text $cfg (& $localConfig)

    # Before any fetch: precheck passes, and nothing runs.
    Test-Equal 'precheck before the first fetch' '0' ([string](Invoke-Vigil @('precheck')).Code)
    Invoke-Tick
    Test-Equal 'waiting for the first fetch' 'True' ([string]([System.IO.File]::ReadAllText("$root\logs\supervisor\jobs.log").Contains('waiting for the first fetch')))
    Invoke-Tick
    # The fetch is detached, so a tick can finish before it takes its lock, and
    # the tick that follows can write jobs.log before the fetch activates.
    for ($i = 0; $i -lt 120 -and -not (Test-Path -LiteralPath "$root\state\config.active"); $i++) { Start-Sleep -Milliseconds 500 }
    Invoke-Tick

    # Fetched, verified and activated.
    Test-Equal 'activated' 'True' ([string](Test-Path -LiteralPath "$root\state\config.active"))
    $rev1 = Get-Revision
    Test-Equal 'revision is 12 hex digits' 'True' ([string]($rev1 -cmatch '^[0-9a-f]{12}$'))
    # 16.5's revision, rebuilt from the activation record: the configuration
    # and each script, by the digest of its content. fetch.sh checks the
    # same, so the two compute the same revision for the same content.
    $sha256 = {
        param([byte[]]$Bytes)
        $h = [System.Security.Cryptography.SHA256]::Create()
        try { -join ($h.ComputeHash($Bytes) | ForEach-Object { $_.ToString('x2') }) } finally { $h.Dispose() }
    }
    $record = [System.IO.File]::ReadAllLines("$root\state\config.active")
    $cfgSha = @($record | Where-Object { $_ -cmatch '^config +=' } | ForEach-Object { ($_ -split '=', 2)[1].Trim() })[0]
    $lines = "config $cfgSha`n"
    $digestsOk = (& $sha256 ([System.IO.File]::ReadAllBytes("$root\state\configs\$cfgSha.config"))) -ceq $cfgSha
    foreach ($l in @($record | Where-Object { $_ -cmatch '^script +=' })) {
        $f = ($l -split '=', 2)[1].Trim() -split ' ', 4
        $lines += "script $($f[0]) $($f[3]) $($f[2])`n"
        if ((& $sha256 ([System.IO.File]::ReadAllBytes((Join-Path $root "cache\$($f[0])\$($f[1])\$($f[3])")))) -cne $f[2]) { $digestsOk = $false }
    }
    Test-Equal "revision: 16.5's, rebuilt from the activation record" $rev1 ((& $sha256 ([System.Text.Encoding]::UTF8.GetBytes($lines))).Substring(0, 12))
    Test-Equal 'revision: every digest in it is its content''s' 'True' "$digestsOk"
    Test-Equal 'jobs.log shows the revision' 'True' ([string]([System.IO.File]::ReadAllText("$root\logs\supervisor\jobs.log").Contains("revision $rev1 (local)")))
    $c1 = (Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'rev-parse', 'v1')).Trim()
    Test-Equal 'git: unpacked at its commit' 'True' ([string](Test-Path -LiteralPath "$root\cache\ops\$c1\checks\hello.cmd"))
    Test-Equal 'git: run from the cache' 'from_git: succeeded|metric hello 1' (Invoke-Run 'from_git')
    Test-Equal 'https: run from the cache' 'from_https: succeeded|metric single 2' (Invoke-Run 'from_https')
    Test-Equal 'https: the header was sent' 'True' ([string]([System.IO.File]::ReadAllText("$root\mock\requests.log").Contains("`"X-Token`": `"$token`"")))
    Test-Equal 'local: run from the cache' 'from_local: succeeded|metric local 3' (Invoke-Run 'from_local')
    # A script line of the activation record with a field missing names no
    # script: the job is not run from what is left of it.
    $activeFile = Join-Path $root 'state\config.active'
    $saved = [System.IO.File]::ReadAllText($activeFile)
    [System.IO.File]::WriteAllText($activeFile, ($saved -replace '(?m)^(script *= *ops [^ ]*) [0-9a-f]{64} ', '$1 '))
    Test-Equal 'short record line: no script named' 'True' ([string](((Invoke-Vigil @('run', 'from_git')).Output -join ' ').Contains('is not fetched yet')))
    [System.IO.File]::WriteAllText($activeFile, $saved)
    Test-Equal 'precheck once fetched' '0' ([string](Invoke-Vigil @('precheck')).Code)

    # A configuration that passed is recorded, so a check finding the same file
    # again does not validate it again (backlog 71). A record made by another
    # Vigil is not trusted: the file is validated again, and recorded anew.
    $csha = Get-Field (Join-Path $root 'state\config.active') 'config'
    $rec = "$root\state\configs\$csha.checked"
    $good = '^validator = [0-9a-f]{16} from_source = 0$'
    Test-Equal 'validated: recorded' 'True' ([string]((Test-Path -LiteralPath $rec) -and ([System.IO.File]::ReadAllLines($rec)[0] -cmatch $good)))
    [System.IO.File]::WriteAllText($rec, "validator = 0000000000000000 from_source = 0`n")
    Invoke-Fetch
    $first = [System.IO.File]::ReadAllLines($rec)[0]
    Test-Equal 'validated: a record from another Vigil is not used' 'True' ([string]($first -cmatch $good -and $first -cne 'validator = 0000000000000000 from_source = 0'))
    Test-Equal 'validated: revision unchanged' $rev1 (Get-Revision)

    # A pinned script that changed in its source: the verified copy stays.
    Write-Text "$root\share\local.cmd" "@echo off`necho metric local 30`n"
    Invoke-Fetch
    Test-Equal 'pinned: revision unchanged' $rev1 (Get-Revision)
    Test-Equal 'pinned: the verified copy runs' 'from_local: succeeded|metric local 3' (Invoke-Run 'from_local')
    Test-Equal 'pinned: the change is logged' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" 'local.cmd no longer matches its sha256')
    Write-Text "$root\share\local.cmd" "@echo off`necho metric local 3`n"

    # A new tag: the new version is fetched and runs.
    Write-Text "$work\checks\hello.cmd" "@echo off`necho metric hello 2`n"
    Publish-Work 'two' 'v2'
    Write-Text $cfg (& $localConfig "$url/ops.git" 'v2')
    Invoke-Fetch
    $rev2 = Get-Revision
    Test-Equal 'new tag: new revision' 'True' ([string]($rev2 -and $rev2 -cne $rev1))
    Test-Equal 'new tag: new version runs' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')

    # A digest mismatch rejects the candidate; the last valid one keeps running.
    Write-Text $cfg ((& $localConfig "$url/ops.git" 'v2') + "`n[job.bad]`nsource    = files`nfile      = single.cmd`nsha256    = $('0' * 64)`nrun_every = 3650d`n")
    Invoke-Fetch
    Test-Equal 'mismatch: fetch failed' 'failed' (Get-FetchStatus)
    Test-Equal 'mismatch: reason' 'True' ([string]((Get-FetchReason).Contains('source.files: single.cmd does not match its sha256')))
    Test-Equal 'mismatch: revision unchanged' $rev2 (Get-Revision)
    Test-Equal 'mismatch: jobs.log says so' 'True' ([string]([System.IO.File]::ReadAllText("$root\logs\supervisor\jobs.log").Contains('last fetch failed')))
    Test-Equal 'mismatch: the active configuration runs' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')
    Invoke-Tick
    $prom = [System.IO.File]::ReadAllText("$root\metrics\vigil.prom")
    Test-Equal 'mismatch: failure counted' 'True' ([string]($prom -cmatch '(?m)^vigil_source_failures_total\{.*(reason="digest".*source="files"|source="files".*reason="digest")'))
    Test-Equal 'metrics: the active revision' 'True' ([string]($prom -cmatch "(?m)^vigil_config_info\{.*revision=`"$rev2`""))
    Test-Equal 'metrics: activations counted' 'True' ([string]($prom -cmatch '(?m)^vigil_config_activated_total\{'))
    Test-Equal 'metrics: check age of each source' 'True' ([string]($prom -cmatch '(?m)^vigil_source_check_age\{.*source="ops"'))

    # An unreachable source: nothing changes.
    Write-Text $cfg (& $localConfig 'http://127.0.0.1:1/ops.git' 'v2')
    Invoke-Fetch
    Test-Equal 'unreachable: fetch failed' 'failed' (Get-FetchStatus)
    Test-Equal 'unreachable: revision unchanged' $rev2 (Get-Revision)
    Test-Equal 'unreachable: still runs' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')
    Invoke-Tick
    $prom = [System.IO.File]::ReadAllText("$root\metrics\vigil.prom")
    Test-Equal 'unreachable: counted as unreachable' 'True' ([string]($prom -cmatch '(?m)^vigil_source_failures_total\{.*(reason="unreachable".*source="ops"|source="ops".*reason="unreachable")'))

    # A symbolic link out of the repository is refused.
    $blobFile = Join-Path $root 'link-target'
    Write-Text $blobFile '../../outside'
    $blob = (Invoke-Git @('-C', $work, 'hash-object', '-w', $blobFile)).Trim()
    [void](Invoke-Git @('-C', $work, 'update-index', '--add', '--cacheinfo', "120000,$blob,checks/escape"))
    [void](Invoke-Git @('-C', $work, 'commit', '-q', '-m', 'three'))
    [void](Invoke-Git @('-C', $work, 'tag', 'v3'))
    Send-Work
    Write-Text $cfg (& $localConfig "$url/ops.git" 'v3')
    Invoke-Fetch
    Test-Equal 'symlink: refused' 'True' ([string]((Get-FetchReason).Contains('symbolic link pointing outside')))
    Test-Equal 'symlink: revision unchanged' $rev2 (Get-Revision)
    [void](Invoke-Git @('-C', $work, 'rm', '-q', '--cached', 'checks/escape'))
    [void](Invoke-Git @('-C', $work, 'commit', '-q', '-m', 'unlink'))
    Write-Text $cfg (& $localConfig "$url/ops.git" 'v2')
    Invoke-Fetch
    Test-Equal 'back to v2' $rev2 (Get-Revision)

    # Unpacking is bounded by the source's timeout too (16.5): a git whose
    # archive never ends is stopped, and the last valid configuration stays.
    # The stand-in git is first on the PATH, and the fetcher, started by the
    # supervisor, inherits it. It is a program, built here with the .NET
    # Framework's compiler: a batch file cannot be one, as cmd drops the ^ of
    # ^{commit} before the file sees its arguments. It hands its command
    # line on to git untouched.
    Write-Text "$work\checks\slow.txt" "slow`n"
    Publish-Work 'slow' 'vslow'
    $realGit = (Get-Command git -CommandType Application | Select-Object -First 1).Source
    [void](New-Item -ItemType Directory -Force -Path "$root\fakebin")
    Write-Text "$root\fakebin\git.cs" @"
using System;
using System.Diagnostics;
using System.Threading;
static class Git {
    static int Main(string[] args) {
        foreach (string a in args) { if (a == "archive") { Thread.Sleep(30000); return 1; } }
        string line = Environment.CommandLine;
        int i = line.StartsWith("\"") ? line.IndexOf('"', 1) + 1 : line.IndexOf(' ');
        if (i <= 0) { i = line.Length; }
        ProcessStartInfo psi = new ProcessStartInfo(@"$realGit", line.Substring(i).TrimStart());
        psi.UseShellExecute = false;
        Process p = Process.Start(psi);
        p.WaitForExit();
        return p.ExitCode;
    }
}
"@
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    if (-not (Test-Path -LiteralPath $csc)) { $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework\v4.0.30319\csc.exe' }
    $out = & $csc -nologo "-out:$root\fakebin\git.exe" "$root\fakebin\git.cs" 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Host "the stand-in git was not built: $($out -join "`n")" }
    Write-Text $cfg (& $localConfig "$url/ops.git" 'vslow' '' '3s')
    $savedPath = $env:PATH
    $env:PATH = "$root\fakebin;$savedPath"
    try { Invoke-Fetch } finally { $env:PATH = $savedPath }
    Test-Equal 'slow archive: fetch failed' 'failed' (Get-FetchStatus)
    Test-Equal 'slow archive: timed out' 'True' ([string]((Get-FetchReason).Contains('timed out after 3s')))
    Test-Equal 'slow archive: revision unchanged' $rev2 (Get-Revision)
    Write-Text $cfg (& $localConfig "$url/ops.git" 'v2')
    Invoke-Fetch
    Test-Equal 'back to v2 after the slow archive' $rev2 (Get-Revision)

    # The cache deleted: FILE MISSING until it is fetched again.
    Remove-Item -Recurse -Force -LiteralPath "$root\cache"
    Invoke-Tick
    Test-Equal 'cache deleted: FILE MISSING' 'True' ([string]([System.IO.File]::ReadAllText("$root\logs\supervisor\jobs.log").Contains('FILE MISSING')))
    Invoke-Fetch
    Test-Equal 'cache deleted: fetched again' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')

    # A script may be any size, as a local one may.
    [System.IO.File]::WriteAllText("$root\share\big.cmd", "@echo off`r`necho metric big 6`r`nexit /b 0`r`nrem " + (New-Object string 'x', 17000000) + "`r`n")
    Write-Text $cfg ((& $localConfig "$url/ops.git" 'v2') + "`n[job.big]`nsource    = share`nfile      = big.cmd`nrun_every = 3650d`n")
    Invoke-Fetch
    Test-Equal 'large script: fetched' 'succeeded' (Get-FetchStatus)
    Test-Equal 'large script: runs' 'big: succeeded|metric big 6' (Invoke-Run 'big')
    Remove-Item -LiteralPath "$root\share\big.cmd"

    # A commit in ref, full or abbreviated: that commit, and not a branch.
    Write-Text $cfg (& $localConfig "$url/ops.git" $c1)
    Invoke-Fetch
    Test-Equal 'commit: fetched' 'succeeded' (Get-FetchStatus)
    Test-Equal 'commit: its version runs' 'from_git: succeeded|metric hello 1' (Invoke-Run 'from_git')
    Write-Text $cfg (& $localConfig "$url/ops.git" $c1.Substring(0, 12))
    Invoke-Fetch
    Test-Equal 'abbreviated commit: its version runs' 'from_git: succeeded|metric hello 1' (Invoke-Run 'from_git')
    Test-Equal 'commit: never reported unpinned' 'no' (Test-InFiles "$root\logs\jobs\vigil_fetch" "is a branch: its scripts follow it")

    # A tag moved to another commit: the commit it named stays, and it is said.
    # Checked every second, so the fetch below looks at the source again.
    Write-Text $cfg (& $localConfig "$url/ops.git" 'v2' '1s')
    Invoke-Fetch
    Test-Equal 'tag: v2 again' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')
    $revv2 = Get-Revision
    Write-Text "$work\checks\hello.cmd" "@echo off`necho metric hello 7`n"
    [void](Invoke-Git @('-C', $work, 'add', '-A'))
    [void](Invoke-Git @('-C', $work, 'commit', '-q', '-m', 'seven'))
    [void](Invoke-Git @('-C', $work, 'tag', '-f', 'v2'))
    [void](Invoke-Git @('-C', $work, 'push', '-q', '-f', '--tags', "$root\mock\www\ops.git", 'HEAD:main'))
    [void](Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'update-server-info'))
    $moved = (Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'rev-parse', 'v2')).Trim()
    Start-Sleep -Seconds 1
    Invoke-Fetch
    Test-Equal 'moved tag: revision unchanged' $revv2 (Get-Revision)
    Test-Equal 'moved tag: the commit it named runs' 'from_git: succeeded|metric hello 2' (Invoke-Run 'from_git')
    Test-Equal 'moved tag: said so' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" "to $moved; still using")
    Write-Text $cfg (& $localConfig "$url/ops.git" $moved)
    Invoke-Fetch
    Test-Equal 'moved tag: ref set to the new commit takes it' 'from_git: succeeded|metric hello 7' (Invoke-Run 'from_git')
    # The branch below starts from hello 2 again.
    Write-Text "$work\checks\hello.cmd" "@echo off`necho metric hello 2`n"
    Publish-Work 'eight' ''

    # Remote configuration (6.8): a pointer file, following a branch.
    $h1 = $base + "[source.scripts]`ntype        = git`nurl         = $url/ops.git`nref         = main`ncheck_every = 1s`n`n" +
        "[job.remote_hello]`nsource    = scripts`nfile      = checks/hello.cmd`nrun_every = 3650d`n"
    Write-Text "$work\hosts\h1.config" $h1
    Publish-Work 'four' ''
    Write-Text $cfg "[vigil]`nconfig_source = central`nconfig_file   = hosts/h1.config`n`n[source.central]`ntype        = git`nurl         = $url/ops.git`nref         = main`ncheck_every = 1s`n"
    Invoke-Fetch
    $rev3 = Get-Revision
    Test-Equal 'remote: activated' 'source.central hosts/h1.config' (Get-Field "$root\state\config.active" 'origin')
    Test-Equal 'remote: job runs' 'remote_hello: succeeded|metric hello 2' (Invoke-Run 'remote_hello')
    Test-Equal 'remote: precheck' '0' ([string](Invoke-Vigil @('precheck')).Code)
    # The backend is in the configuration fetched, not in the pointer file.
    Test-Equal 'remote: precheck does not miss a backend the pointer file need not name' '0' ([string]@((Invoke-Vigil @('precheck')).Output | Where-Object { $_ -match 'no metrics backend' }).Count)
    Test-Equal 'remote: branch reported as unpinned' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" 'W_SCRIPT_UNPINNED')

    # A change on the branch is picked up at the next check.
    Write-Text "$work\checks\hello.cmd" "@echo off`necho metric hello 5`n"
    Publish-Work 'five' ''
    Start-Sleep -Seconds 2
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'branch: new revision' 'True' ([string]((Get-Revision) -cne $rev3))
    Test-Equal 'branch: new version runs' 'remote_hello: succeeded|metric hello 5' (Invoke-Run 'remote_hello')
    $rev4 = Get-Revision

    # A fetched configuration may not say where configuration comes from.
    Write-Text "$work\hosts\h1.config" ($h1.Replace("[vigil]`ninstance = fe`n", "[vigil]`ninstance = fe`nstate_dir = elsewhere`n"))
    Publish-Work 'six' ''
    Invoke-Fetch
    Test-Equal 'not from source: rejected' 'failed' (Get-FetchStatus)
    Test-Equal 'not from source: reported' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" 'E_NOT_FROM_SOURCE')
    Test-Equal 'not from source: revision unchanged' $rev4 (Get-Revision)
    # A refused configuration and an unreachable source differ in the
    # metric's reason (14.5), not only in the log.
    Invoke-Tick
    $prom = [System.IO.File]::ReadAllText("$root\metrics\vigil.prom")
    Test-Equal 'not from source: counted as invalid, not unreachable' 'True' ([string]($prom -cmatch '(?m)^vigil_source_failures_total\{.*(reason="invalid".*source="central"|source="central".*reason="invalid")'))
    Test-Equal 'not from source: no unreachable count for it' 'False' ([string]($prom -cmatch '(?m)^vigil_source_failures_total\{.*(reason="unreachable".*source="central"|source="central".*reason="unreachable")'))

    # sftp: an OpenSSH server run as this user, its host key known only
    # through VIGIL_TEST_SSH_CONFIG.
    $sshdExe = @("$env:SystemRoot\System32\OpenSSH\sshd.exe", "$env:ProgramFiles\OpenSSH\sshd.exe") | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    $keygen = @(Get-Command ssh-keygen -CommandType Application -ErrorAction SilentlyContinue)[0]
    if (-not $sshdExe -or -not $keygen -or -not (Get-Command sftp -CommandType Application -ErrorAction SilentlyContinue)) {
        # CI installs sshd: there, a skip would hide that sftp went untested.
        if ($env:VIGIL_IT_REQUIRE_SFTP) { Test-Equal 'sftp: sshd, sftp and ssh-keygen are here (VIGIL_IT_REQUIRE_SFTP)' 'True' 'False' }
        else { Write-Host '  SKIP  sftp: no sshd here' }
    }
    else {
        $s = Join-Path $root 'ssh'
        [void](New-Item -ItemType Directory -Force -Path $s, "$root\sftp")
        & $keygen.Source -q -t ed25519 -N '""' -f "$s\host" | Out-Null
        & $keygen.Source -q -t ed25519 -N '""' -f "$s\user" | Out-Null
        Copy-Item "$s\user.pub" "$s\authorized_keys"
        $sport = 20000 + $PID % 20000
        $fwd = $s.Replace('\', '/')
        Write-Text "$s\sshd_config" "Port $sport`nListenAddress 127.0.0.1`nHostKey $fwd/host`nAuthorizedKeysFile $fwd/authorized_keys`nPasswordAuthentication no`nStrictModes no`nPidFile $fwd/sshd.pid`nSubsystem sftp $((Split-Path -Parent $sshdExe).Replace('\', '/'))/sftp-server.exe`n"
        $sshd = Start-Process -FilePath $sshdExe -ArgumentList @('-D', '-e', '-f', "`"$s\sshd_config`"") -PassThru -NoNewWindow -RedirectStandardError "$s\sshd.log"
        $hostKey = ([System.IO.File]::ReadAllText("$s\host.pub").Split(' ')[0..1]) -join ' '
        Write-Text "$s\known_hosts" "[127.0.0.1]:$sport $hostKey`n"
        Write-Text "$s\config" "Host 127.0.0.1`n    IdentityFile $fwd/user`n    UserKnownHostsFile $fwd/known_hosts`n    IdentitiesOnly yes`n"
        $env:VIGIL_TEST_SSH_CONFIG = "$s\config"
        Write-Text "$root\sftp\remote.cmd" "@echo off`necho metric sftp 4`n"
        $sftpSha = Get-Sha "$root\sftp\remote.cmd"
        Start-Sleep -Seconds 1
        Write-Text $cfg ($base + "[source.box]`ntype = sftp`nhost = 127.0.0.1`nport = $sport`nuser = $env:USERNAME`npath = /$($root.Replace('\', '/'))/sftp`n`n" +
            "[job.from_sftp]`nsource    = box`nfile      = remote.cmd`nsha256    = $sftpSha`nrun_every = 3650d`n")
        Invoke-Fetch
        Test-Equal 'sftp: activated' 'succeeded' (Get-FetchStatus)
        Test-Equal 'sftp: run from the cache' 'from_sftp: succeeded|metric sftp 4' (Invoke-Run 'from_sftp')
        # An unknown host key is never trusted.
        Write-Text "$s\known_hosts" ''
        Remove-Item -Recurse -Force -LiteralPath "$root\cache\box"
        Invoke-Fetch
        Test-Equal 'sftp: unknown host key refused' 'failed' (Get-FetchStatus)
        if ($script:fail -gt 0) { Get-Content -LiteralPath "$s\sshd.log" -ErrorAction SilentlyContinue }
        Remove-Item Env:\VIGIL_TEST_SSH_CONFIG
    }

    # A stored configuration is checked against its name (16.5). The copy the
    # activation record names is emptied, as a power cut can leave a file
    # just written (24): it is not taken for the configuration, and a fetch
    # is made at once, whatever its sources' next check, which writes it
    # again.
    [void](New-Item -ItemType Directory -Force -Path "$root\lib")
    Write-Text "$root\lib\kept.cmd" "@echo off`necho metric kept 8`n"
    $keptConfig = $base + "[source.lib]`ntype = local`npath = lib`n`n[job.kept]`nsource    = lib`nfile      = kept.cmd`nrun_every = 3650d`n"
    Write-Text $cfg $keptConfig
    Invoke-Fetch
    $rev5 = Get-Revision
    $csha = Get-Field $activeFile 'config'
    $stored = "$root\state\configs\$csha.config"
    $whole = [System.IO.File]::ReadAllBytes($stored)
    Test-Equal 'stored copy: activated, and its job runs' 'kept: succeeded|metric kept 8' (Invoke-Run 'kept')
    $n = Get-Fetches
    $was = Get-Field $activeFile 'activated_epoch'
    [System.IO.File]::WriteAllText($stored, '')
    # What jobs.log says while a stored copy is damaged, and what vigil run
    # and precheck say of it.
    $waits = '(?m)^  waiting for a fetch: the stored configuration is damaged \(its content does not match its name\)\r?$'
    $saysDamaged = "the stored configuration .*$csha\.config is damaged \(its content does not match its name\)"
    Test-Equal 'emptied copy: vigil run refuses, and says the copy is damaged' 'True' ([string](((Invoke-Vigil @('run', 'kept')).Output -join ' ') -cmatch $saysDamaged))
    $pc = Invoke-Vigil @('precheck')
    Test-Equal 'emptied copy: precheck fails, and says so too' '1 True' "$($pc.Code) $(($pc.Output -join "`n") -cmatch "FAIL  $saysDamaged")"
    Invoke-Tick
    Test-Equal 'emptied copy: not taken for the configuration, and jobs.log says why it waits' 'True' ([string]((Get-JobsLog) -cmatch $waits))
    Test-Equal 'emptied copy: the supervisor says so' '1' (Get-Said)
    Test-Equal 'emptied copy: a fetch is made at once' ([string]($n + 1)) ([string](Get-Fetches))
    Test-Equal 'emptied copy: the fetch writes it again' $csha (Get-Sha $stored)
    Test-Equal 'emptied copy: the fetcher says so' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" 'was damaged (its content did not match its name)')
    Test-Equal 'emptied copy: the activation record is written again' 'True' ([string]((Get-Field $activeFile 'activated_epoch') -cne $was))
    Test-Equal 'emptied copy: the revision is the same' $rev5 (Get-Revision)
    Test-Equal 'emptied copy: its job runs again' 'kept: succeeded|metric kept 8' (Invoke-Run 'kept')
    # Removed altogether, and the fetch that writes it again fails further on
    # (its source is gone): the copy and its record are written again all the
    # same, so the configuration the record names can be loaded.
    $was = Get-Field $activeFile 'activated_epoch'
    Remove-Item -LiteralPath $stored, "$root\state\sources\lib.state"
    Rename-Item -LiteralPath "$root\lib" -NewName 'lib.away'
    Invoke-Tick
    Test-Equal 'removed copy: the supervisor says so' 'True' ([string]((Get-SupervisorLog) -cmatch 'the stored configuration .* is missing'))
    Test-Equal 'removed copy: written again with its record, though the fetch then failed' "$csha True failed" "$(if (Test-Path -LiteralPath $stored) { Get-Sha $stored }) $((Get-Field $activeFile 'activated_epoch') -cne $was) $(Get-FetchStatus)"
    Rename-Item -LiteralPath "$root\lib.away" -NewName 'lib'

    # Cut short where its sources and jobs begin, under a supervisor that
    # keeps running, and with no fetcher to write it again (one is made to
    # look under way). It is not taken for the configuration, it is said once
    # however many ticks pass, and it is loaded at the next tick once it is
    # whole again: here put back by hand, as a copy that had only been
    # misread would be.
    Write-Text $stored ($keptConfig.Substring(0, $keptConfig.IndexOf('[source.lib]')))
    Write-Text "$root\state\locks\vigil_fetch.held.launch" "[launch]`njob           = vigil_fetch`nrun_id        = held`nlaunch_epoch  = $([DateTimeOffset]::Now.ToUnixTimeSeconds() + 3600)`n"
    Remove-Item -LiteralPath "$root\logs\supervisor\jobs.log" -ErrorAction SilentlyContinue
    $sup = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
    Test-Equal 'cut copy: a running supervisor does not take it for the configuration' 'True' (Wait-JobsLog $waits)
    Start-Sleep -Seconds 2
    # The supervisor may be reading it at this moment.
    for ($i = 0; $i -lt 20; $i++) { try { [System.IO.File]::WriteAllBytes($stored, $whole); break } catch { Start-Sleep -Milliseconds 200 } }
    Test-Equal 'cut copy: it is loaded at the next tick once it is whole again' 'True' (Wait-JobsLog '(?m)^  kept: next ')
    Remove-Item -LiteralPath "$root\state\locks\vigil_fetch.held.launch" -ErrorAction SilentlyContinue
    Stop-Supervisor $sup
    $sup = $null
    Test-Equal 'cut copy: said once, however many ticks it waited' '2' (Get-Said)

    # A stored configuration damaged after the supervisor has loaded it
    # (16.5, backlog 83). The supervisor has the configuration in memory, and
    # every worker reads the copy its launch record names: so a worker
    # checks the copy against its name before it uses it, and the supervisor
    # looks at it again at every tick. Here the copy loses the lines that
    # give two jobs their argument, and is a valid configuration all the
    # same.
    $toldArgs = "$root\told.args"
    Write-Text $toldArgs ''
    Write-Text "$root\lib\told.cmd" "@echo off`necho ran with [%~1]>>`"$toldArgs`"`necho metric told 1`n"
    $toldConfig = $keptConfig + "`n[job.told]`nsource    = lib`nfile      = told.cmd`narg       = whole`nrun_every = 3650d`n" +
        "`n[job.often]`nsource    = lib`nfile      = told.cmd`narg       = often`nrun_every = 2s`n"
    Write-Text $cfg $toldConfig
    # The source is looked at again now, whenever it was last: its state
    # goes. (A fetch may have looked at it a moment ago, before told.cmd.)
    Remove-Item -LiteralPath "$root\state\sources\lib.state" -ErrorAction SilentlyContinue
    Invoke-Fetch
    $tsha = Get-Field $activeFile 'config'
    $tstored = "$root\state\configs\$tsha.config"
    $twhole = [System.IO.File]::ReadAllBytes($tstored)
    $tcut = (@($toldConfig.Replace("`r`n", "`n").Split("`n") | Where-Object { $_ -cnotmatch '^arg ' }) -join "`n")
    $tscript = ''
    foreach ($l in [System.IO.File]::ReadAllLines($activeFile)) { if ($l -cmatch '^script += lib (\S+) \S+ told\.cmd$') { $tscript = "$root\cache\lib\$($Matches[1])\told.cmd" } }
    # How many runs the script has made with an argument.
    $told = { param([string]$With) @([System.IO.File]::ReadAllLines($toldArgs) | Where-Object { $_.Trim() -ceq "ran with [$With]" }).Count }
    # The stored copy written whole, or without the arguments: a supervisor
    # or a worker may be reading it at this moment.
    $putStored = { param($Bytes) for ($i = 0; $i -lt 20; $i++) { try { [System.IO.File]::WriteAllBytes($tstored, $Bytes); break } catch { Start-Sleep -Milliseconds 200 } } }
    $cutBytes = [System.Text.Encoding]::UTF8.GetBytes($tcut)
    # A launch record as the supervisor writes one for a job of the active
    # configuration, and its worker, run here as the supervisor starts it.
    $trid = '20260101T000000Z-1-told'
    $toldWorker = {
        Write-Text "$root\state\locks\told.$trid.launch" "[launch]`njob           = told`nrun_id        = $trid`nlaunch_epoch  = $([DateTimeOffset]::Now.ToUnixTimeSeconds())`nconfig        = $tstored`nscript        = $tscript`n"
        return (Invoke-Vigil @('worker', 'told', '--run-id', $trid, '--state-dir', "$root\state"))
    }
    $saysDamaged = "the stored configuration .*$tsha\.config is damaged \(its content does not match its name\)"
    & $putStored $cutBytes
    $w = & $toldWorker
    Test-Equal 'damaged after load: a worker handed it does not start' '4' "$($w.Code)"
    Test-Equal 'damaged after load: the job is not run without its argument' '0' "$(& $told '')"
    Test-Equal 'damaged after load: the worker says why' 'True' ([string](($w.Output -join ' ') -cmatch $saysDamaged))
    Test-Equal 'damaged after load: its launch is left unclaimed' 'True' ([string](Test-Path -LiteralPath "$root\state\locks\told.$trid.launch"))
    & $putStored $twhole
    $w = & $toldWorker
    Test-Equal 'whole again: the same worker runs the job, with its argument' '0 1' "$($w.Code) $(& $told 'whole')"
    Remove-Item -Path "$root\state\locks\told.$trid.*" -ErrorAction SilentlyContinue

    # Under a supervisor that has loaded it, with a job due every two
    # seconds: the damage is seen at the next tick and said once, nothing is
    # started from the copy meanwhile, and a fetch made at once writes it
    # again.
    $loaded = { ([regex]::Matches((Get-SupervisorLog), 'configuration revision \S+ loaded')).Count }
    Remove-Item -LiteralPath "$root\logs\supervisor\jobs.log" -ErrorAction SilentlyContinue
    $sup = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'supervise')
    Test-Equal 'damaged after load: a supervisor has loaded the configuration' 'True' (Wait-JobsLog '(?m)^  often: next ')
    for ($i = 0; $i -lt 120 -and (& $told 'often') -lt 1; $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'damaged after load: and runs its job' 'True' ([string]((& $told 'often') -ge 1))
    $s = [int](Get-Said)
    $n = Get-Fetches
    $l = & $loaded
    & $putStored $cutBytes
    for ($i = 0; $i -lt 80 -and [int](Get-Said) -le $s; $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'damaged after load: the supervisor says so at its next tick' ([string]($s + 1)) (Get-Said)
    for ($i = 0; $i -lt 120 -and (& $loaded) -le $l; $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'damaged after load: a fetch is made at once' 'True' ([string]((Get-Fetches) -gt $n))
    Test-Equal 'damaged after load: which writes the copy again' $tsha (Get-Sha $tstored)
    Test-Equal 'damaged after load: and the supervisor loads it again' ([string]($l + 1)) ([string](& $loaded))
    $n = & $told 'often'
    # A run launched in the tick before the damage was seen has a worker
    # that would not start: its launch is abandoned after the launch grace,
    # thirty seconds, and the job runs at the slot after.
    for ($i = 0; $i -lt 180 -and (& $told 'often') -le $n; $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'damaged after load: its job runs again, with its argument' 'True' ([string]((& $told 'often') -gt $n))
    Stop-Supervisor $sup
    $sup = $null
    for ($i = 0; $i -lt 120 -and (Get-ChildItem -Path "$root\state\locks\often.*" -ErrorAction SilentlyContinue); $i++) { Start-Sleep -Milliseconds 500 }
    Test-Equal 'damaged after load: no run was made from the damaged copy' '0' "$(& $told '')"
    Test-Equal 'damaged after load: said once' ([string]($s + 1)) (Get-Said)
    Write-Text $cfg $keptConfig
    Invoke-Fetch

    # A configuration that begins with a byte order mark is kept as it is,
    # byte for byte: its name is the digest of its content.
    [System.IO.File]::WriteAllBytes($cfg, [byte[]](@(0xEF, 0xBB, 0xBF) + [System.Text.Encoding]::ASCII.GetBytes($keptConfig)))
    Invoke-FetchOnly
    $bsha = Get-Field $activeFile 'config'
    Test-Equal 'byte order mark: the stored copy is the file, byte for byte' (Get-Sha $cfg) (Get-Sha "$root\state\configs\$bsha.config")
    Test-Equal 'byte order mark: its job runs' 'kept: succeeded|metric kept 8' (Invoke-Run 'kept')
    # Vigil 1.5.10 and earlier kept such a file without its mark, under the
    # digest of the file with it. That copy is whole, and is not taken for a
    # damaged one. (bash always copied the bytes.)
    Write-Text "$root\state\configs\$bsha.config" $keptConfig
    Test-Equal 'byte order mark: a copy an earlier Vigil kept without it is not taken for damaged' 'kept: succeeded|metric kept 8' (Invoke-Run 'kept')

    # A local source is copied with what its links point to (16.5): a link
    # out of the source is a snapshot like any file, and a link moved to
    # another directory is a change like any other. On Windows a link to a
    # directory is a junction here, and a link to a file needs a privilege.
    [void](New-Item -ItemType Directory -Force -Path "$root\links\v1", "$root\links\v2", "$root\outside")
    Write-Text "$root\outside\payload.cmd" "@echo off`necho metric linked 1`n"
    Write-Text "$root\links\v1\rel.cmd" "@echo off`necho metric release 1`n"
    Write-Text "$root\links\v2\rel.cmd" "@echo off`necho metric release 2`n"
    $fileLink = New-TestLink "$root\links\check.cmd" "$root\outside\payload.cmd"
    if (-not (New-TestLink "$root\links\current" "$root\links\v1" -Directory)) { Write-Host '  SKIP  local links: no links here' }
    else {
        if (-not $fileLink) { Write-Host '  SKIP  local link, pinned link: no symbolic link to a file without the privilege to make one' }
        $linkSha = Get-Sha "$root\outside\payload.cmd"
        $linksConfig = {
            param([string]$Path)
            $t = $base + "[source.links]`ntype = local`npath = $Path`ncheck_every = 1s`n`n"
            if ($fileLink) { $t += "[job.linked]`nsource    = links`nfile      = check.cmd`nsha256    = $linkSha`nrun_every = 3650d`n`n" }
            return $t + "[job.rel]`nsource    = links`nfile      = current/rel.cmd`nrun_every = 3650d`n"
        }
        # The cache entry the record names for a file of the source.
        $linksEntry = {
            param([string]$File)
            foreach ($l in [System.IO.File]::ReadAllLines($activeFile)) { if ($l -cmatch '^script += links (\S+) \S+ (.*)$' -and $Matches[2] -ceq $File) { return $Matches[1] } }
            return ''
        }
        $isLink = { param([string]$Path) [bool]((Get-Item -LiteralPath $Path -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) }
        Write-Text $cfg (& $linksConfig 'links')
        Invoke-FetchOnly
        if ($fileLink) {
            $cached = "$root\cache\links\$(& $linksEntry 'check.cmd')\check.cmd"
            Test-Equal 'local link: what it points to is cached, not the link' 'True' ([string]((Test-Path -LiteralPath $cached -PathType Leaf) -and -not (& $isLink $cached)))
            Test-Equal 'local link: it runs from the cache' 'linked: succeeded|metric linked 1' (Invoke-Run 'linked')
        }
        Test-Equal 'local link: a file in a linked directory runs' 'rel: succeeded|metric release 1' (Invoke-Run 'rel')
        # The file the link points to changes, and the other link is moved.
        $lrev = Get-Revision
        if ($fileLink) {
            Write-Text "$root\outside\payload.cmd" "@echo off`necho metric linked 9`n"
            Test-Equal 'pinned link: the verified copy runs, before any fetch' 'linked: succeeded|metric linked 1' (Invoke-Run 'linked')
        }
        [System.IO.Directory]::Delete("$root\links\current", $false)
        [void](New-TestLink "$root\links\current" "$root\links\v2" -Directory)
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        if ($fileLink) {
            Test-Equal 'pinned link: the change is logged' 'yes' (Test-InFiles "$root\logs\jobs\vigil_fetch" 'check.cmd no longer matches its sha256')
            Test-Equal 'pinned link: the verified copy runs, after a fetch' 'linked: succeeded|metric linked 1' (Invoke-Run 'linked')
        }
        Test-Equal 'moved link: a new revision' 'True' ([string]((Get-Revision) -cne $lrev))
        Test-Equal 'moved link: what it now points to runs' 'rel: succeeded|metric release 2' (Invoke-Run 'rel')
        # A link that points nowhere: the copy fails and names the link, and
        # the last verified copy stays in use.
        $lrev = Get-Revision
        [void](New-Item -ItemType Directory -Force -Path "$root\outside\nothing")
        [void](New-TestLink "$root\links\dangling" "$root\outside\nothing" -Directory)
        [System.IO.Directory]::Delete("$root\outside\nothing", $false)
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        Test-Equal 'dangling link: the fetch fails, and names it' 'True' ([string]((Get-FetchStatus) -ceq 'failed' -and (Get-FetchReason) -cmatch 'source\.links: cannot copy .*links\\dangling'))
        Test-Equal 'dangling link: revision unchanged' $lrev (Get-Revision)
        [System.IO.Directory]::Delete("$root\links\dangling", $false)
        # The same link three directories down. robocopy's line ends with
        # the path it stopped at, after the date, the error's number and
        # what it was doing, and the reason keeps 200 characters of that
        # line: its start and its end. Its start alone named a link only
        # when the path before it left room (backlog 84).
        $below = (('p' * 45) + '\') * 3
        [void](New-Item -ItemType Directory -Force -Path "$root\links\$below", "$root\outside\nothing")
        [void](New-TestLink "$root\links\${below}dangling" "$root\outside\nothing" -Directory)
        [System.IO.Directory]::Delete("$root\outside\nothing", $false)
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        Test-Equal 'dangling link, deep in the source: the fetch fails, and names it all the same' 'True' ([string]((Get-FetchStatus) -ceq 'failed' -and (Get-FetchReason) -cmatch 'source\.links: cannot copy .*p\\dangling'))
        Test-Equal 'dangling link, deep in the source: the reason keeps the error''s number too' 'True' ([string]((Get-FetchReason) -cmatch 'source\.links: cannot copy .*\\links: .*\(0x[0-9A-Fa-f]{8}\)'))
        [System.IO.Directory]::Delete("$root\links\${below}dangling", $false)
        # A link that leads back into its own tree (v1\up is the source
        # itself, as ln -s .. makes it in fetch.sh). robocopy follows it
        # until Windows refuses to resolve the path, 64 directories down:
        # the copy fails, and the last verified copy stays in use. What was
        # copied by then is deeper than the 260 characters Windows
        # PowerShell takes in a path, and is removed all the same: left in
        # cache\staging, it stopped every later fetch, the loop long gone
        # (backlog 83). It is looked for by a \\?\ path, which both
        # editions take whatever its length.
        [void](New-TestLink "$root\links\v1\up" "$root\links" -Directory)
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        Test-Equal 'link loop: the fetch fails, in the copy' 'True' ([string]((Get-FetchStatus) -ceq 'failed' -and (Get-FetchReason) -cmatch 'source\.links: cannot copy .*\\links: '))
        Test-Equal 'link loop: revision unchanged' $lrev (Get-Revision)
        Test-Equal 'link loop: the last verified copy still runs' 'rel: succeeded|metric release 2' (Invoke-Run 'rel')
        Test-Equal 'link loop: what was copied of it is not left in the cache' 'False' ([string][System.IO.Directory]::Exists("\\?\$root\cache\staging"))
        [System.IO.Directory]::Delete("$root\links\v1\up", $false)
        # A loop three directories down is named too: the path robocopy
        # stopped at ends with the link, come round again and again.
        [void](New-Item -ItemType Directory -Force -Path "$root\links\${below}v9")
        [void](New-TestLink "$root\links\${below}v9\up" "$root\links\$($below.TrimEnd('\'))" -Directory)
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        Test-Equal 'link loop, deep in the source: the fetch fails, and names the link' 'True' ([string]((Get-FetchStatus) -ceq 'failed' -and (Get-FetchReason) -cmatch 'source\.links: cannot copy .*\\v9\\up'))
        Test-Equal 'link loop, deep in the source: what was copied of it is not left in the cache' 'False' ([string][System.IO.Directory]::Exists("\\?\$root\cache\staging"))
        [System.IO.Directory]::Delete("$root\links\${below}v9\up", $false)
        Remove-Item -Recurse -Force -LiteralPath "$root\links\$('p' * 45)"
        # The loop gone, the next fetch is like any other.
        Write-Text "$root\links\v2\rel.cmd" "@echo off`necho metric release 3`n"
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
        Test-Equal 'link loop: once it is gone, the next fetch succeeds' 'succeeded' (Get-FetchStatus)
        Test-Equal 'link loop: and what changed meanwhile runs' 'rel: succeeded|metric release 3' (Invoke-Run 'rel')
        # A source that is itself a link to a directory is copied the same way.
        Write-Text "$root\links\more.txt" "more`n"
        [void](New-TestLink "$root\linked-source" "$root\links" -Directory)
        Write-Text $cfg (& $linksConfig 'linked-source')
        Invoke-FetchOnly
        $cached = "$root\cache\links\$(& $linksEntry 'current/rel.cmd')"
        Test-Equal 'linked source: cached as a directory, not a link' 'True' ([string]((Test-Path -LiteralPath "$cached\more.txt" -PathType Leaf) -and -not (& $isLink $cached)))
        # The links go before the root is removed: Windows PowerShell follows
        # one when it removes a tree.
        foreach ($l in @("$root\linked-source", "$root\links\current")) { try { [System.IO.Directory]::Delete($l, $false) } catch { } }
    }

    # A file too deep for a plain path, in a local source (backlog 84). The
    # entry is named by the digest of every file in the copy, so a change to
    # any one of them is a new entry. Windows PowerShell lists a tree by a
    # plain path without the files of a directory past 260 characters, and
    # says nothing: robocopy had copied them, nothing covered them, and a
    # change to one alone was not noticed. A file whose own name takes it
    # past 260 characters it lists and cannot open: every fetch failed. So
    # the copy is listed and read by its \\?\ path, which both editions take
    # whatever its length. The entry's name is rebuilt here from the source,
    # as fetch.sh makes it too: the SHA-256 of one line for each file,
    # "<its sha256> ./<its path>", in the order of the paths.
    $far = (('d' * 50) + '\') * 5
    [void][System.IO.Directory]::CreateDirectory("\\?\$root\deep\$far")
    Write-Text "$root\deep\near.cmd" "@echo off`necho metric near 1`n"
    Write-Text "\\?\$root\deep\${far}far.txt" "far 1`n"
    $deepDigest = {
        $top = "\\?\$root\deep"
        $names = New-Object 'System.Collections.Generic.List[string]'
        foreach ($p in [System.IO.Directory]::GetFiles($top, '*', 'AllDirectories')) { $names.Add('./' + $p.Substring($top.Length + 1).Replace('\', '/')) }
        $names.Sort([System.StringComparer]::Ordinal)
        $text = ''
        foreach ($n in $names) { $text += "$(& $sha256 ([System.IO.File]::ReadAllBytes("$top\$($n.Substring(2).Replace('/', '\'))"))) $n`n" }
        & $sha256 ([System.Text.Encoding]::UTF8.GetBytes($text))
    }
    # The cache entry the record names for the source, and a file of it.
    $deepEntry = { foreach ($l in [System.IO.File]::ReadAllLines($activeFile)) { if ($l -cmatch '^script += deep (\S+) ') { return $Matches[1] } }; return '' }
    $deepRead = { param([string]$File) try { [System.IO.File]::ReadAllText("\\?\$root\cache\deep\$(& $deepEntry)\$File").Trim() } catch { '' } }
    Write-Text $cfg ($base + "[source.deep]`ntype = local`npath = deep`ncheck_every = 1s`n`n[job.near]`nsource    = deep`nfile      = near.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $e1 = & $deepEntry
    Test-Equal 'deep file: fetched, and the script beside it runs' 'succeeded near: succeeded|metric near 1' "$(Get-FetchStatus) $(Invoke-Run 'near')"
    Test-Equal 'deep file: it is in the copy' 'far 1' (& $deepRead "${far}far.txt")
    Test-Equal 'deep file: the entry is named by every file, that one included' (& $deepDigest) $e1
    Write-Text "\\?\$root\deep\${far}far.txt" "far 2`n"
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'deep file: a change to it alone is a new entry' 'True' ([string]((& $deepEntry) -cne $e1))
    Test-Equal 'deep file: and the copy now in use holds the change' 'far 2' (& $deepRead "${far}far.txt")
    # A file whose own name takes its path past 260 characters, in a
    # directory that is not.
    $longName = ('n' * 250) + '.txt'
    Write-Text "\\?\$root\deep\$longName" "long 1`n"
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'long file name: the fetch succeeds' 'succeeded' (Get-FetchStatus)
    Test-Equal 'long file name: the entry is named by it too' (& $deepDigest) (& $deepEntry)

    # A local source holding a read-only file and a read-only directory
    # (backlog 84). robocopy copies attributes with the files, and Windows
    # deletes nothing that is read-only before the attribute is taken off.
    # The copy made at each check is removed when it is the entry the cache
    # holds already, as it is whenever the source has not changed: that
    # failed, at that check and at the start of every fetch after it. And an
    # entry nothing names any more was never removed.
    [void](New-Item -ItemType Directory -Force -Path "$root\fixed\sub")
    Write-Text "$root\fixed\fixed.cmd" "@echo off`necho metric fixed 1`n"
    Write-Text "$root\fixed\sub\data.txt" "data 1`n"
    [System.IO.File]::SetAttributes("$root\fixed\fixed.cmd", 'ReadOnly')
    [System.IO.File]::SetAttributes("$root\fixed\sub", 'ReadOnly, Directory')
    $fixedEntry = { foreach ($l in [System.IO.File]::ReadAllLines($activeFile)) { if ($l -cmatch '^script += fixed (\S+) ') { return $Matches[1] } }; return '' }
    $isReadOnly = { param([string]$Path) try { [bool]([System.IO.File]::GetAttributes($Path) -band [System.IO.FileAttributes]::ReadOnly) } catch { $false } }
    Write-Text $cfg ($base + "[source.fixed]`ntype = local`npath = fixed`ncheck_every = 1s`n`n[job.fixed]`nsource    = fixed`nfile      = fixed.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $f1 = & $fixedEntry
    Test-Equal 'read-only file: fetched, and it runs' 'succeeded fixed: succeeded|metric fixed 1' "$(Get-FetchStatus) $(Invoke-Run 'fixed')"
    Test-Equal 'read-only file: its copy is read-only too, and so is the directory''s' 'True True' "$(& $isReadOnly "$root\cache\fixed\$f1\fixed.cmd") $(& $isReadOnly "$root\cache\fixed\$f1\sub")"
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'read-only file: the next check, of a source that has not changed, succeeds' 'succeeded' (Get-FetchStatus)
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'read-only file: and the one after, with nothing left in staging' 'succeeded False' "$(Get-FetchStatus) $(Test-Path -LiteralPath "$root\cache\staging")"
    # The source changes twice: its first entry is then named by neither the
    # active record nor the previous one, and goes.
    foreach ($n in 2, 3) {
        Write-Text "$root\fixed\sub\data.txt" "data $n`n"
        Start-Sleep -Seconds 1
        Invoke-FetchOnly
    }
    Test-Equal 'read-only file: an entry nothing names any more is removed' 'succeeded True False' "$(Get-FetchStatus) $((& $fixedEntry) -cne $f1) $(Test-Path -LiteralPath "$root\cache\fixed\$f1")"
    [System.IO.File]::SetAttributes("$root\fixed\fixed.cmd", 'Normal')
    [System.IO.File]::SetAttributes("$root\fixed\sub", 'Directory')

    # Forgetting a source leaves a run in progress its files (16.5): the
    # cache of a source taken out of the configuration stays while any run
    # is in progress, and goes at a later fetch.
    [void](New-Item -ItemType Directory -Force -Path "$root\slow")
    [System.IO.File]::WriteAllLines("$root\slow\slow.cmd", [string[]]@('@echo off', 'set n=0', ':w', "if exist `"$root\go`" goto g", 'set /a n+=1',
            'if %n% geq 120 exit /b 1', 'ping -n 2 127.0.0.1 >nul', 'goto w', ':g', 'type "%~dp0data.txt"'))
    Write-Text "$root\slow\data.txt" "metric beside 9`n"
    Write-Text $cfg ($keptConfig + "`n[source.slow]`ntype = local`npath = slow`n`n[job.slow]`nsource    = slow`nfile      = slow.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $slowEntry = ''
    foreach ($l in [System.IO.File]::ReadAllLines($activeFile)) { if ($l -cmatch '^script += slow (\S+) ') { $slowEntry = "$root\cache\slow\$($Matches[1])" } }
    $run = Start-Process -FilePath $shell -PassThru -WindowStyle Hidden -RedirectStandardOutput "$root\slow.out" -RedirectStandardError "$root\slow.err" -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$vigil`"", '-Root', "`"$root`"", 'run', 'slow')
    for ($i = 0; $i -lt 120 -and (Read-Log "$root\state\jobs\slow.state") -cnotmatch '(?m)^status += running\r?$'; $i++) { Start-Sleep -Milliseconds 500 }
    Write-Text $cfg $keptConfig
    Invoke-FetchOnly
    Test-Equal 'forgotten source: the configuration without it is active' '0' ([string]@([System.IO.File]::ReadAllLines($activeFile) | Where-Object { $_ -cmatch '^script += slow ' }).Count)
    Test-Equal 'forgotten source: its cache stays while a run is in progress' 'True' ([string](Test-Path -LiteralPath "$slowEntry\data.txt" -PathType Leaf))
    [System.IO.File]::WriteAllText("$root\go", '')
    if ($run.WaitForExit(180000)) { $run = $null }
    $out = (Read-Log "$root\slow.out").Trim()
    $out = $out.Substring(0, [Math]::Max(0, $out.IndexOf(' in ')))
    $beside = @(Get-ChildItem -LiteralPath "$root\logs\jobs\slow" -Filter '*.log' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Where-Object { $_ -match ' out metric ' })
    Test-Equal 'forgotten source: the run in progress keeps its files' 'slow: succeeded|metric beside 9' "$out|$(if ($beside.Count -gt 0) { $beside[-1] -replace '^.* out ', '' })"
    Invoke-FetchOnly
    Test-Equal 'forgotten source: forgotten by a later fetch, with its cache' 'False False' "$(Test-Path -LiteralPath "$root\cache\slow") $(Test-Path -LiteralPath "$root\state\sources\slow.state")"

    # Forgetting a git source removes its mirror with the rest (backlog 84).
    # git keeps what it is sent in a pack read-only, and Windows deletes a
    # read-only file only once the attribute is off: the fetch that forgot
    # the source failed, after it had activated, and cache\<source>\repo.git
    # stayed for good, the source's state being gone by then. The
    # repository is packed first, as one on a server is: over this mock's
    # plain files git otherwise fetches each object by itself, and those it
    # leaves writable.
    [void](Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'repack', '-a', '-d', '-q'))
    [void](Invoke-Git @("--git-dir=$root\mock\www\ops.git", 'update-server-info'))
    Write-Text $cfg ($keptConfig + "`n[source.gone]`ntype = git`nurl  = $url/ops.git`nref  = v1`n`n[job.gone]`nsource    = gone`nfile      = checks/hello.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $objects = @(Get-ChildItem -LiteralPath "$root\cache\gone\repo.git\objects" -Recurse -File -Force -ErrorAction SilentlyContinue)
    Test-Equal 'forgotten git source: fetched first, into a mirror' 'succeeded True' "$(Get-FetchStatus) $($objects.Count -gt 0)"
    Test-Equal 'forgotten git source: the mirror holds read-only files' 'True' ([string](@($objects | Where-Object { $_.IsReadOnly }).Count -gt 0))
    Write-Text $cfg $keptConfig
    Invoke-FetchOnly
    Test-Equal 'forgotten git source: the fetch that forgets it succeeds' 'succeeded' (Get-FetchStatus)
    Test-Equal 'forgotten git source: its mirror goes with its cache and its state' 'False False' "$(Test-Path -LiteralPath "$root\cache\gone") $(Test-Path -LiteralPath "$root\state\sources\gone.state")"

    # A job's own script too far down in the cache to be started (backlog
    # 85). Windows starts a program or a script from a path of 259
    # characters at most, whatever is long in it. A batch file past that
    # cannot be started at all, and a script only by a runner that takes
    # such a path itself, which powershell.exe does not. Windows PowerShell
    # did not find a file that far down, and the fetch said "not found" of
    # a file that was there; PowerShell 7 found it and let the fetch
    # through, and every run then failed. So the fetch refuses it, in both,
    # and its reason says the file, how long its path is in the cache, and
    # the limit. That path is <root>\cache\<source>\<the entry, 64
    # digits>\<file>, as it is written or, if that is longer, with any
    # short name in the root's own path written out (a temp folder is
    # often C:\Users\RUNNER~1\...), which is the path Windows PowerShell
    # and powershell.exe go by: $before is what of it comes before the
    # file, and $room what that leaves the file at 259.
    $before = [Math]::Max($root.Length, [System.IO.Path]::GetFullPath($root).Length) + '\cache\long\'.Length + 65
    $room = 259 - $before
    $atCmd = ('a' * ($room - 4)) + '.cmd'
    $atPs1 = ('b' * ($room - 4)) + '.ps1'
    $pastCmd = ('c' * ($room - 3)) + '.cmd'
    $deepPs1 = ((('d' * 40) + '/') * 6) + 'deep.ps1'
    [void][System.IO.Directory]::CreateDirectory("\\?\$root\long\" + ((('d' * 40) + '\') * 6))
    Write-Text "$root\long\$atCmd" "@echo off`necho metric at 1`n"
    Write-Text "$root\long\$atPs1" "Write-Output 'metric at 2'`n"
    Write-Text "\\?\$root\long\$pastCmd" "@echo off`necho metric past 3`n"
    Write-Text "\\?\$root\long\$($deepPs1.Replace('/', '\'))" "Write-Output 'metric deep 4'`n"
    $longJob = { param([string]$Id, [string]$File, [string]$Runner) "[job.$Id]`nsource    = long`nfile      = $File`n$(if ($Runner) { "runner    = $Runner`n" })run_every = 3650d`n`n" }
    $longConfig = $base + "[runner.ps]`ncommand = powershell.exe`narg     = -NoProfile`narg     = -NonInteractive`narg     = -ExecutionPolicy`narg     = Bypass`narg     = -File`n`n" +
        "[source.long]`ntype = local`npath = long`n`n" + (& $longJob 'at_cmd' $atCmd '') + (& $longJob 'at_ps' $atPs1 'ps')
    # What the fetch says of a file of the source that is too far down.
    $tooLong = { param([string]$File) "source.long: $File cannot be started from the cache: its path there is $($before + $File.Length) characters long, and on Windows a job's script is started from 259 at most" }
    Write-Text $cfg $longConfig
    Invoke-FetchOnly
    $longRev = Get-Revision
    Test-Equal 'long script: a batch file and a script with a runner, each 259 characters down in the cache, are fetched' 'succeeded' (Get-FetchStatus)
    Test-Equal 'long script: at 259 characters the batch file runs' 'at_cmd: succeeded|metric at 1' (Invoke-Run 'at_cmd')
    Test-Equal 'long script: and so does the script with a runner' 'at_ps: succeeded|metric at 2' (Invoke-Run 'at_ps')
    Write-Text $cfg ($longConfig + (& $longJob 'past_cmd' $pastCmd ''))
    Invoke-FetchOnly
    Test-Equal 'long script: at 260 the fetch fails, and says the file, its length in the cache and the limit' "failed $(& $tooLong $pastCmd)" "$(Get-FetchStatus) $(Get-FetchReason)"
    Test-Equal 'long script: the file is in the cache, so "not found" it is not' 'True' ([string][System.IO.File]::Exists("\\?\$root\cache\long\$(Get-Field "$root\state\sources\long.state" 'entry')\$pastCmd"))
    Test-Equal 'long script: revision unchanged' $longRev (Get-Revision)
    Invoke-Tick
    $prom = [System.IO.File]::ReadAllText("$root\metrics\vigil.prom")
    Test-Equal 'long script: counted as invalid, as a file that is not there is' 'True' ([string]($prom -cmatch '(?m)^vigil_source_failures_total\{.*(reason="invalid".*source="long"|source="long".*reason="invalid")'))
    Write-Text $cfg ($longConfig + (& $longJob 'deep_ps' $deepPs1 'ps'))
    Invoke-FetchOnly
    Test-Equal 'long script, six directories down, with a runner: refused the same way' "failed $(& $tooLong $deepPs1)" "$(Get-FetchStatus) $(Get-FetchReason)"
    Test-Equal 'long script: what was active stays, and runs' "$longRev at_cmd: succeeded|metric at 1" "$(Get-Revision) $(Invoke-Run 'at_cmd')"

    # What a copy that failed left in staging (backlog 85). Every copy is
    # made in cache\staging\tree, and robocopy and the unpacking of a git
    # archive both add to what is there. A copy that fails part-way leaves
    # what it had copied, and the source checked next in the same fetch got
    # an entry that held those files too: a local one under the digest of
    # both, a git one under its commit, by which it is trusted from then
    # on. So the tree is removed before every copy, as fetch.sh does. Here
    # two sources of one directory cannot be copied whole while a file of
    # it is held open, and each is followed by a source that can.
    [void](New-Item -ItemType Directory -Force -Path "$root\part", "$root\beside")
    Write-Text "$root\part\part.cmd" "@echo off`necho metric part 1`n"
    Write-Text "$root\part\left.txt" "left`n"
    Write-Text "$root\beside\beside.cmd" "@echo off`necho metric beside 1`n"
    $partJob = { param([string]$Source, [string]$File) "[job.$Source]`nsource    = $Source`nfile      = $File`nrun_every = 3650d`n`n" }
    Write-Text $cfg ($base + "[source.part1]`ntype = local`npath = part`n`n[source.after1]`ntype = local`npath = beside`n`n" +
        "[source.part2]`ntype = local`npath = part`n`n[source.after2]`ntype = git`nurl  = $url/ops.git`nref  = v1`n`n" +
        (& $partJob 'part1' 'part.cmd') + (& $partJob 'after1' 'beside.cmd') + (& $partJob 'part2' 'part.cmd') + (& $partJob 'after2' 'checks/hello.cmd'))
    # The files of the entry a source's state names, by name.
    $entryFiles = {
        param([string]$Source)
        $dir = "$root\cache\$Source\$(Get-Field "$root\state\sources\$Source.state" 'entry')"
        (@(Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object) -join ' ')
    }
    $held = [System.IO.File]::Open("$root\part\part.cmd", 'Open', 'Read', 'None')
    try { Invoke-FetchOnly } finally { $held.Dispose() }
    Test-Equal 'staging: the copy of each source with a file held open fails' 'True' ([string]((Get-FetchStatus) -ceq 'failed' -and (Get-FetchReason) -cmatch 'source\.part1: cannot copy .*; source\.part2: cannot copy '))
    Test-Equal 'staging: the local source checked after one holds its own file, and nothing the failed copy left' 'beside.cmd' (& $entryFiles 'after1')
    Test-Equal 'staging: the git source checked after the other holds its commit, and nothing the failed copy left' 'hello.cmd' (& $entryFiles 'after2')
    Invoke-FetchOnly
    Test-Equal 'staging: once the file is let go, the fetch succeeds' 'succeeded' (Get-FetchStatus)
    Test-Equal 'staging: and the entry of that commit, used again, holds the commit alone' 'hello.cmd' (& $entryFiles 'after2')
    Test-Equal 'staging: its job runs' 'after2: succeeded|metric hello 1' (Invoke-Run 'after2')

    # Forgetting a source whose cache cannot be removed (backlog 85). A file
    # of it open in another program is enough, on Windows. The source's
    # state was deleted first, and the fetch then failed in the removing:
    # nothing named the source any more, so no later fetch tried again, and
    # its cache stayed. The cache goes first now, and the state only once it
    # is gone: a cache that cannot be removed is said in the fetcher's log,
    # the fetch succeeds all the same, and the next one tries again.
    [void](New-Item -ItemType Directory -Force -Path "$root\held")
    Write-Text "$root\held\held.cmd" "@echo off`necho metric held 1`n"
    Write-Text "$root\held\other.txt" "other`n"
    Write-Text $cfg ($keptConfig + "`n[source.held]`ntype = local`npath = held`n`n[job.held]`nsource    = held`nfile      = held.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $heldFile = "$root\cache\held\$(Get-Field "$root\state\sources\held.state" 'entry')\held.cmd"
    Write-Text $cfg $keptConfig
    $held = [System.IO.File]::Open($heldFile, 'Open', 'Read', 'None')
    try { Invoke-FetchOnly } finally { $held.Dispose() }
    Test-Equal 'forgotten source, a file of its cache held open: the fetch that forgets it succeeds' 'succeeded' (Get-FetchStatus)
    Test-Equal 'forgotten source, a file of its cache held open: the cache stays whole, and so does its state' 'True True True' "$(Test-Path -LiteralPath $heldFile) $(Test-Path -LiteralPath (Join-Path (Split-Path $heldFile) 'other.txt')) $(Test-Path -LiteralPath "$root\state\sources\held.state")"
    $said = @(Get-ChildItem -LiteralPath "$root\logs\jobs\vigil_fetch" -Filter '*.log' | ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } |
            Where-Object { $_ -cmatch ' run WARN source\.held: no longer in the configuration, but its cache could not be removed \(.+\); the next fetch tries again$' })
    Test-Equal 'forgotten source, a file of its cache held open: the fetcher says so, once, with the reason' '1' "$($said.Count)"
    # The supervisor reports how long ago every source with a last
    # successful check was checked (14.5): this one is no longer checked.
    Test-Equal 'forgotten source, a file of its cache held open: its state no longer says when it was last checked' '' "$(Get-Field "$root\state\sources\held.state" 'ok_epoch')"
    # A token marked concluded is no run in progress (4.3): a program a
    # job left running holds such a token for as long as it lives, and
    # the fetcher forgot nothing and removed nothing meanwhile. One is
    # held here through the fetch that forgets.
    $ghost = "$root\state\locks\ghost.20260101T000000Z-1-1.token"
    [System.IO.File]::WriteAllText($ghost, '')
    [System.IO.File]::WriteAllText(($ghost -replace '\.token$', '.resolved'), '')
    $heldToken = [System.IO.File]::Open($ghost, 'Open', 'Read', 'None')
    try { Invoke-FetchOnly } finally { $heldToken.Dispose() }
    Test-Equal 'forgotten source, the file let go: the next fetch removes its cache, and then its state, a token marked concluded being held all the while' 'succeeded False False' "$(Get-FetchStatus) $(Test-Path -LiteralPath "$root\cache\held") $(Test-Path -LiteralPath "$root\state\sources\held.state")"

    # A fetcher that throws (backlog 85). What the fetcher does not expect
    # ends it with an error, and it then left no fetch.next: the supervisor,
    # finding none, started a fetch at every tick for as long as the cause
    # lasted, where a fetch that fails in the ordinary way comes back at
    # its sources' next check. It leaves fetch.next whatever happens now,
    # with the time a failed fetch leaves. Here a cached script is open in
    # another program, so that the fetcher cannot read it to verify it: its
    # source is checked every seven minutes, and was a moment before. Then
    # the activation record is open in another program, and the fetcher
    # reads it before anything else: no source was looked at, and it comes
    # back in five minutes. (A file open in cache\staging did that until
    # backlog 86; what cannot be removed there fails no fetch any more:
    # "staging held", below.) That fetcher is started here as the
    # supervisor starts one, by its launch record: a supervisor would be
    # reading the activation record too.
    [void](New-Item -ItemType Directory -Force -Path "$root\thrown")
    Write-Text "$root\thrown\thrown.cmd" "@echo off`necho metric thrown 1`n"
    Write-Text $cfg ($base + "[source.thrown]`ntype = local`npath = thrown`ncheck_every = 7m`n`n[job.thrown]`nsource    = thrown`nfile      = thrown.cmd`nrun_every = 3650d`n")
    Invoke-FetchOnly
    $thrownState = "$root\state\sources\thrown.state"
    $fetchState = "$root\state\jobs\vigil_fetch.state"
    $fetchNext = "$root\state\fetch.next"
    $n = Get-Fetches
    $held = [System.IO.File]::Open("$root\cache\thrown\$(Get-Field $thrownState 'entry')\thrown.cmd", 'Open', 'Read', 'None')
    try {
        Invoke-FetchOnly
        # What cannot be read fails its source now, with what Windows said,
        # and the fetch goes on: it ended the fetcher, for every source
        # (backlog 86).
        Test-Equal 'a cached script that cannot be read: its source fails, with what Windows said of the file' 'failed True' "$(Get-FetchStatus) $((Get-FetchReason) -cmatch '^source\.thrown: thrown\.cmd: .*thrown\.cmd')"
        Test-Equal 'a fetcher that throws: it leaves fetch.next all the same' 'True' ([string](Test-Path -LiteralPath $fetchNext))
        Test-Equal 'a fetcher that throws: with the time a failed fetch leaves, its source''s next check' "$([long](Get-Field $thrownState 'checked_epoch') + 420)" (Get-Field $fetchNext 'next_epoch')
        Test-Equal 'a fetcher that throws: and the local file it read' (Get-Sha $cfg) (Get-Field $fetchNext 'local')
        Invoke-Tick
        Invoke-Tick
        Test-Equal 'a fetcher that throws: the ticks that follow start no fetch before then' "$($n + 1)" "$(Get-Fetches)"
        Test-Equal 'a cached script that cannot be read: and the failure is counted, by its source' 'True' "$([System.IO.File]::ReadAllText((Join-Path $root 'metrics\vigil.prom')) -cmatch 'vigil_source_failures_total\{[^}]*source="thrown"')"
    }
    finally { $held.Dispose() }
    $rid = '20260101T000000Z-1-thrown'
    Write-Text "$root\state\locks\vigil_fetch.$rid.launch" "[launch]`njob           = vigil_fetch`nrun_id        = $rid`nlaunch_epoch  = $([DateTimeOffset]::Now.ToUnixTimeSeconds())`n"
    $held = [System.IO.File]::Open($activeFile, 'Open', 'Read', 'None')
    try { [void](Invoke-Vigil @('worker', 'vigil_fetch', '--run-id', $rid, '--state-dir', "$root\state")) } finally { $held.Dispose() }
    $after = { param([string]$Key) [long](Get-Field $fetchState $Key) + 300 }
    $next = [long]$(if (Test-Path -LiteralPath $fetchNext) { Get-Field $fetchNext 'next_epoch' } else { 0 })
    Test-Equal 'a fetcher that throws before it looks at a source: fetch.next all the same, five minutes on' 'failed True True' "$(Get-FetchStatus) $((Get-FetchReason) -cmatch '^fetch error: ') $($next -ge (& $after 'started_epoch') -and $next -le (& $after 'ended_epoch'))"
    # What the system said, without PowerShell's wrapper around it (backlog
    # 86): it said 'Exception calling "ReadAllLines" with "1" argument(s)'.
    Test-Equal 'a fetcher that throws: its reason is what Windows said, without the wrapper' 'False' "$((Get-FetchReason).Contains('Exception calling'))"
    Invoke-FetchOnly
    Test-Equal 'a fetcher that throws: once nothing is held, the next fetch succeeds, with nothing left in staging' 'succeeded False' "$(Get-FetchStatus) $(Test-Path -LiteralPath "$root\cache\staging")"

    # A staging tree that cannot be emptied (backlog 86). Every copy is made
    # in cache\staging\tree, which is removed first (above). Where it could
    # not be removed, the fetcher ended on an error, as it did where
    # anything at all could not be removed from cache\staging when it
    # began: nothing was fetched from any source for as long as a file was
    # held there. A source whose copy needs the tree fails now, and says
    # so, with the words fetch.sh has for it; nothing is copied into what
    # is left; and the fetch goes on to the other sources. What cannot be
    # removed from cache\staging as a fetch begins or ends fails nothing:
    # the next fetch tries again. Here a file is held open in the tree
    # through a fetch of two local sources and of one that needs no tree.
    [void](New-Item -ItemType Directory -Force -Path "$root\first", "$root\second", "$root\cache\staging\tree")
    Write-Text "$root\first\first.cmd" "@echo off`necho metric first 1`n"
    Write-Text "$root\second\second.cmd" "@echo off`necho metric second 1`n"
    Remove-Item -Recurse -Force -LiteralPath "$root\cache\files" -ErrorAction SilentlyContinue
    Write-Text $cfg ($base + "[source.first]`ntype = local`npath = first`ncheck_every = 1s`n`n[source.files]`ntype         = https`nurl          = $url/files/`nheader_name  = X-Token`nheader_value = env:VIGIL_IT_TOKEN`n`n" +
        "[source.second]`ntype = local`npath = second`ncheck_every = 1s`n`n[job.first]`nsource    = first`nfile      = first.cmd`nrun_every = 3650d`n`n" +
        "[job.single]`nsource    = files`nfile      = single.cmd`nsha256    = $singleSha`nrun_every = 3650d`n`n[job.second]`nsource    = second`nfile      = second.cmd`nrun_every = 3650d`n")
    $tree = "$root\cache\staging\tree"
    $inTree = ''
    $held = [System.IO.File]::Open("$tree\held.txt", 'Create', 'ReadWrite', 'None')
    try {
        Invoke-FetchOnly
        $inTree = (@(Get-ChildItem -LiteralPath $tree -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name } | Sort-Object) -join ' ')
    }
    finally { $held.Dispose() }
    Test-Equal 'staging held: each source whose copy needs the tree fails, and says its staging tree could not be emptied' "failed source.first: cannot empty $tree; source.second: cannot empty $tree" "$(Get-FetchStatus) $(Get-FetchReason)"
    Test-Equal 'staging held: nothing was copied into what was left of it, and nothing went into their caches' 'held.txt False False' "$inTree $(Test-Path -LiteralPath "$root\cache\first") $(Test-Path -LiteralPath "$root\cache\second")"
    Test-Equal 'staging held: the fetch went on to the source that needs no tree' 'True' ([string](Test-Path -LiteralPath "$root\cache\files\$singleSha\single.cmd"))
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'staging held: let go, the next fetch succeeds, both run, and nothing is left in staging' 'succeeded first: succeeded|metric first 1 second: succeeded|metric second 1 False' "$(Get-FetchStatus) $(Invoke-Run 'first') $(Invoke-Run 'second') $(Test-Path -LiteralPath "$root\cache\staging")"

    # An entry that cannot be taken out of the cache (backlog 86). The
    # fetcher removed an entry nothing named any more where it lay: what
    # could be removed of it went, and a file held open stayed in a folder
    # without the rest. When its source held that content again, the folder
    # was taken for the whole entry, and its script was "not found" at every
    # fetch, until the cache was removed by hand. An entry is moved out of
    # the cache before it is removed now, and one that cannot be moved
    # stays whole.
    [void](New-Item -ItemType Directory -Force -Path "$root\part")
    Write-Text "$root\part\part.cmd" "@echo off`nset /p v=<`"%~dp0data.txt`"`necho metric part %v%`n"
    Write-Text "$root\part\data.txt" "1`n"
    $partEntry = { @([System.IO.File]::ReadAllLines($activeFile) | Where-Object { $_ -cmatch '^script += part (\S+) ' } | ForEach-Object { $Matches[1] })[0] }
    $partConfig = $keptConfig + "`n[source.part]`ntype = local`npath = part`ncheck_every = 1s`n`n[job.part]`nsource    = part`nfile      = part.cmd`nrun_every = 3650d`n"
    Write-Text $cfg $partConfig
    Invoke-FetchOnly
    $p1 = & $partEntry
    Write-Text "$root\part\data.txt" "2`n"
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'entry held: fetched, and fetched again when it changed' 'succeeded True' "$(Get-FetchStatus) $([bool]$p1 -and (& $partEntry) -cne $p1)"
    # A third revision, of the same content of the source: the first entry
    # is then named by neither record, and the fetcher removes it.
    Write-Text $cfg ($partConfig + "`n[job.part_again]`nsource    = part`nfile      = part.cmd`nrun_every = 3650d`n")
    Start-Sleep -Seconds 1
    $held = [System.IO.File]::Open("$root\cache\part\$p1\data.txt", 'Open', 'Read', 'None')
    try { Invoke-FetchOnly } finally { $held.Dispose() }
    Test-Equal 'entry held: nothing of an entry that cannot be taken out of the cache is removed' 'succeeded True True' "$(Get-FetchStatus) $(Test-Path -LiteralPath "$root\cache\part\$p1\part.cmd") $(Test-Path -LiteralPath "$root\cache\part\$p1\data.txt")"
    Write-Text "$root\part\data.txt" "1`n"
    Start-Sleep -Seconds 1
    Invoke-FetchOnly
    Test-Equal 'entry held: its source holding that content again, the entry is used, and is whole' "succeeded $p1" "$(Get-FetchStatus) $(& $partEntry)"
    Test-Equal 'entry held: and its script runs from it' 'part: succeeded|metric part 1' (Invoke-Run 'part')

    # Local again (backlog 86). When the configuration no longer named a
    # source, nothing was fetched any more, and nothing cleared what
    # fetching had left: the sources' caches and state stayed for good, and
    # so did the activation records, so that a source added again later
    # brought back the configuration last fetched, however old, until its
    # first fetch. The supervisor deletes the records as it loads the local
    # file, and starts the fetcher until every source is forgotten.
    [void](New-Item -ItemType Directory -Force -Path "$root\scripts")
    Write-Text "$root\scripts\plain.cmd" "@echo off`necho metric plain 1`n"
    $plainConfig = $base + "[job.plain]`nfile      = scripts\plain.cmd`nrun_every = 3650d`n"
    Write-Text $cfg $keptConfig
    Invoke-Fetch
    $lrev = Get-Revision
    Test-Equal 'local again: first a source, and its job runs' 'kept: succeeded|metric kept 8' (Invoke-Run 'kept')
    $n = Get-Fetches
    Write-Text $cfg $plainConfig
    Invoke-Tick
    Test-Equal 'local again: the activation records go as the local file is loaded' 'False False' "$(Test-Path -LiteralPath $activeFile) $(Test-Path -LiteralPath "$root\state\config.previous")"
    for ($i = 0; $i -lt 8 -and @(Get-ChildItem -LiteralPath "$root\state\sources" -ErrorAction SilentlyContinue).Count -gt 0; $i++) { Invoke-Tick }
    $leftSources = @(Get-ChildItem -LiteralPath "$root\state\sources" -ErrorAction SilentlyContinue).Count
    $leftCache = @(Get-ChildItem -LiteralPath "$root\cache" -ErrorAction SilentlyContinue | Where-Object { $_.Name -cne 'staging' }).Count
    $leftConfigs = @(Get-ChildItem -LiteralPath "$root\state\configs" -Filter '*.config' -ErrorAction SilentlyContinue).Count
    Test-Equal 'local again: every source is forgotten, with its cache and the stored configurations' '0 0 0' "$leftSources $leftCache $leftConfigs"
    Test-Equal 'local again: the fetcher that cleared them succeeded, and left no time to come back at' 'succeeded False' "$(Get-FetchStatus) $(Test-Path -LiteralPath "$root\state\fetch.next")"
    $m = Get-Fetches
    Test-Equal 'local again: it took a fetch' 'True' "$($m -gt $n)"
    Invoke-Tick
    Invoke-Tick
    Test-Equal 'local again: the ticks that follow start no fetch' "$m" "$(Get-Fetches)"
    Test-Equal 'local again: the local job runs' 'plain: succeeded|metric plain 1' (Invoke-Run 'plain')
    # A source is added again, one that cannot be reached: the local
    # configuration that was in force stays in force until its first fetch.
    Write-Text $cfg ($plainConfig + "`n[source.far]`ntype = git`nurl  = http://127.0.0.1:1/far.git`nref  = main`n`n[job.far]`nsource    = far`nfile      = far.cmd`nrun_every = 3650d`n")
    Invoke-Tick
    Invoke-Tick
    $jl = Get-JobsLog
    Test-Equal 'local again, then a source that cannot be reached: the local configuration stays in force, not the one last fetched' 'True False' "$($jl.Contains('  waiting for the first fetch: the last valid configuration stays active')) $($jl.Contains("revision $lrev"))"

    # A configuration file from a source more than 260 characters down in
    # the cache (backlog 86). Windows PowerShell looked for it by a plain
    # path and said "not found", where PowerShell 7 fetched and activated
    # it. Nothing is started from that file: both read it at any length.
    $deepDir = 'cfg\' + ((('d' * 50) + '\') * 5)
    [void][System.IO.Directory]::CreateDirectory("\\?\$root\deep\$deepDir")
    [System.IO.File]::WriteAllText("\\?\$root\deep\${deepDir}vigil.config", ($base + "[job.plain]`nfile      = scripts\plain.cmd`nrun_every = 3650d`n").Replace("`r`n", "`n"))
    Write-Text $cfg "[vigil]`nconfig_source = deep`nconfig_file   = $(($deepDir + 'vigil.config').Replace('\', '/'))`n`n[source.deep]`ntype = local`npath = deep`n"
    Invoke-Fetch
    $deepEntry = Get-Field "$root\state\sources\deep.state" 'entry'
    $deepLength = "$root\cache\deep\$deepEntry\${deepDir}vigil.config".Length
    Test-Equal 'deep configuration: more than 260 characters down in the cache, it is fetched and activated' 'succeeded True True' "$(Get-FetchStatus) $($deepLength -gt 260) $((Get-Field $activeFile 'origin').StartsWith('source.deep '))"
    Test-Equal 'deep configuration: and its job runs' 'plain: succeeded|metric plain 1' (Invoke-Run 'plain')

    if ($script:fail -gt 0) {
        Write-Host "`nfetch log:"
        Get-ChildItem -LiteralPath "$root\logs\jobs\vigil_fetch" -Filter '*.log' -ErrorAction SilentlyContinue |
            ForEach-Object { [System.IO.File]::ReadAllLines($_.FullName) } | Select-Object -Last 40
        Write-Host "`njobs.log:"
        Get-Content -LiteralPath "$root\logs\supervisor\jobs.log" -ErrorAction SilentlyContinue
    }
}
finally {
    foreach ($p in @($mock, $sshd, $sup, $run)) { if ($p -and -not $p.HasExited) { try { Stop-Process -Id $p.Id -Force -ErrorAction Stop } catch { } } }
    Remove-Item Env:\VIGIL_IT_TOKEN -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 1
    # A link a failed check left goes first, itself and not what it points
    # to: Windows PowerShell follows one when it removes a tree. Then the
    # root, by a \\?\ path where the plain one did not remove it all: the
    # source with a file too deep, and what a link loop leaves in the cache,
    # are deeper than Windows PowerShell's 260 characters. It stops at the
    # first such tree, and what it had not come to may be read-only, as the
    # objects of the repositories are: that attribute is taken off first.
    foreach ($l in @("$root\links\v1\up", "$root\links\dangling", "$root\links\${below}v9\up", "$root\links\${below}dangling", "$root\links\current", "$root\linked-source")) {
        try { [System.IO.Directory]::Delete($l, $false) } catch { }
    }
    Remove-Item -Recurse -Force -LiteralPath $root -ErrorAction SilentlyContinue
    if ([System.IO.Directory]::Exists($root)) {
        try {
            foreach ($e in [System.IO.Directory]::GetFileSystemEntries("\\?\$root", '*', 'AllDirectories')) { [System.IO.File]::SetAttributes($e, 'Normal') }
            [System.IO.Directory]::Delete("\\?\$root", $true)
        }
        catch { }
    }
}

Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
