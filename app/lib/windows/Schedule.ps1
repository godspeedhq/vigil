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
    Vigil schedule decisions - Windows PowerShell 5.1 compatible.
.DESCRIPTION
    Decides, for one job at one tick, what the supervisor does about its
    schedule (SPECIFICATION.md 7.9). A pure function of its inputs: nothing
    is read from the clock or written to disk here. Must produce exactly the
    same result as schedule.sh - tests/conformance/schedule holds the shared
    table.

      Get-VigilScheduleDecision -Index <index> -Id <job> -Now <now> -Prev <prev>
                                -Cursor <cursor> -Active <active>
        Now     local time and UTC offset, 2026-10-29T14:00:00+0100
        Prev    the previous tick in the same form, or -
        Cursor  the last slot dealt with: 2026-10-29T13:55:00Z for run_every,
                2026-10-29T20:00:00 (local, no offset) for run_at and cron,
                or -
        Active  - (none), running or queued
      Returns { Decision; Slot; Next; Cursor }. Decision is disabled, new, wait,
      missed, run, queue, skip, or error for malformed input. Slot is the due
      slot or -, Next the next slot after now and the cursor or -, Cursor
      the cursor after this decision (- when deleted), slots in cursor form.

    Times are handled as whole seconds with the same civil-date arithmetic as
    schedule.sh rather than [DateTime], so both accept and reject exactly the
    same input. run_every slots are UTC seconds since the epoch; run_at and
    cron slots are local seconds (the local date and time counted as if it
    were UTC), so a time that occurs twice is one slot.

    Requires Config.ps1 and Effective.ps1.

    Core: the schedule's decision at each tick (7.9) is modelled in
    verification/vigil-lean/Vigil/Schedule.lean, and cron, the calendar and
    the shift (7.2, 7.10) in Cron.lean. A change to them is checked against
    the model by hand; a change to what they promise changes the model in the
    same pull request (CONTRIBUTING.md, "The core").
#>

$Script:VigilScheduleTimePattern = '^([0-9]{4})-([0-9]{2})-([0-9]{2})T([0-9]{2}):([0-9]{2}):([0-9]{2})(Z|[+-][0-9]{4})?$'

# Integer division of non-negative numbers, truncating as bash does.
function Get-VigilQuotient {
    param([long]$A, [long]$B)
    $r = [long]0
    return [Math]::DivRem($A, $B, [ref]$r)
}

# Days since 1970-01-01 of a civil date (Howard Hinnant's days_from_civil,
# for years from 1970).
function Get-VigilCivilDays {
    param([long]$Y, [long]$M, [long]$D)
    if ($M -le 2) { $Y--; $mp = $M + 9 } else { $mp = $M - 3 }
    $era = Get-VigilQuotient $Y 400
    $yoe = $Y - $era * 400
    $doe = $yoe * 365 + (Get-VigilQuotient $yoe 4) - (Get-VigilQuotient $yoe 100) + (Get-VigilQuotient (153 * $mp + 2) 5) + $D - 1
    return $era * 146097 + $doe - 719468
}

# Formats seconds as 2026-10-29T20:00:00, with a Z suffix for UTC.
function Format-VigilSlot {
    param([long]$Seconds, [bool]$Utc)
    $z = (Get-VigilQuotient $Seconds 86400) + 719468
    $era = Get-VigilQuotient $z 146097
    $doe = $z - $era * 146097
    $yoe = Get-VigilQuotient ($doe - (Get-VigilQuotient $doe 1460) + (Get-VigilQuotient $doe 36524) - (Get-VigilQuotient $doe 146096)) 365
    $y = $yoe + $era * 400
    $doy = $doe - (365 * $yoe + (Get-VigilQuotient $yoe 4) - (Get-VigilQuotient $yoe 100))
    $mp = Get-VigilQuotient (5 * $doy + 2) 153
    $d = $doy - (Get-VigilQuotient (153 * $mp + 2) 5) + 1
    if ($mp -lt 10) { $m = $mp + 3 } else { $m = $mp - 9 }
    if ($m -le 2) { $y++ }
    $s = $Seconds % 86400
    $text = '{0:D4}-{1:D2}-{2:D2}T{3:D2}:{4:D2}:{5:D2}' -f $y, $m, $d,
        (Get-VigilQuotient $s 3600), (Get-VigilQuotient ($s % 3600) 60), ($s % 60)
    if ($Utc) { $text += 'Z' }
    return $text
}

