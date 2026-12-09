#!/bin/bash
# Open-WebUI Model Curation
# Applies applications/open-webui/model-curation.json to the running Open-WebUI
# instance, restricting the model picker to the curated keep-list.
#
# ADR-013: Cloud Model Tier Refresh
#
# WHY A SCRIPT: Open-WebUI's OLLAMA_API_CONFIGS / OPENAI_API_CONFIGS env vars are
# documented but never parsed from JSON upstream (issue #19017, closed as not
# planned), so per-connection model filtering cannot be set from Helm values.
# This script is the declarative substitute and the PVC-loss recovery path.
#
# Exit codes:
#   0 - Curation applied successfully
#   1 - Missing dependency or manifest
#   2 - API key not configured
#   3 - API request failed
#   4 - Verification mismatch
#
# Usage: ./scripts/open-webui/apply-model-curation.sh [--dry-run] [--verify-only]

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MANIFEST="${REPO_ROOT}/applications/open-webui/model-curation.json"
NAMESPACE="${NAMESPACE:-apps}"
CONTEXT="${KUBE_CONTEXT:-default}"
BASE_URL="${OPENWEBUI_URL:-http://localhost:8080}"

DRY_RUN=false
VERIFY_ONLY=false
for arg in "$@"; do
  case "$arg" in
    --dry-run)     DRY_RUN=true ;;
    --verify-only) VERIFY_ONLY=true ;;
    *) echo "Unknown argument: $arg" >&2; exit 1 ;;
  esac
done

command -v kubectl >/dev/null || { echo "ERROR: kubectl not found" >&2; exit 1; }
command -v jq      >/dev/null || { echo "ERROR: jq not found" >&2; exit 1; }
[[ -f "$MANIFEST" ]] || { echo "ERROR: manifest not found: $MANIFEST" >&2; exit 1; }

POD="$(kubectl --context "$CONTEXT" get pods -n "$NAMESPACE" \
        -l app.kubernetes.io/name=open-webui -o jsonpath='{.items[0].metadata.name}')"
[[ -n "$POD" ]] || { echo "ERROR: no open-webui pod found in namespace $NAMESPACE" >&2; exit 1; }
echo "Target pod: $POD"

# Build the per-connection model_ids whitelists from the manifest.
OLLAMA_IDS="$(jq -c '[.connections.ollama.keep[].id]' "$MANIFEST")"
OPENAI_IDS="$(jq -c '[.connections.openai.keep[].id]' "$MANIFEST")"
DEFAULT_MODEL="$(jq -r '.default_model' "$MANIFEST")"
MODEL_PARAMS="$(jq -c '.model_params // {}' "$MANIFEST")"
MODEL_META="$(jq -c '.model_meta // {}' "$MANIFEST")"

echo "Keep (ollama, $(jq 'length' <<<"$OLLAMA_IDS")): $(jq -r 'join(", ")' <<<"$OLLAMA_IDS")"
echo "Keep (openai, $(jq 'length' <<<"$OPENAI_IDS")): $(jq -r 'join(", ")' <<<"$OPENAI_IDS")"
echo "Default model: $DEFAULT_MODEL"
echo "Model params:  $MODEL_PARAMS"
echo "Model meta:    $MODEL_META"

if [[ "$DRY_RUN" == true ]]; then
  echo "--dry-run: no changes made"
  exit 0
fi

# Admin API key lives in open-webui-secrets (generate in Open-WebUI -> Settings -> Account).
API_KEY="$(kubectl --context "$CONTEXT" get secret open-webui-secrets -n "$NAMESPACE" \
            -o jsonpath='{.data.OPENWEBUI_API_KEY}' 2>/dev/null | base64 -d 2>/dev/null || true)"
if [[ -z "$API_KEY" ]]; then
  cat >&2 <<'MSG'
ERROR: OPENWEBUI_API_KEY is empty in secret open-webui-secrets.

  1. Open-WebUI -> Settings -> Account -> API keys -> create a new key
  2. kubectl patch secret open-webui-secrets -n apps --type='merge' \
       -p '{"stringData":{"OPENWEBUI_API_KEY":"<key>"}}'

Never `kubectl apply` secret.yaml — it holds empty placeholders.
MSG
  exit 2
fi

# in_pod <method> <path> [body] — curl from inside the pod; Open-WebUI is ClusterIP-only.
in_pod() {
  local method="$1" path="$2" body="${3:-}"
  local args=(-sS -X "$method" "${BASE_URL}${path}"
              -H "Authorization: Bearer ${API_KEY}"
              -H "Content-Type: application/json"
              -w '\n%{http_code}')
  [[ -n "$body" ]] && args+=(-d "$body")
  kubectl --context "$CONTEXT" exec -n "$NAMESPACE" "$POD" -c open-webui -- curl "${args[@]}"
}

