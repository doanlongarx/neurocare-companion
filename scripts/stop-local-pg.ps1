$pgBin = 'D:\DevTools\pgsql-16\bin'
$pgData = 'D:\Medi-Safe\.pgdata'
& "$pgBin\pg_ctl.exe" -D $pgData stop -m fast
