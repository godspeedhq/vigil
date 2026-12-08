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
    Vigil worker - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    Runs one job once, end to end (SPECIFICATION.md 4.3): claims its launch
    record, records its state, runs the job through its runner, captures its
    output to the job log, classifies the outcome, writes the run's events
    to the spool, writes the final state and releases its run token.

    New-VigilLaunch -Root <dir> -Job <id>
        Writes a launch record for a new run, as the supervisor does before
        it starts a worker, then looks for another run of the job (8).
        Returns @{ RunId }; @{ GaveWay } when another launcher's record or
        a token was there, with its own record removed; or $null with a
        message on stderr.
    Invoke-VigilWorker -Root <dir> -Job <id> -RunId <run id> [-StateDir <dir>]
        Returns @{ Code; Outcome; Reason; Duration }. Code is 0 succeeded,
        1 warning, 2 failed, 3 unknown, and 4 when the launch was abandoned
        or the configuration could not be read (the job did not run).

    Windows only; worker.sh is the Linux and macOS worker. The run token is
    held open exclusively for the worker's whole life (11.2).

    Requires Config.ps1, Validate.ps1, Effective.ps1, Command.ps1,
    Outcome.ps1, Metrics.ps1, Events.ps1, Secrets.ps1 and Fetch.ps1.

    Core: the launch and its claim, giving way to another launcher (8), are
    modelled in verification/vigil-lean/Vigil/Launch.lean. A change to them is
    checked against the model by hand; a change to what they promise changes
    the model in the same pull request (CONTRIBUTING.md, "The core").
#>

# Single-line, at most 500 characters (12.2).
function Get-VigilStateValue {
    param([string]$Value)
    $v = $Value.Replace("`r", ' ').Replace("`n", ' ')
    if ($v.Length -gt 500) { $v = $v.Substring(0, 500) }
    return $v
}

# Atomically writes a [state] file from an ordered dictionary (12.3): a
# temporary file in the same directory, flushed to disk, then renamed over
# the target.
function Write-VigilStateFile {
    param([string]$Path, $Fields)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append("[state]`n")
    foreach ($k in $Fields.Keys) {
        [void]$sb.Append(('{0,-16} = {1}' -f $k, (Get-VigilStateValue ([string]$Fields[$k]))).TrimEnd() + "`n")
    }
    Write-VigilFileAtomic -Path $Path -Text $sb.ToString() -Fault 'state.after_temp'
}

# A write made to fail (22.4.10), for the tests only. VIGIL_TEST_WRITE_FAIL
# names a file of patterns, one a line, as -like matches them: true when
# $Path matches one. The file is read at each write, so a test changes what
# fails while Vigil runs. Unset, or with no such file, nothing is refused,
# and pre-flight fails while it is set.
function Test-VigilWriteRefused {
    param([string]$Path)
    if (-not $env:VIGIL_TEST_WRITE_FAIL) { return $false }
    try { $patterns = [System.IO.File]::ReadAllLines($env:VIGIL_TEST_WRITE_FAIL) } catch { return $false }
    $p = $Path.Replace('/', '\')
    foreach ($line in $patterns) {
        $pattern = $line.Trim().Replace('/', '\')
        if ($pattern -and $p -like $pattern) { return $true }
    }
    return $false
}

# Whether a run is not concluded yet: its token is there (its worker has not
# finished, or it died and the supervisor has not concluded the run), or its
# job's state still says running under its run id (its worker finished and
# could not write how, 4.3). Until it is concluded its events file may be
# the only record of how it ended (11.3): neither the sender nor the
# supervisor takes it. The token alone was not enough: a worker lets go of
# it whether or not its final state was written (backlog 82).
function Test-VigilRunUnconcluded {
    param([string]$StateDir, [string]$Job, [string]$RunId)
    $token = Join-Path $StateDir "locks\$Job.$RunId.token"
    # A token with its mark beside it is a concluded run's, still held by
    # what cannot be made to let go of it (Remove-VigilRunToken, 11.4).
    if ([System.IO.File]::Exists($token) -and -not [System.IO.File]::Exists(($token -replace '\.token$', '.resolved'))) { return $true }
    $rid = ''; $status = ''
    try { $lines = [System.IO.File]::ReadAllLines((Join-Path $StateDir "jobs\$Job.state")) } catch { return $false }
    foreach ($l in $lines) {
        if ($l -cmatch '^run_id += ?(.*)$') { $rid = $Matches[1].Trim() }
        elseif ($l -cmatch '^status += ?(.*)$') { $status = $Matches[1].Trim() }
    }
    return ($status -ceq 'running' -and $rid -ceq $RunId)
}

# Deletes the token of a run its worker has ended (4.3, step 9), already
# closed. A program the job started and left running has the token too, as
# the job had (4.3, step 3), and a file that is held cannot be deleted on
# Windows: on Linux and macOS it can, and is. So that the run does not look
# alive for as long as that program lives, the token is then marked
# concluded, as the token of a run vigil resolve concluded is (11.4): what
# looks for a run of the job passes over a token with its mark, and the
# supervisor deletes both once the token is let go. Not where the run's
# final state could not be written (-Concluded $false): the supervisor has
# still to conclude that run, from its events (11.3).
function Remove-VigilRunToken {
    param([string]$Token, [bool]$Concluded)
    try { [System.IO.File]::Delete($Token) }
    catch {
        if ($Concluded) { try { [System.IO.File]::WriteAllText(($Token -replace '\.token$', '.resolved'), '') } catch { } }
    }
}

# Whether a run is the only one of its job with a launch record or a token
# in the state directory (8). Every launcher, the supervisor and vigil run
# alike, writes its own launch record first and then looks: of two
# launchers the second to write always sees the first, so two runs are
# never started beside each other. One that sees another gives way; when
# both look at the same moment, both do. Launch records are looked for
# before tokens, in two listings: a worker makes its token before it
# deletes its launch record, so a record that is not in the first listing
# has its token in the second. A name that was listed counts whether or
# not it is still there. With -Aside, the token of that run does not count:
# an uncertain run, beside which this one is started on purpose
# (on_uncertain = replace, 11.4). Every other token does: one that vigil run
# claimed since the tick looked is a run (before 1.5.18, every token was
# passed over then).
function Test-VigilLaunchAlone {
    param([string]$StateDir, [string]$Job, [string]$RunId, [string]$Aside = '')
    $locks = Join-Path $StateDir 'locks'
    if (-not [System.IO.Directory]::Exists($locks)) { return $true }
    foreach ($ext in @('.launch', '.token')) {
        foreach ($f in [System.IO.Directory]::GetFiles($locks, "$Job.*$ext")) {
            $name = [System.IO.Path]::GetFileName($f)
            # The pattern is Windows's, which also matches by short names.
            if (-not $name.StartsWith("$Job.", [System.StringComparison]::Ordinal) -or -not $name.EndsWith($ext, [System.StringComparison]::Ordinal)) { continue }
            if ($name -ceq "$Job.$RunId$ext") { continue }
            if ($Aside -and $name -ceq "$Job.$Aside.token") { continue }
            # The token of a run vigil resolve concluded while its worker
            # still held it (11.4) is not a run's any more: it has its mark
            # beside it, and goes once it is let go.
            if ($ext -ceq '.token' -and [System.IO.File]::Exists(($f -replace '\.token$', '.resolved'))) { continue }
            return $false
        }
    }
    return $true
}

# -Fault names the crash point between the temporary file and the rename
# (22.4.1). -Bytes are written as they are, in place of -Text: a file kept
# byte for byte, as a stored configuration is (16.5).
function Write-VigilFileAtomic {
    param([string]$Path, [string]$Text, [string]$Fault, [byte[]]$Bytes)
    if ($env:VIGIL_TEST_WRITE_FAIL -and (Test-VigilWriteRefused $Path)) {
        throw (New-Object System.IO.IOException "there is not enough space on the disk (VIGIL_TEST_WRITE_FAIL): $Path")
    }
    $tmp = "$Path.tmp.$PID"
    if ($null -eq $Bytes) { $Bytes = (New-Object System.Text.UTF8Encoding $false).GetBytes($Text) }
    $fs = [System.IO.File]::Open($tmp, 'Create', 'Write', 'None')
    try {
        $fs.Write($Bytes, 0, $Bytes.Length)
        # To disk before the rename, so a power cut leaves the old file or the new
        # one, never an empty one.
        $fs.Flush($true)
    }
    finally { $fs.Dispose() }
    if ($Fault) { Invoke-VigilFault $Fault }
    # Windows refuses to replace a file while another process has it open
    # without delete sharing, as the supervisor does for a moment while it
    # reads a state file, or a virus scanner might. Retried for up to five
    # seconds: a write given up on here would be lost without a trace, since
    # the callers run with ErrorActionPreference Continue.
    for ($try = 1; ; $try++) {
        try {
            # Replace, not Move: on .NET Framework, which Windows PowerShell 5.1
            # runs on, Move cannot overwrite.
            if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($tmp, $Path, [System.Management.Automation.Language.NullString]::Value) }
            else { [System.IO.File]::Move($tmp, $Path) }
            return
        }
        catch [System.IO.IOException] {
            if ($try -ge 50) { throw }
            Start-Sleep -Milliseconds 100
        }
    }
}

# The path for a file of events of Vigil's own (4.5): -Name says whose
# (vigil_supervisor, vigil_fetch, vigil_logs, vigil_sender), -Epoch is the
# second they are of, -Dir the spool's incoming directory. Such a file is
# never written over. A supervisor that stops and one that starts can tick
# in the same second, and each can start a fetcher in it; the first one's
# file may still be there, with counts and with the zeros that lower a
# gauge, which are sent once. The name is then the first second after it
# that is free. A name is taken wherever a file of it is in the spool: in
# incoming\, or further on, in fanout\ or a backend's queue, where a sender
# puts a file under the name it had and would put the next one over it.
# They are looked at in the order a file moves, so one that moves meanwhile
# is still seen. One process writes a given name at a time, the supervisor
# under its lock and a worker under its token, so a name found free stays
# free until it is written (backlog 84).
function Get-VigilOwnEventsPath {
    param([string]$Dir, [long]$Epoch, [string]$Name)
    $spool = Split-Path -Parent $Dir
    $backends = Join-Path $spool 'backends'
    for ($e = $Epoch; ; $e++) {
        $file = "$e-$Name.events"
        if ([System.IO.File]::Exists((Join-Path $Dir $file)) -or [System.IO.File]::Exists((Join-Path $spool "fanout\$file"))) { continue }
        $queued = $false
        if ([System.IO.Directory]::Exists($backends)) {
            foreach ($d in [System.IO.Directory]::GetDirectories($backends)) {
                if ([System.IO.File]::Exists((Join-Path $d $file))) { $queued = $true; break }
            }
        }
        if (-not $queued) { return (Join-Path $Dir $file) }
    }
}

# The text of a file of Vigil's own events (4.5): the events, each on a
# line, carrying the second the file is named by. Where that is not the
# second they were made in ($Epoch), they are given it: every other file in
# the spool is named by the second of its events, and so is this one. Two
# files of one kind then never say two things of one second. They did: a
# store that keeps one value for a series at one time kept the first, and
# what the later tick said of that second, a zero that lowers a gauge for
# one, was lost there (backlog 85).
function Get-VigilOwnEventsText {
    param([string]$Path, [long]$Epoch, $Events)
    $named = [System.IO.Path]::GetFileName($Path) -replace '-.*$', ''
    $made = "$Epoch "
    $text = New-Object System.Text.StringBuilder
    foreach ($line in $Events) {
        if ($named -cne "$Epoch" -and $line.StartsWith($made, [System.StringComparison]::Ordinal)) { $line = "$named " + $line.Substring($made.Length) }
        [void]$text.Append($line).Append("`n")
    }
    return $text.ToString()
}

# Seconds in a validated duration (30s, 5m, 2h, 7d).
function ConvertTo-VigilSeconds {
    param([string]$Duration)
    $n = [long]$Duration.Substring(0, $Duration.Length - 1)
    switch -CaseSensitive ($Duration[-1]) {
        's' { return $n }
        'm' { return $n * 60 }
        'h' { return $n * 3600 }
    }
    return $n * 86400
}

function Get-VigilNow {
    $now = [DateTime]::UtcNow
    $epoch = ConvertTo-VigilEpoch $now
    return @{ Epoch = $epoch; Iso = $now.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) }
}