check() {
  local label="$1" out="$2"
  local code="${out##*$'\n'}"
  if [[ "$code" != "200" ]]; then
    echo "ERROR: $label failed with HTTP $code" >&2
    echo "${out%$'\n'*}" >&2
    exit 3
  fi
  echo "  OK: $label"
}

if [[ "$VERIFY_ONLY" != true ]]; then
  echo "Applying connection whitelists..."

  # Preserve each connection's existing settings, override only model_ids.
  ollama_cfg="$(in_pod GET /ollama/config)"; check "read ollama config" "$ollama_cfg"
  # An empty {} is truthy in jq, so `//` will not substitute a default — seed
  # connection "0" explicitly when no per-connection config exists yet.
  ollama_payload="$(jq -c --argjson ids "$OLLAMA_IDS" \
    '.OLLAMA_API_CONFIGS = (if ((.OLLAMA_API_CONFIGS // {}) | length) == 0
                            then {"0": {"enable": true, "model_ids": $ids}}
                            else (.OLLAMA_API_CONFIGS | with_entries(.value.model_ids = $ids))
                            end)' \
    <<<"${ollama_cfg%$'\n'*}")"
  check "update ollama config" "$(in_pod POST /ollama/config/update "$ollama_payload")"

  openai_cfg="$(in_pod GET /openai/config)"; check "read openai config" "$openai_cfg"
  openai_payload="$(jq -c --argjson ids "$OPENAI_IDS" \
    '.OPENAI_API_CONFIGS = (if ((.OPENAI_API_CONFIGS // {}) | length) == 0
                            then {"0": {"enable": true, "model_ids": $ids}}
                            else (.OPENAI_API_CONFIGS | with_entries(.value.model_ids = $ids))
                            end)' \
    <<<"${openai_cfg%$'\n'*}")"
  check "update openai config" "$(in_pod POST /openai/config/update "$openai_payload")"

  # Per-model params. Without a stored record a model inherits function_calling
  # 'native' (main.py builds metadata.params with that fallback), and on native the
  # forced web-search path in middleware.py is skipped. /models/import is a batch
  # upsert, so this both creates missing records and updates existing ones.
  # A keep entry may override per model (ADR-022): `capabilities` lands in
  # meta.capabilities, `params` is merged over the shared model_params, and `meta`
  # over the shared model_meta.
  if [[ "$(jq 'length' <<<"$MODEL_PARAMS")" -gt 0 ]]; then
    echo "Applying model params..."
    import_payload="$(jq -c --argjson params "$MODEL_PARAMS" --argjson meta "$MODEL_META" \
      '{models: [.connections[].keep[] | {id: .id, name: .id, base_model_id: null,
                                          meta: ({description: .why} + $meta + (.meta // {})
                                                 + (if .capabilities then {capabilities: .capabilities} else {} end)),
                                          params: ($params + (.params // {}))}]}' "$MANIFEST")"
    check "import model params" "$(in_pod POST /api/v1/models/import "$import_payload")"
  fi
fi

# The model_ids whitelist only FILTERS names - it never checks that the connection
# actually works. Open-WebUI will happily list cloud-docs while pointing at
# api.openai.com. Verified the hard way: the 0.11.3 upgrade reseeded config defaults
# and silently reset OPENAI_API_BASE_URLS to https://api.openai.com/v1 with an empty
# key, while the picker still showed all the right models. Assert the endpoint too.
echo "Verifying connection endpoints..."
openai_live="$(in_pod GET /openai/config)"; check "read openai config" "$openai_live"
live_url="$(jq -r '.OPENAI_API_BASE_URLS[0] // ""' <<<"${openai_live%$'\n'*}")"
live_key_set="$(jq -r '(.OPENAI_API_KEYS[0] // "") | length > 0' <<<"${openai_live%$'\n'*}")"
want_url="$(jq -r '.connections.openai.url' "$MANIFEST")"
echo "  base url: $live_url"
if [[ "$live_url" != "$want_url" ]]; then
  echo "ERROR: OpenAI connection points at '$live_url', expected '$want_url'." >&2
  echo "Open-WebUI config in the DB overrides the Helm env vars. Fix via /openai/config/update." >&2
  exit 4
fi
if [[ "$live_key_set" != "true" ]]; then
  echo "ERROR: OpenAI connection has no API key set - requests to LiteLLM will 400." >&2
  exit 4
fi
echo "  api key:  set"

echo "Verifying model picker..."
models_out="$(in_pod GET /api/models)"; check "read /api/models" "$models_out"
visible="$(jq -r '[.data[].id] | sort | join(" ")' <<<"${models_out%$'\n'*}")"
expected="$(jq -r '[.connections[].keep[].id] | sort | join(" ")' "$MANIFEST")"

echo "  visible:  $visible"
if [[ "$visible" != "$expected" ]]; then
  echo "  expected: $expected"
  echo "WARNING: visible model set does not match the manifest." >&2
  echo "Models already cached as workspace records may need hiding in Admin -> Models." >&2
  exit 4
fi

if [[ "$(jq 'length' <<<"$MODEL_PARAMS")" -gt 0 ]]; then
  echo "Verifying model params..."
  want_fc="$(jq -r '.function_calling // ""' <<<"$MODEL_PARAMS")"
  if [[ -n "$want_fc" ]]; then
    # Read the DB, not the API. `ModelParams` allows extra keys so the value is
    # stored and honoured at request time (main.py calls .model_dump()), but the
    # /api/models and /api/v1/models responses serialise params as {} and drop it.
    # Asserting against the API here reports a false failure on a correct config.
    # Expected value per model: the shared model_params, overridden by a keep entry's params.
    # Stored models not in the manifest are expected to carry the shared value.
    want_map="$(jq -c --arg d "$want_fc" \
      '[.connections[].keep[] | {(.id): (.params.function_calling // $d)}] | add' "$MANIFEST")"
    bad="$(kubectl --context "$CONTEXT" exec -n "$NAMESPACE" "$POD" -c open-webui -- \
      python3 -c "
import json, sqlite3, sys
default, want = sys.argv[1], json.loads(sys.argv[2])
db = sqlite3.connect('/app/backend/data/webui.db')
rows = db.execute('select id, params from model').fetchall()
bad = [f'{i}({want.get(i, default)})' for i, p in rows
       if (json.loads(p or '{}') or {}).get('function_calling') != want.get(i, default)]
print(' '.join(bad))
" "$want_fc" "$want_map")"
    if [[ -n "$bad" ]]; then
      echo "ERROR: function_calling differs from the manifest on (expected in brackets): $bad" >&2
      echo "On a model expected to be legacy, web search will silently not run." >&2
      exit 4
    fi
    overrides="$(jq -r --arg d "$want_fc" 'to_entries | map(select(.value != $d) | "\(.key)=\(.value)") | join(", ")' <<<"$want_map")"
    echo "  function_calling: $want_fc on all stored models${overrides:+, except $overrides}"
  fi

  want_caps="$(jq -c '[.connections[].keep[] | select(.capabilities) | {id, capabilities}]' "$MANIFEST")"
  if [[ "$(jq 'length' <<<"$want_caps")" -gt 0 ]]; then
    bad="$(kubectl --context "$CONTEXT" exec -n "$NAMESPACE" "$POD" -c open-webui -- \
      python3 -c "
import json, sqlite3, sys
db = sqlite3.connect('/app/backend/data/webui.db')
bad = []
for want in json.loads(sys.argv[1]):
    row = db.execute('select meta from model where id = ?', (want['id'],)).fetchone()
    caps = (json.loads(row[0] or '{}') or {}).get('capabilities') or {} if row else {}
    if any(caps.get(k) != v for k, v in want['capabilities'].items()):
        bad.append(want['id'])
print(' '.join(bad))
" "$want_caps")"
    if [[ -n "$bad" ]]; then
      echo "ERROR: stored capabilities do not match the manifest on: $bad" >&2
      exit 4
    fi
    echo "  capabilities: overrides stored on $(jq -r 'map(.id) | join(", ")' <<<"$want_caps")"
  fi
fi

if [[ "$(jq 'length' <<<"$MODEL_META")" -gt 0 ]]; then
  bad="$(kubectl --context "$CONTEXT" exec -n "$NAMESPACE" "$POD" -c open-webui -- \
    python3 -c "
import json, sqlite3, sys
wants = json.loads(sys.argv[1])
db = sqlite3.connect('/app/backend/data/webui.db')
bad = []
for i, want in wants.items():
    row = db.execute('select meta from model where id = ?', (i,)).fetchone()
    meta = (json.loads(row[0] or '{}') or {}) if row else {}
    if any(meta.get(k) != v for k, v in want.items()):
        bad.append(i)
print(' '.join(bad))
" "$(jq -c --argjson m "$MODEL_META" '[.connections[].keep[] | {(.id): ($m + (.meta // {}))}] | add' "$MANIFEST")")"
  if [[ -n "$bad" ]]; then
    echo "ERROR: model_meta not stored on: $bad" >&2
    exit 4
  fi
  overrides="$(jq -r '[.connections[].keep[] | select(.meta) | "\(.id)=\(.meta | tojson)"] | join(", ")' "$MANIFEST")"
  echo "  model_meta: $MODEL_META on all kept models${overrides:+, except $overrides}"
fi

echo "Model curation applied and verified ($(jq '[.connections[].keep[]] | length' "$MANIFEST") models visible)."
echo "NOTE: DEFAULT_MODELS is a PersistentConfig var — set '$DEFAULT_MODEL' in"
echo "      Admin Panel -> Settings -> General if the picker does not already default to it."
