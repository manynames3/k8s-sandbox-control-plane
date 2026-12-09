# k8s-sandbox-control-plane

[![ci](https://github.com/manynames3/k8s-sandbox-control-plane/actions/workflows/ci.yml/badge.svg)](https://github.com/manynames3/k8s-sandbox-control-plane/actions/workflows/ci.yml)

**Submit untrusted code over an API; it runs in a locked-down, single-use Kubernetes Job, and CI attacks the sandbox on every push to prove it stays contained.**

A self-hostable reference implementation of the isolation and cleanup layers that hosted sandbox providers (E2B, Modal and others) hide. It is not a replacement for them. It is an independent portfolio project, and every claim below links to a test, a CI run or a results file.

![Demo: a normal run, a blocked escape attempt, a runaway loop killed at its deadline, nothing left behind](docs/demo.gif)

*Recorded by CI against a fresh kind cluster ([`scripts/demo.sh`](scripts/demo.sh), raw recording [`docs/demo.cast`](docs/demo.cast)). The run is real; nothing in it is typed by hand.*

## Quickstart (three commands)

Needs Docker, `kind`, `kubectl`, `helm`, `jq` and [`uv`](https://docs.astral.sh/uv/). The first `make up` takes about 5 minutes.

```bash
make up       # kind cluster (1 control plane + 2 workers) + Calico + the chart + locally built images
make demo     # the run in the recording above, against your cluster
make attack   # the hostile-code suite (17 tests)
```

`make down` deletes the cluster and checks nothing is left. `make test e2e chaos` runs the other suites. The API is never exposed: it is reached only through `kubectl port-forward`.

## Architecture

```mermaid
flowchart LR
  subgraph clients["clients (localhost only)"]
    CURL["REST / MCP / web UI"]
  end
  subgraph sys["namespace ksc-system (trusted)"]
    API["API (FastAPI)<br/>POST /v1/runs · GET /v1/runs/{id}"]
    DISP["dispatcher<br/>claim · observe · reconcile · sweep"]
    PG[("Postgres<br/>runs table = queue")]
  end
  subgraph sbx["namespace sandboxes (untrusted)<br/>PSA restricted · admission policy · default-deny network"]
    J1["Job run-&lt;id&gt;"]
    J2["Job run-&lt;id&gt;"]
  end
  CURL --> API
  API <--> PG
  DISP <--> PG
  DISP -- "create Job + ConfigMap, read logs, delete<br/>(namespaced Role, no secrets)" --> sbx
  sbx -. "no network, no token, no credentials" .-x sys
```

1. `POST /v1/runs` stores the run as a queued row (Postgres is the queue; workers claim with `SKIP LOCKED`).
2. The dispatcher creates one Job per run from a fixed template. User code goes in as a read-only ConfigMap, and nothing the user sends can change the pod spec.
3. The dispatcher reads the exit code from the container status and output from the log API. **The sandbox never talks back to the platform.**
4. `GET /v1/runs/{id}` returns the status, exit code, stdout and stderr. The Job and ConfigMap are deleted, with three backstops behind that (below).

## Each attack, and the control that stops it

Every row is an automated test that submits real hostile code through the public API and then checks both the result and the cluster (`make attack`, run in CI on every push). Where a denial could come from a broken probe, a positive control proves the probe works.

| Attack | Control that stops it | Test |
|---|---|---|
| Fork bomb | PID limit (kubelet `podPidsLimit`); CPU limit protects neighbours | [`fork bomb`](tests/attack/test_attacks.py#L173), [`PID cap`](tests/attack/test_attacks.py#L152) |
| Memory hog | Memory limit (requests = limits) → `oom_killed` | [`memory`](tests/attack/test_attacks.py#L146) |
| Disk fill | `/tmp` is a size-limited `emptyDir`, with an `ephemeral-storage` limit → evicted and reported | [`disk fill`](tests/attack/test_attacks.py#L127) |
| Outbound network (internet, DNS, Kubernetes API, other pods) | Default-deny NetworkPolicy for ingress and egress, enforced by Calico | [`network`](tests/attack/test_attacks.py#L56) |
| Cloud metadata endpoint `169.254.169.254` | The same default-deny egress; on EKS, also IMDSv2 with hop limit 1 | [`network`](tests/attack/test_attacks.py#L56), [`EKS-only`](tests/attack/test_eks_only.py#L56) |
| Read the service-account token | `automountServiceAccountToken: false`, a service account with zero RBAC, and an admission policy that rejects pods with a token | [`token`](tests/attack/test_attacks.py#L93) |
| Write to the root filesystem | `readOnlyRootFilesystem: true` (errno 30) | [`rootfs`](tests/attack/test_attacks.py#L111) |
| Privilege escalation (`setuid(0)`, `mount`, `chroot`, raw sockets) | Non-root UID 10001, `allowPrivilegeEscalation: false`, all capabilities dropped, seccomp `RuntimeDefault` | [`privilege`](tests/attack/test_attacks.py#L281) |
| Run past the deadline | Wrapper kills at the timeout (exit 124), then Job `activeDeadlineSeconds`, then the sweeper | [`deadline`](tests/attack/test_attacks.py#L198) |
| Read another run's code or files | One pod per run, ConfigMap mounted only into its own Job | [`cross-run`](tests/attack/test_attacks.py#L241) |
| Flood the output | Output capped at 1 MiB per stream, with a truncation flag | [`output flood`](tests/attack/test_attacks.py#L210) |
| Apply a privileged or hostPath pod directly with `kubectl` | Pod Security `restricted` plus a ValidatingAdmissionPolicy on the namespace | [`privileged`](tests/attack/test_attacks.py#L335), [`hostPath`](tests/attack/test_attacks.py#L341), [`policy`](tests/attack/test_attacks.py#L353) |
| Kill the dispatcher with 10 runs in flight | Reconcile loop: each run gets one terminal state, none runs twice, nothing is left | [`chaos`](tests/chaos/test_chaos.py#L102) |

**Cleanup:** each Job has `ttlSecondsAfterFinished` and is also deleted by the dispatcher once its result is stored. Behind that, a reconcile loop removes objects whose run is gone, and a sweeper deletes anything older than its deadline plus 5 minutes. After every test, a helper asserts that no Job, Pod, ConfigMap or Secret is left for the run, and that the sandbox namespace holds no Secrets at all.

## Threat model

**Attacker:** arbitrary code running inside one sandbox. **Assets:** the cluster, the platform's database and credentials, other runs, and the network beyond the cluster.

**Defended:** everything in the table above, enforced by the cluster rather than by the dispatcher, so a dispatcher bug cannot loosen it.

**Not defended. Know these before you trust it:**
- **Kernel and container-runtime exploits.** Sandboxes share the node's kernel (runc). A kernel escape is a full escape. gVisor or Kata (`RuntimeClass`) would close most of this; it is wired but untested.
- **Side channels** (CPU caches, timing) between runs on the same node.
- **A compromised dispatcher or API.** They are trusted, and the dispatcher can create pods in `sandboxes` (the admission policy still restricts what those pods may be).
- **Multi-tenant abuse.** There is one database, shared nodes and no fairness between tenants. Per-key limits exist, but a key can still fill its share of the queue.
- **Exposing the API to the internet.** It executes arbitrary code by design. It is reached only via port-forward.

Details, residual risks and the independent review's findings: [docs/THREAT_MODEL.md](docs/THREAT_MODEL.md).

## What CI proves on every push

[`ci.yml`](.github/workflows/ci.yml) runs these jobs on a GitHub-hosted runner:
- **Cluster tests:** creates a kind cluster with Calico; verifies Pod Security, quota, RBAC and **that NetworkPolicy is really enforced** (with positive controls); runs the recorded demo; then the end-to-end, attack and chaos suites.
- **Static checks:** **Checkov** on the Terraform, the Helm chart **and the exact sandbox Job the dispatcher creates** ([`render_sandbox_job.py`](scripts/render_sandbox_job.py)); every skip is justified inline. Also trivy, kubeconform, gitleaks over the full history, tflint, and cost-trap guards.
- **Unit and web:** ruff, mypy, unit tests, and the web UI's typecheck, tests and build.

## Measured results

Generated from the committed results files by `bench/render_table.py`; nothing in this block is typed by hand.

<!-- BENCH:START -->
**kind-on-mac**, measured 2026-11-16 at `96b686a`. Kubernetes v1.36.4, containerd://2.3.4, 2 workers, concurrency cap 4, VM 4 CPU / 8 GiB, Prometheus/Grafana running alongside. Workload: python3.12: sum of squares over 1.5M integers (~0.2 s CPU), 500m CPU / 512Mi limits. Source: [`bench/results/2026-11-16-kind-on-mac.json`](bench/results/2026-11-16-kind-on-mac.json).

| client concurrency | runs | succeeded | queue wait p50 / p95 / p99 (s) | schedule p50 / p95 / p99 (s) | end-to-end p50 / p95 / p99 (s) | throughput (runs/s) |
|---|---|---|---|---|---|---|
| 5 | 200 | 200 | 1.20 / 2.30 / 2.76 | 0.09 / 0.62 / 0.78 | 4.28 / 5.46 / 5.85 | 1.105 |
| 20 | 200 | 200 | 13.03 / 15.03 / 15.56 | 0.28 / 0.79 / 0.89 | 16.00 / 18.34 / 18.81 | 1.187 |

Cold start (image pulled versus pre-pulled): not measured here. kind loads images into nodes; pulled-versus-pre-pulled needs a registry (EKS session)

SLO sample from this benchmark: 400 of 400 runs finished without `infra_error` (100.00%).
<!-- BENCH:END -->

## AWS / EKS: needs the owner's explicit approval

[`infra/eks`](infra/eks) holds the Terraform for an ephemeral EKS cluster: public subnets with no NAT, managed node groups, VPC CNI network policy and IMDSv2. **It has never been applied.** Creating it is a manual workflow run that needs the owner's approval in a protected GitHub environment. Destroy runs in an `always()` step, and an hourly reaper is the backstop. What exists in AWS today is only the bootstrap: a Terraform state bucket, a CI role trusted by this repo, and a $25 budget with alerts. It costs cents per month. See [docs/AWS.md](docs/AWS.md) and [docs/COST.md](docs/COST.md).

## More

- **Beyond the core:** batch submissions, server-sent event log streaming, a Node.js runtime, an [MCP server for AI agents](docs/agent-transcript.md), a web UI, KEDA autoscaling of the dispatcher, Prometheus metrics with alerts and a [runbook](docs/RUNBOOK.md).
- **Design decisions:** [13 ADRs](docs/adr), including [why Postgres is the queue](docs/adr/0001-postgres-as-queue.md) and [why not `kubernetes-sigs/agent-sandbox`](docs/adr/0013-why-not-agent-sandbox.md) (it manages long-lived, stateful sandboxes; this runs one-shot jobs).
- **History:** [STATE.md](STATE.md) (where it stands) and [PROGRESS.md](PROGRESS.md) (every phase, with what was verified and how).

**Known limitations:**
- Shared kernel, as above.
- Measured on a laptop kind cluster only.
- Observation polls every 0.5 s instead of using a watch.
- No browser-automation tests for the UI.
- The dispatcher's liveness probe proves the process is up, not that its loop is progressing.

**Status:** independent portfolio project with fictional demo data. Not production-ready, not enterprise-tested, and no claims of uptime, customers or scale.
