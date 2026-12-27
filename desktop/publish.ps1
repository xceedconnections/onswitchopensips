# Build + package Onswitchopensips Softphone (win-x64) and create installer artifacts.
$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$Proj = Join-Path $Root "OnswitchopensipsDesktop\OnswitchopensipsDesktop.csproj"
$Out = Join-Path $Root "dist\OnswitchopensipsSoftphone"
$Zip = Join-Path $Root "dist\OnswitchopensipsSoftphone-win-x64.zip"
$Iss = Join-Path $Root "installer\Onswitchopensips.iss"
$SetupOut = Join-Path $Root "dist\OnswitchopensipsSetup.exe"

Write-Host "Publishing Onswitchopensips Softphone (win-x64, self-contained)..." -ForegroundColor Cyan
if (Test-Path $Out) { Remove-Item -Recurse -Force $Out }
New-Item -ItemType Directory -Path $Out -Force | Out-Null

dotnet publish $Proj `
  -c Release `
  -r win-x64 `
  --self-contained true `
  -p:PublishSingleFile=false `
  -o $Out
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

if (Test-Path $Zip) { Remove-Item -Force $Zip }
Compress-Archive -Path (Join-Path $Out "*") -DestinationPath $Zip -Force
Write-Host "ZIP: $Zip" -ForegroundColor Green

# Prefer Inno Setup Compiler when available
$iscc = @(
  "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
  "${env:ProgramFiles}\Inno Setup 6\ISCC.exe",
  "${env:LocalAppData}\Programs\Inno Setup 6\ISCC.exe"
) | Where-Object { Test-Path $_ } | Select-Object -First 1

if ($iscc) {
  Write-Host "Compiling installer with $iscc" -ForegroundColor Cyan
  & $iscc $Iss
  if ($LASTEXITCODE -ne 0) { throw "ISCC failed" }
  Write-Host "SETUP: $SetupOut" -ForegroundColor Green
} else {
  Write-Host "Inno Setup not found — creating PowerShell installer instead." -ForegroundColor Yellow
  $psSetup = Join-Path $Root "dist\Install-OnswitchopensipsSoftphone.ps1"
  @"
# Run as Administrator to install Onswitchopensips Softphone
`$ErrorActionPreference = 'Stop'
`$Src = Join-Path `$PSScriptRoot 'OnswitchopensipsSoftphone'
`$Dest = Join-Path `$env:ProgramFiles 'Onswitchopensips Softphone'
if (-not (Test-Path `$Src)) { throw \"Missing `$Src — extract the zip next to this script.\" }
if (Test-Path `$Dest) { Remove-Item -Recurse -Force `$Dest }
New-Item -ItemType Directory -Path `$Dest -Force | Out-Null
Copy-Item -Path (Join-Path `$Src '*') -Destination `$Dest -Recurse -Force
`$exe = Join-Path `$Dest 'OnswitchopensipsSoftphone.exe'
`$wsh = New-Object -ComObject WScript.Shell
`$desk = [Environment]::GetFolderPath('Desktop')
`$lnk = `$wsh.CreateShortcut((Join-Path `$desk 'Onswitchopensips Softphone.lnk'))
`$lnk.TargetPath = `$exe
`$lnk.WorkingDirectory = `$Dest
`$lnk.Save()
`$start = Join-Path ([Environment]::GetFolderPath('StartMenu')) 'Programs\Onswitchopensips Softphone.lnk'
`$lnk2 = `$wsh.CreateShortcut(`$start)
`$lnk2.TargetPath = `$exe
`$lnk2.WorkingDirectory = `$Dest
`$lnk2.Save()
Write-Host \"Installed to `$Dest\" -ForegroundColor Green
Start-Process `$exe
"@ | Set-Content -Path $psSetup -Encoding UTF8
  Write-Host "PS1 installer: $psSetup" -ForegroundColor Green
}

Write-Host "Done." -ForegroundColor Green
Get-ChildItem (Join-Path $Root "dist") | Format-Table Name, Length
