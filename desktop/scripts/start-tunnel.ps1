$ErrorActionPreference = "Stop"

$root = Resolve-Path "$PSScriptRoot\..\.."
$binDir = if ($env:SWARMCLAW_TUNNEL_BIN_DIR) { $env:SWARMCLAW_TUNNEL_BIN_DIR } else { "$PSScriptRoot\..\bin" }
$cloudflared = "$binDir\cloudflared.exe"
$urlFile = if ($env:SWARMCLAW_TUNNEL_URL_FILE) { $env:SWARMCLAW_TUNNEL_URL_FILE } else { "$root\tunnel_url.txt" }
$logFile = if ($env:SWARMCLAW_TUNNEL_LOG_FILE) { $env:SWARMCLAW_TUNNEL_LOG_FILE } else { "$root\tunnel.log" }

if (-not (Test-Path $binDir)) {
  New-Item -ItemType Directory -Path $binDir | Out-Null
}

$urlDir = Split-Path $urlFile -Parent
if (-not (Test-Path $urlDir)) {
  New-Item -ItemType Directory -Path $urlDir | Out-Null
}

if (-not (Test-Path $cloudflared)) {
  $url = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
  Invoke-WebRequest -Uri $url -OutFile $cloudflared
}

$existing = Get-Process -Name "cloudflared" -ErrorAction SilentlyContinue
if (-not $existing) {
  Start-Process -FilePath $cloudflared -ArgumentList "tunnel", "--url", "http://127.0.0.1:4000" -RedirectStandardOutput $logFile -RedirectStandardError $logFile -WindowStyle Hidden
}

# Extract public URL (trycloudflare) and write to file
$attempts = 0
while ($attempts -lt 25) {
  if (Test-Path $logFile) {
    $match = Select-String -Path $logFile -Pattern "https://[a-zA-Z0-9-]+\.trycloudflare\.com" -AllMatches | Select-Object -First 1
    if ($match) {
      $url = $match.Matches[0].Value
      Set-Content -Path $urlFile -Value $url
      break
    }
  }
  Start-Sleep -Seconds 1
  $attempts++
}
