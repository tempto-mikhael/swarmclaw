$ErrorActionPreference = "Stop"

$root = Resolve-Path "$PSScriptRoot\..\.."
$desktopRoot = Resolve-Path "$PSScriptRoot\.."
$releaseDir = Join-Path $desktopRoot "resources\backend"
$buildOutput = Join-Path $root "_build\prod\rel\swarmclaw"

$env:PATH = "$HOME\scoop\apps\erlang\28.3.2\bin;$HOME\scoop\apps\elixir\1.19.5\bin;" + $env:PATH
$env:MIX_ENV = "prod"

Set-Location $root
& mix deps.get
& mix release --overwrite

if (-not (Test-Path $buildOutput)) {
  throw "Release not found at $buildOutput"
}

if (Test-Path $releaseDir) {
  Remove-Item -Recurse -Force $releaseDir
}

New-Item -ItemType Directory -Path (Split-Path $releaseDir -Parent) -Force | Out-Null
Copy-Item -Recurse -Force $buildOutput $releaseDir
