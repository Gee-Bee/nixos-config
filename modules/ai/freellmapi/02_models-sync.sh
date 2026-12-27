# =============================================================================
# Execution stage: systemd user unit freellmapi-models-sync.service (oneshot,
# after + wantedBy freellmapi.service, fired by an hourly timer), so new free
# models reach the gateway without a manual step.
# auth-lib.sh (fail, http_ok, login_admin) is concatenated ahead of this file by default.nix.
# Usage: freellmapi-models-sync [--dry-run | --apply] [--force]
#
# WHY models-sync EXISTS, AND THE MECHANISM IT PATCHES AROUND
#
# The free-tier catalog-sync feed lags about 30 days behind newly released models,
# and some of its entries carry incomplete supportsTools/contextWindow metadata.
# catalog-sync prunes rows whose source is 'catalog' or 'discovered' when they are
# absent from its feed: on every boot through reapplyCachedCatalog(), and on each
# of its 12h polls. Rows with source 'user' (exposed as source: "custom" by
# GET /api/models) survive idle restarts, because applyCatalog never deletes them.
#
#   * Existing 'catalog' rows are fixed in place through PATCH /api/models/:id.
#     PATCH keeps source = 'catalog', so the ongoing limit/rank/retirement updates
#     from the feed keep applying to the row. supportsTools flips only after a live
#     probe, and is rolled back when that probe does not prove tool calling.
#   * Free LLMs missing from the catalog are added through POST /api/models
#     (source = 'user', i.e. "custom" in the API) and tracked in managed.json.
#     They are deleted through DELETE /api/models/:id (which reports
#     tombstoned: false for a source = 'user' row, asserted here) once they appear
#     in settings.catalog_applied_json or drop out of the feeds.
#
# Handover note: POST /api/premium/sync skips applyCatalog whenever the feed's
# version and tier already match appliedVersion/appliedTier (sameAsApplied in
# services/catalog-sync.js), so a handed-over model cannot come back as 'catalog'
# during this session. That is why this script never calls premium/sync and never
# restarts the gateway: a deleted handed-over model is restored cleanly as
# 'catalog' on the next gateway start, where reapplyCachedCatalog() re-applies the
# cached document.
#
# Pinning note: /v1/chat/completions has no per-platform pin syntax
# (routes/proxy.js:2582-2689 resolves the requested model to a unify group or a
# single model_id row, and the fallback loop may then land on another platform), so
# reachability is probed with the DB-id-pinned POST /api/models/:id/test, while tool
# probing goes through /v1/chat/completions (model: "$model_id", max_tokens: 512)
# and is only trusted when the response reports X-Routed-Via == "$platform/$model_id".
#
# WHY THESE 3 FEEDS
#
#   * https://openrouter.ai/api/v1/models
#       Live source of truth for OpenRouter ":free" models, tools
#       (supported_parameters), vision (architecture.input_modalities) and
#       context_length.
#   * https://raw.githubusercontent.com/nejib1/Free-LLM/refs/heads/main/data/providers.json
#       Free-tier model discovery for the other 5 platforms (google, cloudflare,
#       zhipu, nvidia, radeon): their OpenAI-style /v1/models carries no capability
#       flags, and models.dev lists paid models too.
#   * https://models.dev/api.json
#       tool_call, vision and limit.context metadata for those 5 platforms:
#       providers.json has no tool_call field and its context_tokens are null on
#       radeon.
#
# ENVIRONMENT AND STATE
#
#   Gateway URL: http://127.0.0.1:4000 on purpose, i.e. through freellmapi-proxy
#     (systemd-socket-proxyd, --exit-idle-time=30min), so the probes keep the
#     proxy's idle timer alive while this run goes on.
#   Secrets (read-only, never printed or logged):
#     ${XDG_STATE_HOME:-$HOME/.local/state}/freellmapi/{admin-password,api-key}
#   Sync state in ${XDG_STATE_HOME:-$HOME/.local/state}/freellmapi/models-sync:
#     stamp        last processed catalog.lastSyncMs
#     pending.json in-flight mutation {action, id, platform, modelId}, written
#                  before the write and cleared after it so an interrupted run can
#                  be undone on the next one
#     managed.json {"managed": {"<platform>/<modelId>": {id, platform, modelId,
#                  inconclusiveCount}}, "rejected": {"<platform>/<modelId>":
#                  {reason, rejectedAt}}}
#     probes.json  cooldown cache {"<platform>/<modelId>": {result, probedAt,
#                  catalogVersion}}: tools_unsupported skips 7 days unless
#                  catalog.appliedVersion changes, inconclusive skips 24h, and
#                  --force bypasses both
#     latest.log   report of the latest run
#
# PASS ORDER (main)
#
#   1. undo an interrupted run from pending.json
#   2. hand over managed rows the catalog now owns, and clean up rows that vanished
#      from GET /api/models or from the feeds (planned first, aborted above 5)
#   3. patch contextWindow and supportsTools on existing catalog rows
#   4. re-probe managed rows that owe strikes or sit disabled on an inconclusive probe
#   5. add free models that neither the catalog nor GET /api/models has
#   6. write the stamp, latest.log and the notification, only when this pass changed
#      or failed at something
# =============================================================================
SCRIPT_NAME="freellmapi-models-sync"
set -euo pipefail

gateway_url="http://127.0.0.1:4000"
user_agent="freellmapi-models-sync/1.0"
feed_openrouter="https://openrouter.ai/api/v1/models"
feed_free_llm="https://raw.githubusercontent.com/nejib1/Free-LLM/refs/heads/main/data/providers.json"
feed_modelsdev="https://models.dev/api.json"
feed_timeout=30
gateway_container="freellmapi"

# The gateway URL goes through the proxy, so DOCKER_HOST only needs to name the rootless daemon.
export DOCKER_HOST="${DOCKER_HOST:-unix://${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/docker.sock}"

state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
secrets_dir="$state_home/freellmapi"
sync_dir="$secrets_dir/models-sync"
admin_pass_file="$secrets_dir/admin-password"
api_key_file="$secrets_dir/api-key"
stamp_file="$sync_dir/stamp"
pending_file="$sync_dir/pending.json"
managed_file="$sync_dir/managed.json"
probes_file="$sync_dir/probes.json"
log_file="$sync_dir/latest.log"

# Platforms these feeds can source candidates for; anything else the gateway runs is left alone.
feed_platforms='["openrouter","google","cloudflare","zhipu","nvidia","radeon"]'

