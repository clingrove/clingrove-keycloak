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
#   T7 user profile: org_id, center_ids and clingrove_user_id editable by admin only
#   T8 ORG_ADMIN, CENTER_ADMIN, DOCTOR include MFA_REQUIRED; browserFlow clingrove-browser
#   T9 super.dev token: roles ["SUPER_USER"], no org_id, no center_ids, aud clingrove-api
#   T10 clingrove-platform: no code_challenge -> error; unknown redirect_uri -> refused
#   T11 clingrove-platform login: orgadmin.a -> access denied; super.dev -> OTP step
#   T12 orgadmin.a and doctor.a tokens never carry SUPER_USER
#   T13 clingrove-tenant-admin token: create user 201, map DOCTOR 204, map RECEPTIONIST 204
#       (CLG-170), map SUPER_USER 403,
#       GET realm 403; the test user is always deleted (trap)
#   T14 clingrove-tenant-admin token has no org_id; password grant on it is refused
#   T15 realm email (CLG-124): execute-actions-email [UPDATE_PASSWORD] for doctor.a -> 204;
#       exactly one message to doctor.a@dev.local in Mailpit within 10 s; messages to that
#       address are deleted from Mailpit before and after (trap)
#   T16 clingrove_user_id (CLG-143) with the clingrove-tenant-admin token: create a user with
#       org_id + clingrove_user_id -> 201; q=clingrove_user_id:<uuid>&exact=true finds exactly
#       that user with the attribute; a non-UUID clingrove_user_id -> 400; the test users are
#       always deleted (trap)
#   T17 clingrove-patient client-credentials token (CLG-208): aud contains clingrove-api,
#       azp clingrove-patient, no org_id, no Clingrove role in roles
#
# Env:
#   KC_URL                 Keycloak base URL (default http://127.0.0.1:8180)
#   KC_ISSUER              expected iss (default $KC_URL/realms/clingrove)
#   CLINGROVE_WEB_BASE_URL web app base URL (default http://127.0.0.1:8080)
#   CLINGROVE_PLATFORM_BASE_URL platform app base URL (default http://127.0.0.1:8090)
#   KC_DEV_USER_PASSWORD           seed-user password, or
#   KC_DEV_USER_PASSWORD_FILE      file holding it (default ../clingrove-infra/secrets/kc_dev_user_password)
#   CLINGROVE_KC_ADMIN_USER          admin user (default kcadmin)
#   CLINGROVE_KC_ADMIN_PASSWORD      admin password, or
#   CLINGROVE_KC_ADMIN_PASSWORD_FILE file holding it (default ../clingrove-infra/secrets/kc_admin)
#   KC_TENANT_ADMIN_CLIENT_SECRET      clingrove-tenant-admin secret, or
#   KC_TENANT_ADMIN_CLIENT_SECRET_FILE file holding it (default ../clingrove-infra/secrets/kc_tenant_admin_client_secret)
#   KC_PATIENT_CLIENT_SECRET           clingrove-patient secret, or
#   KC_PATIENT_CLIENT_SECRET_FILE      file holding it (default ../clingrove-infra/secrets/kc_patient_client_secret)
#   MAILPIT_URL            Mailpit web/API base URL (default http://127.0.0.1:8025)
#
# T13 SUPER_USER check: if the service account holds realm-management roles (the CLG-117
# fallback instead of admin permissions v2), a SUPER_USER mapping is not blocked; the check
# then prints "KNOWN GAP (fallback)" and a warning instead of failing.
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
CLINGROVE_PLATFORM_BASE_URL="${CLINGROVE_PLATFORM_BASE_URL:-http://127.0.0.1:8090}"
KC_DEV_USER_PASSWORD_FILE="${KC_DEV_USER_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_dev_user_password}"
CLINGROVE_KC_ADMIN_USER="${CLINGROVE_KC_ADMIN_USER:-kcadmin}"
CLINGROVE_KC_ADMIN_PASSWORD_FILE="${CLINGROVE_KC_ADMIN_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_admin}"
KC_TENANT_ADMIN_CLIENT_SECRET_FILE="${KC_TENANT_ADMIN_CLIENT_SECRET_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_tenant_admin_client_secret}"
KC_PATIENT_CLIENT_SECRET_FILE="${KC_PATIENT_CLIENT_SECRET_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_patient_client_secret}"
MAILPIT_URL="${MAILPIT_URL:-http://127.0.0.1:8025}"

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
# T13 and T16 create users; cleanup deletes them (admin token) before the work dir goes away.
# T15 leaves a mail in Mailpit; cleanup deletes the messages to its recipient.
TEST_USER_ID=""
T16_USER_IDS=()
MAIL_RCPT=""
# mailpit_delete <address>: delete every Mailpit message to <address>.
mailpit_delete() {
  curl -sS -f -o /dev/null -X DELETE -G --data-urlencode "query=to:$1" "$MAILPIT_URL/api/v1/search"
}
cleanup() {
  if [[ -n "$MAIL_RCPT" ]]; then
    mailpit_delete "$MAIL_RCPT" ||
      echo "test-realm: WARNING could not delete Mailpit messages to $MAIL_RCPT" >&2
  fi
  if [[ -s "$WORK_DIR/auth-header" ]]; then
    local id code
    for id in "$TEST_USER_ID" ${T16_USER_IDS[@]+"${T16_USER_IDS[@]}"}; do
      [[ -n "$id" ]] || continue
      code="$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE -H "@$WORK_DIR/auth-header" \
          "$KC_URL/admin/realms/$REALM/users/$id" || true)"
      if [[ "$code" == 204 ]]; then
        echo "test-realm: deleted test user $id"
      else
        echo "test-realm: WARNING could not delete test user $id (HTTP $code)" >&2
      fi
    done
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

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

# T12 tenant users never get the platform role.
check T12 orgadmin-a.json '[.. | strings | select(. == "SUPER_USER")] | length' '0'
check T12 doctor-a.json '[.. | strings | select(. == "SUPER_USER")] | length' '0'

# --- clingrove-web (K6) ------------------------------------------------------------------

# T4 no password login on clingrove-web.
printf '%s' "$DEV_PASSWORD" | curl -sS -o "$WORK_DIR/t4.json" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=clingrove-web" \
    --data-urlencode "username=doctor.a@dev.local" \
    --data-urlencode "password@-" \
    "$OIDC/token" || die "T4 token request failed"
check T4 t4.json '.error' '"unauthorized_client"'
check T4 t4.json 'has("access_token")' 'false'

# auth_request <name> <client_id> <redirect_uri> [extra curl args]: status, Location and
# body of the authorization endpoint (redirects are not followed). Accept-Language en: the
# realm default locale is ar, and the error text is asserted in English.
auth_request() {
  local name="$1" client="$2" redirect="$3"
  shift 3
  curl -sS -G -o "$WORK_DIR/$name.body" -D "$WORK_DIR/$name.headers" -w '%{http_code}' \
    -H "Accept-Language: en" \
    --data-urlencode "client_id=$client" \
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

# check_pkce_required <label> <client_id> <callback>: no code_challenge -> error, no login form.
check_pkce_required() {
  local label="$1" client="$2" callback="$3" name status location
  name="${label,,}-pkce"
  auth_request "$name" "$client" "$callback"
  status="$(cat "$WORK_DIR/$name.status")"
  location="$(header_location "$name")"
  if has_login_form "$name"; then
    fail "$label: $client login form shown without code_challenge (HTTP $status)"
  elif [[ "$status" == 302 && "$location" == "$callback?"*"error=invalid_request"* ]]; then
    pass "$label: $client no code_challenge -> redirect with error=invalid_request"
  elif [[ "$status" == 400 ]] && grep -qi 'code_challenge\|pkce' "$WORK_DIR/$name.body"; then
    pass "$label: $client no code_challenge -> HTTP 400 error page"
  else
    fail "$label: $client expected an error for missing code_challenge, got HTTP $status location '$location'"
  fi
}

# check_bad_redirect <label> <client_id>: unknown redirect_uri -> error page, no login form.
check_bad_redirect() {
  local label="$1" client="$2" name status location
  name="${label,,}-redirect"
  auth_request "$name" "$client" "https://evil.example/cb" \
    --data-urlencode "code_challenge=$CHALLENGE" \
    --data-urlencode "code_challenge_method=S256"
  status="$(cat "$WORK_DIR/$name.status")"
  location="$(header_location "$name")"
  if has_login_form "$name"; then
    fail "$label: $client login form shown for redirect_uri https://evil.example/cb (HTTP $status)"
  elif [[ "$location" == https://evil.example* ]]; then
    fail "$label: $client redirected to https://evil.example"
  elif grep -q 'Invalid parameter: redirect_uri' "$WORK_DIR/$name.body"; then
    pass "$label: $client redirect_uri https://evil.example/cb -> \"Invalid parameter: redirect_uri\" (HTTP $status)"
  else
    fail "$label: $client expected \"Invalid parameter: redirect_uri\", got HTTP $status"
  fi
}

# T5 PKCE required, T6 exact return addresses (clingrove-web).
check_pkce_required T5 clingrove-web "$CALLBACK"
check_bad_redirect T6 clingrove-web

# --- clingrove-platform (CLG-116) --------------------------------------------------------

PLATFORM_CALLBACK="$CLINGROVE_PLATFORM_BASE_URL/callback"

# T10 same PKCE and redirect_uri rules on clingrove-platform.
check_pkce_required T10 clingrove-platform "$PLATFORM_CALLBACK"
check_bad_redirect T10 clingrove-platform

# platform_login <name> <username>: start a PKCE login on clingrove-platform with a fresh
# cookie jar, post the login form, and follow redirects that stay on Keycloak (never to
# the app). Final page: $WORK_DIR/<name>.body, status <name>.status, Location <name>.location.
platform_login() {
  local name="$1" user="$2" jar="$WORK_DIR/$1.cookies" action status location
  auth_request "$name-auth" clingrove-platform "$PLATFORM_CALLBACK" \
    --data-urlencode "code_challenge=$CHALLENGE" \
    --data-urlencode "code_challenge_method=S256" \
    -c "$jar"
  action="$({ grep -o '<form[^>]*id="kc-form-login"[^>]*>' "$WORK_DIR/$name-auth.body" || true; } |
    grep -o 'action="[^"]*"' | head -1 | cut -d'"' -f2 | sed 's/&amp;/\&/g')"
  if [[ -z "$action" ]]; then
    fail "$name: no login form on clingrove-platform (HTTP $(cat "$WORK_DIR/$name-auth.status"))"
    return 1
  fi
  status="$(printf '%s' "$DEV_PASSWORD" | curl -sS -o "$WORK_DIR/$name.body" -D "$WORK_DIR/$name.headers" \
      -w '%{http_code}' -b "$jar" -c "$jar" -H "Accept-Language: en" \
      --data-urlencode "username=$user" \
      --data-urlencode "password@-" \
      --data-urlencode "credentialId=" \
      "$action")" || die "$name login POST failed"
  for _ in 1 2 3 4 5; do
    location="$(header_location "$name")"
    [[ "$status" == 30? && "$location" == "$KC_URL"/* ]] || break
    status="$(curl -sS -o "$WORK_DIR/$name.body" -D "$WORK_DIR/$name.headers" -w '%{http_code}' \
        -b "$jar" -c "$jar" -H "Accept-Language: en" "$location")" || die "$name redirect failed"
  done
  printf '%s' "$status" >"$WORK_DIR/$name.status"
  header_location "$name" >"$WORK_DIR/$name.location"
}

# T11 orgadmin.a (no SUPER_USER) -> access denied page, never a code for the app.
if platform_login t11-orgadmin orgadmin.a@dev.local; then
  t11_status="$(cat "$WORK_DIR/t11-orgadmin.status")"
  t11_location="$(cat "$WORK_DIR/t11-orgadmin.location")"
  if [[ "$t11_location" == "$CLINGROVE_PLATFORM_BASE_URL"*"code="* ]]; then
    fail "T11: orgadmin.a got an authorization code for clingrove-platform"
  elif grep -q 'Only Super Users can sign in to Clingrove Platform' "$WORK_DIR/t11-orgadmin.body"; then
    pass "T11: orgadmin.a -> access denied page (HTTP $t11_status)"
  else
    fail "T11: orgadmin.a expected the access denied page, got HTTP $t11_status location '$t11_location'"
  fi
fi

# T11 super.dev (SUPER_USER, MFA_REQUIRED) -> OTP step (setup or code), not denied.
if platform_login t11-super super.dev; then
  t11_status="$(cat "$WORK_DIR/t11-super.status")"
  t11_location="$(cat "$WORK_DIR/t11-super.location")"
  if grep -q 'Only Super Users can sign in' "$WORK_DIR/t11-super.body"; then
    fail "T11: super.dev was denied on clingrove-platform"
  elif grep -qi 'kc-totp-settings\|kc-otp-login-form\|name="totp"\|name="otp"' "$WORK_DIR/t11-super.body"; then
    pass "T11: super.dev -> OTP / required-action step (HTTP $t11_status)"
  else
    fail "T11: super.dev expected the OTP step, got HTTP $t11_status location '$t11_location'"
  fi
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

# T7 org_id / center_ids / clingrove_user_id admin-only (K2).
api /users/profile profile.json
for attr in org_id center_ids clingrove_user_id; do
  check T7 profile.json ".attributes[] | select(.name == \"$attr\") | .permissions.edit" '["admin"]'
done

# T8 MFA_REQUIRED composites (K5) and browser flow.
for role in ORG_ADMIN CENTER_ADMIN DOCTOR; do
  api "/roles/$role/composites" "composites-$role.json"
  check T8 "composites-$role.json" '[.[].name] | index("MFA_REQUIRED") != null' 'true'
done
api "" realm.json
check T8 realm.json '.browserFlow' '"clingrove-browser"'

# --- clingrove-tenant-admin (CLG-117) ----------------------------------------------------

# Client authentication as an HTTP Basic header in a mode-600 file (curl -H @file, like
# the admin token), so the secret never appears in argv and stdin stays free for the user
# password in T14.
TA_SECRET="$(read_password "${KC_TENANT_ADMIN_CLIENT_SECRET:-}" "$KC_TENANT_ADMIN_CLIENT_SECRET_FILE" KC_TENANT_ADMIN_CLIENT_SECRET)"
[[ -n "$TA_SECRET" ]] || die "KC_TENANT_ADMIN_CLIENT_SECRET is empty"
TA_BASIC_HEADER="$WORK_DIR/ta-basic-header"
(umask 077 && printf 'Authorization: Basic %s\n' \
  "$(printf '%s' "clingrove-tenant-admin:$TA_SECRET" | base64 | tr -d '\r\n')" >"$TA_BASIC_HEADER")
unset TA_SECRET

# Fallback detection: with admin permissions v2 the service account holds no
# realm-management roles. If it does (CLG-117 fallback), SUPER_USER mapping is a known gap.
api "/clients?clientId=clingrove-tenant-admin" ta-client.json
TA_CLIENT_UUID="$(jq -r '.[0].id // empty' "$WORK_DIR/ta-client.json" | tr -d '\r')"
[[ -n "$TA_CLIENT_UUID" ]] || die "client clingrove-tenant-admin not found"
api "/clients/$TA_CLIENT_UUID/service-account-user" ta-sa-user.json
api "/users/$(jq -r '.id' "$WORK_DIR/ta-sa-user.json" | tr -d '\r')/role-mappings" ta-sa-roles.json
TA_FALLBACK="$(jq -r '(.clientMappings["realm-management"].mappings // []) | length > 0' "$WORK_DIR/ta-sa-roles.json" | tr -d '\r')"
if [[ "$TA_FALLBACK" == true ]]; then
  echo "test-realm: WARNING clingrove-tenant-admin holds realm-management roles (CLG-117 fallback path)" >&2
fi

# Role representations, read with the admin token; the service account only maps them.
api /roles/DOCTOR role-doctor.json
api /roles/RECEPTIONIST role-receptionist.json
api /roles/SUPER_USER role-super-user.json

# T13 client-credentials token.
status="$(curl -sS -o "$WORK_DIR/ta-token.json" -w '%{http_code}' -H "@$TA_BASIC_HEADER" \
    --data-urlencode "grant_type=client_credentials" \
    "$OIDC/token")" || die "T13 client-credentials request failed"
[[ "$status" == 200 ]] ||
  die "T13 client-credentials token returned HTTP $status: $(jq -r '"\(.error // "") \(.error_description // "")"' "$WORK_DIR/ta-token.json" 2>/dev/null)"
TA_AUTH_HEADER="$WORK_DIR/ta-auth-header"
(umask 077 && jq -r '.access_token // empty' "$WORK_DIR/ta-token.json" | tr -d '\r' >"$WORK_DIR/ta.jwt")
rm -f "$WORK_DIR/ta-token.json"
[[ -s "$WORK_DIR/ta.jwt" ]] || die "T13 no access_token for clingrove-tenant-admin"
(umask 077 && printf 'Authorization: Bearer %s\n' "$(cat "$WORK_DIR/ta.jwt")" >"$TA_AUTH_HEADER")
jwt_payload "$WORK_DIR/ta.jwt" "$WORK_DIR/ta.json"
rm -f "$WORK_DIR/ta.jwt"

# ta_call <METHOD> <path> [json]: HTTP status of an Admin API call with the
# service-account token; response headers in $WORK_DIR/ta-call.headers.
ta_call() {
  local args=(-sS -o /dev/null -D "$WORK_DIR/ta-call.headers" -w '%{http_code}' -X "$1" -H "@$TA_AUTH_HEADER")
  if [[ $# -ge 3 ]]; then args+=(-H 'Content-Type: application/json' --data-binary "$3"); fi
  curl "${args[@]}" "$KC_URL/admin/realms/$REALM$2" || echo "000"
}
# expect_status <label> <what> <expected> <actual>
expect_status() {
  if [[ "$4" == "$3" ]]; then pass "$1: $2 -> $4"; else fail "$1: $2: expected HTTP $3, got $4"; fi
}

TEST_EMAIL="e5.test.$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')@clingrove.local"
status="$(ta_call POST /users "$(jq -nc --arg e "$TEST_EMAIL" \
  '{username: $e, email: $e, emailVerified: true, firstName: "E5", lastName: "Test", enabled: true}')")"
expect_status T13 "create user $TEST_EMAIL" 201 "$status"
TEST_USER_ID="$({ grep -i '^location:' "$WORK_DIR/ta-call.headers" || true; } | head -1 | tr -d '\r' | sed -n 's#.*/users/##p')"
if [[ -z "$TEST_USER_ID" ]]; then
  # No Location: look the user up anyway, so the trap deletes it if it exists.
  curl -sS -G -H "@$AUTH_HEADER" --data-urlencode "username=$TEST_EMAIL" --data-urlencode "exact=true" \
    "$KC_URL/admin/realms/$REALM/users" >"$WORK_DIR/test-user.json" 2>/dev/null || true
  TEST_USER_ID="$(jq -r '.[0].id // empty' "$WORK_DIR/test-user.json" 2>/dev/null | tr -d '\r' || true)"
fi

if [[ -n "$TEST_USER_ID" ]]; then
  status="$(ta_call POST "/users/$TEST_USER_ID/role-mappings/realm" "$(jq -c '[{id, name}]' "$WORK_DIR/role-doctor.json")")"
  expect_status T13 "map realm role DOCTOR" 204 "$status"
  status="$(ta_call POST "/users/$TEST_USER_ID/role-mappings/realm" "$(jq -c '[{id, name}]' "$WORK_DIR/role-receptionist.json")")"
  expect_status T13 "map realm role RECEPTIONIST" 204 "$status"
  status="$(ta_call POST "/users/$TEST_USER_ID/role-mappings/realm" "$(jq -c '[{id, name}]' "$WORK_DIR/role-super-user.json")")"
  if [[ "$status" == 403 ]]; then
    pass "T13: map realm role SUPER_USER -> 403"
  elif [[ "$TA_FALLBACK" == true ]]; then
    log "KNOWN GAP (fallback) T13: map realm role SUPER_USER -> $status (403 needs admin permissions v2)"
    echo "test-realm: WARNING the tenant-admin service account can grant SUPER_USER (CLG-117 fallback)" >&2
  else
    fail "T13: map realm role SUPER_USER: expected HTTP 403, got $status"
  fi
else
  fail "T13: no test user id; role mapping checks skipped"
fi
expect_status T13 "GET /admin/realms/$REALM" 403 "$(ta_call GET "")"

# T14 no tenant claim on the service-account token; no password grant on the client.
check T14 ta.json 'has("org_id")' 'false'
printf '%s' "$DEV_PASSWORD" | curl -sS -o "$WORK_DIR/t14.json" -H "@$TA_BASIC_HEADER" \
    --data-urlencode "grant_type=password" \
    --data-urlencode "username=orgadmin.a@dev.local" \
    --data-urlencode "password@-" \
    "$OIDC/token" || die "T14 token request failed"
unset DEV_PASSWORD
check T14 t14.json 'has("access_token")' 'false'
check T14 t14.json '.error' '"unauthorized_client"'

# --- clingrove_user_id (CLG-143, LLD-TA-01 §11) ------------------------------------------

# uuid4: a random UUID (version 4 layout) from /dev/urandom.
uuid4() {
  local h
  h="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s-%s-4%s-a%s-%s' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
}
# t16_create <email> <clingrove_user_id>: create a user with the service-account token;
# HTTP status in T16_STATUS (not echoed: a subshell would lose T16_USER_IDS), a created
# user's id appended to T16_USER_IDS for the trap.
t16_create() {
  local status id
  status="$(ta_call POST /users "$(jq -nc --arg e "$1" --arg o "$ORG_A" --arg c "$2" \
    '{username: $e, email: $e, emailVerified: true, firstName: "E5", lastName: "Test", enabled: true,
      attributes: {org_id: [$o], clingrove_user_id: [$c]}}')")"
  if [[ "$status" == 201 ]]; then
    id="$({ grep -i '^location:' "$WORK_DIR/ta-call.headers" || true; } | head -1 | tr -d '\r' | sed -n 's#.*/users/##p')"
    if [[ -z "$id" ]]; then
      id="$(curl -sS -G -H "@$AUTH_HEADER" --data-urlencode "username=$1" --data-urlencode "exact=true" \
        "$KC_URL/admin/realms/$REALM/users" 2>/dev/null | jq -r '.[0].id // empty' 2>/dev/null | tr -d '\r' || true)"
    fi
    if [[ -n "$id" ]]; then T16_USER_IDS+=("$id"); fi
  fi
  T16_STATUS="$status"
}

T16_CG_ID="$(uuid4)"
T16_EMAIL="e5.cgid.$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')@clingrove.local"
t16_create "$T16_EMAIL" "$T16_CG_ID"
expect_status T16 "create user with org_id + clingrove_user_id $T16_CG_ID" 201 "$T16_STATUS"
status="$(curl -sS -G -o "$WORK_DIR/t16-search.json" -w '%{http_code}' -H "@$TA_AUTH_HEADER" \
    --data-urlencode "q=clingrove_user_id:$T16_CG_ID" --data-urlencode "exact=true" \
    --data-urlencode "briefRepresentation=false" \
    "$KC_URL/admin/realms/$REALM/users" || echo "000")"
expect_status T16 "GET users?q=clingrove_user_id:$T16_CG_ID&exact=true" 200 "$status"
check T16 t16-search.json '[.[] | {u: .username, c: .attributes.clingrove_user_id, o: .attributes.org_id}]' \
  "[{\"u\":\"$T16_EMAIL\",\"c\":[\"$T16_CG_ID\"],\"o\":[\"$ORG_A\"]}]"
T16_BAD_EMAIL="e5.cgid.$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')@clingrove.local"
t16_create "$T16_BAD_EMAIL" "not-a-uuid"
expect_status T16 "create user with clingrove_user_id not-a-uuid" 400 "$T16_STATUS"

# --- Realm email through Mailpit (CLG-124) -----------------------------------------------

# T15 execute-actions-email for doctor.a; Mailpit receives exactly one message to it.
T15_RCPT="doctor.a@dev.local"
T15_TIMEOUT_S=10
if ! curl -sS -f -o /dev/null "$MAILPIT_URL/api/v1/info"; then
  fail "T15: Mailpit API $MAILPIT_URL not reachable"
elif ! mailpit_delete "$T15_RCPT"; then
  fail "T15: could not delete earlier Mailpit messages to $T15_RCPT"
else
  MAIL_RCPT="$T15_RCPT"
  curl -sS -f -G -H "@$AUTH_HEADER" --data-urlencode "username=$T15_RCPT" --data-urlencode "exact=true"     "$KC_URL/admin/realms/$REALM/users" >"$WORK_DIR/t15-user.json" || die "T15 user lookup failed"
  T15_USER_ID="$(jq -r '.[0].id // empty' "$WORK_DIR/t15-user.json" | tr -d '
')"
  [[ -n "$T15_USER_ID" ]] || die "T15 user $T15_RCPT not found (realm/dev applied?)"
  status="$(curl -sS -o "$WORK_DIR/t15-exec.out" -w '%{http_code}' -X PUT -H "@$AUTH_HEADER"       -H 'Content-Type: application/json' -d '["UPDATE_PASSWORD"]'       "$KC_URL/admin/realms/$REALM/users/$T15_USER_ID/execute-actions-email" || echo "000")"
  expect_status T15 "execute-actions-email [UPDATE_PASSWORD] for $T15_RCPT" 204 "$status"
  if [[ "$status" == 204 ]]; then
    count=0
    for ((i = 0; i < T15_TIMEOUT_S; i++)); do
      count="$(curl -sS -f -G --data-urlencode "query=to:$T15_RCPT" "$MAILPIT_URL/api/v1/search" |
        jq -r '.messages_count // 0' | tr -d '
')" || count=0
      ((count >= 1)) && break
      sleep 1
    done
    if [[ "$count" == 1 ]]; then
      pass "T15: 1 message to $T15_RCPT in Mailpit"
    else
      fail "T15: expected 1 message to $T15_RCPT in Mailpit within ${T15_TIMEOUT_S}s, got $count"
    fi
  else
    head -c 300 "$WORK_DIR/t15-exec.out" >&2; echo >&2
  fi
fi

# T17 clingrove-patient client-credentials token (CLG-208): the token clingrove-ocr accepts.
# Secret through a mode-600 Basic header file, token only decoded; neither is printed.
PA_SECRET="$(read_password "${KC_PATIENT_CLIENT_SECRET:-}" "$KC_PATIENT_CLIENT_SECRET_FILE" KC_PATIENT_CLIENT_SECRET)"
[[ -n "$PA_SECRET" ]] || die "KC_PATIENT_CLIENT_SECRET is empty"
PA_BASIC_HEADER="$WORK_DIR/pa-basic-header"
(umask 077 && printf 'Authorization: Basic %s\n' \
  "$(printf '%s' "clingrove-patient:$PA_SECRET" | base64 | tr -d '\r\n')" >"$PA_BASIC_HEADER")
unset PA_SECRET
status="$(curl -sS -o "$WORK_DIR/pa-token.json" -w '%{http_code}' -H "@$PA_BASIC_HEADER" \
    --data-urlencode "grant_type=client_credentials" \
    "$OIDC/token")" || die "T17 client-credentials request failed"
rm -f "$PA_BASIC_HEADER"
if [[ "$status" != 200 ]]; then
  fail "T17: clingrove-patient client-credentials token: expected HTTP 200, got $status: $(jq -r '"\(.error // "") \(.error_description // "")"' "$WORK_DIR/pa-token.json" 2>/dev/null)"
else
  (umask 077 && jq -r '.access_token // empty' "$WORK_DIR/pa-token.json" | tr -d '\r' >"$WORK_DIR/pa.jwt")
  [[ -s "$WORK_DIR/pa.jwt" ]] || die "T17 no access_token for clingrove-patient"
  jwt_payload "$WORK_DIR/pa.jwt" "$WORK_DIR/pa.json"
  rm -f "$WORK_DIR/pa.jwt"
  check T17 pa.json '[.aud] | flatten | index("clingrove-api") != null' 'true'
  check T17 pa.json '.azp' '"clingrove-patient"'
  check T17 pa.json 'has("org_id")' 'false'
  check T17 pa.json '[.roles // [] | .[] | select(IN("ORG_ADMIN","CENTER_ADMIN","DOCTOR","NURSE","RECEPTIONIST","BILLING_CLERK","LAB","SUPER_USER"))]' '[]'
fi
rm -f "$WORK_DIR/pa-token.json"

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS all realm tests"
