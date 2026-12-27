# Shared helpers for the freellmapi admin-API scripts (01_keys-sync.sh, 02_models-sync.sh).
# default.nix concatenates this file ahead of each script so writeShellApplication's shellcheck
# sees one script and there is no SC1091 (source not found).
# Helpers stay stateless: every path they touch is a parameter, only SCRIPT_NAME
# (set by the calling script) names the message prefix, and LAST_FAIL_MSG carries the
# text of the last failure out to the calling script's EXIT trap.

# Text of the last fail(), for the calling script's EXIT trap. Initialized here so a
# set -u script reads "" instead of failing when nothing has gone wrong yet. It is only
# read by 02_models-sync.sh, from the shell this file is concatenated into, so it is
# exported: that is how shellcheck is told "used externally" (SC2034), and a top-of-file
# disable directive would not work because writeShellApplication's prologue commands come
# ahead of this text in the generated script.
export LAST_FAIL_MSG=""

fail() {
  LAST_FAIL_MSG="$*"
  echo "${SCRIPT_NAME:-freellmapi}: $*" >&2
  exit 1
}

# curl with the status code captured; anything but 200/201 is a failure.
http_ok() {
  local what=$1 out=$2 status msg
  shift 2
  status="$(curl -sS -o "$out" -w '%{http_code}' "$@")" || fail "$what request failed"
  if [ "$status" -eq 401 ] && [ "$what" = "login" ]; then
    fail "login failed with HTTP 401 (existing database may have a manually created admin account)"
  fi
  if [ "$status" -eq 200 ] || [ "$status" -eq 201 ]; then
    return 0
  fi
  # The gateway answers failures as {"error": {"message": ...}}; a non-JSON body (a proxy
  # error page, an empty reply) leaves msg empty, so the bare status line is still reported.
  msg="$(jq -r '(.error.message // .message // "") | tostring | .[0:200]' "$out" 2>/dev/null || true)"
  if [ -n "$msg" ]; then
    fail "$what failed with HTTP $status: $msg"
  fi
  fail "$what failed with HTTP $status"
}

# Log in as the seeded admin (the email 00_prepare.sh puts in config.json) and write the
# request header curl consumes via -H @file. chmod 600 keeps the bearer token out of other users' reach.
login_admin() {
  local base=$1 admin_pass_file=$2 auth_hdr_out=$3 tmpdir=$4
  local login_body="$tmpdir/login.json" login_resp="$tmpdir/login-response.json"

  jq -n --rawfile pw "$admin_pass_file" \
    '{email: "admin@example.com", password: ($pw | rtrimstr("\n"))}' > "$login_body"
  chmod 600 "$login_body"
  http_ok login "$login_resp" \
    -H 'Content-Type: application/json' \
    --data-binary "@$login_body" \
    "$base/api/auth/login"

  jq -er 'if (.token // "") != "" then "Authorization: Bearer \(.token)" else empty end' \
    "$login_resp" > "$auth_hdr_out" || fail "login response has no token"
  chmod 600 "$auth_hdr_out"
}
