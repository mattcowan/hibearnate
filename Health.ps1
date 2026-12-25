<#
.SYNOPSIS
    What the tray app knows about its own machine: why the laptop slept, and
    whether something is wrong (memory, disk, battery, changed settings).

.DESCRIPTION
    Only defines functions, like BearIcon.ps1: Hibearnate.ps1 dot-sources it,
    and so does .github/scripts/logic-check.ps1, which runs these functions
    with made-up facts in CI. So nothing here may start anything, load the C#
    helper, read the clock, write a file or show a note: the caller passes the
    facts and the time in, and acts on what comes back.

    It uses $Config, ConvertTo-UtcTime, Format-Span and Format-EventText from
    Hibearnate.ps1.
#>

# ---------------------------------------------------------------- events

# Turns Kernel-Power event XML (KernelPowerLog.Read, or a wevtutil export) into
# objects, oldest first.
function ConvertTo-PowerEvents([string[]]$EventXml) {
    @(foreach ($s in $EventXml) {
        $x = [xml]$s
        $data = @{}
        foreach ($d in $x.GetElementsByTagName('Data')) { $data[$d.GetAttribute('Name')] = $d.InnerText }
        $time = $x.GetElementsByTagName('TimeCreated')[0].GetAttribute('SystemTime')
        [pscustomobject]@{
            Id      = [int]$x.GetElementsByTagName('EventID')[0].InnerText
            Time    = $time
            TimeUtc = ConvertTo-UtcTime $time
            Data    = $data
        }
    }) | Sort-Object TimeUtc
}

# ---------------------------------------------------------------- why did it sleep

# The events the sleep report reads: 42 going to sleep or hibernate, 88 heat,
# 107 resumed, 187 a program asked for it, 506 and 507 in and out of Modern
# Standby.
$SleepEventIds = @(42, 88, 107, 187, 506, 507)

# Who asked for one sleep. Returns @{ Key; Text }. Key is one of heat, app
# (this app), program, lid, button, battery, idle, standby, other.
#
# The reason numbers of event 42 are not documented by Microsoft; these are the
# ones that published event tables and real logs agree on. The numbers of event
# 506 are POWER_MONITOR_REQUEST_REASON in winnt.h. The number is always in the
# text, so a wrong or a new one can still be looked up.
function Get-SleepCause($Start, $Events, [datetime[]]$OwnUtc) {
    $near = @($Events | Where-Object { [math]::Abs(($_.TimeUtc - $Start.TimeUtc).TotalSeconds) -le 30 })
    $reason = [string]$Start.Data['Reason']
    $tag = "Kernel-Power $($Start.Id), reason $(if ($reason) { Format-EventText $reason } else { 'not given' })"
    if ($near | Where-Object { $_.Id -eq 88 }) { return @{ Key = 'heat'; Text = "heat (Kernel-Power 88; $tag)" } }
    # Its own request comes before the event, never after it. 60 s, because a
    # driver can hold the transition for a while.
    foreach ($own in $OwnUtc) {
        $after = ($Start.TimeUtc - $own).TotalSeconds
        if ($after -ge -2 -and $after -le 60) { return @{ Key = 'app'; Text = "Hibearnate itself ($tag)" } }
    }
    # 187 names the process that called SetSuspendState.
    $call = $near | Where-Object { $_.Id -eq 187 } | Select-Object -Last 1
    if ($call) {
        $name = @($call.Data.Values | Where-Object { $_ -match '\.exe\s*$' } | ForEach-Object { ($_ -split '[\\/]')[-1] }) | Select-Object -First 1
        $who = if ($name) { "the program $(Format-EventText $name)" } else { 'a program' }
        return @{ Key = 'program'; Text = "$who (Kernel-Power 187; $tag)" }
    }
    $known = if ($Start.Id -eq 42) {
        switch ($reason) {
            '0' { @{ Key = 'lid'; Text = 'the lid or the power button' } }
            '2' { @{ Key = 'battery'; Text = 'a low battery' } }
            '4' { @{ Key = 'program'; Text = 'a program' } }
            '6' { @{ Key = 'standby'; Text = 'the time in standby' } }
            '7' { @{ Key = 'idle'; Text = 'the Windows idle timer' } }
        }
    } else {
        switch ($reason) {
            '1'  { @{ Key = 'button'; Text = 'the power button' } }
            '12' { @{ Key = 'idle'; Text = 'the Windows idle timer' } }
            '14' { @{ Key = 'button'; Text = 'the sleep button' } }
            '15' { @{ Key = 'lid'; Text = 'the lid' } }
            '21' { @{ Key = 'idle'; Text = 'the Windows idle timer' } }
            '23' { @{ Key = 'heat'; Text = 'heat' } }
        }
    }
    if ($known) { return @{ Key = $known.Key; Text = "$($known.Text) ($tag)" } }
    return @{ Key = 'other'; Text = "an unknown cause ($tag)" }
}