# Builds the external candidate pool: {platform, modelId, displayName, contextWindow,
# supportsVision, supportsTools} for the allowed platforms.
# Feed ids are not always the gateway's platform ids: the models.dev provider behind
# the gateway's "radeon" host is "amd" (AMD Token Factory). Zhipu candidates come only
# from the z.ai console (api.z.ai), i.e. the "z-ai" slug and the "zai" models.dev entry;
# the open.bigmodel.cn console ("zhipu-bigmodel"/"zhipuai") has no key here, so pooling
# it would only add rows we can never reach.
candidate_pool_program=$(cat <<'JQ'
def bad_kinds: ["image", "audio", "speech", "tts", "stt", "asr",
                "embedding", "embeddings", "rerank", "video", "moderation",
                "transcription", "ocr"];
def prov_slugs: {
  "google": ["google-ai-studio"],
  "cloudflare": ["cloudflare-workers-ai"],
  "zhipu": ["z-ai"],
  "nvidia": ["nvidia-nim"],
  "radeon": ["amd-radeon-cloud-china"]
};
def modelsdev_keys: {
  "google": ["google"],
  "cloudflare": ["cloudflare-workers-ai"],
  # The feed lists both Zhipu consoles, but our keys are for z.ai ("zai", api.z.ai) only;
  # "zhipuai" is open.bigmodel.cn, which we hold no key for.
  "zhipu": ["zai"],
  "nvidia": ["nvidia"],
  "radeon": ["amd"]
};
def modelsdev_meta($keys): reduce $keys[] as $key ({}; . + ($md[0][$key].models // {}));
def min_positive: map(select(type == "number" and . > 0)) | (min // 0);
def sees_images($list): ($list // []) | any(. == "image");

def openrouter_candidates:
  [($or[0].data // [])[]
    | select((.id // "") | endswith(":free"))
    # "~provider/model" ids are OpenRouter's by-token community routes, not a free
    # tier a key we hold can call.
    | select((.id // "") | startswith("~") | not)
    | {
        platform: "openrouter",
        modelId: .id,
        displayName: (.name // .id),
        contextWindow: (.context_length // 0),
        supportsVision: sees_images(.architecture.input_modalities),
        supportsTools: ((.supported_parameters // []) | any(. == "tools"))
      }];

def free_llm_candidates($platform; $meta):
  (prov_slugs[$platform] // []) as $slugs
  | [($prov[0].providers // [])[]
      | select(.slug as $slug | $slugs | any(. == $slug))
      | .models[]?
      # A model is addressed by id; the feed leaves id null on some provider entries
      # (amd-token-lab), where its name is the only handle left.
      | (.id // .name // "") as $cid
      | select($cid != "")
      | select((.kind // "chat") as $kind | (bad_kinds | any(. == $kind)) | not)
      | $meta[$cid] as $info
      | {
          platform: $platform,
          modelId: $cid,
          displayName: (if ($info.name // "") != "" then $info.name else (.name // $cid) end),
          contextWindow: ([.context_tokens, ($info.limit.context // 0)] | min_positive),
          supportsVision: (sees_images($info.modalities.input) or (.vision == true)),
          supportsTools: ($info.tool_call == true)
        }];

def merge:
  group_by([.platform, .modelId])
  | map({
      platform: .[0].platform,
      modelId: .[0].modelId,
      displayName: .[0].displayName,
      contextWindow: (map(.contextWindow) | max),
      supportsVision: any(.supportsVision),
      supportsTools: any(.supportsTools)
    });

[($allowed[] as $platform
  | if $platform == "openrouter" then
      openrouter_candidates
    else
      modelsdev_meta(modelsdev_keys[$platform]) as $meta
      | free_llm_candidates($platform; $meta)
    end)]
| flatten
| merge
JQ
)

apply=0
force=0
now_epoch=0
# Which of the two clean endings happened, so on_exit can tell them from a crash:
# run_finished (finish_run/abort ran) or early_noop (stamp_gate decided to do nothing).
run_finished=0
early_noop=0

# Run-wide values filled by the steps below.
tmpdir=""
auth_hdr=""
client_auth_hdr=""
managed='{"managed":{},"rejected":{}}'
probes='{}'
uptime_s=""
last_sync_ms=""
applied_version=""
applied_tier=""
last_error=""
allowed_json=""
probe_detail=""
probe_finish_reason=""
probe_tool_calls=""
processed_sync_ms=""
# probe_tools sets TOOLS_OUTCOME (ok | unsupported | inconclusive);
# probe_reachability sets REACH_OUTCOME (ok | permanent | inconclusive);
# both set PROBE_CAUSE (ok | quota | auth | config_gap | gateway_gap | server |
# timeout | route_mismatch | not_found_or_policy | permanent_model_error), which
# decides whether a miss counts against a row (see disable_inconclusive_row).
TOOLS_OUTCOME="inconclusive"
PROBE_CAUSE=""
REACH_OUTCOME="inconclusive"

report_lines=()
n_handovers=0
n_cleanups=0
n_ctx_patched=0
n_tools_patched=0
n_reprobed=0
n_added=0
n_disabled=0
n_skipped=0
n_errors=0

usage() {
  cat <<'USAGE'
Usage: freellmapi-models-sync [option]
  --dry-run  read-only audit (default): print the planned handovers, cleanups,
             patches, re-probes and additions. Changes neither the database nor
             the state files, and sends no live probe.
  --apply    reconcile the gateway: undo an interrupted run, hand over models the
             catalog now lists, patch catalog rows, re-probe managed rows, add
             missing models, then update the stamp.
  --force    with --apply: ignore the stamp gate and the probes.json cooldowns.
             A model in managed.json's rejected entries stays out of the pool:
             delete that entry to retry it.
USAGE
}

parse_args() {
  local option
  for option in "$@"; do
    case "$option" in
      --apply) apply=1 ;;
      --dry-run) apply=0 ;;
      --force) force=1 ;;
      -h | --help)
        usage
        exit 0
        ;;
      *) fail "unknown option: $option" ;;
    esac
  done
}

# ------------------------------------------------------------- reporting ------
log_line() {
  report_lines+=("$1")
  printf '%s\n' "$1"
}

# Word an effect the way it reads: "planned: ..." while auditing, plain once applied.
log_action() {
  if [ "$apply" -eq 0 ]; then
    log_line "planned: $1"
  else
    log_line "$1"
  fi
}

log_note() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$1" >&2
}

log_error() {
  n_errors=$((n_errors + 1))
  report_lines+=("ERROR: $1")
  printf '%s: ERROR: %s\n' "$SCRIPT_NAME" "$1" >&2
}

count_changes() {
  printf '%s' "$((n_handovers + n_cleanups + n_ctx_patched + n_tools_patched + n_reprobed + n_added + n_disabled))"
}

write_stamp() {
  printf '%s\n' "$last_sync_ms" > "$stamp_file"
}

write_latest_log() {
  local tmp
  tmp="$(mktemp "$sync_dir/.latest.XXXXXX")"
  {
    printf '%s run at %s (force=%s)\n' "$SCRIPT_NAME" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$force"
    printf 'catalog: version=%s tier=%s lastSyncMs=%s lastError=%s\n' \
      "$applied_version" "$applied_tier" "$last_sync_ms" "${last_error:-none}"
    printf 'counters: handovers=%s cleanups=%s contextPatches=%s toolsPatches=%s reprobes=%s additions=%s disabled=%s skipped=%s errors=%s\n' \
      "$n_handovers" "$n_cleanups" "$n_ctx_patched" "$n_tools_patched" "$n_reprobed" \
      "$n_added" "$n_disabled" "$n_skipped" "$n_errors"
    if [ "${#report_lines[@]}" -gt 0 ]; then
      printf '%s\n' "${report_lines[@]}"
    fi
  } > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$log_file"
}

notify_result() {
  local changes
  changes="$(count_changes)"
  if [ "$changes" -eq 0 ] && [ "$n_errors" -eq 0 ]; then
    return 0
  fi
  # The only swallowed failure in this script: notify-send needs a session bus, which a
  # headless start does not have, and latest.log already holds the same report.
  notify-send \
    --app-name "$SCRIPT_NAME" \
    --urgency low \
    "freellmapi models sync" \
    "handovers=$n_handovers cleanups=$n_cleanups patches=$((n_ctx_patched + n_tools_patched)) reprobes=$n_reprobed additions=$n_added disabled=$n_disabled errors=$n_errors" \
    || true
}

# Aborts without touching the stamp: managed.json/probes.json already reflect what
# was done, and the next timer tick repeats this pass from the same catalog.
abort() {
  run_finished=1
  log_error "$1"
  if [ "$apply" -eq 1 ]; then
    write_latest_log
    notify_result
  fi
  exit 1
}

finish_run() {
  run_finished=1
  if [ "$apply" -eq 0 ]; then
    log_note "dry run: no database or state changes"
    return 0
  fi
  write_latest_log
  notify_result
}

# Last resort when a run dies somewhere neither abort() nor finish_run() covers (a failed
# login, a corrupt state file, SIGTERM from the unit's TimeoutStartSec): still record the
# failure in latest.log, so the pass is not indistinguishable from one that never ran.
on_exit() {
  local rc=$?
  if [ -n "$tmpdir" ]; then
    rm -rf "$tmpdir"
  fi
  if [ "$apply" -eq 1 ] && [ "$rc" -ne 0 ] && [ "$run_finished" -eq 0 ] && [ "$early_noop" -eq 0 ]; then
    n_errors=$((n_errors + 1))
    report_lines+=("ERROR: ${LAST_FAIL_MSG:-aborted unexpectedly (exit=$rc)}")
    if [ -d "$sync_dir" ]; then
      write_latest_log || true
      notify_result
    fi
  fi
}

# ------------------------------------------------------- state file helpers ---
write_state_json() {
  local path=$1 content=$2 tmp
  if [ "$apply" -eq 0 ]; then
    return 0
  fi
  tmp="$(mktemp "$sync_dir/.state.XXXXXX")"
  printf '%s\n' "$content" > "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$path"
}

read_state_json() {
  local path=$1 default=$2 content
  if [ ! -s "$path" ]; then
    printf '%s' "$default"
    return 0
  fi
  content="$(cat "$path")"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$content" || fail "corrupt state file: $path"
  printf '%s' "$content"
}

load_state() {
  managed="$(read_state_json "$managed_file" '{"managed": {}, "rejected": {}}')"
  probes="$(read_state_json "$probes_file" '{}')"
}

# ------------------------------------------------------------- gateway API ----
wait_for_gateway() {
  local _attempt
  for _attempt in {1..15}; do
    if curl -fsS -o /dev/null --max-time 2 "$gateway_url/api/ping"; then
      return 0
    fi
    sleep 2
  done
  fail "gateway did not answer $gateway_url/api/ping within 30s"
}

api_get() {
  local what=$1 out=$2 path=$3
  http_ok "$what" "$out" -H "@$auth_hdr" --max-time 30 "$gateway_url$path"
}

# BODY "-" sends no request body, so DELETE carries no payload.
api_send() {
  local method=$1 what=$2 out=$3 path=$4 body=$5
  local -a curl_args=(-X "$method" -H "@$auth_hdr" --max-time 30 "$gateway_url$path")
  if [ "$body" != "-" ]; then
    curl_args+=(-H 'Content-Type: application/json' --data-binary "@$body")
  fi
  http_ok "$what" "$out" "${curl_args[@]}"
}

# Tool probes need the unified client key on /v1; putting it in a header file keeps it
# out of curl's argv, where other users could read it through their process lists.
prepare_client_auth_hdr() {
  [ -r "$api_key_file" ] || fail "cannot read client api-key file: $api_key_file"
  printf 'Authorization: Bearer %s\n' "$(cat "$api_key_file")" > "$tmpdir/client-auth.hdr"
  chmod 600 "$tmpdir/client-auth.hdr"
  client_auth_hdr="$tmpdir/client-auth.hdr"
}

read_livez() {
  api_get "livez" "$tmpdir/livez.json" "/livez"
  uptime_s="$(jq -r 'if (.uptime_s | type) == "number" then .uptime_s else "" end' "$tmpdir/livez.json")"
  [ -n "$uptime_s" ] || fail "livez reports no uptime_s"
}

read_premium() {
  api_get "premium" "$tmpdir/premium.json" "/api/premium"
  jq -e '.catalog | type == "object"' "$tmpdir/premium.json" >/dev/null \
    || fail "premium status reports no catalog object"
  last_sync_ms="$(jq -r '.catalog.lastSyncMs // ""' "$tmpdir/premium.json")"
  applied_version="$(jq -r '.catalog.appliedVersion // ""' "$tmpdir/premium.json")"
  applied_tier="$(jq -r '.catalog.appliedTier // ""' "$tmpdir/premium.json")"
  last_error="$(jq -r '.catalog.lastError // ""' "$tmpdir/premium.json")"
}

# The platforms this instance may run: those with an enabled key, limited to the
# platforms these feeds cover.
read_allowed_platforms() {
  api_get "keys" "$tmpdir/keys.json" "/api/keys"
  allowed_json="$(jq -c --argjson feeds "$feed_platforms" \
    '[.[] | select(.enabled) | .platform]
     | unique
     | map(select(. as $platform | $feeds | any(. == $platform)))' \
    "$tmpdir/keys.json")"
  [ "$(jq 'length' <<<"$allowed_json")" -gt 0 ] || fail "no enabled key on a platform these feeds cover"
}

# settings.catalog_applied_json is not served over HTTP (only version/tier are), and it
# is exactly the document applyCatalog prunes against, so read it from SQLite read-only.
read_applied_catalog() {
  docker exec "$gateway_container" node -e "const db=require('/app/node_modules/better-sqlite3')('/app/server/data/freeapi.db',{readonly:true}); const row=db.prepare(\"SELECT value FROM settings WHERE key='catalog_applied_json'\").get(); console.log(row?row.value:'{}');" \
    > "$tmpdir/catalog-applied.json" 2> "$tmpdir/catalog-applied.err" \
    || abort "reading catalog_applied_json failed: $(head -c 200 "$tmpdir/catalog-applied.err")"
  jq -e 'type == "object"' "$tmpdir/catalog-applied.json" >/dev/null \
    || abort "catalog_applied_json did not parse as a JSON object"
}

applied_has_model() {
  jq -e --arg key "$1:$2" '[(.models // [])[] | "\(.platform):\(.modelId)"] | any(. == $key)' \
    "$tmpdir/catalog-applied.json" >/dev/null
}

fetch_feed() {
  local what=$1 url=$2 out=$3
  curl -fsSL --max-time "$feed_timeout" -A "$user_agent" "$url" -o "$out" \
    || abort "$what feed fetch failed: $url"
  jq -e 'if type == "array" or type == "object" then length > 0 else false end' "$out" >/dev/null \
    || abort "$what feed returned empty or invalid JSON: $url"
}

fetch_feeds() {
  fetch_feed "openrouter" "$feed_openrouter" "$tmpdir/feed-openrouter.json"
  fetch_feed "Free-LLM providers" "$feed_free_llm" "$tmpdir/feed-free-llm.json"
  fetch_feed "models.dev" "$feed_modelsdev" "$tmpdir/feed-modelsdev.json"
}

build_candidates() {
  jq -n \
    --slurpfile or "$tmpdir/feed-openrouter.json" \
    --slurpfile prov "$tmpdir/feed-free-llm.json" \
    --slurpfile md "$tmpdir/feed-modelsdev.json" \
    --argjson allowed "$allowed_json" \
    "$candidate_pool_program" > "$tmpdir/candidates.json" \
    || abort "candidate pool did not build"
  log_note "candidate pool: $(jq 'length' "$tmpdir/candidates.json") free LLMs on $(jq -r 'map(.platform) | unique | join(", ")' "$tmpdir/candidates.json")"
}

# A platform we already manage must still have candidates: an empty feed would
# otherwise read as "every model we added disappeared" and delete all of them.
assert_feeds_cover_managed() {
  local uncovered
  uncovered="$(jq -r --slurpfile cands "$tmpdir/candidates.json" '
    ($cands[0] | map(.platform) | unique) as $covered
    | .managed | to_entries[] | .value.platform
    | select(. as $platform | ($covered | any(. == $platform)) | not)
  ' <<<"$managed" | sort -u | tr '\n' ' ')"
  [ -z "$uncovered" ] || abort "feeds yielded no candidates for managed platform(s): $uncovered"
}

# ------------------------------------------------------------ managed.json ---
managed_key() {
  printf '%s/%s' "$1" "$2"
}

# One line per managed entry: key, platform, modelId, id, inconclusiveCount.
managed_rows() {
  jq -r '.managed | to_entries[]
    | "\(.key)\t\(.value.platform)\t\(.value.modelId)\t\(.value.id)\t\(.value.inconclusiveCount // 0)"' <<<"$managed"
}

managed_add() {
  local id=$1 platform=$2 model_id=$3
  managed="$(jq --arg k "$(managed_key "$platform" "$model_id")" --argjson id "$id" \
    --arg platform "$platform" --arg modelId "$model_id" \
    '.managed[$k] = {id: $id, platform: $platform, modelId: $modelId, inconclusiveCount: 0}' <<<"$managed")"
  write_state_json "$managed_file" "$managed"
}

managed_remove() {
  managed="$(jq --arg k "$1" 'del(.managed[$k])' <<<"$managed")"
  write_state_json "$managed_file" "$managed"
}

managed_reject() {
  local key=$1 reason=$2
  log_action "move $key to rejected ($reason)"
  if [ "$apply" -eq 0 ]; then
    return 0
  fi
  managed="$(jq --arg k "$key" --arg reason "$reason" --argjson at "$now_epoch" \
    'del(.managed[$k]) | .rejected[$k] = {reason: $reason, rejectedAt: $at}' <<<"$managed")"
  write_state_json "$managed_file" "$managed"
}

inconclusive_count_of() {
  jq -r --arg k "$1" '.managed[$k].inconclusiveCount // 0' <<<"$managed"
}

set_inconclusive_count() {
  managed="$(jq --arg k "$1" --argjson count "$2" '.managed[$k].inconclusiveCount = $count' <<<"$managed")"
  write_state_json "$managed_file" "$managed"
}

bump_inconclusive_count() {
  set_inconclusive_count "$1" "$(($(inconclusive_count_of "$1") + 1))"
}

expire_rejected_entries() {
  local cutoff=$((now_epoch - 30 * 86400)) expired key
  expired="$(jq -r --argjson cutoff "$cutoff" '
    (.rejected // {}) | to_entries[] | select((.value.rejectedAt // 0) < $cutoff) | .key
  ' <<<"$managed")"
  if [ -z "$expired" ]; then
    return 0
  fi
  managed="$(jq --argjson cutoff "$cutoff" '
    (.rejected // {}) |= (to_entries | map(select((.value.rejectedAt // 0) >= $cutoff)) | from_entries)
  ' <<<"$managed")"
  write_state_json "$managed_file" "$managed"
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    log_action "expire rejected entry $key (older than 30 days)"
  done <<<"$expired"
}

# --------------------------------------------------------------- probes.json ---
# Succeeds while a recorded result still bars a new probe of this model.
on_probe_cooldown() {
  local key=$1 result probed_at version
  if [ "$force" -eq 1 ]; then
    return 1
  fi
  result="$(jq -r --arg k "$key" '.[$k].result // ""' <<<"$probes")"
  if [ -z "$result" ]; then
    return 1
  fi
  probed_at="$(jq -r --arg k "$key" '.[$k].probedAt // 0' <<<"$probes")"
  version="$(jq -r --arg k "$key" '.[$k].catalogVersion // ""' <<<"$probes")"
  case "$result" in
    tools_unsupported)
      if [ "$version" = "$applied_version" ] && [ $((now_epoch - probed_at)) -lt $((7 * 86400)) ]; then
        return 0
      fi
      return 1
      ;;
    inconclusive)
      if [ $((now_epoch - probed_at)) -lt 86400 ]; then
        return 0
      fi
      return 1
      ;;
    *) return 1 ;;
  esac
}

record_probe() {
  probes="$(jq --arg k "$1" --arg result "$2" --argjson at "$now_epoch" --arg version "$applied_version" \
    '.[$k] = {result: $result, probedAt: $at, catalogVersion: $version}' <<<"$probes")"
  write_state_json "$probes_file" "$probes"
}

clear_probe_record() {
  probes="$(jq --arg k "$1" 'del(.[$k])' <<<"$probes")"
  write_state_json "$probes_file" "$probes"
}

# ------------------------------------------------------------- pending.json ---
# Written before the mutation it describes, so recover_pending_run can undo it when
# this run dies in between.
write_pending() {
  local action=$1 id=$2 platform=$3 model_id=$4
  if [ "$apply" -eq 0 ]; then
    return 0
  fi
  jq -n --arg action "$action" --argjson id "$id" --arg platform "$platform" --arg modelId "$model_id" \
    '{action: $action, id: $id, platform: $platform, modelId: $modelId}' > "$pending_file"
}

clear_pending() {
  if [ "$apply" -eq 1 ]; then
    rm -f "$pending_file"
  fi
}

# ------------------------------------------------------ readiness stamp gate ---
# The gateway re-applies its cached catalog on boot and rewrites lastSyncMs on every
# poll, so a tick with an unchanged lastSyncMs has nothing new to reconcile.
stamp_gate() {
  local stamp
  if [ "$apply" -eq 0 ] || [ "$force" -eq 1 ]; then
    return 0
  fi
  stamp="$(cat "$stamp_file" 2> /dev/null || true)"
  processed_sync_ms="$stamp"
  if [ -z "$stamp" ] || [ "$stamp" != "$last_sync_ms" ]; then
    return 0
  fi
  if [ "$uptime_s" -ge 60 ]; then
    log_note "catalog lastSyncMs $last_sync_ms already processed: nothing to reconcile"
    keep_previous_report
    early_noop=1
    exit 0
  fi
  # The gateway restarted seconds ago, so the boot-time catalog sync (it starts 10s
  # after boot) may still be running, or may have failed this session. Wait it out
  # rather than reconciling against a catalog we already saw.
  log_note "catalog lastSyncMs $last_sync_ms already processed and the gateway restarted ${uptime_s}s ago: waiting for the boot catalog sync"
  if wait_for_boot_catalog_sync; then
    return 0
  fi
  log_note "lastSyncMs stayed at $processed_sync_ms with lastError '${last_error:-none}' for 45s: no database changes this pass, stamp left untouched"
  keep_previous_report
  early_noop=1
  exit 0
}

# A deferred pass has nothing to report: finish_run would replace the last pass that did
# change something with "nothing to reconcile" on every hourly tick. Seed latest.log only
# when there is none yet, so a reader always finds something.
keep_previous_report() {
  if [ ! -s "$log_file" ]; then
    write_latest_log
  fi
}

wait_for_boot_catalog_sync() {
  local started=$SECONDS
  while [ $((SECONDS - started)) -lt 45 ]; do
    sleep 2
    read_premium
    if [ "$last_sync_ms" != "$processed_sync_ms" ] && [ -z "$last_error" ]; then
      log_line "catalog sync advanced lastSyncMs to $last_sync_ms (version $applied_version)"
      return 0
    fi
  done
  return 1
}

# ---------------------------------------------------------------- model rows ---
fetch_model_rows() {
  api_get "models" "$tmpdir/models.json" "/api/models"
}

model_row_exists() {
  jq -e --argjson id "$1" 'any(.[]; .id == $id)' "$tmpdir/models.json" >/dev/null
}

# DB id of the (platform, modelId) row with the given source; empty when absent.
# SQLite source 'user' shows up as "custom" (routes/models.js maps it 1:1).
find_model_id() {
  jq -r --arg p "$1" --arg m "$2" --arg source "$3" \
    '.[] | select(.platform == $p and .modelId == $m and .source == $source) | .id' \
    "$tmpdir/models.json" | head -n 1
}

# "enabled<TAB>supportsTools" for a DB id, empty when absent.
model_row_flags() {
  jq -r --argjson id "$1" '
    .[] | select(.id == $id) | [.enabled, .supportsTools] | @tsv
  ' "$tmpdir/models.json" | head -n 1
}

patch_model() {
  local id=$1 what=$2 patch=$3 body_file="$tmpdir/patch-body.json"
  if [ "$apply" -eq 0 ]; then
    return 0
  fi
  printf '%s\n' "$patch" > "$body_file"
  api_send PATCH "$what" "$tmpdir/patch-response.json" "/api/models/$id" "$body_file"
}

# A managed row must not end up tombstoned: a tombstone would suppress the model in
# later catalog applies. The gateway records one only for catalog-owned rows, so
# tombstoned: false also proves the row really was source = 'user'.
delete_model_row() {
  local id=$1 key=$2 reason=$3 tombstoned
  if [ "$apply" -eq 0 ]; then
    log_action "delete $key (#$id) — $reason"
    return 0
  fi
  api_send DELETE "delete $key" "$tmpdir/delete-response.json" "/api/models/$id" "-"
  tombstoned="$(jq -r '.tombstoned' "$tmpdir/delete-response.json")"
  if [ "$tombstoned" != "false" ]; then
    abort "delete of $key (#$id) reported tombstoned=$tombstoned"
  fi
  log_line "deleted $key (#$id) — $reason"
}

# Refuses to delete a row that is not the one managed.json recorded.
verify_managed_row() {
  local key=$1 platform=$2 model_id=$3 id=$4 source=$5
  if jq -e --argjson id "$id" --arg p "$platform" --arg m "$model_id" --arg source "$source" '
      any(.[]; .id == $id and .platform == $p and .modelId == $m and .source == $source)
    ' "$tmpdir/models.json" > /dev/null; then
    return 0
  fi
  log_error "left $key alone: GET /api/models has no id=$id platform=$platform modelId=$model_id source=$source row"
  return 1
}

# ------------------------------------------------------------------- probes ---
# The gateway percent-escapes X-Routed-Via only for non-ASCII ids; the ids probed here
# are ASCII, so a case-insensitive literal compare is enough.
response_routed_via() {
  tr -d '\r' < "$tmpdir/probe.headers" | sed -n 's/^[Xx]-[Rr]outed-[Vv]ia: //p' | tail -n 1
}

routed_via_matches() {
  local platform=$1 model_id=$2 want got
  want="$(printf '%s/%s' "$platform" "$model_id" | tr '[:upper:]' '[:lower:]')"
  got="$(response_routed_via | tr '[:upper:]' '[:lower:]')"
  [ "$got" = "$want" ]
}

# Ask the gateway for a tool call and read what the routed upstream actually did.
# The route header is checked before anything else: without a per-platform pin syntax,
# a failover to another platform must never count as evidence about this row.
probe_tools() {
  local platform=$1 model_id=$2 status
  TOOLS_OUTCOME="inconclusive"
  PROBE_CAUSE="timeout"
  probe_detail=""
  jq -n --arg model "$model_id" '{
      model: $model,
      messages: [{role: "user", content: "Reply by calling the provided tool."}],
      tools: [{type: "function", function: {
        name: "get_ping",
        description: "Return a pong.",
        parameters: {type: "object", properties: {}, required: []}
      }}],
      tool_choice: "required",
      max_tokens: 512,
      stream: false
    }' > "$tmpdir/probe-body.json"
  # The client key goes in through a header file, so it never lands in curl's argv.
  # 60s because a free-tier route with tool_choice=required can think for well over 20s
  # before it answers, and a cut-off probe says nothing about the row.
  status="$(curl -sS -o "$tmpdir/probe.json" -D "$tmpdir/probe.headers" -w '%{http_code}' \
    --max-time 60 \
    -H "@$client_auth_hdr" \
    -H 'Content-Type: application/json' \
    --data-binary "@$tmpdir/probe-body.json" \
    "$gateway_url/v1/chat/completions")" || status="000"

  # The route header is only evidence when the upstream actually reached the response:
  # proxy.js sets X-Routed-Via while streaming a completion, so an error status carries no
  # header at all. Classifying those by status keeps a provider 429 from reading as a route
  # mismatch, which would count against the model instead of against our keys.
  case "$status" in
    200 | 400)
      if ! routed_via_matches "$platform" "$model_id"; then
        PROBE_CAUSE="route_mismatch"
        probe_detail="mismatched X-Routed-Via '$(response_routed_via)' want $platform/$model_id, HTTP $status"
        return 0
      fi
      ;;
  esac
  classify_tool_probe "$status"
  return 0
}

# Upstream error text for probe_detail. The gateway and its upstreams answer failures as
# {"error": {"message": ...}}; a non-JSON body (proxy error page, empty reply) leaves this
# empty, so the bare status line is still reported. Newline and tab runs collapse to a
# single space, and the text is cut to 120 chars so an HTML error page cannot bloat
# latest.log.
probe_error_message() {
  jq -r '(.error.message // .message // "") | tostring | gsub("[\r\n\t]+"; " ") | .[0:120]' \
    "$tmpdir/probe.json" 2> /dev/null || true
}

# Reads the completion once, then decides. A 512-token cut-off proves nothing (reasoning
# models spend the cap on thinking before emitting the call), while an answer that
# produced no call at all does prove the route refuses tools. An error status carries no
# completion at all, so its report is the status code plus the error message the body has.
classify_tool_probe() {
  local status=$1 error=""
  probe_finish_reason=""
  probe_tool_calls=""
  probe_detail="HTTP $status"
  case "$status" in
    200 | 400)
      probe_finish_reason="$(jq -r '.choices[0].finish_reason // "none"' "$tmpdir/probe.json" 2> /dev/null || printf 'unparsable')"
      probe_tool_calls="$(jq -r 'if ((.choices[0].message.tool_calls // []) | length) > 0 then "yes" else "no" end' "$tmpdir/probe.json" 2> /dev/null || printf 'unknown')"
      probe_detail="HTTP $status finish_reason=$probe_finish_reason tool_calls=$probe_tool_calls"
      ;;
  esac
  case "$status" in
    400 | 401 | 403 | 404 | 429)
      error="$(probe_error_message)"
      if [ -n "$error" ]; then
        probe_detail="$probe_detail error: $error"
      fi
      ;;
  esac
  case "$status" in
    200) classify_tool_probe_response ;;
    400) classify_tool_probe_http_error ;;
    # A 404 from /v1/chat/completions is the route itself refusing (no endpoint serving
    # this model, or the provider's data policy rejects our request shape). Neither a
    # timeout nor a server error, so disable_inconclusive_row does not count it: the row
    # keeps its clean supportsTools rollback without drifting toward retirement over a
    # policy the provider can flip without anything about the model changing.
    404) PROBE_CAUSE="not_found_or_policy" ;;
    401 | 403 | 429) PROBE_CAUSE="auth" ;;
    5??) PROBE_CAUSE="server" ;;
    *) PROBE_CAUSE="timeout" ;;
  esac
}

classify_tool_probe_response() {
  if [ "$probe_tool_calls" = "yes" ]; then
    TOOLS_OUTCOME="ok"
    PROBE_CAUSE="ok"
    return 0
  fi
  if [ "$probe_finish_reason" = "length" ]; then
    PROBE_CAUSE="length"
    return 0
  fi
  TOOLS_OUTCOME="unsupported"
  PROBE_CAUSE="no_tool_calls"
}

classify_tool_probe_http_error() {
  # The gateway answers 400 here only for a malformed tool request, i.e. the upstream
  # rejected the tool call rather than the prompt.
  TOOLS_OUTCOME="unsupported"
  PROBE_CAUSE="tool_error"
}

# Reachability pinned to the DB row, so failover cannot hide a dead model.
probe_reachability() {
  local id=$1 status
  REACH_OUTCOME="inconclusive"
  PROBE_CAUSE="timeout"
  probe_detail=""
  # 60s for the same reason probe_tools uses it: a slow upstream is an inconclusive
  # probe, not a dead model, and /test waits for a real completion.
  status="$(curl -sS -o "$tmpdir/model-test.json" -w '%{http_code}' --max-time 60 \
    -X POST -H "@$auth_hdr" "$gateway_url/api/models/$id/test")" || {
    probe_detail="model test request failed"
    return 0
  }
  case "$status" in
    2??) classify_model_test ;;
    404)
      REACH_OUTCOME="permanent"
      PROBE_CAUSE="missing_row"
      probe_detail="HTTP 404 (no such model row)"
      ;;
    401 | 403 | 429)
      PROBE_CAUSE="auth"
      probe_detail="HTTP $status"
      ;;
    *)
      PROBE_CAUSE="server"
      probe_detail="HTTP $status"
      ;;
  esac
}

# An HTTP 200 with success:false is the gateway's own diagnosis of why the pinned row
# could not be reached. It retires the row when the diagnosis is about the model itself
# (unknown id, or a key that may not use it - see the error match below); everything
# else only decides whether the row is worth disabling at all.
classify_model_test() {
  local reason error
  if [ "$(jq -r '.success // false' "$tmpdir/model-test.json")" = "true" ]; then
    REACH_OUTCOME="ok"
    PROBE_CAUSE="ok"
    return 0
  fi
  reason="$(jq -r '.reason // "failure"' "$tmpdir/model-test.json")"
  error="$(jq -r '.error // "no detail"' "$tmpdir/model-test.json")"
  probe_detail="test says $reason: $error"
  # /test reports what the upstream said without passing its status on: a 404 "no such
  # model", a 403 policy block and a 400 bad model id all arrive as HTTP 200 with
  # success:false. Those wordings repeat on every retry, so the matching error texts
  # retire the row instead of leaving it to be probed every 24h. Anything not
  # listed here stays inconclusive in the case below - rate limits, aborted probes, 5xx,
  # missing keys and bad API keys are not statements about the model.
  case "${error,,}" in
    *模型不存在* | *"does not have config"* | *"is not allowed to access"* | *"not found for account"* | *"use the decision endpoint"* | *"free model training"*)
      REACH_OUTCOME="permanent"
      PROBE_CAUSE="permanent_model_error"
      return 0
      ;;
  esac
  case "$reason" in
    no_key | unavailable) PROBE_CAUSE="config_gap" ;;
    paused | rate_limited) PROBE_CAUSE="quota" ;;
    *) PROBE_CAUSE="gateway_gap" ;;
  esac
}