# Parses a time into { Kind (offset, utc or local); Secs (UTC seconds for
# offset and utc, local seconds for local); Off (offset seconds) }, or $null.
function ConvertFrom-VigilScheduleTime {
    param([string]$Text)
    $m = [regex]::Match($Text, $Script:VigilScheduleTimePattern)
    if (-not $m.Success) { return $null }
    $g = $m.Groups
    $y = [long]$g[1].Value; $mo = [long]$g[2].Value; $d = [long]$g[3].Value
    $hh = [long]$g[4].Value; $mi = [long]$g[5].Value; $ss = [long]$g[6].Value
    if ($y -lt 1970 -or $mo -lt 1 -or $mo -gt 12 -or $d -lt 1 -or $d -gt 31 -or
        $hh -gt 23 -or $mi -gt 59 -or $ss -gt 59) {
        return $null
    }
    $secs = (Get-VigilCivilDays $y $mo $d) * 86400 + $hh * 3600 + $mi * 60 + $ss
    $zone = $g[7].Value
    if ($zone -ceq '') { return @{ Kind = 'local'; Secs = $secs; Off = [long]0 } }
    if ($zone -ceq 'Z') { return @{ Kind = 'utc'; Secs = $secs; Off = [long]0 } }
    $off = [long]$zone.Substring(1, 2) * 3600 + [long]$zone.Substring(3, 2) * 60
    if ($zone[0] -ceq '-') { $off = -$off }
    return @{ Kind = 'offset'; Secs = $secs - $off; Off = $off }
}

# Seconds in a validated duration such as 30s, 5m, 2h or 7d.
function ConvertFrom-VigilDuration {
    param([string]$Text)
    $n = [long]$Text.Substring(0, $Text.Length - 1)
    switch -CaseSensitive ([string]$Text[$Text.Length - 1]) {
        's' { return $n }
        'm' { return $n * 60 }
        'h' { return $n * 3600 }
        'd' { return $n * 86400 }
    }
}

# --- cron (7.10) ---------------------------------------------------------------
# Standard five-field cron and its @ shorthands, nothing else. A field
# becomes a string of 0 and 1, one character per value from 0, so a value v
# is in the field when its character v is '1'.

