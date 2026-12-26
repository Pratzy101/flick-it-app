# Builds Flick-it Setup (installer I3, D49) on the Windows PC, from the repository root:
#
#   powershell -ExecutionPolicy Bypass -File windows\build-setup.ps1
#
# 1. Publishes the app, self-contained, into windows\dist\Flick-it (as PLAYBOOK 1.5).
# 2. Zips that folder's contents into windows\dist\payload\app.zip and hashes it.
# 3. Publishes Setup with the zip and its SHA-256 baked in, then copies it to
#    windows\dist\Flick-it-Setup-<version>.exe.
# The first run downloads the Windows App SDK and the .NET runtime packs from nuget.org.
# Stops at the first failure. Nothing is installed and nothing is uploaded.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'

$root = Split-Path -Parent $PSScriptRoot
Set-Location $root

function Invoke-Step([string]$what, [scriptblock]$command) {
    Write-Host "== $what"
    & $command
    if ($LASTEXITCODE -ne 0) { throw "$what failed (exit code $LASTEXITCODE)" }
}

function Get-Version([string]$project) {
    $match = Select-String -Path $project -Pattern '<Version>([^<]+)</Version>' | Select-Object -First 1
    if (-not $match) { throw "No <Version> in $project" }
    return $match.Matches[0].Groups[1].Value
}

$appProject = 'windows\Flickit.App\Flickit.App.csproj'
$setupProject = 'windows\Flickit.Setup\Flickit.Setup.csproj'
$version = Get-Version $appProject
$setupVersion = Get-Version $setupProject
if ($version -ne $setupVersion) { throw "Version mismatch: app $version, Setup $setupVersion. Make them equal first." }
if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected version '$version'" }

$dist = Join-Path $root 'windows\dist'
$appFolder = Join-Path $dist 'Flick-it'
$payloadFolder = Join-Path $dist 'payload'
$payload = Join-Path $payloadFolder 'app.zip'
$setupOut = Join-Path $dist 'setup'
$setupExe = Join-Path $dist "Flick-it-Setup-$version.exe"

foreach ($old in @($appFolder, $payloadFolder, $setupOut)) {
    if (Test-Path $old) { Remove-Item -Recurse -Force $old }
}
if (Test-Path $setupExe) { Remove-Item -Force $setupExe }
New-Item -ItemType Directory -Force $payloadFolder | Out-Null

# Platform=x64 on the project, not the .slnx: the solution fails with it (MSB4126).
Invoke-Step 'restore the app' { dotnet restore $appProject -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true }
Invoke-Step 'publish the app' { dotnet publish $appProject -c Release -p:Platform=x64 -p:RuntimeIdentifier=win-x64 -p:SelfContained=true -p:DebugType=none --no-restore -o $appFolder }
if (-not (Test-Path (Join-Path $appFolder 'Flickit.App.exe'))) { throw "The publish has no Flickit.App.exe" }

# The folder's contents at the zip's root (Setup looks for Flickit.App.exe there), with '/' separators.
Write-Host '== zip the app'
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory($appFolder, $payload, [System.IO.Compression.CompressionLevel]::Optimal, $false)
$zip = [System.IO.Compression.ZipFile]::OpenRead($payload)
try {
    $names = @($zip.Entries | ForEach-Object { $_.FullName })
} finally {
    $zip.Dispose()
}
if ($names -notcontains 'Flickit.App.exe') { throw "app.zip has no Flickit.App.exe at its root" }
if (@($names | Where-Object { $_.Contains('\') }).Count -gt 0) { throw "app.zip has '\' in entry names; run this script with PowerShell 7 (pwsh)" }

$hash = (Get-FileHash -Algorithm SHA256 $payload).Hash.ToLowerInvariant()
Write-Host "   app.zip SHA-256 $hash ($([math]::Round((Get-Item $payload).Length / 1MB)) MB, $($names.Count) entries)"

Invoke-Step 'publish Setup' { dotnet publish $setupProject -c Release "-p:FlickitPayload=$payload" "-p:FlickitPayloadSha256=$hash" -o $setupOut }
$built = Join-Path $setupOut 'Flick-it Setup.exe'
if (-not (Test-Path $built)) { throw "The Setup publish has no 'Flick-it Setup.exe'" }
Copy-Item $built $setupExe

$setupHash = (Get-FileHash -Algorithm SHA256 $setupExe).Hash.ToLowerInvariant()
Write-Host ''
Write-Host "Built $setupExe"
Write-Host "   $([math]::Round((Get-Item $setupExe).Length / 1MB)) MB, SHA-256 $setupHash"
Write-Host "Portable folder: $appFolder"
