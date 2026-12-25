<#
.SYNOPSIS
    Plays wakes, lid closes and work that ends through the real functions of
    Hibearnate.ps1, with a made-up clock and no Windows call, and checks when
    the app hibernates the laptop. Runs in CI in Windows PowerShell 5.1, and
    also in PowerShell 7 on any system:
        powershell -NoProfile -ExecutionPolicy Bypass -File .github\scripts\logic-check.ps1

.DESCRIPTION
    The script never runs Hibearnate.ps1. It parses the file, takes the
    function definitions and a few tables out of it, and gives them stand-ins
    for everything that touches the machine: the C# helper (Hibernate() only
    counts and moves the clock), the clock, the log, the notes and the menu.
    So a test cannot write a power setting or put the runner to sleep.

.PARAMETER App
    The Hibearnate.ps1 to check. Another version can be given to see how it
    behaves, for example one from before a fix.
#>
param([string]$App = (Join-Path $PSScriptRoot '../../Hibearnate.ps1'))

$ErrorActionPreference = 'Stop'
$App = (Resolve-Path -LiteralPath $App).Path
$work = Join-Path ([System.IO.Path]::GetTempPath()) ('hibearnate-check-' + [guid]::NewGuid().ToString('N'))
# The real Write-Log makes this folder at the first line.
[void][System.IO.Directory]::CreateDirectory((Join-Path $work 'Hibearnate'))
# $Config reads these when it is made.
$env:LOCALAPPDATA = $work
$env:SystemDrive = [System.IO.Path]::GetPathRoot($work)

# The C# helper's names, with no Windows call behind them. C# 5, as the real one.
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Threading.Tasks;
namespace Hibearnate
{
    public static class UserIdle
    {
        public static TimeSpan Idle;
        public static TimeSpan Get() { return Idle; }
    }
    public static class PowerSettings
    {
        public static int Hibernates;
        public static Action Slept;
        public static Dictionary<string, uint[]> Values = new Dictionary<string, uint[]>();
        public static void Hibernate() { Hibernates++; if (Slept != null) { Slept(); } }
        public static uint[] Read(Guid sub, Guid id) { return Values[id.ToString()]; }
        public static void Write(Guid sub, Guid id, uint ac, uint dc) { Values[id.ToString()] = new uint[] { ac, dc }; }
        public static void Commit() { }
        public static void KeepSystemAwake(bool on) { }
        public static void KeepDisplayOn(bool on) { }
    }
    public class MemoryInfo { public int UsedPercent; public int CommitPercent; public long TotalMb; public long FreeMb; }
    public static class SystemHealth
    {
        public static MemoryInfo Info = new MemoryInfo { UsedPercent = 40, CommitPercent = 40, TotalMb = 32000, FreeMb = 19000 };
        public static MemoryInfo Memory() { return Info; }
        public static string TopMemory(int count) { return "node 14x 6.1 GB"; }
    }
    public static class KernelPowerLog
    {
        public static string[] Events = new string[0];
        public static Task<string[]> ReadLater(int[] ids, DateTime since, int ms, int max) { return Task.FromResult(Events); }
    }
}
namespace System.Windows.Forms
{
    public class PowerStatus { public string PowerLineStatus = "Online"; public float BatteryLifePercent = 0.8f; }
    public static class SystemInformation { public static PowerStatus PowerStatus = new PowerStatus(); }
}
'@

# ---------------------------------------------------------------- load the app's functions

$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($App, [ref]$tokens, [ref]$errors)
if ($errors) { throw "$App does not parse: $($errors[0].Message)" }
$health = Join-Path (Split-Path $App) 'Health.ps1'
if (Test-Path -LiteralPath $health) { . $health }
# Top-level functions only: a nested one belongs to its function.
foreach ($f in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)) { . ([scriptblock]::Create($f.Extent.Text)) }
# The tables the functions read, with their real values.
$tables = @('Config', 'LogPath', 'BaselinePath', 'ThermalPath', 'StatusPath', 'SUB_BUTTONS', 'SUB_SLEEP', 'SUB_NONE', 'Settings', 'Profiles', 'State', 'Thermal', 'Steps', 'Sleep', 'Health', 'DisplayLoop', 'StartedUtc')
$setup = foreach ($a in $ast.EndBlock.Statements) {
    if ($a -is [System.Management.Automation.Language.AssignmentStatementAst] -and $a.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
        $tables -contains $a.Left.VariablePath.UserPath) { [scriptblock]::Create($a.Extent.Text) }
}
# The lid handler is a script block in the file, not a function.
$lidCall = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and "$($n.Member)" -eq 'add_LidChanged' }, $true)
$LidChanged = [scriptblock]::Create($lidCall.Arguments[0].ScriptBlock.EndBlock.Extent.Text)