# --------------------------------------------------------- external feed data ---
external_supports_tools() {
  jq -r --arg p "$1" --arg m "$2" \
    'any(.[]; .platform == $p and .modelId == $m and (.supportsTools == true))' \
    "$tmpdir/candidates.json"
}

# ------------------------------------------ interrupted-run recovery (step 1) -
recover_pending_run() {
  local action id platform model_id key
  if [ "$apply" -eq 0 ] || [ ! -s "$pending_file" ]; then
    return 0
  fi
  jq -e 'type == "object"' "$pending_file" >/dev/null || fail "corrupt state file: $pending_file"
  action="$(jq -r '.action // ""' "$pending_file")"
  id="$(jq -r '.id // 0' "$pending_file")"
  platform="$(jq -r '.platform // ""' "$pending_file")"
  model_id="$(jq -r '.modelId // ""' "$pending_file")"
  key="$(managed_key "$platform" "$model_id")"
  fetch_model_rows

  case "$action" in
    patch_tools) undo_tools_patch "$id" "$key" ;;
    reprobe_enable) undo_enable_patch "$id" "$key" ;;
    post_add) undo_partial_add "$platform" "$model_id" "$key" ;;
    *) log_error "pending.json action '$action' needs attention in the dashboard" ;;
  esac

  clear_pending
  log_line "recovered interrupted $action for $key"
}

