#!/usr/bin/env bash
# Clients check (CLG-93): log in to the Keycloak Admin REST API and assert the client
# clingrove-web (25-clients.yaml).
#
# Env:
#   KC_URL                 Keycloak base URL (default http://127.0.0.1:8180)
#   CLINGROVE_WEB_BASE_URL web app base URL (default http://127.0.0.1:8080)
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

api() { curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM/$1" || die "GET /admin/realms/$REALM/$1 failed"; }

api "clients?clientId=clingrove-web" | jq 'first // {}' >"$WORK_DIR/client.json"
client_id="$(jq -r '.id // empty' "$WORK_DIR/client.json" | tr -d '\r')"
[[ -n "$client_id" ]] || die "client clingrove-web not found"
api "clients/$client_id/default-client-scopes" >"$WORK_DIR/default-scopes.json"
api "clients/$client_id/optional-client-scopes" >"$WORK_DIR/optional-scopes.json"

failures=0
# check <file> <jq path> <expected JSON value>
check() {
  local file="$1" path="$2" expected="$3" actual
  actual="$(jq -c "$path" "$WORK_DIR/$file" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $path = $actual"
  else
    echo "check-clients: FAIL $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

WEB="$CLINGROVE_WEB_BASE_URL"

# clingrove-web (K6, HLD §8.2): public SPA, Authorization Code + PKCE S256, no BFF.
check client.json '.name' '"Clingrove"'
check client.json '.protocol' '"openid-connect"'
check client.json '.enabled' 'true'
check client.json '.publicClient' 'true'
check client.json '.standardFlowEnabled' 'true'
check client.json '.implicitFlowEnabled' 'false'
check client.json '.directAccessGrantsEnabled' 'false'
check client.json '.serviceAccountsEnabled' 'false'
check client.json '.frontchannelLogout' 'true'
check client.json '.fullScopeAllowed' 'false'
check client.json '.attributes."pkce.code.challenge.method"' '"S256"'
# Exact return addresses only.
check client.json '.attributes."post.logout.redirect.uris"' "\"$WEB/*\""
check client.json '.redirectUris' "[\"$WEB/*\"]"
check client.json '.webOrigins' "[\"$WEB\"]"
# aud clingrove-api through the clingrove-api scope; no "roles" scope.
check default-scopes.json '[.[].name] | sort' '["acr","basic","clingrove-api","email","profile","web-origins"]'
check optional-scopes.json '[.[].name]' '[]'

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS client clingrove-web matches"