# Field $Field with values $Lo to $Hi; $Names names the values from $Lo up,
# or is empty. Returns @{ Bits } or @{ Error }.
function ConvertFrom-VigilCronField {
    param([string]$Field, [int]$Lo, [int]$Hi, [string[]]$Names)
    $bits = ('0' * ($Hi + 1)).ToCharArray()
    # Said as schedule.sh says it: it said "has something that is not a value:
    # ''" (vigil-lean discovery, finding 2).
    if ($Field.StartsWith(',') -or $Field.EndsWith(',') -or $Field.Contains(',,')) { return @{ Error = "has an empty item: '$Field'" } }
    # Digits as a number, or Hi + 1 when they are more than nine without
    # their leading zeros: beyond the range, as a value, and as a step,
    # one that takes nothing past the first value. [int] threw on one too
    # large for 32 bits, and pre-flight showed PowerShell's own error
    # (vigil-lean discovery, finding 1).
    $number = { param([string]$Digits) $d = $Digits.TrimStart('0'); if ($d.Length -gt 9) { $Hi + 1 } elseif ($d) { [int]$d } else { 0 } }
    foreach ($item in $Field.Split(',')) {
        $step = 1
        $base = $item
        $slash = $item.IndexOf('/')
        if ($slash -ge 0) {
            $s = $item.Substring($slash + 1)
            $base = $item.Substring(0, $slash)
            if ($s -cnotmatch '^[0-9]+$') { return @{ Error = "has a step that is not a number: '$item'" } }
            $step = & $number $s
            if ($step -lt 1) { return @{ Error = "has a step below 1: '$item'" } }
        }
        if ($base -ceq '*') { $ends = @("$Lo", "$Hi") }
        elseif ($base -cmatch '^(.+)-(.+)$') { $ends = @($Matches[1], $Matches[2]) }
        elseif ($slash -ge 0) { $ends = @($base, "$Hi") }  # 5/15: from 5 to the end, every 15
        else { $ends = @($base, $base) }
        $v = @()
        foreach ($n in $ends) {
            if ($n -cmatch '^[0-9]+$') { $v += & $number $n }
            elseif ($n -cmatch '^[a-zA-Z]+$' -and $Names -and [Array]::IndexOf($Names, $n.ToLowerInvariant()) -ge 0) {
                $v += $Lo + [Array]::IndexOf($Names, $n.ToLowerInvariant())
            }
            else { return @{ Error = "has something that is not a value: '$item'" } }
        }
        if ($v[0] -lt $Lo -or $v[1] -gt $Hi -or $v[0] -gt $v[1]) { return @{ Error = "has a value outside $Lo-${Hi}: '$item'" } }
        for ($a = $v[0]; $a -le $v[1]; $a += $step) { $bits[$a] = '1' }
    }
    return @{ Bits = -join $bits }
}

# ConvertFrom-VigilCron <expression> returns @{ Min; Hour; Dom; Mon (index
# 1-12); Dow (0-6, Sunday 0; 7 is Sunday too); DomStar; DowStar: whether
# that field starts with *, which decides how the two day fields combine },
# or @{ Error }: the rest of a sentence that starts "'cron' ", when the
# expression is not standard cron or names no real date.
function ConvertFrom-VigilCron {
    param([string]$Text)
    $expr = $Text
    switch -CaseSensitive ($Text) {
        { $_ -ceq '@yearly' -or $_ -ceq '@annually' } { $expr = '0 0 1 1 *' }
        '@monthly' { $expr = '0 0 1 * *' }
        '@weekly' { $expr = '0 0 * * 0' }
        { $_ -ceq '@daily' -or $_ -ceq '@midnight' } { $expr = '0 0 * * *' }
        '@hourly' { $expr = '0 * * * *' }
        '@reboot' { return @{ Error = 'cannot be @reboot: a job runs at its times' } }
    }
    if ($expr.StartsWith('@')) { return @{ Error = "has an unknown shorthand '$Text': use five fields, or @hourly, @daily, @weekly, @monthly or @yearly" } }
    $parts = @($expr.Split([char[]]@(' ', "`t"), [System.StringSplitOptions]::RemoveEmptyEntries))
    if ($parts.Count -ne 5) { return @{ Error = "needs five fields, minute hour day-of-month month day-of-week: '$Text'" } }
    $c = @{}
    $f = ConvertFrom-VigilCronField $parts[0] 0 59 @(); if ($f.Error) { return $f }; $c.Min = $f.Bits
    $f = ConvertFrom-VigilCronField $parts[1] 0 23 @(); if ($f.Error) { return $f }; $c.Hour = $f.Bits
    $f = ConvertFrom-VigilCronField $parts[2] 1 31 @(); if ($f.Error) { return $f }; $c.Dom = $f.Bits
    $f = ConvertFrom-VigilCronField $parts[3] 1 12 @('jan', 'feb', 'mar', 'apr', 'may', 'jun', 'jul', 'aug', 'sep', 'oct', 'nov', 'dec'); if ($f.Error) { return $f }; $c.Mon = $f.Bits
    $f = ConvertFrom-VigilCronField $parts[4] 0 7 @('sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat'); if ($f.Error) { return $f }
    # 7 is Sunday as well as 0.
    $dow = $f.Bits
    if ($dow[7] -ceq '1') { $dow = '1' + $dow.Substring(1) }
    $c.Dow = $dow.Substring(0, 7)
    $c.DomStar = $parts[2].StartsWith('*')
    $c.DowStar = $parts[4].StartsWith('*')
    # A day of the month that no chosen month has (30 February) never runs.
    if ($c.DowStar -and -not $c.DomStar) {
        $last = @(0, 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31)
        for ($m = 1; $m -le 12; $m++) {
            if ($c.Mon[$m] -cne '1') { continue }
            for ($d = 1; $d -le $last[$m]; $d++) { if ($c.Dom[$d] -ceq '1') { return $c } }
        }
        return @{ Error = "matches no real date: '$Text'" }
    }
    return $c
}