undo_tools_patch() {
  local id=$1 key=$2
  if model_row_exists "$id"; then
    patch_model "$id" "rollback tools $key" '{"supportsTools": false}'
  fi
}

undo_enable_patch() {
  local id=$1 key=$2
  if model_row_exists "$id"; then
    patch_model "$id" "rollback enable $key" '{"enabled": false}'
  fi
}

# The id is unknown when the previous run died between POST and reading the response,
# so the row is looked up by (platform, modelId, source).
undo_partial_add() {
  local platform=$1 model_id=$2 key=$3 id
  id="$(find_model_id "$platform" "$model_id" "custom")"
  if [ -n "$id" ]; then
    delete_model_row "$id" "$key" "left by an interrupted add"
  fi
  if jq -e --arg k "$key" '.managed | has($k)' <<<"$managed" > /dev/null; then
    managed_remove "$key"
  fi
}

# ---------------------------------- step 2: handover and cleanup of managed ---
reconcile_managed_rows() {
  fetch_model_rows
  plan_managed_deletions
  delete_missing_managed_rows
  delete_handed_over_rows
  delete_gone_from_feed_rows
}

# Decides every deletion before deleting anything: an implausible mass disappearance
# has to stop the step with no row gone.
plan_managed_deletions() {
  : > "$tmpdir/missing-managed.tsv"
  : > "$tmpdir/handover-managed.tsv"
  : > "$tmpdir/gone-managed.tsv"
  # managed_rows emits 5 fields; the inconclusiveCount has to be consumed or it would be
  # glued to id and reach jq --argjson as "42\t0".
  local key platform model_id id _count
  while IFS=$'\t' read -r key platform model_id id _count; do
    [ -n "$key" ] || continue
    if ! jq -e --argjson id "$id" 'any(.[]; .id == $id)' "$tmpdir/models.json" > /dev/null; then
      printf '%s\t%s\n' "$key" "$id" >> "$tmpdir/missing-managed.tsv"
      continue
    fi
    if applied_has_model "$platform" "$model_id"; then
      printf '%s\t%s\t%s\t%s\n' "$key" "$platform" "$model_id" "$id" >> "$tmpdir/handover-managed.tsv"
      continue
    fi
    if in_feed_pool "$platform" "$model_id"; then
      continue
    fi
    printf '%s\t%s\t%s\t%s\n' "$key" "$platform" "$model_id" "$id" >> "$tmpdir/gone-managed.tsv"
  done <<<"$(managed_rows)"
}