# ---------------------------------------------------------------- stand-ins

$script:Now = [datetime]::Now
$script:Log = New-Object System.Collections.Generic.List[string]
$script:NoteTexts = New-Object System.Collections.Generic.List[string]
$script:Leases = @()
function Get-Date { param($Date) if ($Date) { [datetime]::Parse($Date, [cultureinfo]::InvariantCulture) } else { $script:Now } }
function Write-Log([string]$Message) { $script:Log.Add($Message) }
function Show-Note([string]$Text) { $script:NoteTexts.Add($Text) }
function Update-Tray { }
function Save-Baseline { }
function Sync-RestartCommands { }
function Invoke-ThermalCheck([string]$Why) { }
function Read-Leases { @{ Active = @($script:Leases | ForEach-Object { @{ Name = $_ } }); Problems = @() } }
$ExitEvent = New-Object psobject | Add-Member -PassThru ScriptMethod WaitOne { param($ms) $false }
$Activity = New-Object psobject | Add-Member -PassThru ScriptMethod Sample { param($ms) @{ BusySessions = 0; Sessions = 0; Spawns = 0; MaxCpuMs = 0; Detail = '' } }
$Menu = @{ Visible = $false }
$TraceAuto = $false

# ---------------------------------------------------------------- helpers

$script:Failures = New-Object System.Collections.Generic.List[string]
$script:Checks = 0
function Assert([bool]$Ok, [string]$What) {
    $script:Checks++
    if (-not $Ok) { $script:Failures.Add("$($script:Scenario): $What") }
}

# A fresh app for one scenario: Away, lid open, nobody at the keyboard.
function Start-Scenario([string]$Name) {
    $script:Scenario = $Name
    foreach ($block in $setup) { . $block }
    foreach ($t in $tables) { if (Test-Path "variable:$t") { Set-Variable -Scope Script -Name $t -Value (Get-Variable $t).Value } }
    $script:Window = New-Object psobject -Property @{ LidOpen = $true; DisplayState = 1 }
    # The real time: the health check compares with the UTC clock, which has no
    # stand-in.
    $script:Now = [datetime]::Now
    $script:Log.Clear()
    $script:NoteTexts.Clear()
    $script:Leases = @()
    [Hibearnate.PowerSettings]::Hibernates = 0
    [Hibearnate.PowerSettings]::Slept = $null
    [Hibearnate.KernelPowerLog]::Events = [string[]]@()
    [Hibearnate.UserIdle]::Idle = [timespan]::FromMinutes(1)
    [System.Windows.Forms.SystemInformation]::PowerStatus.PowerLineStatus = 'Online'
    [System.Windows.Forms.SystemInformation]::PowerStatus.BatteryLifePercent = 0.8
    Set-Effective 'Away' 'launch'
    Invoke-Poll
}
# Time goes by with the laptop on: polls every 10 seconds, no input.
function Step-Minutes([double]$Minutes) {
    for ($i = 0; $i -lt [int]($Minutes * 6); $i++) {
        $script:Now = $script:Now.AddSeconds(10)
        [Hibearnate.UserIdle]::Idle = [Hibearnate.UserIdle]::Idle + [timespan]::FromSeconds(10)
        Invoke-Poll
    }
}
# The laptop is off: the clock and the idle time go on, no poll runs.
function Step-Asleep([double]$Hours) {
    $script:Now = $script:Now.AddHours($Hours)
    [Hibearnate.UserIdle]::Idle = [Hibearnate.UserIdle]::Idle + [timespan]::FromHours($Hours)
}
function Set-Lid([bool]$Open) { $script:Window.LidOpen = $Open; & $LidChanged }
function Use-Keyboard { [Hibearnate.UserIdle]::Idle = [timespan]::Zero }
function Get-Hibernates { [Hibearnate.PowerSettings]::Hibernates }

# ---------------------------------------------------------------- when the app hibernates