# Whether local day $Day (days since 1970-01-01) matches the job's cron days:
# its month, and its day of the month and of the week. When both day fields
# are restricted, either may match, as cron has it; otherwise both must.
function Test-VigilCronDay {
    param($Cron, [long]$Day)
    $z = $Day + 719468
    $era = Get-VigilQuotient $z 146097
    $doe = $z - $era * 146097
    $yoe = Get-VigilQuotient ($doe - (Get-VigilQuotient $doe 1460) + (Get-VigilQuotient $doe 36524) - (Get-VigilQuotient $doe 146096)) 365
    $doy = $doe - (365 * $yoe + (Get-VigilQuotient $yoe 4) - (Get-VigilQuotient $yoe 100))
    $mp = Get-VigilQuotient (5 * $doy + 2) 153
    $d = $doy - (Get-VigilQuotient (153 * $mp + 2) 5) + 1
    if ($mp -lt 10) { $m = $mp + 3 } else { $m = $mp - 9 }
    $w = [int](($Day + 4) % 7)
    if ($Cron.Mon[[int]$m] -cne '1') { return $false }
    $dom = $Cron.Dom[[int]$d] -ceq '1'
    $dow = $Cron.Dow[$w] -ceq '1'
    if ($Cron.DomStar -or $Cron.DowStar) { return ($dom -and $dow) }
    return ($dom -or $dow)
}

# The first cron slot after local seconds $Now, or -1. Looks up to four
# years ahead: 29 February is within them.
function Get-VigilCronNext {
    param($Cron, [long]$Now)
    $t = (Get-VigilQuotient $Now 60) * 60 + 60
    $day = Get-VigilQuotient $t 86400
    $h = [int](Get-VigilQuotient ($t % 86400) 3600)
    $m = [int](Get-VigilQuotient ($t % 3600) 60)
    for ($k = 0; $k -lt 1462; $k++) {
        if (Test-VigilCronDay $Cron $day) {
            for ($hh = $h; $hh -le 23; $hh++) {
                if ($Cron.Hour[$hh] -cne '1') { continue }
                $mm = if ($hh -eq $h) { $m } else { 0 }
                for (; $mm -le 59; $mm++) {
                    if ($Cron.Min[$mm] -ceq '1') { return [long]($day * 86400 + $hh * 3600 + $mm * 60) }
                }
            }
        }
        $day++; $h = 0; $m = 0
    }
    return [long]-1
}