in_feed_pool() {
  jq -e --arg p "$1" --arg m "$2" 'any(.[]; .platform == $p and .modelId == $m)' \
    "$tmpdir/candidates.json" >/dev/null
}

delete_missing_managed_rows() {
  local key id
  while IFS=$'\t' read -r key id; do
    [ -n "$key" ] || continue
    n_cleanups=$((n_cleanups + 1))
    managed_reject "$key" "no longer in GET /api/models (deleted in the dashboard)"
  done < "$tmpdir/missing-managed.tsv"
}

# The catalog lists this model now, so drop our 'user' row: its catalog row is already
# in place, which is what made applied_has_model true.
delete_handed_over_rows() {
  local key platform model_id id
  while IFS=$'\t' read -r key platform model_id id; do
    [ -n "$key" ] || continue
    if ! verify_managed_row "$key" "$platform" "$model_id" "$id" "custom"; then
      continue
    fi
    delete_model_row "$id" "$key" "the catalog now lists it; it returns as source=catalog on the next gateway start"
    managed_remove "$key"
    n_handovers=$((n_handovers + 1))
  done < "$tmpdir/handover-managed.tsv"
}

delete_gone_from_feed_rows() {
  local planned key platform model_id id
  planned="$(wc -l < "$tmpdir/gone-managed.tsv")"
  if [ "$planned" -gt 5 ]; then
    abort "planning to drop $planned managed models as gone from the feeds (>5); refusing to delete any of them"
  fi
  while IFS=$'\t' read -r key platform model_id id; do
    [ -n "$key" ] || continue
    if ! verify_managed_row "$key" "$platform" "$model_id" "$id" "custom"; then
      continue
    fi
    delete_model_row "$id" "$key" "gone from the external feeds"
    managed_remove "$key"
    n_cleanups=$((n_cleanups + 1))
  done < "$tmpdir/gone-managed.tsv"
}

