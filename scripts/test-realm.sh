#!/usr/bin/env bash
# Realm tests (CLG-96): end-to-end checks of the token contract (LLD-PLT-03 §3.2), the
# clingrove-web client (K6) and admin-only tenant attributes (K2) against a live realm.
# Tokens come from the dev client clingrove-dev-cli (realm/dev), so dev content must be
# applied.
#
#   T1 doctor.a token: iss, aud, org_id, center_ids, roles, no MFA_REQUIRED, no realm_access, 300 s
#   T2 orgadmin.a token: roles ORG_ADMIN, no center_ids
#   T3 doctor.b token: org_id of org B
#   T4 password grant on clingrove-web is refused (unauthorized_client)
#   T5 auth request on clingrove-web without code_challenge is refused (no login form)
#   T6 auth request with an unknown redirect_uri is refused (Invalid parameter: redirect_uri)
#   T7 user profile: org_id and center_ids editable by admin only
#   T8 ORG_ADMIN, CENTER_ADMIN, DOCTOR include MFA_REQUIRED; browserFlow clingrove-browser
#   T9 super.dev token: roles ["SUPER_USER"], no org_id, no center_ids, aud clingrove-api
#
# Env:
#   KC_URL                 Keycloak base URL (default http://127.0.0.1:8180)
#   KC_ISSUER              expected iss (default $KC_URL/realms/clingrove)
#   CLINGROVE_WEB_BASE_URL web app base URL (default http://127.0.0.1:8080)
#   KC_DEV_USER_PASSWORD           seed-user password, or
#   KC_DEV_USER_PASSWORD_FILE      file holding it (default ../clingrove-infra/secrets/kc_dev_user_password)
#   CLINGROVE_KC_ADMIN_USER          admin user (default kcadmin)
#   CLINGROVE_KC_ADMIN_PASSWORD      admin password, or
#   CLINGROVE_KC_ADMIN_PASSWORD_FILE file holding it (default ../clingrove-infra/secrets/kc_admin)
#
# Passwords go to curl on stdin and tokens through mode-600 files, so neither appears in
# argv or output. Each check prints PASS/FAIL; exit 1 on any FAIL.
# Usage: make test   (stack running in clingrove-infra: make up)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

KC_URL="${KC_URL:-http://127.0.0.1:8180}"
REALM="clingrove"
KC_ISSUER="${KC_ISSUER:-http://127.0.0.1:8180/realms/$REALM}"
CLINGROVE_WEB_BASE_URL="${CLINGROVE_WEB_BASE_URL:-http://127.0.0.1:8080}"
KC_DEV_USER_PASSWORD_FILE="${KC_DEV_USER_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_dev_user_password}"
CLINGROVE_KC_ADMIN_USER="${CLINGROVE_KC_ADMIN_USER:-kcadmin}"
CLINGROVE_KC_ADMIN_PASSWORD_FILE="${CLINGROVE_KC_ADMIN_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_admin}"

OIDC="$KC_URL/realms/$REALM/protocol/openid-connect"

# Fixed dev UUIDs (realm/dev/10-dev.yaml).
ORG_A="3f6c2a1e-8b4d-4e7a-9c15-2d8e6f0a4b71"
CENTER_A1="c41b7e92-5d3a-4f6c-8e21-0a9d3b6f7c54"
ORG_B="9a2e5d7c-1f3b-4c8e-a6d2-7b9f0e3c5a18"

log() { echo "test-realm: $*"; }
die() { echo "test-realm: FAIL $*" >&2; exit 1; }

command -v jq >/dev/null || die "jq is not installed"
command -v curl >/dev/null || die "curl is not installed"

WORK_DIR="$(mktemp -d)"
chmod 700 "$WORK_DIR"
trap 'rm -rf "$WORK_DIR"' EXIT

# read_password <value> <file> <name>: the value if set, else the file contents.
read_password() {
  local value="$1" file="$2" name="$3"
  if [[ -z "$value" ]]; then
    [[ -r "$file" ]] || die "set $name or ${name}_FILE (default $file not readable)"
    value="$(cat "$file")"
  fi
  value="${value%$'\n'}"
  printf '%s' "${value%$'\r'}"
}

failures=0
pass() { log "PASS $*"; }
fail() { echo "test-realm: FAIL $*" >&2; failures=$((failures + 1)); }

# check <label> <file> <jq expr> <expected compact JSON>
check() {
  local label="$1" file="$2" expr="$3" expected="$4" actual
  actual="$(jq -c "$expr" "$WORK_DIR/$file" 2>/dev/null | tr -d '\r')" || actual="<jq error>"
  if [[ "$actual" == "$expected" ]]; then
    pass "$label: $expr = $actual"
  else
    fail "$label: $expr: expected $expected, got $actual"
  fi
}