# The latest cron slot at or before local seconds $Now, or -1. Looks up to
# four years back.
function Get-VigilCronLatest {
    param($Cron, [long]$Now)
    $t = (Get-VigilQuotient $Now 60) * 60
    $day = Get-VigilQuotient $t 86400
    $h = [int](Get-VigilQuotient ($t % 86400) 3600)
    $m = [int](Get-VigilQuotient ($t % 3600) 60)
    for ($k = 0; $k -lt 1462 -and $day -ge 0; $k++) {
        if (Test-VigilCronDay $Cron $day) {
            for ($hh = $h; $hh -ge 0; $hh--) {
                if ($Cron.Hour[$hh] -cne '1') { continue }
                $mm = if ($hh -eq $h) { $m } else { 59 }
                for (; $mm -ge 0; $mm--) {
                    if ($Cron.Min[$mm] -ceq '1') { return [long]($day * 86400 + $hh * 3600 + $mm * 60) }
                }
            }
        }
        $day--; $h = 23; $m = 59
    }
    return [long]-1
}

# How far a run_every job's slots are shifted from the epoch's multiples (7.2):
# FNV-1a of its id, in seconds, below the interval and below 5 minutes. The
# same id always gets the same shift, on every host, so jobs due together
# start over a few minutes instead of at the same second.
$Script:VigilSpreadMax = [long]300
function Get-VigilScheduleShift {
    param([string]$Id, [long]$Every)
    $w = [Math]::Min($Every, $Script:VigilSpreadMax)
    if ($w -le 1) { return [long]0 }
    $h = [uint64]2166136261
    foreach ($b in [System.Text.Encoding]::ASCII.GetBytes($Id)) { $h = (($h -bxor [uint64]$b) * [uint64]16777619) % [uint64]4294967296 }
    return [long]($h % [uint64]$w)
}

# The latest run_every slot at or before $T: slots are the shift plus whole
# intervals since the epoch.
function Get-VigilEverySlot {
    param($Job, [long]$T)
    return (Get-VigilQuotient ($T - $Job.Shift) $Job.Every) * $Job.Every + $Job.Shift
}

# A job's effective schedule settings, or $null when the job does not exist.
function Get-VigilScheduleJob {
    param([Parameter(Mandatory = $true)]$Index, [Parameter(Mandatory = $true)][string]$Id)

    if (-not $Index.Sections.ContainsKey("job.$Id")) { return $null }
    $job = @{
        Every   = [long]0
        Shift   = [long]0
        Cron    = $null
        Times   = New-Object 'System.Collections.Generic.List[long]'
        Mask    = '1111111'
        Window  = [long]0
        Overlap = 'skip'
        Enabled = 'true'
        Tick    = [long]60
    }
    $trim = [char[]]@(' ', "`t")
    foreach ($row in (Get-VigilEffectiveJob -Index $Index -Id $Id)) {
        switch -CaseSensitive ($row.Key) {
            'run_every' { $job.Every = ConvertFrom-VigilDuration $row.Value }
            'cron' {
                # Validated already; a parse that fails leaves no slots.
                $c = ConvertFrom-VigilCron $row.Value
                if (-not $c.Error) { $job.Cron = $c }
            }
            'late_start_window' { $job.Window = ConvertFrom-VigilDuration $row.Value }
            'overlap' { $job.Overlap = $row.Value }
            'enabled' { $job.Enabled = $row.Value }
            'run_at' {
                foreach ($item in $row.Value.Split(',')) {
                    $t = $item.Trim($trim)
                    $job.Times.Add([long]$t.Substring(0, 2) * 3600 + [long]$t.Substring(3, 2) * 60)
                }
                $job.Times.Sort()
            }
            'run_on_days' {
                # A character per weekday, Sunday first.
                $mask = '0000000'.ToCharArray()
                foreach ($item in $row.Value.Split(',')) {
                    $k = @('sun', 'mon', 'tue', 'wed', 'thu', 'fri', 'sat').IndexOf($item.Trim($trim).ToLowerInvariant())
                    $mask[$k] = '1'
                }
                $job.Mask = -join $mask
            }
        }
    }
    $tick = Get-VigilIndexValue -Index $Index -Section 'scheduler' -Key 'tick'
    if ($tick.Found) { $job.Tick = ConvertFrom-VigilDuration $tick.Value }
    if ($job.Every -gt 0) { $job.Shift = Get-VigilScheduleShift -Id $Id -Every $job.Every }
    return $job
}

