<#
  Downloads the addon's data file from the `data` branch of this repository into
  World of Warcraft\_retail_\Interface\AddOns\WowMarket\Data.lua.

  The game only reads it on login or /reload, so running this while playing is safe.

    powershell -ExecutionPolicy Bypass -File addon\update-data.ps1
#>
param(
  [string]$Repo = "",     # owner/name; defaults to this checkout's git remote
  [string]$WowDir = ""    # ...\World of Warcraft\_retail_ ; auto-detected
)
$ErrorActionPreference = "Stop"

function Find-WowDir {
  foreach ($key in @("HKLM:\SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft",
                     "HKLM:\SOFTWARE\Blizzard Entertainment\World of Warcraft")) {
    try {
      $p = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath
      if ($p -and (Test-Path (Join-Path $p "Interface"))) { return $p.TrimEnd("\") }
      if ($p -and (Test-Path (Join-Path $p "_retail_\Interface"))) { return (Join-Path $p "_retail_") }
    } catch { }
  }
  $default = "C:\Program Files (x86)\World of Warcraft\_retail_"
  if (Test-Path $default) { return $default }
  throw "World of Warcraft 폴더를 찾지 못했습니다. -WowDir 로 _retail_ 폴더를 지정하세요."
}

if (-not $Repo) {
  try {
    $url = (git -C $PSScriptRoot remote get-url origin 2>$null)
    if ($url -match "github\.com[:/]([^/]+/[^/.]+)") { $Repo = $Matches[1] }
  } catch { }
  if (-not $Repo) { throw "-Repo owner/name 을 지정하세요 (예: -Repo myname/wow-market)." }
}
if (-not $WowDir) { $WowDir = Find-WowDir }

$addonDir = Join-Path $WowDir "Interface\AddOns\WowMarket"
if (-not (Test-Path $addonDir)) { throw "애드온이 설치되어 있지 않습니다: $addonDir  (addon\install.ps1 을 먼저 실행하세요)" }

$src = "https://raw.githubusercontent.com/$Repo/data/addon/WowMarketData.lua"
$tmp = Join-Path $env:TEMP "WowMarketData.$PID.lua"
Invoke-WebRequest -Uri $src -OutFile $tmp -UseBasicParsing -Headers @{ "Cache-Control" = "no-cache" }

# sanity check before replacing the working copy
$head = Get-Content -Path $tmp -TotalCount 3 -Encoding UTF8
if (-not ($head -match "WowMarketData")) {
  Remove-Item $tmp -Force
  throw "받은 파일이 시세판 데이터가 아닙니다: $src"
}
Move-Item -Path $tmp -Destination (Join-Path $addonDir "Data.lua") -Force
Write-Output ("[{0:yyyy-MM-dd HH:mm}] 시세판 데이터 갱신 완료 → {1}" -f (Get-Date), $addonDir)
