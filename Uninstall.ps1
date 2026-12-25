<#
.SYNOPSIS
    Stops the tray app, removes it from Startup and the Start menu, and
    restores the power settings recorded before its first run (see
    Restore-Baseline.ps1).

.DESCRIPTION
    Asks the tray app to exit through a named event, so it puts the Away
    settings back first, and waits for it to release its mutex. If the app
    does not exit within 20 seconds, the script stops it by force and says
    so; in that case the lid and sleep settings can still be the Keep
    Working ones, which the restore below then overwrites (unless
    -KeepSettings is given). A tray that cannot be stopped (one not started
    with -File) makes the script stop with an error before the restore, so
    the tray cannot overwrite the restored settings. Refuses, and changes
    nothing, while a self-test runs.

.PARAMETER KeepSettings
    Do not restore the baseline. After a clean exit, the Away settings stay,
    and the baseline file stays for a later Restore-Baseline.ps1 run.
#>
param([switch]$KeepSettings)

$ErrorActionPreference = 'Stop'

# Refuse while a self-test runs. It holds the app's mutex but, unlike the
# tray, never creates the exit event, so it cannot be asked to stop, and it
# ends by writing the Away profile. Run beside the restore below, that write
# can land after the original settings are back and baseline.json is gone.
# A self-test started as .\Hibearnate.ps1 -SelfTest in a console has the
# command line of that console (powershell.exe), so a command-line search
# cannot see it; the named objects can. A tray creates the event a few
# statements after it takes the mutex and closes it only after it releases it,
# so "mutex held, no event" does not match a running tray. The probe takes
# the mutex only when it is free, and releases it at once.
function Test-SelfTestRunning {
    $mutex = $null
    try {
        if (-not [System.Threading.Mutex]::TryOpenExisting('Local\Hibearnate', [ref]$mutex)) { return $false }
        try {
            $free = $mutex.WaitOne(0)
        } catch [System.Threading.AbandonedMutexException] {
            $free = $true  # its owner died; this thread owns it now
        }
        if ($free) { $mutex.ReleaseMutex(); return $false }
    } catch [System.UnauthorizedAccessException] {
        return $false  # another account's object in this session; not ours to judge
    } finally {
        if ($mutex) { $mutex.Dispose() }
    }
    $exitEvent = $null
    if ([System.Threading.EventWaitHandle]::TryOpenExisting('Local\Hibearnate.Exit', [ref]$exitEvent)) {
        $exitEvent.Dispose()
        return $false  # a tray: it is asked to exit below
    }
    return $true
}

# The tray's command line, as Install.ps1 writes it: -File, then the script
# path, quoted or not (PowerShell also takes -f, -fi and -fil). A command
# that only names the file, such as Get-Content Hibearnate.ps1, does not
# match, and an unquoted path cannot run on past a space to a later name.
# This list is used only to find a self-test early and to stop a tray by
# force; asking the tray to exit and waiting for it use the named objects,
# which work however the tray was started.
$trayPattern = '(?i)\s-f(?:i(?:le?)?)?\s+(?:"[^"]*|[^"\s]*)\bHibearnate\.ps1(?="|\s|$)'
$powershell = @(Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
    Where-Object { $_.ProcessId -ne $PID -and $_.CommandLine -match $trayPattern })
# The command line also catches a self-test that is still compiling the C#
# helper, before it takes the mutex.
$selfTests = @($powershell | Where-Object { $_.CommandLine -match '(?i)\s-SelfTest\b' })

if ($selfTests -or (Test-SelfTestRunning)) {
    $Host.UI.WriteErrorLine('A Hibearnate self-test is running. Wait for it to end, then run Uninstall.ps1 again. Nothing was changed.')
    exit 1
}

$removePaths = @(
    (Join-Path ([Environment]::GetFolderPath('Startup')) 'Hibearnate.lnk'),
    (Join-Path ([Environment]::GetFolderPath('Programs')) 'Hibearnate.lnk'),
    (Join-Path $env:LOCALAPPDATA 'Hibearnate\hibearnate.ico')  # the shortcuts' icon
)
# A warning, not a stop: a locked file here must not leave the tray running and
# the settings unrestored below.
foreach ($path in $removePaths) {
    try {
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path
            "Removed $path"
        }
    } catch {
        Write-Warning "Could not remove ${path}: $_"
    }
}

