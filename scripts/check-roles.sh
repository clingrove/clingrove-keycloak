#!/usr/bin/env bash
# Roles check (CLG-91): log in to the Keycloak Admin REST API and assert the realm roles,
# the client role clingrove-mfa.MFA_REQUIRED (30-roles.yaml) and the realm-role scope mappings
# of clingrove-api (20-client-scopes.yaml).
#
# Env:
#   KC_URL                 Keycloak base URL (default http://127.0.0.1:8180)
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
CLINGROVE_KC_ADMIN_USER="${CLINGROVE_KC_ADMIN_USER:-kcadmin}"
CLINGROVE_KC_ADMIN_PASSWORD_FILE="${CLINGROVE_KC_ADMIN_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_admin}"
REALM="clingrove"

log() { echo "check-roles: $*"; }
die() { echo "check-roles: FAIL $*" >&2; exit 1; }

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

api "roles?briefRepresentation=false&max=1000" >"$WORK_DIR/roles.json"
api client-scopes | jq '[.[] | select(.name == "clingrove-api")] | first // {}' >"$WORK_DIR/scope.json"
scope_id="$(jq -r '.id // empty' "$WORK_DIR/scope.json" | tr -d '\r')"
[[ -n "$scope_id" ]] || die "client scope clingrove-api not found"
api "client-scopes/$scope_id/scope-mappings/realm" >"$WORK_DIR/scope-roles.json"
platform_scope_id="$(api client-scopes | jq -r '[.[] | select(.name == "clingrove-platform-roles")] | first.id // empty' | tr -d '\r')"
[[ -n "$platform_scope_id" ]] || die "client scope clingrove-platform-roles not found"
api "client-scopes/$platform_scope_id/scope-mappings/realm" >"$WORK_DIR/platform-scope-roles.json"
mfa_client_id="$(api "clients?clientId=clingrove-mfa" | jq -r 'first.id // empty' | tr -d '\r')"
[[ -n "$mfa_client_id" ]] || die "client clingrove-mfa not found"
api "clients/$mfa_client_id/roles?briefRepresentation=false" >"$WORK_DIR/mfa-roles.json"

failures=0
# check <file> <jq path> <expected JSON value>
check() {
  local file="$1" path="$2" expected="$3" actual
  actual="$(jq -c "$path" "$WORK_DIR/$file" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $path = $actual"
  else
    echo "check-roles: FAIL $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

BUSINESS='["BILLING_CLERK","CENTER_ADMIN","DOCTOR","LAB","NURSE","ORG_ADMIN","RECEPTIONIST"]'
BUILTIN='["default-roles-clingrove","offline_access","uma_authorization"]'

# Realm roles (K4, D-20): the 7 business roles, the platform role SUPER_USER and the
# Keycloak built-ins, nothing else.
check roles.json '[.[].name | select(startswith("default-roles-") or . == "offline_access" or . == "uma_authorization" | not)] | sort' '["BILLING_CLERK","CENTER_ADMIN","DOCTOR","LAB","NURSE","ORG_ADMIN","RECEPTIONIST","SUPER_USER"]'
check roles.json '[.[] | select(.name == "SUPER_USER") | .description]' '["Clingrove platform staff: create organizations (D-20)"]'
check roles.json '[.[].name | select(startswith("default-roles-") or . == "offline_access" or . == "uma_authorization")] | sort' "$BUILTIN"

# Helper role (K5): client role clingrove-mfa.MFA_REQUIRED, the only role of clingrove-mfa.
# A client role, so the realm-role "roles" mapper never emits it.
check mfa-roles.json '[.[] | {name, description}]' '[{"name":"MFA_REQUIRED","description":"Helper role: MFA required at login. Never in tokens."}]'

# Composites: ORG_ADMIN, CENTER_ADMIN, DOCTOR, SUPER_USER contain exactly
# clingrove-mfa.MFA_REQUIRED; the rest are plain.
for role in ORG_ADMIN CENTER_ADMIN DOCTOR SUPER_USER; do
  api "roles/$role/composites" >"$WORK_DIR/composites-$role.json"
  check "composites-$role.json" '[.[] | {name, clientRole, containerId}]' \
    "[{\"name\":\"MFA_REQUIRED\",\"clientRole\":true,\"containerId\":\"$mfa_client_id\"}]"
done
check roles.json '[.[] | select(.composite) | .name | select(startswith("default-roles-") | not)] | sort' '["CENTER_ADMIN","DOCTOR","ORG_ADMIN","SUPER_USER"]'

# Flat "roles" claim on clingrove-api: access token only, multi-valued (LLD-PLT-03 §3.2).
check scope.json '[.protocolMappers[] | select(.protocolMapper == "oidc-usermodel-realm-role-mapper") | .config | {c: ."claim.name", m: .multivalued, at: ."access.token.claim", id: ."id.token.claim", ui: ."userinfo.token.claim"}]'   '[{"c":"roles","m":"true","at":"true","id":"false","ui":"false"}]'

# Scope mappings of clingrove-api: exactly the 7 business roles (LLD-PLT-03 §3.2, K5).
check scope-roles.json '[.[].name] | sort' "$BUSINESS"

# Scope mappings of clingrove-platform-roles: exactly SUPER_USER (D-20).
check platform-scope-roles.json '[.[].name]' '["SUPER_USER"]'

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS realm roles, composites and clingrove-api scope mappings match"