Start-Scenario 'lid closed while a hibernate waits'
Enter-KeepWorking 20
Step-Minutes 25      # the time ends; nobody there for 25 minutes, but the lid is open and 10 are not over since
$State.PendingHibernate = $true
[Hibearnate.UserIdle]::Idle = [timespan]::FromMinutes(5)
$before = Get-Hibernates
Set-Lid $false       # Windows hibernates for this by itself
Assert ((Get-Hibernates) -eq $before) 'the app sent its own hibernate beside the one of Windows'
$before = Get-Hibernates
Step-Asleep 8
Set-Lid $true
Step-Minutes 14
Assert ((Get-Hibernates) -eq $before) 'the app hibernated the laptop again after the wake'

Start-Scenario 'work ends with the lid closed'
Set-Lid $false
Enter-KeepWorking 20
[Hibearnate.PowerSettings]::Slept = [Action]{ Step-Asleep 8 }
Step-Minutes 24
Assert ((Get-Hibernates) -eq 1) "expected one hibernate when the work ended, got $(Get-Hibernates)"
Step-Minutes 60      # awake again, lid still closed (docked, or in a bag)
Assert ((Get-Hibernates) -eq 1) "expected no second hibernate after the wake, got $(Get-Hibernates)"

Start-Scenario 'a hibernate that waited for Keep screen on'
Enter-KeepWorking 20
Enter-ScreenOn 0
Step-Minutes 25
Assert $State.PendingHibernate 'the hibernate does not wait while the screen is kept on'
Step-Asleep 8
Step-Minutes 1
Exit-ScreenOn 'test' ''
Step-Minutes 30
Assert ((Get-Hibernates) -eq 0) 'a hibernate from before the sleep ran after the wake'

Start-Scenario 'Auto slept in the middle of its stretch'
$Leases = @('build')
Enter-Auto
Step-Minutes 5
Assert ($State.Effective -eq 'KeepWorking') 'Auto does not keep the laptop awake for a busy tool'
$Leases = @()
Step-Asleep 8        # the power button, or heat
$NoteTexts.Clear()
Step-Minutes 40
Assert ($State.Effective -eq 'Away') 'Auto did not go back to Away'
Assert ((Get-Hibernates) -eq 0) 'the quiet time of the sleep hibernated the laptop again'
Assert (-not ($NoteTexts -like '*will hibernate*')) 'a note announced a hibernate right after the wake'

Start-Scenario 'a short task right after the wake'
Enter-Auto
Step-Asleep 8
Use-Keyboard
$Leases = @('agent-dashboard-4787')
Step-Minutes 2
Assert ($State.Effective -eq 'KeepWorking') 'Auto does not keep the laptop awake for the task'
$Leases = @()
Step-Minutes 45      # the user reads the answer
Assert ((Get-Hibernates) -eq 0) 'the app hibernated while the user was reading, minutes after the wake'

Start-Scenario 'work that ends long after the wake'
Enter-Auto
Step-Asleep 8
$Leases = @('build')
Step-Minutes 30
$Leases = @()
Step-Minutes 12
Assert ((Get-Hibernates) -eq 1) "expected the normal hibernate after the work, got $(Get-Hibernates)"

Start-Scenario 'the user comes back before the hibernate'
Enter-KeepWorking 20
Step-Minutes 15
Use-Keyboard
Step-Minutes 5.5
Assert $State.PendingHibernate 'the end of Keep Working did not arm a hibernate'
Use-Keyboard
Step-Minutes 30
Assert ((Get-Hibernates) -eq 0) 'the app hibernated although the user came back'

Start-Scenario 'the time limit of Auto over a night'
$Leases = @('agent-dashboard-4787')
Enter-Auto
Step-Minutes 181
Assert $State.AutoCapped 'Auto did not stop at its limit'
$hibernated = Get-Hibernates
Step-Asleep 8
Step-Minutes 2       # nobody there: a wake in a bag
Assert ($State.AutoCapped -and $State.Effective -eq 'Away') 'the limit was lifted with nobody there'
Use-Keyboard
Step-Minutes 1
Assert ($State.Effective -eq 'KeepWorking') 'the limit of last night still holds for the first task of the morning'
Assert ((Get-Hibernates) -eq $hibernated) 'the app hibernated after the wake'

