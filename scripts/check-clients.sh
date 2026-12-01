#!/usr/bin/env bash
# Clients check (CLG-93, CLG-116): log in to the Keycloak Admin REST API and assert the
# clients clingrove-web (25-clients.yaml) and clingrove-platform (50-clients.yaml), and the
# platform login flow clingrove-platform-browser (40-flows.yaml).
#
# Env:
#   KC_URL                      Keycloak base URL (default http://127.0.0.1:8180)
#   CLINGROVE_WEB_BASE_URL      web app base URL (default http://127.0.0.1:8080)
#   CLINGROVE_PLATFORM_BASE_URL platform app base URL (default http://127.0.0.1:8090)
#   CLINGROVE_KC_ADMIN_USER          admin user (default kcadmin)
#   CLINGROVE_KC_ADMIN_PASSWORD      admin password, or
#   CLINGROVE_KC_ADMIN_PASSWORD_FILE file holding it (default ../clingrove-infra/secrets/kc_admin)
#
# The password goes to curl on stdin and the token through a mode-600 header file, so
# neither appears in argv or output.
# Usage: make test   (stack running in clingrove-infra: make up)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

KC_URL="${KC_URL:-http://127.0.0.1:8180}"
CLINGROVE_WEB_BASE_URL="${CLINGROVE_WEB_BASE_URL:-http://127.0.0.1:8080}"
CLINGROVE_PLATFORM_BASE_URL="${CLINGROVE_PLATFORM_BASE_URL:-http://127.0.0.1:8090}"
CLINGROVE_KC_ADMIN_USER="${CLINGROVE_KC_ADMIN_USER:-kcadmin}"
CLINGROVE_KC_ADMIN_PASSWORD_FILE="${CLINGROVE_KC_ADMIN_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_admin}"
REALM="clingrove"

log() { echo "check-clients: $*"; }
die() { echo "check-clients: FAIL $*" >&2; exit 1; }

command -v jq >/dev/null || die "jq is not installed"
command -v curl >/dev/null || die "curl is not installed"

WORK_DIR="$(mktemp -d)"
chmod 700 "$WORK_DIR"
AUTH_HEADER="$WORK_DIR/auth-header"
trap 'rm -rf "$WORK_DIR"' EXIT

if [[ -n "${CLINGROVE_KC_ADMIN_PASSWORD:-}" ]]; then
  password="$CLINGROVE_KC_ADMIN_PASSWORD"
elif [[ -r "$CLINGROVE_KC_ADMIN_PASSWORD_FILE" ]]; then
  password="$(cat "$CLINGROVE_KC_ADMIN_PASSWORD_FILE")"
else
  die "set CLINGROVE_KC_ADMIN_PASSWORD or CLINGROVE_KC_ADMIN_PASSWORD_FILE (default $CLINGROVE_KC_ADMIN_PASSWORD_FILE not readable)"
fi
password="${password%$'\n'}"
password="${password%$'\r'}"

status="$(printf '%s' "$password" | curl -sS -o "$WORK_DIR/token.json" -w '%{http_code}' \
    --data-urlencode "grant_type=password" \
    --data-urlencode "client_id=admin-cli" \
    --data-urlencode "username=$CLINGROVE_KC_ADMIN_USER" \
    --data-urlencode "password@-" \
    "$KC_URL/realms/master/protocol/openid-connect/token")" ||
  die "admin token request to $KC_URL failed"