# Somebody was there for this wake. 107 (out of hibernate) counts always: a
# hibernated laptop comes on because of the power button or the lid. 507 comes
# also when nobody is there (a charger was plugged in, a notification lit the
# screen), so only its user reasons count: power button, user input, session
# unlock, sleep button, lid, and the input devices.
function Test-UserWake($Wake) {
    if ($Wake.Id -eq 107) { return $true }
    return @('1', '4', '10', '14', '15', '31', '32', '33', '34', '36', '37', '50') -contains [string]$Wake.Data['Reason']
}

# The sleeps in the events, oldest first. Standby that turns into a hibernate
# after its time is one sleep. Each has:
#   Time, TimeUtc   the event that started it
#   Kind            'hibernate', 'standby' or 'sleep'
#   Cause, Text     see Get-SleepCause
#   AwakeSeconds    how long the laptop was awake before it, or $null when the
#                   wake before it is not in these events
#   UserWake        somebody was there for that wake
#   WokeUtc         when it ended, or $null
function ConvertTo-Sleeps([string[]]$EventXml, [datetime[]]$OwnUtc) {
    $events = @(ConvertTo-PowerEvents $EventXml)
    $open = $null
    $wake = $null
    foreach ($e in $events) {
        if ($e.Id -eq 42 -or $e.Id -eq 506) {
            if ($open) {
                # The same sleep: both events of one transition, or standby
                # that turns into a hibernate later.
                $close = ($e.TimeUtc - $open.TimeUtc).TotalSeconds -le 60
                if ($close -or ($e.Id -eq 42 -and $open.Kind -eq 'standby')) {
                    if ($e.Id -eq 42) { $open.Kind = 'hibernate' }
                    if ($close -and $open.Cause -eq 'other') {
                        $cause = Get-SleepCause $e $events $OwnUtc
                        $open.Cause = $cause.Key
                        $open.Text = $cause.Text
                    }
                    continue
                }
                # A wake with no event, for example after the power went off.
                # Nothing says when it was, so the next sleep has no wake time.
                $open
                $open = $null
                $wake = $null
            }
            $cause = Get-SleepCause $e $events $OwnUtc
            $open = [pscustomobject]@{
                Time         = $e.Time
                TimeUtc      = $e.TimeUtc
                # 5 is PowerSystemHibernate in SYSTEM_POWER_STATE.
                Kind         = if ($e.Id -eq 506) { 'standby' } elseif ($e.Data['TargetState'] -eq '5' -or $e.Data['EffectiveState'] -eq '5') { 'hibernate' } else { 'sleep' }
                Cause        = $cause.Key
                Text         = $cause.Text
                AwakeSeconds = if ($wake) { [int]($e.TimeUtc - $wake.TimeUtc).TotalSeconds } else { $null }
                UserWake     = [bool]($wake -and (Test-UserWake $wake))
                WokeUtc      = $null
            }
        } elseif ($e.Id -eq 107 -or $e.Id -eq 507) {
            if ($open) { $open.WokeUtc = $e.TimeUtc; $open; $open = $null }
            # 107 and then 507 is one wake, and the first one says when. The
            # second one can say who, so keep a user reason.
            if ($wake -and ($e.TimeUtc - $wake.TimeUtc).TotalSeconds -le 10) { if (Test-UserWake $e) { $wake.Id = 107 } }
            else { $wake = $e }
        }
    }
    if ($open) { $open }
}

# The laptop went to sleep again right after somebody woke it, and it was not
# that person: the lid and the buttons are theirs.
function Test-Resleep($Sleep) {
    return $null -ne $Sleep.AwakeSeconds -and $Sleep.UserWake -and
        $Sleep.AwakeSeconds -lt 60 * $Config.ResleepMinutes -and
        @('lid', 'button') -notcontains $Sleep.Cause
}

# One log line for one sleep.
function Format-SleepLine($Sleep) {
    $line = '{0} at {1:yyyy-MM-dd HH:mm:ss}, asked for by {2}' -f $Sleep.Kind, $Sleep.TimeUtc.ToLocalTime(), $Sleep.Text
    if ($null -ne $Sleep.AwakeSeconds) { $line += ", $(Format-Span ([timespan]::FromSeconds($Sleep.AwakeSeconds))) after the wake before it" }
    return $line
}

