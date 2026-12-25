<#
.SYNOPSIS
    Tray app that switches Windows power settings between Away, Keep Working
    and Auto, restarts Explorer on Ctrl+Alt+Shift+E, and restarts other apps
    from a list in restart-commands.json.

.DESCRIPTION
    Away (applied at every launch): closing the lid hibernates, idle standby
    turns into hibernate, and the network is off during standby.

    Keep Working: closing the lid does nothing and the system does not idle
    sleep, for a fixed time or until switched back. When it ends (or the
    battery falls to the floor), the machine returns to Away and hibernates
    once nobody is using it. Every clean way out of the app puts Away back.

    Auto: Keep Working while a Claude Code session or another tool looks busy,
    Away otherwise. "Busy" is a lease that a tool wrote with Busy.ps1 (or
    by itself, as the status dashboard does) and that has not ended, OR a
    Claude session's process tree (claude.exe, or node.exe running Claude
    Code's cli.js) that started a new process or used CPU since the last poll.
    Any signal alone is enough, because none covers every case: a lease needs
    a tool that reports, and a Claude session uses about as little CPU while
    the model generates as it does idle (only tool runs show up).

    Keep screen on, next to any of the three: a "display required" request
    for a chosen time, so the display does not turn off and the session does
    not lock (for screen reader test runs). It writes no power setting.

    The tray's "Dashboard columns" submenu edits which dashboard columns
    count as busy. The dashboard stores that choice and makes the decision;
    this app only reads the column list and writes the setting.

    After a start or a wake, the app reads the System log for thermal
    hibernates (Kernel-Power 88) since its last check, logs each one, and
    shows a note. -SelfTest lists those of the last 90 days.

    See readme.md for install steps and the reason behind each setting.

.PARAMETER SelfTest
    Run the checks that need no tray (settings round trip, Claude activity
    sample, busy leases, the dashboard's watched columns, the display loop
    counter, restart-command list with its problems, thermal hibernates,
    memory, the sleeps of the last 24 hours with who asked for them), print
    the results and exit. Leaves the machine in the Away profile.

.PARAMETER TraceAuto
    Log the Auto inputs on every poll, to tune the CPU threshold.
