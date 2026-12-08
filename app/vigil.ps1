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
    vigil - the Vigil command on Windows (SPECIFICATION.md 18.5).
.DESCRIPTION
    vigil [-Root <dir>] run <job>
        Runs one job once now, in the foreground, for testing. Exits 0
        succeeded, 1 warning, 2 failed, 3 unknown, 4 not run.
    vigil [-Root <dir>] resolve <job>
        Confirms that the uncertain run holding <job> is over (11.4). Never
        kills anything; the supervisor concludes the run at its next tick.
    vigil [-Root <dir>] precheck [<job>]
        Pre-flight checks (16.4), changing nothing: the configuration's
        problems, then everything runs need. With a job, also its effective
        settings (6.6). Exits 0 when nothing failed, 1 otherwise.
    vigil [-Root <dir>] doctor
        How well Vigil runs here (16.7), changing nothing: what its runs cost,
        how fast a shell starts, who besides their owners can change what it
        runs and, on Windows, .NET's native images, Defender and PowerShell's
        logging policies. Exits 1 on any WARN.
    vigil [-Root <dir>] doctor --fix [--yes]
        Fixes what doctor knows to be safe to fix (16.7): today, builds the
        native images .NET has queued (ngen.exe executeQueuedItems), from an
        elevated prompt, after asking (--yes does not ask). Minutes at full
        CPU. Exits 0 when there was nothing to fix or every ngen.exe ran and
        exited 0, 1 otherwise.
    vigil [-Root <dir>] config
        Edits the configuration as crontab -e does (16.6): a copy opens in
        %VISUAL%, %EDITOR% or Notepad, and is saved only when it has no
        ERROR or INVALID line. Exits 0 saved or unchanged, 1 not saved.
    vigil [-Root <dir>] secret set <NAME> [--stdin] | secret list | secret delete <NAME>
        Vigil's own secret store (6.5.2), encrypted with DPAPI. set prompts
        without echo, or reads the value from stdin; list never shows values.
    vigil [-Root <dir>] service install [--user | --system] [--host powershell | pwsh] [--no-start]
        Registers the supervisor (18.1) after the pre-flight checks pass, and
        starts it: an NSSM service running as LocalSystem (--system, needs an
        elevated prompt), or a per-user Run entry (--user). The default mode
        is system when elevated, user otherwise. --host picks Windows
        PowerShell 5.1 (the default) or PowerShell 7 for the supervisor and
        its workers.
    vigil [-Root <dir>] service remove
        Unregisters it. Running workers continue.
    vigil [-Root <dir>] start | stop | restart
        Service control. Stopping leaves running workers alone (18.3).
    vigil [-Root <dir>] status [--watch]
        The service's state, then jobs.log. --watch prints it again every
        2 seconds until Ctrl+C.
    vigil [-Root <dir>] pack list [--available] | search [<word>...] | info <name>
    vigil [-Root <dir>] pack install <name>[@<version>]... [--from <folder>] | remove [--disable] <name>...
    vigil [-Root <dir>] pack enable <what> | disable <what> | update [--check] [<name>...]
    vigil [-Root <dir>] pack download <name>[@<version>]... [--os linux|macos|windows] --to <folder>
    vigil [-Root <dir>] pack verify [<name>...] [--from <folder>]
    vigil [-Root <dir>] pack config <name>[@<version>] [--os linux|macos|windows]
        The packs of scripts and jobs (18.10), from the pack repository:
        search it, install a pack, then enable its jobs. What is a pack or a
        pack_job. download writes packs for a machine offline, which installs
        them --from the folder. verify checks the packs installed here, file by
        file, against their release; install of the version here puts back
        what differs. config prints a pack's jobs, for a configuration that
        comes from a source, which Vigil never edits.
    vigil [-Root <dir>] init [empty] [--instance <name>] [--backend file,datadog,otel] [--no-pack]
        Writes a starting configuration (19): runners for the PowerShell
        hosts found here, the backends, and the base pack's jobs; empty for
        runners only, with no backend and no pack. Asks for what is not
        given when run at a console. Never
        overwrites a configuration, never asks for a secret value.
    vigil [-Root <dir>] uninstall [--yes] [--keep-config]
        Removes Vigil (18.8): the service, the running workers proven to be
        Vigil's, the root (or all but config, scripts and packs) and the PATH
        entries. Lists what it will remove and asks first, unless --yes.
    vigil [-Root <dir>] version [--supervisor]
        The installed version; with --supervisor, the version the running
        supervisor is on (exit 1 when none is running).
    vigil [-Root <dir>] about
        What Vigil is, who made it and where it runs.
    vigil [-Root <dir>] self update [--check] [--version <version>]
        Upgrades this install to the latest release, or the one given (18.7).
        --check only says whether there is a newer one.
    vigil [-Root <dir>] supervise [--once]
        The supervisor (4.1): ticks until stopped, or once with --once.
        Running workers are never stopped with it.
    vigil [-Root <dir>] worker <job> --run-id <run id> [--state-dir <dir>]
        Internal: the worker the supervisor starts for a launched run.

    The install root is -Root, else $env:VIGIL_ROOT, else the root a package
    names in app\PACKAGED, else the folder that contains this app folder.
