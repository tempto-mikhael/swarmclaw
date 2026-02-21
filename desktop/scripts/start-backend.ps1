$ErrorActionPreference = "Stop"

$root = Resolve-Path "$PSScriptRoot\..\.."
$desktopRoot = Resolve-Path "$PSScriptRoot\.."
$releaseRoot = Join-Path $desktopRoot "resources\backend"
$releaseScript = Join-Path $releaseRoot "bin\swarmclaw.bat"

$appData = [Environment]::GetFolderPath("LocalApplicationData")
$stateDir = Join-Path $appData "Swarmclaw"
if (-not (Test-Path $stateDir)) {
  New-Item -ItemType Directory -Path $stateDir | Out-Null
}

$env:SWARMCLAW_TUNNEL_URL_FILE = Join-Path $stateDir "tunnel_url.txt"
$env:SWARMCLAW_TUNNEL_LOG_FILE = Join-Path $stateDir "tunnel.log"
$env:SWARMCLAW_TUNNEL_BIN_DIR = Join-Path $stateDir "bin"

$usingRelease = Test-Path $releaseScript
if (-not $usingRelease) {
  $env:PATH = "$HOME\scoop\apps\erlang\28.3.2\bin;$HOME\scoop\apps\elixir\1.19.5\bin;" + $env:PATH
}

Set-Location $root

if (Test-Path "$root\.env") {
  Get-Content "$root\.env" | ForEach-Object {
    if ($_ -match '^\s*([^#][^=]+)=(.*)$') {
      [System.Environment]::SetEnvironmentVariable($matches[1].Trim(), $matches[2].Trim())
    }
  }
}

if (-not $env:SWARMCLAW_DISABLE_TUNNEL) {
  & "$PSScriptRoot\start-tunnel.ps1"
}

# Start backend in the background if not already running
$existing = Get-NetTCPConnection -LocalPort 4000 -State Listen -ErrorAction SilentlyContinue
if (-not $existing) {
  if ($usingRelease) {
    Start-Process -FilePath $releaseScript -ArgumentList "start" -WorkingDirectory $releaseRoot -WindowStyle Hidden
  } else {
    Start-Process -FilePath "iex.bat" -ArgumentList "-S", "mix" -WorkingDirectory $root -WindowStyle Hidden
  }
}
