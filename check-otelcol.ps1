# Liveness check for the fan-out Collector. Exits 1 (and says why) when:
#   - an OTLP/HTTP POST to :18890 takes longer than -MaxMs (SDK clients such as
#     harmonic-analyzer's give up after 1 s and drop the batch), or fails;
#   - an exporter's sending queue is more than 80 % full (a dead or slow viewer);
#   - the self-metrics endpoint (:18891, see config.yaml) does not answer;
#   - otelcol.exe is not running, or runs below normal priority (it then answers
#     late whenever the box is CPU-saturated; start-otelcol.ps1 sets AboveNormal).
# Send/enqueue failure counters are printed for context; they are cumulative
# since the Collector started, so they do not fail the check on their own.
#
#   powershell -ExecutionPolicy Bypass -File .\check-otelcol.ps1 [-Samples 20] [-MaxMs 250] [-Log]
# -Log appends the one-line verdict to bin\otelcol\liveness.log (the
# OTel-Collector-Liveness task registered by register-startup-tasks.ps1 uses it).
param(
    [int]$Samples = 20,
    [int]$MaxMs   = 250,
    [switch]$Log,
    [string]$OtlpUrl    = 'http://127.0.0.1:18890/v1/traces',
    [string]$MetricsUrl = 'http://127.0.0.1:18891/metrics'
)

$ErrorActionPreference = 'Stop'
$logPath = "$PSScriptRoot\bin\otelcol\liveness.log"

function Write-Verdict([string]$Line) {
    Write-Output $Line
    if (-not $Log) { return }
    New-Item -ItemType Directory -Force -Path (Split-Path $logPath) | Out-Null
    Add-Content -Path $logPath -Value $Line
}

# The liveness task launches through `conhost.exe --headless`, which exits 0
# whatever this script returns, so an unexpected error must still leave a FAIL
# line in liveness.log rather than vanish.
trap {
    Write-Verdict ('{0:yyyy-MM-ddTHH:mm:ssK} FAIL check error: {1}' -f (Get-Date), $_.Exception.Message)
    exit 1
}

Add-Type -AssemblyName System.Net.Http
$otlp    = $OtlpUrl
$metrics = $MetricsUrl
$client  = [System.Net.Http.HttpClient]::new()
$client.Timeout = [TimeSpan]::FromSeconds(10)
$problems = [System.Collections.Generic.List[string]]::new()

# An empty export request: accepted by the receiver, adds nothing to the viewers.
# One untimed warm-up first, so .NET JIT and connection setup in this short-lived
# PowerShell are not billed to the Collector.
try {
    $warm = [System.Net.Http.StringContent]::new('{"resourceSpans":[]}', [Text.Encoding]::UTF8, 'application/json')
    $client.PostAsync($otlp, $warm).GetAwaiter().GetResult() | Out-Null
} catch { }
$lat = foreach ($i in 1..$Samples) {
    $body = [System.Net.Http.StringContent]::new('{"resourceSpans":[]}', [Text.Encoding]::UTF8, 'application/json')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $resp = $client.PostAsync($otlp, $body).GetAwaiter().GetResult()
        $sw.Stop()
        if (-not $resp.IsSuccessStatusCode) { $problems.Add("POST $otlp -> HTTP $([int]$resp.StatusCode)") }
    } catch {
        $sw.Stop()
        $problems.Add("POST $otlp failed after $($sw.ElapsedMilliseconds) ms: $($_.Exception.GetBaseException().Message)")
    }
    $sw.Elapsed.TotalMilliseconds
    Start-Sleep -Milliseconds 100
}
$sorted = $lat | Sort-Object
$p50 = $sorted[[int][Math]::Floor(($sorted.Count - 1) / 2)]
$max = $sorted[-1]
if ($max -gt $MaxMs) {
    $slow = @($lat | Where-Object { $_ -gt $MaxMs }).Count
    $problems.Add(('{0}/{1} POSTs slower than {2} ms (max {3:N0} ms)' -f $slow, $Samples, $MaxMs, $max))
}

$collector = @(Get-Process otelcol -ErrorAction SilentlyContinue)
if (-not $collector) {
    $problems.Add('otelcol.exe is not running')
} else {
    foreach ($proc in $collector) {
        if ($proc.PriorityClass -in 'BelowNormal', 'Idle') {
            $problems.Add("otelcol pid $($proc.Id) runs at $($proc.PriorityClass) priority")
        }
    }
}

$failed = 'n/a'
try {
    $text = $client.GetStringAsync($metrics).GetAwaiter().GetResult()
    $size = @{}; $cap = @{}; $fail = 0
    foreach ($line in $text -split "`n") {
        if ($line -match '^otelcol_exporter_queue_(size|capacity)\{([^}]*)\} (\S+)') {
            $kind = $Matches[1]; $labels = $Matches[2]; $value = [double]$Matches[3]
            $exporter = if ($labels -match 'exporter="([^"]+)"') { $Matches[1] } else { '?' }
            $signal   = if ($labels -match 'data_type="([^"]+)"') { $Matches[1] } else { '?' }
            $key = "$exporter/$signal"
            if ($kind -eq 'size') { $size[$key] = $value } else { $cap[$key] = $value }
        } elseif ($line -match '^otelcol_exporter_(send|enqueue)_failed_\w+\{.*\} (\S+)') {
            $fail += [double]$Matches[2]
        }
    }
    foreach ($key in $size.Keys) {
        if ($cap[$key] -gt 0 -and $size[$key] / $cap[$key] -gt 0.8) {
            $problems.Add("exporter queue $key at $($size[$key])/$($cap[$key])")
        }
    }
    $failed = $fail
} catch {
    $problems.Add("self-metrics $metrics unavailable: $($_.Exception.GetBaseException().Message)")
}

$status = if ($problems.Count) { 'FAIL' } else { 'OK' }
$line = '{0:yyyy-MM-ddTHH:mm:ssK} {1} otlp p50={2:N1}ms max={3:N1}ms exporter_failed_items_total={4}{5}' -f `
    (Get-Date), $status, $p50, $max, $failed, $(if ($problems.Count) { '; ' + ($problems -join '; ') } else { '' })
Write-Verdict $line
if ($problems.Count) { exit 1 }
