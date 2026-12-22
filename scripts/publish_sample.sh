#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_PUBLISH_RUN_ID="${RUN_ID:-}"
# shellcheck source=scripts/common.sh disable=SC1091
source "$SCRIPT_DIR/common.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") <RUN_ID|--self-check> [DEST_DIR]

Copies docs/runs/<RUN_ID> to docs/samples/<RUN_ID> with automated redaction:
  - Passwords and secret credentials
  - Tokens (GitHub, Gitea, Bearer, JWT, etc.)
  - Tokens and basic auth in URLs
  - Email addresses
  - Personal absolute paths (/Users/<name>, /home/<name>)
  - Node and pod IP addresses

Options:
  --self-check, self-check  Run automated self-check tests against synthetic fixture under /tmp
  -h, --help                Show this help message
EOF
}

run_publish_python() {
  local src="$1" dst="$2" r_root="$3" mode="$4"
  python3 - "$src" "$dst" "$r_root" "$mode" <<'PY'
import os
import re
import shutil
import sys
import tempfile

src_dir, dst_dir, repo_root, mode = sys.argv[1:5]

# Redaction patterns
RE_IP = re.compile(
    r'\b(?!127\.0\.0\.1\b)(?!0\.0\.0\.0\b)'
    r'(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.'
    r'(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.'
    r'(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.'
    r'(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\b'
)

RE_DASHED_IP = re.compile(
    r'\b(?!127-0-0-1\b)(?:10|172-(?:1[6-9]|2[0-9]|3[0-1])|192-168)-\d{1,3}-\d{1,3}-\d{1,3}\b'
)

RE_URL_CREDS = re.compile(r'(https?://)[^/\s:@]+:[^/\s@]+@')
RE_URL_PARAMS = re.compile(r'([?&](?:token|access_token|refresh_token|auth_token|id_token|jwt|secret|password|api_key)=)[^&\s"\'`]+')
RE_EMAILS = re.compile(r'\b[A-Za-z0-9._%+-]+@(?!example\.com\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b')

RE_TOKEN_PATTERNS = [
    (re.compile(r'\bghp_[a-zA-Z0-9_]{20,}\b'), '[REDACTED_TOKEN]'),
    (re.compile(r'\bghs_[a-zA-Z0-9_]{20,}\b'), '[REDACTED_TOKEN]'),
    (re.compile(r'\bgho_[a-zA-Z0-9_]{20,}\b'), '[REDACTED_TOKEN]'),
    (re.compile(r'\bglpat-[a-zA-Z0-9_-]{20,}\b'), '[REDACTED_TOKEN]'),
    (re.compile(r'\bBearer\s+[a-zA-Z0-9_\-\.]{20,}\b', re.IGNORECASE), 'Bearer [REDACTED_TOKEN]'),
    (re.compile(r'\bApiKey\s+[a-zA-Z0-9_\-+/=]{20,}', re.IGNORECASE), 'ApiKey [REDACTED_TOKEN]'),
    (re.compile(r'(?i)\b(Authorization:\s*)(?:Bearer|ApiKey|Basic)\s+[a-zA-Z0-9_\-+/=\.]{12,}'), r'\1[REDACTED_AUTH]'),
    (re.compile(r'(?i)\b([A-Za-z0-9-]*(?:token|api-key|apikey)\s*:\s*)[a-zA-Z0-9_\-+/=\.]{12,}'), r'\1[REDACTED_TOKEN]'),
    (re.compile(r'\beyJh[a-zA-Z0-9_\-]{10,}\.[a-zA-Z0-9_\-]{10,}\.[a-zA-Z0-9_\-]{10,}\b'), '[REDACTED_JWT]'),
    (re.compile(r'\bBasic\s+[a-zA-Z0-9+/=]{12,}\b', re.IGNORECASE), 'Basic [REDACTED_AUTH]'),
]

RE_JSON_PASSWORDS = re.compile(
    r'(?i)("(?:password|pass|pwd|secret|secret_key|elastic_pass|admin_pass)"\s*:\s*)"[^"]+"'
)
RE_JSON_TOKENS = re.compile(
    r'(?i)("(?:token|access_token|refresh_token|auth_token|id_token|api_key|apikey|authorization)"\s*:\s*)"[^"]+"'
)
RE_KV_PASSWORDS = re.compile(
    r'(?i)\b((?:password|secret_key|elastic_pass)\s*[:=]\s*)["\']?(?!\[REDACTED)[^"\'\s\n\r]+["\']?'
)
RE_KV_TOKENS = re.compile(
    r'(?i)\b((?:token|access_token|refresh_token|auth_token|id_token|api_key|apikey)\s*[:=]\s*)["\']?(?!\[REDACTED)[^"\'\s\n\r]+["\']?'
)
RE_CURL_PASSWORDS = re.compile(r'(-u\s+[a-zA-Z0-9_-]+:)[^\s\n\r]+')

VALIDATION_CHECKS = [
    ("Personal path (/Users or /home)", re.compile(r'/(?:Users|home)/[a-zA-Z0-9_.-]+|[a-zA-Z]:\\Users\\[a-zA-Z0-9_.-]+')),
    ("Email address", re.compile(r'\b[A-Za-z0-9._%+-]+@(?!example\.com\b)[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b')),
    ("URL credentials", re.compile(r'https?://[^/\s:@]+:[^/\s@]+@')),
    ("Token pattern", re.compile(r'\b(?:ghp_[a-zA-Z0-9_]{10,}|ghs_[a-zA-Z0-9_]{10,}|glpat-[a-zA-Z0-9_-]{10,}|Bearer\s+[a-zA-Z0-9_\-\.]{20,}|ApiKey\s+[a-zA-Z0-9_\-+/=]{20,})', re.IGNORECASE)),
    ("Header token", re.compile(r'(?i)\b(?:Authorization|[A-Za-z0-9-]*(?:token|api-key|apikey))\s*:\s*(?!\[REDACTED)[a-zA-Z0-9_\-+/=\.]{12,}')),
    ("Key/value token", re.compile(r'(?i)\b(?:token|access_token|refresh_token|auth_token|id_token|api_key|apikey|authorization)\s*[:=]\s*["\']?(?!\[REDACTED)[a-zA-Z0-9_\-+/=\.]{12,}["\']?')),
    ("JWT token", re.compile(r'\beyJh[a-zA-Z0-9_\-]{10,}\.[a-zA-Z0-9_\-]{10,}\.[a-zA-Z0-9_\-]{10,}\b')),
    ("Cleartext password", re.compile(r'(?i)(?:"(?:password|pass|pwd|secret|secret_key|elastic_pass|admin_pass)"\s*:\s*"(?!\[REDACTED)[^"]+"|(?:password|secret_key|elastic_pass)\s*[:=]\s*["\']?(?!\[REDACTED)[a-zA-Z0-9!@#$%^&*()_+=-]{6,}["\']?|-u\s+[a-zA-Z0-9_-]+:(?!\[REDACTED)[^\s\n\r]+|minioadmin)')),
    ("Node IP address", re.compile(r'\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2[0-9]|3[0-1])\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3})\b')),
    ("Dashed node IP", re.compile(r'\b(?!127-0-0-1\b)(?:10|172-(?:1[6-9]|2[0-9]|3[0-1])|192-168)-\d{1,3}-\d{1,3}-\d{1,3}\b')),
]


def redact_text(content: str, root_path: str) -> str:
    # 1. Personal paths
    if root_path:
        content = content.replace(root_path, "$REPO_ROOT")
    content = re.sub(r'/(?:Users|home)/[a-zA-Z0-9_.-]+', '[REDACTED_PATH]', content)
    content = re.sub(r'[a-zA-Z]:\\Users\\[a-zA-Z0-9_.-]+', '[REDACTED_PATH]', content)

    # 2. Passwords and secrets
    content = RE_JSON_PASSWORDS.sub(r'\1"[REDACTED_PASSWORD]"', content)
    content = RE_JSON_TOKENS.sub(r'\1"[REDACTED_TOKEN]"', content)
    content = RE_KV_PASSWORDS.sub(r'\1"[REDACTED_PASSWORD]"', content)
    content = RE_KV_TOKENS.sub(r'\1"[REDACTED_TOKEN]"', content)
    content = RE_CURL_PASSWORDS.sub(r'\1[REDACTED_PASSWORD]', content)
    content = content.replace('minioadmin', '[REDACTED_PASSWORD]')

    # 3. Tokens
    for pat, repl in RE_TOKEN_PATTERNS:
        content = pat.sub(repl, content)

    # 4. URLs (strip inline user:pass@ credentials)
    content = RE_URL_CREDS.sub(r'\1', content)
    content = RE_URL_PARAMS.sub(r'\1[REDACTED_TOKEN]', content)

    # 5. Emails
    content = RE_EMAILS.sub('[REDACTED_EMAIL]', content)

    # 6. Node IPs
    content = RE_IP.sub('<NODE_IP>', content)
    content = RE_DASHED_IP.sub('<NODE_IP_DASHED>', content)

    return content


def validate_file(fpath: str) -> list[str]:
    errors = []
    try:
        with open(fpath, "r", encoding="utf-8", errors="ignore") as fh:
            lines = fh.read().splitlines()
    except Exception as e:
        return [f"{fpath}: Could not read file for validation: {e}"]

    for idx, line in enumerate(lines, 1):
        for desc, pattern in VALIDATION_CHECKS:
            m = pattern.search(line)
            if m:
                errors.append(f"{fpath}:{idx}: {desc} remains -> '{m.group(0)}'")
    return errors


def validate_directory(target_dir: str) -> list[str]:
    all_errors = []
    for root, _, files in os.walk(target_dir):
        for fname in files:
            fpath = os.path.join(root, fname)
            all_errors.extend(validate_file(fpath))
    return all_errors


def process_directory(source: str, destination: str, root_path: str) -> list[str]:
    os.makedirs(destination, exist_ok=True)

    for root, _, files in os.walk(source):
        rel_path = os.path.relpath(root, source)
        target_root = os.path.join(destination, rel_path)
        os.makedirs(target_root, exist_ok=True)

        for fname in files:
            src_file = os.path.join(root, fname)
            dst_file = os.path.join(target_root, fname)

            try:
                with open(src_file, "r", encoding="utf-8", errors="ignore") as fh:
                    content = fh.read()
                redacted = redact_text(content, root_path)
                with open(dst_file, "w", encoding="utf-8") as fh:
                    fh.write(redacted)
            except Exception:
                shutil.copy2(src_file, dst_file)

    return validate_directory(destination)


def run_self_check():
    test_dir = tempfile.mkdtemp(prefix="publish_sample_self_check_")
    try:
        f_src = os.path.join(test_dir, "runs", "run-fixture-01")
        f_dst = os.path.join(test_dir, "samples", "run-fixture-01")
        os.makedirs(f_src, exist_ok=True)

        files = {
            "run-meta.json": (
                '{\n'
                '  "run_id": "run-fixture-01",\n'
                '  "git_commit": "c032644297127e4faee337e63b6559385bfde45c",\n'
                '  "workspace_path": "/Users/operator/orca/workspaces/eck-gitops/docs/runs/run-fixture-01",\n'
                '  "operator_email": "operator@corp.invalid"\n'
                '}\n'
            ),
            "cluster-health.json": (
                '{\n'
                '  "status": "green",\n'
                '  "transport_address": "10.42.0.12:9300",\n'
                '  "k8s_gateway": "172.18.0.1",\n'
                '  "lan_ip": "192.168.1.100",\n'
                '  "loopback_ip": "127.0.0.1",\n'
                '  "version": "8.19.5"\n'
                '}\n'
            ),
            "cat-shards.txt": (
                'logs-000001 0 p STARTED 1200 5.2mb 10.42.0.5 es01-es-default-0\n'
                'orders-000001 0 r STARTED 800 3.1mb 10.42.1.8 es01-es-default-1\n'
            ),
            "argocd-app.json": (
                '{\n'
                '  "spec": {\n'
                '    "source": {\n'
                '      "repoURL": "https://oauth2:ghp_1234567890abcdefghijklmnopqrstuvwxyz@gitea.local:3000/ade/eck-gitops.git"\n'
                '    }\n'
                '  }\n'
                '}\n'
            ),
            "kubectl-events.txt": (
                'Normal Created pod/es01-es-default-0 Node node1 (172.18.0.2)\n'
                'Warning AuthFailure user:admin password=SuperSecretPassword123!\n'
                'Normal Webhook https://hooks.internal/notify?token=ghs_999999999999999999999999999999999999\n'
                'Normal ESClient curl -u elastic:AnotherEsPass https://es01.10-42-0-5.sslip.io\n'
                'Normal S3 minio endpoint access with minioadmin\n'
                'Normal JWT auth Bearer eyJh1234567890.eyJh1234567890.eyJh1234567890\n'
                'Normal ES API Authorization: ApiKey QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=\n'
                'Normal Hook X-Gitea-Token: gitea-webhook-secret-value\n'
                'Normal Refresh https://auth.example/token?refresh_token=refresh-secret-value-12345\n'
                'Normal LinuxPath /home/runner/work/eck-gitops/docs\n'
            ),
        }

        for name, data in files.items():
            with open(os.path.join(f_src, name), "w", encoding="utf-8") as fh:
                fh.write(data)

        # Run process_directory
        errors = process_directory(f_src, f_dst, repo_root)
        if errors:
            print("Self-check validation errors on redacted output:")
            for e in errors:
                print(f"  {e}")
            sys.exit(1)

        # Assert bad patterns absent
        prohibited = [
            "SuperSecretPassword123",
            "AnotherEsPass",
            "ghp_1234567890abcdefghijklmnopqrstuvwxyz",
            "ghs_999999999999999999999999999999999999",
            "operator@corp.invalid",
            "/Users/operator",
            "10.42.0.12",
            "10.42.0.5",
            "172.18.0.2",
            "192.168.1.100",
            "10-42-0-5",
            "minioadmin",
            "eyJh1234567890",
            "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo",
            "gitea-webhook-secret-value",
            "refresh-secret-value-12345",
        ]

        for root, _, fnames in os.walk(f_dst):
            for fn in fnames:
                with open(os.path.join(root, fn), "r", encoding="utf-8") as fh:
                    txt = fh.read()
                for bad in prohibited:
                    if bad in txt:
                        print(f"Self-check error: pattern '{bad}' leaked into {fn}")
                        sys.exit(1)

        # Assert allowed values preserved
        with open(os.path.join(f_dst, "cluster-health.json"), "r", encoding="utf-8") as fh:
            hlt = fh.read()
        if "127.0.0.1" not in hlt or "8.19.5" not in hlt:
            print("Self-check error: allowed values (127.0.0.1 or 8.19.5) altered")
            sys.exit(1)

        # Negative test: inject leak and ensure validator fails
        with open(os.path.join(f_dst, "leak.json"), "w", encoding="utf-8") as fh:
            fh.write('{"leak": "password: LeakedPassword123!"}\n')
        leak_errors = validate_directory(f_dst)
        if not leak_errors:
            print("Self-check error: validator did not flag leaked password!")
            sys.exit(1)

    finally:
        shutil.rmtree(test_dir, ignore_errors=True)


if mode == "self-check":
    run_self_check()
    sys.exit(0)
elif mode == "publish":
    errors = process_directory(src_dir, dst_dir, repo_root)
    if errors:
        print("\n".join(errors))
        sys.exit(1)
    sys.exit(0)
else:
    print(f"Unknown mode: {mode}")
    sys.exit(2)
PY
}