#>

param(
    [string]$Root,
    [Parameter(Position = 0)][string]$Command,
    [Parameter(Position = 1)][string]$Job,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$Rest
)

$app = Split-Path -Parent $MyInvocation.MyCommand.Path

# Windows PowerShell started by something PowerShell 7 started (a terminal,
# an editor, Git Bash) inherits PowerShell 7's module folders ahead of its
# own, then loads PowerShell 7's Microsoft.PowerShell.Security, which it
# cannot: every secret and every ACL would fail (backlog 62). PowerShell 7
# drops those folders when it starts Windows PowerShell itself; so does
# Vigil, for itself and every process it starts.
if ($PSVersionTable.PSEdition -ne 'Core' -and $env:PSModulePath) {
    $env:PSModulePath = @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -notmatch '\\PowerShell\\(\d[^\\]*\\)?Modules\\?$' }) -join ';'
}

$libs =@('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Recovery', 'Prom', 'Secrets', 'Stores', 'Worker', 'Backends', 'Sender', 'Fetch', 'Logs', 'Format', 'Supervisor', 'Precheck', 'Service', 'Init', 'SelfUpdate', 'Pack', 'ConfigEdit', 'Doctor')
# A worker started by the supervisor loads only the libraries its kind of run
# can use: each one costs a fresh process time to read and scan, and every
# run is a fresh process. '*' is any job; the rest are Vigil's own workers.
# tests\Test-WorkerLibraries.ps1 checks these lists against the code.
$workerLibs = @{
    '*'          = @('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Secrets', 'Stores', 'Worker', 'Fetch')
    vigil_sender = @('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Prom', 'Secrets', 'Stores', 'Worker', 'Backends', 'Sender', 'Fetch')
    vigil_fetch  = @('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Secrets', 'Stores', 'Worker', 'Fetch', 'Precheck')
    vigil_logs   = @('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Secrets', 'Stores', 'Worker', 'Backends', 'Fetch', 'Logs')
    vigil_update = @('Config', 'Validate', 'Effective', 'Command', 'Schedule', 'Outcome', 'Metrics', 'Events', 'Secrets', 'Stores', 'Worker', 'Fetch', 'SelfUpdate')
}
# A command loads only the libraries it can use too (backlog 65): with an
# antivirus that scans every script as it loads (AMSI), loading all of them
# took 7.5 seconds a command. The same test checks these; a command not
# here loads them all.
$commandLibs = @{
    'about'          = @('Command', 'Config', 'Fetch', 'SelfUpdate', 'Worker')
    'config'         = @('Config', 'ConfigEdit', 'Precheck', 'Schedule', 'SelfUpdate', 'Validate', 'Worker')
    'doctor'         = @('Command', 'Config', 'Doctor', 'Effective', 'Fetch', 'SelfUpdate', 'Worker')
    'format-migrate' = @('Config', 'Format', 'SelfUpdate', 'Worker')
    'init'           = @('Config', 'Init', 'Pack', 'Schedule', 'SelfUpdate', 'Validate', 'Worker')
    'pack'           = @('Command', 'Config', 'Fetch', 'Pack', 'Schedule', 'Secrets', 'SelfUpdate', 'Stores', 'Validate', 'Worker')
    'precheck'       = @('Command', 'Config', 'Doctor', 'Effective', 'Fetch', 'Format', 'Precheck', 'Schedule', 'Secrets', 'SelfUpdate', 'Stores', 'Validate', 'Worker')
    'resolve'        = @('Config', 'Fetch', 'Schedule', 'SelfUpdate', 'Supervisor', 'Validate', 'Worker')
    'restart'        = @('Command', 'Config', 'Fetch', 'Schedule', 'SelfUpdate', 'Service', 'Validate', 'Worker')
    'run'            = @('Backends', 'Command', 'Config', 'Effective', 'Events', 'Fetch', 'Logs', 'Metrics', 'Outcome', 'Precheck', 'Prom', 'Schedule', 'Secrets', 'SelfUpdate', 'Sender', 'Stores', 'Validate', 'Worker')
    'secret'         = @('Config', 'Secrets', 'SelfUpdate')
    'self'           = @('Command', 'Config', 'Fetch', 'Secrets', 'SelfUpdate', 'Service', 'Stores', 'Worker')
    'service'        = @('Command', 'Config', 'Doctor', 'Effective', 'Fetch', 'Format', 'Precheck', 'Schedule', 'Secrets', 'SelfUpdate', 'Service', 'Stores', 'Validate', 'Worker')
    'start'          = @('Command', 'Config', 'Fetch', 'Schedule', 'SelfUpdate', 'Service', 'Validate', 'Worker')
    'status'         = @('Command', 'Config', 'Doctor', 'Fetch', 'Schedule', 'SelfUpdate', 'Service', 'Validate', 'Worker')
    'stop'           = @('Command', 'Config', 'Fetch', 'Schedule', 'SelfUpdate', 'Service', 'Validate', 'Worker')
    'supervise'      = @('Command', 'Config', 'Doctor', 'Effective', 'Fetch', 'Format', 'Logs', 'Precheck', 'Recovery', 'Schedule', 'SelfUpdate', 'Supervisor', 'Validate', 'Worker')
    'uninstall'      = @('Command', 'Config', 'Fetch', 'Schedule', 'SelfUpdate', 'Service', 'Supervisor', 'Validate', 'Worker')
    'version'        = @('Command', 'Config', 'SelfUpdate', 'Worker')
}
$worker = $Command -ceq 'worker' -and $Root
if ($worker) { $libs = if ($workerLibs.ContainsKey($Job)) { $workerLibs[$Job] } else { $workerLibs['*'] } }
# In the order above: a list says which, not in what order.
elseif ($Command -and $commandLibs.ContainsKey($Command)) { $want = $commandLibs[$Command]; $libs = @($libs | Where-Object { $want -contains $_ }) }
foreach ($lib in $libs) {
    . (Join-Path $app "lib\windows\$lib.ps1")
}

