# Execution stage: systemd ExecStartPost for freellmapi.service. It talks to the backend on 127.0.0.1:4001 directly, before freellmapi-proxy (the socket-activated public port 4000) accepts any client traffic.
# Offline/localhost only: every request goes to the backend container, never to a provider or the internet.
# Reconciles a freshly started gateway: wait for /api/ping, export the client api-key file for local harnesses, delete stale sync:* rows removed from ai-keys.yaml, and assert every enabled key stays on an allowlisted platform.
# auth-lib.sh (fail, http_ok, login_admin) is concatenated ahead of this file by default.nix.
# Usage: freellmapi-keys-sync <base_url_without_v1> <admin_pass.file> <api_key_out.file> <config.json> [platforms_json]
SCRIPT_NAME="freellmapi-keys-sync"
base="${1%/}"
admin_pass=$2
api_key_out=$3
config_json=$4
platforms_json="${5:-}"

tmpdir=""
tmp_key=""
removed=0
trap '[ -z "$tmpdir" ] || rm -rf "$tmpdir"; [ -z "$tmp_key" ] || rm -f "$tmp_key"' EXIT

# Readiness gate: freellmapi-proxy starts on first connection, so wait for the backend before returning.
wait_for_gateway() {
  for _attempt in {1..60}; do
    if curl -fs -o /dev/null --max-time 2 "$base/api/ping"; then
      return 0
    fi
    sleep 1
  done
  fail "gateway did not answer $base/api/ping after 60 attempts"
}

# Export the unified key: freellmapi auto-generates unified_api_key and has no setter API.
write_client_api_key() {
  local api_resp="$tmpdir/api-key.json"
  local out_dir
  out_dir="$(dirname "$api_key_out")"
  http_ok "API key" "$api_resp" \
    -H "@$tmpdir/auth.hdr" \
    "$base/api/settings/api-key"

  mkdir -p "$out_dir"
  chmod 700 "$out_dir"
  tmp_key="$(mktemp "$out_dir/.api-key.XXXXXX")"
  jq -er '.apiKey' "$api_resp" > "$tmp_key" \
    || fail "API key response has no apiKey"
  chmod 600 "$tmp_key"
  mv -f "$tmp_key" "$api_key_out"
  tmp_key=""
}

# FREEAPI_CONFIG_PATH only upserts keys, so delete removed YAML keys here; "disabled" and manual/custom UI rows stay untouched.
delete_stale_sync_keys() {
  local remote_keys="$tmpdir/remote-keys.json"
  local stale_ids id
  http_ok "keys list" "$remote_keys" \
    -H "@$tmpdir/auth.hdr" \
    "$base/api/keys"

  stale_ids="$(jq -r --slurpfile cfg "$config_json" '
    ($cfg[0].keys // []
      | map(select((.label // "") | startswith("sync:")) | [.platform, .label])) as $keep
    | .[]
    | select((.label // "") | startswith("sync:"))
    | select(.baseUrl == null)
    | select(([.platform, .label] as $id | ($keep | any(. == $id))) | not)
    | .id
  ' "$remote_keys")"

  while IFS= read -r id; do
    [ -n "$id" ] || continue
    http_ok "delete key $id" "$tmpdir/delete-$id.json" \
      -X DELETE \
      -H "@$tmpdir/auth.hdr" \
      "$base/api/keys/$id"
    removed=$((removed + 1))
  done <<< "$stale_ids"
}

# Guard against keys enabled through the UI on platforms this instance is not allowed to run.
assert_allowed_platforms() {
  local keys="$tmpdir/final-keys.json" extra
  http_ok "keys list" "$keys" -H "@$tmpdir/auth.hdr" "$base/api/keys"
  extra="$(jq -r --argjson allowed "$platforms_json" \
    '[.[] | select(.enabled).platform] - $allowed | unique | join(" ")' "$keys")"
  [ -z "$extra" ] || fail "platforms not allowed in this instance: $extra"
}

main() {
  umask 077
  tmpdir="$(mktemp -d)"
  wait_for_gateway
  login_admin "$base" "$admin_pass" "$tmpdir/auth.hdr" "$tmpdir"
  write_client_api_key
  delete_stale_sync_keys
  if [ -n "$platforms_json" ]; then
    assert_allowed_platforms
  fi
  echo "${SCRIPT_NAME}: updated (removed=$removed)"
}

main "$@"