Start-Scenario 'a stalled UI thread is not a rest'
$Leases = @('build')
Enter-Auto
for ($n = 0; $n -lt 19; $n++) { Step-Minutes 10; $Now = $Now.AddSeconds(40) }
Assert $State.AutoCapped 'short stalls put off the limit of Auto'

# ---------------------------------------------------------------- one failing part

Start-Scenario 'one failing part of the poll'
function Sync-RestartCommands { throw 'the menu is broken' }
$realScreen = ${function:Test-ScreenOn}
function Test-ScreenOn { throw 'the screen check is broken' }
Set-Lid $false
Enter-KeepWorking 20
Step-Minutes 24
Assert ((Get-Hibernates) -eq 1) 'a failing step stopped the hibernate check'
$lines = @($Log | Where-Object { $_ -like 'ERROR in keep screen on*' }).Count
Assert ($lines -ge 1 -and $lines -le 2) "a step that fails in every poll wrote $lines lines"
Assert ([bool]($Health.Alerts['app-errors'] -and $Health.Alerts['app-errors'].Active)) 'no alert for a step that keeps failing'
Set-Item function:Test-ScreenOn $realScreen
function Sync-RestartCommands { }
Step-Minutes 1
Assert (-not $Health.Alerts['app-errors']) 'the alert stays after the step works again'
Assert ([bool]($Log -like 'OK again: keep screen on*')) 'the log does not say that the step works again'

# ---------------------------------------------------------------- who asked for a sleep

function New-EventXml([int]$Id, [string]$Time, [hashtable]$Data = @{}) {
    $d = ($Data.Keys | ForEach-Object { "<Data Name='$_'>$([System.Security.SecurityElement]::Escape([string]$Data[$_]))</Data>" }) -join ''
    "<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><EventID>$Id</EventID><TimeCreated SystemTime='2026-03-02T${Time}.0000000Z'/></System><EventData>$d</EventData></Event>"
}
# The comma keeps one sleep an array: a single object has no Count in 5.1.
function Get-Sleeps([string[]]$Xml, $Own = @()) { , @(ConvertTo-Sleeps $Xml $Own) }

$Scenario = 'who asked for a sleep'
$s = Get-Sleeps @((New-EventXml 42 '10:00:00' @{ Reason = '0'; TargetState = '5' }), (New-EventXml 107 '11:00:00'))
Assert ($s.Count -eq 1 -and $s[0].Kind -eq 'hibernate' -and $s[0].Cause -eq 'lid') 'a lid close is not named'
Assert (-not (Test-Resleep $s[0])) 'a lid close was reported as a fault'

# The fault this check exists for: awake for 8 seconds, then off again.
$twice = @((New-EventXml 42 '10:00:00' @{ Reason = '0'; TargetState = '5' }), (New-EventXml 107 '11:00:00'),
    (New-EventXml 187 '11:00:08' @{ ProcessPath = '\Device\HarddiskVolume3\Windows\System32\powershell.exe' }),
    (New-EventXml 42 '11:00:08' @{ Reason = '4'; TargetState = '5' }), (New-EventXml 107 '11:01:00'))
$s = Get-Sleeps $twice
Assert ($s.Count -eq 2 -and $s[1].Cause -eq 'program' -and $s[1].Text -like '*powershell.exe*') 'the program that called for the hibernate is not named'
Assert ($s[1].AwakeSeconds -eq 8 -and (Test-Resleep $s[1])) 'a hibernate 8 seconds after a wake is not reported'
$s = Get-Sleeps $twice @([datetime]::new(2026, 3, 2, 11, 0, 7, [System.DateTimeKind]::Utc))
Assert ($s[1].Cause -eq 'app') 'its own request is not told apart from another program'

