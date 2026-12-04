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
    Vigil fetcher - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    Sources and reconciliation (SPECIFICATION.md 6.8, 6.9, 16.5): the body
    of the vigil_fetch worker, and the activation record the supervisor,
    workers and pre-flight read. The twin of fetch.sh.

    Invoke-VigilFetch -Ctx <worker context> -HostName <name> -Root <dir> -Log <file> -RunId <id>
        Called by the worker after its claim, with the local configuration
        in the context. Fetches what the candidate configuration needs,
        verifies it, and activates it by writing state\config.active.
        Returns @{ Ok; Reason }; on failure nothing that is active changes.
        Whatever becomes of it, also when it throws, it leaves
        state\fetch.next: when the supervisor is to start the next.
    Test-VigilFetchMode -Parsed <parsed>
        Whether the configuration needs the fetcher: it is a pointer file
        (6.8) or defines a source (6.9).
    Read-VigilActive -Root <dir> -State <dir>
        The activation record as @{ Config; Revision; Origin; Scripts }, each
        script @{ Source; Entry; Sha; File }, or $null when there is none,
        or when the stored configuration it names is missing or is not the
        one its name says: the record is then in $Script:VigilActiveDamaged,
        with Why saying which ('missing', 'damaged ...'). That is $null
        otherwise.
    Get-VigilActiveScript -Root <dir> -Active <record> -Source <name> -File <file>
        The cached copy of a script the record names, or $null.

    Each configuration activated is kept as state\configs\<sha256>.config,
    so deleting the cache never loses the last valid one. Its name is the
    digest of its content, and it is checked against it whenever the record
    is read: a copy that does not match is never loaded, and the fetcher
    writes it again.

    The cache is <root>\cache, with cache\<source>\<entry>\ for each source,
    where the entry is a git commit, the digest of a local directory's
    contents, or the digest of a file fetched over https or sftp. Entries
    are assembled under cache\staging\ and renamed into place, so each is
    complete or absent. Staging is removed when a fetch starts and when it
    ends, however deep what a failed copy left in it, and whatever in it is
    read-only (Remove-VigilTree). A job's script is started from where it
    lies in the cache: one whose path there is longer than Windows starts
    a script from is refused by the fetch, which says so.

    Requires Config.ps1, Validate.ps1, Worker.ps1, Secrets.ps1, Stores.ps1
    and Precheck.ps1.
#>

$Script:VigilFetchConfigMax = 1048576
# The longest path a job's script may have in the cache, where it is started
# from. Windows starts a program or a script from a path of 259 characters
# at most (260 with the one that ends it), whatever is long in it: past
# that a batch file cannot be started at all, and a script only by a runner
# that takes such a path itself, as pwsh.exe does and powershell.exe does
# not. One rule for every runner, so that a configuration is taken or
# refused alike on every host (backlog 85).
$Script:VigilFetchPathMax = 259
# The record Read-VigilActive last found naming a stored configuration that
# is missing or is not the one its name says, as VIGIL_ACT_WHY tells it in
# fetch.sh.
$Script:VigilActiveDamaged = $null


function Test-VigilFetchMode {
    param($Parsed)
    foreach ($s in $Parsed.Sections) { if ($s.Name.StartsWith('source.', [System.StringComparison]::Ordinal)) { return $true } }
    return (Get-VigilConfigValue $Parsed 'vigil' 'config_source' '').Length -gt 0
}

function Read-VigilActive {
    param([string]$Root, [string]$State)
    $Script:VigilActiveDamaged = $null
    $f = Join-Path $State 'config.active'
    if (-not [System.IO.File]::Exists($f)) { return $null }
    $a = @{ Config = ''; Revision = ''; Origin = ''; Scripts = New-Object 'System.Collections.Generic.List[object]' }
    $sha = ''
    foreach ($l in [System.IO.File]::ReadAllLines($f)) {
        if ($l -cnotmatch '^(\w+) += (.*)$') { continue }
        $v = $Matches[2]
        switch -CaseSensitive ($Matches[1]) {
            'revision' { $a.Revision = $v }
            'origin' { $a.Origin = $v }
            'config' { $sha = $v; $a.Config = Join-Path $State "configs\$v.config" }
            'script' {
                # <source> <entry> <sha256> <file>: the file last, since it
                # may hold spaces. A line with a field missing names no
                # script.
                $p = $v.Split(' ', 4)
                if ($p.Count -eq 4) { $a.Scripts.Add(@{ Source = $p[0]; Entry = $p[1]; Sha = $p[2]; File = $p[3] }) }
            }
        }
    }
    if (-not $a.Config) { return $null }
    # The stored configuration is checked against its name, never trusted by
    # it: a power cut can leave a file just written empty or cut short (24),
    # and an empty file reads as a configuration with no job in it.
    $why = ''
    if (-not [System.IO.File]::Exists($a.Config)) { $why = 'missing' }
    elseif (-not (Test-VigilStoredConfig -Path $a.Config -Sha $sha)) { $why = 'damaged (its content does not match its name)' }
    if ($why) {
        $a.Why = $why
        $Script:VigilActiveDamaged = $a
        return $null
    }
    return $a
}

<#
    Whether a stored configuration is the one its name says: its SHA-256 is
    Sha. One that cannot be read is not. Vigil 1.5.10 and earlier kept a
    file that began with a UTF-8 byte order mark without the mark, under the
    digest of the file with it: that copy is whole too.
#>
function Test-VigilStoredConfig {
    param([string]$Path, [string]$Sha)
    try { $bytes = [System.IO.File]::ReadAllBytes($Path) } catch { return $false }
    if ((Get-VigilBytesSha $bytes) -ceq $Sha) { return $true }
    $marked = New-Object byte[] ($bytes.Length + 3)
    $marked[0] = 0xEF; $marked[1] = 0xBB; $marked[2] = 0xBF
    [System.Array]::Copy($bytes, 0, $marked, 3, $bytes.Length)
    return (Get-VigilBytesSha $marked) -ceq $Sha
}