# Whether day number $Day (days since 1970-01-01, a Thursday) is allowed.
function Test-VigilScheduleDay {
    param($Job, [long]$Day)
    return $Job.Mask[[int](($Day + 4) % 7)] -ceq '1'
}

# The latest slot at or before $Now (schedule seconds), or -1. $Off is the UTC
# offset, used for the local day of run_every slots. Looks back eight days:
# every allowed weekday is within a week.
function Get-VigilLatestSlot {
    param($Job, [long]$Now, [long]$Off)
    if ($Job.Cron) { return Get-VigilCronLatest $Job.Cron $Now }
    $every = $Job.Every
    if ($every -gt 0) {
        $c = Get-VigilEverySlot $Job $Now
        for ($k = 0; $k -lt 8; $k++) {
            $day = Get-VigilQuotient ($c + $Off) 86400
            if (Test-VigilScheduleDay $Job $day) { return $c }
            # The last slot before that local day began.
            $c = Get-VigilEverySlot $Job ($day * 86400 - $Off - 1)
        }
    }
    else {
        $day = Get-VigilQuotient $Now 86400
        for ($k = 0; $k -lt 8; $k++) {
            if (Test-VigilScheduleDay $Job $day) {
                for ($i = $Job.Times.Count - 1; $i -ge 0; $i--) {
                    $c = $day * 86400 + $Job.Times[$i]
                    if ($c -le $Now) { return $c }
                }
            }
            $day--
        }
    }
    return [long]-1
}

# The first slot after $Now (schedule seconds), or -1.
function Get-VigilNextSlot {
    param($Job, [long]$Now, [long]$Off)
    if ($Job.Cron) { return Get-VigilCronNext $Job.Cron $Now }
    $every = $Job.Every
    if ($every -gt 0) {
        $c = (Get-VigilEverySlot $Job $Now) + $every
        for ($k = 0; $k -lt 8; $k++) {
            $day = Get-VigilQuotient ($c + $Off) 86400
            if (Test-VigilScheduleDay $Job $day) { return $c }
            # The first slot once the next local day begins.
            $c = (Get-VigilEverySlot $Job (($day + 1) * 86400 - $Off - 1)) + $every
        }
    }
    else {
        $day = Get-VigilQuotient $Now 86400
        for ($k = 0; $k -lt 8; $k++) {
            if (Test-VigilScheduleDay $Job $day) {
                foreach ($t in $Job.Times) {
                    $c = $day * 86400 + $t
                    if ($c -gt $Now) { return $c }
                }
            }
            $day++
        }
    }
    return [long]-1
}

