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

$lanIp = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object {
  $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown'
} | Select-Object -First 1 -ExpandProperty IPAddress)

Write-Host ""
Write-Host "=== LOCAL ANDROID TESTING ENDPOINTS ===" -ForegroundColor Cyan
Write-Host "1) Qua cap USB (adb reverse):"
Write-Host "   & `"$sdkAdb`" reverse tcp:3000 tcp:3000"
Write-Host "   -> App dung URL: http://127.0.0.1:3000"
if ($lanIp) {
  Write-Host "2) Qua cung mang Wi-Fi LAN (test dong thoi 2+ may Android that):"
  Write-Host "   -> App dung URL: http://${lanIp}:3000"
}
Write-Host "========================================" -ForegroundColor Cyan
Write-Host ""

Set-Location 'd:\Medi-Safe\backend'
npm run migrate
npm run dev