# ------------------------------------- step 3: patch existing catalog rows ----
# One line per catalog row a feed knows about: id, platform, modelId, contextWindow,
# external contextWindow, tools gap.
plan_catalog_patches() {
  jq -r --slurpfile cands "$tmpdir/candidates.json" '
    ($cands[0] | map({key: "\(.platform):\(.modelId)", value: .}) | from_entries) as $ext
    | .[]
    | select(.source == "catalog" and .endpointScope == null)
    | ("\(.platform):\(.modelId)") as $key
    | ($ext[$key] // null) as $cand
    | select($cand != null)
    | [
        .id,
        .platform,
        .modelId,
        (.contextWindow // "null"),
        ($cand.contextWindow // 0),
        (.enabled == true and .supportsTools == false and ($cand.supportsTools == true))
      ]
    | @tsv
  ' "$tmpdir/models.json" > "$tmpdir/catalog-patches.tsv"
}

patch_catalog_rows() {
  plan_catalog_patches
  patch_catalog_context_windows
  patch_catalog_tools_support
}

# Missing window only: a window the catalog set is left to the catalog, and a smaller
# feed number is never allowed to shrink it.
needs_context_patch() {
  case "$1" in
    '' | null | 0) return 0 ;;
    *) return 1 ;;
  esac
}

patch_catalog_context_windows() {
  local id platform model_id context_window ext_ctx tools_gap
  while IFS=$'\t' read -r id platform model_id context_window ext_ctx tools_gap; do
    [ -n "$id" ] || continue
    if ! needs_context_patch "$context_window" || [ "$ext_ctx" -le 0 ]; then
      continue
    fi
    log_action "$platform/$model_id (#$id) contextWindow $context_window -> $ext_ctx"
    if [ "$apply" -eq 0 ]; then
      continue
    fi
    # No pending entry: a context write is a single idempotent field, unlike a tools
    # flip that leaves the row claiming something unproven.
    patch_model "$id" "patch context $platform/$model_id" "{\"contextWindow\": $ext_ctx}"
    n_ctx_patched=$((n_ctx_patched + 1))
  done < "$tmpdir/catalog-patches.tsv"
}

patch_catalog_tools_support() {
  local id platform model_id context_window ext_ctx tools_gap key outcome
  while IFS=$'\t' read -r id platform model_id context_window ext_ctx tools_gap; do
    [ -n "$id" ] || continue
    if [ "$tools_gap" != "true" ]; then
      continue
    fi
    key="$(managed_key "$platform" "$model_id")"
    if on_probe_cooldown "$key"; then
      n_skipped=$((n_skipped + 1))
      log_note "skipped tools probe for $key (#$id): probes.json cooldown"
      continue
    fi
    log_action "$key (#$id) supportsTools=true, gated on a live tool probe"
    if [ "$apply" -eq 0 ]; then
      continue
    fi
    write_pending "patch_tools" "$id" "$platform" "$model_id"
    patch_model "$id" "patch tools $key" '{"supportsTools": true}'
    probe_tools "$platform" "$model_id"
    outcome="$TOOLS_OUTCOME"
    apply_catalog_tools_outcome "$key" "$id" "$outcome"
    clear_pending
  done < "$tmpdir/catalog-patches.tsv"
}

apply_catalog_tools_outcome() {
  local key=$1 id=$2 outcome=$3
  case "$outcome" in
    ok)
      clear_probe_record "$key"
      n_tools_patched=$((n_tools_patched + 1))
      log_line "PATCHED $key (#$id): supportsTools=true confirmed ($probe_detail)"
      ;;
    unsupported)
      patch_model "$id" "rollback tools $key" '{"supportsTools": false}'
      record_probe "$key" "tools_unsupported"
      log_line "$key (#$id): tools unsupported ($probe_detail); supportsTools rolled back"
      ;;
    *)
      patch_model "$id" "rollback tools $key" '{"supportsTools": false}'
      record_probe "$key" "inconclusive"
      log_line "$key (#$id): tool probe inconclusive ($probe_detail); supportsTools rolled back"
      ;;
  esac
}

