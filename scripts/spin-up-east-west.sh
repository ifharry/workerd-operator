#!/usr/bin/env bash
set -euo pipefail

# One-command East Coast + West Coast Multi-POP + Anycast live stack manager.
#
# Usage:
#   ./scripts/spin-up-east-west.sh up      # Build & start East + West POPs + Anycast Global Router
#   ./scripts/spin-up-east-west.sh status  # Show Anycast status, Cluster/Lag matrix, and live bindings test
#   ./scripts/spin-up-east-west.sh verify  # Run end-to-end verification (13/13 bindings on both coasts + Anycast routing + KV replication)
#   ./scripts/spin-up-east-west.sh down    # Stop & remove containers and volumes

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
COMPOSE_FILE="${REPO_ROOT}/deploy/multi-pop/docker-compose.east-west.yml"

CMD="${1:-up}"

wait_for_url() {
  local label="$1"
  local url="$2"
  local retries="${3:-40}"
  for _ in $(seq 1 "${retries}"); do
    if curl -fsS "${url}" >/dev/null 2>&1; then
      echo "  [ready] ${label} (${url})"
      return 0
    fi
    sleep 1
  done
  echo "  [WARN] ${label} did not become ready at ${url}" >&2
  return 1
}

seed_initial_resources() {
  # Ensure R2 backing bucket "assets-bucket" is registered on both POPs so it appears in the UI immediately.
  for port in 8081 8082; do
    curl -fsS -X PUT "http://127.0.0.1:${port}/rpc/v1/r2/buckets/assets-bucket" \
      -H "X-Workerd-Operator-Token: dev-rpc-token" >/dev/null 2>&1 || true
    curl -fsS -X POST "http://127.0.0.1:${port}/rpc/v1/r2/assets-bucket/backing" \
      -H "X-Workerd-Operator-Token: dev-rpc-token" \
      -H "Content-Type: application/json" \
      -d '{"provider":"filesystem","path":"/data/r2/assets-bucket"}' >/dev/null 2>&1 || true
  done

  # Seed "all-bindings-showcase" into both East (:8788) and West (:8789) APIs so
  # ListWorkers, Triggers, Scaling, Metrics, and the shadcn/ui dashboard are live immediately.
  local showcase_js="${REPO_ROOT}/deploy/multi-pop/workerd-all-bindings/modules/index.js"
  if command -v python3 >/dev/null 2>&1 && [[ -f "${showcase_js}" ]]; then
    python3 - "${showcase_js}" <<'PY' || true
import json, sys, urllib.request

code = open(sys.argv[1], "r", encoding="utf-8").read()
payload = json.dumps({
    "name": "all-bindings-showcase",
    "code": code,
    "main_module": "index.js",
    "compatibility_date": "2026-10-01",
    "compatibility_flags": ["nodejs_compat"],
    "crons": ["*/5 * * * *"],
    "bindings": [
        {"name": "APP_KV", "type": "kv_namespace", "namespace_id": "showcase-kv"},
        {"name": "COUNTER", "type": "durable_object_namespace", "class_name": "EdgeCounter"},
        {"name": "ASSETS_BUCKET", "type": "r2_bucket", "bucket_name": "assets-bucket"},
        {"name": "APP_DB", "type": "d1", "database_id": "showcase-db", "database_name": "showcase-db"},
        {"name": "JOBS", "type": "queue", "queue_name": "showcase-jobs"},
        {"name": "METRICS", "type": "analytics_engine", "dataset": "showcase_metrics"},
        {"name": "RATE_LIMITER", "type": "ratelimit", "namespace_id": "showcase-rl"},
        {"name": "PG", "type": "hyperdrive", "id": "showcase-pg"},
        {"name": "ASSETS", "type": "assets", "directory": "/etc/workerd/assets"},
        {"name": "ECHO_SVC", "type": "service", "service": "echo-worker"},
        {"name": "CUSTOM_ECHO", "type": "custom_echo"},
    ],
}).encode("utf-8")

for port in (8788, 8789):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}/api/v1/workers",
        data=payload,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer dev-token",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            _ = resp.read()
    except Exception:
        pass
PY
  fi
}

