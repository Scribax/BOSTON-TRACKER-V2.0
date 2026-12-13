$ErrorActionPreference = 'Stop'

$workspaceRoot = 'C:\Users\franc\Desktop\Boston-tracker'
$dataDir = Join-Path $workspaceRoot '.local-postgres-data'
$logPath = Join-Path $dataDir 'postgres.log'
$pgBin = 'C:\Program Files\PostgreSQL\18\bin'
$initdb = Join-Path $pgBin 'initdb.exe'
$pgCtl = Join-Path $pgBin 'pg_ctl.exe'
$createdb = Join-Path $pgBin 'createdb.exe'
$psql = Join-Path $pgBin 'psql.exe'
$port = 5433

if (-not (Test-Path -LiteralPath $dataDir)) {
  New-Item -ItemType Directory -Path $dataDir | Out-Null
  & $initdb -D $dataDir -U boston_user --auth=trust --encoding=UTF8 | Out-Host
}

$serverReady = $false
try {
  $env:PGPASSWORD = ''
  & $psql -h localhost -p $port -U boston_user -d postgres -w -tAc 'SELECT 1' | Out-Null
  $serverReady = $true
} catch {
  $serverReady = $false
}
Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue

if (-not $serverReady) {
  & $pgCtl -D $dataDir -l $logPath -o "-p $port" start | Out-Host
  Start-Sleep -Seconds 2
}

$dbExists = (& $psql -h localhost -p $port -U boston_user -d postgres -w -tAc "SELECT 1 FROM pg_database WHERE datname='boston_tracker'").Trim()
if ($dbExists -ne '1') {
  & $createdb -h localhost -p $port -U boston_user boston_tracker | Out-Host
}

$backendEnv = Join-Path $workspaceRoot 'backend\.env'
if (Test-Path -LiteralPath $backendEnv) {
  $content = Get-Content -LiteralPath $backendEnv
  $content = $content | ForEach-Object {
    if ($_ -match '^DB_PORT=') { 'DB_PORT=5433' } else { $_ }
  }
  Set-Content -LiteralPath $backendEnv -Value $content -Encoding ASCII
}

$env:PGPASSWORD = ''
$verification = (& $psql -h localhost -p $port -U boston_user -d boston_tracker -w -tAc 'SELECT current_user || ''@'' || current_database()').Trim()
Remove-Item Env:PGPASSWORD -ErrorAction SilentlyContinue

if (-not $verification) {
  throw 'No se pudo verificar la conexion local de PostgreSQL'
}

Write-Output "POSTGRES_READY $verification on port $port"