function Get-VigilScheduleDecision {
    param(
        [Parameter(Mandatory = $true)]$Index,
        [Parameter(Mandatory = $true)][string]$Id,
        [string]$Now, [string]$Prev, [string]$Cursor, [string]$Active,
        $Job
    )

    $result = @{ Decision = 'error'; Slot = '-'; Next = '-'; Cursor = '-' }

    if ($null -eq $Job) { $Job = Get-VigilScheduleJob -Index $Index -Id $Id }
    if ($null -eq $Job) { return $result }
    $utc = $Job.Every -gt 0
    $kind = if ($utc) { 'utc' } else { 'local' }

    $t = ConvertFrom-VigilScheduleTime $Now
    if ($null -eq $t -or $t.Kind -cne 'offset') { return $result }
    $nowE = $t.Secs
    $nowOff = $t.Off
    $nowS = if ($utc) { $nowE } else { $nowE + $nowOff }

    $prevE = $null
    $prevS = $null
    if ($Prev -cne '-') {
        $t = ConvertFrom-VigilScheduleTime $Prev
        if ($null -eq $t -or $t.Kind -cne 'offset') { return $result }
        $prevE = $t.Secs
        $prevS = if ($utc) { $prevE } else { $prevE + $t.Off }
    }
    $cur = $null
    if ($Cursor -cne '-') {
        $t = ConvertFrom-VigilScheduleTime $Cursor
        if ($null -eq $t -or $t.Kind -cne $kind) { return $result }
        $cur = $t.Secs
    }
    if ($Active -cne '-' -and $Active -cne 'running' -and $Active -cne 'queued') { return $result }

    if ($Job.Enabled -ceq 'false') {
        $result.Decision = 'disabled'
        return $result
    }

    # The next slot that can run: after now and after the cursor, so a clock
    # set back does not report a slot that will be passed over.
    $from = if ($null -ne $cur -and $cur -gt $nowS) { $cur } else { $nowS }
    $next = Get-VigilNextSlot $Job $from $nowOff
    if ($next -ge 0) { $result.Next = Format-VigilSlot $next $utc }

    if ($null -eq $cur) {
        $result.Decision = 'new'
        $result.Cursor = Format-VigilSlot $nowS $utc
        return $result
    }

    $slot = Get-VigilLatestSlot $Job $nowS $nowOff
    if ($slot -lt 0 -or $slot -le $cur) {
        $result.Decision = 'wait'
        $result.Cursor = $Cursor
        return $result
    }
    $result.Slot = Format-VigilSlot $slot $utc
    # Every decision from here on moves the cursor to the slot.
    $result.Cursor = $result.Slot

    # Ticking normally and the slot came after the previous tick: this is the
    # first tick at or after it. Otherwise the late-start window applies.
    $onTime = $false
    if ($null -ne $prevE -and $nowE -ge $prevE -and ($nowE - $prevE) -le 2 * $Job.Tick -and $slot -gt $prevS) {
        $onTime = $true
    }
    else {
        $age = if ($utc) { $nowE - $slot } else { $nowS - $slot }
        if ($age -le $Job.Window) { $onTime = $true }
    }

    if (-not $onTime) { $result.Decision = 'missed' }
    elseif ($Active -ceq '-') { $result.Decision = 'run' }
    elseif ($Active -ceq 'running' -and $Job.Overlap -ceq 'queue_one') { $result.Decision = 'queue' }
    else { $result.Decision = 'skip' }
    return $result
}