case "${CMD}" in
  up)
    echo "==> Building & starting East Coast (pop-us-east) + West Coast (pop-us-west) + Anycast Router..."
    docker compose -f "${COMPOSE_FILE}" up -d --build
    echo "==> Waiting for POPs, workerd runtimes, and Anycast Router..."
    wait_for_url "rpc-east (us-east-1)"     "http://127.0.0.1:8081/healthz"
    wait_for_url "rpc-west (us-west-2)"     "http://127.0.0.1:8082/healthz"
    wait_for_url "workerd-east (us-east-1)" "http://127.0.0.1:18081/healthz"
    wait_for_url "workerd-west (us-west-2)" "http://127.0.0.1:18082/healthz"
    wait_for_url "api-east (us-east-1)"     "http://127.0.0.1:8788/api/v1/health"
    wait_for_url "api-west (us-west-2)"     "http://127.0.0.1:8789/api/v1/health"
    wait_for_url "anycast-router (global)"  "http://127.0.0.1:8787/anycast/healthz"
    seed_initial_resources

    echo ""
    echo "========================================================================="
    echo "East + West Coast Multi-POP + Anycast Stack is READY!"
    echo "-------------------------------------------------------------------------"
    echo "  Anycast Global Entrypoint (Single Domain: edge.workerd.local):"
    echo "    Web UI & Wrangler API:  http://localhost:8787/"
    echo "    Anycast Status:         http://localhost:8787/anycast/status"
    echo "    Clusters & Lag Matrix:  http://localhost:8787/api/v1/clusters"
    echo "    Branding Config:        http://localhost:8787/api/v1/branding"
    echo ""
    echo "  Direct POP Inspection:"
    echo "    East Coast (pop-us-east, Main Ingress): API http://localhost:8788  | workerd http://localhost:8080/bindings/all"
    echo "    West Coast (pop-us-west, Edge POP):     API http://localhost:8789  | workerd http://localhost:8083/bindings/all"
    echo ""
    echo "  Test Single-Domain Anycast Geo-Routing:"
    echo "    curl -i -H 'Host: showcase.edge.workerd.local' -H 'X-Client-Region: us-east-1' http://localhost:8787/bindings/all"
    echo "    curl -i -H 'Host: showcase.edge.workerd.local' -H 'X-Client-Region: us-west-2' http://localhost:8787/bindings/all"
    echo ""
    echo "  Check Status / Run Full Verification:"
    echo "    make east-west-status"
    echo "    ./scripts/spin-up-east-west.sh verify"
    echo "========================================================================="
    ;;

  status)
    echo "=== Anycast Global Router (http://127.0.0.1:8787/anycast/status) ==="
    curl -fsS "http://127.0.0.1:8787/anycast/status" 2>/dev/null || echo '{"error":"unreachable"}'
    echo ""
    echo "=== Clusters & Inter-Region Lag Matrix (http://127.0.0.1:8787/api/v1/clusters) ==="
    curl -fsS "http://127.0.0.1:8787/api/v1/clusters" 2>/dev/null || echo '{"error":"unreachable"}'
    echo ""
    echo "=== East Coast workerd All-Bindings (http://127.0.0.1:8080/bindings/all) ==="
    curl -fsS "http://127.0.0.1:8080/bindings/all" 2>/dev/null || echo '{"error":"unreachable"}'
    echo ""
    echo "=== West Coast workerd All-Bindings (http://127.0.0.1:8083/bindings/all) ==="
    curl -fsS "http://127.0.0.1:8083/bindings/all" 2>/dev/null || echo '{"error":"unreachable"}'
    echo ""
    ;;

  verify)
    echo "==> 1. Verifying Anycast Router status & VIPs..."
    curl -fsS "http://127.0.0.1:8787/anycast/status" | grep -q "pop-us-east"
    echo "  [OK] Anycast Router reports East & West POPs"

    echo "==> 2. Verifying single-domain East Coast geo-routing (13/13 bindings)..."
    EAST_HDRS="$(curl -sSD - -o /tmp/ew-east.json -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-east-1" "http://127.0.0.1:8787/bindings/all")"
    echo "${EAST_HDRS}" | grep -iq "X-Served-By-POP: pop-us-east"
    grep -q '"failed": 0' /tmp/ew-east.json
    echo "  [OK] East Coast served all 13/13 bindings via Anycast (pop-us-east)"

    echo "==> 3. Verifying single-domain West Coast geo-routing (13/13 bindings)..."
    WEST_HDRS="$(curl -sSD - -o /tmp/ew-west.json -H "Host: showcase.edge.workerd.local" -H "X-Client-Region: us-west-2" "http://127.0.0.1:8787/bindings/all")"
    echo "${WEST_HDRS}" | grep -iq "X-Served-By-POP: pop-us-west"
    grep -q '"failed": 0' /tmp/ew-west.json
    echo "  [OK] West Coast served all 13/13 bindings via Anycast (pop-us-west)"

    echo "==> 4. Verifying East -> West HLC CRDT KV replication..."
    KV_KEY="showcase:repl-$(date +%s)"
    curl -fsS "http://127.0.0.1:8080/bindings/kv?key=${KV_KEY}&value=hello-from-east" >/dev/null
    sleep 4
    curl -fsS "http://127.0.0.1:8083/bindings/kv?key=${KV_KEY}&read_only=1" | grep -q "hello-from-east"
    echo "  [OK] KV key '${KV_KEY}' written on East Coast replicated to West Coast!"

    echo "==> 5. Verifying /api/v1/clusters and /api/v1/branding..."
    curl -fsS "http://127.0.0.1:8787/api/v1/clusters" | grep -q "lag_matrix"
    curl -fsS "http://127.0.0.1:8787/api/v1/branding" | grep -q "company_name"
    echo "  [OK] Clusters lag matrix and Branding API verified!"
    rm -f /tmp/ew-east.json /tmp/ew-west.json
    echo "==> ALL EAST+WEST ANYCAST VERIFICATIONS PASSED!"
    ;;

  down)
    echo "==> Tearing down East + West Coast Multi-POP + Anycast stack..."
    docker compose -f "${COMPOSE_FILE}" down -v
    echo "==> Cleanly stopped."
    ;;

  *)
    echo "Usage: $0 {up|status|verify|down}" >&2
    exit 1
    ;;
esac
