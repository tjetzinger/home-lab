# Model Mirror — Offline Copy of Hugging Face Models

A weekly CronJob that copies chosen Hugging Face model repos to the Synology. A model then
survives a dead GPU-worker disk, a deleted upstream repo, or no internet. The model card text
(`README.md`) comes along with the weights. The huihui-ai model card pages are also searchable
in Zimi (zimit crawl, ADR-023).

| Item | Value |
|---|---|
| Tool | `hf download --local-dir` (`huggingface_hub` 2.7.0, pip-installed at run time) |
| Image | `python:3.13-slim` |
| Namespace | `ml` |
| Node | `k3s-nas-worker` (pinned; tolerates `workload-type=lightweight:NoSchedule`) |
| Schedule | Sundays 04:00 Europe/Berlin |
| Data | PVC `model-mirror`, 100Gi, `nfs-client` (Synology), one folder per repo: `/models/<owner>/<repo>` |

## Mirrored models

| Repo | Size | Why |
|---|---|---|
| `nicklas373/Huihui-gemma-4-12B-it-abliterated-AWQ` | 8.3GB | Served by vLLM in `gpu-mode gemma` (ADR-022) |
| `nemozxy123/Huihui-Qwen3.5-9B-abliterated-AWQ-4bit` | 8.9GB | Candidate for a second uncensored mode. Unvetted uploader: the repo also ships a `.py` quantisation script, which is stored, never run |

To add one: append `owner/repo` to `MODELS` in `cronjob.yaml`, apply, then run it now.

## Operate

```bash
kubectl apply -f applications/model-mirror/pvc.yaml
kubectl apply -f applications/model-mirror/cronjob.yaml

# run now instead of waiting for Sunday
kubectl delete job model-mirror-manual -n ml --ignore-not-found
kubectl create job model-mirror-manual --from=cronjob/model-mirror -n ml
kubectl logs -n ml job/model-mirror-manual -f
```

A re-run downloads only files that changed upstream: `--local-dir` keeps per-file metadata in
`<repo>/.cache/huggingface/`. One failed repo does not stop the others; the Job exits non-zero at
the end and names it.

## Not done yet

vLLM still loads its models from the GPU worker's own disk (`/var/lib/vllm/huggingface`), not
from this mirror. The mirror is a backup and an offline source, not the serving path.
