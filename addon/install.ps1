<#
  Installs (or updates) the WowMarket addon into World of Warcraft and downloads the latest data.

    powershell -ExecutionPolicy Bypass -File addon\install.ps1            # install / update addon files
    powershell -ExecutionPolicy Bypass -File addon\install.ps1 -Schedule  # also refresh data every hour
    powershell -ExecutionPolicy Bypass -File addon\install.ps1 -Unschedule

  -Schedule registers a Windows scheduled task for the current user (no admin needed) that runs
  update-data.ps1 at logon and every hour. Remove it again with -Unschedule.
#>
param(
  [switch]$Schedule,
  [switch]$Unschedule,
  [string]$Repo = "",
  [string]$WowDir = ""
)
$ErrorActionPreference = "Stop"
$TaskName = "WowMarket 시세판 데이터 갱신"

if ($Unschedule) {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Write-Output "예약 작업을 삭제했습니다: $TaskName"
  return
}

if (-not $WowDir) {
  foreach ($key in @("HKLM:\SOFTWARE\WOW6432Node\Blizzard Entertainment\World of Warcraft",
                     "HKLM:\SOFTWARE\Blizzard Entertainment\World of Warcraft")) {
    try {
      $p = (Get-ItemProperty -Path $key -ErrorAction Stop).InstallPath
      if ($p -and (Test-Path (Join-Path $p "Interface"))) { $WowDir = $p.TrimEnd("\"); break }
      if ($p -and (Test-Path (Join-Path $p "_retail_\Interface"))) { $WowDir = Join-Path $p "_retail_"; break }
    } catch { }
  }
  if (-not $WowDir) { $WowDir = "C:\Program Files (x86)\World of Warcraft\_retail_" }
}
if (-not $Repo) {
  $url = (git -C $PSScriptRoot remote get-url origin 2>$null)
  if ($url -match "github\.com[:/]([^/]+/[^/.]+)") { $Repo = $Matches[1] }
  if (-not $Repo) { throw "-Repo owner/name 을 지정하세요." }
}

$addons = Join-Path $WowDir "Interface\AddOns"
if (-not (Test-Path $addons)) { throw "AddOns 폴더가 없습니다: $addons" }
$dest = Join-Path $addons "WowMarket"
New-Item -ItemType Directory -Force -Path $dest | Out-Null
# every addon file except Data.lua (that one comes from update-data.ps1) and Season.lua once it
# exists (scripts/season_ref.py writes it from private data on this PC)
Get-ChildItem -Path (Join-Path $PSScriptRoot "WowMarket") -File |
  Where-Object { $_.Name -ne "Data.lua" -and -not ($_.Name -eq "Season.lua" -and (Test-Path (Join-Path $dest "Season.lua"))) } |
  ForEach-Object { Copy-Item -Path $_.FullName -Destination $dest -Force }
if (-not (Test-Path (Join-Path $dest "Data.lua"))) {
  Copy-Item -Path (Join-Path $PSScriptRoot "WowMarket\Data.lua") -Destination $dest
}
Write-Output "애드온 설치: $dest"

try {
  & (Join-Path $PSScriptRoot "update-data.ps1") -Repo $Repo -WowDir $WowDir
} catch {
  Write-Warning ("데이터를 아직 받지 못했습니다: {0}" -f $_.Exception.Message)
  Write-Warning "수집기가 addon 데이터를 한 번 만든 뒤(푸시 후 다음 수집) update-data.ps1 을 다시 실행하세요."
}

if ($Schedule) {
  $script = Join-Path $PSScriptRoot "update-data.ps1"
  $taskArgs = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$script`" -Repo $Repo -WowDir `"$WowDir`""
  $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $taskArgs
  $hourly = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Hours 1)
  $logon = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -DontStopIfGoingOnBatteries -AllowStartIfOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($hourly, $logon) -Settings $settings `
    -Description "시세판(wow-market) 애드온 데이터를 GitHub에서 받아옵니다." -Force | Out-Null
  Write-Output "예약 작업 등록: '$TaskName' (로그온 시 + 1시간마다)"
}
Write-Output "게임 안에서 /reload 하면 적용됩니다. /wm 으로 상태를 확인하세요."