$s = Get-Sleeps @((New-EventXml 506 '10:00:00' @{ Reason = '12' }), (New-EventXml 42 '10:20:00' @{ Reason = '6'; TargetState = '5' }), (New-EventXml 107 '12:00:00'), (New-EventXml 507 '12:00:01' @{ Reason = '32' }))
Assert ($s.Count -eq 1 -and $s[0].Kind -eq 'hibernate' -and $s[0].Cause -eq 'idle') 'standby that turns into a hibernate is not one sleep by the idle timer'
$s = Get-Sleeps @((New-EventXml 107 '10:00:00'), (New-EventXml 88 '10:03:59'), (New-EventXml 42 '10:04:00' @{ Reason = '99'; TargetState = '5' }))
Assert ($s[0].Cause -eq 'heat' -and (Test-Resleep $s[0])) 'heat is not named'
# A charger that is plugged in lights the screen for a moment. Nobody was there.
$s = Get-Sleeps @((New-EventXml 506 '10:00:00' @{ Reason = '12' }), (New-EventXml 507 '10:30:00' @{ Reason = '5' }), (New-EventXml 506 '10:30:10' @{ Reason = '12' }), (New-EventXml 507 '11:00:00' @{ Reason = '31' }))
Assert ($s.Count -eq 2 -and -not (Test-Resleep $s[1])) 'a screen that lights up by itself was reported'
$s = Get-Sleeps @((New-EventXml 42 '10:00:00' @{ Reason = '0'; TargetState = '5' }), (New-EventXml 42 '15:00:00' @{ Reason = '7'; TargetState = '5' }), (New-EventXml 107 '16:00:00'))
Assert ($s.Count -eq 2 -and $null -eq $s[1].AwakeSeconds) 'a missing wake event joins two sleeps'

Start-Scenario 'the sleep report'
$Sleep.ReportedUtc = [datetime]::new(2026, 3, 2, 9, 0, 0, [System.DateTimeKind]::Utc)
[Hibearnate.KernelPowerLog]::Events = [string[]]$twice
Step-Asleep 1
Step-Minutes 1
Assert ([bool]($Log -like 'WARNING: went to sleep again right after a wake: hibernate*powershell.exe*')) 'the log does not say who put the laptop back to sleep'
$count = @($Log -like 'Sleep report: hibernate*').Count
Assert ($count -eq 2) "expected 2 report lines, got $count"
Step-Asleep 1
Step-Minutes 1
Assert (@($Log -like 'Sleep report: hibernate*').Count -eq 2) 'a sleep was reported twice'

# ---------------------------------------------------------------- alerts

$Scenario = 'alerts'
$t0 = [datetime]::new(2026, 3, 2, 12, 0, 0, [System.DateTimeKind]::Utc)
function New-Facts([hashtable]$With = @{}) {
    $f = @{ Memory = @{ UsedPercent = 40; CommitPercent = 40 }; TopMemory = ''; DiskFreeGb = 100; Drive = 'C:'; Effective = 'Away'; NoBaseline = $false; Drift = ''
        OnAC = $true; BatteryPercent = 80; CapAtUtc = $null; Capped = $false; Busy = ''; QuietMinutes = 1e6; DisplayLoop = $false; LastHeatUtc = $null; HeatCount = 0
        Resleep = $null; FailedSteps = ''; KilledUtc = $null }
    foreach ($k in $With.Keys) { $f[$k] = $With[$k] }
    return $f
}
function Get-On($Table) { @($Table.Values | Where-Object { $_.Active } | ForEach-Object { $_.Id } | Sort-Object) -join ',' }
$table = @{}
Assert (@(Update-Alerts $table (New-Facts) $t0).Count -eq 0) 'a healthy laptop has an alert'
$full = New-Facts @{ Memory = @{ UsedPercent = 97; CommitPercent = 70 } }
$null = Update-Alerts $table $full $t0
Assert ((Get-On $table) -eq '') 'memory that is full for a moment is an alert'
$null = Update-Alerts $table $full $t0.AddSeconds(130)
Assert ((Get-On $table) -eq 'memory') 'memory that stays full is no alert'
$null = Update-Alerts $table (New-Facts @{ Memory = @{ UsedPercent = 92; CommitPercent = 70 } }) $t0.AddSeconds(140)
Assert ((Get-On $table) -eq 'memory') 'the alert ends just under its limit'
$null = Update-Alerts $table (New-Facts @{ Memory = $null }) $t0.AddSeconds(150)
Assert ((Get-On $table) -eq 'memory') 'a failed read ended the alert'
$change = @(Update-Alerts $table (New-Facts) $t0.AddSeconds(160))
Assert ($change.Count -eq 1 -and $change[0].Change -eq 'cleared') 'the end of the alert is not reported'
$null = Update-Alerts $table (New-Facts @{ DiskFreeGb = 4 }) $t0
$null = Update-Alerts $table (New-Facts @{ DiskFreeGb = 5.5 }) $t0
Assert ((Get-On $table) -eq 'disk') 'the disk alert has no margin'
$null = Update-Alerts $table (New-Facts @{ DiskFreeGb = 7 }) $t0
Assert ((Get-On $table) -eq '') 'the disk alert does not end'
$cap = @{ Effective = 'KeepWorking'; CapAtUtc = $t0.AddMinutes(10); Busy = 'the agent dashboard'; QuietMinutes = 0 }
$null = Update-Alerts $table (New-Facts $cap) $t0
Assert ((Get-On $table) -eq 'cap-soon') 'no warning before the limit of Auto'
$cap.QuietMinutes = 5
$null = Update-Alerts $table (New-Facts $cap) $t0
Assert ((Get-On $table) -eq 'cap-soon') 'a pause between two tools ended the warning'
$null = Update-Alerts $table (New-Facts @{ Effective = 'KeepWorking'; OnAC = $false; BatteryPercent = 22 }) $t0
Assert ((Get-On $table) -eq 'battery') 'no battery warning, or the limit warning stays'
$null = Update-Alerts $table (New-Facts @{ OnAC = $false; BatteryPercent = 22 }) $t0
Assert ((Get-On $table) -eq '') 'a battery warning in Away'
$all = New-Facts @{ LastHeatUtc = $t0.AddHours(-1); HeatCount = 4; KilledUtc = $t0.AddHours(-1); DisplayLoop = $true; NoBaseline = $true; Capped = $true; Busy = 'build'; QuietMinutes = 0
    Resleep = [pscustomobject]@{ TimeUtc = $t0.AddMinutes(-5); AwakeSeconds = 8; Text = 'the Windows idle timer (Kernel-Power 42, reason 7)' } }