function Get-VigilActiveScript {
    param([string]$Root, $Active, [string]$Source, [string]$File)
    if (-not $Active) { return $null }
    foreach ($s in $Active.Scripts) {
        if ($s.Source -ceq $Source -and $s.File -ceq $File) {
            return Join-Path $Root ("cache\$Source\$($s.Entry)\" + $File.Replace('/', '\'))
        }
    }
    return $null
}

# The SHA-256 of a file, of bytes or of text, as 64 lower-case hex digits.
function Get-VigilFileSha {
    param([string]$Path)
    $h = [System.Security.Cryptography.SHA256]::Create()
    $fs = [System.IO.File]::OpenRead($Path)
    try { return ([System.BitConverter]::ToString($h.ComputeHash($fs)) -replace '-', '').ToLowerInvariant() }
    finally { $fs.Dispose(); $h.Dispose() }
}

function Get-VigilBytesSha {
    param([byte[]]$Bytes)
    $h = [System.Security.Cryptography.SHA256]::Create()
    try { return ([System.BitConverter]::ToString($h.ComputeHash($Bytes)) -replace '-', '').ToLowerInvariant() }
    finally { $h.Dispose() }
}

function Get-VigilTextSha {
    param([string]$Text)
    return Get-VigilBytesSha ([System.Text.Encoding]::UTF8.GetBytes($Text))
}

<#
    Runs a program with a time limit, never through a shell. Returns
    @{ Code; Out; Err; TimedOut }; at the limit its process tree is ended.
#>
function Invoke-VigilFetchProcess {
    param([string]$Program, [string[]]$Arguments, [int]$Seconds, [string]$WorkDir, [hashtable]$Environment, [switch]$ErrorToFile)
    if ($ErrorToFile) {
        # Windows' OpenSSH (sftp.exe, and ssh.exe under git) never exits
        # after an error while its standard error is a pipe, so here it is a
        # file (in $WorkDir), as are input (empty) and output. Start-Process
        # redirects to files; it takes no environment, so $Environment is set
        # for this process while the program starts, and put back after.
        $in = Join-Path $WorkDir 'stdin'; $outFile = Join-Path $WorkDir 'stdout'; $errFile = Join-Path $WorkDir 'stderr'
        [System.IO.File]::WriteAllText($in, '')
        $argLine = ($Arguments | ForEach-Object { ConvertTo-VigilQuotedArg -Arg $_ -Always $false }) -join ' '
        $saved = @{}
        if ($Environment) {
            foreach ($k in $Environment.Keys) {
                $saved[$k] = [Environment]::GetEnvironmentVariable($k, 'Process')
                [Environment]::SetEnvironmentVariable($k, $Environment[$k], 'Process')
            }
        }
        try {
            $p = Start-Process -FilePath $Program -ArgumentList $argLine -WorkingDirectory $WorkDir -NoNewWindow -PassThru `
                -RedirectStandardInput $in -RedirectStandardOutput $outFile -RedirectStandardError $errFile
        }
        finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], 'Process') } }
        # Taken at once: without it, a process that has exited reports no
        # exit code.
        [void]$p.Handle
        if (-not $p.WaitForExit($Seconds * 1000)) {
            Stop-VigilProcessTree $p.Id
            [void]$p.WaitForExit(5000)
            return @{ Code = -1; Out = ''; Err = ''; TimedOut = $true }
        }
        $p.WaitForExit()
        $read = { param($f) try { [System.IO.File]::ReadAllText($f) } catch { '' } }
        return @{ Code = $p.ExitCode; Out = (& $read $outFile); Err = (& $read $errFile); TimedOut = $false }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Program
    $psi.Arguments = ($Arguments | ForEach-Object { ConvertTo-VigilQuotedArg -Arg $_ -Always $false }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    if ($WorkDir) { $psi.WorkingDirectory = $WorkDir }
    if ($Environment) { foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = $Environment[$k] } }
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($Seconds * 1000)) {
        Stop-VigilProcessTree $p.Id
        [void]$p.WaitForExit(5000)
        return @{ Code = -1; Out = ''; Err = ''; TimedOut = $true }
    }
    $p.WaitForExit()
    return @{ Code = $p.ExitCode; Out = $outTask.Result; Err = $errTask.Result; TimedOut = $false }
}

# The first line of a program's error output, for a failure reason: 200
# characters of it at most. With -Ends, those of a longer line are its first
# 80 and its last 115, for a line that says the most last: robocopy's
# begins with the date and the error's number and ends with the path it
# stopped at, where a link that loops or points nowhere is named.
function Get-VigilFirstLine {
    param([string]$Text, [switch]$Ends)
    $l = @($Text.Split("`n") | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ })[0]
    if (-not $l) { return '' }
    if ($l.Length -gt 200) { $l = if ($Ends) { $l.Substring(0, 80) + ' ... ' + $l.Substring($l.Length - 115) } else { $l.Substring(0, 200) } }
    return $l
}

# A program on the PATH, or $null.
function Find-VigilProgram {
    param([string]$Name)
    $c = @(Get-Command $Name -CommandType Application -ErrorAction SilentlyContinue)[0]
    if ($c) { return $c.Source }
    return $null
}

<#
    A path as \\?\, the form in which Windows takes one of any length.
    Windows PowerShell takes a path of more than 260 characters only in
    this form (PowerShell 7 takes either), and a tree in the cache can be
    deeper than that: the copy of a local source is as deep as the source,
    under the cache's own path. Windows takes such a path as it is written,
    so it is made absolute first.
#>
function ConvertTo-VigilLongPath {
    param([string]$Path)
    $full = [System.IO.Path]::GetFullPath($Path)
    if ($full.StartsWith('\\?\', [System.StringComparison]::Ordinal)) { return $full }
    # \\server\share\... is \\?\UNC\server\share\...
    if ($full.StartsWith('\\', [System.StringComparison]::Ordinal)) { return '\\?\UNC\' + $full.Substring(2) }
    return '\\?\' + $full
}

<#
    Removes a directory and everything in it, whatever the length of its
    paths and whatever in it is read-only. The copy of a local source with
    a link that loops is 64 directories deep before Windows refuses the
    path; robocopy copies a file's attributes with it; and the objects of a
    git mirror are read-only files. By a plain path Windows PowerShell
    removes nothing past 260 characters, and Windows deletes nothing that
    is read-only. Left where it was, cache\staging stopped every later
    fetch (backlogs 83 and 84). So in a tree the plain path could not
    remove, whatever is read-only has the attribute taken off, and the tree
    is removed by its \\?\ path. No link is followed: a copy holds what
    links point to, never a link.
#>
function Remove-VigilTree {
    param([string]$Path)
    if (-not [System.IO.Directory]::Exists($Path)) { return }
    try { [System.IO.Directory]::Delete($Path, $true) }
    catch {
        $long = ConvertTo-VigilLongPath $Path
        if (-not [System.IO.Directory]::Exists($long)) { return }
        $todo = New-Object 'System.Collections.Generic.Stack[string]'
        $todo.Push($long)
        while ($todo.Count -gt 0) {
            $p = $todo.Pop()
            $a = [System.IO.File]::GetAttributes($p)
            if ($a -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            if ($a -band [System.IO.FileAttributes]::ReadOnly) { [System.IO.File]::SetAttributes($p, 'Normal') }
            if ($a -band [System.IO.FileAttributes]::Directory) { foreach ($e in [System.IO.Directory]::GetFileSystemEntries($p)) { $todo.Push($e) } }
        }
        [System.IO.Directory]::Delete($long, $true)
    }
}

# Takes directory $Path out of the cache, and removes it: an entry is
# complete or absent while it is removed too. Removed where it lay, a tree
# of which a file was held stayed as a folder without the rest, and was
# taken for the whole entry when its source named it again (backlog 86).
# It is moved into $Staging first, which a fetch empties as it begins and
# as it ends, and removed there. Where it cannot be moved, nothing of it
# is removed, and what Windows said is thrown.
$Script:VigilGone = 0
function Remove-VigilCacheDir {
    param([string]$Path, [string]$Staging)
    if (-not [System.IO.Directory]::Exists($Path)) { return }
    [void][System.IO.Directory]::CreateDirectory($Staging)
    $Script:VigilGone++
    $gone = Join-Path $Staging "gone.$PID.$($Script:VigilGone)"
    [System.IO.Directory]::Move((ConvertTo-VigilLongPath $Path), (ConvertTo-VigilLongPath $gone))
    try { Remove-VigilTree $gone } catch { }
}

# A source's settings from a parsed configuration.
function Get-VigilFetchSource {
    param($Parsed, [string]$Name)
    $sec = "source.$Name"
    $g = { param($k, $d) Get-VigilConfigValue $Parsed $sec $k $d }
    $s = @{
        Name = $Name; Type = & $g 'type' ''; Url = & $g 'url' ''; Path = & $g 'path' ''; Host = & $g 'host' ''
        Port = & $g 'port' '22'; User = & $g 'user' ''; Ref = & $g 'ref' ''; HName = & $g 'header_name' ''
        HValue = & $g 'header_value' ''; Check = & $g 'check_every' '5m'; Timeout = & $g 'timeout' '60s'
    }
    $s.Every = ConvertTo-VigilSeconds $s.Check
    $s.Secs = ConvertTo-VigilSeconds $s.Timeout
    # What the source's content depends on: a change refetches it.
    $s.Identity = "$($s.Type) $($s.Url)$($s.Path) $($s.Host):$($s.Port) $($s.User) $($s.Ref)"
    return $s
}

# Whether a link at Path with Target stays inside the tree it is in: the
# link's directory, then the target from there, never above the top.
function Test-VigilLinkInside {
    param([string]$Path, [string]$Target)
    if ($Target.StartsWith('/') -or $Target.Contains('\') -or $Target -cmatch '^[A-Za-z]:') { return $false }
    $dir = if ($Path.Contains('/')) { $Path.Substring(0, $Path.LastIndexOf('/')) } else { '' }
    $depth = 0
    foreach ($seg in "$dir/$Target".Split('/')) {
        if ($seg -ceq '' -or $seg -ceq '.') { continue }
        if ($seg -ceq '..') { $depth--; if ($depth -lt 0) { return $false } }
        else { $depth++ }
    }
    return $true
}

# What validating a configuration depends on besides its text: this Vigil's
# own scripts, by digest, once a process. A recorded validation (below) is
# used only under the same.
function Get-VigilValidatorStamp {
    if (-not $Script:VigilValidatorStamp) {
        $sb = New-Object System.Text.StringBuilder
        foreach ($p in @([System.IO.Directory]::GetFiles($PSScriptRoot, '*.ps1') | Sort-Object)) {
            [void]$sb.Append("$([System.IO.Path]::GetFileName($p)) $(Get-VigilFileSha $p)`n")
        }
        $Script:VigilValidatorStamp = (Get-VigilTextSha $sb.ToString()).Substring(0, 16)
    }
    return $Script:VigilValidatorStamp
}

<#
    One run of the fetcher (16.5). Invoke-VigilFetchReconcile does the
    work, and whatever becomes of it, state\fetch.next says when to come
    back. A fetch that throws left none before, and the supervisor,
    finding none, started a fetch at every tick for as long as the cause
    lasted (backlog 85). It now comes back when a fetch that failed
    would: at the earliest next check of the sources it had looked at by
    then, or in five minutes when it had looked at none.
#>
function Invoke-VigilFetch {
    param($Ctx, [string]$HostName, [string]$Root, [string]$Log, [string]$RunId)
    # What one fetch knows as it goes. Now, Next (the earliest next check
    # so far) and Local (the digest of the local file) are what fetch.next
    # holds; NextSaid, that it has been written.
    $f = @{
        Now = [DateTimeOffset]::Now.ToUnixTimeSeconds(); Next = $null; Local = ''; NextSaid = $false; Failed = ''
        FailedNames = New-Object 'System.Collections.Generic.HashSet[string]'
        Events = New-Object 'System.Collections.Generic.List[string]'
        Synced = @{}; Tags = ''
    }
    try { return Invoke-VigilFetchReconcile -F $f -Ctx $Ctx -HostName $HostName -Root $Root -Log $Log -RunId $RunId }
    finally {
        # Only where the fetch did not come to it. What was thrown is what
        # the worker reports: an error made here would take its place.
        if (-not $f.NextSaid) { try { Write-VigilFetchNext -State $Ctx.State -F $f } catch { } }
    }
}

# Writes state\fetch.next (16.5): when the fetcher is next due, the earliest
# next check of any source it looked at, or in five minutes when it looked
# at none; and the digest of the local file it read.
function Write-VigilFetchNext {
    param([string]$State, $F)
    if ($null -eq $F.Next) { $F.Next = $F.Now + 300 }
    Write-VigilFileAtomic -Path (Join-Path $State 'fetch.next') -Text "next_epoch = $($F.Next)`nlocal = $($F.Local)`n"
    $F.NextSaid = $true
}

# The fetching itself, for Invoke-VigilFetch: $F is what that made.
function Invoke-VigilFetchReconcile {
    param($F, $Ctx, [string]$HostName, [string]$Root, [string]$Log, [string]$RunId)
    $state = $Ctx.State
    $cache = Join-Path $Root 'cache'
    $st = Join-Path $cache 'staging'
    $configs = Join-Path $state 'configs'
    # The local file's digest before anything else: fetch.next holds it,
    # whatever follows.
    $localPath = Join-Path $Root 'config\vigil.config'
    $f.Local = Get-VigilFileSha $localPath
    # What a fetch that was stopped left in staging goes first, however deep.
    # What cannot be removed of it, a file another program has open, stays
    # for the next fetch and fails nothing here, as in fetch.sh: it ended
    # the fetcher, and nothing was fetched from any source for as long as
    # the file was held. A copy looks at its own tree, below (backlog 86).
    try { Remove-VigilTree $st } catch { }
    [void](New-Item -ItemType Directory -Force -Path $st, $configs, (Join-Path $state 'sources'))

    $note = {
        param([string]$Text)
        $iso = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        try { [System.IO.File]::AppendAllText($Log, "$iso $RunId run $Text`r`n") } catch { }
    }
    $tagsOf = {
        param($Parsed)
        $t = "host=$HostName os=windows instance=$(Get-VigilConfigValue $Parsed 'vigil' 'instance' 'vigil')"
        foreach ($e in $Parsed.Entries) { if ($e.Section -ceq 'tags') { $t += " $($e.Key)=$($e.Value)" } }
        return $t
    }
    # Records a failure of a source, once per run. The event's reason tag
    # sorts it (14.5).
    $failed = {
        param([string]$Name, [string]$Why)
        if (-not $f.FailedNames.Add($Name)) { return }
        $f.Failed += $(if ($f.Failed) { '; ' } else { '' }) + "source.${Name}: $Why"
        $reason = 'unreachable'
        if ($Why.Contains('timed out')) { $reason = 'timeout' }
        elseif ($Why -cmatch 'permission denied|Permission denied|Host key verification failed|Authentication failed|could not read Username') { $reason = 'auth' }
        elseif ($Why.Contains('does not match its sha256')) { $reason = 'digest' }
        elseif ($Why -cmatch '(has errors| not found|not found \(HTTP 404\))$|symbolic link|larger than|cannot be started from the cache') { $reason = 'invalid' }
        $f.Events.Add("$($f.Now) vigil.source.failures 1 count $($f.Tags) source=$Name reason=$reason")
        & $note "source.${Name}: $Why"
    }
    $next = {
        param([long]$At)
        if ($null -eq $f.Next -or $At -lt $f.Next) { $f.Next = $At }
    }

    # A source's fetch state.
    $readState = {
        param([string]$Name)
        $s = @{ identity = ''; checked_epoch = '0'; ok_epoch = ''; entry = ''; kind = ''; failures = '0' }
        $p = Join-Path $state "sources\$Name.state"
        if ([System.IO.File]::Exists($p)) {
            foreach ($l in [System.IO.File]::ReadAllLines($p)) {
                if ($l -cmatch '^(\w+) *=( (.*))?$' -and $s.ContainsKey($Matches[1])) { $s[$Matches[1]] = [string]$Matches[3] }
            }
        }
        return $s
    }
    $writeState = {
        param([string]$Name, $S, [string]$Why)
        $text = "[source]`nidentity      = $($S.identity)`nchecked_epoch = $($S.checked_epoch)`nok_epoch      = $($S.ok_epoch)`nentry         = $($S.entry)`n" +
            "kind          = $($S.kind)`nfailures      = $($S.failures)`nerror         = $Why`n"
        Write-VigilFileAtomic -Path (Join-Path $state "sources\$Name.state") -Text $text
    }

    # Forgets a source: its cache first, and its state only once that has
    # gone, since the state is what makes a later fetch try again (backlog
    # 85). A cache that cannot be taken out now, as when a file of it is
    # open in another program, stays whole, is said, and fails nothing.
    # Returns whether it is gone.
    $forget = {
        param([string]$Name)
        try { Remove-VigilCacheDir (Join-Path $cache $Name) $st }
        catch {
            & $note "WARN source.${Name}: no longer in the configuration, but its cache could not be removed ($(Get-VigilFirstLine $_.Exception.GetBaseException().Message)); the next fetch tries again"
            # Its state stays to name it, without the time of its last
            # successful check: the supervisor reports how long ago that
            # was for every source with one (14.5), and this one is no
            # longer checked.
            $left = & $readState $Name
            $left.ok_epoch = ''
            & $writeState $Name $left 'no longer in the configuration; its cache could not be removed'
            return $false
        }
        try { [System.IO.File]::Delete((Join-Path $state "sources\$Name.state")) } catch { }
        return $true
    }
    # Forgets the sources the configuration $Parsed no longer names, but
    # its own source $Own; every one where $Parsed is $null. Not while a
    # run is in progress, which may be running from a cache (16.5): a
    # later fetch forgets them then. A source is what has a state, or a
    # directory in the cache: a cache whose state was gone was named by
    # nothing, and stayed for good (backlog 86). Returns whether all of
    # them are gone.
    $forgetGone = {
        param($Parsed, [string]$Own)
        $names = New-Object 'System.Collections.Generic.List[string]'
        foreach ($p in [System.IO.Directory]::GetFiles((Join-Path $state 'sources'), '*.state')) { $names.Add([System.IO.Path]::GetFileNameWithoutExtension($p)) }
        if ([System.IO.Directory]::Exists($cache)) {
            foreach ($d in [System.IO.Directory]::GetDirectories($cache)) {
                $n = [System.IO.Path]::GetFileName($d)
                if ($n -cne 'staging' -and -not $names.Contains($n)) { $names.Add($n) }
            }
        }
        $all = $true
        foreach ($name in $names) {
            if ($Parsed) {
                if (Test-VigilFetchRunning -State $state) { return $false }
                if ($name -ceq $Own -or ($Parsed.Sections | Where-Object { $_.Name -ceq "source.$name" })) { continue }
            }
            if (-not (& $forget $name)) { $all = $false }
        }
        return $all
    }

    # Moves a staged directory into the cache as an entry, unless it is
    # there already.
    $place = {
        param([string]$Staged, [string]$Name, [string]$Entry)
        $dest = Join-Path $cache "$Name\$Entry"
        if ([System.IO.Directory]::Exists($dest)) { Remove-VigilTree $Staged; return }
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $cache $Name))
        try { [System.IO.Directory]::Move($Staged, $dest) }
        catch { if (-not [System.IO.Directory]::Exists($dest)) { throw } }
    }

    # git: fetch into the bare mirror, resolve the ref and unpack its tree.
    $syncGit = {
        param($S, $Prev)
        $git = Find-VigilProgram 'git'
        if (-not $git) { return @{ Why = 'git not found' } }
        $mirror = Join-Path $cache "$($S.Name)\repo.git"
        [void](New-Item -ItemType Directory -Force -Path (Join-Path $cache $S.Name))
        if (-not [System.IO.Directory]::Exists($mirror)) {
            $r = Invoke-VigilFetchProcess $git @('init', '-q', '--bare', $mirror) 60
            if ($r.Code -ne 0) { return @{ Why = "cannot create $mirror" } }
        }
        # Nothing is checked out, so no hook, filter or submodule ever runs.
        # Credentials come from the account's credential helper or SSH key;
        # nothing may stop to ask for one.
        $r = Invoke-VigilFetchProcess $git @("--git-dir=$mirror", '-c', 'core.hooksPath=NUL', 'fetch', '-q', '--no-tags', '--no-recurse-submodules',
            '--force', $S.Url, '+refs/heads/*:refs/heads/*', '+refs/tags/*:refs/tags/*') $S.Secs $st @{ GIT_TERMINAL_PROMPT = '0'; GCM_INTERACTIVE = 'never' } -ErrorToFile
        if ($r.TimedOut) { return @{ Why = "timed out after $($S.Timeout)" } }
        if ($r.Code -ne 0) {
            $l = Get-VigilFirstLine $r.Err
            return @{ Why = "git fetch failed: $(if ($l) { $l } else { "exit code $($r.Code)" })" }
        }
        $resolve = {
            param([string]$Ref)
            $x = Invoke-VigilFetchProcess $git @("--git-dir=$mirror", 'rev-parse', '-q', '--verify', $Ref) 60
            if ($x.Code -eq 0) { return $x.Out.Trim() }
            return ''
        }
        $kind = 'tag'
        $commit = & $resolve "refs/tags/$($S.Ref)^{commit}"
        if (-not $commit) { $kind = 'branch'; $commit = & $resolve "refs/heads/$($S.Ref)^{commit}" }
        if (-not $commit -and $S.Ref -cmatch '^[0-9a-f]{7,64}$') { $kind = 'commit'; $commit = & $resolve "$($S.Ref)^{commit}" }
        if (-not $commit) { return @{ Why = "ref '$($S.Ref)' not found" } }
        # A tag is a pin (6.9): one that now names another commit keeps the
        # commit it named before, as a job's sha256 keeps its verified copy.
        # Changing ref takes the new one.
        $moved = ''
        if ($kind -ceq 'tag' -and $Prev.kind -ceq 'tag' -and $Prev.identity -ceq $S.Identity -and $Prev.entry -and $Prev.entry -cne $commit) {
            $moved = $commit
            $commit = $Prev.entry
            if (-not [System.IO.Directory]::Exists((Join-Path $cache "$($S.Name)\$commit")) -and -not (& $resolve "$commit^{commit}")) {
                return @{ Why = "tag '$($S.Ref)' moved from $commit to $moved, and $commit is no longer available; set ref to the commit to use" }
            }
        }
        if ([System.IO.Directory]::Exists((Join-Path $cache "$($S.Name)\$commit"))) { return @{ Entry = $commit; Kind = $kind; Moved = $moved } }
        $x = Invoke-VigilFetchProcess $git @("--git-dir=$mirror", 'ls-tree', '-r', '-z', $commit) 60
        foreach ($rec in $x.Out.Split([char]0)) {
            if (-not $rec.StartsWith('120000 ', [System.StringComparison]::Ordinal)) { continue }
            $tab = $rec.IndexOf("`t")
            $oid = $rec.Substring(0, $tab).Split(' ')[2]
            $path = $rec.Substring($tab + 1)
            $target = (Invoke-VigilFetchProcess $git @("--git-dir=$mirror", 'cat-file', 'blob', $oid) 60).Out
            if (-not (Test-VigilLinkInside $path $target)) {
                return @{ Why = "'$path' at $($S.Ref) is a symbolic link pointing outside the repository" }
            }
        }
        $zip = Join-Path $st 'tree.zip'
        $tree = Join-Path $st 'tree'
        # What a copy that failed earlier in this fetch left there goes
        # first, as in fetch.sh: unpacking adds to what it finds, and the
        # entry of this commit would hold those files too, for as long as
        # the commit is used (backlog 85). Where it cannot be removed, this
        # source fails, and nothing is unpacked into what is left: it ended
        # the fetcher, for every source (backlog 86).
        try { Remove-VigilTree $tree } catch { return @{ Why = "cannot empty $tree" } }
        $x = Invoke-VigilFetchProcess $git @("--git-dir=$mirror", '-c', 'core.autocrlf=false', 'archive', '--format=zip', '-o', $zip, $commit) $S.Secs
        if ($x.TimedOut) { return @{ Why = "timed out after $($S.Timeout)" } }
        if ($x.Code -ne 0) { return @{ Why = "cannot unpack ${commit}: $(Get-VigilFirstLine $x.Err)" } }
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        try { [System.IO.Compression.ZipFile]::ExtractToDirectory($zip, $tree) }
        catch { return @{ Why = "cannot unpack ${commit}: $($_.Exception.Message)" } }
        [System.IO.File]::Delete($zip)
        & $place $tree $S.Name $commit
        return @{ Entry = $commit; Kind = $kind; Moved = $moved }
    }

    # local: a copy of the directory, so a job never runs a file from a
    # share that may change under it. The entry is named by its contents.
    # robocopy copies what a link points to, as cp -RL does in fetch.sh. A
    # link that points nowhere fails the copy. One that leads back into its
    # own tree is followed until Windows refuses to resolve the path, 64
    # directories down, and fails it too: robocopy finds no loop itself.
    # What it had copied by then stays in staging, which is removed however
    # deep it is (Remove-VigilTree). Either way the reason names the link,
    # however long the path to it: it keeps both ends of robocopy's line,
    # which ends with the path it stopped at (backlog 84).
    $syncLocal = {
        param($S)
        $dir = $S.Path.Replace('/', '\')
        if (-not [System.IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $Root $dir }
        if (-not [System.IO.Directory]::Exists($dir)) { return @{ Why = "not a directory: $dir" } }
        $tree = Join-Path $st 'tree'
        # What a copy that failed earlier in this fetch left there goes
        # first, as in fetch.sh: robocopy adds to what it finds, and this
        # source's entry would be of both (backlog 85). Where it cannot be
        # removed, this source fails, and nothing is copied into what is
        # left (backlog 86).
        try { Remove-VigilTree $tree } catch { return @{ Why = "cannot empty $tree" } }
        $r = Invoke-VigilFetchProcess (Join-Path $env:SystemRoot 'System32\robocopy.exe') @($dir, $tree, '/E', '/R:0', '/W:0', '/NFL', '/NDL', '/NJH', '/NJS', '/NP') $S.Secs
        if ($r.TimedOut) { return @{ Why = "timed out after $($S.Timeout)" } }
        if ($r.Code -ge 8) { return @{ Why = "cannot copy ${dir}: $(Get-VigilFirstLine $r.Out -Ends)" } }
        [void](New-Item -ItemType Directory -Force -Path $tree)
        # Every file of the copy is in the digest, so the copy is listed and
        # read by its \\?\ path. By a plain one, Windows PowerShell leaves
        # out the files of a directory past 260 characters, and says
        # nothing, so that a change to one alone was no new entry; and it
        # cannot open a file whose own name takes it past them (backlog 84).
        $long = ConvertTo-VigilLongPath $tree
        $lines = New-Object 'System.Collections.Generic.List[string]'
        foreach ($file in [System.IO.Directory]::GetFiles($long, '*', 'AllDirectories')) {
            $lines.Add('./' + $file.Substring($long.Length + 1).Replace('\', '/'))
        }
        $lines.Sort([System.StringComparer]::Ordinal)
        $sb = New-Object System.Text.StringBuilder
        foreach ($l in $lines) { [void]$sb.Append("$(Get-VigilFileSha ($long + '\' + $l.Substring(2).Replace('/', '\'))) $l`n") }
        $digest = Get-VigilTextSha $sb.ToString()
        & $place $tree $S.Name $digest
        return @{ Entry = $digest; Kind = '' }
    }

    # https: GET <url>/<file>, with the source's header. Plain http only to
    # this host (as for a metrics backend, 15.3); redirects are not followed.
    $getHttps = {
        param($S, [string]$File, [string]$Out, [long]$Max)
        $url = $S.Url
        if (-not $url.EndsWith('/')) { $url += '/' }
        $url += (($File.Split('/') | ForEach-Object { [System.Uri]::EscapeDataString($_) }) -join '/')
        $hostPart = ($S.Url -replace '^[a-z]+://', '').Split('/')[0]
        $plain = $S.Url -cmatch '^http://(localhost|127\.0\.0\.1|\[::1\])([:/]|$)'
        if (-not $plain -and -not $S.Url.StartsWith('https://', [System.StringComparison]::Ordinal)) { return 'only https is allowed' }
        $hv = $null
        if ($S.HName) {
            $sec = Resolve-VigilSecret -Root $Root -Parsed $Ctx.Parsed -Reference $S.HValue
            if (-not $sec.Ok) { return "header_value $($S.HValue) unavailable: $($sec.Why)" }
            $hv = $sec.Value
            if ($hv -cmatch '[\x00-\x1f\x7f]') { return "header_value $($S.HValue) holds a control character" }
        }
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = 'GET'
        $req.Timeout = $S.Secs * 1000
        $req.ReadWriteTimeout = $S.Secs * 1000
        $req.AllowAutoRedirect = $false
        if ($plain) { $req.Proxy = $null }
        if ($S.HName) { $req.Headers.Add($S.HName, $hv) }
        $hv = $null
        $resp = $null
        try { $resp = $req.GetResponse() }
        catch {
            $e = $_.Exception
            while ($e -and -not ($e -is [System.Net.WebException])) { $e = $e.InnerException }
            if ($e -and $e.Response) { $resp = $e.Response }
            else {
                switch (Get-VigilHttpFailure $_.Exception) {
                    'resolve' { return "cannot resolve $hostPart" }
                    'connect' { return "cannot connect to $hostPart" }
                    'timeout' { return "timed out after $($S.Timeout)" }
                    'untrusted' { return "the certificate of $hostPart is not trusted" }
                    default { return "request to $hostPart failed" }
                }
            }
        }
        try {
            $code = [int]$resp.StatusCode
            if ($code -eq 401 -or $code -eq 403) { return "permission denied (HTTP $code)" }
            if ($code -eq 404) { return "$File not found (HTTP 404)" }
            if ($code -ne 200) { return "HTTP $code from $hostPart" }
            $in = $resp.GetResponseStream()
            $fs = [System.IO.File]::Create($Out)
            try {
                $buf = New-Object byte[] 65536
                $total = 0
                while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                    $total += $n
                    if ($Max -gt 0 -and $total -gt $Max) { return "$File is larger than $Max bytes" }
                    $fs.Write($buf, 0, $n)
                }
            }
            finally { $fs.Dispose() }
            return ''
        }
        catch { return "request to $hostPart failed" }
        finally { $resp.Close() }
    }

    # sftp: the OpenSSH client in batch mode; the server's host key must
    # already be known. VIGIL_TEST_SSH_CONFIG gives tests their own ssh
    # configuration; the options on the command line take precedence.
    $getSftp = {
        param($S, [string]$File, [string]$Out)
        $sftp = Find-VigilProgram 'sftp'
        if (-not $sftp) { return 'sftp not found' }
        if ("$File$($S.Path)" -match '["\\]') { return 'cannot fetch a path containing " or \ over sftp' }
        $dest = if ($S.User) { "$($S.User)@$($S.Host)" } else { $S.Host }
        [System.IO.File]::WriteAllText((Join-Path $st 'batch'), "get `"$($S.Path.TrimEnd('/'))/$File`" download`n")
        $dl = Join-Path $st 'download'
        if ([System.IO.File]::Exists($dl)) { [System.IO.File]::Delete($dl) }
        $argv = @('-b', 'batch', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', "ConnectTimeout=$($S.Secs)", '-P', $S.Port)
        if ($env:VIGIL_TEST_SSH_CONFIG) { $argv += @('-F', $env:VIGIL_TEST_SSH_CONFIG) }
        $r = Invoke-VigilFetchProcess $sftp ($argv + @('--', $dest)) $S.Secs $st -ErrorToFile
        if ($r.TimedOut) { return "timed out after $($S.Timeout)" }
        if ($r.Code -ne 0 -or -not [System.IO.File]::Exists($dl)) {
            $l = Get-VigilFirstLine $r.Err
            return "sftp failed: $(if ($l) { $l } else { "exit code $($r.Code)" })"
        }
        Move-Item -LiteralPath $dl -Destination $Out -Force
        return ''
    }

    # Downloads a file of an https or sftp source, at most Max bytes if Max
    # is above 0: scripts may be any size, and the source's timeout bounds them.
    # Returns the reason it failed, or ''.
    $download = {
        param($S, [string]$File, [string]$Out, [long]$Max)
        if ([System.IO.File]::Exists($Out)) { [System.IO.File]::Delete($Out) }
        $why = if ($S.Type -ceq 'https') { & $getHttps $S $File $Out $Max } else { & $getSftp $S $File $Out }
        if ($why) { return $why }
        if ($Max -gt 0 -and (New-Object System.IO.FileInfo $Out).Length -gt $Max) { return "$File is larger than $Max bytes" }
        return ''
    }

    # Brings a source up to date, once per run, when it is due: a git or
    # local source, or the configuration file of an https or sftp one.
    # Returns @{ Entry } or @{ Why }.
    $sync = {
        param($S, [string]$File)
        if ($f.Synced.ContainsKey($S.Name)) { return $f.Synced[$S.Name] }
        $ss = & $readState $S.Name
        $result = @{ Entry = $ss.entry }
        if ($ss.identity -cne $S.Identity -or -not $ss.entry -or
            -not [System.IO.Directory]::Exists((Join-Path $cache "$($S.Name)\$($ss.entry)")) -or
            ([long]$ss.checked_epoch + $S.Every) -le $f.Now) {
            # What is thrown here fails this source, with what Windows said,
            # and the fetch goes on to the others: it ended the fetcher, for
            # every source (backlog 86).
            try {
            switch -CaseSensitive ($S.Type) {
                'git' { $r = & $syncGit $S $ss }
                'local' { $r = & $syncLocal $S }
                default {
                    $tmp = Join-Path $st 'config'
                    $why = & $download $S $File $tmp $Script:VigilFetchConfigMax
                    if ($why) { $r = @{ Why = $why } }
                    else {
                        $sha = Get-VigilFileSha $tmp
                        $dest = Join-Path $cache ("$($S.Name)\$sha\" + $File.Replace('/', '\'))
                        [void](New-Item -ItemType Directory -Force -Path ([System.IO.Path]::GetDirectoryName($dest)))
                        Move-Item -LiteralPath $tmp -Destination $dest -Force
                        $r = @{ Entry = $sha; Kind = '' }
                    }
                }
            }
            }
            catch { $r = @{ Why = Get-VigilFirstLine $_.Exception.GetBaseException().Message } }
            $ss.checked_epoch = [string]$f.Now
            if ($r.Why) {
                $ss.failures = [string]([int]$ss.failures + 1)
                $result = @{ Why = $r.Why }
                try { & $writeState $S.Name $ss $r.Why } catch { }
            }
            else {
                if ($r.Kind -ceq 'branch' -and $r.Entry -cne $ss.entry) {
                    & $note "WARN source.$($S.Name): ref '$($S.Ref)' is a branch: its scripts follow it, and hosts may briefly differ (W_SCRIPT_UNPINNED)"
                }
                if ($r.Moved) {
                    & $note "WARN source.$($S.Name): tag '$($S.Ref)' moved from $($r.Entry) to $($r.Moved); still using $($r.Entry); to use the new commit, set ref to it (W_TAG_MOVED)"
                }
                $ss.identity = $S.Identity; $ss.entry = $r.Entry; $ss.kind = $r.Kind; $ss.failures = '0'; $ss.ok_epoch = [string]$f.Now
                $result = @{ Entry = $r.Entry }
                try { & $writeState $S.Name $ss '' }
                catch { $result = @{ Why = "cannot write its state: $(Get-VigilFirstLine $_.Exception.GetBaseException().Message)" } }
            }
        }
        & $next ([long]$ss.checked_epoch + $S.Every)
        $f.Synced[$S.Name] = $result
        return $result
    }

    # The verified copy the active record has of a file with this digest,
    # kept when the source's content no longer matches it.
    $keep = {
        param([string]$Src, [string]$File, [string]$Want)
        if (-not $f.Record) { return $null }
        foreach ($s in $f.Record.Scripts) {
            if ($s.Source -ceq $Src -and $s.File -ceq $File -and $s.Sha -ceq $Want -and
                [System.IO.File]::Exists((Join-Path $cache ("$Src\$($s.Entry)\" + $File.Replace('/', '\'))))) {
                & $note "WARN source.${Src}: $File no longer matches its sha256; the last verified copy stays in use"
                return @{ Entry = $s.Entry; Sha = $Want }
            }
        }
        return $null
    }

    # Why a job's script cannot be run from this path in the cache, or ''.
    # One too far down to be started is refused, with its length and the
    # limit, before it is looked for there: Windows PowerShell does not
    # find a file that far down, and the fetch said "not found" of one that
    # was there, while PowerShell 7 found it and let the fetch through, and
    # every run of the job failed (backlog 85). The length is that of the
    # path as it is written, which is what Windows is given to start; or,
    # where the cache's own path is written with a short name in it
    # (C:\Users\RUNNER~1\...), of the path with that name written out, if
    # that is longer: Windows PowerShell and powershell.exe go by that one.
    $cacheLong = [System.IO.Path]::GetFullPath($cache)
    $tooLong = {
        param([string]$File, [string]$Path)
        $n = [Math]::Max($Path.Length, $cacheLong.Length + $Path.Length - $cache.Length)
        if ($n -le $Script:VigilFetchPathMax) { return '' }
        return "$File cannot be started from the cache: its path there is $n characters long, and on Windows a job's script is started from $($Script:VigilFetchPathMax) at most"
    }

    # One script reference: returns @{ Entry; Sha } or @{ Why }.
    $ref = {
        param($Parsed, [string]$Src, [string]$File, [string]$Want)
        $S = Get-VigilFetchSource $Parsed $Src
        $rel = $File.Replace('/', '\')
        if ($S.Type -ceq 'https' -or $S.Type -ceq 'sftp') {
            # Pinned by digest (6.9): a cached copy that verifies is final.
            $p = Join-Path $cache "$Src\$Want\$rel"
            $why = & $tooLong $File $p
            if ($why) { return @{ Why = $why } }
            if ([System.IO.File]::Exists($p) -and (Get-VigilFileSha $p) -ceq $Want) { return @{ Entry = $Want; Sha = $Want } }
            $tmp = Join-Path $st 'script'
            $why = & $download $S $File $tmp 0
            if ($why) { return @{ Why = $why } }
            if ((Get-VigilFileSha $tmp) -cne $Want) { return @{ Why = "$File does not match its sha256" } }
            [void](New-Item -ItemType Directory -Force -Path ([System.IO.Path]::GetDirectoryName($p)))
            Move-Item -LiteralPath $tmp -Destination $p -Force
            return @{ Entry = $Want; Sha = $Want }
        }
        $r = & $sync $S ''
        if ($r.Why) { return $r }
        $p = Join-Path $cache "$Src\$($r.Entry)\$rel"
        $why = & $tooLong $File $p
        if ($why) { return @{ Why = $why } }
        if (-not [System.IO.File]::Exists($p)) { return @{ Why = "$File not found" } }

        $sha = Get-VigilFileSha $p
        if ($Want -and $sha -cne $Want) {
            $k = & $keep $Src $File $Want
            if ($k) { return $k }
            return @{ Why = "$File does not match its sha256" }
        }
        return @{ Entry = $r.Entry; Sha = $sha }
    }

    # Event tags come from the active configuration, else the local file.
    # The record of a stored configuration that is damaged or gone still
    # names the scripts last verified, and the copy to write again.
    $f.Active = Read-VigilActive -Root $Root -State $state
    $f.Record = if ($f.Active) { $f.Active } else { $Script:VigilActiveDamaged }
    $f.Tags = if ($f.Active) { & $tagsOf (ConvertFrom-VigilConfig -Path $f.Active.Config) } else { & $tagsOf $Ctx.Parsed }

    # Local again (16.5): the configuration names no source any more, and
    # is no pointer file. Nothing is fetched or activated, and what
    # fetching left is cleared away: the activation records, every source
    # with its cache, the entries and stored configurations nothing names.
    # Nothing did that: the fetcher was no longer started, and the last
    # source taken out left its cache and its state for good (backlog 86).
    # Not while a run is in progress, which may be running from the cache:
    # the fetcher comes back in five minutes then, as it does where
    # anything could not be removed. With nothing left, it leaves no time
    # to come back at.
    if (-not (Test-VigilFetchMode -Parsed $Ctx.Parsed)) {
        $left = $false
        if (Test-VigilFetchRunning -State $state) { $left = $true }
        else {
            foreach ($r in @('config.active', 'config.previous')) { try { [System.IO.File]::Delete((Join-Path $state $r)) } catch { $left = $true } }
            if (-not (& $forgetGone $null '')) { $left = $true }
            Remove-VigilFetchGarbage -Root $Root -State $state
        }
        try { Remove-VigilTree $st } catch { }
        if ([System.IO.Directory]::Exists($st)) { $left = $true }
        if ($left) { Write-VigilFetchNext -State $state -F $f }
        else {
            [System.IO.File]::Delete((Join-Path $state 'fetch.next'))
            $f.NextSaid = $true
        }
        return @{ Ok = $true; Reason = '' }
    }

    # The candidate: the configuration from its source (6.8), or the local
    # file.
    $csrc = Get-VigilConfigValue $Ctx.Parsed 'vigil' 'config_source' ''
    $cfile = ''
    $cand = ''
    if ($csrc) {
        $cfile = Get-VigilConfigValue $Ctx.Parsed 'vigil' 'config_file' ''
        $origin = "source.$csrc $cfile"
        $r = & $sync (Get-VigilFetchSource $Ctx.Parsed $csrc) $cfile
        $p = Join-Path $cache ("$csrc\$($r.Entry)\" + $cfile.Replace('/', '\'))
        # Looked for, measured and read by a path taken at any length:
        # nothing is started from this file, so the 259 characters of a
        # script (below) are nothing to it. By a plain path Windows
        # PowerShell said "not found" of one more than 260 characters down
        # in the cache, where PowerShell 7 read it (backlog 86).
        if ($r.Why) { & $failed $csrc $r.Why }
        elseif (-not [System.IO.File]::Exists((ConvertTo-VigilLongPath $p))) { & $failed $csrc "$cfile not found" }
        elseif ((New-Object System.IO.FileInfo (ConvertTo-VigilLongPath $p)).Length -gt $Script:VigilFetchConfigMax) { & $failed $csrc "$cfile is larger than $($Script:VigilFetchConfigMax) bytes" }
        else { $cand = $p }
    }
    else {
        $origin = 'local'
        $cand = $localPath
    }

    $lines = ''
    $body = ''
    $bytes = $null
    if (-not $f.Failed) {
        # The candidate is read once: its digest and the copy kept under
        # that name are then of the same bytes, whatever is saved over the
        # file meanwhile.
        try { $bytes = [System.IO.File]::ReadAllBytes((ConvertTo-VigilLongPath $cand)) } catch { $f.Failed = "cannot read $cand" }
    }
    if (-not $f.Failed) {
        $sha = Get-VigilBytesSha $bytes
        $kept = Join-Path $configs "$sha.config"
        $checked = Join-Path $configs "$sha.checked"
        # A copy already there is checked against its name, never trusted by
        # it: a power cut can leave it empty or cut short (24). One that
        # does not match is written again, and validated again, and so is
        # one the activation record names that is gone.
        $there = [System.IO.File]::Exists($kept)
        $restored = ''
        if (-not $there) { if ($f.Record -and $f.Record.Config -ceq $kept) { $restored = 'missing' } }
        elseif (-not (Test-VigilStoredConfig -Path $kept -Sha $sha)) { $restored = 'damaged (its content did not match its name)' }
        if (-not $there -or $restored) {
            try { Write-VigilFileAtomic -Path $kept -Bytes $bytes } catch { $f.Failed = "cannot write $kept" }
            if ($restored -and -not $f.Failed) {
                try { [System.IO.File]::Delete($checked) } catch { }
                & $note "WARN the stored configuration $kept was $restored; it is written again"
                # When the activation record names it, the record is written
                # again too, with a new time and nothing else changed: a
                # supervisor reads the record again when it changes, and so
                # loads the copy now restored, whatever becomes of this
                # fetch. Never the time it holds: the record must change.
                if ($f.Record -and $f.Record.Config -ceq $kept) {
                    try {
                        $activePath = Join-Path $state 'config.active'
                        $record = [System.IO.File]::ReadAllLines($activePath)
                        $epoch = $f.Now
                        if ($record -ccontains "activated_epoch = $epoch") { $epoch++ }
                        $old = (@($record | Where-Object { -not $_.StartsWith('activated_epoch') }) -join "`n") + "`n"
                        Write-VigilFileAtomic -Path $activePath -Text "${old}activated_epoch = $epoch`n"
                        & $note "the activation record of revision $($f.Record.Revision) is written again, for the supervisor to load the restored configuration"
                    }
                    catch { }
                }
            }
        }
    }
    if (-not $f.Failed) {
        $parsed = ConvertFrom-VigilConfig -Path $kept
        # Validating takes Windows PowerShell seconds of CPU in a fresh process,
        # and every check is one, though the file is nearly always the one it
        # checked last time (backlog 71). A file that passed is recorded
        # beside its copy, with the jobs found invalid, and the same file is
        # not validated again by the same Vigil: any change to Vigil's scripts,
        # or to where the file came from, and it is.
        $stamp = "validator = $(Get-VigilValidatorStamp) from_source = $([int][bool]$csrc)"
        $records = $null
        try {
            if ([System.IO.File]::Exists($checked)) {
                $t = [System.IO.File]::ReadAllLines($checked)
                if ($t.Count -ge 1 -and $t[0] -ceq $stamp) {
                    $records = New-Object 'System.Collections.Generic.List[object]'
                    foreach ($l in $t) {
                        if ($l -cmatch '^invalid = ([a-z0-9_]+)$') { $records.Add([pscustomobject]@{ Kind = 'INVALID'; Job = $Matches[1]; Line = 0; Code = ''; Message = '' }) }
                    }
                }
            }
        }
        catch { $records = $null }
        if ($null -eq $records) {
            $records = Test-VigilConfig -Parsed $parsed
            # Where configuration comes from, and where state is kept, are
            # decided on the host (6.8).
            if ($csrc) {
                foreach ($e in $parsed.Entries) {
                    if ($e.Section -ceq 'vigil' -and @('config_source', 'config_file', 'state_dir') -ccontains $e.Key) {
                        $records.Add([pscustomobject]@{ Kind = 'ERROR'; Job = ''; Line = $e.Line; Code = 'E_NOT_FROM_SOURCE'
                                Message = "'$($e.Key)' cannot be set by a fetched configuration; it is set on the host" })
                    }
                }
            }
            if ($parsed.Errors.Count -eq 0 -and @($records | Where-Object { $_.Kind -ceq 'ERROR' }).Count -eq 0) {
                $inv = @($records | Where-Object { $_.Kind -ceq 'INVALID' } | ForEach-Object { $_.Job } | Sort-Object -Unique)
                $text = "$stamp`n" + (($inv | ForEach-Object { "invalid = $_`n" }) -join '')
                try { Write-VigilFileAtomic -Path $checked -Text $text } catch { }
            }
        }
        if ($parsed.Errors.Count -gt 0 -or @($records | Where-Object { $_.Kind -ceq 'ERROR' }).Count -gt 0) {
            foreach ($l in (Format-VigilConfigReport -Parsed $parsed -Records $records).Split("`n")) { if ($l) { & $note "  $l" } }
            if ($csrc) { & $failed $csrc "$cfile has errors" } else { $f.Failed = 'the configuration has errors' }
        }
    }

    if (-not $f.Failed) {
        # Every valid job's script, disabled jobs included (16.5), once each.
        $refs = New-Object 'System.Collections.Generic.List[object]'
        foreach ($sec in $parsed.Sections) {
            if (-not $sec.Name.StartsWith('job.', [System.StringComparison]::Ordinal)) { continue }
            $id = $sec.Name.Substring(4)
            if (@($records | Where-Object { $_.Kind -ceq 'INVALID' -and $_.Job -ceq $id }).Count -gt 0) { continue }
            $src = Get-VigilConfigValue $parsed $sec.Name 'source' ''
            if (-not $src) { continue }
            $file = Get-VigilConfigValue $parsed $sec.Name 'file' ''
            $want = (Get-VigilConfigValue $parsed $sec.Name 'sha256' '').ToLowerInvariant()
            if (@($refs | Where-Object { $_.Src -ceq $src -and $_.File -ceq $file -and $_.Want -ceq $want }).Count -gt 0) { continue }
            $refs.Add(@{ Src = $src; File = $file; Want = $want })
        }
        $lines = "config $sha`n"
        foreach ($x in $refs) {
            # A cached script that cannot be read, for one, fails its source
            # (backlog 86).
            try { $r = & $ref $parsed $x.Src $x.File $x.Want }
            catch { $r = @{ Why = "$($x.File): $(Get-VigilFirstLine $_.Exception.GetBaseException().Message)" } }
            if ($r.Why) { & $failed $x.Src $r.Why; continue }
            $body += "script         = $($x.Src) $($r.Entry) $($r.Sha) $($x.File)`n"
            $lines += "script $($x.Src) $($x.File) $($r.Sha)`n"
        }
        # A source no job uses any more is still checked for the next
        # candidate.
        foreach ($sec in $parsed.Sections) {
            if ($sec.Name.StartsWith('source.', [System.StringComparison]::Ordinal)) {
                & $next ($f.Now + (Get-VigilFetchSource $parsed $sec.Name.Substring(7)).Every)
            }
        }
    }

    if (-not $f.Failed) {
        # The revision: the configuration and every script, by digest.
        $revision = (Get-VigilTextSha $lines).Substring(0, 12)
        $body = "[active]`nschema_version = 1`nrevision       = $revision`nconfig         = $sha`norigin         = $origin`n$body"
        $activePath = Join-Path $state 'config.active'
        $old = ''
        if ([System.IO.File]::Exists($activePath)) {
            $old = (@([System.IO.File]::ReadAllLines($activePath) | Where-Object { -not $_.StartsWith('activated_epoch') }) -join "`n") + "`n"
        }
        if ($old -cne $body) {
            if ([System.IO.File]::Exists($activePath)) { [System.IO.File]::Copy($activePath, (Join-Path $state 'config.previous'), $true) }
            Write-VigilFileAtomic -Path $activePath -Text "${body}activated_epoch = $($f.Now)`n"
            & $note "configuration revision $revision activated ($origin)"
            $f.Events.Add("$($f.Now) vigil.config.activated 1 count $($f.Tags) revision=$revision")
        }
        # Sources no longer named are forgotten, with their cache.
        [void](& $forgetGone $parsed $csrc)
        Remove-VigilFetchGarbage -Root $Root -State $state
    }

    # When to come back: the earliest next check of any source used.
    Write-VigilFetchNext -State $state -F $f
    if ($f.Events.Count -gt 0) {
        $in = Join-Path $Ctx.Spool 'incoming'
        [void](New-Item -ItemType Directory -Force -Path $in)
        $own = Get-VigilOwnEventsPath -Dir $in -Epoch $f.Now -Name 'vigil_fetch'
        Write-VigilFileAtomic -Path $own -Text (Get-VigilOwnEventsText -Path $own -Epoch $f.Now -Events $f.Events)
    }
    # Staging goes as it came; what cannot be removed of it is left for the
    # next fetch, and does not fail this one (backlog 86).
    try { Remove-VigilTree $st } catch { }
    if ($f.Failed) { return @{ Ok = $false; Reason = $f.Failed } }
    return @{ Ok = $true; Reason = '' }
}

# Whether a run is in progress: a token or a launch record other than the
# fetcher's own and the sender's. Nothing a run may be using is removed
# meanwhile (16.5).
function Test-VigilFetchRunning {
    param([string]$State)
    $locks = Join-Path $State 'locks'
    if ([System.IO.Directory]::Exists($locks)) {
        foreach ($l in [System.IO.Directory]::GetFiles($locks)) {
            $n = [System.IO.Path]::GetFileName($l)
            if ($n -cnotmatch '\.(token|launch)$' -or $n -cmatch '^vigil_(fetch|sender)\.') { continue }
            # A token with its mark beside it is a concluded run's, held by
            # a program its job left running (4.3): no run. On Linux and
            # macOS such a token is deleted, and nothing waits for the
            # program there either (backlog 85).
            if ($n.EndsWith('.token', [System.StringComparison]::Ordinal) -and [System.IO.File]::Exists(($l -replace '\.token$', '.resolved'))) { continue }
            return $true
        }
    }
    return $false
}

# Removes cache entries named by neither the active nor the previous record
# nor a source's current state, unless a run is in progress (16.5).
function Remove-VigilFetchGarbage {
    param([string]$Root, [string]$State)
    if (Test-VigilFetchRunning -State $State) { return }
    $keep = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($p in @((Join-Path $State 'config.active'), (Join-Path $State 'config.previous'))) {
        if (-not [System.IO.File]::Exists($p)) { continue }
        foreach ($l in [System.IO.File]::ReadAllLines($p)) {
            if ($l -cmatch '^config += (.*)$') { [void]$keep.Add("configs\$($Matches[1]).config") }
            elseif ($l -cmatch '^script += (\S+) (\S+) ') { [void]$keep.Add("$($Matches[1])\$($Matches[2])") }
        }
    }
    $sources = Join-Path $State 'sources'
    if ([System.IO.Directory]::Exists($sources)) {
        foreach ($p in [System.IO.Directory]::GetFiles($sources, '*.state')) {
            foreach ($l in [System.IO.File]::ReadAllLines($p)) {
                if ($l -cmatch '^entry += (\S+)$') { [void]$keep.Add("$([System.IO.Path]::GetFileNameWithoutExtension($p))\$($Matches[1])") }
            }
        }
    }
    $cache = Join-Path $Root 'cache'
    if ([System.IO.Directory]::Exists($cache)) {
        foreach ($s in [System.IO.Directory]::GetDirectories($cache)) {
            $name = [System.IO.Path]::GetFileName($s)
            if ($name -ceq 'staging') { continue }
            foreach ($d in [System.IO.Directory]::GetFileSystemEntries($s)) {
                $e = [System.IO.Path]::GetFileName($d)
                if ($e -ceq 'repo.git' -or $keep.Contains("$name\$e")) { continue }
                # An entry is taken out of the cache whole, or left whole for
                # a later fetch (backlog 86).
                try { if ([System.IO.Directory]::Exists($d)) { Remove-VigilCacheDir $d (Join-Path $cache 'staging') } else { [System.IO.File]::Delete($d) } } catch { }
            }
        }
    }
    $configs = Join-Path $State 'configs'
    if ([System.IO.Directory]::Exists($configs)) {
        foreach ($c in [System.IO.Directory]::GetFiles($configs, '*.config')) {
            if (-not $keep.Contains("configs\$([System.IO.Path]::GetFileName($c))")) { try { [System.IO.File]::Delete($c) } catch { } }
        }
        # A record of a validation goes with its configuration.
        foreach ($c in [System.IO.Directory]::GetFiles($configs, '*.checked')) {
            if (-not [System.IO.File]::Exists($c.Substring(0, $c.Length - 8) + '.config')) { try { [System.IO.File]::Delete($c) } catch { } }
        }
    }
}
