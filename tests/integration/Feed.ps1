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
    Integration test: the feed backend (SPECIFICATION.md 15.3) on Windows.
.DESCRIPTION
    The webhook's changes, written as an Atom feed: well-formed, with what
    RFC 4287 requires, an entry when a job's run ends differently from its
    last one and none otherwise, at most 'entries' of them, and never one
    twice, even when the sender stops after writing the feed. Twin of
    feed.sh.

    Exit code: 0 all passed, 1 any failed.
#>

$ErrorActionPreference = 'Continue'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$repo = Split-Path -Parent (Split-Path -Parent $here)
$vigil = Join-Path $repo 'app\vigil.ps1'
# A sender at every tick with anything in the spool (22.4.8); precheck
# refuses it, so it is left out of precheck.
$env:VIGIL_TEST_SENDER_BATCH = '0'
$root = Join-Path ([System.IO.Path]::GetTempPath()) "vigil-feed.$PID"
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
    param([string[]]$Arguments, [string]$At = $root)
    $batch = $env:VIGIL_TEST_SENDER_BATCH
    if ($Arguments[0] -ceq 'precheck') { $env:VIGIL_TEST_SENDER_BATCH = $null }
    try { $out = & $shell -NoProfile -ExecutionPolicy Bypass -File $vigil -Root $At @Arguments 2>&1; $code = $LASTEXITCODE }
    finally { $env:VIGIL_TEST_SENDER_BATCH = $batch }
    return @{ Code = $code; Output = @($out | ForEach-Object { "$_" }) }
}

function Wait-Senders {
    $locks = Join-Path $root 'state\locks'
    for ($i = 0; $i -lt 120; $i++) {
        if (-not (Get-ChildItem -LiteralPath $locks -Filter 'vigil_sender.*' -ErrorAction SilentlyContinue)) { return }
        Start-Sleep -Milliseconds 500
    }
}

# A run of job $Job that exits $Rc, then a tick and its sender.
function Invoke-Run {
    param([string]$Job, [string]$Rc)
    [System.IO.File]::WriteAllText((Join-Path $root "rc.$Job"), "$Rc`r`n")
    [void](Invoke-Vigil @('run', $Job))
    [void](Invoke-Vigil @('supervise', '--once'))
    Wait-Senders
}

# The feed read as Atom: @{ Bad; Id; Title; Entries }, each entry
# @{ Id; Title; Category; First } (the content's first line, a | and its
# type). Bad says why when it is not well-formed or misses what RFC 4287
# requires.
function Get-Atom {
    $r = @{ Bad = ''; Id = ''; Title = ''; Entries = @() }
    $x = New-Object System.Xml.XmlDocument
    try { $x.Load($feed) } catch { $r.Bad = "parse: $($_.Exception.Message)"; return $r }
    $ns = New-Object System.Xml.XmlNamespaceManager $x.NameTable
    $ns.AddNamespace('a', 'http://www.w3.org/2005/Atom')
    $f = $x.SelectSingleNode('/a:feed', $ns)
    if (-not $f) { $r.Bad = 'root'; return $r }
    foreach ($k in @('id', 'title', 'updated', 'author/a:name')) {
        $n = $f.SelectSingleNode("a:$k", $ns)
        if (-not $n -or -not $n.InnerText.Trim()) { $r.Bad = "feed $k"; return $r }
    }
    $t = '^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$'
    if ($f.SelectSingleNode('a:updated', $ns).InnerText -cnotmatch $t) { $r.Bad = 'updated'; return $r }
    $r.Id = $f.SelectSingleNode('a:id', $ns).InnerText
    $r.Title = $f.SelectSingleNode('a:title', $ns).InnerText
    $r.Entries = @(foreach ($e in $f.SelectNodes('a:entry', $ns)) {
            foreach ($k in @('id', 'title', 'updated', 'content')) {
                if (-not $e.SelectSingleNode("a:$k", $ns)) { $r.Bad = "entry $k" }
            }
            if ($e.SelectSingleNode('a:updated', $ns).InnerText -cnotmatch $t) { $r.Bad = 'entry updated' }
            $c = $e.SelectSingleNode('a:category', $ns)
            @{
                Id = $e.SelectSingleNode('a:id', $ns).InnerText
                Title = $e.SelectSingleNode('a:title', $ns).InnerText
                Category = $(if ($c) { $c.GetAttribute('term') } else { '' })
                First = "$(($e.SelectSingleNode('a:content', $ns).InnerText -split '<br>')[0])|$($e.SelectSingleNode('a:content', $ns).GetAttribute('type'))"
            }
        })
    return $r
}
function Get-Entries { [string]@((Get-Atom).Entries).Count }
function Get-Newest { @((Get-Atom).Entries)[0].Title }