$null = Update-Alerts $table $all $t0
Assert ((Get-On $table) -eq 'baseline,capped,display-loop,heat,resleep,stopped') "not every alert is on: $(Get-On $table)"
Assert ($table['heat'].Text -like '*4 times in 90 days*') 'the heat alert has no count'

# ---------------------------------------------------------------- settings that something else changed

Start-Scenario 'another program changed the settings'
[Hibearnate.PowerSettings]::Write($SUB_BUTTONS, $Settings.LidAction.Id, 0, 0)
$Health.SlowUtc = $null
Update-Health
Assert ($State.Drift -eq 'LidAction') "the change is not seen: '$($State.Drift)'"
Enter-Away 'manual'
Assert ([Hibearnate.PowerSettings]::Read($SUB_BUTTONS, $Settings.LidAction.Id)[0] -eq 2) 'Away chosen again did not repair the settings'

# ---------------------------------------------------------------- the status file

Start-Scenario 'the status file'
$Leases = @('agent-dashboard-4787')
Enter-Auto
Step-Minutes 1
$json = [System.IO.File]::ReadAllText($StatusPath) | ConvertFrom-Json
Assert ($json.Version -eq 1 -and $json.Running -and $json.Mode -eq 'Auto' -and $json.Effective -eq 'KeepWorking') 'the file does not say what the app does'
Assert ($json.Busy -eq 'the agent dashboard' -and $json.CapAt -and $json.WrittenAt) 'the file misses the busy tool, the limit or its time'
Assert ($json.Memory.UsedPercent -eq 40 -and @($json.Alerts).Count -eq 0) 'the file misses the memory, or has an alert'
Assert (-not (Test-Path -LiteralPath "$StatusPath.tmp")) 'the temporary file stayed'
Test-LastExit
Assert ($null -ne $Health.KilledUtc) 'a run that was killed in Keep Working is not noticed'
$Health.KilledUtc = $null
Save-Status $false
Test-LastExit
Assert ($null -eq $Health.KilledUtc) 'a clean exit was taken for a kill'
[System.IO.File]::WriteAllText($StatusPath, '{ "Running": tr')
Test-LastExit
Assert ([bool]($Log -like 'Could not read the status of the last run*')) 'a damaged status file is not reported'

$Scenario = 'display loop'
foreach ($problem in @(Test-DisplayLoopCounter)) { Assert $false $problem }

# ---------------------------------------------------------------- result

Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
if ($Failures.Count -gt 0) {
    foreach ($f in $Failures) { $Host.UI.WriteErrorLine("FAILED  $f") }
    $Host.UI.WriteErrorLine("$($Failures.Count) of $Checks checks failed.")
    exit 1
}
"All $Checks logic checks passed."