# ------------- step 4: re-probe managed entries a previous pass left undone ---------
# A managed row is re-probed when it owes strikes (inconclusiveCount > 0) or when it sits
# disabled on the strength of an inconclusive probe. auth (401/403/429), quota and
# gateway_gap go through disable_inconclusive_row, which disables the row and records
# "inconclusive" in probes.json without bumping inconclusiveCount, so the count alone
# cannot tell those models (google/gemini-helium #714 among them) from one someone
# switched off by hand in the dashboard: the probes.json record is what separates them,
# and it is what keeps a manual disable untouched while --force retries the rest.
reprobe_managed_rows() {
  fetch_model_rows
  local key platform model_id id count enabled _supports_tools probe_result needs_reprobe
  while IFS=$'\t' read -r key platform model_id id count; do
    [ -n "$key" ] || continue
    if ! jq -e --argjson id "$id" 'any(.[]; .id == $id and .source == "custom")' "$tmpdir/models.json" > /dev/null; then
      managed_reject "$key" "no longer a custom row in GET /api/models"
      continue
    fi
    IFS=$'\t' read -r enabled _supports_tools <<<"$(model_row_flags "$id")"
    probe_result="$(jq -r --arg k "$key" '.[$k].result // ""' <<<"$probes")"
    needs_reprobe=0
    if [ "$count" -gt 0 ] || { [ "$enabled" = "false" ] && [ "$probe_result" = "inconclusive" ]; }; then
      needs_reprobe=1
    fi
    if [ "$needs_reprobe" -eq 0 ]; then
      continue
    fi
    if on_probe_cooldown "$key"; then
      n_skipped=$((n_skipped + 1))
      log_note "skipped re-probe of $key: probes.json cooldown"
      continue
    fi
    log_action "re-probe $key (#$id), inconclusiveCount=$count enabled=$enabled lastProbe=${probe_result:-none}"
    if [ "$apply" -eq 0 ]; then
      continue
    fi
    write_pending "reprobe_enable" "$id" "$platform" "$model_id"
    reprobe_one_managed_row "$key" "$id" "$platform" "$model_id"
    clear_pending
  done <<<"$(managed_rows)"
}

reprobe_one_managed_row() {
  local key=$1 id=$2 platform=$3 model_id=$4 enabled supports_tools
  IFS=$'\t' read -r enabled supports_tools <<<"$(model_row_flags "$id")"
  # The router skips rows with enabled = 0, so probing has to enable the row first.
  if [ "$enabled" = "false" ]; then
    patch_model "$id" "enable $key" '{"enabled": true}'
  fi
  probe_reachability "$id"
  handle_reprobe_reachability "$key" "$id" "$platform" "$model_id"
}

handle_reprobe_reachability() {
  local key=$1 id=$2 platform=$3 model_id=$4
  case "$REACH_OUTCOME" in
    ok) reprobe_tools_on_reachable_row "$key" "$id" "$platform" "$model_id" ;;
    permanent)
      delete_model_row "$id" "$key" "model permanently unavailable ($probe_detail)"
      managed_reject "$key" "permanent model failure: $probe_detail"
      ;;
    *) handle_unreachable_row "$key" "$id" ;;
  esac
}

# A row this gateway cannot even try (no enabled key, no provider) is left exactly as
# it is: disabling it would hide a model whose only problem is our own configuration.
handle_unreachable_row() {
  local key=$1 id=$2
  if [ "$PROBE_CAUSE" = "config_gap" ]; then
    log_line "$key (#$id): left for the next pass ($probe_detail)"
    return 0
  fi
  disable_inconclusive_row "$key" "$id" "$PROBE_CAUSE" "$probe_detail"
}