cmd="${1:-}"

if [[ "$cmd" == "--self-check" || "$cmd" == "self-check" ]]; then
  log "Running publish_sample self-check on synthetic fixture under /tmp..."
  run_publish_python "" "" "${REPO_ROOT}" "self-check"
  ok "Self-check passed: automated redaction and secret-leak validation verified."
  exit 0
fi

if [[ "$cmd" == "-h" || "$cmd" == "--help" ]]; then
  usage
  exit 0
fi

# Determine RUN_ID
RUN_ID=""
if [[ -n "$cmd" && "$cmd" != -* ]]; then
  RUN_ID="$cmd"
elif [[ -n "$_PUBLISH_RUN_ID" ]]; then
  RUN_ID="$_PUBLISH_RUN_ID"
elif [[ -n "${RUN_ID:-}" ]]; then
  : # already set in environment
fi

if [[ -z "$RUN_ID" ]]; then
  # Try picking latest run from docs/runs
  if [[ -d "${REPO_ROOT}/docs/runs" ]]; then
    latest_run="$(find "${REPO_ROOT}/docs/runs" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -r | head -1 | xargs -n1 basename 2>/dev/null || true)"
    if [[ -n "$latest_run" ]]; then
      log "No RUN_ID specified; using most recent run: ${latest_run}"
      RUN_ID="$latest_run"
    fi
  fi
fi

if [[ -z "$RUN_ID" ]]; then
  usage
  die "No RUN_ID specified and no runs found under docs/runs/"
fi

if [[ -d "$cmd" ]]; then
  SRC_DIR="$cmd"
  RUN_ID="$(basename "$cmd")"
else
  SRC_DIR="${REPO_ROOT}/docs/runs/${RUN_ID}"
fi
DEST_DIR="${2:-${REPO_ROOT}/docs/samples/${RUN_ID}}"

if [[ ! -d "$SRC_DIR" ]]; then
  die "Source evidence directory does not exist: ${SRC_DIR}"
fi

log "Publishing sample from ${SRC_DIR} to ${DEST_DIR} with redaction..."

# Run the redaction and validation pass
PYTHON_ERRORS="$(run_publish_python "${SRC_DIR}" "${DEST_DIR}" "${REPO_ROOT}" "publish")" || {
  rm -rf "${DEST_DIR}"
  echo -e "${RED}[FATAL] Secret or sensitive pattern detected in redacted output:${RESET}" >&2
  echo "${PYTHON_ERRORS}" >&2
  die "Validation failed: secret-looking pattern remains in sample output. Aborting."
}

ok "Sample successfully published and verified clean: ${DEST_DIR}"
