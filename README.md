# otelcol — zero-Docker local OpenTelemetry viewer stack (Windows)

A self-contained, no-admin way to view OpenTelemetry traces + logs locally on a
Windows box **without Docker** — useful on machines where Docker Desktop's Linux
engine can't run (e.g. Azure AMD GPU VMs with no nested virtualization). Every
component is a user-local process launched by a scheduled task.

Any app that exports OTLP to `http://localhost:18890` (the OTel SDK default HTTP
endpoint) is fully traced with **no env var**: the Collector owns that port and
fans every trace out to both dashboards.

```
your app  --OTLP :18890/:18889-->  Collector  --+--> Aspire  :4319/:4320  (traces + logs)
                                                 +--> Jaeger  :4318/:4317  (traces only)
```

| Component | UI | OTLP in | Shows |
|-----------|----|---------|-------|
| Collector (`start-otelcol.ps1`) | — | :18890 HTTP / :18889 gRPC | fan-out only |
| Aspire (`start-aspire.ps1`) | http://localhost:18888 | :4319 HTTP / :4320 gRPC | traces **+ logs** (preferred) |
| Jaeger (`start-jaeger.ps1`) | http://localhost:16686 | :4318 HTTP / :4317 gRPC | traces only (fallback) |

## Setup

```powershell
# 1. download dotnet runtime + Aspire + Jaeger + Collector into ./bin (gitignored)
powershell -ExecutionPolicy Bypass -File .\bootstrap.ps1

# 2. register the auto-start tasks (start at logon; -AtStartup for boot-as-SYSTEM)
#    plus OTel-Collector-Liveness, which runs check-otelcol.ps1 every 10 minutes
powershell -ExecutionPolicy Bypass -File .\register-startup-tasks.ps1
```

`bootstrap.ps1` takes optional `-AspireVersion` / `-JaegerVersion` /
`-OtelcolVersion` / `-DotnetChannel` overrides and validates `config.yaml`
against the freshly downloaded collector before finishing.

## Contents

- `bootstrap.ps1` — download all binaries into `./bin/`
- `register-startup-tasks.ps1` — (re)register the `OTel-*` scheduled tasks
- `check-otelcol.ps1` — liveness check: OTLP POST latency on :18890 and exporter
  queue fill from the Collector's self-metrics on :18891; exits 1 on a breach.
  The liveness task appends one line per run to `bin/otelcol/liveness.log`,
  including a FAIL line if the check itself errors; read that, not the task's
  Last Run Result. It launches through `conhost.exe --headless` so no console
  window flashes every 10 minutes, and conhost always exits 0.
- `start-otelcol.ps1` / `start-aspire.ps1` / `start-jaeger.ps1` — launchers (self-locating via `$PSScriptRoot`)
- `config.yaml` — Collector fan-out config
- `bin/` — downloaded binaries + logs (gitignored)

The launchers are location-independent (`$PSScriptRoot`), so the whole folder can
be moved or cloned anywhere.

## Design notes

- **Aspire** is the preferred viewer (unified logs + traces). Its launcher sets
  `-WorkingDirectory` to the exe dir (else Blazor `wwwroot` assets 404 → blank
  page) and `Dashboard__Frontend__AuthMode=Unsecured` (the
  `DOTNET_DASHBOARD_UNSECURED_ALLOW_ANONYMOUS` shorthand does **not** unsecure the
  browser frontend in 13.x).
- **Jaeger** is traces-only; it 404s on `/v1/logs`, so `config.yaml` routes logs
  to Aspire only.
- Collector exporters use `compression: none` — Aspire's OTLP/HTTP receiver can't
  decode gzip (returns 500 invalid-wire-type).
- `start-otelcol.ps1` raises the Collector to AboveNormal priority. The
  scheduled task runs below normal and the Collector inherited that; whenever
  the box was CPU-saturated it answered OTLP requests up to seconds late, past
  the 1 s export deadline of harmonic-analyzer's SDK clients. It uses almost no
  CPU. `check-otelcol.ps1` fails if it ever runs below normal again.
- The Collector pipelines run through the `batch` processor. The file exporter
  has no sending queue, so without it each OTLP request waits for its own write
  to the on-disk archive before the client gets a response.
- Collector self-metrics are on `http://127.0.0.1:18891/metrics` (Prometheus
  text); `:8888`, the usual port, belongs to Jaeger.
- All three viewers are in-memory; restarting a component clears its telemetry.
