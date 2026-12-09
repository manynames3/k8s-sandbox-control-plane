# STATE — k8s-sandbox-control-plane

Updated 2026-12-09. Where the project stands, in one page. The full history is in [PROGRESS.md](PROGRESS.md).

## Done (verified in CI on GitHub-hosted runners, see the badge)
- **Cluster:** `make up` creates kind (1 control plane + 2 workers) with Calico, so NetworkPolicy is really enforced. CI proves this with positive controls before anything else runs.
- **Control plane:** FastAPI `POST /v1/runs` creates one Job per run in the `sandboxes` namespace. `GET /v1/runs/{id}` returns status, output and exit code. Postgres is the queue, and a reconciling dispatcher runs the Jobs.
- **Isolation per run:**
  - Non-root, read-only root filesystem, all capabilities dropped, seccomp `RuntimeDefault`.
  - No service-account token; CPU, memory, ephemeral-storage and PID limits; `activeDeadlineSeconds`.
  - Default-deny network (DNS included) and Pod Security `restricted`, plus a ValidatingAdmissionPolicy.
- **Cleanup:**
  - Layers: `ttlSecondsAfterFinished`, dispatcher deletion after the result is stored, a reconcile loop, and a sweeper.
  - Tests assert that no Job, Pod, ConfigMap or Secret is left per run, and no Secrets at all in `sandboxes`.
- **Attack suite (17 tests):** fork bomb, memory hog, disk fill, outbound network, cloud metadata, service-account token, root-filesystem write, privilege escalation, past-the-deadline, cross-run snooping, output flood and direct `kubectl` admission bypasses. Chaos tests cover killing the dispatcher and interrupting the database.
- **CI (`ci.yml`):**
  - kind cluster, the recorded demo (one run end to end, one blocked escape, one deadline kill, cleanup), then e2e, attack and chaos.
  - Checkov on the Terraform, the Helm chart and the exact sandbox Job the dispatcher creates; trivy, kubeconform, gitleaks, tflint, ruff, mypy and 127 unit tests.
- **README:** a landing page with the pitch, the CI-recorded demo GIF, a three-command quickstart, an architecture diagram, an attack-to-control table and a threat model listing what is not defended.

## Not done
- **EKS has never run.** Only the bootstrap exists in AWS: a state bucket, the CI role and a $25 budget, costing cents per month. The cluster Terraform passes validate, Checkov and a read-only plan (48 resources, 2026-11-17), but has never been applied.
- **No gVisor/Kata.** Sandboxes share the node kernel. This is the biggest residual risk, and the threat model says so.
- **Measurements are from a laptop kind cluster only.** Cold start with a registry pull has not been measured.
- **The dispatcher's liveness probe** proves the process is up, not that its loop is progressing.
- **No browser-automation tests for the web UI.**
- **The Cloudflare replay site** has never been deployed.

## Next three steps toward EKS (each needs the owner)
1. **Pre-flight, no cost:**
   - Confirm in the AWS Billing console that the remaining credit covers EKS and EC2.
   - Re-run `TF_STATE_BUCKET=<bucket> make aws-plan` on current `main`.
   - Confirm the pinned Kubernetes version is still in EKS standard support. Extended support costs 6x; CI's `check-eks-version` guards this.
2. **One approved session, about $0.50 estimated for 2 hours:**
   - Actions → `eks-session` → type `CREATE EKS SESSION` → approve.
   - It proves NetworkPolicy via the VPC CNI, runs e2e, attack (including the IMDS test) and chaos against Neon through its pooler, benchmarks real nodes, then destroys everything and checks for orphans.
3. **Record and harden:**
   - Commit the EKS results file and the real cost from Cost Explorer to `docs/COST.md`.
   - Update the README results table.
   - Then try the gVisor `RuntimeClass` on the sandbox node group (`deploy/eks/gvisor.sh`), and rerun the attack suite under it.
