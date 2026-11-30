# Launch the OpenTelemetry Collector as a fan-out (no Docker). Receives OTLP on
# :18890 (HTTP) / :18889 (gRPC) - the spine's DEFAULT port, so a plain build with
# no env var lands here - and duplicates every trace to BOTH dashboards:
#   Aspire  http://localhost:4319  (traces + logs)
#   Jaeger  http://localhost:4318  (traces only)
$root = $PSScriptRoot
$exe  = "$root\bin\otelcol\otelcol.exe"
$cfg  = "$root\config.yaml"
$log  = "$root\bin\otelcol\otelcol.log"

if (-not (Test-Path $exe)) { throw "otelcol.exe not found at $exe - run bootstrap.ps1 first" }

Get-Process otelcol -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep 1

$p = Start-Process -FilePath $exe -ArgumentList "--config", "`"$cfg`"" `
        -WorkingDirectory $root `
        -RedirectStandardOutput $log -RedirectStandardError "$log.err" `
        -PassThru -WindowStyle Hidden
# The scheduled task runs this script below normal (task priority 7) and the
# Collector would inherit that. On a CPU-saturated box it then waited behind
# every normal-priority process and answered OTLP requests late, past the 1 s
# SDK export deadline. It uses almost no CPU, so run it above normal.
$p.PriorityClass = 'AboveNormal'
Write-Host "otelcol PID $($p.Id) -> OTLP in :18890 (HTTP) / :18889 (gRPC); fanning to Aspire :4319 + Jaeger :4318"