# The CPU a run used, in seconds with two decimals (12.2, cpu_seconds): this
# worker's, and its job process's when it started one, as the kernel counts
# them. A job's own children are not counted on Windows: that would take a
# Job Object.
function Get-VigilRunCpu {
    param([double]$Job = 0)
    $s = [System.Diagnostics.Process]::GetCurrentProcess().TotalProcessorTime.TotalSeconds + $Job
    return $s.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-VigilEpoch {
    param([DateTime]$Time)
    $epoch0 = New-Object DateTime 1970, 1, 1, 0, 0, 0, ([DateTimeKind]::Utc)
    return [long][Math]::Floor(($Time.ToUniversalTime() - $epoch0).TotalSeconds)
}

# Windows' own answers about processes, without WMI. WMI refuses a network
# logon that is not an administrator's: an SSH session, or a scheduled task
# run without a stored password. Each WMI read below falls back to these,
# which ask the kernel directly. Compiled once per process, when first
# needed: where WMI refused, and whenever a process tree is ended
# (Stop-VigilProcessTree), so an ordinary run never starts the C#
# compiler. WMI takes seconds to refuse, every time, so once it has, this
# process does not ask it again.
# Tests set VIGIL_TEST_NO_WMI=1 to take the kernel's route, as such a
# logon does.
$Script:VigilWmiRefused = $env:VIGIL_TEST_NO_WMI -ceq '1'
function Initialize-VigilNative {
    if ('VigilNative' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class VigilNative {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32 {
        public uint dwSize; public uint cntUsage; public uint th32ProcessID; public IntPtr th32DefaultHeapID;
        public uint th32ModuleID; public uint cntThreads; public uint th32ParentProcessID; public int pcPriClassBase;
        public uint dwFlags; [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32FirstW(IntPtr h, ref PROCESSENTRY32 e);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool Process32NextW(IntPtr h, ref PROCESSENTRY32 e);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryFullProcessImageNameW(IntPtr h, int flags, StringBuilder name, ref int size);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("ntdll.dll")] static extern int NtQueryInformationProcess(IntPtr h, int cls, IntPtr buf, int len, out int ret);
    const uint QueryLimited = 0x1000;

    // Every process: its id and its parent's id, or an exception.
    public static int[][] Processes() {
        IntPtr h = CreateToolhelp32Snapshot(2, 0);
        if (h == new IntPtr(-1)) throw new InvalidOperationException("CreateToolhelp32Snapshot: " + Marshal.GetLastWin32Error());
        try {
            var list = new System.Collections.Generic.List<int[]>();
            PROCESSENTRY32 e = new PROCESSENTRY32();
            e.dwSize = (uint)Marshal.SizeOf(typeof(PROCESSENTRY32));
            if (!Process32FirstW(h, ref e)) throw new InvalidOperationException("Process32First: " + Marshal.GetLastWin32Error());
            do { list.Add(new int[] { (int)e.th32ProcessID, (int)e.th32ParentProcessID }); } while (Process32NextW(h, ref e));
            return list.ToArray();
        }
        finally { CloseHandle(h); }
    }

    // The parent's id; 0 when there is no such process.
    public static int Parent(int pid) {
        foreach (int[] p in Processes()) { if (p[0] == pid) return p[1]; }
        return 0;
    }

    // The image's file name (ping.exe), or null when it cannot be read.
    public static string ImageName(int pid) {
        IntPtr h = OpenProcess(QueryLimited, false, pid);
        if (h == IntPtr.Zero) return null;
        try {
            StringBuilder sb = new StringBuilder(1024); int n = sb.Capacity;
            if (!QueryFullProcessImageNameW(h, 0, sb, ref n)) return null;
            return System.IO.Path.GetFileName(sb.ToString(0, n));
        }
        finally { CloseHandle(h); }
    }

    // The command line, or null when it cannot be read: another user's
    // process, or one that has gone.
    public static string CommandLine(int pid) {
        IntPtr h = OpenProcess(QueryLimited, false, pid);
        if (h == IntPtr.Zero) return null;
        try {
            int len = 4096;
            for (int i = 0; i < 4; i++) {
                IntPtr buf = Marshal.AllocHGlobal(len);
                try {
                    int need;
                    // 60: ProcessCommandLineInformation, a UNICODE_STRING
                    // followed by its text.
                    int s = NtQueryInformationProcess(h, 60, buf, len, out need);
                    if (s == 0) {
                        int bytes = Marshal.ReadInt16(buf) & 0xffff;
                        IntPtr text = Marshal.ReadIntPtr(buf, IntPtr.Size);
                        return bytes == 0 ? "" : Marshal.PtrToStringUni(text, bytes / 2);
                    }
                    if (need <= len) return null;
                    len = need;
                }
                finally { Marshal.FreeHGlobal(buf); }
            }
            return null;
        }
        finally { CloseHandle(h); }
    }

    // Whether any process but skip has needle in its command line.
    public static bool AnyCommandLine(string needle, int skip) {
        foreach (int[] p in Processes()) {
            if (p[0] == skip || p[0] == 0) continue;
            string c = CommandLine(p[0]);
            if (c == null) continue;
            // As a whole argument: "--run-id ...-1" must not match "--run-id ...-10".
            for (int i = c.IndexOf(needle, StringComparison.Ordinal); i >= 0; i = c.IndexOf(needle, i + 1, StringComparison.Ordinal)) {
                int e = i + needle.Length;
                if (e == c.Length || char.IsWhiteSpace(c[e]) || c[e] == '"') return true;
            }
        }
        return false;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct STARTUPINFO {
        public int cb; public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public int dwProcessId, dwThreadId; }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string dir, ref STARTUPINFO si, out PROCESS_INFORMATION pi);

    // Starts cmd hidden, holding none of this process's handles, and out of
    // its job: an SSH session's job ends every process in it at logout, and
    // lets them break away. Returns the id; throws when it cannot.
    public static int StartDetached(string cmd, string dir) {
        STARTUPINFO si = new STARTUPINFO();
        si.cb = Marshal.SizeOf(typeof(STARTUPINFO));
        si.dwFlags = 1; si.wShowWindow = 0;  // STARTF_USESHOWWINDOW, SW_HIDE
        PROCESS_INFORMATION pi;
        // CREATE_BREAKAWAY_FROM_JOB, CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT
        if (!CreateProcessW(null, new StringBuilder(cmd), IntPtr.Zero, IntPtr.Zero, false, 0x01000000 | 0x08000000 | 0x400, IntPtr.Zero, dir, ref si, out pi)) {
            int e = Marshal.GetLastWin32Error();
            if (e == 5) throw new InvalidOperationException("this session's job does not let a process outlive it");
            throw new System.ComponentModel.Win32Exception(e);
        }
        CloseHandle(pi.hThread); CloseHandle(pi.hProcess);
        return pi.dwProcessId;
    }
}
'@
}

# Starts command line $CommandLine in $Directory, detached: hidden, holding
# none of this process's handles, outliving this logon, as one started at
# logon would. Through WMI, or where WMI refuses (an SSH session), out of
# this session's job.
function Start-VigilDetached {
    param([string]$CommandLine, [string]$Directory)
    if (-not $Script:VigilWmiRefused) {
        try {
            $si = New-CimInstance -ClassName Win32_ProcessStartup -ClientOnly -Property @{ ShowWindow = [uint16]0 }
            $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -ErrorAction Stop -Arguments @{
                CommandLine = $CommandLine; CurrentDirectory = $Directory; ProcessStartupInformation = $si
            }
        }
        catch [Microsoft.Management.Infrastructure.CimException] { $Script:VigilWmiRefused = $true }
        if (-not $Script:VigilWmiRefused) {
            if ($r.ReturnValue -ne 0) { throw "Win32_Process.Create returned $($r.ReturnValue)" }
            return
        }
    }
    Initialize-VigilNative
    [void][VigilNative]::StartDetached($CommandLine, $Directory)
}

# A process's name, start time, parent and command line, from WMI or, when
# WMI refuses, from the kernel; $null when there is no such process. Throws
# when neither can tell. Name and start time are what Get-Process reports,
# which is how the worker records its job (11.5).
function Get-VigilProcessInfo {
    param([int]$Id)
    if (-not $Script:VigilWmiRefused) {
        try {
            $p = @(Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $Id" -ErrorAction Stop)[0]
            if (-not $p) { return $null }
            return @{ ProcessId = $Id; Name = $p.Name; Created = $p.CreationDate; Parent = [int]$p.ParentProcessId; CommandLine = $p.CommandLine }
        }
        catch { $Script:VigilWmiRefused = $true }
    }
    Initialize-VigilNative
    $g = Get-Process -Id $Id -ErrorAction SilentlyContinue
    if (-not $g) { return $null }
    $name = [VigilNative]::ImageName($Id)
    if (-not $name) { throw "process $Id cannot be read" }
    return @{ ProcessId = $Id; Name = $name; Created = $g.StartTime; Parent = [VigilNative]::Parent($Id); CommandLine = [VigilNative]::CommandLine($Id) }
}

# Ends a process and everything under it, from the root down, with the
# tree read from the kernel first (backlog 19).
# The root is opened first and kept open to the end: while a handle to a
# process is open, Windows gives its pid to no other, so everything after
# is about that process, whoever would have had the pid next. A caller
# that proved the pid a moment ago passes the start time it proved
# (-Started): it is checked again on the open handle, and a process that is
# not that one is left alone. Nothing is ever ended by its pid alone
# (VIGIL-007, 10.3).
# A child is opened too before it is believed: it counts only if, once
# open, it is still that parent's and started after it, so a reused pid
# can never draw an unrelated process in.
# The tree is read again once it has been ended, until a reading finds
# nothing new: a program started while it was being read is in no list
# made before, and with the root gone nothing could be proven to be the
# run's any more, so it would live on, holding the run's token and its
# output (backlog 84).
# taskkill /T ends the children first, so a cmd.exe parent could run its
# script's next line in between; it is also refused where WMI is (an SSH
# session, a task without a stored password). So it only follows, on the
# same tree and with the root still held open, when the root is still
# running two seconds after its kill, or when the kernel cannot be asked
# (dynamic code not allowed). When the first way did not end it, or
# nothing was ended, $Script:VigilKillReport says why, for the caller to
# log; it is empty otherwise.
$Script:VigilKillReport = ''
function Stop-VigilProcessTree {
    param([int]$Id, [long]$Started = 0)
    $Script:VigilKillReport = ''
    $root = $null
    $why = ''
    try {
        $root = Get-Process -Id $Id -ErrorAction Stop
        # The handle that pins the pid; StartTime, Kill and WaitForExit
        # below all use this one.
        [void]$root.Handle
    }
    catch {
        # Gone already: there is nothing to end, and whatever has its pid
        # next is not ours.
        if (-not $root) { return }
        # Running, and not to be opened. What cannot be opened cannot be
        # proven to be the same process.
        if ($Started -gt 0) {
            $Script:VigilKillReport = "pid $Id could not be opened, so it was not ended: $($_.Exception.Message -replace '\s+', ' ')"
            return
        }
        # A process this caller started itself, by its pid.
        & taskkill.exe /T /F /PID $Id 2>&1 | Out-Null
        return
    }
    $tree = New-Object 'System.Collections.Generic.List[object]'
    $tree.Add($root)
    try {
        if ($Started -gt 0) {
            $now = ConvertTo-VigilEpoch $root.StartTime
            # A second either way allows for rounding, as in the proof.
            if ([Math]::Abs($now - $Started) -gt 1) {
                $Script:VigilKillReport = "pid $Id is no longer the process that was proven (it started at $now, not $Started), so it was not ended"
                return
            }
        }
        try {
            Initialize-VigilNative
            # A script that starts one program after another starts the next
            # within milliseconds, so one reading of the tree is not enough:
            # what was started while it was read is found by the reading
            # after, when its parent can start nothing more. Those already
            # ended are still held open here, so their pids are still
            # theirs, and each one's start time is kept from when it was
            # opened. What was found last may itself have started something:
            # read until a reading finds nothing, eight times at most. Ending
            # a process returns before it has stopped, and one that was in
            # the middle of starting a program finishes that first: so each
            # reading waits, two seconds at most, for those just ended to be
            # gone, or it could come before what they started last.
            $starts = New-Object 'System.Collections.Generic.List[DateTime]'
            $starts.Add($root.StartTime)
            $known = New-Object 'System.Collections.Generic.HashSet[int]'
            [void]$known.Add($root.Id)
            $ended = 0
            $settled = $false
            for ($pass = 1; $pass -le 8; $pass++) {
                $all = [VigilNative]::Processes()
                for ($i = 0; $i -lt $tree.Count; $i++) {
                    $parent = $tree[$i]
                    foreach ($p in $all) {
                        if ($p[1] -ne $parent.Id -or $known.Contains($p[0])) { continue }
                        # Another account's process cannot be opened, nor ended here.
                        $c = $null
                        try {
                            $c = Get-Process -Id $p[0] -ErrorAction Stop
                            [void]$c.Handle
                            $cs = $c.StartTime
                            if ($cs -ge $starts[$i] -and [VigilNative]::Parent($c.Id) -eq $parent.Id) {
                                $tree.Add($c)
                                $starts.Add($cs)
                                [void]$known.Add($c.Id)
                                $c = $null
                            }
                        }
                        catch { }
                        if ($c) { $c.Dispose() }
                    }
                }
                if ($tree.Count -eq $ended) { $settled = $true; break }
                # From the root down: a parent ended after its children could carry on
                # in between, as cmd.exe runs its script's next line once ping ends.
                # The tree is already known, so the children are still found.
                for ($i = $ended; $i -lt $tree.Count; $i++) {
                    try { $tree[$i].Kill() }
                    catch { if (-not $why) { $why = "pid $($tree[$i].Id): $($_.Exception.Message)" } }
                }
                $until = [DateTime]::UtcNow.AddSeconds(2)
                for ($i = $ended; $i -lt $tree.Count; $i++) {
                    $ms = [int]($until - [DateTime]::UtcNow).TotalMilliseconds
                    try { [void]$tree[$i].WaitForExit([Math]::Max(0, $ms)) } catch { }
                }
                $ended = $tree.Count
            }
            # Eight readings, and the last one still found something: what
            # that started is not known to be ended, and that is said.
            if (-not $settled) { $Script:VigilKillReport = 'its tree was still growing after eight readings; what it started last may be left' }
            if ($root.WaitForExit(2000)) { return }
            if (-not $why) { $why = 'still running 2 seconds after its kill' }
        }
        catch { if (-not $why) { $why = $_.Exception.Message } }
        # The root is still open here, so the pid taskkill is given is still its.
        try {
            $tk = (& taskkill.exe /T /F /PID $Id 2>&1 | Out-String).Trim() -replace '\s+', ' '
            $ended = $root.WaitForExit(2000)
        }
        catch { $tk = $_.Exception.Message; $ended = $false }
        $Script:VigilKillReport = "the first kill did not end it ($why); taskkill: $tk; $(if ($ended) { 'ended' } else { 'still running' })"
    }
    finally { foreach ($t in $tree) { $t.Dispose() } }
}

# Windows has no kernel boot id; it is derived from the boot time (11.1).
# The kernel is asked first: every worker needs the id, and WMI would make
# each one wait seconds where it refuses. WMI reports the same time, so the
# id is the same either way; it is asked when the kernel cannot be (dynamic
# code is not allowed everywhere).
# The kernel call is built in memory with Reflection.Emit, not compiled with
# Add-Type: Add-Type starts the C# compiler, and every worker asks, so every
# run of every job compiled (backlog 50).
$Script:VigilBootCall = $null
function Get-VigilBootId {
    try {
        if (-not $Script:VigilBootCall) {
            $name = New-Object System.Reflection.AssemblyName 'VigilBoot'
            $asm = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($name, [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
            $type = $asm.DefineDynamicModule('VigilBoot').DefineType('VigilBoot', 'Public, Class, Abstract, Sealed')
            # NtQuerySystemInformation(SystemTimeOfDayInformation): its first
            # 8 bytes are the boot time as a FILETIME, what WMI's
            # LastBootUpTime reports.
            $call = $type.DefinePInvokeMethod('NtQuerySystemInformation', 'ntdll.dll', 'Public, Static, PinvokeImpl', 'Standard',
                [int], [type[]]@([int], [byte[]], [int], [int[]]), 'Winapi', 'Unicode')
            $call.SetImplementationFlags('PreserveSig')
            $Script:VigilBootCall = $type.CreateType()
        }
        $b = New-Object byte[] 48
        $s = $Script:VigilBootCall::NtQuerySystemInformation(3, $b, $b.Length, (New-Object int[] 1))
        if ($s -ne 0) { throw "NtQuerySystemInformation: 0x$($s.ToString('x8'))" }
        return "boot-$(ConvertTo-VigilEpoch ([DateTime]::FromFileTimeUtc([BitConverter]::ToInt64($b, 0))))"
    }
    catch { }
    if (-not $Script:VigilWmiRefused) {
        try {
            $boot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime
            return "boot-$(ConvertTo-VigilEpoch $boot)"
        }
        catch { $Script:VigilWmiRefused = $true }
    }
    return ''
}

# The two kernel calls that give a job files for its output (4.3):
# GetStdHandle and SetStdHandle, built in memory as the boot id's call is
# above, since every run of every job asks. $null where they cannot be
# built (dynamic code is not allowed everywhere): the job's output then goes
# through pipes, as it did before. VIGIL_TEST_NO_DYNAMIC_CODE, set to
# anything, makes it so for the tests (22.4.11).
# Why a job's script at $Path cannot be started, or '' when it can be:
# Windows starts a batch file, and powershell.exe a script, from a path
# of 259 characters at most (16.5). The length is that of the path as it
# is written, or with a short name in its folders written out
# (C:\Users\RUNNER~1\...), if that is longer: Windows PowerShell goes by
# that one. A local script past it was "file not found" on Windows
# PowerShell, and "could not start" on PowerShell 7, where pre-flight
# passed it (backlog 86).
$Script:VigilScriptPathMax = 259
function Get-VigilScriptTooFar {
    param([string]$Path)
    $n = $Path.Length
    $dir = [System.IO.Path]::GetDirectoryName($Path)
    if ($dir) { try { $n = [Math]::Max($n, [System.IO.Path]::GetFullPath($dir).Length + $Path.Length - $dir.Length) } catch { } }
    if ($n -le $Script:VigilScriptPathMax) { return '' }
    return "$Path cannot be started: its path is $n characters long, and on Windows a job's script is started from $($Script:VigilScriptPathMax) at most"
}

$Script:VigilStdCall = $null
function Get-VigilStdCall {
    if ($env:VIGIL_TEST_NO_DYNAMIC_CODE) { return $null }
    if ($Script:VigilStdCall) { return $Script:VigilStdCall }
    try {
        $name = New-Object System.Reflection.AssemblyName 'VigilStd'
        $asm = [System.Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly($name, [System.Reflection.Emit.AssemblyBuilderAccess]::Run)
        $type = $asm.DefineDynamicModule('VigilStd').DefineType('VigilStd', 'Public, Class, Abstract, Sealed')
        $get = $type.DefinePInvokeMethod('GetStdHandle', 'kernel32.dll', 'Public, Static, PinvokeImpl', 'Standard',
            [IntPtr], [type[]]@([int]), 'Winapi', 'Unicode')
        $get.SetImplementationFlags('PreserveSig')
        $set = $type.DefinePInvokeMethod('SetStdHandle', 'kernel32.dll', 'Public, Static, PinvokeImpl', 'Standard',
            [bool], [type[]]@([int], [IntPtr]), 'Winapi', 'Unicode')
        $set.SetImplementationFlags('PreserveSig')
        $getInfo = $type.DefinePInvokeMethod('GetHandleInformation', 'kernel32.dll', 'Public, Static, PinvokeImpl', 'Standard',
            [bool], [type[]]@([IntPtr], [uint32].MakeByRefType()), 'Winapi', 'Unicode')
        $getInfo.SetImplementationFlags('PreserveSig')
        $setInfo = $type.DefinePInvokeMethod('SetHandleInformation', 'kernel32.dll', 'Public, Static, PinvokeImpl', 'Standard',
            [bool], [type[]]@([IntPtr], [uint32], [uint32]), 'Winapi', 'Unicode')
        $setInfo.SetImplementationFlags('PreserveSig')
        $Script:VigilStdCall = $type.CreateType()
    }
    catch { return $null }
    return $Script:VigilStdCall
}

# The first value of a key in a section, or a default.
function Get-VigilConfigValue {
    param($Parsed, [string]$Section, [string]$Key, [string]$Default)
    foreach ($e in $Parsed.Entries) {
        if ($e.Section -ceq $Section -and $e.Key -ceq $Key) { return $e.Value }
    }
    return $Default
}

# Whether the configuration enables any [backend.*] (4.5): without one,
# nothing would receive events, so none are sent.
function Test-VigilBackendEnabled {
    param($Parsed)
    if (-not $Parsed) { return $false }
    foreach ($sec in $Parsed.Sections) {
        if ($sec.Name.StartsWith('backend.', [System.StringComparison]::Ordinal) -and (Get-VigilConfigValue $Parsed $sec.Name 'enabled' 'true') -cne 'false') { return $true }
    }
    return $false
}

# The log file of a day in a directory to write to: the last one, or the
# next in sequence once it has reached [log] max_file_mb (13.1). Log files
# are never truncated or renamed.
function Get-VigilLogFile {
    param($Parsed, [string]$Dir, [string]$Day)
    $max = [long](Get-VigilConfigValue $Parsed 'log' 'max_file_mb' '50') * 1048576
    $n = 0
    $f = Join-Path $Dir "$Day.log"
    while ([System.IO.File]::Exists((Join-Path $Dir "$Day.$($n + 1).log"))) {
        $n++
        $f = Join-Path $Dir "$Day.$n.log"
    }
    if ([System.IO.File]::Exists($f) -and (New-Object System.IO.FileInfo $f).Length -ge $max) { $f = Join-Path $Dir "$Day.$($n + 1).log" }
    return $f
}

# A reader of a file of a job's output, with the encoding given; byte order
# marks are honoured, as the console's own reader does. The file is read
# beside whatever still has it open: a program the job started and left
# running has, and goes on writing to it (4.3).
function Open-VigilJobOutput {
    param([string]$Path, $Encoding)
    $stream = New-Object System.IO.FileStream -ArgumentList $Path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]'ReadWrite, Delete')
    return New-Object System.IO.StreamReader($stream, $Encoding, $true)
}

# Decodes a job's raw output with the encoding its console used, and writes
# it to a file as UTF-8, a piece at a time. With no raw file (the job never
# started), the file is written empty.
function Copy-VigilJobText {
    param([string]$Raw, $Encoding, [string]$To)
    $writer = New-Object System.IO.StreamWriter($To, $false, (New-Object System.Text.UTF8Encoding $false))
    try {
        if (-not $Encoding -or -not [System.IO.File]::Exists($Raw)) { return }
        $reader = Open-VigilJobOutput -Path $Raw -Encoding $Encoding
        try {
            $buf = New-Object char[] 65536
            while (($n = $reader.Read($buf, 0, $buf.Length)) -gt 0) { $writer.Write($buf, 0, $n) }
        }
        finally { $reader.Dispose() }
    }
    finally { $writer.Dispose() }
}

# Writes a job's output to its log, one "<prefix> <line>" each, a piece at a
# time: lines end at LF and one trailing CR of a line is dropped. Every line is
# kept, empty ones at the end too, as worker.sh keeps them (13.1).
function Write-VigilJobLines {
    param([string]$Path, $Encoding, [string]$Prefix, $Writer)
    if (-not $Encoding -or -not [System.IO.File]::Exists($Path)) { return }
    $reader = Open-VigilJobOutput -Path $Path -Encoding $Encoding
    try {
        $buf = New-Object char[] 65536
        $carry = ''
        while (($n = $reader.Read($buf, 0, $buf.Length)) -gt 0) {
            $parts = ($carry + [string]::new($buf, 0, $n)).Split("`n")
            $carry = $parts[$parts.Count - 1]
            for ($i = 0; $i -lt $parts.Count - 1; $i++) {
                $Writer.Write("$Prefix $($parts[$i] -creplace '\r\z', '')`r`n")
            }
        }
        # A last line with no line end.
        if ($carry.Length -gt 0) { $Writer.Write("$Prefix $($carry -creplace '\r\z', '')`r`n") }
    }
    finally { $reader.Dispose() }
}

# Whether a configuration that a launch record names can be used as it is.
# A stored copy of a fetched configuration (state\configs\<its
# SHA-256>.config, 16.5) is checked against its name, as the supervisor
# checked it when it loaded it: it may have been damaged since. Any other
# file has no name to be checked against.
function Test-VigilLaunchConfig {
    param([string]$Path)
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name -cnotmatch '^([0-9a-f]{64})\.config$') { return $true }
    $sha = $Matches[1]
    if ([System.IO.Path]::GetFileName([System.IO.Path]::GetDirectoryName($Path)) -cne 'configs') { return $true }
    return (Test-VigilStoredConfig -Path $Path -Sha $sha)
}

# Loads the configuration and resolves the directories. Returns @{ Error }
# or the context the worker needs.
# A run uses the configuration its launch record names (4.3): the last
# valid local one (state\config.valid, 16.3), or with sources the active one
# and its cached scripts (16.5), whatever is saved or activated meanwhile.
# The supervisor validated it before launching, so when its digest is still
# the one the launch records, it is not validated again: validating costs a
# fresh PowerShell process more than a second, and every run is one. A
# launch without one (vigil run, or an older supervisor) gets the
# local file, or with sources the active one, validated here. The fetcher
# always works from the local file.
function Get-VigilWorkerContext {
    param([string]$Root, [string]$Job, [string]$RunId, [string]$StateDir = '')
    $local = ConvertFrom-VigilConfig -Path (Join-Path $Root 'config\vigil.config')
    $dir = {
        param($Section, $Key, $Default)
        $v = Get-VigilConfigValue $parsed $Section $Key $Default
        if ([System.IO.Path]::IsPathRooted($v)) { return $v }
        return Join-Path $Root $v
    }
    # The state directory is always the local file's (6.8), unless the
    # supervisor that launched this worker named its own: a state_dir edited
    # since it started, or a file that can no longer be read, must not send
    # the worker looking for its launch record somewhere else (V-07).
    $parsed = $local
    $state = & $dir 'vigil' 'state_dir' 'state'
    if ($StateDir) { $state = $StateDir }
    $config = ''
    $configSha = ''
    $script = ''
    $boot = ''
    $launch = Join-Path $state "locks\$Job.$RunId.launch"
    if ($RunId -and [System.IO.File]::Exists($launch)) {
        foreach ($l in [System.IO.File]::ReadAllLines($launch)) {
            if ($l -cmatch '^config +=( (.*))?$') { $config = $Matches[2] }
            elseif ($l -cmatch '^config_sha256 +=( (.*))?$') { $configSha = $Matches[2] }
            elseif ($l -cmatch '^script +=( (.*))?$') { $script = $Matches[2] }
            elseif ($l -cmatch '^boot_id +=( (.*))?$') { $boot = $Matches[2] }
        }
    }
    if ($Job -ceq 'vigil_fetch') { $config = '' }
    $fetch = $Job -cne 'vigil_fetch' -and (Test-VigilFetchMode -Parsed $local)
    $records = @()
    $active = $null
    if (-not $config) {
        $records = Test-VigilConfig -Parsed $local
        if ($local.Errors.Count -gt 0 -or @($records | Where-Object { $_.Kind -ceq 'ERROR' }).Count -gt 0) {
            return @{ Error = 'the configuration has errors; run vigil precheck' }
        }
        if ($fetch) {
            $active = Read-VigilActive -Root $Root -State $state
            if (-not $active) {
                $d = $Script:VigilActiveDamaged
                if ($d) { return @{ Error = "the stored configuration $($d.Config) is $($d.Why): nothing of it runs until a fetch has written it again" } }
                return @{ Error = 'no configuration is active yet: the supervisor fetches it from its sources' }
            }
            $config = $active.Config
        }
    }
    elseif ($fetch -and -not (Test-VigilLaunchConfig -Path $config)) {
        # The supervisor loaded this copy, and it has been damaged since
        # (16.5): a run is never made from a configuration that is not the
        # one that was activated.
        return @{ Error = "the stored configuration $config is damaged (its content does not match its name): nothing of it runs until a fetch has written it again" }
    }
    if ($config) {
        # The digest is of the bytes parsed, read once: a file replaced
        # between a hash and a parse could not pass for the one validated.
        $parsed = ConvertFrom-VigilConfig -Path $config -Digest
        # Not what the supervisor validated (a newer valid configuration
        # was kept since the launch): validated here.
        if (-not $configSha -or $parsed.Sha256 -cne $configSha) { $records = Test-VigilConfig -Parsed $parsed }
        if ($parsed.Errors.Count -gt 0 -or @($records | Where-Object { $_.Kind -ceq 'ERROR' }).Count -gt 0) {
            if ($fetch) { return @{ Error = "the active configuration $config cannot be read" } }
            return @{ Error = "the configuration $config cannot be read" }
        }
    }
    # Only the fetcher's runs and the active configuration's need to be
    # named in a vigil run launch (New-VigilLaunch); a local one is the file.
    if (-not $fetch) { $config = '' }
    if ($fetch) {
        $src = Get-VigilConfigValue $parsed "job.$Job" 'source' ''
        if ($src -and -not $script) {
            if (-not $active) { $active = Read-VigilActive -Root $Root -State $state }
            if ($active) { $script = Get-VigilActiveScript -Root $Root -Active $active -Source $src -File (Get-VigilConfigValue $parsed "job.$Job" 'file' '') }
            if (-not $script) { return @{ Error = "the script of job '$Job' from source.$src is not fetched yet" } }
        }
    }
    if (@('vigil_sender', 'vigil_fetch', 'vigil_logs', 'vigil_update') -cnotcontains $Job -and -not ($parsed.Sections | Where-Object { $_.Name -ceq "job.$Job" })) {
        return @{ Error = "no job '$Job' in the configuration" }
    }
    foreach ($r in $records) {
        if ($r.Kind -ceq 'INVALID' -and $r.Job -ceq $Job) { return @{ Error = "job '$Job' is invalid: $($r.Message)" } }
    }
    return @{
        Error  = ''
        Parsed = $parsed
        State  = $state
        Logs   = & $dir 'log' 'dir' 'logs'
        Spool  = & $dir 'spool' 'dir' 'spool'
        Config = $config
        Script = $script
        Boot   = $boot
    }
}

function New-VigilLaunch {
    param([string]$Root, [string]$Job)
    $ctx = Get-VigilWorkerContext -Root $Root -Job $Job
    if ($ctx.Error) { [Console]::Error.WriteLine("vigil: $($ctx.Error)"); return $null }
    $now = Get-VigilNow
    $rid = "$([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ', [System.Globalization.CultureInfo]::InvariantCulture))-$PID"
    $locks = Join-Path $ctx.State 'locks'
    [void](New-Item -ItemType Directory -Force -Path $locks)
    $text = "[launch]`njob           = $Job`nrun_id        = $rid`nboot_id       = $(Get-VigilBootId)`nlaunch_epoch  = $($now.Epoch)`nlaunch_at     = $($now.Iso)`n"
    if ($ctx.Config) { $text += "config        = $($ctx.Config)`n" }
    if ($ctx.Script) { $text += "script        = $($ctx.Script)`n" }
    $launch = Join-Path $locks "$Job.$rid.launch"
    try { Write-VigilFileAtomic -Path $launch -Text $text }
    catch {
        [Console]::Error.WriteLine("vigil: the launch record of $Job could not be written (a full disk?); not starting")
        return $null
    }
    # Written, then looked for (8): a run of the job that the supervisor, or
    # another vigil run, is starting at this moment has its record there
    # too, and this one gives way to it.
    if (-not (Test-VigilLaunchAlone -StateDir $ctx.State -Job $Job -RunId $rid)) {
        try { [System.IO.File]::Delete($launch) } catch { }
        return @{ GaveWay = $true }
    }
    return @{ RunId = $rid }
}

function Invoke-VigilWorker {
    param([string]$Root, [string]$Job, [string]$RunId, [string]$StateDir = '')

    $ctx = Get-VigilWorkerContext -Root $Root -Job $Job -RunId $RunId -StateDir $StateDir
    if ($ctx.Error) { [Console]::Error.WriteLine("vigil: $($ctx.Error)"); return @{ Code = 4 } }
    $launch = Join-Path $ctx.State "locks\$Job.$RunId.launch"
    $token = Join-Path $ctx.State "locks\$Job.$RunId.token"
    $timeoutMarker = Join-Path $ctx.State "locks\$Job.$RunId.timeout"

    # Claim (11.2), hand over hand: hold the launch record, create and hold
    # the token exclusively, then delete the launch record while it is still
    # held, and let it go. If the supervisor took the launch first, the job
    # does not run. Deleted while held, not after: closed first, there was a
    # moment when the record was there and nobody's, and the supervisor
    # could abandon a launch this worker had just claimed (R-2).
    $tokenStream = $null
    try {
        # Another process may have the launch record open for a moment (an
        # antivirus scan, a supervisor probe): retry briefly. A missing
        # record means the launch was abandoned, and fails at once.
        Invoke-VigilFault 'worker.before_claim'
        $launchStream = $null
        for ($try = 1; -not $launchStream; $try++) {
            # Shared for deleting only, so that this worker can delete it below
            # while holding it. No other open gets in: a second worker's, and the
            # supervisor's, both ask to read it.
            try { $launchStream = [System.IO.File]::Open($launch, 'Open', 'Read', 'Delete') }
            catch [System.IO.FileNotFoundException] { throw }
            catch [System.IO.IOException] { if ($try -ge 20) { throw }; Start-Sleep -Milliseconds 100 }
        }
        # CreateNew fails if a token already exists, and share mode None makes the
        # supervisor's probe see it held for as long as this worker lives.
        # Inheritable: the job process gets the handle too, as on Linux and
        # macOS it gets fd 9, so a job whose worker is gone still holds its
        # run, and is never started a second time beside it (11.3, orphaned).
        try {
            $tokenStream = New-Object System.IO.FileStream -ArgumentList $token, ([System.IO.FileMode]::CreateNew), ([System.IO.FileAccess]::ReadWrite), ([System.IO.FileShare]'None, Inheritable')
            # It goes when the handle below is closed; until then nothing can open it.
            [System.IO.File]::Delete($launch)
        }
        finally { $launchStream.Dispose() }
    }
    catch {
        if ($tokenStream) { $tokenStream.Dispose(); [System.IO.File]::Delete($token) }
        [Console]::Error.WriteLine("vigil: launch $RunId of $Job was abandoned; not running")
        return @{ Code = 4 }
    }
    Invoke-VigilFault 'worker.after_claim'

    $jobs = Join-Path $ctx.State 'jobs'
    $jobLogs = Join-Path $ctx.Logs "jobs\$Job"
    $incoming = Join-Path $ctx.Spool 'incoming'
    foreach ($d in @($jobs, $jobLogs, $incoming)) { [void](New-Item -ItemType Directory -Force -Path $d) }
    $log = Get-VigilLogFile -Parsed $ctx.Parsed -Dir $jobLogs -Day (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)
    $statePath = Join-Path $jobs "$Job.state"
    $hostName = $env:COMPUTERNAME.ToLowerInvariant()
    $now = Get-VigilNow
    $started = $now.Epoch
    $self = [System.Diagnostics.Process]::GetCurrentProcess()
    # The supervisor wrote the boot id into the launch; working it out again
    # costs a fresh process most of a second.
    $bootId = if ($ctx.Boot) { $ctx.Boot } else { Get-VigilBootId }

    # Vigil's own workers run a function, not a job command (4.5).
    if (@('vigil_sender', 'vigil_fetch', 'vigil_logs', 'vigil_update') -ccontains $Job) {
        $state = [ordered]@{
            schema_version = 1; job = $Job; run_id = $RunId; status = 'running'; reason = ''
            boot_id = $bootId; started_epoch = $started; started_at = $now.Iso
            worker_pid = $PID; worker_name = "$($self.ProcessName).exe"; worker_start = ConvertTo-VigilEpoch $self.StartTime
        }
        # The sender has a fixed max_runtime of 5 minutes (4.5): with one
        # sender at a time, a hung one would stop all delivery. It is its own
        # job process, so the supervisor ends it as it ends a job past its
        # deadline (10.3). VIGIL_TEST_SENDER_LIMIT shortens it for the tests
        # (22.4.7).
        if ($Job -ceq 'vigil_sender') {
            $limit = 300
            if ($env:VIGIL_TEST_SENDER_LIMIT -cmatch '^[0-9]+$') { $limit = [long]$env:VIGIL_TEST_SENDER_LIMIT }
            $state.deadline_epoch = $started + $limit
            $state.job_pid = $PID
            $state.job_name = $state.worker_name
            $state.job_start = $state.worker_start
        }
        # A state that cannot be written does not stop the run, as in worker.sh.
        try { Write-VigilStateFile -Path $statePath -Fields $state } catch { }
        [System.IO.File]::AppendAllText($log, "$($now.Iso) $RunId run start`r`n")
        try {
            if ($Job -ceq 'vigil_fetch') { $r = Invoke-VigilFetch -Ctx $ctx -HostName $hostName -Root $Root -Log $log -RunId $RunId }
            elseif ($Job -ceq 'vigil_logs') { $r = Invoke-VigilLogs -Ctx $ctx -HostName $hostName -Root $Root -Log $log -RunId $RunId }
            elseif ($Job -ceq 'vigil_update') {
                # $app is vigil.ps1's: the app\ this worker was started from.
                $r = Invoke-VigilUpdate -Ctx $ctx -Root $Root -App $(if ($app) { $app } else { Join-Path $Root 'app' }) -Log $log -RunId $RunId
            }
            else { $r = Invoke-VigilSend -Ctx $ctx -HostName $hostName -Root $Root }
        }
        # What the system said, without PowerShell's wrapper around it
        # (Exception calling "OpenRead" with "1" argument(s): ...; backlog
        # 86).
        catch { $r = @{ Ok = $false; Reason = "$($Job.Substring(6)) error: $($_.Exception.GetBaseException().Message)" } }
        $status = if ($r.Ok) { 'succeeded' } else { 'failed' }
        $now = Get-VigilNow
        $duration = $now.Epoch - $started
        $state.status = $status
        $state.reason = $r.Reason
        $state.ended_epoch = $now.Epoch
        $state.ended_at = $now.Iso
        $state.duration_seconds = $duration
        $state.cpu_seconds = Get-VigilRunCpu
        $written = $false
        try { Write-VigilStateFile -Path $statePath -Fields $state; $written = $true } catch { }
        $why = if ($r.Reason) { " ($($r.Reason))" } else { '' }
        [System.IO.File]::AppendAllText($log, "$($now.Iso) $RunId run end $status$why in ${duration}s, cpu $($state.cpu_seconds)s`r`n")
        $tokenStream.Dispose()
        Remove-VigilRunToken -Token $token -Concluded $written
        return @{ Code = $(if ($r.Ok) { 0 } else { 2 }); Outcome = $status; Reason = $r.Reason; Duration = $duration }
    }

    $index = New-VigilConfigIndex -Parsed $ctx.Parsed
    $eff = Get-VigilEffectiveJob -Index $index -Id $Job
    $exitCodes = 'standard'
    $maxRuntime = ''
    $missing = @()
    $envPairs = @()
    $required = @()
    $secretRows = @()
    foreach ($row in $eff) {
        switch -CaseSensitive ($row.Key) {
            'exit_codes' { $exitCodes = $row.Value }
            'max_runtime' { $maxRuntime = $row.Value }
            'require_env' { $required += $row.Value }
            'secret' { $secretRows += $row.Value }
            'env' { $envPairs += $row.Value }
        }
    }

    # Secrets for the job (6.5.4), resolved now, for this run only. A secret
    # that cannot be resolved fails the run before it starts; the reason
    # names the reference, never a value.
    $secretValues = [ordered]@{}
    $secretError = ''
    foreach ($s in $secretRows) {
        $eq = $s.IndexOf('=')
        $ref = $s.Substring($eq + 1)
        $r = Resolve-VigilSecret -Root $Root -Parsed $ctx.Parsed -Reference $ref
        if (-not $r.Ok) { $secretError = "secret $ref unavailable: $($r.Why)"; break }
        $secretValues[$s.Substring(0, $eq)] = $r.Value
    }
    # require_env counts the variables those secrets provide, and reads the
    # registry now, so a variable set since Vigil started is seen (6.5.1).
    $freshEnv = [ordered]@{}
    foreach ($name in $required) {
        if ($secretValues.Contains($name)) { continue }
        $v = Get-VigilFreshEnv $name
        if ($null -eq $v) { $missing += $name } else { $freshEnv[$name] = $v }
    }
    $mode = if ($exitCodes -ceq 'nagios') { 'nagios' } else { 'standard' }

    $state = [ordered]@{
        schema_version = 1
        job            = $Job
        run_id         = $RunId
        instance       = Get-VigilConfigValue $ctx.Parsed 'vigil' 'instance' 'vigil'
        status         = 'running'
        reason         = ''
        boot_id        = $bootId
        started_epoch  = $started
        started_at     = $now.Iso
        deadline_epoch = $(if ($maxRuntime) { $started + (ConvertTo-VigilSeconds $maxRuntime) } else { '' })
        worker_pid     = $PID
        worker_name    = "$($self.ProcessName).exe"
        worker_start   = ConvertTo-VigilEpoch $self.StartTime
    }
    $logLines = New-Object System.Text.StringBuilder
    # The run goes on when its state cannot be written (a full disk): its
    # token still says it is alive, and its events and log say how it ended.
    $stateWritten = $false
    try { Write-VigilStateFile -Path $statePath -Fields $state; $stateWritten = $true }
    catch { [void]$logLines.Append("$($now.Iso) $RunId state not written (a full disk?): the run goes on, held by its token`r`n") }
    [void]$logLines.Append("$($now.Iso) $RunId run start`r`n")
    [System.IO.File]::AppendAllText($log, $logLines.ToString())

    $code = '-'
    $jobCpu = 0
    $outcome = 'failed'
    $reason = ''
    $rawOut = Join-Path $jobLogs "$RunId.out.raw"
    $rawErr = Join-Path $jobLogs "$RunId.err.raw"
    $outEncoding = $null
    $errEncoding = $null
    # A script from a source runs from its cached copy (16.5).
    $cmd = Get-VigilJobCommand -Index $index -Id $Job -Platform 'windows' -Root $Root -Cached $ctx.Script
    $file = (Get-VigilIndexValue -Index $index -Section "job.$Job" -Key 'file').Value
    $filePath = Resolve-VigilPath -Path $file -Platform 'windows' -Root $Root
    if ($ctx.Script) { $filePath = $ctx.Script }
    if ($cmd.Error) { $reason = $cmd.Message }
    elseif ($secretError) { $reason = $secretError }
    elseif ($missing.Count -gt 0) { $reason = "missing environment variable $($missing -join ' ')" }
    elseif (-not [System.IO.Directory]::Exists($cmd.Cwd)) { $reason = "working directory not found: $($cmd.Cwd)" }
    elseif (Get-VigilScriptTooFar $filePath) { $reason = Get-VigilScriptTooFar $filePath }
    elseif (-not [System.IO.File]::Exists($filePath)) {
        $reason = "file not found: $filePath"
        # A pack's job: whether the pack is here, and has it (backlog 67).
        if (-not $ctx.Script) { $why = Get-VigilPackMissing -Root $Root -File $file; if ($why) { $reason = "$reason ($why)" } }
    }
    elseif ($cmd.Program.Contains('\') -and -not [System.IO.File]::Exists($cmd.Program)) { $reason = "not found: $($cmd.Program)" }
    elseif (-not $cmd.Program.Contains('\') -and -not (Get-Command $cmd.Program -CommandType Application -ErrorAction SilentlyContinue)) {
        $reason = "not found: $($cmd.Program)"
    }

    if ($reason.Length -eq 0) {
        # Run the job directly, never through a shell, with its environment.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $cmd.Program
        $psi.Arguments = $cmd.Line
        $psi.WorkingDirectory = $cmd.Cwd
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        # No input: a job that asks for some gets end of file at once
        # instead of waiting for ever (its pipe is closed once it has
        # started).
        $psi.RedirectStandardInput = $true
        $psi.EnvironmentVariables['VIGIL_RUN_ID'] = $RunId
        foreach ($k in $freshEnv.Keys) { $psi.EnvironmentVariables[$k] = $freshEnv[$k] }
        foreach ($pair in $envPairs) {
            $eq = $pair.IndexOf('=')
            $psi.EnvironmentVariables[$pair.Substring(0, $eq)] = $pair.Substring($eq + 1)
        }
        # Secrets last: only in this process's environment, never on its
        # command line or on disk.
        foreach ($k in $secretValues.Keys) { $psi.EnvironmentVariables[$k] = $secretValues[$k] }
        $p = New-Object System.Diagnostics.Process
        $p.StartInfo = $psi
        $startError = ''
        # The job's output goes straight to two files, as on Linux and
        # macOS (4.3), so a job that prints a lot never costs the worker
        # that much memory, and one stream filling cannot block the other.
        # The files are made this process's own standard output and error
        # for the instant the job is started: that is what a process is
        # given whose output is not redirected. The bytes are kept as they
        # are, and decoded once the job ends with the encoding its console
        # would have used. A program the job starts and leaves running
        # (start /b, a service started by hand) has the files too, as it
        # has on Linux and macOS: it does not keep the run, and what it
        # writes still has somewhere to go once the worker has gone. With
        # pipes, as it was, the worker waited for that program to end before
        # it recorded the run; and a pipe whose reader has gone fails
        # whoever still writes to it, which ends a batch file at its next
        # line (backlog 85).
        $std = Get-VigilStdCall
        $outFile = $null
        $errFile = $null
        $outTask = $null
        $errTask = $null
        try {
            if ($std) {
                $share = [System.IO.FileShare]'ReadWrite, Delete, Inheritable'
                $outFile = New-Object System.IO.FileStream -ArgumentList $rawOut, ([System.IO.FileMode]::Create), ([System.IO.FileAccess]::Write), $share
                $errFile = New-Object System.IO.FileStream -ArgumentList $rawErr, ([System.IO.FileMode]::Create), ([System.IO.FileAccess]::Write), $share
                # What a pipe from the job would have been read with.
                $outEncoding = [Console]::OutputEncoding
                $errEncoding = $outEncoding
                # -11 and -12: this process's standard output and error.
                $was = @($std::GetStdHandle(-11), $std::GetStdHandle(-12))
                # This process's own standard handles are not the job's: for
                # the instant of the start, none of the three is inherited.
                # The job, and what it leaves running, had them too, and a
                # caller that reads vigil run's output through a pipe waited
                # for such a program to end (backlog 86). 1 is the flag that
                # makes a handle inherited.
                $mine = @()
                foreach ($h in @($std::GetStdHandle(-10), $was[0], $was[1])) {
                    $flags = [uint32]0
                    if ($h -ne [IntPtr]::Zero -and $h -ne [IntPtr]-1 -and $std::GetHandleInformation($h, [ref]$flags) -and ($flags -band 1)) {
                        if ($std::SetHandleInformation($h, 1, 0)) { $mine += $h }
                    }
                }
                try {
                    if (-not ($std::SetStdHandle(-11, $outFile.SafeFileHandle.DangerousGetHandle()) -and $std::SetStdHandle(-12, $errFile.SafeFileHandle.DangerousGetHandle()))) {
                        throw 'the files for its output could not be made its standard output and error'
                    }
                    [void]$p.Start()
                }
                finally {
                    [void]$std::SetStdHandle(-11, $was[0])
                    [void]$std::SetStdHandle(-12, $was[1])
                    foreach ($h in $mine) { [void]$std::SetHandleInformation($h, 1, 1) }
                }
            }
            else {
                # Where the two kernel calls cannot be built: through pipes,
                # as before. A program the job leaves running then keeps the
                # run until it ends (24).
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                [void]$p.Start()
            }
        }
        catch { $startError = $_.Exception.InnerException.Message; if (-not $startError) { $startError = $_.Exception.Message } }
        finally {
            # The job has the files by now: they are read by name once it
            # has ended.
            if ($outFile) { $outFile.Dispose() }
            if ($errFile) { $errFile.Dispose() }
        }
        if ($startError) { $reason = "could not start: $startError" }
        else {
            $p.StandardInput.Close()
            if (-not $std) {
                # Both pipes are copied to the files at once, so a job
                # filling one cannot block on the other.
                $outEncoding = $p.StandardOutput.CurrentEncoding
                $errEncoding = $p.StandardError.CurrentEncoding
                $outFile = [System.IO.File]::Open($rawOut, 'Create', 'Write', 'Read')
                $errFile = [System.IO.File]::Open($rawErr, 'Create', 'Write', 'Read')
                $outTask = $p.StandardOutput.BaseStream.CopyToAsync($outFile)
                $errTask = $p.StandardError.BaseStream.CopyToAsync($errFile)
            }
            $state.job_pid = $p.Id
            # The process's own name (cmd.exe for a .cmd file), which is what
            # ownership is checked against before any kill (11.5).
            try { $state.job_name = "$($p.ProcessName).exe" } catch { $state.job_name = [System.IO.Path]::GetFileName($cmd.Program) }
            try { $state.job_start = ConvertTo-VigilEpoch $p.StartTime } catch { $state.job_start = '' }
            # Not written, the job is still waited for, as worker.sh waits.
            try { Write-VigilStateFile -Path $statePath -Fields $state; $stateWritten = $true } catch { }
            # The run ends when the job's own process does (4.3), as on Linux
            # and macOS.
            $p.WaitForExit()
            try { $jobCpu = $p.TotalProcessorTime.TotalSeconds } catch { }
            if ($outTask) {
                try { $outTask.Wait(); $errTask.Wait() }
                finally { $outFile.Dispose(); $errFile.Dispose() }
            }
            $code = "$($p.ExitCode)"
            $outcome = Get-VigilOutcome -ExitCodes $exitCodes -Code $code
            if ($outcome -cne 'succeeded') { $reason = "exit code $code" }
            # The supervisor writes a marker before it stops a run for
            # overrunning max_runtime (11.6): whatever the exit code, it timed out.
            if ([System.IO.File]::Exists($timeoutMarker)) { $outcome = 'timed_out'; $reason = "stopped after max_runtime $maxRuntime" }
        }
    }

    $now = Get-VigilNow
    $duration = $now.Epoch - $started

    # Standard output as UTF-8 text, for the metrics parser and the job log.
    $out = Join-Path $jobLogs "$RunId.out"
    Copy-VigilJobText -Raw $rawOut -Encoding $outEncoding -To $out

    $output = ConvertFrom-VigilJobOutput -Mode $mode -Cap $Script:VigilMetricLinesMax -Path $out
    $events = Get-VigilRunEvents -Parsed $ctx.Parsed -Id $Job -Epoch "$($now.Epoch)" -Outcome $outcome -ExitCode $code `
        -Duration "$duration" -HostName $hostName -Os 'windows' -Output $output

    # Events before the final state (4.3, step 7).
    $stem = "$($now.Epoch)-$Job-$RunId.events"
    # Events that cannot be written are said, in the job's log, and the final
    # state is written all the same: a spool that is full or closed must not
    # cost the run its outcome, as an exception here would (V-06).
    try { Write-VigilFileAtomic -Path (Join-Path $incoming $stem) -Text (($events | ForEach-Object { "$_`n" }) -join '') }
    catch {
        try { [System.IO.File]::AppendAllText($log, "$($now.Iso) $RunId events not written to the spool: this run's metrics are lost ($(($_.Exception.Message -replace '\s+', ' ')))`r`n") } catch { }
    }
    Invoke-VigilFault 'worker.after_spool'

    $state.status = $outcome
    $state.reason = $reason
    $state.ended_epoch = $now.Epoch
    $state.ended_at = $now.Iso
    $state.duration_seconds = $duration
    $state.cpu_seconds = Get-VigilRunCpu -Job $jobCpu
    $state.exit_code = if ($code -ceq '-') { '' } else { $code }
    $state.metric_lines = $output.Lines
    $state.invalid_lines = $output.Invalid
    $state.dropped_lines = $output.Dropped
    $state.spool_file = $stem
    # Said in the job's log when it cannot be written: the state then still
    # says running, and the supervisor takes the outcome from the spool
    # file, under this run's id (11.3).
    $stateLost = $false
    # A later run has the state file: this one was taken for uncertain and
    # replaced (11.4), or concluded by vigil resolve, and its worker lived
    # on. The file is that run's now, with the deadline it is held to, and is
    # left alone: this run's outcome is in its events and in its log. A file
    # that is missing or cannot be read names no run, and is written. Only a
    # run that has written the file can tell: one whose every write failed
    # finds the run before it there.
    $stateTaken = $false
    if ($stateWritten) {
        # A later run's worker may be replacing the file at this moment:
        # looked at again, for half a second at most, before it is taken for
        # a file that cannot be read.
        for ($look = 0; $look -lt 10; $look++) {
            try {
                foreach ($l in [System.IO.File]::ReadAllLines($statePath)) {
                    if ($l -cmatch '^run_id += (.*)$') { $stateTaken = $Matches[1].Trim() -cne $RunId -and $Matches[1].Trim() -cne '' }
                }
                break
            }
            catch [System.IO.FileNotFoundException] { break }
            catch [System.IO.IOException] { Start-Sleep -Milliseconds 50 }
            catch { break }
        }
    }
    if (-not $stateTaken) { try { Write-VigilStateFile -Path $statePath -Fields $state } catch { $stateLost = $true } }
    Invoke-VigilFault 'worker.after_state'
    # The job log (13.1): its output, then how it ended.
    $writer = New-Object System.IO.StreamWriter($log, $true, (New-Object System.Text.UTF8Encoding $false))
    try {
        Write-VigilJobLines -Path $out -Encoding (New-Object System.Text.UTF8Encoding $false) -Prefix "$($now.Iso) $RunId out" -Writer $writer
        Write-VigilJobLines -Path $rawErr -Encoding $errEncoding -Prefix "$($now.Iso) $RunId err" -Writer $writer
        if ($stateLost) { $writer.Write("$($now.Iso) $RunId final state not written (a full disk?): the outcome is in the spool file`r`n") }
        if ($stateTaken) { $writer.Write("$($now.Iso) $RunId final state not written: the job's state file is a later run's (11.4); the outcome is in the spool file`r`n") }
        $cpu = ", cpu $($state.cpu_seconds)s"
        if ($reason) { $writer.Write("$($now.Iso) $RunId run end $outcome ($reason) in ${duration}s$cpu`r`n") }
        else { $writer.Write("$($now.Iso) $RunId run end $outcome in ${duration}s$cpu`r`n") }
    }
    finally { $writer.Dispose() }
    # A program the job left running may have the two raw files open still:
    # they are deleted all the same, as on Linux and macOS, and are gone
    # when it lets go. One that cannot be deleted goes with the logs (13.1).
    foreach ($f in @($out, $rawOut, $rawErr)) {
        if ([System.IO.File]::Exists($f)) { try { [System.IO.File]::Delete($f) } catch { } }
    }
    if ([System.IO.File]::Exists($timeoutMarker)) { [System.IO.File]::Delete($timeoutMarker) }

    # Release the token: close it, then delete it (4.3, step 9).
    $tokenStream.Dispose()
    Remove-VigilRunToken -Token $token -Concluded (-not $stateLost)

    $rc = switch ($outcome) { 'succeeded' { 0 } 'warning' { 1 } 'unknown' { 3 } default { 2 } }
    return @{ Code = $rc; Outcome = $outcome; Reason = $reason; Duration = $duration }
}