reprobe_tools_on_reachable_row() {
  local key=$1 id=$2 platform=$3 model_id=$4
  n_reprobed=$((n_reprobed + 1))
  if [ "$(external_supports_tools "$platform" "$model_id")" != "true" ]; then
    set_inconclusive_count "$key" 0
    clear_probe_record "$key"
    log_line "re-probe $key (#$id): reachable; the feeds do not claim tools"
    return 0
  fi
  probe_tools "$platform" "$model_id"
  case "$TOOLS_OUTCOME" in
    ok)
      set_inconclusive_count "$key" 0
      clear_probe_record "$key"
      log_line "re-probe $key (#$id): reachable with tools ($probe_detail)"
      ;;
    unsupported)
      patch_model "$id" "tools off $key" '{"supportsTools": false}'
      record_probe "$key" "tools_unsupported"
      set_inconclusive_count "$key" 0
      log_line "re-probe $key (#$id): reachable, tools unsupported ($probe_detail)"
      ;;
    *)
      disable_inconclusive_row "$key" "$id" "$PROBE_CAUSE" "tool probe inconclusive ($probe_detail)"
      ;;
  esac
}

# A 401/403/429, a key/config gap or an upstream 404 (no endpoint serving the model, or
# the provider's data policy) is our or the provider's problem, not the model's, so only a
# server error, a timeout or a route mismatch counts toward retiring a managed row.
disable_inconclusive_row() {
  local key=$1 id=$2 cause=$3 why=$4
  patch_model "$id" "disable $key" '{"enabled": false}'
  record_probe "$key" "inconclusive"
  n_disabled=$((n_disabled + 1))
  log_line "$key (#$id): $why; left disabled for the next pass"
  case "$cause" in
    server | timeout | route_mismatch)
      bump_inconclusive_count "$key"
      retire_after_repeated_inconclusive "$key" "$id"
      ;;
  esac
}

retire_after_repeated_inconclusive() {
  local key=$1 id=$2 count
  count="$(inconclusive_count_of "$key")"
  if [ "$count" -ge 3 ]; then
    delete_model_row "$id" "$key" "$count inconclusive probes"
    managed_reject "$key" "inconclusive x$count"
  fi
}

# ---------------------------------- step 5: add free models the catalog lacks -
# One line per candidate to add: platform, modelId, displayName, contextWindow,
# supportsVision, supportsTools.
plan_missing_models() {
  fetch_model_rows
  jq -r --slurpfile cands "$tmpdir/candidates.json" \
    --slurpfile applied "$tmpdir/catalog-applied.json" \
    --argjson managed_keys "$(jq -c '.managed | keys' <<<"$managed")" \
    --argjson rejected_keys "$(jq -c '(.rejected // {}) | keys' <<<"$managed")" '
    ($applied[0].models // [] | map("\(.platform):\(.modelId)")) as $catalog_keys
    | [.[] | "\(.platform):\(.modelId)"] as $gateway_keys
    | $cands[0][] as $cand
    # Hand-over guard: never re-add a model the applied catalog already owns, or step 2
    # would delete it again on the next pass.
    | select(("\($cand.platform):\($cand.modelId)") | IN($catalog_keys[]) | not)
    | select(("\($cand.platform):\($cand.modelId)") | IN($gateway_keys[]) | not)
    | select("\($cand.platform)/\($cand.modelId)" | IN($managed_keys[]) | not)
    | select("\($cand.platform)/\($cand.modelId)" | IN($rejected_keys[]) | not)
    | [$cand.platform, $cand.modelId, $cand.displayName, ($cand.contextWindow // 0),
       $cand.supportsVision, $cand.supportsTools]
    | @tsv
  ' "$tmpdir/models.json" > "$tmpdir/add-candidates.tsv"
}

add_missing_models() {
  plan_missing_models
  local platform model_id display_name context_window supports_vision supports_tools
  while IFS=$'\t' read -r platform model_id display_name context_window supports_vision supports_tools; do
    [ -n "$platform" ] || continue
    if on_probe_cooldown "$(managed_key "$platform" "$model_id")"; then
      n_skipped=$((n_skipped + 1))
      continue
    fi
    log_action "add $platform/$model_id (tools=$supports_tools context=$context_window)"
    if [ "$apply" -eq 0 ]; then
      continue
    fi
    add_one_model "$platform" "$model_id" "$display_name" "$context_window" "$supports_vision" "$supports_tools"
  done < "$tmpdir/add-candidates.tsv"
}

add_one_model() {
  local platform=$1 model_id=$2 display_name=$3 context_window=$4 supports_vision=$5 supports_tools=$6
  local body_file="$tmpdir/add-body.json" key id
  write_pending "post_add" 0 "$platform" "$model_id"
  jq -n --arg platform "$platform" --arg modelId "$model_id" --arg displayName "$display_name" \
    --argjson contextWindow "$context_window" --argjson supportsVision "$supports_vision" \
    --argjson supportsTools "$supports_tools" \
    '{platform: $platform, modelId: $modelId, displayName: $displayName,
      contextWindow: (if $contextWindow > 0 then $contextWindow else null end),
      supportsVision: $supportsVision, supportsTools: $supportsTools}' > "$body_file"
  api_send POST "add $platform/$model_id" "$tmpdir/add-response.json" "/api/models" "$body_file"
  id="$(jq -er '.id' "$tmpdir/add-response.json")" || abort "add of $platform/$model_id returned no id"

  # Track the row before probing: an interrupted probe has to stay findable.
  managed_add "$id" "$platform" "$model_id"
  key="$(managed_key "$platform" "$model_id")"
  n_added=$((n_added + 1))
  probe_added_model "$key" "$id" "$platform" "$model_id" "$supports_tools"
  clear_pending
  log_line "added $key (#$id)"
}

probe_added_model() {
  local key=$1 id=$2 platform=$3 model_id=$4 supports_tools=$5
  probe_reachability "$id"
  case "$REACH_OUTCOME" in
    ok) probe_added_model_tools "$key" "$id" "$platform" "$model_id" "$supports_tools" ;;
    permanent)
      delete_model_row "$id" "$key" "unusable right after being added ($probe_detail)"
      managed_reject "$key" "permanent model failure: $probe_detail"
      ;;
    *) handle_unreachable_row "$key" "$id" ;;
  esac
}

probe_added_model_tools() {
  local key=$1 id=$2 platform=$3 model_id=$4 supports_tools=$5
  if [ "$supports_tools" != "true" ]; then
    set_inconclusive_count "$key" 0
    clear_probe_record "$key"
    return 0
  fi
  probe_tools "$platform" "$model_id"
  case "$TOOLS_OUTCOME" in
    ok)
      set_inconclusive_count "$key" 0
      clear_probe_record "$key"
      ;;
    unsupported)
      patch_model "$id" "tools off $key" '{"supportsTools": false}'
      record_probe "$key" "tools_unsupported"
      set_inconclusive_count "$key" 0
      log_line "$key (#$id): reachable, tools unsupported ($probe_detail)"
      ;;
    *)
      disable_inconclusive_row "$key" "$id" "$PROBE_CAUSE" "tool probe inconclusive ($probe_detail)"
      ;;
  esac
}

main() {
  umask 077
  parse_args "$@"
  now_epoch="$(date -u +%s)"
  tmpdir="$(mktemp -d)"
  trap on_exit EXIT
  if [ "$apply" -eq 1 ]; then
    mkdir -p "$sync_dir"
    chmod 700 "$sync_dir"
  fi
  load_state

  wait_for_gateway
  login_admin "$gateway_url" "$admin_pass_file" "$tmpdir/auth.hdr" "$tmpdir"
  auth_hdr="$tmpdir/auth.hdr"
  if [ "$apply" -eq 1 ]; then
    prepare_client_auth_hdr
  fi

  recover_pending_run
  read_livez
  read_premium
  log_note "gateway uptime=${uptime_s}s catalog version=$applied_version tier=$applied_tier lastSyncMs=$last_sync_ms lastError=${last_error:-none}"
  stamp_gate

  fetch_feeds
  read_applied_catalog
  read_allowed_platforms
  build_candidates
  assert_feeds_cover_managed
  expire_rejected_entries

  reconcile_managed_rows
  patch_catalog_rows
  reprobe_managed_rows
  add_missing_models

  if [ "$apply" -eq 1 ]; then
    write_stamp
  fi
  finish_run
}

main "$@"
