# Start Portable PostgreSQL 16 (127.0.0.1:5432) + Backend Node.js (0.0.0.0:3000)
# Never modifies system JAVA_HOME or Machine PATH.
$ErrorActionPreference = 'Stop'

$pgBin = 'D:\DevTools\pgsql-16\bin'
$pgData = 'D:\Medi-Safe\.pgdata'
$nodeBin = 'D:\DevTools\node-22'
$sdkAdb = "$env:LOCALAPPDATA\Android\Sdk\platform-tools\adb.exe"

$env:PATH = "$nodeBin;$pgBin;$env:PATH"

$pgStatus = & "$pgBin\pg_ctl.exe" -D $pgData status 2>&1
if ($LASTEXITCODE -ne 0) {
  Write-Host "[PG] Starting portable PostgreSQL 16 on 127.0.0.1:5432..."
  & "$pgBin\pg_ctl.exe" -D $pgData -l (Join-Path $pgData 'postgres.log') start
} else {
  Write-Host "[PG] PostgreSQL 16 is already running."
}

$lanIps = Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
  $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown'
}
$profiles = Get-NetConnectionProfile -ErrorAction SilentlyContinue
$fwRule = Get-NetFirewallRule -DisplayName "NeuroCare Local Dev 3000" -ErrorAction SilentlyContinue

Write-Host ""
Write-Host "=== LOCAL ANDROID TESTING ENDPOINTS ===" -ForegroundColor Cyan
Write-Host "1) Qua cap USB (adb reverse — khong phu thuoc Firewall Wi-Fi):"
Write-Host "   & `"$sdkAdb`" reverse tcp:3000 tcp:3000"
Write-Host "   -> App dung URL: http://127.0.0.1:3000"
foreach ($ip in $lanIps) {
  Write-Host "2) Qua cung mang Wi-Fi LAN ($($ip.InterfaceAlias)):"
  Write-Host "   -> App dung URL    : http://$($ip.IPAddress):3000"
  Write-Host "   -> Test tren Chrome: http://$($ip.IPAddress):3000/v1/health"
}
if (-not $fwRule) {
  Write-Host ""
  Write-Host "[CANH BAO FIREWALL] Chua co quy tac mo cong TCP 3000 tren Windows Firewall!" -ForegroundColor Yellow
  foreach ($prof in $profiles) {
    Write-Host "  Mang '$($prof.Name)' ($($prof.InterfaceAlias)) dang o che do: $($prof.NetworkCategory)" -ForegroundColor Yellow
  }
  Write-Host "  Neu Chrome dien thoai bi Timeout, chay 1 lan bang PowerShell (Run as Administrator):" -ForegroundColor Yellow
  Write-Host "  New-NetFirewallRule -DisplayName 'NeuroCare Local Dev 3000' -Direction Inbound -Protocol TCP -LocalPort 3000 -RemoteAddress LocalSubnet -Profile Any -Action Allow" -ForegroundColor Green
}
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

Set-Location 'd:\Medi-Safe\backend'
npm run migrate
npm run dev