# base64url-decode the JWT payload (field 2) of the token in $1 into $2.
jwt_payload() {
  local payload
  payload="$(cut -d. -f2 <"$1" | tr '_-' '/+' | tr -d '\r\n')"
  case $(( ${#payload} % 4 )) in
    2) payload="$payload==" ;;
    3) payload="$payload=" ;;
  esac
  printf '%s' "$payload" | base64 -d >"$2" 2>/dev/null || die "cannot decode JWT payload"
}

# --- Tokens via clingrove-dev-cli --------------------------------------------------------

DEV_PASSWORD="$(read_password "${KC_DEV_USER_PASSWORD:-}" "$KC_DEV_USER_PASSWORD_FILE" KC_DEV_USER_PASSWORD)"

# dev_token <username> <name>: decoded access-token payload in $WORK_DIR/<name>.json
dev_token() {
  local user="$1" name="$2" status
  status="$(printf '%s' "$DEV_PASSWORD" | curl -sS -o "$WORK_DIR/resp.json" -w '%{http_code}' \
      --data-urlencode "grant_type=password" \
      --data-urlencode "client_id=clingrove-dev-cli" \
      --data-urlencode "scope=openid" \
      --data-urlencode "username=$user" \
      --data-urlencode "password@-" \
      "$OIDC/token")" || die "token request for $user failed"
  [[ "$status" == "200" ]] ||
    die "token request for $user returned HTTP $status: $(jq -r '"\(.error // "") \(.error_description // "")"' "$WORK_DIR/resp.json" 2>/dev/null)"
  (umask 077 && jq -r '.access_token // empty' "$WORK_DIR/resp.json" >"$WORK_DIR/$name.jwt")
  rm -f "$WORK_DIR/resp.json"
  [[ -s "$WORK_DIR/$name.jwt" ]] || die "no access_token for $user"
  jwt_payload "$WORK_DIR/$name.jwt" "$WORK_DIR/$name.json"
  rm -f "$WORK_DIR/$name.jwt"
}

dev_token doctor.a@dev.local doctor-a
dev_token orgadmin.a@dev.local orgadmin-a
dev_token doctor.b@dev.local doctor-b
dev_token super.dev super-dev

# T1 doctor.a: full token contract.
check T1 doctor-a.json '.iss' "\"$KC_ISSUER\""
check T1 doctor-a.json '[.aud] | flatten | index("clingrove-api") != null' 'true'
check T1 doctor-a.json '.org_id' "\"$ORG_A\""
check T1 doctor-a.json '.center_ids' "[\"$CENTER_A1\"]"
check T1 doctor-a.json '.roles' '["DOCTOR"]'
check T1 doctor-a.json '[.. | strings | select(. == "MFA_REQUIRED")] | length' '0'
check T1 doctor-a.json 'has("realm_access")' 'false'
check T1 doctor-a.json '.exp - .iat' '300'

# T2 orgadmin.a: org-wide role, no centers.
check T2 orgadmin-a.json '.roles' '["ORG_ADMIN"]'
check T2 orgadmin-a.json 'has("center_ids")' 'false'

# T3 doctor.b: other tenant.
check T3 doctor-b.json '.org_id' "\"$ORG_B\""

# T9 super.dev: platform role (D-20), no tenant claims.
check T9 super-dev.json '.roles' '["SUPER_USER"]'
check T9 super-dev.json 'has("org_id")' 'false'
check T9 super-dev.json 'has("center_ids")' 'false'
check T9 super-dev.json '[.aud] | flatten | index("clingrove-api") != null' 'true'

# --- clingrove-web (K6) ------------------------------------------------------------------

# T4 no password login on clingrove-web.
printf '%s' "$DEV_PASSWORD" | curl -sS -o "$WORK_DIR/t4.json" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=clingrove-web" \
    --data-urlencode "username=doctor.a@dev.local" \
    --data-urlencode "password@-" \
    "$OIDC/token" || die "T4 token request failed"
unset DEV_PASSWORD
check T4 t4.json '.error' '"unauthorized_client"'
check T4 t4.json 'has("access_token")' 'false'

# auth_request <name> <redirect_uri> [extra curl args]: status, Location and body of
# the authorization endpoint (redirects are not followed). Accept-Language en: the realm
# default locale is ar, and the error text is asserted in English.
auth_request() {
  local name="$1" redirect="$2"
  shift 2
  curl -sS -G -o "$WORK_DIR/$name.body" -D "$WORK_DIR/$name.headers" -w '%{http_code}' \
    -H "Accept-Language: en" \
    --data-urlencode "client_id=clingrove-web" \
    --data-urlencode "response_type=code" \
    --data-urlencode "redirect_uri=$redirect" \
    --data-urlencode "scope=openid" \
    "$@" "$OIDC/auth" >"$WORK_DIR/$name.status" || die "$name auth request failed"
}
header_location() { { grep -i '^location:' "$WORK_DIR/$1.headers" || true; } | head -1 | cut -d' ' -f2- | tr -d '\r'; }
has_login_form() { grep -q 'kc-form-login\|name="password"' "$WORK_DIR/$1.body"; }

CALLBACK="$CLINGROVE_WEB_BASE_URL/callback"
# Any valid S256 challenge (43 base64url chars); the code is never exchanged.
CHALLENGE="E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"

# T5 PKCE required: no code_challenge -> error, no login form.
auth_request t5 "$CALLBACK"
t5_status="$(cat "$WORK_DIR/t5.status")"
t5_location="$(header_location t5)"
if has_login_form t5; then
  fail "T5: login form shown without code_challenge (HTTP $t5_status)"
elif [[ "$t5_status" == 302 && "$t5_location" == "$CALLBACK?"*"error=invalid_request"* ]]; then
  pass "T5: no code_challenge -> redirect with error=invalid_request"
elif [[ "$t5_status" == 400 ]] && grep -qi 'code_challenge\|pkce' "$WORK_DIR/t5.body"; then
  pass "T5: no code_challenge -> HTTP 400 error page"
else
  fail "T5: expected an error for missing code_challenge, got HTTP $t5_status location '$t5_location'"
fi

# T6 exact return addresses: unknown redirect_uri -> error page.
auth_request t6 "https://evil.example/cb" \
  --data-urlencode "code_challenge=$CHALLENGE" \
  --data-urlencode "code_challenge_method=S256"
t6_status="$(cat "$WORK_DIR/t6.status")"
t6_location="$(header_location t6)"
if has_login_form t6; then
  fail "T6: login form shown for redirect_uri https://evil.example/cb (HTTP $t6_status)"
elif [[ "$t6_location" == https://evil.example* ]]; then
  fail "T6: redirected to https://evil.example"
elif grep -q 'Invalid parameter: redirect_uri' "$WORK_DIR/t6.body"; then
  pass "T6: redirect_uri https://evil.example/cb -> \"Invalid parameter: redirect_uri\" (HTTP $t6_status)"
else
  fail "T6: expected \"Invalid parameter: redirect_uri\", got HTTP $t6_status"
fi

# --- Admin API ---------------------------------------------------------------------------

ADMIN_PASSWORD="$(read_password "${CLINGROVE_KC_ADMIN_PASSWORD:-}" "$CLINGROVE_KC_ADMIN_PASSWORD_FILE" CLINGROVE_KC_ADMIN_PASSWORD)"
status="$(printf '%s' "$ADMIN_PASSWORD" | curl -sS -o "$WORK_DIR/token.json" -w '%{http_code}' \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=admin-cli" \
    --data-urlencode "username=$CLINGROVE_KC_ADMIN_USER" \
    --data-urlencode "password@-" \
    "$KC_URL/realms/master/protocol/openid-connect/token")" ||
  die "admin token request to $KC_URL failed"
unset ADMIN_PASSWORD
[[ "$status" == "200" ]] ||
  die "admin token request returned HTTP $status: $(jq -r '"\(.error // "") \(.error_description // "")"' "$WORK_DIR/token.json" 2>/dev/null)"
AUTH_HEADER="$WORK_DIR/auth-header"
(umask 077 && printf 'Authorization: Bearer %s\n' "$(jq -r '.access_token // empty' "$WORK_DIR/token.json" | tr -d '\r')" >"$AUTH_HEADER")
rm -f "$WORK_DIR/token.json"

api() { curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM$1" >"$WORK_DIR/$2" || die "GET /admin/realms/$REALM$1 failed"; }

# T7 org_id / center_ids admin-only (K2).
api /users/profile profile.json
for attr in org_id center_ids; do
  check T7 profile.json ".attributes[] | select(.name == \"$attr\") | .permissions.edit" '["admin"]'
done

# T8 MFA_REQUIRED composites (K5) and browser flow.
for role in ORG_ADMIN CENTER_ADMIN DOCTOR; do
  api "/roles/$role/composites" "composites-$role.json"
  check T8 "composites-$role.json" '[.[].name] | index("MFA_REQUIRED") != null' 'true'
done
api "" realm.json
check T8 realm.json '.browserFlow' '"clingrove-browser"'

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS all realm tests"
