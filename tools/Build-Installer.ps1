# Rebuilds Install-Watchdog.bat from the three source files next to it.
# Run this after every change to Watchdog.ps1:
#     powershell -ExecutionPolicy Bypass -File .\tools\Build-Installer.ps1
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$utf8 = New-Object System.Text.UTF8Encoding($false)
$ps1  = [System.IO.File]::ReadAllText((Join-Path $root 'Watchdog.ps1'))

# Refuse to package a script that doesn't even parse.
$err = $null; $tok = $null
[void][System.Management.Automation.Language.Parser]::ParseInput($ps1, [ref]$tok, [ref]$err)
if ($err.Count) { throw "Watchdog.ps1 has $($err.Count) syntax error(s). First: line $($err[0].Extent.StartLineNumber): $($err[0].Message)" }
if ($ps1 -match '[^\x00-\x7F]') { throw "Watchdog.ps1 contains a non-ASCII character. Windows PowerShell would misread it." }
$version = [regex]::Match($ps1, 'AppVersion = "([^"]+)"').Groups[1].Value

$sha = [System.Security.Cryptography.SHA256]::Create()
$blocks = New-Object System.Text.StringBuilder
foreach ($name in 'Watchdog.ps1', 'Run-Watchdog.bat', 'Uninstall-Watchdog.bat') {
    $bytes = [System.IO.File]::ReadAllBytes((Join-Path $root $name))
    $hash  = [BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', ''
    [void]$blocks.Append("::FILE $name $hash`n")
    $b64 = [Convert]::ToBase64String($bytes)
    for ($i = 0; $i -lt $b64.Length; $i += 100) { [void]$blocks.Append($b64.Substring($i, [Math]::Min(100, $b64.Length - $i))).Append("`n") }
    [void]$blocks.Append("::END`n")
}
$tpl = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'installer-template.bat')) -replace "`r", ''
$out = ($tpl.Replace('@@VERSION@@', $version).TrimEnd() + "`n`n" + $blocks.ToString()) -replace "`n", "`r`n"
[System.IO.File]::WriteAllText((Join-Path $root 'Install-Watchdog.bat'), $out, $utf8)
"Built Install-Watchdog.bat (v$version, $([Math]::Round($out.Length / 1KB)) KB)"
