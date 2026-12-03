#!/usr/bin/env bash
# User profile and claims check (CLG-90): log in to the Keycloak Admin REST API and assert
# the user profile (10-user-profile.yaml) and the clingrove-api scope (20-client-scopes.yaml).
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

log() { echo "check-user-profile: $*"; }
die() { echo "check-user-profile: FAIL $*" >&2; exit 1; }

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

curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM/users/profile" >"$WORK_DIR/profile.json" ||
  die "GET /admin/realms/$REALM/users/profile failed"
curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM/client-scopes" >"$WORK_DIR/scopes.json" ||
  die "GET /admin/realms/$REALM/client-scopes failed"
jq '[.[] | select(.name == "clingrove-api")] | first // {}' "$WORK_DIR/scopes.json" >"$WORK_DIR/scope.json"
curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM/clients" >"$WORK_DIR/clients.json" ||
  die "GET /admin/realms/$REALM/clients failed"
# Every protocol mapper of every client scope and client, as one array.
jq -s '[.[][] | .protocolMappers // [] | .[]]' "$WORK_DIR/scopes.json" "$WORK_DIR/clients.json" >"$WORK_DIR/mappers.json"

failures=0
# check <file> <jq path> <expected JSON value>
check() {
  local file="$1" path="$2" expected="$3" actual
  actual="$(jq -c "$path" "$WORK_DIR/$file" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $path = $actual"
  else
    echo "check-user-profile: FAIL $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

UUID_PATTERN='"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"'

# User profile (K2): unmanaged attributes disabled, default attributes kept, tenant
# attributes admin-only.
check profile.json '.unmanagedAttributePolicy' 'null'
check profile.json '[.attributes[].name] | sort' '["center_ids","clingrove_user_id","email","firstName","lastName","org_id","username"]'
for attr in org_id center_ids clingrove_user_id; do
  check profile.json ".attributes[] | select(.name == \"$attr\") | .permissions.view" '["admin"]'
  check profile.json ".attributes[] | select(.name == \"$attr\") | .permissions.edit" '["admin"]'
  check profile.json ".attributes[] | select(.name == \"$attr\") | .validations.pattern.pattern" "$UUID_PATTERN"
done
check profile.json '.attributes[] | select(.name == "org_id") | .multivalued // false' 'false'
check profile.json '.attributes[] | select(.name == "center_ids") | .multivalued' 'true'
check profile.json '.attributes[] | select(.name == "clingrove_user_id") | .multivalued // false' 'false'
# No other attribute may let a user edit org_id, center_ids or clingrove_user_id under another name.
check profile.json '[.attributes[] | select(.permissions.edit | index("user")) | .name] | sort' '["email","firstName","lastName","username"]'

# Client scope clingrove-api (K6, LLD-PLT-03 §3.1, §3.2).
check scope.json '.protocol' '"openid-connect"'
check scope.json '.attributes["include.in.token.scope"]' '"false"'
# 4 claim mappers here plus the roles mapper (CLG-91, asserted in check-roles.sh).
check scope.json '.protocolMappers | length' '5'
check scope.json '[.protocolMappers[] | select(.protocolMapper == "oidc-audience-mapper") | .config | {a: ."included.custom.audience", at: ."access.token.claim", id: ."id.token.claim"}]' \
  '[{"a":"clingrove-api","at":"true","id":"false"}]'
# mapper <claim> <multivalued> <id token>
mapper() {
  check scope.json "[.protocolMappers[] | select(.protocolMapper == \"oidc-usermodel-attribute-mapper\" and .config[\"claim.name\"] == \"$1\") | .config | {u: .\"user.attribute\", t: .\"jsonType.label\", m: (.multivalued // \"false\"), at: .\"access.token.claim\", id: .\"id.token.claim\"}]" \
    "[{\"u\":\"$1\",\"t\":\"String\",\"m\":\"$2\",\"at\":\"true\",\"id\":\"$3\"}]"
}
mapper org_id false true
mapper center_ids true false
mapper locale false false
# clingrove_user_id (tenant-admin link, LLD-TA-01 §11) never reaches a token: no protocol
# mapper of any client scope or client reads or emits it.
check mappers.json '[.[] | select(.config["user.attribute"] == "clingrove_user_id" or .config["claim.name"] == "clingrove_user_id") | .name]' '[]'

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS user profile and clingrove-api scope match"