# ---------------------------------------------------------------- alerts

# The alerts: a table from id to @{ Id; Level; Text; Since; Active }. An alert
# is on or off, with the time it came on, so the log and the notes say it once.
#
# Turns one alert on or off. With $HoldSeconds, it comes on only after the
# problem lasted that long without a break: a build that fills the memory for
# ten seconds is not a problem. Returns 'raised', 'cleared' or ''.
function Set-Alert($Table, [string]$Id, [string]$Level, [bool]$On, [string]$Text, [datetime]$NowUtc, [int]$HoldSeconds = 0) {
    $alert = $Table[$Id]
    if (-not $On) {
        if (-not $alert) { return '' }
        $Table.Remove($Id)
        return $(if ($alert.Active) { 'cleared' } else { '' })
    }
    if (-not $alert) {
        $alert = @{ Id = $Id; Level = $Level; Text = $Text; Since = $NowUtc; Active = $false }
        $Table[$Id] = $alert
    }
    # The numbers in the text move while the alert is on.
    $alert.Level = $Level
    $alert.Text = $Text
    if ($alert.Active) { return '' }
    # A clock that was set back must not hold an alert for hours.
    if ($alert.Since -gt $NowUtc) { $alert.Since = $NowUtc }
    if (($NowUtc - $alert.Since).TotalSeconds -lt $HoldSeconds) { return '' }
    $alert.Active = $true
    return 'raised'
}

# On at $Raise, and off again only past $Clear, so a value that moves around
# the limit does not turn the alert on and off. $Clear is on the good side of
# $Raise, above it for a value that is bad when low (free disk space).
function Test-Limit($Table, [string]$Id, [double]$Value, [double]$Raise, [double]$Clear) {
    $on = [bool]($Table[$Id] -and $Table[$Id].Active)
    if ($Clear -gt $Raise) { return $(if ($on) { $Value -lt $Clear } else { $Value -lt $Raise }) }
    return $(if ($on) { $Value -gt $Clear } else { $Value -ge $Raise })
}