#>
[CmdletBinding()]
param(
    [switch]$SelfTest,
    [switch]$TraceAuto
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Path (Join-Path $PSScriptRoot 'Hibearnate.cs') -ReferencedAssemblies System.Windows.Forms
. (Join-Path $PSScriptRoot 'BearIcon.ps1')
. (Join-Path $PSScriptRoot 'Health.ps1')

# ---------------------------------------------------------------- settings

$Config = @{
    AwaySleepAfterAcSeconds = 15 * 60  # idle on AC before standby (was 60 min)
    AwaySleepAfterDcSeconds = 5 * 60   # idle on battery before standby (unchanged)
    HibernateAfterSeconds   = 20 * 60  # time in standby before hibernate
    KeepWorkingChoices      = @(20, 60, 120, 180, 0)  # minutes; 0 = until switched back
    ScreenOnChoices         = @(30, 60, 120, 240, 0)  # Keep screen on, minutes; 0 = until switched back
    ScreenOnMaxMinutes      = 1440     # upper limit of "Custom time..."
    PollSeconds             = 10       # short, so spawn detection sees brief tool commands
    AutoMaxMinutes          = 180      # cap on one continuous Auto keep-awake stretch
    AutoQuietMinutes        = 10       # Auto waits this long with no busy signal before Away
    DisplayLoopCount        = 8        # display offs in DisplayLoopWindowMinutes that mean an on/off loop;
                                       # normal use measured at up to 4, a loop at 13-17
    DisplayLoopWindowMinutes = 10
    DisplayLoopQuietMinutes = 30       # below the count this long ends a loop; the next one warns again
    DisplayLoopLogMinutes   = 60       # the warning line repeats at most this often while a loop goes on
    ClaudeBusyCpuMs         = 2000     # CPU per poll (10 s) that marks a session tree busy;
                                       # idle trees measured at up to about 1000
    # Optional: the base URL of an agent-status-dashboard (github.com/mattcowan/agent-status-dashboard),
    # for the "Dashboard columns" submenu. The dashboard tells Auto that a session is busy
    # through its own lease file, so Auto does not need this. Set to $null to hide the submenu.
    DashboardBase           = 'http://127.0.0.1:4787'
    HibernateIdleLidClosed  = 2        # minutes idle before hibernating with the lid closed
    HibernateIdleLidOpen    = 10       # minutes idle before hibernating with the lid open
    WakeHoldMinutes         = 15       # after a wake, this app never hibernates the laptop for this long
    LidGraceSeconds         = 60       # Windows hibernates at a lid close by itself; this app waits this long
                                       # before it does the same, so there are never two requests
    ResleepMinutes          = 5        # a sleep this soon after a wake, not by the lid or a button, is a warning
    SleepReportDelaySeconds = 15       # after a wake, before the System log is read for who asked for the sleep
    SleepReadMs             = 5000     # limit on that read; it runs in the background, so nothing waits for it
    SleepReadMax            = 500      # events of the last 24 hours, newest first
    BatteryFloorPercent     = 15       # at or below this on battery, Keep Working ends (Away, then idle hibernate)
    ThermalReadMs           = 500      # limit on one read of the System log (a normal read takes under 100 ms)
    ThermalHistoryDays      = 90       # thermal hibernates are counted over this many days
    ThermalRetrySeconds     = 60       # after a failed read, try again this much later
    ThermalRetries          = 5        # retries after a failed read, before waiting for the next wake
    ThermalReadMax          = 1000     # events per read, newest first (90 days on the first laptop: 89)
    MemoryUsedPercent       = 95       # RAM in use that is a problem; over at 5 less
    MemoryCommitPercent     = 90       # committed memory (RAM + page file) that is a problem; over at 5 less
    MemoryHoldSeconds       = 120      # for this long without a break
    DiskFreeGb              = 5        # free space on the system disk that is a problem; over at 1 more
    BatteryWarnMargin       = 10       # percent above BatteryFloorPercent, while awake on battery
    CapWarnMinutes          = 15       # before Auto reaches AutoMaxMinutes with something busy
    DriftHoldSeconds        = 120      # the power settings are not the applied profile for this long
    SlowCheckSeconds        = 60       # between two looks at the disk and at the power settings
    NoteAgainHours          = 4        # the same warning shows a notification at most this often
    StatusSeconds           = 60       # status.json is written at least this often, and at each change
    LogDir                  = Join-Path $env:LOCALAPPDATA 'Hibearnate'
}
$LogPath = Join-Path $Config.LogDir 'power-profiles.log'
$BaselinePath = Join-Path $Config.LogDir 'baseline.json'
# Per user and outside the repo, so a pull never overwrites it. "Edit the
# list" creates it from restart-commands.example.json.
$CommandsPath = Join-Path $Config.LogDir 'restart-commands.json'
# Busy.ps1, or a tool that writes the file itself, puts one lease per tool
# here as <Name>.json. Busy.ps1 carries its own copy of the name rule.
$LeaseDir = Join-Path $Config.LogDir 'leases'
$LeaseNamePattern = '^[A-Za-z0-9][A-Za-z0-9._-]{0,23}\z'  # \z: $ also matches before a final newline
# The thermal hibernates found so far and the time of the last check. The
# System log keeps only a few weeks on some laptops, so the 90-day count needs
# this record.
$ThermalPath = Join-Path $Config.LogDir 'thermal-events.json'
# What the app does and what is wrong, for the agent dashboard and any other
# local tool. The format is in readme.md; it is a public API, like the leases.
$StatusPath = Join-Path $Config.LogDir 'status.json'

$SUB_BUTTONS = [guid]'4f971e89-eebd-4455-a8de-9e59040e7347'
$SUB_SLEEP   = [guid]'238c9fa8-0aad-41ed-83f4-97be242c8f20'
$SUB_NONE    = [guid]'fea3413e-7e05-4911-9a71-700331f1c294'

$Settings = [ordered]@{
    LidAction      = @{ Sub = $SUB_BUTTONS; Id = [guid]'5ca83367-6e45-459f-a27b-476b1d01c936' }  # 0 nothing, 1 sleep, 2 hibernate, 3 shut down
    SleepAfter     = @{ Sub = $SUB_SLEEP;   Id = [guid]'29f6c1db-86da-48c5-9fdb-f2b67b1f44da' }  # seconds, 0 = never
    HibernateAfter = @{ Sub = $SUB_SLEEP;   Id = [guid]'9d7815a6-7ee4-497e-8888-515a05f02364' }  # seconds in standby
    StandbyNetwork = @{ Sub = $SUB_NONE;    Id = [guid]'f15576e8-98b7-4186-b944-eafa664402d9' }  # 0 off, 1 on, 2 managed by Windows
}

# Each value is @(AC, DC).
$Profiles = @{
    Away = [ordered]@{
        LidAction      = @(2, 2)
        SleepAfter     = @($Config.AwaySleepAfterAcSeconds, $Config.AwaySleepAfterDcSeconds)
        HibernateAfter = @($Config.HibernateAfterSeconds, $Config.HibernateAfterSeconds)
        StandbyNetwork = @(0, 0)
    }
    KeepWorking = [ordered]@{
        LidAction      = @(0, 0)
        SleepAfter     = @(0, 0)
        HibernateAfter = @($Config.HibernateAfterSeconds, $Config.HibernateAfterSeconds)
        StandbyNetwork = @(0, 0)
    }
}

# ---------------------------------------------------------------- helpers

function Write-Log([string]$Message) {
    try {
        if (-not (Test-Path $Config.LogDir)) {
            New-Item -ItemType Directory -Path $Config.LogDir -Force | Out-Null
        }
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 1MB) {
            Move-Item $LogPath "$LogPath.old" -Force
        }
        Add-Content -Path $LogPath -Value ('{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $Message)
    } catch {
        # Logging must never take the tray down.
    }
}

function Format-Span([TimeSpan]$Span) {
    if ($Span.TotalMinutes -lt 1) { return '{0}s' -f [int]$Span.TotalSeconds }
    if ($Span.TotalHours -lt 1) { return '{0}m' -f [int][math]::Floor($Span.TotalMinutes) }
    if ($Span.TotalDays -lt 1) { return '{0}h {1}m' -f [int][math]::Floor($Span.TotalHours), $Span.Minutes }
    return '{0}d {1}h' -f [int][math]::Floor($Span.TotalDays), $Span.Hours
}

function Format-Minutes([int]$Minutes) {
    if ($Minutes -le 0) { return 'until I switch back' }
    # "Custom time..." can give any whole number, so no fractional hours.
    $hours = [int][math]::Floor($Minutes / 60)
    $rest = $Minutes % 60
    $parts = @()
    if ($hours -eq 1) { $parts += '1 hour' } elseif ($hours -gt 1) { $parts += "$hours hours" }
    if ($rest -eq 1) { $parts += '1 minute' } elseif ($rest -gt 1) { $parts += "$rest minutes" }
    return $parts -join ' '
}

# ---------------------------------------------------------------- thermal hibernates

# Event log times are ISO 8601 in UTC ("2026-12-14T22:32:42.9475129Z").
function ConvertTo-UtcTime([string]$Text) {
    [datetime]::Parse($Text, [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]'AdjustToUniversal, AssumeUniversal')
}

# Keeps an error message on one log line: ConvertFrom-Json, for one, quotes
# the bad text with its line breaks.
function Format-OneLine([string]$Text) {
    # \p{C} has no line separators: U+2028 and U+2029 are \p{Zl} and \p{Zp}.
    return ($Text -replace '[\p{C}\p{Zl}\p{Zp}]+', ' ').Trim()
}

# Event data is text from the System log: keep it to one short line.
function Format-EventText([string]$Text) {
    $clean = Format-OneLine $Text
    if ($clean.Length -gt 80) { $clean = $clean.Substring(0, 80) }
    return $clean
}

# Kernel-Power 41's SleepInProgress: a number on current Windows (0 = no
# sleep in progress; 5 was seen after a hibernate that lost power). Accept
# hex and true/false as well, so another build's format does not read as set.
function Test-SleepInProgress([string]$Value) {
    $v = "$Value".Trim()
    if ($v -match '^(?i)true$') { return $true }
    if ($v -match '^(?i)0x([0-9a-f]{1,15})$') { return [Convert]::ToInt64($Matches[1], 16) -ne 0 }
    $n = [long]0
    if ([long]::TryParse($v, [System.Globalization.NumberStyles]::None, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$n)) { return $n -ne 0 }
    return $false
}

# Turns Kernel-Power event XML (88 thermal hibernate, 40 driver stopped the
# transition, 41 unexpected shutdown, 107 resumed; from KernelPowerLog.Read or
# a wevtutil export) into one object per thermal hibernate (88):
#   Time       the event's SystemTime, as written; also the key in the record
#   Zone, Hot  ThermalZoneDeviceInstance and _HOT (raw: the unit is not documented)
#   Driver     the driver of a Kernel-Power 40 within 1 minute after it and
#              before the next 88 or 107, if any. Some drivers log 40 on most
#              sleeps, so only that window links it.
#   PowerLost  a Kernel-Power 41 with SleepInProgress set came after it, within
#              24 hours and before the next 88 or 107: the power went off during
#              the transition (the next start logs 41 for an unexpected
#              shutdown). A 107 means the hibernate ended in a resume, so a
#              later 41 belongs to another sleep.
function ConvertTo-ThermalHibernates([string[]]$EventXml) {
    $events = @(ConvertTo-PowerEvents $EventXml)  # Health.ps1
    $heat = @($events | Where-Object { $_.Id -eq 88 })
    foreach ($h in $heat) {
        $next = $events | Where-Object { ($_.Id -eq 88 -or $_.Id -eq 107) -and $_.TimeUtc -gt $h.TimeUtc } | Select-Object -First 1
        $driver = $events | Where-Object {
            $_.Id -eq 40 -and $_.TimeUtc -ge $h.TimeUtc -and ($_.TimeUtc - $h.TimeUtc).TotalMinutes -le 1 -and
            (-not $next -or $_.TimeUtc -lt $next.TimeUtc)
        } | Select-Object -First 1
        $lost = $events | Where-Object {
            $_.Id -eq 41 -and $_.TimeUtc -gt $h.TimeUtc -and ($_.TimeUtc - $h.TimeUtc).TotalHours -le 24 -and
            (-not $next -or $_.TimeUtc -lt $next.TimeUtc) -and (Test-SleepInProgress $_.Data['SleepInProgress'])
        } | Select-Object -First 1
        [pscustomobject]@{
            Time      = $h.Time
            Zone      = Format-EventText $h.Data['ThermalZoneDeviceInstance']
            Hot       = Format-EventText $h.Data['_HOT']
            Driver    = if ($driver) { Format-EventText ($driver.Data['DriverName'] -replace '^\\Driver\\', '') } else { '' }
            PowerLost = [bool]$lost
        }
    }
}

# The record: @{ LastCheck = [datetime] UTC or $null; Events = @(...); Problem = '';
# SavedUtc = the damaged file's write time or $null }. A missing file is a
# first run. A damaged one is reported and replaced; the caller still notes
# the events after its write time.
function Read-ThermalRecord {
    $result = @{ LastCheck = $null; Events = @(); Problem = ''; SavedUtc = $null }
    if (-not (Test-Path -LiteralPath $ThermalPath)) { return $result }
    try {
        $json = [System.IO.File]::ReadAllText($ThermalPath) | ConvertFrom-Json
        $lastCheck = ConvertTo-UtcTime ([string]$json.LastCheck)
        # Without its Events list the record would keep LastCheck and lose the
        # history. An empty list ([]) is a normal record.
        if ($json.Events -isnot [array]) { throw 'it has no Events list' }
        $events = @($json.Events | Where-Object { $_ })
        foreach ($e in $events) { $null = ConvertTo-UtcTime ([string]$e.Time) }
        $result.LastCheck = $lastCheck
        $result.Events = $events
    } catch {
        $result.Problem = "$ThermalPath is damaged ($(Format-OneLine $_.Exception.Message))"
        # Without a write time, every event counts as old and gets no note.
        try { $result.SavedUtc = [System.IO.File]::GetLastWriteTimeUtc($ThermalPath) } catch { $result.SavedUtc = $null }
    }
    return $result
}

# Written to a .tmp file first and then moved over the record, so a crash
# leaves the old record or the new one, never half of one.
function Save-ThermalRecord([datetime]$LastCheck, $Events) {
    $json = ConvertTo-Json -Depth 4 ([ordered]@{
        LastCheck = $LastCheck.ToUniversalTime().ToString('o')
        Events    = @($Events | ForEach-Object {
            [ordered]@{ Time = $_.Time; Zone = $_.Zone; Hot = $_.Hot; Driver = $_.Driver; PowerLost = [bool]$_.PowerLost }
        })
    })
    $tmp = "$ThermalPath.tmp"
    [System.IO.File]::WriteAllText($tmp, $json)
    # [NullString]: PowerShell passes $null to a .NET string parameter as "",
    # and Replace refuses "" as the backup path.
    if (Test-Path -LiteralPath $ThermalPath) { [System.IO.File]::Replace($tmp, $ThermalPath, [NullString]::Value) }
    else { [System.IO.File]::Move($tmp, $ThermalPath) }
}

# Not $Event: that is an automatic variable in PowerShell.
function Format-ThermalLine($Hibernate) {
    $line = 'thermal hibernate at {0:yyyy-MM-dd HH:mm:ss}, zone {1}, _HOT={2}' -f (ConvertTo-UtcTime $Hibernate.Time).ToLocalTime(), $Hibernate.Zone, $Hibernate.Hot
    if ($Hibernate.Driver) { $line += ", driver $($Hibernate.Driver) stopped the transition" }
    if ($Hibernate.PowerLost) { $line += ', the power went off before it finished' }
    return $line
}

# "Intel(R) Innovation Platform Framework: TMEM" -> "memory sensor".
function Format-ThermalZone([string]$Zone) {
    $name = ($Zone -split ':')[-1].Trim()
    switch ($name) {
        'TMEM' { return 'memory sensor' }
        'TCPU' { return 'processor sensor' }
        ''     { return 'unknown sensor' }
        default { return "sensor $name" }
    }
}

# One note for all the thermal hibernates that one check found.
function Format-ThermalNote($New, [int]$Count) {
    $first = $New[0]
    $at = (ConvertTo-UtcTime $first.Time).ToLocalTime()
    $when = if ($at.Date -eq (Get-Date).Date) { $at.ToString('HH:mm') } else { $at.ToString('yyyy-MM-dd HH:mm') }
    $text = "The laptop hibernated because of heat ($(Format-ThermalZone $first.Zone)) at $when"
    $more = $New.Count - 1
    if ($more -eq 1) { $text += ', and 1 more time after that' } elseif ($more -gt 1) { $text += ", and $more more times after that" }
    $text += '.'
    # With more than one hibernate, the driver or the power loss can belong
    # to a later one: do not tie it to the first one's time and sensor.
    $which = if ($New.Count -eq 1) { 'it' } else { 'one of them' }
    $driver = $New | Where-Object { $_.Driver } | Select-Object -First 1
    if ($driver) { $text += " A driver ($($driver.Driver)) blocked $which." }
    if ($New | Where-Object { $_.PowerLost }) { $text += " The power went off before $which finished." }
    $tail = $(if ($Count -eq 1) { ' 1 time' } else { " $Count times" }) + " in $($Config.ThermalHistoryDays) days. See the log."
    # A balloon's text holds at most 255 characters. Long zone and driver
    # names can pass that: shorten the middle, keep the count and the pointer.
    $room = 255 - $tail.Length
    if ($text.Length -gt $room) { $text = $text.Substring(0, $room - 3) + '...' }
    return $text + $tail
}

# The XML of the Kernel-Power events ConvertTo-ThermalHibernates uses, since
# $SinceUtc, oldest first. Throws when the read fails or takes longer than
# ThermalReadMs. When the read stops at ThermalReadMax events it keeps the
# newest, so the oldest thermal hibernates of the period can be missing: say so.
function Read-ThermalEvents([datetime]$SinceUtc) {
    $xml = [Hibearnate.KernelPowerLog]::Read([int[]](88, 40, 41, 107), $SinceUtc, $Config.ThermalReadMs, $Config.ThermalReadMax)
    if ($xml.Length -ge $Config.ThermalReadMax) {
        Write-Log ("WARNING: the System log held {0} or more Kernel-Power events since {1:yyyy-MM-dd HH:mm}; only the newest {0} were read" -f $Config.ThermalReadMax, $SinceUtc.ToLocalTime())
    }
    return $xml
}

# What the health check and status.json say about heat.
function Set-ThermalSummary($Events) {
    $Thermal.Count = @($Events).Count
    $Thermal.LastUtc = @($Events | ForEach-Object { ConvertTo-UtcTime $_.Time } | Sort-Object)[-1]
}

# Reads the System log for thermal hibernates since the last check, logs each
# new one, and shows one note for them. Runs at start and after each wake, on
# the UI thread; KernelPowerLog.Read limits the wait to ThermalReadMs. The
# first check ever (no record) records what the System log still holds and
# logs it, without a note: those events are old news. A damaged record does
# the same, but notes the events after the damaged file's write time.
function Invoke-ThermalCheck([string]$Why) {
    $now = [datetime]::UtcNow
    $record = Read-ThermalRecord
    if ($record.Problem) { Write-Log "WARNING: $($record.Problem); starting a new record" }
    # From the record alone, so a failed read below still has numbers.
    Set-ThermalSummary $record.Events
    $first = $null -eq $record.LastCheck
    # 10 minutes of overlap: an event can reach the log a moment after its
    # time. The record removes the repeats.
    $since = if ($first) { $now.AddDays(-$Config.ThermalHistoryDays) } else { $record.LastCheck.AddMinutes(-10) }
    # A start or a wake begins a new run of failures: its own warning and its
    # own retries, so a read that stays broken is reported once per wake.
    if ($Why -ne 'retry') { $Thermal.Failures = 0 }
    try {
        $found = @(ConvertTo-ThermalHibernates (Read-ThermalEvents $since))
    } catch {
        # One warning per run of failures. Retry a few times (the event log
        # can be slow right after a boot), then wait for the next wake.
        $Thermal.Failures++
        if ($Thermal.Failures -eq 1) { Write-Log "WARNING: could not read thermal hibernates from the System log ($Why): $(Format-OneLine $_.Exception.Message)" }
        # Failures 1 to ThermalRetries each get a retry: 1 read + ThermalRetries retries.
        $Thermal.RetryAt = if ($Thermal.Failures -le $Config.ThermalRetries) { (Get-Date).AddSeconds($Config.ThermalRetrySeconds) } else { $null }
        return
    }
    $Thermal.Failures = 0
    # After a wake, read once more a minute later: the 88 is written before
    # the hibernate and can reach the log after this read. The record removes
    # the repeats. Only a wake gets the second read, so it never repeats.
    $Thermal.RetryAt = if ($Why -eq 'wake') { (Get-Date).AddSeconds($Config.ThermalRetrySeconds) } else { $null }
    $known = @{}
    foreach ($e in $record.Events) { $known[[string]$e.Time] = $true }
    $new = @($found | Where-Object { -not $known.ContainsKey($_.Time) })
    $cut = $now.AddDays(-$Config.ThermalHistoryDays)
    $events = @(@($record.Events) + $new | Where-Object { (ConvertTo-UtcTime $_.Time) -ge $cut })
    Set-ThermalSummary $events
    foreach ($h in $new) { Write-Log "WARNING: $(Format-ThermalLine $h)" }
    try {
        Save-ThermalRecord $now $events
    } catch {
        Write-Log "WARNING: could not save $ThermalPath, so the next check can report these events again: $($_.Exception.Message)"
    }
    if ($new.Count -eq 0) { return }
    # A first run notes nothing: those events are old news. A damaged record
    # notes the events after the damaged file's write time, so a hibernate
    # after the damage still gets a note. One between the last good save and
    # the damage does not: the damaged file cannot say when that save was.
    $toNote = if (-not $first) { $new }
              elseif ($record.SavedUtc) { @($new | Where-Object { (ConvertTo-UtcTime $_.Time) -ge $record.SavedUtc }) }
              else { @() }
    $old = $new.Count - @($toNote).Count
    if ($old -gt 0) {
        $what = if ($record.Problem) { 'Rebuilt the thermal record' } else { 'First thermal check' }
        Write-Log "${what}: recorded $old earlier thermal hibernates from the System log, without a notification"
    }
    if (@($toNote).Count -gt 0) {
        Show-Note (Format-ThermalNote @($toNote) $events.Count)
    }
}

# For the self-test: the thermal hibernates of the last ThermalHistoryDays,
# from the System log and the record together. Does not write the record
# (Read-ThermalEvents can add one log line).
function Get-ThermalHistory {
    $result = @{ Events = @(); Ms = 0; Problem = '' }
    $cut = [datetime]::UtcNow.AddDays(-$Config.ThermalHistoryDays)
    $record = Read-ThermalRecord
    if ($record.Problem) { $result.Problem = $record.Problem }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $fromLog = @()
    try {
        $fromLog = @(ConvertTo-ThermalHibernates (Read-ThermalEvents $cut))
    } catch {
        # Keep a damaged-record problem too: then neither source gave history.
        $result.Problem = @($result.Problem, "could not read the System log: $(Format-OneLine $_.Exception.Message)" | Where-Object { $_ }) -join '; '
    }
    $result.Ms = $sw.ElapsedMilliseconds
    $byTime = @{}
    foreach ($e in @($record.Events) + $fromLog) { $byTime[[string]$e.Time] = $e }  # the log's copy wins
    $result.Events = @($byTime.Values | Where-Object { (ConvertTo-UtcTime $_.Time) -ge $cut } | Sort-Object { ConvertTo-UtcTime $_.Time })
    return $result
}

# Records the settings this app changes, as they were before its first run, so
# Restore-Baseline.ps1 can put them back on any machine. Never overwrites an
# existing file: a later run would record the app's own Away values instead.
# Each entry carries its own GUIDs and the plan it came from, so the restore
# script needs neither this file's tables nor the C# helper.
function Save-Baseline {
    if (Test-Path $BaselinePath) {
        # Never overwrite (the settings may already be the app's own), but say
        # so if the record cannot be used, because nothing can rebuild it.
        if (-not (Test-BaselineFile $BaselinePath)) {
            Write-Log "WARNING: $BaselinePath is not a usable baseline; Restore-Baseline.ps1 will refuse it"
            Show-Note 'The record of the original power settings is damaged. See the log.'
        }
        return
    }
    $scheme = [Hibearnate.PowerSettings]::ActiveScheme()
    $entries = foreach ($key in $Settings.Keys) {
        $s = $Settings[$key]
        $v = [Hibearnate.PowerSettings]::Read($s.Sub, $s.Id)
        [ordered]@{ Name = $key; Subgroup = "$($s.Sub)"; Setting = "$($s.Id)"; AC = $v[0]; DC = $v[1] }
    }
    if (-not (Test-Path $Config.LogDir)) {
        New-Item -ItemType Directory -Path $Config.LogDir -Force | Out-Null
    }
    # Write a temp file, check it, then rename it into place. The rename is
    # atomic on one volume and fails if the target exists, so the record is
    # either complete or absent, and a second writer can never replace it.
    $tempPath = "$BaselinePath.tmp"
    [ordered]@{ RecordedAt = (Get-Date).ToString('s'); Scheme = "$scheme"; Settings = @($entries) } |
        ConvertTo-Json -Depth 4 | Set-Content -Path $tempPath -Encoding UTF8
    if (-not (Test-BaselineFile $tempPath)) {
        Remove-Item $tempPath -ErrorAction SilentlyContinue
        throw "the baseline written to $tempPath did not read back correctly"
    }
    [System.IO.File]::Move($tempPath, $BaselinePath)
    Write-Log "Baseline recorded: $BaselinePath"
}

# True when the file parses and holds a plan GUID and, for every setting this
# app changes, its GUIDs and numeric AC and DC values. Restore-Baseline.ps1
# carries its own copy of this check, so it still works without this script.
function Test-BaselineFile([string]$Path) {
    try {
        $b = Get-Content -Path $Path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $guid = [guid]::Empty
        if (-not [guid]::TryParse([string]$b.Scheme, [ref]$guid)) { return $false }
        $names = @($b.Settings | ForEach-Object { $_.Name })
        foreach ($key in $Settings.Keys) { if ($names -notcontains $key) { return $false } }
        foreach ($s in $b.Settings) {
            if (-not [guid]::TryParse([string]$s.Subgroup, [ref]$guid)) { return $false }
            if (-not [guid]::TryParse([string]$s.Setting, [ref]$guid)) { return $false }
            if ($s.AC -isnot [ValueType] -or $s.DC -isnot [ValueType]) { return $false }
        }
        return $true
    } catch {
        return $false
    }
}

# Writes a profile, re-activates the scheme, and reads every value back.
# Returns the names of settings that did not take, so callers can report them.
function Set-PowerProfile([string]$Name) {
    $wanted = $Profiles[$Name]
    foreach ($key in $wanted.Keys) {
        $s = $Settings[$key]
        [Hibearnate.PowerSettings]::Write($s.Sub, $s.Id, [uint32]$wanted[$key][0], [uint32]$wanted[$key][1])
    }
    [Hibearnate.PowerSettings]::Commit()
    [Hibearnate.PowerSettings]::KeepSystemAwake($Name -eq 'KeepWorking')

    $failed = @()
    foreach ($key in $wanted.Keys) {
        $s = $Settings[$key]
        $actual = [Hibearnate.PowerSettings]::Read($s.Sub, $s.Id)
        if ($actual[0] -ne $wanted[$key][0] -or $actual[1] -ne $wanted[$key][1]) {
            $failed += '{0} (wanted {1}/{2}, got {3}/{4})' -f $key, $wanted[$key][0], $wanted[$key][1], $actual[0], $actual[1]
        }
    }
    return $failed
}

$NotHotkeyKeys = @(
    'ShiftKey', 'LShiftKey', 'RShiftKey', 'ControlKey', 'LControlKey', 'RControlKey',
    'Menu', 'LMenu', 'RMenu', 'LWin', 'RWin',
    'LButton', 'RButton', 'MButton', 'XButton1', 'XButton2'
)
# A stop of the console host that runs this app would end the app without any
# exit path (see Get-ProtectedPids), so no restart command may name one.
$ConsoleHostNames = @('conhost', 'OpenConsole')

# Turns "Ctrl+Alt+Shift+L" into @{ Modifiers; Key; Text }, or $null when the
# text is not one key plus at least one modifier. A bare key is refused: as a
# global hotkey it would stop working in every other app.
function ConvertTo-Hotkey([string]$Text) {
    $mods = 0
    $key = $null
    foreach ($part in ($Text -split '\+')) {
        $part = $part.Trim()
        if ($part -match '^(ctrl|control)$') { $mods = $mods -bor [Hibearnate.MessageWindow]::MOD_CONTROL }
        elseif ($part -eq 'alt') { $mods = $mods -bor [Hibearnate.MessageWindow]::MOD_ALT }
        elseif ($part -eq 'shift') { $mods = $mods -bor [Hibearnate.MessageWindow]::MOD_SHIFT }
        elseif ($part -match '^win(dows)?$') { $mods = $mods -bor [Hibearnate.MessageWindow]::MOD_WIN }
        elseif ($null -eq $key -and $part -match '^([a-z]\w*|\d)$') {
            # A lone digit is the number row (Keys.D1); casting '1' itself
            # would give the enum value 1, the left mouse button.
            $name = if ($part -match '^\d$') { "D$part" } else { $part }
            # Enum.Parse with ignoreCase: a plain [Keys] cast rejects 'f11'.
            try { $key = [System.Enum]::Parse([System.Windows.Forms.Keys], $name, $true) } catch { return $null }
            if ([int]($key -band [System.Windows.Forms.Keys]::Modifiers) -ne 0) { return $null }
            # Virtual-key codes only, and no modifier or mouse button as the
            # key: "Ctrl+ShiftKey" would take Ctrl+Shift from every other app.
            if ([int]$key -lt 1 -or [int]$key -gt 254) { return $null }
            if ($NotHotkeyKeys -contains "$key") { return $null }
        }
        else { return $null }
    }
    if ($null -eq $key -or $mods -eq 0) { return $null }
    $label = @()
    if ($mods -band [Hibearnate.MessageWindow]::MOD_CONTROL) { $label += 'Ctrl' }
    if ($mods -band [Hibearnate.MessageWindow]::MOD_ALT) { $label += 'Alt' }
    if ($mods -band [Hibearnate.MessageWindow]::MOD_SHIFT) { $label += 'Shift' }
    if ($mods -band [Hibearnate.MessageWindow]::MOD_WIN) { $label += 'Win' }
    $label += "$key" -replace '^D(\d)$', '$1'
    return @{ Modifiers = [uint32]$mods; Key = $key; Text = $label -join '+' }
}

# True when a restart command's Start cannot be a program that Start-Process
# runs: a full path with no file there (a folder only opens File Explorer), a
# variable that ExpandEnvironmentVariables left as text because it is not
# set, a relative path with a folder part (it would depend on this app's
# working directory), or text that is not a valid path at all (a pasted
# command line in quotes makes IsPathRooted throw). A bare name such as
# notepad.exe, and a URI such as ms-settings:display, are never "missing":
# Windows finds those itself, and PATH or App Paths cannot be checked here.
function Test-StartMissing([string]$Start) {
    if (-not $Start) { return $false }
    if ($Start -match '^[a-z][a-z0-9+.-]+:') { return $false }  # a URI scheme; "C:" has one letter
    if ($Start -match '%[^%\\/]+%') { return $true }
    try {
        if ([System.IO.Path]::IsPathRooted($Start)) {
            return -not (Test-Path -LiteralPath $Start -PathType Leaf)
        }
        return $Start -match '[\\/]'
    } catch {
        return $true
    }
}

# Reads restart-commands.json. Returns @{ Commands; Problems; Warnings }. A
# missing file is not a problem: it only means no commands yet. An entry with
# a problem is left out (a bad hotkey only drops the hotkey, a bad WaitSeconds
# becomes 2), and the others still load. Warnings are for log only (a Start
# program that is not installed yet). An "Examples" list is ignored.
function Read-RestartCommands {
    $result = @{ Commands = @(); Problems = @(); Warnings = @() }
    if (-not (Test-Path -LiteralPath $CommandsPath)) { return $result }
    try {
        # -Encoding UTF8 reads the file with or without a BOM; Notepad saves without one.
        $data = Get-Content -LiteralPath $CommandsPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $result.Problems += "cannot read the file: $($_.Exception.Message)"
        return $result
    }
    if ($null -eq $data -or $null -eq $data.PSObject.Properties['Commands']) {
        $result.Problems += 'the file has no "Commands" list'
        return $result
    }
    $index = 0
    foreach ($entry in @($data.Commands)) {
        $index++
        $name = "$($entry.Name)".Trim()
        if (-not $name) {
            $result.Problems += "command $index has no Name"
            continue
        }
        # Exact image names only. A wildcard could reach far more than meant,
        # for example a SYSTEM service that shares the prefix.
        $stop = @(@($entry.Stop) | ForEach-Object { "$_".Trim() -replace '\.exe$', '' } | Where-Object { $_ })
        if (-not $stop) {
            $result.Problems += "'$name' has no process names in Stop"
            continue
        }
        $bad = @($stop | Where-Object { $_ -match '[\\/:*?"<>|\[\]]' })
        if ($bad) {
            $result.Problems += "'$name' has a path or a wildcard in Stop: $($bad -join ', ')"
            continue
        }
        $consoles = @($stop | Where-Object { $ConsoleHostNames -contains $_ })
        if ($consoles) {
            $result.Problems += "'$name' names a console host in Stop ($($consoles -join ', ')); stopping it could end Hibearnate"
            continue
        }
        $wait = 2
        if ($null -ne $entry.WaitSeconds) {
            if ($entry.WaitSeconds -is [ValueType] -and $entry.WaitSeconds -isnot [bool] -and
                $entry.WaitSeconds -ge 0 -and $entry.WaitSeconds -le 30) {
                $wait = [double]$entry.WaitSeconds
            } else {
                $result.Problems += "'$name' has a WaitSeconds that is not a number from 0 to 30; using 2"
            }
        }
        $hotkey = $null
        if ("$($entry.Hotkey)".Trim()) {
            $hotkey = ConvertTo-Hotkey $entry.Hotkey
            if (-not $hotkey) { $result.Problems += "'$name' has a Hotkey that is not valid: $($entry.Hotkey)" }
        }
        $start = [Environment]::ExpandEnvironmentVariables("$($entry.Start)".Trim())
        # Kept in the menu and logged only, with no notification: the program
        # may be installed later, and a note on every edit of the file until
        # then would be noise. The restart itself stops nothing meanwhile.
        if (Test-StartMissing $start) { $result.Warnings += "'$name' has a Start that is not a program file: $start" }
        $result.Commands += [pscustomobject]@{
            Name        = $name
            Stop        = $stop
            Start       = $start
            Arguments   = "$($entry.Arguments)".Trim()
            WaitSeconds = $wait
            Hotkey      = $hotkey
        }
    }
    return $result
}

# The dashboard's columns and the ones it watches for its busy lease (#12,
# agent-status-dashboard#42). Returns @{ Ok; Columns; Watched; Error }, where
# Columns holds @{ Key; Label } for every column except Done, in board order,
# and Watched holds the stored keys. Never the cards: the dashboard decides
# what is busy (#6), so this app does not learn the card format again.
#
# Runs on the UI thread when the menu opens, as Read-RestartCommands does, so
# each request has a 1-second limit, and the port is probed first. A refused
# connection is not instant on Windows, even on loopback: TCP retries the SYN,
# and Invoke-RestMethod took about 1 s to fail (measured), on every menu open
# for anyone who runs no dashboard. The probe bounds that to 300 ms; a
# listening loopback port answers in well under 1 ms. No retry and no
# Start-Sleep. The second request is skipped when the first fails.
#
# The requests go through Hibearnate.DashboardHttp, not Invoke-RestMethod.
# -TimeoutSec only limits the wait for the response headers; a program on the
# port that sent the headers and then stalled the body held the UI thread
# (each read may take 5 minutes by default). DashboardHttp limits the whole
# exchange, follows no redirect, uses no proxy and caps the size of the answer.
$DashboardMaxBytes = 256KB  # a real answer is a few KB
function Test-DashboardPort([string]$Base) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $uri = [uri]$Base
        $async = $client.BeginConnect($uri.Host, $uri.Port, $null, $null)
        if (-not $async.AsyncWaitHandle.WaitOne(300)) { return $false }
        $client.EndConnect($async)  # throws when the connection was refused
        return $true
    } catch {
        return $false
    } finally {
        $client.Close()
    }
}