# The root (18.6): -Root, else VIGIL_ROOT, else a package's, else the folder
# above app\. Only a package's may not exist yet: vigil init makes it. A
# worker is always given its root.
$packaged = if ($worker) { $null } else { Get-VigilPackaged -App $app }
if (-not $Root -and -not $env:VIGIL_ROOT -and $packaged -and $packaged.Root) {
    $Root = [System.IO.Path]::GetFullPath($packaged.Root)
}
else {
    if (-not $Root) { $Root = if ($env:VIGIL_ROOT) { $env:VIGIL_ROOT } else { Split-Path -Parent $app } }
    $Root = (Resolve-Path -LiteralPath $Root).ProviderPath
}

function Exit-Usage {
    [Console]::Error.WriteLine("usage: vigil [-Root <dir>] run <job> | resolve <job> | precheck [<job>] | doctor [--fix [--yes]] | config | supervise [--once]`n       vigil [-Root <dir>] secret set <NAME> [--stdin] | secret list | secret delete <NAME>`n       vigil [-Root <dir>] service install [--user | --system] [--host powershell | pwsh] [--no-start] | service remove`n       vigil [-Root <dir>] start | stop | restart | status [--watch]`n       vigil [-Root <dir>] init [empty] [--instance <name>] [--backend <list>] [--no-pack] | uninstall [--yes] [--keep-config]`n       vigil [-Root <dir>] pack list [--available] | search [<word>...] | info <name> | update [--check] [<name>...]`n       vigil [-Root <dir>] pack install <name>[@<version>]... [--from <folder>] | remove [--disable] <name>...`n       vigil [-Root <dir>] pack enable <what> | disable <what> | verify [<name>...] [--from <folder>]`n       vigil [-Root <dir>] pack download <name>[@<version>]... [--os linux|macos|windows] --to <folder>`n       vigil [-Root <dir>] pack config <name>[@<version>] [--os linux|macos|windows]`n       vigil [-Root <dir>] version | about | self update [--check] [--version <version>]")
    exit 64
}

