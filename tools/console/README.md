# Local Console UI (`tools/console/`)

Zero-dependency host web console (Python 3 stdlib `http.server` + static `index.html`) for running allowlisted `make` targets, streaming ANSI logs via Server-Sent Events, polling cluster/app status, and viewing access endpoints.

## Usage

```bash
make ui            # Starts http://localhost:8099 in the background
make ui-stop       # Stops the background server
make test-console  # Runs stdlib unittest suite (no pytest/npm required)
```

Foreground mode (optional):

```bash
UI_FOREGROUND=1 UI_PORT=8099 make ui
```

## Security Model

- Binds strictly to `127.0.0.1` (default port `8099`) and rejects non-local `Host` / `Origin` headers with `403`.
- Executes only an explicit allowlist of `make` targets (`up`, `creds`, `status`, `gate0`, `upgrade`, `patch`, `upgrade-gated`, `scenario-*`, `traffic-*`, `evidence`, `publish-sample`, `teardown` with confirmation).
- Validates parameters (`TARGET_VERSION` from `config/versions.yaml` + upgrade-path rules, `CLUSTER` in `es01|es02`, `RUN_ID`, `GATED_YES`) against strict allowlists and invokes `make` with `shell=False` (no shell interpolation).
- Persists job history and redacted logs under `generated/console/` (gitignored) and scrubs secrets from streamed logs outside the Access panel.