unset password
[[ "$status" == "200" ]] ||
  die "admin token request returned HTTP $status: $(jq -r '"\(.error // "") \(.error_description // "")"' "$WORK_DIR/token.json" 2>/dev/null)"
token="$(jq -r '.access_token // empty' "$WORK_DIR/token.json" | tr -d '\r')"
rm -f "$WORK_DIR/token.json"
[[ -n "$token" ]] || die "no access_token in token response"
(umask 077 && printf 'Authorization: Bearer %s\n' "$token" >"$AUTH_HEADER")
unset token

api() { curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM${1:+/$1}" || die "GET /admin/realms/$REALM/$1 failed"; }

# fetch_client <clientId> <prefix>: writes <prefix>.json, <prefix>-default-scopes.json and
# <prefix>-optional-scopes.json.
fetch_client() {
  local id
  api "clients?clientId=$1" | jq 'first // {}' >"$WORK_DIR/$2.json"
  id="$(jq -r '.id // empty' "$WORK_DIR/$2.json" | tr -d '\r')"
  [[ -n "$id" ]] || die "client $1 not found"
  api "clients/$id/default-client-scopes" >"$WORK_DIR/$2-default-scopes.json"
  api "clients/$id/optional-client-scopes" >"$WORK_DIR/$2-optional-scopes.json"
}

fetch_client clingrove-web web
fetch_client clingrove-platform platform
api "" >"$WORK_DIR/realm.json"
api "authentication/flows" >"$WORK_DIR/flows.json"
api "authentication/flows/clingrove-platform-browser/executions" >"$WORK_DIR/platform-executions.json"

failures=0
# check <file> <jq path> <expected JSON value>
check() {
  local file="$1" path="$2" expected="$3" actual
  actual="$(jq -c "$path" "$WORK_DIR/$file" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $file $path = $actual"
  else
    echo "check-clients: FAIL $file $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

WEB="$CLINGROVE_WEB_BASE_URL"
PLATFORM="$CLINGROVE_PLATFORM_BASE_URL"

# clingrove-web (K6, HLD §8.2): public SPA, Authorization Code + PKCE S256, no BFF.
# Unchanged by CLG-116: no platform scope, no flow override, realm session settings.
check web.json '.name' '"Clingrove"'
check web.json '.protocol' '"openid-connect"'
check web.json '.enabled' 'true'
check web.json '.publicClient' 'true'
check web.json '.standardFlowEnabled' 'true'
check web.json '.implicitFlowEnabled' 'false'
check web.json '.directAccessGrantsEnabled' 'false'
check web.json '.serviceAccountsEnabled' 'false'
check web.json '.frontchannelLogout' 'true'
check web.json '.fullScopeAllowed' 'false'
check web.json '.attributes."pkce.code.challenge.method"' '"S256"'
# Exact return addresses only.
check web.json '.attributes."post.logout.redirect.uris"' "\"$WEB/*\""
check web.json '.redirectUris' "[\"$WEB/*\"]"
check web.json '.webOrigins' "[\"$WEB\"]"
check web.json '.attributes."client.session.idle.timeout" // ""' '""'
check web.json '.attributes."client.session.max.lifespan" // ""' '""'
check web.json '.authenticationFlowBindingOverrides // {}' '{}'
# aud clingrove-api through the clingrove-api scope; no "roles" scope, no SUPER_USER.
check web-default-scopes.json '[.[].name] | sort' '["acr","basic","clingrove-api","email","profile","web-origins"]'
check web-optional-scopes.json '[.[].name]' '[]'

# clingrove-platform (LLD-TA-01 §10.1, §11.1): public client for Super Users, PKCE S256.
check platform.json '.name' '"Clingrove Platform"'
check platform.json '.protocol' '"openid-connect"'
check platform.json '.enabled' 'true'
check platform.json '.publicClient' 'true'
check platform.json '.standardFlowEnabled' 'true'
check platform.json '.implicitFlowEnabled' 'false'
check platform.json '.directAccessGrantsEnabled' 'false'
check platform.json '.serviceAccountsEnabled' 'false'
check platform.json '.frontchannelLogout' 'true'
check platform.json '.fullScopeAllowed' 'false'
check platform.json '.attributes."pkce.code.challenge.method"' '"S256"'
# Exact return addresses only.
check platform.json '.attributes."post.logout.redirect.uris"' "\"$PLATFORM/*\""
check platform.json '.redirectUris' "[\"$PLATFORM/*\"]"
check platform.json '.webOrigins' "[\"$PLATFORM\"]"
# Short session (ASSUMPTION values).
check platform.json '.attributes."client.session.idle.timeout"' '"900"'
check platform.json '.attributes."client.session.max.lifespan"' '"28800"'
# Same scopes as clingrove-web (aud clingrove-api) plus clingrove-platform-roles (SUPER_USER).
check platform-default-scopes.json '[.[].name] | sort' '["acr","basic","clingrove-api","clingrove-platform-roles","email","profile","web-origins"]'
check platform-optional-scopes.json '[.[].name]' '[]'

# Flow binding: only clingrove-platform runs clingrove-platform-browser; the realm browser
# flow stays clingrove-browser.
platform_flow_id="$(jq -r '.[] | select(.alias == "clingrove-platform-browser") | .id' "$WORK_DIR/flows.json" | tr -d '\r')"
[[ -n "$platform_flow_id" ]] || die "flow clingrove-platform-browser not found"
check platform.json '.authenticationFlowBindingOverrides' "{\"browser\":\"$platform_flow_id\"}"
check realm.json '.browserFlow' '"clingrove-browser"'

# Platform flow tree, in order: "level | flow alias or provider | requirement".
# clingrove-browser steps inside a REQUIRED subflow (so cookie logins are checked too),
# then the Super User check.
EXPECTED_TREE='["0|clingrove-platform-login|REQUIRED","1|auth-cookie|ALTERNATIVE","1|clingrove-platform-forms|ALTERNATIVE","2|auth-username-password-form|REQUIRED","2|clingrove-platform-mfa-required|CONDITIONAL","3|conditional-user-role|REQUIRED","3|auth-otp-form|REQUIRED","2|clingrove-platform-mfa-optional|CONDITIONAL","3|conditional-user-role|REQUIRED","3|conditional-user-configured|REQUIRED","3|auth-otp-form|REQUIRED","0|clingrove-platform-super-user|CONDITIONAL","1|conditional-user-role|REQUIRED","1|deny-access-authenticator|REQUIRED"]'
check platform-executions.json '[.[] | "\(.level)|\(if .authenticationFlow then .displayName else .providerId end)|\(.requirement)"]' "$EXPECTED_TREE"

# check_config <subflow alias> <provider> <config alias> <jq projection> <expected JSON>:
# the config of the first <provider> execution after <subflow alias>.
check_config() {
  local flow="$1" provider="$2" alias="$3" projection="$4" expected="$5" config_id
  config_id="$(jq -r --arg f "$flow" --arg p "$provider" '
    (map(.displayName) | index($f)) as $i
    | [.[$i + 1:][] | select(.providerId == $p)] | first | .authenticationConfig // empty' \
    "$WORK_DIR/platform-executions.json" | tr -d '\r')"
  if [[ -z "$config_id" ]]; then
    echo "check-clients: FAIL $flow: no $provider config" >&2
    failures=$((failures + 1))
    return
  fi
  api "authentication/config/$config_id" >"$WORK_DIR/config-$alias.json"
  check "config-$alias.json" "$projection" "$expected"
}

# MFA conditions as in clingrove-browser; deny everyone without SUPER_USER, with a message.
ROLE='{alias, role: .config.condUserRole, negate: .config.negate}'
check_config clingrove-platform-mfa-required conditional-user-role clingrove-platform-mfa-required-role "$ROLE" \
  '{"alias":"clingrove-platform-mfa-required-role","role":"clingrove-mfa.MFA_REQUIRED","negate":"false"}'
check_config clingrove-platform-mfa-optional conditional-user-role clingrove-platform-mfa-optional-role "$ROLE" \
  '{"alias":"clingrove-platform-mfa-optional-role","role":"clingrove-mfa.MFA_REQUIRED","negate":"true"}'
check_config clingrove-platform-super-user conditional-user-role clingrove-platform-super-user-role "$ROLE" \
  '{"alias":"clingrove-platform-super-user-role","role":"SUPER_USER","negate":"true"}'
check_config clingrove-platform-super-user deny-access-authenticator clingrove-platform-deny \
  '{alias, message: (.config.denyErrorMessage // "" | length > 0)}' '{"alias":"clingrove-platform-deny","message":true}'

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS clients clingrove-web, clingrove-platform and flow clingrove-platform-browser match"
