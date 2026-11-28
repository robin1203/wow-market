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

# ---- watchdog: if the cloud collector stopped, the data stops getting newer --------------------
# (a stopped/disabled GitHub schedule can't report itself, so the check runs here on the PC)
function Show-Toast([string]$title, [string]$text) {
  try {
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
    $esc = { param($s) [Security.SecurityElement]::Escape($s) }
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>$(& $esc $title)</text><text>$(& $esc $text)</text></binding></visual></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch { }
}

$StaleHours = 6
$dataTs = 0
$tsLine = Select-String -Path (Join-Path $addonDir "Data.lua") -Pattern '^\s*ts = (\d+),' | Select-Object -First 1
if ($tsLine) { $dataTs = [long]$tsLine.Matches[0].Groups[1].Value }
$ageHours = ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $dataTs) / 3600
if ($dataTs -gt 0 -and $ageHours -gt $StaleHours) {
  $msg = "마지막 시세가 {0:N0}시간 전입니다. GitHub Actions의 '시세 수집'이 멈췄거나 실패하고 있는지 확인하세요." -f $ageHours
  Write-Warning $msg
  # notify at most once per $StaleHours
  $mark = Join-Path $env:LOCALAPPDATA "WowMarket\stale-notified.txt"
  $last = 0
  if (Test-Path $mark) { $last = [long](Get-Content $mark -TotalCount 1) }
  $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
  if ($now - $last -gt $StaleHours * 3600) {
    Show-Toast "시세판 수집이 멈췄습니다" $msg
    New-Item -ItemType Directory -Force -Path (Split-Path $mark) | Out-Null
    Set-Content -Path $mark -Value $now
  }
}