# The minute of the next 24 hours at which the most enabled jobs start (8,
# 16.4); $Now as for Get-VigilScheduleDecision. Returns @{ Count; At; Runs }:
# At is that minute's local time as HH:MM, the earliest of equals; Count is 0
# when nothing is scheduled; Runs is each enabled job's number of runs in
# those 24 hours. A job counts once per minute in the busiest minute. Local
# slots are taken at the current UTC offset. run_every slots are stepped through inline: one
# every minute is 1440 of them, too many for a function call each.
# The jobs named in $Skip are left out: those the configuration is refused
# for. They will not run, and a setting that did not pass validation is
# not one to work a schedule out from: for a run_every that is no
# duration, pre-flight showed PowerShell's own error above its own
# message (backlog 86).
function Get-VigilScheduleBusiest {
    param([Parameter(Mandatory = $true)]$Index, [Parameter(Mandatory = $true)][string]$Now, [string[]]$Skip = @())
    $none = @{ Count = 0; At = ''; Runs = @{} }
    $n = ConvertFrom-VigilScheduleTime $Now
    if (-not $n) { return $none }
    $nowE = [long]$n.Secs
    $off = [long]$n.Off
    $end = $nowE + 86400
    $base = [Math]::Floor($nowE / 60)
    $bucket = @{}
    $runs = @{}
    foreach ($name in @($Index.Sections.Keys)) {
        if (-not $name.StartsWith('job.', [System.StringComparison]::Ordinal)) { continue }
        if ($Skip -ccontains $name.Substring(4)) { continue }
        $job = Get-VigilScheduleJob -Index $Index -Id $name.Substring(4)
        if (-not $job -or $job.Enabled -cne 'true') { continue }
        $last = [long]-1
        $count = 0
        if ($job.Every -gt 0) {
            $every = [long]$job.Every
            $c = (Get-VigilEverySlot $job $nowE) + $every
            while ($c -lt $end) {
                $idx = [long]([Math]::Floor($c / 60) - $base)
                $day = [long][Math]::Floor(($c + $off) / 86400)
                if ($job.Mask[[int](($day + 4) % 7)] -ceq '1') {
                    $count++
                    if ($idx -ne $last) {
                        $bucket[$idx] = 1 + $(if ($bucket.ContainsKey($idx)) { $bucket[$idx] } else { 0 })
                        $last = $idx
                    }
                }
                $c += $every
            }
        }
        elseif ($job.Cron -or $job.Times.Count -gt 0) {
            $c = $nowE + $off
            while ($true) {
                $slot = Get-VigilNextSlot $job $c $off
                if ($slot -lt 0 -or ($slot - $off) -ge $end) { break }
                $c = $slot
                $count++
                $idx = [long]([Math]::Floor(($c - $off) / 60) - $base)
                if ($idx -ne $last) {
                    $bucket[$idx] = 1 + $(if ($bucket.ContainsKey($idx)) { $bucket[$idx] } else { 0 })
                    $last = $idx
                }
            }
        }
        $runs[$name.Substring(4)] = $count
    }
    $best = 0
    $bidx = [long]-1
    foreach ($k in ($bucket.Keys | Sort-Object)) {
        if ($bucket[$k] -gt $best) { $best = $bucket[$k]; $bidx = $k }
    }
    if ($bidx -lt 0) { return @{ Count = 0; At = ''; Runs = $runs } }
    $text = Format-VigilSlot -Seconds ((($base + $bidx) * 60) + $off) -Utc $false
    return @{ Count = $best; At = $text.Substring(11, 5); Runs = $runs }
}

# Splits a decisions-table line into its eight columns, as bash `read` does:
# blank lines and # comments give $null.
function Split-VigilScheduleRow {
    param([string]$Line)
    $fields = $Line.Trim(" `t`r".ToCharArray()) -split '[ \t]+'
    if ($fields[0] -ceq '' -or $fields[0].StartsWith('#')) { return $null }
    $cols = New-Object 'string[]' 8
    for ($i = 0; $i -lt 8; $i++) { $cols[$i] = if ($i -lt $fields.Count) { $fields[$i] } else { '' } }
    return ,$cols
}

# Reads a decisions table - one row per tick, whitespace-separated:
#   <job> <now> <prev> <cursor> <active> <decision> <slot> <next>
# blank lines and # comments ignored - and prints each row with the last
# three columns computed, single-space separated.
function Format-VigilScheduleTableDump {
    param([Parameter(Mandatory = $true)]$Parsed, [Parameter(Mandatory = $true)][string]$Path)

    $index = New-VigilConfigIndex -Parsed $Parsed
    $jobs = New-Object System.Collections.Hashtable  # case-sensitive, unlike @{}
    $sb = New-Object System.Text.StringBuilder
    foreach ($line in [System.IO.File]::ReadAllLines($Path)) {
        $c = Split-VigilScheduleRow $line
        if ($null -eq $c) { continue }
        if (-not $jobs.ContainsKey($c[0])) { $jobs[$c[0]] = Get-VigilScheduleJob -Index $index -Id $c[0] }
        $d = Get-VigilScheduleDecision -Index $index -Id $c[0] -Now $c[1] -Prev $c[2] -Cursor $c[3] -Active $c[4] -Job $jobs[$c[0]]
        [void]$sb.Append("$($c[0]) $($c[1]) $($c[2]) $($c[3]) $($c[4]) $($d.Decision) $($d.Slot) $($d.Next)`n")
    }
    return $sb.ToString()
}