# Reason says why a read failed, for the menu text; Error holds the detail,
# for the log. 'Down': nothing accepts a connection on the port. 'Failed': the
# port answers but a request did not succeed (a timeout, an HTTP error, or a
# program on the port that is not the dashboard), so "not running" would be
# wrong. 'Old': a dashboard without the column setting.
function Read-DashboardColumns {
    $result = @{ Ok = $false; Columns = @(); Watched = @(); Reason = ''; Error = '' }
    if (-not $Config.DashboardBase) { $result.Reason = 'Off'; $result.Error = 'turned off'; return $result }
    $base = "$($Config.DashboardBase)".TrimEnd('/')
    if (-not (Test-DashboardPort $base)) {
        $result.Reason = 'Down'
        $result.Error = "nothing answers at $base"
        return $result
    }
    try {
        $cols = [Hibearnate.DashboardHttp]::Get("$base/api/columns", 1000, $DashboardMaxBytes) | ConvertFrom-Json -ErrorAction Stop
        $settings = [Hibearnate.DashboardHttp]::Get("$base/api/settings", 1000, $DashboardMaxBytes) | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $result.Reason = 'Failed'
        # The base exception: the outer one only says that the method call failed.
        $result.Error = $_.Exception.GetBaseException().Message
        return $result
    }
    # Something on the port answered with JSON, but not with a column list.
    if ($null -eq $cols -or $null -eq $cols.columns) {
        $result.Reason = 'Failed'
        $result.Error = "$base/api/columns did not return a column list"
        return $result
    }
    # An older dashboard has no hibearnate setting; it watches Working only.
    if (-not $settings.hibearnate -or $null -eq $settings.hibearnate.columns) {
        $result.Reason = 'Old'
        $result.Error = 'this dashboard version has no column setting'
        return $result
    }
    # A key goes back to the dashboard in the save and into the log, so it
    # must be short text with no control characters or line separators (the
    # dashboard's own keys are at most about 45 characters of a-z, 0-9 and
    # '_'). \p{Cc} covers C0, DEL and C1 (NEL is U+0085); \p{Zl} and \p{Zp}
    # are U+2028 and U+2029, where some editors also break lines. Categories,
    # not \u escapes, so this file stays ASCII (5.1 reads it as ANSI).
    $result.Columns = @(@($cols.columns) | Where-Object {
        $_ -and $_.kind -ne 'done' -and $_.key -is [string] -and $_.key -and
            $_.key.Length -le 64 -and $_.key -notmatch '[\p{Cc}\p{Zl}\p{Zp}]'
    } | ForEach-Object {
        [pscustomobject]@{ Key = [string]$_.key; Label = [string]$_.label }
    })
    $result.Watched = @(@($settings.hibearnate.columns) | ForEach-Object { [string]$_ })
    $result.Ok = $true
    return $result
}

# Saves the whole list of watched keys, not a toggle, so two quick clicks
# cannot cross. Returns the list the dashboard saved: it drops keys that are
# no longer columns, so the caller compares the answer with its request.
# Throws when the dashboard cannot be reached or refuses the write.
function Save-DashboardColumns([string[]]$Keys) {
    $base = "$($Config.DashboardBase)".TrimEnd('/')
    # [string[]] keeps an empty or one-item list a JSON array in 5.1.
    $body = @{ hibearnate = @{ columns = [string[]]@($Keys) } } | ConvertTo-Json -Depth 4 -Compress
    # No Origin header and a loopback Host, so the dashboard's write gate
    # lets this through, as it does for its own CLI.
    $saved = [Hibearnate.DashboardHttp]::Post("$base/api/settings", $body, 2000, $DashboardMaxBytes) |
        ConvertFrom-Json -ErrorAction Stop
    if (-not $saved.hibearnate -or $null -eq $saved.hibearnate.columns) {
        throw 'the dashboard did not return the column setting'
    }
    # The dashboard only drops keys, it never adds one. Keep only the keys
    # that were sent, so text from a program that is not the dashboard never
    # reaches the ticks or the log.
    return ,@(@($saved.hibearnate.columns) | ForEach-Object { [string]$_ } | Where-Object { $Keys -ccontains $_ })  # -ccontains: a key with other case was not sent
}