Write-Host "PowerShell $($PSVersionTable.PSVersion)"
foreach ($d in @('config', 'scripts')) { [void](New-Item -ItemType Directory -Force -Path (Join-Path $root $d)) }
$root = (Resolve-Path -LiteralPath $root).ProviderPath
$feed = Join-Path $root 'feed\changes.atom'

try {
    Set-Content -LiteralPath (Join-Path $root 'scripts\rc.cmd') -Encoding ASCII -Value @('@echo off', 'set /p rc=<"%~1"', 'exit /b %rc%')
    $cfg = Join-Path $root 'config\vigil.config'
    # The jobs are run by hand, never by their schedule: with run_every = 1h
    # a slot came due when the suite ran across the top of an hour, the tick
    # ran the job itself, with no exit code to read yet, and its "first
    # run" was no longer the first.
    [System.IO.File]::WriteAllText($cfg, @"
[vigil]
instance = fd

[scheduler]
tick = 1s

[backend.changes]
type = feed

[job.flaky]
file      = scripts\rc.cmd
arg       = $root\rc.flaky
run_every = 3650d

[job.newbad]
file      = scripts\rc.cmd
arg       = $root\rc.newbad
run_every = 3650d
"@)

    Write-Host '== the configuration'
    Test-Equal 'precheck passes' '0' "$((Invoke-Vigil @('precheck')).Code)"

    Write-Host '== the feed'
    Invoke-Run 'flaky' '0'
    Test-Equal 'written at feed/<name>.atom' 'True' ([string](Test-Path -LiteralPath $feed))
    $a = Get-Atom
    Test-Equal 'well-formed Atom, with what RFC 4287 requires' '' $a.Bad
    Test-Equal 'its title names the instance and host' 'True' ([string]($a.Title -cmatch '^Vigil: fd on \S+$' -and $a.Id -cmatch '^urn:uuid:[0-9a-f-]{36}$'))
    $fid = $a.Id
    # The same id as the bash twin's for the same text (feed.sh checks it too).
    . (Join-Path $repo 'app\lib\windows\Backends.ps1')
    Test-Equal 'its ids, as the bash twin makes them' 'dfcb1a8f-aa0b-8cf0-8e85-6c49d6a632da' (Get-VigilFeedUuid 'feed demo fedora changes')

    Write-Host '== on a change, never twice'
    Test-Equal 'a first success: no entry' '0' (Get-Entries)
    Invoke-Run 'flaky' '0'
    Test-Equal 'a second success: no entry' '0' (Get-Entries)
    Invoke-Run 'flaky' '2'
    Test-Equal 'a failure after a success: an entry' '1' (Get-Entries)
    Test-Equal 'said for a person' 'True' ([string]((Get-Newest) -cmatch '^flaky on \S+ is now failed \(exit code 2\), was succeeded$'))
    $e = @((Get-Atom).Entries)[0]
    Test-Equal 'its outcome as its category' 'failed' $e.Category
    Test-Equal 'its details as HTML, a line each' 'job: flaky|html' $e.First
    Test-Equal 'the HTML escaped as text' 'True' ([string]([System.IO.File]::ReadAllText($feed).Contains('<content type="html">job: flaky&lt;br&gt;')))
    Test-Equal 'its id a UUID, version 8' 'True' ([string]($e.Id -cmatch '^urn:uuid:[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'))
    Invoke-Run 'flaky' '2'
    Test-Equal 'the same failure again: nothing more' '1' (Get-Entries)
    Invoke-Run 'flaky' '0'
    Test-Equal 'the recovery: an entry, newest first' 'True' ([string]((Get-Newest) -cmatch '^flaky on \S+ is now succeeded, was failed$'))
    Invoke-Run 'newbad' '3'
    $titles = @(@((Get-Atom).Entries) | ForEach-Object { $_.Title })
    Test-Equal "a job's first run, failing: an entry" 'True' ([string](@($titles | Where-Object { $_ -cmatch '^newbad on \S+ is now failed \(exit code 3\)$' }).Count -eq 1))
    if (-not ((Get-Newest) -cmatch '^newbad ')) { Write-Host "  (the entries, newest first: $($titles -join ' / '))" }
    Test-Equal 'three entries in all' '3' (Get-Entries)
    Test-Equal 'the feed keeps its id' $fid (Get-Atom).Id
    Test-Equal 'every entry its own id' '3' ([string]@(@((Get-Atom).Entries) | ForEach-Object { $_.Id } | Sort-Object -Unique).Count)

    Write-Host '== the sender stops after writing the feed'
    [System.IO.File]::WriteAllText((Join-Path $root 'rc.flaky'), "2`r`n")
    [void](Invoke-Vigil @('run', 'flaky'))
    $env:VIGIL_FAULT = 'feed.after_write'
    try { [void](Invoke-Vigil @('supervise', '--once')); Wait-Senders }
    finally { Remove-Item Env:\VIGIL_FAULT -ErrorAction SilentlyContinue }
    Test-Equal 'the entry is written' '4' (Get-Entries)
    Test-Equal 'its events are still queued' 'True' ([string](@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\backends\changes') -Filter '*-flaky-*' -ErrorAction SilentlyContinue).Count -gt 0))
    [void](Invoke-Vigil @('supervise', '--once'))
    Wait-Senders
    Test-Equal 'read again: not written twice' '4' (Get-Entries)
    Test-Equal 'the queue is empty' '0' ([string]@(Get-ChildItem -LiteralPath (Join-Path $root 'spool\backends\changes') -ErrorAction SilentlyContinue).Count)
    Test-Equal 'still well-formed' '' (Get-Atom).Bad

    Write-Host '== two changes in one batch'
    [System.IO.File]::WriteAllText((Join-Path $root 'rc.newbad'), "0`r`n")
    [System.IO.File]::WriteAllText((Join-Path $root 'rc.flaky'), "0`r`n")
    [void](Invoke-Vigil @('run', 'newbad'))
    [void](Invoke-Vigil @('run', 'flaky'))
    [void](Invoke-Vigil @('supervise', '--once'))
    Wait-Senders
    Test-Equal 'both written' '6' (Get-Entries)
    # Times are in whole seconds: two runs that end in the same one may come
    # in either order.
    $two = @(@((Get-Atom).Entries) | Select-Object -First 2 | ForEach-Object { $_.Title.Split(' ')[0] } | Sort-Object) -join '|'
    Test-Equal 'both newest' 'flaky|newbad' $two

    Write-Host '== entries'
    [System.IO.File]::WriteAllText($cfg, ([System.IO.File]::ReadAllText($cfg) -replace '(?m)^type = feed\r?$', "type = feed`nentries = 2"))
    Invoke-Run 'flaky' '2'
    Test-Equal 'at most entries, the newest kept' '2' (Get-Entries)
    Test-Equal 'the newest first' 'True' ([string]((Get-Newest) -cmatch '^flaky on \S+ is now failed \(exit code 2\), was succeeded$'))

    Write-Host '== validation'
    $v = Join-Path $root 'v'
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $v 'config'))
    $vcfg = Join-Path $v 'config\vigil.config'
    [System.IO.File]::WriteAllText($vcfg, "[backend.changes]`ntype = feed`n")
    Test-Equal 'a feed needs nothing more' 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -ceq '  no problems' }).Count -gt 0))
    [System.IO.File]::WriteAllText($vcfg, "[backend.changes]`ntype = feed`nentries = 0`n")
    Test-Equal 'entries at least 1' 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -match "'entries' must be a whole number from 1 to 1000: 0 \(E_INTEGER\)" }).Count -gt 0))
    [System.IO.File]::WriteAllText($vcfg, "[backend.changes]`ntype = feed`nentries = 1001`n")
    Test-Equal 'entries at most 1000' 'True' ([string](@((Invoke-Vigil @('precheck') -At $v).Output | Where-Object { $_ -match "'entries' must be a whole number from 1 to 1000: 1001 \(E_INTEGER\)" }).Count -gt 0))
}
finally {
    Start-Sleep -Seconds 1
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "$($script:pass) passed, $($script:fail) failed"
if ($script:fail -gt 0) { exit 1 }
exit 0