switch ($Command) {
    'run' {
        if (-not $Job -or $Rest) { Exit-Usage }
        # Core: vigil run is one of the two launchers of 8, modelled in
        # verification/vigil-lean/Vigil/Launch.lean (CONTRIBUTING.md, "The
        # core"), with its second look after giving way.
        # Refuse while any run of the job may be in progress.
        $ctx = Get-VigilWorkerContext -Root $Root -Job $Job
        $locks = if ($ctx.Error) { Join-Path $Root 'state\locks' } else { Join-Path $ctx.State 'locks' }
        if (Test-Path -LiteralPath $locks) {
            # A token with its mark beside it is a concluded run's, still held
            # by a program that run's job left running, or by a worker vigil
            # resolve overtook (11.4): not a run in progress.
            $busy = Get-ChildItem -LiteralPath $locks -File | Where-Object {
                $_.Name.StartsWith("$Job.", [System.StringComparison]::Ordinal) -and ($_.Name.EndsWith('.launch') -or
                    ($_.Name.EndsWith('.token') -and -not [System.IO.File]::Exists(($_.FullName -replace '\.token$', '.resolved'))))
            } | Select-Object -First 1
            if ($busy) {
                [Console]::Error.WriteLine("vigil: a run of $Job may be in progress ($($busy.FullName)); not starting")
                exit 4
            }
        }
        $l = New-VigilLaunch -Root $Root -Job $Job
        if ($l -and $l.GaveWay) {
            # Another launcher, the supervisor or another vigil run, wrote
            # its launch record at the same moment, and this one gave way
            # (8). If the other gave way too, nothing is starting: so it is
            # looked at once more, after a wait whose length is this
            # process's own, and two that gave way to each other do not
            # look again at the same moment.
            Start-Sleep -Milliseconds (1000 + 100 * ($PID % 10))
            if (Test-VigilLaunchAlone -StateDir $ctx.State -Job $Job -RunId '') {
                $l = New-VigilLaunch -Root $Root -Job $Job
            }
            if ($l -and $l.GaveWay) {
                [Console]::Error.WriteLine("vigil: another run of $Job is being started at this moment; not starting")
                exit 4
            }
        }
        if (-not $l) { exit 4 }
        $rid = $l.RunId
        $r = Invoke-VigilWorker -Root $Root -Job $Job -RunId $rid
        if ($r.Code -le 3) {
            if ($r.Reason) { Write-Output "${Job}: $($r.Outcome) ($($r.Reason)) in $($r.Duration)s, run $rid" }
            else { Write-Output "${Job}: $($r.Outcome) in $($r.Duration)s, run $rid" }
        }
        exit $r.Code
    }
    'resolve' {
        if (-not $Job -or $Rest) { Exit-Usage }
        $ctx = Get-VigilWorkerContext -Root $Root -Job $Job
        if ($ctx.Error) { [Console]::Error.WriteLine("vigil: $($ctx.Error)"); exit 1 }
        $rec = Read-VigilRecoveryRecord $ctx.State $Job
        if (-not $rec.RunId) { [Console]::Error.WriteLine("vigil: $Job is not held: there is no uncertain run to resolve"); exit 1 }
        $who = $env:USERNAME
        $at = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        # A file of its own, so the supervisor rewriting the record cannot
        # lose it (11.4). Nothing is killed.
        Write-VigilFileAtomic -Path (Join-Path $ctx.State "recovery\$Job.resolved") -Text "[resolved]`nresolved_by = $who`nresolved_at = $at`n"
        Write-Output "${Job}: run $($rec.RunId) marked as over by $who; the supervisor concludes it and releases the job at its next tick"
        exit 0
    }
    'precheck' {
        if ($Rest) { Exit-Usage }
        $r = Invoke-VigilPrecheck -Root $Root -Job $Job
        foreach ($l in $r.Lines) { Write-Output $l }
        Show-VigilUpdateNotice -Root $Root -App $app
        exit $r.Code
    }
    'doctor' {
        # PowerShell binds "--fix" and "--yes" to the remaining arguments.
        $flags = @(@($Job) + @($Rest) | Where-Object { $_ })
        if ($flags.Count -gt 0) {
            if ($flags[0] -cne '--fix' -or $flags.Count -gt 2 -or ($flags.Count -eq 2 -and $flags[1] -cne '--yes')) { Exit-Usage }
            exit (Invoke-VigilDoctorFix -Yes:($flags.Count -eq 2))
        }
        $r = Invoke-VigilDoctor -Root $Root
        foreach ($l in $r.Lines) { Write-Output $l }
        exit $r.Code
    }
    'config' {
        if ($Job -or $Rest) { Exit-Usage }
        exit (Invoke-VigilConfigEdit -Root $Root)
    }
    'secret' {
        # Vigil's own secret store (6.5.2). Values are read from the console
        # without echo, or from stdin with --stdin; never from arguments.
        # PowerShell binds the subcommand to Job and the rest to Rest.
        $argv = @($Rest | Where-Object { $null -ne $_ })
        if ($Job -ceq 'set' -and ($argv.Count -eq 1 -or ($argv.Count -eq 2 -and $argv[1] -ceq '--stdin'))) {
            $name = $argv[0]
            if ($argv.Count -eq 2) {
                $text = Remove-VigilTrailingNewline ([Console]::In.ReadToEnd())
                $value = New-Object System.Security.SecureString
                foreach ($c in $text.ToCharArray()) { $value.AppendChar($c) }
                $text = $null
            }
            else {
                if ([Console]::IsInputRedirected) { [Console]::Error.WriteLine('vigil: not a console; use --stdin'); exit 64 }
                $value = Read-Host -AsSecureString -Prompt "Value for $name (not echoed)"
            }
            # An empty value is a pipe that failed or a key pressed too soon,
            # never a secret: storing it would replace a good one with
            # nothing, and every job using it would fail from then on.
            if ($value.Length -eq 0) { [Console]::Error.WriteLine("vigil: the value for $name is empty: nothing was stored"); exit 1 }
            try { Set-VigilSecret -Root $Root -Name $name -Value $value }
            catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
            Write-Output "$name set; runs started from now on use it"
            exit 0
        }
        if ($Job -ceq 'list' -and $argv.Count -eq 0) {
            try { Get-VigilSecretList -Root $Root }
            catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
            exit 0
        }
        if ($Job -ceq 'delete' -and $argv.Count -eq 1) {
            try { Remove-VigilSecret -Root $Root -Name $argv[0] }
            catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
            exit 0
        }
        Exit-Usage
    }
    'service' {
        $argv = @($Rest | Where-Object { $null -ne $_ })
        try {
            if ($Job -ceq 'install') {
                $mode = ''
                $hostName = 'powershell'
                $start = $true
                for ($i = 0; $i -lt $argv.Count; $i++) {
                    switch -CaseSensitive ($argv[$i]) {
                        '--user' { $mode = 'user' }
                        '--system' { $mode = 'system' }
                        '--no-start' { $start = $false }
                        '--host' {
                            if ($i + 1 -ge $argv.Count) { Exit-Usage }
                            $i++
                            $hostName = $argv[$i]
                        }
                        default { Exit-Usage }
                    }
                }
                Install-VigilService -Root $Root -App $app -Mode $mode -HostName $hostName -Start $start
                exit 0
            }
            if ($Job -ceq 'remove' -and $argv.Count -eq 0) { Remove-VigilService -Root $Root; exit 0 }
        }
        catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
        Exit-Usage
    }
    { $_ -ceq 'start' -or $_ -ceq 'stop' -or $_ -ceq 'restart' } {
        if ($Job -or $Rest) { Exit-Usage }
        try { Invoke-VigilServiceControl -Root $Root -Action $Command }
        catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
        exit 0
    }
    'init' {
        # PowerShell binds the first flag to Job and the rest to Rest.
        $argv = @(@($Job) + @($Rest) | Where-Object { $_ })
        $instance = ''
        $backends = ''
        $pack = 'base'
        $empty = $false
        $secrets = New-Object System.Collections.Generic.List[string]
        $refs = @{}
        if ($argv.Count -gt 0 -and $argv[0] -ceq 'empty') {
            $empty = $true
            $pack = ''
            $argv = @($argv | Select-Object -Skip 1)
        }
        for ($i = 0; $i -lt $argv.Count; $i++) {
            switch -CaseSensitive ($argv[$i]) {
                { $_ -ceq '--instance' -or $_ -ceq '--backend' } {
                    if ($i + 1 -ge $argv.Count) { Exit-Usage }
                    if ($argv[$i] -ceq '--instance') { $instance = $argv[$i + 1] } else { $backends = $argv[$i + 1] }
                    $i++
                }
                '--no-pack' { $pack = '' }
                default { Exit-Usage }
            }
        }
        # Defaults: the computer name, and the file backend.
        $hostName = ($env:COMPUTERNAME -replace '[^A-Za-z0-9_.-]', '-').ToLowerInvariant()
        $asked = $false
        if (-not [Console]::IsInputRedirected -and -not $instance) { $instance = Read-Host -Prompt "Instance name [$hostName]"; $asked = $true }
        if (-not [Console]::IsInputRedirected -and -not $backends -and -not $empty) {
            $backends = Read-Host -Prompt 'Backends, comma-separated: file, datadog, otel [file]'
            $asked = $true
            # The credential: a name is asked for, and a secret's value only by
            # vigil secret set, which does not show it.
            foreach ($b in @($backends.Replace(' ', '').Split(',') | Where-Object { $_ -ceq 'datadog' -or $_ -ceq 'otel' })) {
                $name = if ($b -ceq 'datadog') { 'DATADOG_API_KEY' } else { 'OTEL_API_KEY' }
                $how = Read-Host -Prompt "Credential for ${b}: (e)nvironment variable, (s)ecret store$(if ($b -ceq 'otel') { ', (n)one' }) [e]"
                if ($how -cmatch '^[sS]') {
                    $given = Read-Host -Prompt "Secret name [$name]"
                    if ($given) { $name = $given }
                    $refs[$b] = "secret:$name"
                    $secrets.Add($name)
                }
                elseif ($how -cmatch '^[nN]') {
                    if ($b -cne 'otel') { [Console]::Error.WriteLine('vigil: datadog needs a credential'); exit 1 }
                    $refs[$b] = 'none'
                }
                else {
                    $given = Read-Host -Prompt "Environment variable [$name]"
                    if ($given) { $name = $given }
                    $refs[$b] = "env:$name"
                }
            }
        }
        if (-not $instance) { $instance = $hostName }
        if (-not $backends -and -not $empty) { $backends = 'file' }
        if ($asked) { Write-Output '' }
        try { Invoke-VigilInit -Root $Root -Instance $instance -Backends @($backends.Replace(' ', '').Split(',') | Where-Object { $_ }) -Refs $refs }
        catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
        if ((Copy-VigilPackSeed -Root $Root -App $app) -ne 0) { exit 1 }
        foreach ($n in $secrets) {
            Write-Output "The value of $n, which is not shown:"
            & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $app 'vigil.ps1') -Root $Root secret set $n
            if ($LASTEXITCODE -ne 0) { Write-Output "not stored: run vigil secret set $n" }
        }
        if ($pack -and [System.IO.File]::Exists((Join-Path $Root "packs\$pack\pack.config"))) {
            $code = 0
            Enable-VigilPack -Root $Root -What $pack | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
            if ($code -ne 0) { exit 1 }
        }
        # A package's install says how to start Vigil itself (18.6): one
        # that registers its own service refuses vigil service install, and
        # Scoop, which runs none, prints the --user command.
        if (-not $packaged) {
            Write-Output ''
            Write-Output 'Next: vigil precheck, then vigil service install'
        }
        exit 0
    }
    'uninstall' {
        $argv = @(@($Job) + @($Rest) | Where-Object { $_ })
        $yes = $false
        $keep = $false
        foreach ($a in $argv) {
            if ($a -ceq '--yes') { $yes = $true } elseif ($a -ceq '--keep-config') { $keep = $true } else { Exit-Usage }
        }
        if ($packaged) {
            [Console]::Error.WriteLine("vigil: Vigil was installed by $($packaged.Manager): remove it with that, which stops the service and keeps $Root")
            exit 1
        }
        $code = 1
        try { Invoke-VigilUninstall -Root $Root -App $app -Yes $yes -Keep $keep | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } } }
        catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
        exit $code
    }
    'status' {
        # PowerShell binds "--watch" to the remaining arguments.
        $flags = @(@($Job) + @($Rest) | Where-Object { $_ })
        if ($flags.Count -eq 1 -and $flags[0] -ceq '--watch') {
            try { Watch-VigilServiceStatus -Root $Root }
            catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
            exit 0
        }
        if ($Job -or $Rest) { Exit-Usage }
        try { Get-VigilServiceStatus -Root $Root }
        catch { [Console]::Error.WriteLine("vigil: $($_.Exception.Message)"); exit 1 }
        # Every run starts a Windows PowerShell; without .NET's native
        # images each start compiles .NET itself (16.7). Once, not with
        # --watch: under PowerShell 7 the check starts one.
        $ni = Test-VigilNativeImages
        if (-not $ni.Ok) { [Console]::Error.WriteLine("warning: $($ni.Text)") }
        Show-VigilUpdateNotice -Root $Root -App $app
        exit 0
    }
    'version' {
        # PowerShell binds "--supervisor" to the remaining arguments.
        $flags = @(@($Job) + @($Rest) | Where-Object { $_ })
        if ($flags.Count -eq 1 -and $flags[0] -ceq '--supervisor') {
            $running = Get-VigilSupervisorVersion -Root $Root
            if (-not $running) { exit 1 }
            $running
            exit 0
        }
        if ($flags.Count -gt 0) { Exit-Usage }
        Get-VigilVersion -App $app
        Show-VigilUpdateNotice -Root $Root -App $app
        exit 0
    }
    'about' {
        if ($Job -or $Rest) { Exit-Usage }
        Get-VigilAbout -Root $Root -App $app
        Show-VigilUpdateNotice -Root $Root -App $app
        exit 0
    }
    'pack' {
        $argv = @($Rest | Where-Object { $_ })
        $code = 0
        if ($Job -ceq 'list' -and $argv.Count -eq 0) { Get-VigilPackList -Root $Root | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } } }
        elseif ($Job -ceq 'enable' -and $argv.Count -eq 1) { Enable-VigilPack -Root $Root -What $argv[0] | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } } }
        elseif ($Job -ceq 'disable' -and $argv.Count -eq 1) { Disable-VigilPack -Root $Root -What $argv[0] | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } } }
        elseif ($Job -ceq 'update' -and -not ($argv | Where-Object { $_ -cne '--check' -and $_.StartsWith('-') })) {
            # update [--check] [<name>...]: every pack here, or those named.
            Update-VigilPack -Root $Root -App $app -Check ($argv -ccontains '--check') -Names @($argv | Where-Object { $_ -cne '--check' }) | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'list' -and $argv.Count -eq 1 -and $argv[0] -ceq '--available') {
            Find-VigilPack -Root $Root -App $app -Words @() -Available | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'search') {
            Find-VigilPack -Root $Root -App $app -Words $argv | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'info' -and $argv.Count -eq 1) {
            Get-VigilPackInfo -Root $Root -App $app -Name $argv[0] | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'verify') {
            # verify [<name>...] [--from <folder>]: every pack here, or those named.
            $from = ''
            $names = New-Object 'System.Collections.Generic.List[string]'
            for ($i = 0; $i -lt $argv.Count; $i++) {
                $a = $argv[$i]
                if ($a -ceq '--from') {
                    if ($i + 1 -ge $argv.Count) { Exit-Usage }
                    $i++
                    $from = $argv[$i]
                }
                elseif ($a.StartsWith('-')) { Exit-Usage }
                else { $names.Add($a) }
            }
            Test-VigilPack -Root $Root -App $app -From $from -Names $names.ToArray() | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'remove' -and @($argv | Where-Object { $_ -cne '--disable' }).Count -ge 1 -and -not ($argv | Where-Object { $_ -cne '--disable' -and $_.StartsWith('-') })) {
            # remove [--disable] <name>...: --disable turns the pack's jobs off first.
            Remove-VigilPack -Root $Root -Names @($argv | Where-Object { $_ -cne '--disable' }) -Disable:($argv -ccontains '--disable') | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'config') {
            # config <name>[@<version>] [--os <os>]: the
            # pack's jobs printed, for a configuration from a source.
            $os = 'windows'
            $names = New-Object 'System.Collections.Generic.List[string]'
            for ($i = 0; $i -lt $argv.Count; $i++) {
                $a = $argv[$i]
                if ($a -ceq '--os') {
                    if ($i + 1 -ge $argv.Count) { Exit-Usage }
                    $i++
                    $os = $argv[$i]
                }
                elseif ($a.StartsWith('-')) { Exit-Usage }
                else { $names.Add($a) }
            }
            if ($names.Count -ne 1) { Exit-Usage }
            Get-VigilPackConfig -Root $Root -App $app -Spec $names[0] -Os $os | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        }
        elseif ($Job -ceq 'install' -or $Job -ceq 'download') {
            $from = ''; $os = 'windows'; $to = ''
            $names = New-Object 'System.Collections.Generic.List[string]'
            for ($i = 0; $i -lt $argv.Count; $i++) {
                $a = $argv[$i]
                if (($a -ceq '--from' -and $Job -ceq 'install') -or (($a -ceq '--os' -or $a -ceq '--to') -and $Job -ceq 'download')) {
                    if ($i + 1 -ge $argv.Count) { Exit-Usage }
                    $i++
                    switch -CaseSensitive ($a) { '--from' { $from = $argv[$i] } '--os' { $os = $argv[$i] } '--to' { $to = $argv[$i] } }
                }
                elseif ($a.StartsWith('-')) { Exit-Usage }
                else { $names.Add($a) }
            }
            if ($names.Count -eq 0) { Exit-Usage }
            if ($Job -ceq 'install') {
                Install-VigilPack -Root $Root -App $app -From $from -Specs $names.ToArray() | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
            }
            else {
                if (-not $to) { Exit-Usage }
                Save-VigilPack -Root $Root -App $app -Os $os -To $to -Specs $names.ToArray() | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
            }
        }
        else { Exit-Usage }
        exit $code
    }
    'self' {
        if ($Job -ceq 'refresh-check' -and -not $Rest) {
            Update-VigilUpdateCache -Root $Root -App $app
            exit 0
        }
        if ($Job -ceq 'update-by' -and $Rest.Count -eq 1) {
            # Run by install.ps1 -UpdateBy (18.7).
            try { Install-VigilUpdateTask -Root $Root -App $app -Who $Rest[0] }
            catch {
                [Console]::Error.WriteLine("vigil: $($_.Exception.Message)")
                exit 1
            }
            exit 0
        }
        if ($Job -cne 'update') { Exit-Usage }
        $argv = @($Rest | Where-Object { $_ })
        if ($argv.Count -eq 1 -and $argv[0] -ceq '--task') { exit (Invoke-VigilSelfUpdateTask -Root $Root -App $app) }
        $configured = Get-VigilConfigVersion -Root $Root
        # Internal (18.11): what the vigil_update worker and the task of install
        # -UpdateBy run to follow the configuration. The version is read here,
        # never given; the exit code tells the worker what went wrong.
        if ($argv.Count -eq 1 -and $argv[0] -ceq '--from-config') {
            if (-not $configured) {
                [Console]::Error.WriteLine('vigil: the configuration names no version')
                exit 1
            }
            $code = 0
            Invoke-VigilSelfUpdate -Root $Root -App $app -Check $false -Want $configured -FromConfig $true |
                ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
            if ($code -eq 0) { exit 0 }
            if ($Script:VigilUpdateKind -ceq 'download') { exit 2 }
            if ($Script:VigilUpdateKind -ceq 'install') { exit 3 }
            exit 1
        }
        $check = $false
        $want = ''
        for ($i = 0; $i -lt $argv.Count; $i++) {
            if ($argv[$i] -ceq '--check') { $check = $true }
            elseif ($argv[$i] -ceq '--version' -and $i + 1 -lt $argv.Count) { $i++; $want = $argv[$i].TrimStart('v') }
            else { Exit-Usage }
        }
        # The configuration decides the version when it names one (18.11): an
        # update here would be undone at its next load.
        # A package's program is refused whatever the configuration says.
        if (-not $check -and $configured -and -not $packaged) {
            [Console]::Error.WriteLine("vigil: the version is set in the configuration (version = $configured): change it there to update, or remove it to use vigil self update")
            exit 1
        }
        $code = 0
        Invoke-VigilSelfUpdate -Root $Root -App $app -Check $check -Want $want | ForEach-Object { if ($_ -is [int]) { $code = $_ } else { $_ } }
        exit $code
    }
    'format-migrate' {
        # Run by a supervisor under its lock, before it reloads (18.7).
        if (-not $Job -or $Rest.Count -ne 2) { Exit-Usage }
        $r = Invoke-VigilFormatMigrate -App $app -State $Job -Spool $Rest[0] -Logs $Rest[1]
        if ($r.Ok) { exit 0 }
        [Console]::Error.WriteLine($r.Error)
        exit 1
    }
    'supervise' {
        # PowerShell binds "--once" to the remaining arguments.
        $flags = @(@($Job) + @($Rest) | Where-Object { $_ })
        if ($flags.Count -gt 1 -or ($flags.Count -eq 1 -and $flags[0] -cne '--once')) { Exit-Usage }
        $code = Invoke-VigilSupervisor -Root $Root -App $app -Once:($flags.Count -eq 1)
        # A new version: this process carries on as it (18.7).
        if ($code -eq $Script:VigilReloadCode) {
            & (Join-Path $app 'vigil.ps1') -Root $Root supervise
            exit $LASTEXITCODE
        }
        exit $code
    }
    'worker' {
        # --state-dir: the supervisor's own state directory, where the run's
        # launch record is (V-07). Without it, the configuration's.
        if (-not $Job -or $Rest[0] -cne '--run-id') { Exit-Usage }
        if ($Rest.Count -eq 4 -and $Rest[2] -ceq '--state-dir') { $r = Invoke-VigilWorker -Root $Root -Job $Job -RunId $Rest[1] -StateDir $Rest[3] }
        elseif ($Rest.Count -eq 2) { $r = Invoke-VigilWorker -Root $Root -Job $Job -RunId $Rest[1] }
        else { Exit-Usage }
        exit $r.Code
    }
    default { Exit-Usage }
}