# Reads the busy leases in $LeaseDir. Returns @{ Active; Problems }, where
# Active holds @{ Name; Until (UTC) } for each lease that has not ended,
# sorted by name. A lease counts for at most AutoMaxMinutes after its file
# was last written, whatever its Until says: tools may write the file
# directly, and one that wrote a far Until and then crashed must not keep the
# machine awake. Ended leases are deleted. A file that vanishes or is locked
# during the read (a tool renewing or releasing it) is skipped without a
# problem; the next poll reads it again. Temp files that a killed writer
# (or an interrupted removal here) left behind are deleted after 10 minutes.
function Read-Leases {
    $result = @{ Active = @(); Problems = @() }
    if (-not (Test-Path -LiteralPath $LeaseDir)) { return $result }
    $now = (Get-Date).ToUniversalTime()
    $all = @(Get-ChildItem -LiteralPath $LeaseDir -File -ErrorAction SilentlyContinue)
    foreach ($stale in @($all | Where-Object {
            ($_.Extension -eq '.tmp' -or $_.Extension -eq '.ended') -and
            $_.LastWriteTimeUtc -lt $now.AddMinutes(-10) })) {
        try { [System.IO.File]::Delete($stale.FullName) } catch { }
    }
    # The extension test also skips the .tmp files of a write in progress.
    $files = @($all | Where-Object { $_.Extension -eq '.json' })
    foreach ($file in $files) {
        try {
            $text = [System.IO.File]::ReadAllText($file.FullName)  # UTF-8, with or without a BOM
        } catch {
            continue
        }
        try {
            $data = $text | ConvertFrom-Json -ErrorAction Stop
        } catch {
            $result.Problems += "$($file.Name): not valid JSON"
            continue
        }
        $name = [string]$data.Name
        if ($name -notmatch $LeaseNamePattern -or $name -ne $file.BaseName) {
            $result.Problems += "$($file.Name): Name must match the file name and be 1 to 24 letters, digits, '.', '_' or '-'"
            continue
        }
        # Windows PowerShell 5.1 leaves ISO 8601 dates as strings. Require an
        # offset or Z: without one, the time would silently mean local time.
        $untilText = [string]$data.Until
        $parsed = [DateTimeOffset]::MinValue
        if ($untilText -notmatch '(Z|[+-]\d\d:\d\d)$' -or
            -not [DateTimeOffset]::TryParse($untilText, [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $result.Problems += "$($file.Name): Until is not an ISO 8601 time with Z or an offset"
            continue
        }
        $until = $parsed.UtcDateTime
        # A write time in the future (a copied or restored file, a clock
        # stepped back) would carry the cap with it. Clamping the limit to
        # now + AutoMaxMinutes would not help, since now moves on each poll,
        # so ignore the file instead. One minute allows for small clock fixes.
        if ($file.LastWriteTimeUtc -gt $now.AddMinutes(1)) {
            $result.Problems += "$($file.Name): the file's write time is in the future"
            continue
        }
        $limit = $file.LastWriteTimeUtc.AddMinutes($Config.AutoMaxMinutes)
        if ($until -gt $limit) { $until = $limit }
        if ($until -le $now) {
            # A tool may renew the lease at any moment, so check and delete
            # the same file: move it out of the way (atomic; a renewal after
            # this lands as a new .json), then compare the moved file's write
            # time with the one read. A renewal that landed before the move is
            # put back, unless a newer renewal already took its place.
            $ended = "$($file.FullName).$([guid]::NewGuid().ToString('N')).ended"
            try {
                [System.IO.File]::Move($file.FullName, $ended)
                if ([System.IO.File]::GetLastWriteTimeUtc($ended) -eq $file.LastWriteTimeUtc) {
                    [System.IO.File]::Delete($ended)
                } else {
                    try { [System.IO.File]::Move($ended, $file.FullName) } catch { [System.IO.File]::Delete($ended) }
                }
            } catch { }
            continue
        }
        $result.Active += [pscustomobject]@{ Name = $name; Until = $until }
    }
    $result.Active = @($result.Active | Sort-Object Name)
    return $result
}

# ---------------------------------------------------------------- display loop

# Counts "Display off" changes in a sliding window, to spot a screen that turns
# off and comes back by itself again and again (a monitor, dock or cable that
# drops its connection). The functions take the state as a parameter, so the
# self-test can feed made-up times to a fresh one.
function New-DisplayLoopState {
    @{
        Offs        = New-Object 'System.Collections.Generic.Queue[datetime]'
        Active      = $false               # warned, and not quiet for DisplayLoopQuietMinutes yet
        HotUntil    = [datetime]::MinValue # when the count falls below the limit, if no off follows
        LastLog     = [datetime]::MinValue # last warning line, for the hourly repeat
        NotePending = $false               # warned while the screen was off; show the note at the next "on"
        NoteCount   = 0                    # offs in the window at the warning
        NoteAt      = [datetime]::MinValue # local time of the warning, for the note text
    }
}

# Drops offs that left the window. Returns $true when a warned loop has been
# below the limit for DisplayLoopQuietMinutes, which ends it: the next loop
# warns again. The tray passes UTC times: local time repeats an hour when
# daylight saving time ends, which would keep old offs in the window. A clock
# set back (a time sync) still keeps offs until the clock passes them; that
# lasts at most as long as the jump.
function Update-DisplayLoop($Loop, [datetime]$Now) {
    $cut = $Now.AddMinutes(-$Config.DisplayLoopWindowMinutes)
    while ($Loop.Offs.Count -gt 0 -and $Loop.Offs.Peek() -le $cut) { [void]$Loop.Offs.Dequeue() }
    if ($Loop.Active -and $Now -ge $Loop.HotUntil.AddMinutes($Config.DisplayLoopQuietMinutes)) {
        $Loop.Active = $false
        return $true
    }
    return $false
}

# The note for a warning at $At (local time), shown at $Now. A note held while
# the screen stayed off (over a sleep, for example) can be shown much later,
# so it gives the date when the warning was not today.
function Format-DisplayLoopNote([int]$Count, [datetime]$At, [datetime]$Now) {
    $when = if ($At.Date -eq $Now.Date) { $At.ToString('HH:mm') } else { $At.ToString('yyyy-MM-dd HH:mm') }
    return 'The screen turned off and on {0} times in {1} minutes, at {2}. A monitor, dock or cable can cause this. The laptop cannot rest while it continues.' -f $Count, $Config.DisplayLoopWindowMinutes, $when
}

# Records one off. Returns 'warn' for the first warning of a loop, 'repeat'
# when the loop has gone on for DisplayLoopLogMinutes since the last warning
# line, and '' otherwise.
function Add-DisplayOff($Loop, [datetime]$At) {
    $null = Update-DisplayLoop $Loop $At
    $Loop.Offs.Enqueue($At)
    $count = $Loop.Offs.Count
    if ($count -lt $Config.DisplayLoopCount) { return '' }
    # The count stays at or above the limit until the oldest of the newest
    # DisplayLoopCount offs leaves the window.
    $offs = $Loop.Offs.ToArray()
    $Loop.HotUntil = $offs[$count - $Config.DisplayLoopCount].AddMinutes($Config.DisplayLoopWindowMinutes)
    if (-not $Loop.Active) {
        $Loop.Active = $true
        $Loop.LastLog = $At
        return 'warn'
    }
    if (($At - $Loop.LastLog).TotalMinutes -ge $Config.DisplayLoopLogMinutes) {
        $Loop.LastLog = $At
        return 'repeat'
    }
    return ''
}

# For the self-test: offs every 40 s (the loop seen in the field) must warn
# once at the limit, repeat the log line once an hour, end after the quiet
# time, and warn again for a new loop. Offs at the normal rate never warn.
# Returns the problems found; none means it works.
function Test-DisplayLoopCounter {
    $problems = @()
    $loop = New-DisplayLoopState
    $t = Get-Date '2026-01-01 12:00:00'
    $results = @()
    for ($i = 1; $i -le 120; $i++) {  # 80 minutes of a 40 s loop
        $results += Add-DisplayOff $loop $t
        $t = $t.AddSeconds(40)
    }
    $firstWarn = [array]::IndexOf($results, 'warn') + 1
    if ($firstWarn -ne $Config.DisplayLoopCount) { $problems += "first warning at off $firstWarn, expected $($Config.DisplayLoopCount)" }
    $warns = @($results | Where-Object { $_ -eq 'warn' }).Count
    $repeats = @($results | Where-Object { $_ -eq 'repeat' }).Count
    if ($warns -ne 1) { $problems += "$warns warnings in one loop, expected 1" }
    if ($repeats -ne 1) { $problems += "$repeats repeated log lines in 80 minutes, expected 1" }
    if (Update-DisplayLoop $loop $t.AddMinutes($Config.DisplayLoopQuietMinutes)) {
        $problems += 'the loop ended before it was quiet for the quiet time'
    }
    if (-not (Update-DisplayLoop $loop $t.AddMinutes($Config.DisplayLoopWindowMinutes + $Config.DisplayLoopQuietMinutes))) {
        $problems += 'the loop did not end after the quiet time'
    }
    $t = $t.AddHours(2)
    $again = @()
    for ($i = 1; $i -le $Config.DisplayLoopCount; $i++) { $again += Add-DisplayOff $loop $t; $t = $t.AddSeconds(40) }
    if ($again[-1] -ne 'warn') { $problems += 'a new loop after the quiet time did not warn' }
    $normal = New-DisplayLoopState
    $t = Get-Date '2026-01-01 12:00:00'
    for ($i = 1; $i -le 50; $i++) {  # 4 offs in every 10 minutes, the busiest normal rate seen
        if (Add-DisplayOff $normal $t) { $problems += 'offs at the normal rate gave a warning'; break }
        $t = $t.AddSeconds(150)
    }
    $at = Get-Date '2026-01-01 12:38:00'
    if ((Format-DisplayLoopNote 8 $at $at.AddMinutes(5)) -notlike '* at 12:38. *') { $problems += 'a note shown the same day does not give the time only' }
    if ((Format-DisplayLoopNote 8 $at $at.AddDays(1)) -notlike '* at 2026-01-01 12:38. *') { $problems += 'a note shown the next day does not give the date' }
    return $problems
}

# ---------------------------------------------------------------- single instance

# Taken before the self-test too: the self-test rewrites the power settings,
# and a running tray would keep showing the state it thinks it applied.
# Ownership comes from WaitOne(0), not from the createdNew flag of the
# constructor: createdNew only says whether the named mutex already existed,
# so any handle left open (for example by a self-test run inside an
# interactive shell) would make every later start think a tray was running.
$mutex = New-Object System.Threading.Mutex($false, 'Local\Hibearnate')
try {
    $owned = $mutex.WaitOne(0)
} catch [System.Threading.AbandonedMutexException] {
    $owned = $true  # the previous owner died without releasing it; we own it now
}
if (-not $owned) {
    $mutex.Dispose()
    if ($SelfTest) {
        $Host.UI.WriteErrorLine('The tray app is running. Use Exit in its menu, then run -SelfTest again.')
        exit 1
    }
    Write-Log 'Second instance exited; one is already running.'
    # Say so: a start from the Start menu otherwise does nothing visible. The
    # running tray shows the note, so this process exits at once. Install.ps1
    # and Uninstall.ps1 find the tray by command line, so a copy that stayed
    # open here would read as a tray. A missing event means the tray is still
    # starting or is on its way out, and it cannot show a note anyway.
    $showEvent = $null
    if ([System.Threading.EventWaitHandle]::TryOpenExisting('Local\Hibearnate.Show', [ref]$showEvent)) {
        [void]$showEvent.Set()
        $showEvent.Dispose()
    }
    return
}

# ---------------------------------------------------------------- self-test

if ($SelfTest) {
    try {
        Save-Baseline  # the self-test writes settings too
        'Settings before:'
        foreach ($key in $Settings.Keys) {
            $v = [Hibearnate.PowerSettings]::Read($Settings[$key].Sub, $Settings[$key].Id)
            '  {0,-15} AC={1,-10} DC={2}' -f $key, $v[0], $v[1]
        }
        foreach ($name in 'KeepWorking', 'Away') {
            $failed = Set-PowerProfile $name
            if ($failed) { "Profile $name FAILED: $($failed -join '; ')" } else { "Profile $name applied and verified." }
        }
        [Hibearnate.PowerSettings]::KeepSystemAwake($false)

        $activity = New-Object Hibearnate.ClaudeActivity 'claude.exe'
        $null = $activity.Sample($Config.ClaudeBusyCpuMs)
        Start-Sleep -Seconds $Config.PollSeconds
        $sample = $activity.Sample($Config.ClaudeBusyCpuMs)
        'Claude sessions: {0}, busy: {1}, new processes: {2}, max CPU ms in {3}s: {4:N0}' -f $sample.Sessions, $sample.BusySessions, $sample.Spawns, $Config.PollSeconds, $sample.MaxCpuMs
        "  per session (pid:cpu+spawns): $($sample.Detail)"
        $leases = Read-Leases
        "Busy leases: $(@($leases.Active).Count) in $LeaseDir"
        foreach ($l in $leases.Active) { '  {0}: until {1:yyyy-MM-dd HH:mm:ss}' -f $l.Name, $l.Until.ToLocalTime() }
        foreach ($p in $leases.Problems) { "  PROBLEM: $p" }
        # Next to the leases: the dashboard's lease follows these columns.
        $dash = Read-DashboardColumns
        if ($dash.Ok) {
            $watchedLabels = @($dash.Columns | Where-Object { $dash.Watched -contains $_.Key } | ForEach-Object { $_.Label })
            "Dashboard watched columns: $(if ($watchedLabels) { $watchedLabels -join ', ' } else { '(none; the dashboard never keeps Auto awake)' })"
        } else {
            "Dashboard watched columns: unknown ($($dash.Error))"
        }
        "Idle for: $(Format-Span ([Hibearnate.UserIdle]::Get()))"
        $loopProblems = @(Test-DisplayLoopCounter)
        if ($loopProblems) { "Display loop counter FAILED: $($loopProblems -join '; ')" }
        else { "Display loop counter: warns at $($Config.DisplayLoopCount) offs in $($Config.DisplayLoopWindowMinutes) minutes, once per loop" }
        $restart = Read-RestartCommands
        "Restart commands: $(@($restart.Commands).Count) in $CommandsPath"
        foreach ($c in $restart.Commands) {
            '  {0}: stop {1}; start {2}; hotkey {3}' -f $c.Name, ($c.Stop -join ', '),
                $(if ($c.Start) { "$($c.Start) $($c.Arguments)".Trim() } else { '(none)' }),
                $(if ($c.Hotkey) { $c.Hotkey.Text } else { '(none)' })
        }
        foreach ($p in $restart.Problems) { "  PROBLEM: $p" }
        foreach ($w in $restart.Warnings) { "  WARNING: $w" }
        # Not $thermal: variable names ignore case, and $Thermal is the tray's state.
        $heat = Get-ThermalHistory
        $source = if (Test-Path -LiteralPath $ThermalPath) { "plus $ThermalPath" } else { "no record yet at $ThermalPath" }
        "Thermal hibernates in the last $($Config.ThermalHistoryDays) days: $(@($heat.Events).Count) (System log read in $($heat.Ms) ms, $source)"
        foreach ($e in $heat.Events) { "  $(Format-ThermalLine $e)" }
        if ($heat.Problem) { "  PROBLEM: $($heat.Problem)" }
        $memory = [Hibearnate.SystemHealth]::Memory()
        "Memory: $($memory.UsedPercent)% of $($memory.TotalMb) MB in use, $($memory.CommitPercent)% committed; most: $([Hibearnate.SystemHealth]::TopMemory(3))"
        # Waits, unlike the tray: there is no later poll here.
        'Sleeps in the last 24 hours, and who asked for them:'
        try {
            $slept = @(ConvertTo-Sleeps ([Hibearnate.KernelPowerLog]::Read([int[]]$SleepEventIds, [datetime]::UtcNow.AddHours(-24), $Config.SleepReadMs, $Config.SleepReadMax)) @())
            if ($slept.Count -eq 0) { '  (none)' }
            foreach ($one in $slept) { "  $(Format-SleepLine $one)" }
        } catch { "  PROBLEM: $(Format-OneLine $_.Exception.Message)" }
    } finally {
        # Release and close the handle: in an interactive shell the process
        # lives on, and an open handle would outlive this run.
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    }
    return
}

# Uninstall.ps1 sets this event to ask the tray to exit cleanly (and so put
# the Away settings back) instead of being killed in Keep Working.
$ExitEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, 'Local\Hibearnate.Exit')
$ExitEvent.Reset()

# A second start sets this and exits; $ShowTimer answers with a note.
# Auto-reset, so one start shows one note.
$ShowEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\Hibearnate.Show')
$ShowEvent.Reset()

# ---------------------------------------------------------------- state

$State = @{
    Mode            = 'Away'      # Away | KeepWorking | Auto
    Effective       = 'Away'      # profile actually applied: Away | KeepWorking | None (nothing written yet)
    KeepUntil       = $null       # [datetime] for timed Keep Working
    KeepMinutes     = 0           # the Keep Working choice, so the menu can mark it (0 = until switched back)
    AutoAwakeSince  = $null       # start of the current Auto keep-awake stretch
    AutoLastBusy    = $null       # last poll with a busy signal
    AutoCapped      = $false      # cap reached; stays Away until signals go quiet
    AutoReason      = ''
    AutoBusyNow     = ''          # signals busy at the last Auto poll ('' = none); the tooltip names them while capped
    AutoBusyText    = ''          # the last busy signal, as words for a warning
    LeaseNames      = ''          # active lease names at the last Auto poll, to log changes
    LeaseProblems   = ''          # lease file problems at the last Auto poll, to log changes
    DashboardError  = ''          # why the last column read failed, to log changes
    CapSlept        = $false      # the laptop slept since the cap was reached
    PendingHibernate = $false
    LidClosedAt     = $null       # time of the last lid close, $null while the lid is open
    Drift           = ''          # settings that are not the applied profile any more, as text
    # Keep screen on: separate from Mode, so it works with Away, Keep Working
    # and Auto. Only an execution-state request, never a power-plan write.
    ScreenOn        = $false
    ScreenUntil     = $null       # [datetime] for a timed Keep screen on
    ScreenMinutes   = 0           # the choice, so the menu can mark it (0 = until switched back)
}

$Activity = New-Object Hibearnate.ClaudeActivity 'claude.exe'
$State.LastDisplayOn = $null
$State.NoBaseline = $false   # true while the originals could not be recorded (no setting is changed)
$Thermal = @{ Failures = 0; RetryAt = $null; Count = 0; LastUtc = $null }  # failed System log reads in a row, and when to try again
$State.LastPoll = $null      # time of the last wake check (poll or lid event), to spot a wake
$State.LastResume = $null    # time of the last wake, caps the idle time
$DisplayLoop = New-DisplayLoopState  # display offs in the last DisplayLoopWindowMinutes, for the loop warning
$Steps = @{}                 # poll steps that fail now, see Add-StepResult
# Why the laptop slept. ReportedUtc: sleeps up to here are in the log already.
$Sleep = @{ ReadAt = $null; Task = $null; ReportedUtc = [datetime]::UtcNow; OwnUtc = @(); Last = $null; Resleep = $null }
$Health = @{ Alerts = @{}; Notes = [ordered]@{}; NotedUtc = @{}; TopMemory = ''; DiskFreeGb = $null; DiskTotalGb = $null
    SlowUtc = $null; Memory = $null; KilledUtc = $null; StatusUtc = $null; StatusText = ''; StatusFailed = $false }
$StartedUtc = [datetime]::UtcNow

# ---------------------------------------------------------------- tray icon

# The bear face from BearIcon.ps1. Green = Away, red = Keep Working, orange
# = Auto, so switching Keep Working to Auto visibly changes the icon even
# while Auto keeps the machine awake. The eyes show what is applied right
# now: closed (sleeping) = the Away settings, open = staying awake. Drawn at
# 32 px; Windows scales it.
function New-BearIcon([System.Drawing.Color]$Fur, [bool]$Awake, [bool]$Auto) {
    $bmp = New-BearBitmap $Fur $Awake $Auto
    [System.Drawing.Icon]::FromHandle($bmp.GetHicon())
}

$Icons = @{
    Away            = New-BearIcon ([System.Drawing.Color]::SeaGreen) $false $false
    KeepWorking     = New-BearIcon ([System.Drawing.Color]::OrangeRed) $true $false
    AutoAway        = New-BearIcon ([System.Drawing.Color]::Orange) $false $true
    AutoKeepWorking = New-BearIcon ([System.Drawing.Color]::Orange) $true $true
}

$Tray = New-Object System.Windows.Forms.NotifyIcon
$Tray.Icon = $Icons.Away
$Tray.Text = 'Hibearnate: Away'
$Tray.Visible = $true

function Update-Tray {
    $text = switch ($State.Mode) {
        'Away' { 'Hibearnate: Away (lid hibernates)' }
        'KeepWorking' {
            if ($State.KeepUntil) {
                'Hibearnate: Keep Working, {0} left' -f (Format-Span ($State.KeepUntil - (Get-Date)))
            } else {
                'Hibearnate: Keep Working until switched back'
            }
        }
        'Auto' {
            if ($State.Effective -eq 'KeepWorking') { "Hibearnate: Auto, awake ($($State.AutoReason))" }
            # Capped and still busy: name what is busy, lease first, so the cut
            # at 63 characters keeps the name. Quiet: the cap clears after
            # AutoQuietMinutes, and there is nothing to name.
            elseif ($State.AutoCapped -and $State.AutoBusyNow) { "Hibearnate: Auto, Away (cap; $($State.AutoBusyNow))" }
            elseif ($State.AutoCapped) { 'Hibearnate: Auto, Away (time cap reached)' }
            elseif ($null -ne (Get-LowBattery)) { 'Hibearnate: Auto, Away (battery low)' }
            else { 'Hibearnate: Auto, Away (all quiet)' }
        }
    }
    if ($State.NoBaseline) { $text = 'Hibearnate: originals not recorded, no changes made' }
    # Prefixed, not appended: the truncation below cuts the end, and this is
    # the part that answers "will my test run lock?".
    if ($State.ScreenOn) { $text = 'Screen on. ' + $text }
    # NotifyIcon throws on tooltip text longer than 63 characters.
    if ($text.Length -gt 63) { $text = $text.Substring(0, 63) }
    $Tray.Text = $text
    # Effective is 'None' until a profile is applied; show the Away bear then.
    $shown = if ($State.Effective -eq 'KeepWorking') { 'KeepWorking' } else { 'Away' }
    $iconKey = if ($State.Mode -eq 'Auto') { 'Auto' + $shown } else { $shown }
    $Tray.Icon = $Icons[$iconKey]

    $MenuAway.Checked = $State.Mode -eq 'Away'
    $MenuKeep.Checked = $State.Mode -eq 'KeepWorking'
    # Show the chosen duration: a check on its submenu item, and the time left
    # on the parent item, so the open menu answers "which one did I pick?".
    foreach ($item in $MenuKeep.DropDownItems) {
        $item.Checked = $State.Mode -eq 'KeepWorking' -and [int]$item.Tag -eq $State.KeepMinutes
    }
    $MenuKeep.Text = if ($State.Mode -ne 'KeepWorking') { 'Keep Working' }
        elseif ($State.KeepUntil) { 'Keep Working ({0} left)' -f (Format-Span ($State.KeepUntil - (Get-Date))) }
        else { 'Keep Working (until switched back)' }
    $MenuAuto.Checked = $State.Mode -eq 'Auto'

    # A preset is marked when it was the choice; any other number came from
    # "Custom time...", so that item is marked instead.
    $presetChosen = $Config.ScreenOnChoices -contains $State.ScreenMinutes
    foreach ($item in $MenuScreen.DropDownItems) {
        if ($item -is [System.Windows.Forms.ToolStripSeparator]) { continue }
        $item.Checked = $State.ScreenOn -and $(
            if ($item.Tag -is [int]) { $item.Tag -eq $State.ScreenMinutes }
            elseif ($item.Tag -eq 'custom') { -not $presetChosen }
            else { $false })
    }
    $MenuScreenOff.Enabled = $State.ScreenOn
    $MenuScreen.Checked = $State.ScreenOn
    $MenuScreen.Text = if (-not $State.ScreenOn) { 'Keep screen on' }
        elseif ($State.ScreenUntil) { 'Keep screen on ({0} left)' -f (Format-Span ($State.ScreenUntil - (Get-Date))) }
        else { 'Keep screen on (until switched back)' }
}

function Show-Note([string]$Text) {
    $Tray.ShowBalloonTip(5000, 'Hibearnate', $Text, [System.Windows.Forms.ToolTipIcon]::Info)
}

# ---------------------------------------------------------------- mode changes

function Set-Effective([string]$Name, [string]$Why) {
    # Fail closed: without a record of the original settings, change nothing,
    # so the originals cannot be lost. Invoke-Poll retries the record.
    if ($State.NoBaseline) {
        Write-Log "Skipped $Name ($Why): the original settings are not recorded yet"
        return
    }
    # Drift: another program changed the settings since. Then "Away" again is
    # not a no-op, it is the repair, and the warning tells the user to do it.
    if ($State.Effective -eq $Name -and $Why -ne 'launch' -and -not $State.Drift) { return }
    $failed = Set-PowerProfile $Name
    $State.Effective = $Name
    $State.Drift = ''
    if ($failed) {
        Write-Log "WARNING: $Name applied with errors: $($failed -join '; ')"
        Show-Note "Some $Name settings did not apply. See the log."
    }
    Write-Log "Profile $Name ($Why)"
}

function Enter-Away([string]$Why) {
    $State.Mode = 'Away'
    $State.KeepUntil = $null
    Set-Effective 'Away' $Why
    Update-Tray
}

function Enter-KeepWorking([int]$Minutes) {
    $State.Mode = 'KeepWorking'
    $State.KeepUntil = if ($Minutes -gt 0) { (Get-Date).AddMinutes($Minutes) } else { $null }
    $State.KeepMinutes = $Minutes
    $State.PendingHibernate = $false
    Set-Effective 'KeepWorking' "manual, $(Format-Minutes $Minutes)"
    Update-Tray
}

function Enter-Auto {
    $State.Mode = 'Auto'
    $State.KeepUntil = $null
    $State.AutoCapped = $false
    $State.CapSlept = $false
    $State.PendingHibernate = $false
    # Coming from Keep Working, stay awake through one quiet period rather than
    # dropping straight to Away. Coming from Away, wait for a real busy signal.
    if ($State.Effective -eq 'KeepWorking') {
        $State.AutoAwakeSince = Get-Date
        $State.AutoLastBusy = Get-Date
        $State.AutoReason = 'from Keep Working'
    } else {
        $State.AutoAwakeSince = $null
        $State.AutoLastBusy = $null
    }
    # The CPU baseline is stale while Auto is off; reset it so the first delta is not inflated.
    $null = $Activity.Sample($Config.ClaudeBusyCpuMs)
    # Leases are read only in Auto, so log the current set again on entry.
    $State.LeaseNames = ''
    $State.LeaseProblems = ''
    Write-Log 'Mode Auto'
    Update-AutoMode
    Update-Tray
}

# $true for WakeHoldMinutes after a wake. In that time this app never
# hibernates the laptop, whatever ended: the user just opened it. The Away
# timers of Windows still apply, so a laptop that woke in a bag goes back to
# standby and then hibernates without this app.
function Test-JustWoke {
    if (-not $State.LastResume) { return $false }
    return ((Get-Date) - $State.LastResume).TotalMinutes -lt $Config.WakeHoldMinutes
}

# Called whenever a keep-awake stretch ends on its own (timer, Auto, cap).
# Arms a hibernate that fires on a later poll once nobody is using the machine.
function Complete-Work([string]$Why) {
    Write-Log "Work ended: $Why"
    if (Test-JustWoke) {
        # Not armed for later either: a stretch that ends right after a wake
        # is mostly one from before the sleep (its timer or its quiet period
        # ran on while the laptop was off), and the user is back.
        $State.PendingHibernate = $false
        Write-Log "No hibernate for this: the laptop woke less than $($Config.WakeHoldMinutes) minutes ago. The Away timers apply."
        Show-Note "$Why. Back to Away."
        return
    }
    $State.PendingHibernate = $true
    Show-Note "$Why. Back to Away; the machine will hibernate when idle."
    Test-PendingHibernate
}

function Invoke-Hibernate([string]$Why) {
    $State.PendingHibernate = $false
    if ($State.Mode -ne 'Auto') { $State.Mode = 'Away' }
    $State.KeepUntil = $null
    Set-Effective 'Away' 'before hibernate'
    Update-Tray
    Write-Log "Hibernating: $Why"
    # So the sleep report can tell this request from another program's.
    $Sleep.OwnUtc = @(@($Sleep.OwnUtc) + [datetime]::UtcNow | Select-Object -Last 20)
    try {
        [Hibearnate.PowerSettings]::Hibernate()
        # SetSuspendState returns after the laptop is on again, so this is a
        # wake. Set here and not only by the next poll: whatever runs between
        # the two must already see it.
        $State.LastResume = Get-Date
    } catch {
        Write-Log "ERROR: hibernate failed: $_"
        Show-Note 'Hibernate failed. See the log.'
    }
}

# Time since the last keyboard or mouse input, but never more than the time
# since the last wake. GetLastInputInfo keeps counting through a hibernate or
# standby, so right after a wake it reports the whole time the machine was off
# (seen: "idle 4h 25m" one second after the lid opened), and the lid state can
# still say "closed" until Windows sends the lid-open notice.
function Get-EffectiveIdle {
    $idle = [Hibearnate.UserIdle]::Get()
    if ($State.LastResume) {
        $sinceWake = (Get-Date) - $State.LastResume
        if ($sinceWake -lt $idle) { return $sinceWake }
    }
    return $idle
}

# Real keyboard or mouse input since the last wake. A lid that opens, or a
# wake with nobody there, is not input.
function Test-InputSinceWake {
    if (-not $State.LastResume) { return $true }
    return [Hibearnate.UserIdle]::Get() -lt ((Get-Date) - $State.LastResume)
}

function Test-PendingHibernate {
    if (-not $State.PendingHibernate -or $State.Effective -ne 'Away') { return }
    # Keep screen on means someone needs the session as it is (for example a
    # screen reader test run that sends no real input). Keep the hibernate
    # pending; it is checked again when Keep screen on ends.
    if ($State.ScreenOn) { return }
    # The hard rule, at the one place that hibernates. Update-WakeState cancels
    # a pending hibernate at a wake and Complete-Work arms none after it, so
    # this is the net under both.
    if (Test-JustWoke) {
        $State.PendingHibernate = $false
        Write-Log 'Pending hibernate canceled: just woke'
        return
    }
    $idle = Get-EffectiveIdle
    $lidClosed = $Window.LidOpen -eq $false
    if ($idle.TotalSeconds -lt 60) {
        # Someone is at the keyboard (for example docked with the lid shut).
        $State.PendingHibernate = $false
        Write-Log 'Pending hibernate canceled: user active'
    } elseif ($lidClosed -and $idle.TotalMinutes -ge $Config.HibernateIdleLidClosed) {
        # The lid was closed a moment ago, and in Away that makes Windows
        # hibernate by itself. A second request from here at the same time can
        # stay queued through the hibernate and put the laptop to sleep again
        # right after the user wakes it. So Windows goes first; this one is for
        # a lid that was already closed when the work ended.
        if ($State.LidClosedAt -and ((Get-Date) - $State.LidClosedAt).TotalSeconds -lt $Config.LidGraceSeconds) { return }
        Invoke-Hibernate "work ended, lid closed, idle $(Format-Span $idle)"
    } elseif ($idle.TotalMinutes -ge $Config.HibernateIdleLidOpen) {
        Invoke-Hibernate "work ended, idle $(Format-Span $idle)"
    }
}

function Update-AutoMode {
    $sample = $Activity.Sample($Config.ClaudeBusyCpuMs)
    # The dashboard is not read here: it reports its busy cards as a lease
    # (agent-dashboard-<port>), like any other tool (#6).
    $leases = Read-Leases
    $names = @($leases.Active | ForEach-Object { $_.Name })
    $now = Get-Date

    # The tooltip shows only the first lease; the log names them all.
    $nameText = $names -join ', '
    if ($nameText -ne $State.LeaseNames) {
        Write-Log $(if ($names.Count -gt 0) { "Busy leases: $nameText" } else { 'Busy leases: none' })
        $State.LeaseNames = $nameText
    }
    $problemText = $leases.Problems -join '; '
    if ($problemText -ne $State.LeaseProblems) {
        if ($problemText) { Write-Log "WARNING: lease files ignored: $problemText" }
        $State.LeaseProblems = $problemText
    }

    $busy = ($names.Count -gt 0) -or ($sample.BusySessions -gt 0)
    $reasons = @()
    # The lease name first, so the tooltip still names the tool when it is truncated.
    if ($names.Count -gt 0) { $reasons += $names[0] + $(if ($names.Count -gt 1) { " +$($names.Count - 1)" }) }
    if ($sample.BusySessions -gt 0) { $reasons += "$($sample.BusySessions) busy" }
    if ($busy) {
        $State.AutoLastBusy = $now
        $State.AutoReason = $reasons -join ', '
        # For a sentence in a warning, where "2 busy" does not read.
        $State.AutoBusyText = if ($names.Count -eq 0) { 'a Claude session' }
            elseif ($names[0] -like 'agent-dashboard-*') { 'the agent dashboard' } else { $names[0] }
    }
    # AutoReason keeps the last busy signal; this is only what is busy now.
    # While capped, it tells the user what holds the cap (for example a stale
    # dashboard card after an interrupted reply), so they know what to end.
    $State.AutoBusyNow = if ($busy) { $reasons -join ', ' } else { '' }

    if ($TraceAuto) {
        Write-Log ('Auto poll: leases={0} sessions={1} busy={2} spawns={3} maxCpuMs={4:N0} [{5}]' -f $names.Count, $sample.Sessions, $sample.BusySessions, $sample.Spawns, $sample.MaxCpuMs, $sample.Detail)
    }

    $quiet = -not $State.AutoLastBusy -or ($now - $State.AutoLastBusy).TotalMinutes -ge $Config.AutoQuietMinutes

    if ($State.AutoCapped) {
        if ($quiet) {
            $State.AutoCapped = $false
            $State.CapSlept = $false
            Write-Log 'Auto: signals quiet, time cap cleared'
        } elseif ($State.CapSlept -and (Test-InputSinceWake)) {
            # The cap is for a laptop that nobody looks after. It slept since,
            # and somebody uses it again. Without this, a card that stayed busy
            # over a night kept the cap, and the laptop went to standby 5
            # minutes into the first task of the morning.
            $State.AutoCapped = $false
            $State.CapSlept = $false
            Write-Log 'Auto: time cap cleared, the laptop slept and is in use again'
        }
        return
    }

    if ($State.Effective -eq 'Away' -and $busy) {
        if ($null -ne (Get-LowBattery)) { return }  # Test-Battery would only end it again
        $State.AutoAwakeSince = $now
        $State.PendingHibernate = $false
        Set-Effective 'KeepWorking' "Auto: $($State.AutoReason)"
    } elseif ($State.Effective -eq 'KeepWorking') {
        if (($now - $State.AutoAwakeSince).TotalMinutes -ge $Config.AutoMaxMinutes) {
            $State.AutoCapped = $true
            $State.CapSlept = $false
            Set-Effective 'Away' 'Auto: time cap reached'
            Complete-Work "Auto stayed awake for $(Format-Minutes $Config.AutoMaxMinutes)"
        } elseif ($quiet) {
            Set-Effective 'Away' 'Auto: all quiet'
            Complete-Work 'Claude sessions and busy tools went quiet'
        }
    }
}

# Returns the battery percent (0-100) when on battery at or below the floor,
# otherwise $null. BatteryLifePercent is a float, and 0.15f widens to
# 0.15000000596, so compare whole percents rather than fractions.
function Get-LowBattery {
    $power = [System.Windows.Forms.SystemInformation]::PowerStatus
    if ($power.PowerLineStatus -ne 'Offline') { return $null }
    $percent = [int][math]::Round($power.BatteryLifePercent * 100)
    if ($percent -le $Config.BatteryFloorPercent) { return $percent }
    return $null
}

# Low battery ends Keep Working the same way a timer does: back to Away, then
# hibernate once nobody is using the machine (after 2 idle minutes with the lid
# shut). Not an immediate hibernate: that path had no idle check, and in Auto
# it looped (wake, card still busy, Keep Working again, hibernate again).
# Windows still hibernates on its own at the critical level (2% on this machine).
function Test-Battery {
    if ($State.Effective -ne 'KeepWorking') { return }
    $percent = Get-LowBattery
    if ($null -eq $percent) { return }
    if ($State.Mode -eq 'Auto') {
        Set-Effective 'Away' "Auto: battery at $percent%"
    } else {
        Enter-Away "battery at $percent%"
    }
    Complete-Work "Battery at $percent%"
}

# ---------------------------------------------------------------- keep screen on

# Holds a "display required" request, so the display does not turn off on its
# timer, and the session does not lock when Windows requires sign-in at
# display off. Writes no power setting: nothing to restore, and Windows drops
# the request when the process ends, so no exit path needs to undo it.
function Enter-ScreenOn([int]$Minutes) {
    # Test-ScreenOn would end it at the next poll, after a second note. Say
    # it once instead, as Update-AutoMode does for Keep Working.
    $percent = Get-LowBattery
    if ($null -ne $percent) {
        Write-Log "Keep screen on not started: battery at $percent%"
        Show-Note "Battery at $percent%. Keep screen on did not start."
        return
    }
    [Hibearnate.PowerSettings]::KeepDisplayOn($true)
    $State.ScreenOn = $true
    $State.ScreenUntil = if ($Minutes -gt 0) { (Get-Date).AddMinutes($Minutes) } else { $null }
    $State.ScreenMinutes = $Minutes
    Write-Log "Keep screen on: $(Format-Minutes $Minutes)"
    Show-Note $(if ($Minutes -gt 0) { "The screen stays on for $(Format-Minutes $Minutes)." }
        else { 'The screen stays on until you turn this off.' })
    Update-Tray
}

function Exit-ScreenOn([string]$Why, [string]$Note) {
    if (-not $State.ScreenOn) { return }
    [Hibearnate.PowerSettings]::KeepDisplayOn($false)
    $State.ScreenOn = $false
    $State.ScreenUntil = $null
    $State.ScreenMinutes = 0
    Write-Log "Keep screen on ended: $Why"
    if ($Note) { Show-Note $Note }
    Update-Tray
}

# Called by every poll. Ends a timed Keep screen on, and ends any Keep screen
# on at the battery floor: a lit display drains the battery fastest.
function Test-ScreenOn {
    if (-not $State.ScreenOn) { return }
    if ($State.ScreenUntil -and (Get-Date) -ge $State.ScreenUntil) {
        Exit-ScreenOn 'time ended' 'Keep screen on ended. The screen turns off on its normal timer again.'
        return
    }
    $percent = Get-LowBattery
    if ($null -ne $percent) {
        Exit-ScreenOn "battery at $percent%" "Battery at $percent%. Keep screen on ended."
    }
}

# Asks for a number of minutes. Returns the number, or $null on Cancel.
# Modal on the UI thread; ShowDialog pumps messages, so the poll, the exit
# event and WM_ENDSESSION still run. The NumericUpDown keeps the value in
# range (it changes a typed value outside the range to the nearest limit).
function Read-ScreenOnMinutes {
    $form = New-Object System.Windows.Forms.Form
    try {
        $form.Text = 'Keep screen on'
        $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
        $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
        $form.MinimizeBox = $false
        $form.MaximizeBox = $false
        $form.ShowInTaskbar = $true   # so Alt+Tab finds it if it opens behind a window
        $form.TopMost = $true
        $form.AutoSize = $true
        $form.AutoSizeMode = [System.Windows.Forms.AutoSizeMode]::GrowAndShrink
        $form.Padding = New-Object System.Windows.Forms.Padding 12

        $layout = New-Object System.Windows.Forms.FlowLayoutPanel
        $layout.FlowDirection = [System.Windows.Forms.FlowDirection]::TopDown
        $layout.AutoSize = $true
        $layout.WrapContents = $false

        # The label comes right before the field in tab order, so its
        # mnemonic (Alt+M) moves to the field, and screen readers use it as
        # the field's name. AccessibleName says the same for safety.
        $label = New-Object System.Windows.Forms.Label
        $label.Text = "&Minutes (1 to $($Config.ScreenOnMaxMinutes)):"
        $label.AutoSize = $true
        $label.TabIndex = 0

        $number = New-Object System.Windows.Forms.NumericUpDown
        $number.Minimum = 1
        $number.Maximum = $Config.ScreenOnMaxMinutes
        $number.Value = 90
        $number.Width = 120
        $number.TabIndex = 1
        $number.AccessibleName = "Minutes (1 to $($Config.ScreenOnMaxMinutes))"
        # Focus goes to the edit box inside the NumericUpDown (an UpDownEdit,
        # a TextBox), not to the NumericUpDown itself, so name that box too.
        foreach ($child in $number.Controls) {
            if ($child -is [System.Windows.Forms.TextBox]) { $child.AccessibleName = $number.AccessibleName }
        }

        $buttons = New-Object System.Windows.Forms.FlowLayoutPanel
        $buttons.AutoSize = $true
        $buttons.TabIndex = 2
        $ok = New-Object System.Windows.Forms.Button
        $ok.Text = 'OK'
        $ok.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $cancel = New-Object System.Windows.Forms.Button
        $cancel.Text = 'Cancel'
        $cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
        $buttons.Controls.AddRange(@($ok, $cancel))

        $layout.Controls.AddRange(@($label, $number, $buttons))
        $form.Controls.Add($layout)
        $form.AcceptButton = $ok
        $form.CancelButton = $cancel
        # Start in the field with its text selected, so typing replaces it.
        # Handlers use the sender, not variables of this function: they run
        # later, from the message loop.
        $form.ActiveControl = $number
        $number.add_Enter({ param($s, $e) $s.Select(0, $s.Text.Length) })
        # A tray click gives this process the foreground, but the form must
        # take it, or the keyboard and NVDA stay in the old window.
        $form.add_Shown({ param($s, $e) $s.Activate() })

        if ($form.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
        # Reading Value validates text the user typed but did not commit.
        return [int]$number.Value
    } finally {
        $form.Dispose()
    }
}

# The poll timer does not run while the machine hibernates or sits in standby
# (Windows pauses desktop apps there), so a long gap since the last check means
# the machine just woke. Called before anything decides on idle time: by every
# poll, and by the lid handler, whose lid-closed notice can arrive before the
# first poll after a wake.
#
# The 3-poll threshold is a heuristic. A UI-thread stall longer than that also
# counts as a wake. That fails safe: this app does not hibernate the laptop for
# WakeHoldMinutes, and the Away timers apply instead.
function Update-WakeState {
    $now = Get-Date
    $woke = $false
    if ($State.LastPoll -and ($now - $State.LastPoll).TotalSeconds -gt 3 * $Config.PollSeconds) {
        $gap = $now - $State.LastPoll
        $State.LastResume = $now
        Write-Log "Woke after $(Format-Span $gap) without a check"
        $woke = $true
        # Whatever armed it was before the sleep, and the laptop has slept.
        if ($State.PendingHibernate) {
            $State.PendingHibernate = $false
            Write-Log 'Pending hibernate canceled: the laptop slept and woke'
        }
        # Auto's limit counts time awake, not time asleep. After a real rest it
        # starts over. After a short gap only the gap is taken off, so a UI
        # thread that stalls now and then cannot put the limit off for ever.
        if ($State.AutoAwakeSince) {
            $State.AutoAwakeSince = if ($gap.TotalMinutes -ge $Config.AutoQuietMinutes) { $now } else { $State.AutoAwakeSince + $gap }
        }
        if ($State.AutoCapped -and $gap.TotalMinutes -ge $Config.AutoQuietMinutes) { $State.CapSlept = $true }
        # Who asked for that sleep: a moment later, because the last events
        # reach the System log after the wake.
        $Sleep.ReadAt = $now.AddSeconds($Config.SleepReportDelaySeconds)
    }
    $State.LastPoll = $now
    # A thermal hibernate ends in a wake (or, when the power went off, in a
    # start). A failed read, and the second read after a wake, run from here
    # at the next poll after RetryAt.
    if ($woke -or ($Thermal.RetryAt -and $now -ge $Thermal.RetryAt)) {
        # Its own catch: the rest of the poll must run whatever happens here.
        try { Invoke-ThermalCheck $(if ($woke) { 'wake' } else { 'retry' }) } catch { Write-Log "ERROR in thermal check: $_" }
    }
}

# ---------------------------------------------------------------- who asked for the sleep

# After a wake, writes one log line for each sleep since the last report, with
# who asked for it: the lid, a button, an idle timer, heat, this app or another
# program. Without it, a laptop that goes back to sleep looks like a fault of
# this app, and nothing says if it was.
#
# The read runs on a pool thread and this looks at it at the next poll, so the
# UI thread never waits for the System log here.
function Update-SleepReport {
    if ($Sleep.Task) {
        if (-not $Sleep.Task.IsCompleted) { return }
        $task = $Sleep.Task
        $Sleep.Task = $null
        if ($task.IsFaulted) {
            Write-Log "WARNING: could not read who asked for the last sleep: $(Format-OneLine $task.Exception.GetBaseException().Message)"
            return
        }
        Write-SleepReport @(ConvertTo-Sleeps $task.Result $Sleep.OwnUtc)
    } elseif ($Sleep.ReadAt -and (Get-Date) -ge $Sleep.ReadAt) {
        $Sleep.ReadAt = $null
        # 24 hours back, not only to the last report: a sleep is judged by the
        # wake before it, and that one can be older.
        $Sleep.Task = [Hibearnate.KernelPowerLog]::ReadLater([int[]]$SleepEventIds, [datetime]::UtcNow.AddHours(-24), $Config.SleepReadMs, $Config.SleepReadMax)
    }
}

function Write-SleepReport($Sleeps) {
    $new = @($Sleeps | Where-Object { $_.TimeUtc -gt $Sleep.ReportedUtc })
    if ($new.Count -eq 0) {
        Write-Log 'Sleep report: the System log has no sleep for this gap'
        return
    }
    # A screen that comes on and goes off all night makes many short standby
    # times. The newest ones are the ones to look at.
    $shown = @($new | Select-Object -Last 5)
    if ($new.Count -gt $shown.Count) { Write-Log "Sleep report: $($new.Count - $shown.Count) earlier sleeps left out" }
    foreach ($one in $shown) { Write-Log "Sleep report: $(Format-SleepLine $one)" }
    $Sleep.Last = $new[-1]
    $Sleep.ReportedUtc = $new[-1].TimeUtc
    $again = $new | Where-Object { Test-Resleep $_ } | Select-Object -Last 1
    if ($again) {
        Write-Log "WARNING: went to sleep again right after a wake: $(Format-SleepLine $again)"
        $Sleep.Resleep = $again
    }
}

# ---------------------------------------------------------------- health and status file

# The settings that are not what the applied profile wrote, as text, or ''.
# Another program (a vendor's power tool, a changed power plan) can do this,
# and then "Away" no longer means that the lid hibernates: the laptop can stay
# on in a bag. The app only reports it. It does not write the values again by
# itself: two programs that both insist would change the plan all day, and a
# different plan can be the user's choice.
function Get-SettingsDrift {
    if (-not $Profiles.ContainsKey($State.Effective)) { return '' }
    $wanted = $Profiles[$State.Effective]
    $wrong = foreach ($key in $wanted.Keys) {
        $v = [Hibearnate.PowerSettings]::Read($Settings[$key].Sub, $Settings[$key].Id)
        if ($v[0] -ne $wanted[$key][0] -or $v[1] -ne $wanted[$key][1]) { $key }
    }
    return @($wrong) -join ', '
}

# Reads one fact. $null when that fails, with the same bookkeeping as a poll
# step: one fact that cannot be read must not hide the others.
function Read-Fact([string]$Name, [scriptblock]$Body) {
    $value = $null
    $problem = ''
    try { $value = & $Body } catch { $problem = Format-OneLine "$_" }
    $line = Add-StepResult $Steps $Name $problem ([datetime]::UtcNow)
    if ($line) { Write-Log $line }
    return $value
}

# Reads the facts, turns the alerts on and off, and writes each change to the
# log. Runs in every poll. The disk and the power settings are read once a
# minute; memory and battery are one system call each.
function Update-Health {
    $nowUtc = [datetime]::UtcNow
    if (-not $Health.SlowUtc -or [math]::Abs(($nowUtc - $Health.SlowUtc).TotalSeconds) -ge $Config.SlowCheckSeconds) {
        $Health.SlowUtc = $nowUtc
        $State.Drift = [string](Read-Fact 'power settings' { Get-SettingsDrift })
        $drive = Read-Fact 'disk space' {
            $d = New-Object System.IO.DriveInfo $env:SystemDrive
            @{ Free = $d.AvailableFreeSpace / 1GB; Total = $d.TotalSize / 1GB }
        }
        $Health.DiskFreeGb = if ($drive) { [math]::Round($drive.Free, 1) } else { $null }
        $Health.DiskTotalGb = if ($drive) { [math]::Round($drive.Total, 1) } else { $null }
    }
    $Health.Memory = Read-Fact 'memory' { [Hibearnate.SystemHealth]::Memory() }
    # The list of programs takes longer than the other facts, so it is made
    # once per warning, at the poll after the one that first sees the memory
    # full.
    if ($Health.Alerts['memory']) {
        if (-not $Health.TopMemory) { $Health.TopMemory = [string](Read-Fact 'memory by program' { [Hibearnate.SystemHealth]::TopMemory(3) }) }
    } else { $Health.TopMemory = '' }
    $facts = @{
        Memory = $Health.Memory; TopMemory = $Health.TopMemory
        DiskFreeGb = $Health.DiskFreeGb; Drive = $env:SystemDrive
        Effective = $State.Effective; NoBaseline = $State.NoBaseline; Drift = $State.Drift
        OnAC = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -ne 'Offline'
        BatteryPercent = Get-BatteryPercent
        CapAtUtc = Get-CapTimeUtc; Capped = $State.AutoCapped
        Busy = $State.AutoBusyText; QuietMinutes = Get-QuietMinutes
        DisplayLoop = $DisplayLoop.Active
        LastHeatUtc = $Thermal.LastUtc; HeatCount = $Thermal.Count
        Resleep = $Sleep.Resleep; FailedSteps = Get-FailedSteps $Steps; KilledUtc = $Health.KilledUtc
    }
    foreach ($change in @(Update-Alerts $Health.Alerts $facts $nowUtc)) {
        if ($change.Change -eq 'cleared') {
            Write-Log "Alert over: $($change.Id)"
            $Health.Notes.Remove($change.Id)
            continue
        }
        Write-Log "ALERT $($change.Id): $($change.Text)"
        # These have a note of their own already, from the code that found them.
        if (@('capped', 'display-loop', 'heat', 'baseline') -contains $change.Id) { continue }
        $last = $Health.NotedUtc[$change.Id]
        if ($last -and ($nowUtc - $last).TotalHours -lt $Config.NoteAgainHours) { continue }
        $Health.Notes[$change.Id] = $change.Text
    }
    Show-HealthNotes
}

# Shows the waiting warnings as one note. Not while the screen is off: a note
# can go unseen there, and it must never be the thing that wakes the screen.
# A warning that is over before the screen comes on is never shown.
function Show-HealthNotes {
    if ($Health.Notes.Count -eq 0 -or $Window.DisplayState -eq 0) { return }
    $text = @($Health.Notes.Values) -join ' '
    foreach ($id in @($Health.Notes.Keys)) { $Health.NotedUtc[$id] = [datetime]::UtcNow }
    $Health.Notes.Clear()
    # A balloon's text holds at most 255 characters. The log has all of it.
    if ($text.Length -gt 255) { $text = $text.Substring(0, 252) + '...' }
    Show-Note $text
}

# Minutes since Auto last saw a busy signal. A large number when Auto is off or
# has seen none, so "busy" is never true then.
function Get-QuietMinutes {
    if ($State.Mode -ne 'Auto' -or -not $State.AutoLastBusy) { return 1e6 }
    return ((Get-Date) - $State.AutoLastBusy).TotalMinutes
}

function Get-BatteryPercent {
    $power = [System.Windows.Forms.SystemInformation]::PowerStatus
    # 255 % (2.55) means unknown, for example a desktop with no battery.
    if ($power.BatteryLifePercent -gt 1) { return $null }
    return [int][math]::Round($power.BatteryLifePercent * 100)
}

# When Auto stops keeping the laptop awake, or $null.
function Get-CapTimeUtc {
    if ($State.Mode -ne 'Auto' -or $State.Effective -ne 'KeepWorking' -or -not $State.AutoAwakeSince) { return $null }
    return $State.AutoAwakeSince.AddMinutes($Config.AutoMaxMinutes).ToUniversalTime()
}

function Format-IsoTime($Time) {
    if (-not $Time) { return $null }
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# Writes status.json: what the app does now and what is wrong. At each change,
# and at least every StatusSeconds, so a reader can tell "all is well" from
# "the app is gone" by the time in WrittenAt. Times are points in time, never
# "minutes left", or every poll would be a change.
#
# A temporary file and a rename, as for the thermal record: a reader gets the
# old text or the new one, never half of one.
function Save-Status([bool]$Running = $true) {
    $nowUtc = [datetime]::UtcNow
    $body = [ordered]@{
        Version      = 1
        Running      = $Running
        Pid          = $PID
        StartedAt    = Format-IsoTime $StartedUtc
        Mode         = $State.Mode
        Effective    = $State.Effective
        KeepUntil    = Format-IsoTime $State.KeepUntil
        # Within 2 minutes: a session that runs tools is busy in one poll and
        # not in the next, and that is no change worth a write.
        Busy         = $(if ((Get-QuietMinutes) -lt 2) { $State.AutoBusyText } else { '' })
        Capped       = [bool]$State.AutoCapped
        CapAt        = Format-IsoTime (Get-CapTimeUtc)
        HibernatePending = [bool]$State.PendingHibernate
        ScreenOn     = [bool]$State.ScreenOn
        LidOpen      = $Window.LidOpen
        OnAC         = [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus -ne 'Offline'
        LastWakeAt   = Format-IsoTime $State.LastResume
        LastSleep    = $(if ($Sleep.Last) { [ordered]@{
            At = Format-IsoTime $Sleep.Last.TimeUtc; Kind = $Sleep.Last.Kind; Cause = $Sleep.Last.Cause
            Text = $Sleep.Last.Text; AwakeSeconds = $Sleep.Last.AwakeSeconds } } else { $null })
        ThermalCount = $Thermal.Count
        ThermalDays  = $Config.ThermalHistoryDays
        Alerts       = @($Health.Alerts.Values | Where-Object { $_.Active } | Sort-Object { $_.Id } | ForEach-Object {
            [ordered]@{ Id = $_.Id; Level = $_.Level; Text = $_.Text; Since = Format-IsoTime $_.Since } })
    }
    # The numbers below move all the time, so they alone are not a change.
    $text = ConvertTo-Json -Depth 5 -Compress $body
    $due = -not $Health.StatusUtc -or [math]::Abs(($nowUtc - $Health.StatusUtc).TotalSeconds) -ge $Config.StatusSeconds
    if ($text -eq $Health.StatusText -and -not $due) { return }
    $memory = $Health.Memory
    $body['BatteryPercent'] = Get-BatteryPercent
    $body['Memory'] = if ($memory) { [ordered]@{ UsedPercent = $memory.UsedPercent; CommitPercent = $memory.CommitPercent; TotalMb = $memory.TotalMb; FreeMb = $memory.FreeMb } } else { $null }
    $body['Disk'] = if ($null -ne $Health.DiskFreeGb) { [ordered]@{ Drive = $env:SystemDrive; FreeGb = $Health.DiskFreeGb; TotalGb = $Health.DiskTotalGb } } else { $null }
    $body['WrittenAt'] = Format-IsoTime $nowUtc
    $tmp = "$StatusPath.tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -Depth 5 $body))
        if (Test-Path -LiteralPath $StatusPath) { [System.IO.File]::Replace($tmp, $StatusPath, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $StatusPath) }
    } catch {
        # A reader or a virus scanner can hold the file for a moment: the next
        # poll tries again. Logged once per run of failures.
        if (-not $Health.StatusFailed) { Write-Log "WARNING: could not write ${StatusPath}: $(Format-OneLine $_.Exception.Message)" }
        $Health.StatusFailed = $true
        return
    }
    $Health.StatusFailed = $false
    $Health.StatusUtc = $nowUtc
    $Health.StatusText = $text
}

# At the start: did the last run end without a clean exit while it kept the
# laptop awake? Then the lid did nothing from that moment until now, and the
# user should know (the readme calls it the one gap of the app).
function Test-LastExit {
    if (-not (Test-Path -LiteralPath $StatusPath)) { return }
    try {
        $last = [System.IO.File]::ReadAllText($StatusPath) | ConvertFrom-Json
        if (-not $last.Running -or $last.Effective -ne 'KeepWorking') { return }
        $Health.KilledUtc = ConvertTo-UtcTime ([string]$last.WrittenAt)
        Write-Log "WARNING: the last run ended without a clean exit in Keep Working, after $($Health.KilledUtc.ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss'))"
    } catch {
        Write-Log "Could not read the status of the last run: $(Format-OneLine $_.Exception.Message)"
    }
}

# ---------------------------------------------------------------- poll

# Runs one step of the poll. A step that throws is logged, and the next step
# still runs: the battery check must not depend on the menu code.
function Invoke-Step([string]$Name, [scriptblock]$Body) {
    $problem = ''
    try { & $Body } catch { $problem = Format-OneLine "$_"; if (-not $problem) { $problem = 'unknown error' } }
    $line = Add-StepResult $Steps $Name $problem ([datetime]::UtcNow)
    if ($line) { Write-Log $line }
}

function Invoke-Poll {
    if ($ExitEvent.WaitOne(0)) {
        Stop-App 'exit requested by Uninstall.ps1'
        return
    }
    # First, and before anything that decides on idle time.
    Invoke-Step 'wake check' { Update-WakeState }
    if ($State.NoBaseline) {
        try {
            Save-Baseline
            $State.NoBaseline = $false
            Write-Log 'Original settings recorded on retry'
            Set-Effective $(if ($State.Mode -eq 'KeepWorking') { 'KeepWorking' } else { 'Away' }) 'original settings recorded'
        } catch {
            # Logged once at launch; stay quiet until it works.
        }
    }
    Invoke-Step 'mode' {
        if ($State.Mode -eq 'KeepWorking' -and $State.KeepUntil -and (Get-Date) -ge $State.KeepUntil) {
            Enter-Away 'timer ended'
            Complete-Work 'Keep Working time ended'
        } elseif ($State.Mode -eq 'Auto') {
            Update-AutoMode
        }
    }
    Invoke-Step 'battery check' { Test-Battery }
    Invoke-Step 'keep screen on' { Test-ScreenOn }  # before the hibernate check, which waits while the screen is kept on
    Invoke-Step 'hibernate check' { Test-PendingHibernate }
    # Here, not only at the next off: a loop that stopped would otherwise
    # never end, and its end would not be in the log.
    Invoke-Step 'display loop' { if (Update-DisplayLoop $DisplayLoop ([datetime]::UtcNow)) { Write-Log 'Display loop ended' } }
    Invoke-Step 'sleep report' { Update-SleepReport }
    Invoke-Step 'health check' { Update-Health }
    Invoke-Step 'status file' { Save-Status }
    Invoke-Step 'tray' { Update-Tray }
    # Not while the menu is open: the rebuild disposes the submenu items under
    # the pointer. The menu's Opening event and the next poll pick it up.
    Invoke-Step 'restart commands' { if (-not $Menu.Visible) { Sync-RestartCommands } }
}

# ---------------------------------------------------------------- Explorer restart

function Restart-Explorer {
    $old = @(Get-Process explorer -ErrorAction SilentlyContinue | Sort-Object StartTime)
    $before = if ($old) {
        'explorer up {0}, {1:N0} MB, {2:N0} handles' -f (Format-Span ((Get-Date) - $old[0].StartTime)),
            (($old | Measure-Object WorkingSet64 -Sum).Sum / 1MB), (($old | Measure-Object HandleCount -Sum).Sum)
    } else { 'explorer was not running' }

    # Start menu and search run in their own hosts; a frozen Start often lives there.
    Stop-Process -Name explorer, StartMenuExperienceHost, SearchHost, ShellExperienceHost -Force -ErrorAction SilentlyContinue
    foreach ($p in $old) { [void]$p.WaitForExit(3000) }

    # Winlogon restarts the shell by itself (AutoRestartShell = 1). Start one only if
    # it does not, because a second explorer.exe opens a File Explorer window.
    $deadline = (Get-Date).AddSeconds(5)
    while (-not (Get-Process explorer -ErrorAction SilentlyContinue) -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
    }
    if (-not (Get-Process explorer -ErrorAction SilentlyContinue)) {
        Start-Process explorer.exe
        $before += '; started explorer manually'
    }

    # Context for spotting a pattern later: how long since the last wake and display-on.
    $wake = try {
        $e = Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Microsoft-Windows-Kernel-Power'; Id = 507 } -MaxEvents 1
        'last standby exit {0} ago' -f (Format-Span ((Get-Date) - $e.TimeCreated))
    } catch { 'last standby exit unknown' }
    $display = if ($State.LastDisplayOn) { 'display on for {0}' -f (Format-Span ((Get-Date) - $State.LastDisplayOn)) } else { 'display-on time unknown' }

    Write-Log "Explorer restart: $before; $wake; $display"
}

# ---------------------------------------------------------------- app restarts

$ExplorerHotkeyId = 1
$RestartHotkeyBase = 100  # restart command N gets hotkey id 100 + N
$RestartList = @{
    Loaded   = $false
    Stamp    = $null  # LastWriteTimeUtc of the file when it was last read
    ByHotkey = @{}    # registered hotkey id -> command
}

# This app and the process that started it. Stopping the console that runs
# this app would end it without any exit path, so Read-RestartCommands also
# refuses console host names outright; this covers a parent with another
# name (a terminal window). If the lookup fails, only $PID is protected, and
# the name check still holds.
function Get-ProtectedPids {
    $ids = @($PID)
    try {
        $parentId = (Get-CimInstance Win32_Process -Filter "ProcessId = $PID").ParentProcessId
        $parent = Get-Process -Id $parentId -ErrorAction Stop
        # A parent ID can be reused after the parent exits. Only a process
        # that started before this one can be the real parent.
        if ($parent.StartTime -lt (Get-Process -Id $PID).StartTime) { $ids += $parent.Id }
    } catch {
        # The parent exited or denies access; it cannot be our console then.
    }
    return $ids
}

# The restart in progress, or $null. A restart runs as a chain of ticks of
# its own timer, never as one blocking call: the stop can take 10 seconds and
# the pause 30 more, and a blocked UI thread would miss the exit event
# (Uninstall.ps1 kills the app by force after 20 seconds) and WM_ENDSESSION,
# leaving Keep Working values in the plan.
$Restart = @{ Run = $null }
$RestartTimer = New-Object System.Windows.Forms.Timer
$RestartTimer.add_Tick({
    $RestartTimer.Stop()
    Invoke-RestartStep
})

# Runs one Step-RestartCommand and ends the restart cleanly if it throws. The
# first step (from Invoke-RestartCommand) and every tick go through here, so a
# failure can never leave $Restart.Run set with no timer running, which would
# refuse every later restart. The name is read before the step, because the
# last step clears $Restart.Run before it calls Complete-RestartCommand.
function Invoke-RestartStep {
    $name = if ($Restart.Run) { $Restart.Run.Command.Name } else { 'An app' }
    try {
        Step-RestartCommand
    } catch {
        $RestartTimer.Stop()
        $Restart.Run = $null
        Write-Log "ERROR in restart of ${name}: $_"
        Show-Note "Restart of $name failed. See the log."
    }
}

# Starts a restart: stop every process of the command, wait until no process
# with a listed name is left, pause WaitSeconds, then start the program (only
# when every listed process stopped). One
# restart at a time; a second request while one runs only shows a note.
function Invoke-RestartCommand($Command) {
    if ($Restart.Run) {
        Show-Note "$($Restart.Run.Command.Name) is still restarting."
        return
    }
    # Stop nothing when the program cannot start: a stop followed by a failed
    # start leaves the app down.
    if (Test-StartMissing $Command.Start) {
        Write-Log "Restart $($Command.Name): not run, because Start is not a program file: $($Command.Start)"
        Show-Note "$($Command.Name) was not restarted, because its Start program was not found. See the log."
        return
    }
    $Restart.Run = @{
        Command      = $Command
        Protected    = Get-ProtectedPids
        Killed       = @{}     # pid -> Process, stopped by this run
        Refused      = @{}     # pid -> why Kill failed; not tried again
        StoppedNames = @()
        Left         = @()     # still running when the stop phase ended
        Deadline     = (Get-Date).AddSeconds(10)
        Paused       = $false
    }
    Invoke-RestartStep
}

# One tick of the restart in $Restart.Run. A stop pass stops the names in the
# listed order, so a launcher listed first cannot start its children again in
# between; a process that appears anyway (restarted by a parent that was not
# listed) is caught by the next pass, 250 ms later. When none is left, or after
# 10 seconds, the next tick comes after WaitSeconds: the pause gives the app
# time to let go of its devices (LG HUB started at once after the stop
# sometimes left the mouse buttons dead). The tick after that completes it.
function Step-RestartCommand {
    $run = $Restart.Run
    if (-not $run) { return }
    if (-not $run.Paused) {
        $left = @(foreach ($name in $run.Command.Stop) {
            Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object {
                $id = $_.Id
                $run.Protected -notcontains $id -and -not $run.Refused.ContainsKey($id) -and
                    -not ($run.Killed.ContainsKey($id) -and $(try { $run.Killed[$id].HasExited } catch { $false }))
            }
        })
        if ($left -and (Get-Date) -lt $run.Deadline) {
            foreach ($p in $left) {
                if ($run.Killed.ContainsKey($p.Id)) { continue }  # stopping; wait for it
                try {
                    $p.Kill()
                    $run.Killed[$p.Id] = $p
                    $run.StoppedNames += $p.ProcessName
                } catch {
                    # Kill also throws when the process exited on its own (for
                    # example a child of a launcher stopped just before).
                    $gone = try { $p.HasExited } catch { $false }
                    if (-not $gone) {
                        $run.Refused[$p.Id] = '{0} ({1}) not stopped: {2}' -f $p.ProcessName, $p.Id, $_.Exception.GetBaseException().Message
                    }
                }
            }
            $RestartTimer.Interval = 250
            $RestartTimer.Start()
            return
        }
        $run.Left = $left
        $run.Paused = $true
        # No pause when a process did not stop: Complete-RestartCommand then
        # skips the start, so there is nothing to wait for.
        $stuck = $left -or $run.Refused.Count -gt 0
        if ($run.StoppedNames -and $run.Command.Start -and $run.Command.WaitSeconds -gt 0 -and -not $stuck) {
            # Ceiling, not [int]: 0.0004 s would round to 0 ms, and Interval throws on 0.
            $RestartTimer.Interval = [int][math]::Ceiling($run.Command.WaitSeconds * 1000)
            $RestartTimer.Start()
            return
        }
    }
    $Restart.Run = $null
    Complete-RestartCommand $run
}

# The start, the log line and the note at the end of a restart. Fails closed:
# when a listed process refused to stop or still runs, the program is not
# started, so a second copy never runs beside a stuck one.
function Complete-RestartCommand($Run) {
    $Command = $Run.Command
    $failed = @($Run.Refused.Values)
    if ($Run.Left) {
        $failed += 'still running after 10 s: ' + (($Run.Left | ForEach-Object { '{0} ({1})' -f $_.ProcessName, $_.Id }) -join ', ')
    }
    $stoppedNames = $Run.StoppedNames
    $stopped = $Run.Killed.Count -gt 0

    $parts = @()
    $parts += if ($stoppedNames) {
        'stopped ' + (($stoppedNames | Group-Object | ForEach-Object {
            if ($_.Count -gt 1) { '{0} x{1}' -f $_.Name, $_.Count } else { $_.Name }
        }) -join ', ')
    } else { 'stopped nothing' }

    if ($Command.Start -and $failed) {
        $parts += 'not started, because a process did not stop'
    } elseif ($Command.Start) {
        try {
            $startArgs = @{ FilePath = $Command.Start }
            if ($Command.Arguments) { $startArgs.ArgumentList = $Command.Arguments }
            # Many apps expect to start in their own directory.
            if ([System.IO.Path]::IsPathRooted($Command.Start)) {
                $dir = Split-Path -Parent $Command.Start
                if ($dir -and (Test-Path -LiteralPath $dir)) { $startArgs.WorkingDirectory = $dir }
            }
            Start-Process @startArgs
            $parts += "started $($Command.Start) $($Command.Arguments)".Trim()
        } catch {
            $failed += "start failed: $($_.Exception.Message)"
        }
    }

    Write-Log ("Restart $($Command.Name): " + ((@($parts) + @($failed)) -join '; '))
    if ($Command.Start -and $parts -contains 'not started, because a process did not stop') {
        Show-Note "$($Command.Name) was not started, because a process did not stop. See the log."
    } elseif ($failed) {
        Show-Note "Restart $($Command.Name): something did not work. See the log."
    } elseif ($Command.Start) {
        Show-Note "Restarted $($Command.Name)."
    } elseif ($stopped) {
        Show-Note "Stopped $($Command.Name)."
    } else {
        Show-Note "$($Command.Name) was not running."
    }
}

# Creates the list from restart-commands.example.json the first time. The
# example keeps its commands under "Examples", which Read-RestartCommands
# ignores, so a new list registers no hotkey until the user moves a command
# into "Commands" and saves.
function Edit-RestartCommands {
    if (-not (Test-Path -LiteralPath $CommandsPath)) {
        if (-not (Test-Path $Config.LogDir)) {
            New-Item -ItemType Directory -Path $Config.LogDir -Force | Out-Null
        }
        $example = Join-Path $PSScriptRoot 'restart-commands.example.json'
        if (Test-Path -LiteralPath $example) {
            Copy-Item -LiteralPath $example -Destination $CommandsPath
        } else {
            Set-Content -LiteralPath $CommandsPath -Value '{ "Commands": [] }' -Encoding UTF8
        }
        Write-Log "Created $CommandsPath"
    }
    Start-Process notepad.exe -ArgumentList "`"$CommandsPath`""
}

# Reads the file again when it changed since the last read, then rebuilds the
# submenu and the hotkeys. Called on every poll and when the menu opens, so
# an edit takes effect without a restart of the app. Problems are reported
# once per change of the file, not on every call.
function Sync-RestartCommands {
    $stamp = if (Test-Path -LiteralPath $CommandsPath) { (Get-Item -LiteralPath $CommandsPath).LastWriteTimeUtc } else { $null }
    if ($RestartList.Loaded -and $stamp -eq $RestartList.Stamp) { return }
    $RestartList.Loaded = $true
    $RestartList.Stamp = $stamp

    $read = Read-RestartCommands
    $problems = @($read.Problems)

    foreach ($id in @($RestartList.ByHotkey.Keys)) { $Window.UnregisterHotkey($id) }
    $RestartList.ByHotkey = @{}
    $old = @($MenuRestart.DropDownItems)
    $MenuRestart.DropDownItems.Clear()
    foreach ($item in $old) { if ($item -ne $MenuEditList) { $item.Dispose() } }

    $i = 0
    foreach ($command in $read.Commands) {
        $item = New-Object System.Windows.Forms.ToolStripMenuItem $command.Name
        $item.Tag = $command
        $item.add_Click({ param($s, $e) try { Invoke-RestartCommand $s.Tag } catch { Write-Log "ERROR: $_" } })
        if ($command.Hotkey) {
            $id = $RestartHotkeyBase + $i
            if ($Window.RegisterHotkey($id, $command.Hotkey.Modifiers, $command.Hotkey.Key)) {
                $RestartList.ByHotkey[$id] = $command
                $item.ShortcutKeyDisplayString = $command.Hotkey.Text
            } else {
                $problems += "$($command.Hotkey.Text) for '$($command.Name)' is taken by another app or command"
                $item.ShortcutKeyDisplayString = '(hotkey unavailable)'
            }
        }
        [void]$MenuRestart.DropDownItems.Add($item)
        $i++
    }
    if ($read.Commands) { [void]$MenuRestart.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)) }
    [void]$MenuRestart.DropDownItems.Add($MenuEditList)

    if ($null -ne $stamp) { Write-Log "Restart commands: $(@($read.Commands).Count) loaded from $CommandsPath" }
    foreach ($p in $problems) { Write-Log "WARNING: restart commands: $p" }
    foreach ($w in $read.Warnings) { Write-Log "WARNING: restart commands: $w" }  # no note; see Read-RestartCommands
    if ($problems) { Show-Note 'A restart command has a problem. See the log.' }
}

# ---------------------------------------------------------------- menu

$Menu = New-Object System.Windows.Forms.ContextMenuStrip

$MenuAway = New-Object System.Windows.Forms.ToolStripMenuItem 'Away (lid hibernates)'
$MenuAway.add_Click({ try { $State.PendingHibernate = $false; Enter-Away 'manual' } catch { Write-Log "ERROR: $_" } })

$MenuKeep = New-Object System.Windows.Forms.ToolStripMenuItem 'Keep Working'
foreach ($minutes in $Config.KeepWorkingChoices) {
    $item = New-Object System.Windows.Forms.ToolStripMenuItem ('For ' + (Format-Minutes $minutes))
    if ($minutes -le 0) { $item.Text = 'Until I switch back' }
    $item.Tag = $minutes
    $item.add_Click({ param($s, $e) try { Enter-KeepWorking ([int]$s.Tag) } catch { Write-Log "ERROR: $_" } })
    [void]$MenuKeep.DropDownItems.Add($item)
}

$MenuAuto = New-Object System.Windows.Forms.ToolStripMenuItem 'Auto (follow Claude and busy tools)'
$MenuAuto.add_Click({ try { Enter-Auto } catch { Write-Log "ERROR: $_" } })

# Keep screen on works next to the three modes above, not as a fourth mode.
$MenuScreen = New-Object System.Windows.Forms.ToolStripMenuItem 'Keep screen on'
foreach ($minutes in $Config.ScreenOnChoices) {
    $item = New-Object System.Windows.Forms.ToolStripMenuItem ('For ' + (Format-Minutes $minutes))
    if ($minutes -le 0) { $item.Text = 'Until I switch back' }
    $item.Tag = [int]$minutes
    $item.add_Click({ param($s, $e) try { Enter-ScreenOn ([int]$s.Tag) } catch { Write-Log "ERROR: $_" } })
    [void]$MenuScreen.DropDownItems.Add($item)
}
$MenuScreenCustom = New-Object System.Windows.Forms.ToolStripMenuItem 'Custom time...'
$MenuScreenCustom.Tag = 'custom'
$MenuScreenCustom.add_Click({
    try {
        $minutes = Read-ScreenOnMinutes
        if ($null -ne $minutes) { Enter-ScreenOn $minutes }
    } catch { Write-Log "ERROR: $_" }
})
$MenuScreenOff = New-Object System.Windows.Forms.ToolStripMenuItem 'Turn off'
$MenuScreenOff.Tag = 'off'
$MenuScreenOff.add_Click({
    try { Exit-ScreenOn 'manual' 'Keep screen on is off. The screen turns off on its normal timer.' } catch { Write-Log "ERROR: $_" }
})
[void]$MenuScreen.DropDownItems.AddRange(@(
    $MenuScreenCustom, (New-Object System.Windows.Forms.ToolStripSeparator), $MenuScreenOff))

# Which dashboard columns keep Auto awake (#12). Filled by Sync-DashboardMenu
# each time the menu opens, so a new or renamed column shows without a
# restart. The dashboard holds the setting and decides what is busy; this
# menu is only a second place to edit it (the first is the dashboard's own
# Settings dialog). Not in the menu when DashboardBase is $null.
$MenuDashboard = New-Object System.Windows.Forms.ToolStripMenuItem 'Dashboard columns'

# Labels come from the dashboard, so they are text only: never a file name, a
# command line or a format string. '&' is the mnemonic prefix in a menu
# item's Text, so it is doubled. A long label is cut so the menu stays narrow.
function Format-MenuLabel([string]$Label) {
    # A line break would make a menu item of two lines. Same character set
    # as the key check in Read-DashboardColumns.
    $text = ($Label -replace '[\p{Cc}\p{Zl}\p{Zp}]+', ' ').Trim()
    if (-not $text) { $text = '(no name)' }
    if ($text.Length -gt 60) { $text = $text.Substring(0, 59) + [char]0x2026 }
    return $text.Replace('&', '&&')
}

function Sync-DashboardMenu {
    if (-not $Config.DashboardBase) { return }
    $old = @($MenuDashboard.DropDownItems)
    $MenuDashboard.DropDownItems.Clear()
    foreach ($item in $old) { $item.Dispose() }

    $read = Read-DashboardColumns
    if (-not $read.Ok) {
        # One disabled item, so the submenu still opens and says why. The
        # reason is in the log only when it changes, not on every open.
        $text = switch ($read.Reason) {
            'Old'    { 'Update the dashboard to choose columns' }
            'Failed' { 'Dashboard not reachable. See the log.' }
            default  { 'Dashboard not running' }
        }
        $item = New-Object System.Windows.Forms.ToolStripMenuItem $text
        $item.Enabled = $false
        [void]$MenuDashboard.DropDownItems.Add($item)
        if ($read.Error -ne $State.DashboardError) {
            Write-Log "Dashboard columns: not read: $($read.Error)"
            $State.DashboardError = $read.Error
        }
        return
    }
    $State.DashboardError = ''
    foreach ($col in $read.Columns) {
        $item = New-Object System.Windows.Forms.ToolStripMenuItem (Format-MenuLabel $col.Label)
        $item.Tag = $col.Key
        $item.Checked = $read.Watched -contains $col.Key
        $item.add_Click({ param($s, $e) try { Switch-DashboardColumn $s } catch { Write-Log "ERROR: $_" } })
        [void]$MenuDashboard.DropDownItems.Add($item)
    }
}

# Ticks or clears one column. The list sent is built from every item's tick,
# with only the clicked one flipped, and the ticks change only after the
# dashboard answers, to what it saved. If the save fails, or the dashboard
# did not keep the change (the column was deleted after the menu opened),
# the tick stays as it was, and the log and a note say so.
#
# The list comes from the ticks drawn when the menu opened. A change made in
# the dashboard's own Settings dialog while the menu was open is therefore
# replaced by this click. That is accepted: the ticks are then set from the
# list the dashboard saved, so the result shows at once, and a re-read before
# each save would add a second wait on the UI thread for a rare case.
function Switch-DashboardColumn($Item) {
    $want = -not $Item.Checked
    $items = @($MenuDashboard.DropDownItems | Where-Object { $_.Tag -is [string] })
    $keys = @(foreach ($i in $items) {
        $on = if ([object]::ReferenceEquals($i, $Item)) { $want } else { $i.Checked }
        if ($on) { [string]$i.Tag }
    })
    try {
        $saved = Save-DashboardColumns $keys
    } catch {
        Write-Log "WARNING: dashboard columns not saved: $($_.Exception.GetBaseException().Message)"
        Show-Note 'Could not save the dashboard columns. See the log.'
        return
    }
    if (($saved -contains [string]$Item.Tag) -ne $want) {
        Write-Log "WARNING: dashboard columns: the dashboard did not keep the change to '$($Item.Tag)'; saved: $($saved -join ', ')"
        Show-Note 'The dashboard did not keep that change. See the log.'
    }
    foreach ($i in $items) { $i.Checked = $saved -contains [string]$i.Tag }
    Write-Log "Dashboard columns watched: $(if ($saved) { $saved -join ', ' } else { 'none' })"
}

$MenuExplorer = New-Object System.Windows.Forms.ToolStripMenuItem 'Restart Explorer'
$MenuExplorer.ShortcutKeyDisplayString = 'Ctrl+Alt+Shift+E'
$MenuExplorer.add_Click({ try { Restart-Explorer } catch { Write-Log "ERROR: $_" } })

# The note for one release run. An empty list means none of those keys.
function Format-StuckKeyNote([string[]]$Released, [string[]]$StillDown) {
    $parts = @()
    if ($Released) { $parts += "Released: $($Released -join ', ')." }
    if ($StillDown) { $parts += "Still down: $($StillDown -join ', ')." }
    if ($parts) { $parts -join ' ' } else { 'No keys were down.' }
}

# Menu only, with no hotkey: the keyboard is not reliable when a key is stuck.
# The log line has the key names only, and only from this one click.
function Clear-StuckKeys {
    $result = [Hibearnate.StuckKeys]::Release()
    $note = Format-StuckKeyNote $result.Released $result.StillDown
    Write-Log "Stuck keys: $note"
    Show-Note $note
}

$MenuStuckKeys = New-Object System.Windows.Forms.ToolStripMenuItem 'Release stuck keys'
$MenuStuckKeys.add_Click({
    try { Clear-StuckKeys } catch {
        Write-Log "ERROR: $_"
        Show-Note 'Could not release the keys. See the log.'
    }
})

# Filled from restart-commands.json by Sync-RestartCommands.
$MenuRestart = New-Object System.Windows.Forms.ToolStripMenuItem 'Restart an app'
$MenuEditList = New-Object System.Windows.Forms.ToolStripMenuItem 'Edit the list...'
$MenuEditList.add_Click({ try { Edit-RestartCommands } catch { Write-Log "ERROR: $_" } })

$MenuLog = New-Object System.Windows.Forms.ToolStripMenuItem 'Open log'
$MenuLog.add_Click({ if (Test-Path $LogPath) { Start-Process notepad.exe $LogPath } })

# Keep Working writes "lid does nothing" and "never sleep" into the power
# scheme, and those values outlive the process. Every way out of the app that
# runs code puts Away back: this function, the session-end handler, and the
# finally block around Application.Run. Only a hard kill or a crash of the
# process itself skips all three; the next launch (at login) applies Away.
function Stop-App([string]$Why) {
    try { Set-Effective 'Away' 'exit'; Write-Log "Exit: $Why" } catch { Write-Log "ERROR on exit: $_" }
    $Timer.Stop()
    $ShowTimer.Stop()
    $RestartTimer.Stop()
    if ($Restart.Run) { Write-Log "Restart $($Restart.Run.Command.Name) canceled by exit" }
    Save-Status $false
    $Window.Dispose()
    $Tray.Visible = $false
    [System.Windows.Forms.Application]::Exit()
}

$MenuExit = New-Object System.Windows.Forms.ToolStripMenuItem 'Exit (sets Away)'
$MenuExit.add_Click({ Stop-App 'menu' })

[void]$Menu.Items.AddRange(@(
    $MenuAway, $MenuKeep, $MenuAuto,
    (New-Object System.Windows.Forms.ToolStripSeparator),
    $MenuScreen,
    (New-Object System.Windows.Forms.ToolStripSeparator)))
if ($Config.DashboardBase) {
    [void]$Menu.Items.AddRange(@($MenuDashboard, (New-Object System.Windows.Forms.ToolStripSeparator)))
}
[void]$Menu.Items.AddRange(@(
    $MenuExplorer, $MenuStuckKeys, $MenuRestart, $MenuLog,
    (New-Object System.Windows.Forms.ToolStripSeparator),
    $MenuExit
))
$Tray.ContextMenuStrip = $Menu
$Menu.add_Opening({
    # Fresh "time left", restart commands saved since the last poll, and the
    # dashboard's current columns and ticks.
    try { Sync-RestartCommands } catch { Write-Log "ERROR: $_" }
    try { Sync-DashboardMenu } catch { Write-Log "ERROR: $_" }
    try { Update-Tray } catch { Write-Log "ERROR: $_" }
})

# Left click opens the same menu as right click. NotifyIcon only exposes this
# through a private method.
$ShowMenu = [System.Windows.Forms.NotifyIcon].GetMethod('ShowContextMenu', [System.Reflection.BindingFlags]'Instance, NonPublic')
$Tray.add_MouseClick({
    param($s, $e)
    if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { $ShowMenu.Invoke($Tray, $null) }
})

# ---------------------------------------------------------------- hotkey, lid, display

$Window = New-Object Hibearnate.MessageWindow
$mods = [Hibearnate.MessageWindow]::MOD_CONTROL -bor [Hibearnate.MessageWindow]::MOD_ALT -bor [Hibearnate.MessageWindow]::MOD_SHIFT
if (-not $Window.RegisterHotkey($ExplorerHotkeyId, $mods, [System.Windows.Forms.Keys]::E)) {
    Write-Log 'WARNING: Ctrl+Alt+Shift+E is taken by another app; the hotkey is off. Use the tray menu.'
    $MenuExplorer.ShortcutKeyDisplayString = '(hotkey unavailable)'
}
$Window.add_HotkeyPressed({
    param($s, $e)
    try {
        if ($e.Id -eq $ExplorerHotkeyId) { Restart-Explorer }
        elseif ($RestartList.ByHotkey.ContainsKey($e.Id)) { Invoke-RestartCommand $RestartList.ByHotkey[$e.Id] }
    } catch { Write-Log "ERROR: $_" }
})
$Window.add_LidChanged({
    try {
        Write-Log $(if ($Window.LidOpen) { 'Lid opened' } else { 'Lid closed' })
        Update-WakeState
        # Only records the time. In Away, Windows hibernates at a lid close by
        # itself, and a second request from here raced with it. This also ran
        # inside the window message of the lid, which a hibernate then held
        # open until the next wake. The poll takes it from here.
        if ($Window.LidOpen) {
            $State.LidClosedAt = $null
            $State.PendingHibernate = $false
        } else {
            $State.LidClosedAt = Get-Date
        }
    } catch { Write-Log "ERROR: $_" }
})
$Window.add_DisplayChanged({
    $label = switch ($Window.DisplayState) { 0 { 'off' } 1 { 'on' } 2 { 'dimmed' } default { "state $($Window.DisplayState)" } }
    if ($Window.DisplayState -eq 1) { $State.LastDisplayOn = Get-Date }
    Write-Log "Display $label"
    try {
        if ($Window.DisplayState -eq 0) {
            # UTC for the counter: see Update-DisplayLoop.
            $now = [datetime]::UtcNow
            # Usually the poll ends a loop. After a gap with no poll (a sleep),
            # this off can be the first thing to see that the loop is over.
            if (Update-DisplayLoop $DisplayLoop $now) { Write-Log 'Display loop ended' }
            $loop = Add-DisplayOff $DisplayLoop $now
            if ($loop) {
                Write-Log ('WARNING: display loop, {0} offs in {1} minutes' -f $DisplayLoop.Offs.Count, $Config.DisplayLoopWindowMinutes)
            }
            if ($loop -eq 'warn') {
                $DisplayLoop.NotePending = $true
                $DisplayLoop.NoteCount = $DisplayLoop.Offs.Count
                $DisplayLoop.NoteAt = $now.ToLocalTime()
            }
        } elseif ($Window.DisplayState -eq 1 -and $DisplayLoop.NotePending) {
            # Held from the off that set off the warning: a note shown while
            # the screen is off can go unseen, and must not wake the screen.
            # The text is made now, so a note held over a night says the date.
            $DisplayLoop.NotePending = $false
            Show-Note (Format-DisplayLoopNote $DisplayLoop.NoteCount $DisplayLoop.NoteAt (Get-Date))
        }
    } catch { Write-Log "ERROR: $_" }
})
$Window.add_SessionEnding({
    # Without this, a restart in Keep Working boots to a lock screen with the
    # lid ignored until the next login starts the app. Write the profile
    # directly: Windows gives this handler little time.
    try {
        # Only undo what the app applied; 'None' means nothing was written.
        if ($State.Effective -eq 'KeepWorking') {
            $failed = Set-PowerProfile 'Away'
            $State.Effective = 'Away'
            if ($failed) { Write-Log "WARNING: session ending, Away applied with errors: $($failed -join '; ')" }
            else { Write-Log 'Session ending: Away applied' }
        }
    } catch { Write-Log "ERROR on session end: $_" }
    # After Away, which matters more: Windows can end the process at any time.
    try { Save-Status $false } catch { Write-Log "ERROR on session end: $_" }
})
$Window.RegisterPowerNotifications()

# ---------------------------------------------------------------- run

$Timer = New-Object System.Windows.Forms.Timer
$Timer.Interval = $Config.PollSeconds * 1000
$Timer.add_Tick({ try { Invoke-Poll } catch { Write-Log "ERROR in poll: $_" } })

# Separate from the poll, which can run 10 s late: the user just pressed Enter
# and is looking for an answer. A Forms timer, so this runs on the UI thread.
$ShowTimer = New-Object System.Windows.Forms.Timer
$ShowTimer.Interval = 1000
$ShowTimer.add_Tick({
    try {
        if ($ShowEvent.WaitOne(0)) { Show-Note 'Hibearnate is already running. Click the bear icon to open the menu.' }
    } catch { Write-Log "ERROR: $_" }
})

$null = $Activity.Sample($Config.ClaudeBusyCpuMs)  # baseline for the first Auto poll
Write-Log "Started (pid $PID)"
Test-LastExit
try {
    Save-Baseline
} catch {
    # Fail closed: change no setting until the originals are on record, or a
    # later start would record the app's own values as the originals.
    # Invoke-Poll retries. The tray, menu and hotkey keep working.
    $State.NoBaseline = $true
    $State.Effective = 'None'
    Write-Log "WARNING: could not record the original settings, so no setting was changed: $_"
    Show-Note 'Could not record the original power settings, so Hibearnate changed nothing. It will retry. See the log.'
}
Set-Effective 'Away' 'launch'
Update-Tray
try { Sync-RestartCommands } catch { Write-Log "ERROR loading restart commands: $_" }
# A start can follow a thermal hibernate in which the power went off.
try { Invoke-ThermalCheck 'start' } catch { Write-Log "ERROR in thermal check: $_" }
try { Save-Status } catch { Write-Log "ERROR writing the status: $_" }
$Timer.Start()
$ShowTimer.Start()

try {
    [System.Windows.Forms.Application]::Run()
} finally {
    if ($State.Effective -eq 'KeepWorking') {
        try {
            $failed = Set-PowerProfile 'Away'
            $State.Effective = 'Away'
            if ($failed) { Write-Log "WARNING: unexpected exit, Away applied with errors: $($failed -join '; ')" }
            else { Write-Log 'Away applied on unexpected exit' }
        } catch { Write-Log "ERROR: $_" }
    }
    # Again after a normal exit, which wrote it in Stop-App: same text.
    try { Save-Status $false } catch { Write-Log "ERROR writing the status: $_" }
    [Hibearnate.PowerSettings]::KeepSystemAwake($false)
    [Hibearnate.PowerSettings]::KeepDisplayOn($false)  # Windows drops it at exit anyway
    try {
        $Tray.Visible = $false
        $Tray.Dispose()
        $mutex.ReleaseMutex()
        $mutex.Dispose()
    } finally {
        # Close the events too: in an interactive shell the process lives on,
        # and an open exit event would make a later -SelfTest in that shell
        # look like a tray to Uninstall.ps1 ("mutex held, event present").
        # After the mutex, not before: an exiting tray that still held the
        # mutex with no event would look like a self-test. In a finally, so a
        # throw above cannot leave them open.
        $ExitEvent.Dispose()
        $ShowEvent.Dispose()
    }
}