# Compares the facts with the limits and updates the table. A fact that is
# $null could not be read: its alert stays as it is. Returns the changes, as
# @{ Id; Change; Text }, for the log and the notes.
function Update-Alerts($Table, $Facts, [datetime]$NowUtc) {
    $changes = @()
    $set = {
        param([string]$Id, [string]$Level, [bool]$On, [string]$Text, [int]$Hold = 0)
        $change = Set-Alert $Table $Id $Level $On $Text $NowUtc $Hold
        if ($change) { @{ Id = $Id; Change = $change; Text = $Text } }
    }
    $clock = { param([datetime]$Utc) $Utc.ToLocalTime().ToString('HH:mm') }

    if ($Facts.Memory) {
        $m = $Facts.Memory
        # Two limits: with the commit limit reached, programs fail to get
        # memory; with the RAM full, the laptop swaps and gets slow.
        $commit = Test-Limit $Table 'memory' $m.CommitPercent $Config.MemoryCommitPercent ($Config.MemoryCommitPercent - 5)
        $ram = Test-Limit $Table 'memory' $m.UsedPercent $Config.MemoryUsedPercent ($Config.MemoryUsedPercent - 5)
        $text = "Memory is almost full: $($m.UsedPercent)% of the RAM is in use and $($m.CommitPercent)% is committed."
        if ($Facts.TopMemory) { $text += " Most of it: $($Facts.TopMemory)." }
        $changes += & $set 'memory' 'warning' ($commit -or $ram) $text $Config.MemoryHoldSeconds
    }
    if ($null -ne $Facts.DiskFreeGb) {
        $low = Test-Limit $Table 'disk' $Facts.DiskFreeGb $Config.DiskFreeGb ($Config.DiskFreeGb + 1)
        $changes += & $set 'disk' 'warning' $low ('The disk {0} has only {1:N1} GB free. A hibernate, a build or a session can fail when it is full.' -f $Facts.Drive, $Facts.DiskFreeGb)
    }

    # Everything that needs the user while the app keeps the laptop awake.
    $keeping = $Facts.Effective -eq 'KeepWorking'
    $battery = $keeping -and -not $Facts.OnAC -and $null -ne $Facts.BatteryPercent -and
        $Facts.BatteryPercent -le $Config.BatteryFloorPercent + $Config.BatteryWarnMargin
    $changes += & $set 'battery' 'warning' $battery "Battery at $($Facts.BatteryPercent)% while the laptop stays awake to work. At $($Config.BatteryFloorPercent)% that ends."
    # A session that runs tools is busy in one poll and not in the next. So
    # these come on only with a signal in the last 2 minutes, and stay on
    # through the pauses that Auto itself does not count as quiet.
    $busy = { param([string]$Id) $Facts.Busy -and $Facts.QuietMinutes -lt $(if ($Table[$Id]) { $Config.AutoQuietMinutes } else { 2 }) }
    $capSoon = $keeping -and $Facts.CapAtUtc -and ($Facts.CapAtUtc - $NowUtc).TotalMinutes -le $Config.CapWarnMinutes -and (& $busy 'cap-soon')
    $changes += & $set 'cap-soon' 'warning' $capSoon $(if ($capSoon) { "Auto stops keeping the laptop awake at $(& $clock $Facts.CapAtUtc), and $($Facts.Busy) is still busy. Choose Auto again in the tray menu to give it more time." } else { '' })
    $capped = $Facts.Capped -and (& $busy 'capped')
    $changes += & $set 'capped' 'warning' $capped "Auto reached its time limit, and $($Facts.Busy) is still busy. The laptop can sleep while it works. Choose Auto again in the tray menu to keep it awake."

    # The machine.
    $changes += & $set 'display-loop' 'warning' ([bool]$Facts.DisplayLoop) 'The screen turns off and on again by itself. A monitor, dock or cable can cause this.'
    $heat = $Facts.LastHeatUtc -and ($NowUtc - $Facts.LastHeatUtc).TotalHours -lt 24
    $changes += & $set 'heat' 'warning' $heat $(if ($heat) { "The laptop hibernated because of heat at $(& $clock $Facts.LastHeatUtc). That is $($Facts.HeatCount) $(if ($Facts.HeatCount -eq 1) { 'time' } else { 'times' }) in $($Config.ThermalHistoryDays) days." } else { '' })
    $again = $Facts.Resleep -and ($NowUtc - $Facts.Resleep.TimeUtc).TotalHours -lt 24
    $changes += & $set 'resleep' 'warning' $again $(if ($again) { "The laptop went to sleep again $(Format-Span ([timespan]::FromSeconds($Facts.Resleep.AwakeSeconds))) after it woke, at $(& $clock $Facts.Resleep.TimeUtc). Asked for by $($Facts.Resleep.Text)." } else { '' })

    # The app itself.
    $changes += & $set 'settings' 'critical' ([bool]$Facts.Drift) "Something changed the power settings of $($Facts.Effective): $($Facts.Drift). Choose the mode again in the tray menu to put them back." $Config.DriftHoldSeconds
    $changes += & $set 'baseline' 'critical' ([bool]$Facts.NoBaseline) 'Hibearnate could not record the original power settings, so it changes nothing. See the log.'
    $changes += & $set 'app-errors' 'critical' ([bool]$Facts.FailedSteps) "A part of Hibearnate fails again and again ($($Facts.FailedSteps)). See the log."
    $killed = $Facts.KilledUtc -and ($NowUtc - $Facts.KilledUtc).TotalHours -lt 24
    $changes += & $set 'stopped' 'warning' $killed $(if ($killed) { "Hibearnate stopped without a clean exit after $(& $clock $Facts.KilledUtc) while it kept the laptop awake. The lid did nothing until it started again." } else { '' })
    return @($changes | Where-Object { $_ })
}

# ---------------------------------------------------------------- poll steps

# The bookkeeping for one step of the poll. One failing step must not stop the
# others (a throw in the menu code once meant no battery check), and it must
# not write the same line every ten seconds. Returns the line to log, or ''.
function Add-StepResult($Steps, [string]$Name, [string]$Problem, [datetime]$NowUtc) {
    $s = $Steps[$Name]
    if (-not $Problem) {
        if (-not $s) { return '' }
        $Steps.Remove($Name)
        return "OK again: $Name, after $($s.Count) failure$(if ($s.Count -ne 1) { 's' })"
    }
    if (-not $s) {
        $Steps[$Name] = @{ Count = 1; LastLog = $NowUtc; Problem = $Problem }
        return "ERROR in ${Name}: $Problem"
    }
    $s.Count++
    # A different error is news. The same one is repeated once an hour.
    if ($s.Problem -ne $Problem -or [math]::Abs(($NowUtc - $s.LastLog).TotalMinutes) -ge 60) {
        $s.LastLog = $NowUtc
        $s.Problem = $Problem
        return "ERROR in $Name ($($s.Count) times in a row): $Problem"
    }
    return ''
}

# The steps that failed at least 3 times in a row, as text for the alert.
function Get-FailedSteps($Steps) {
    return @($Steps.Keys | Where-Object { $Steps[$_].Count -ge 3 } | Sort-Object) -join ', '
}
