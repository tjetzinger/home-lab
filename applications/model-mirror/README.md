# Model Mirror — Offline Copy of Hugging Face Models

A weekly CronJob that copies Hugging Face model repos to the Synology: a few pinned ones, plus a
rotation of huihui-ai's newest small models. A model then
survives a dead GPU-worker disk, a deleted upstream repo, or no internet. The model card text
(`README.md`) comes along with the weights. The huihui-ai model card pages are also searchable
in Zimi (zimit crawl, ADR-023).

| Item | Value |
|---|---|
| Tool | `HfApi` + `snapshot_download(local_dir=...)` (`huggingface_hub` 2.7.0, pip-installed at run time) |
| Image | `python:3.13-slim` |
| Namespace | `ml` |
| Node | `k3s-nas-worker` (pinned; tolerates `workload-type=lightweight:NoSchedule`) |
| Schedule | Sundays 04:00 Europe/Berlin |
| Data | PVC `model-mirror`, 150Gi (label only, not enforced), `nfs-client` (Synology), one folder per repo: `/models/<owner>/<repo>` |

## Mirrored models

**Pinned** (`PINNED`, always kept):

| Repo | Size | Why |
|---|---|---|
| `nicklas373/Huihui-gemma-4-12B-it-abliterated-AWQ` | 8.3GB | Served by vLLM in `gpu-mode gemma` (ADR-022) |
| `nemozxy123/Huihui-Qwen3.5-9B-abliterated-AWQ-4bit` | 8.9GB | Candidate for a second uncensored mode. Unvetted uploader: the repo also ships a `.py` quantisation script, which is stored, never run |

**Rotation** (`ROTATE_AUTHOR=huihui-ai`, `ROTATE_COUNT=4`, `ROTATE_MAX_GB=25`): every run picks
huihui-ai's 4 newest repos that are not GGUF, not gated and at most 25GB. A repo that drops out of
that set is deleted from `/models/huihui-ai/`. As of 2026-12-11:

| Repo | Size | Created |
|---|---|---|
| `huihui-ai/Huihui-Inkling-2-Mini-abliterated` | 20.2GB | 2026-12-01 |
| `huihui-ai/Huihui-NeoHorse-1-4B-abliterated` | 9.3GB | 2026-09-18 |
| `huihui-ai/Huihui-MiniCPM5-2B-abliterated` | 5.0GB | 2026-09-13 |
| `huihui-ai/Huihui-Spark-X2.5-4B-abliterated` | 8.2GB | 2026-09-11 |

Why the filters: huihui-ai's GGUF repos hold every quantisation level (22GB to 1.5TB each), and
its newest full-size repos run 55-360GB. "Newest N repos, whole" would have needed ~1TB for N=2
with 787GB free on the NAS. The rotated models are full precision (BF16) and unvetted: whatever
huihui-ai publishes lands here automatically. Only the 2-4B ones are likely to fit the 12GB GPU
unquantised (not tested).

Pruning is skipped when the listing or any download failed, so a bad run never leaves fewer
complete models than before.

To pin a model: append `owner/repo` to `PINNED` in `cronjob.yaml`, apply, then run it now.

## Operate

```bash
kubectl apply -f applications/model-mirror/pvc.yaml
kubectl apply -f applications/model-mirror/cronjob.yaml

# run now instead of waiting for Sunday
kubectl delete job model-mirror-manual -n ml --ignore-not-found
kubectl create job model-mirror-manual --from=cronjob/model-mirror -n ml
kubectl logs -n ml job/model-mirror-manual -f
```

A re-run downloads only files that changed upstream (an unchanged mirror takes ~20s):
`local_dir` keeps per-file metadata in
`<repo>/.cache/huggingface/`. One failed repo does not stop the others; the Job exits non-zero at
the end and names it.

## Not done yet

vLLM still loads its models from the GPU worker's own disk (`/var/lib/vllm/huggingface`), not
from this mirror. The mirror is a backup and an offline source, not the serving path.
