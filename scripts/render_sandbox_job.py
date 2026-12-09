"""Print the exact Job + ConfigMap the dispatcher creates for one run, so static scanners (Checkov) see the
untrusted workload, not only the chart. Usage: uv run python scripts/render_sandbox_job.py > sandbox-job.yaml"""
import json
import sys

from dispatcher.podspec import SandboxSettings, build_configmap, build_job

RID = "00000000-0000-0000-0000-000000000000"
job = build_job(RID, "python3.12", 30, SandboxSettings())
cm = build_configmap(RID, "print('hello')", None, "sandboxes", "uid", "python3.12")
# JSON is valid YAML; one document per line keeps it dependency-free
sys.stdout.write("---\n".join(json.dumps(o) + "\n" for o in (job, cm)))