# Ask the tray to exit, and wait until it has. The exit event and the mutex
# exist exactly while a tray runs, however it was started (Startup shortcut,
# .\Hibearnate.ps1 in a console, -Command), so these do not depend on the
# command line. The tray applies Away and then releases the mutex in its
# finally block, so owning the mutex means the tray is gone and its last
# write is done. This script keeps the mutex until the end, so a tray that
# starts during the restore takes the second-start path and exits.
$exitEvent = $null
$asked = [System.Threading.EventWaitHandle]::TryOpenExisting('Local\Hibearnate.Exit', [ref]$exitEvent)
if ($asked) {
    [void]$exitEvent.Set()
    $exitEvent.Dispose()
    'Asked the tray app to exit (it checks every 10 seconds)...'
}

# 'released' (this script owns the mutex now), 'abandoned' (its owner died
# without its finally block; this script owns it now) or 'held'.
function Wait-TrayMutex([System.Threading.Mutex]$Handle, [int]$Ms) {
    try {
        if ($Handle.WaitOne($Ms)) { 'released' } else { 'held' }
    } catch [System.Threading.AbandonedMutexException] {
        'abandoned'
    }
}

$mutex = $null
$result = 'released'  # no mutex: no tray runs
try {
    $opened = [System.Threading.Mutex]::TryOpenExisting('Local\Hibearnate', [ref]$mutex)
} catch [System.UnauthorizedAccessException] {
    $opened = $false  # another account's object in this session; not this account's tray
}
try {
    if ($opened) {
        # A free mutex with no holder is a handle left open by a finished run
        # in a console: no tray runs, and there is nothing to report.
        $result = Wait-TrayMutex $mutex 0
        if ($result -eq 'held' -and $asked) {
            $result = Wait-TrayMutex $mutex 20000
            if ($result -eq 'released') { 'The tray app exited and applied Away.' }
        }
        if ($result -eq 'held') {
            # Without the event a holder cannot be asked to exit, so there was
            # no wait. Only a tray started with -File can be found to stop.
            foreach ($p in $powershell) {
                Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                Write-Warning "Tray app (pid $($p.ProcessId)) did not exit; stopped it by force. Its Away settings were not applied."
            }
            if ($powershell) { $result = Wait-TrayMutex $mutex 5000 }
        }
        if ($result -eq 'held') {
            # Restoring now would be undone by the tray's next write, and the
            # record would be gone. Keep both for a later run.
            $Host.UI.WriteErrorLine('The tray app is still running and could not be stopped. Select Exit in its menu, or end its powershell.exe process in Task Manager, then run Uninstall.ps1 again. The power settings and baseline.json were not changed.')
            exit 1
        }
        if ($result -eq 'abandoned' -and -not $powershell) {
            Write-Warning 'The tray app stopped without a clean exit. Its Away settings were not applied.'
        }
    }

    # The app is gone, so nothing keeps this file up to date: without the
    # delete, the agent dashboard would show the last state for ever.
    $statusPath = Join-Path $env:LOCALAPPDATA 'Hibearnate\status.json'
    if (Test-Path $statusPath) { Remove-Item $statusPath -Force -ErrorAction SilentlyContinue }

    if (-not $KeepSettings) {
        & (Join-Path $PSScriptRoot 'Restore-Baseline.ps1')
        # After a full restore the record has done its job. Remove it, so a later
        # install records the settings as they are then, not as they were now.
        $baselinePath = Join-Path $env:LOCALAPPDATA 'Hibearnate\baseline.json'
        if ($LASTEXITCODE -eq 0 -and (Test-Path $baselinePath)) {
            Remove-Item $baselinePath
            "Removed $baselinePath"
        }
    }
} finally {
    if ($opened -and $result -ne 'held') { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
