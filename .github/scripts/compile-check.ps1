<#
.SYNOPSIS
    Checks that the app still loads in its real host: Windows PowerShell 5.1
    with the .NET Framework C# compiler. Runs in CI on windows-latest, and
    locally from the repo root:
        powershell -NoProfile -ExecutionPolicy Bypass -File .github\scripts\compile-check.ps1

.DESCRIPTION
    1. Every tracked .ps1 and .cs file holds only ASCII. Windows PowerShell
       5.1 reads a file with no BOM as ANSI, so a UTF-8 character turns into
       other characters (a regex or a string then changes without notice).
    2. Every tracked .ps1 file parses.
    3. Hibearnate.cs compiles with Add-Type, as Hibearnate.ps1 loads it. In
       5.1, Add-Type reports compiler warnings as errors, so a warning fails
       too. A failure here means the tray does not start at login.

    Nothing here runs the app, the self-test or the installer: they write
    power settings and shortcuts.

.PARAMETER Root
    The repository to check. Default: the one that holds this script, so the
    result does not depend on the current directory.
#>
param([string]$Root = (Join-Path $PSScriptRoot '..\..'))

$ErrorActionPreference = 'Stop'
$failures = New-Object System.Collections.Generic.List[string]

if ($PSVersionTable.PSVersion.Major -ne 5) {
    throw "Run this in Windows PowerShell 5.1 (powershell.exe), not $($PSVersionTable.PSVersion): 5.1 is the target."
}

# A new name, not $root: PowerShell variable names ignore case, so $root
# would overwrite the $Root parameter.
$repoRoot = (& git -C $Root rev-parse --show-toplevel).Trim()
if ($LASTEXITCODE -ne 0) { throw "Not a git repository: $Root" }
$files = @(& git -C $repoRoot ls-files -- '*.ps1' '*.cs' | ForEach-Object { Join-Path $repoRoot $_ })
if ($files.Count -eq 0) { throw 'No .ps1 or .cs files found: the file list is wrong.' }
"Checking $($files.Count) files in $repoRoot"

# 1. ASCII only (tab, CR, LF and printable ASCII).
foreach ($file in $files) {
    $bytes = [System.IO.File]::ReadAllBytes($file)
    $line = 1
    foreach ($b in $bytes) {
        if ($b -eq 10) { $line++; continue }
        if ($b -ne 9 -and $b -ne 13 -and ($b -lt 32 -or $b -gt 126)) {
            $failures.Add(('{0}:{1}: byte 0x{2:X2} is not ASCII' -f $file, $line, $b))
            break  # one report per file is enough
        }
    }
}

# 2. Every script parses.
foreach ($file in $files | Where-Object { $_ -like '*.ps1' }) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$tokens, [ref]$errors)
    foreach ($e in $errors) {
        $failures.Add(('{0}:{1}: {2}' -f $file, $e.Extent.StartLineNumber, $e.Message))
    }
}

# 3. The C# helper compiles exactly as Hibearnate.ps1 loads it.
foreach ($file in $files | Where-Object { $_ -like '*.cs' }) {
    try {
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        Add-Type -Path $file -ReferencedAssemblies System.Windows.Forms
    } catch {
        $failures.Add("${file}: Add-Type failed: $($_.Exception.Message)")
    }
}

if ($failures.Count -gt 0) {
    foreach ($f in $failures) { $Host.UI.WriteErrorLine($f) }
    $Host.UI.WriteErrorLine("$($failures.Count) problem(s) found.")
    exit 1
}
'All checks passed: ASCII only, every script parses, the C# helper compiles.'
