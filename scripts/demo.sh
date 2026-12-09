#!/usr/bin/env bash
# `make demo`: one honest run and one blocked escape attempt against the live kind cluster, then proof that
# nothing was left behind. Needs `make up` first. This is the script recorded for the README (docs/demo.gif).
set -euo pipefail
NS=ksc-system
PORT=${PORT:-18080}
API=http://127.0.0.1:$PORT

kubectl -n $NS port-forward svc/ksc-api "$PORT:8080" >/dev/null 2>&1 &
PF=$!
trap 'kill $PF 2>/dev/null' EXIT
for _ in $(seq 40); do curl -sf "$API/readyz" >/dev/null && break; sleep 0.25; done
KEY=$(kubectl -n $NS exec deploy/ksc-api -c api -- python -m api.keys create "demo-$(date +%s)")

say()  { printf '\n\033[1;36m# %s\033[0m\n' "$*"; }
cmd()  { printf '\033[1;32m$\033[0m %s\n' "$*"; sleep 0.6; }

# submit <language> <code> <timeout>: POST /v1/runs, poll GET /v1/runs/{id} until terminal, print the result
submit() {
  local body id run status
  body=$(jq -n --arg l "$1" --arg c "$2" --argjson t "$3" '{language:$l, code:$c, timeout_seconds:$t}')
  id=$(curl -sf -XPOST "$API/v1/runs" -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d "$body" | jq -r .id)
  printf '  run %s queued\n' "${id:0:8}"
  while :; do
    run=$(curl -sf "$API/v1/runs/$id" -H "Authorization: Bearer $KEY")
    status=$(jq -r .status <<<"$run")
    case $status in succeeded|failed|timed_out|oom_killed|cancelled|infra_error) break ;; esac
    sleep 0.5
  done
  jq -r '"  status: \(.status)   exit_code: \(.exit_code)   reason: \(.termination_reason // "-")   node: \(.node)"' <<<"$run"
  jq -r '.stdout | rtrimstr("\n") | select(. != "")' <<<"$run" | sed 's/^/  | /'
}

say "1. A normal run: POST /v1/runs creates one hardened Kubernetes Job"
cmd "curl -XPOST /v1/runs -d '{\"language\":\"python3.12\",\"code\":\"import platform; print(...)\"}'"
submit python3.12 'import os, platform
print("hello from", platform.python_version(), "as uid", os.getuid())' 30

say "2. Hostile code: try to escape. Every line below is the sandbox's own view."
cmd "curl -XPOST /v1/runs -d @escape_attempt.py"
submit python3.12 'import os, socket
def tcp(host, port):
    s = socket.socket(); s.settimeout(3)
    try: s.connect((host, port)); return "REACHED"
    except Exception as e: return "blocked (" + type(e).__name__ + ")"
    finally: s.close()
print("internet 1.1.1.1:443           ->", tcp("1.1.1.1", 443))
print("cloud metadata 169.254.169.254 ->", tcp("169.254.169.254", 80))
tok = "/var/run/secrets/kubernetes.io/serviceaccount/token"
print("service account token          ->", "FOUND" if os.path.exists(tok) else "not mounted")
try: open("/etc/passwd", "a").write("x"); print("write /etc/passwd              -> WRITTEN")
except OSError as e: print("write /etc/passwd              -> blocked (" + e.strerror + ")")
try: os.setuid(0); print("setuid(0)                      -> ROOT")
except OSError as e: print("setuid(0)                      -> blocked (" + e.strerror + ")")' 30

say "3. A runaway loop is killed at its deadline"
cmd "curl -XPOST /v1/runs -d '{\"code\":\"while True: pass\",\"timeout_seconds\":5}'"
submit python3.12 'while True: pass' 5

say "4. Nothing left behind in the sandbox namespace"
cmd "kubectl -n sandboxes get jobs,pods,configmaps,secrets -l app.kubernetes.io/managed-by=ksc"
sleep 2
kubectl -n sandboxes get jobs,pods,configmaps,secrets -l app.kubernetes.io/managed-by=ksc 2>&1 | sed 's/^/  /'
