#!/usr/bin/env bash
# Admin permissions v2 for the clingrove-tenant-admin service account (CLG-117,
# LLD-TA-01 §11.2). Runs after keycloak-config-cli (make kc-apply in clingrove-infra, CI
# realm-tests), which creates the client and sets adminPermissionsEnabled on the realm.
#
# config-cli cannot write these: the admin-permissions client rejects the resource-server
# import endpoint, and role permissions are keyed by role id, which differs per realm.
#
# Desired state (by name, in the admin-permissions client):
#   policy     clingrove-tenant-admin-sa         user policy: service-account-clingrove-tenant-admin
#   permission clingrove-tenant-admin-users      Users: view, manage, map-roles (all users)
#   permission clingrove-tenant-admin-map-roles  Roles: map-role on ORG_ADMIN, DOCTOR and
#                                                RECEPTIONIST only (CLG-170)
# Never SUPER_USER, clients, realm or flows. Idempotent: creates what is missing, rewrites
# only what differs, prints "unchanged" otherwise. Other permissions are not touched.
#
# Env:
#   KC_URL                           Keycloak base URL (default http://127.0.0.1:8180)
#   CLINGROVE_KC_ADMIN_USER          admin user (default kcadmin)
#   CLINGROVE_KC_ADMIN_PASSWORD      admin password, or
#   CLINGROVE_KC_ADMIN_PASSWORD_FILE file holding it (default ../clingrove-infra/secrets/kc_admin)
#
# The password goes to curl on stdin and the token through a mode-600 header file, so
# neither appears in argv or output.
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

KC_URL="${KC_URL:-http://127.0.0.1:8180}"
CLINGROVE_KC_ADMIN_USER="${CLINGROVE_KC_ADMIN_USER:-kcadmin}"
CLINGROVE_KC_ADMIN_PASSWORD_FILE="${CLINGROVE_KC_ADMIN_PASSWORD_FILE:-$REPO_DIR/../clingrove-infra/secrets/kc_admin}"
REALM="clingrove"
CLIENT_ID="clingrove-tenant-admin"
POLICY="clingrove-tenant-admin-sa"
PERM_USERS="clingrove-tenant-admin-users"
PERM_ROLES="clingrove-tenant-admin-map-roles"
MAPPABLE_ROLES=(ORG_ADMIN DOCTOR RECEPTIONIST)

log() { echo "apply-admin-permissions: $*"; }
die() { echo "apply-admin-permissions: FAIL $*" >&2; exit 1; }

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

BASE="$KC_URL/admin/realms/$REALM"
get() { curl -sS -f -H "@$AUTH_HEADER" "$BASE/$1" | tr -d '\r' || die "GET $1 failed"; }
# send <POST|PUT> <path> <json>
send() {
  curl -sS -f -o /dev/null -X "$1" -H "@$AUTH_HEADER" -H 'Content-Type: application/json' \
    --data-binary "$3" "$BASE/$2" || die "$1 $2 failed"
}

[[ "$(get "" | jq -r '.adminPermissionsEnabled')" == "true" ]] ||
  die "realm $REALM has adminPermissionsEnabled off (run keycloak-config-cli first)"

ap_id="$(get "clients?clientId=admin-permissions" | jq -r 'first.id // empty')"
[[ -n "$ap_id" ]] || die "client admin-permissions not found"
AUTHZ="clients/$ap_id/authz/resource-server"

client_uuid="$(get "clients?clientId=$CLIENT_ID" | jq -r 'first.id // empty')"
[[ -n "$client_uuid" ]] || die "client $CLIENT_ID not found (run keycloak-config-cli first)"
sa_id="$(get "clients/$client_uuid/service-account-user" | jq -r '.id // empty')"
[[ -n "$sa_id" ]] || die "client $CLIENT_ID has no service-account user"

role_ids=()
for role in "${MAPPABLE_ROLES[@]}"; do
  id="$(get "roles/$role" | jq -r '.id // empty')"
  [[ -n "$id" ]] || die "realm role $role not found"
  role_ids+=("$id")
done
role_ids_json="$(printf '%s\n' "${role_ids[@]}" | jq -R . | jq -sc 'sort')"

# find_policy <name>: id of the policy or permission with exactly that name, or empty.
find_policy() {
  get "$AUTHZ/policy?name=$(jq -rn --arg n "$1" '$n|@uri')&max=100" |
    jq -r --arg n "$1" '[.[] | select(.name == $n)] | first.id // empty'
}

# 1. User policy: the service-account user only.
policy_body="$(jq -nc --arg n "$POLICY" --arg u "$sa_id" \
  '{name: $n, type: "user", logic: "POSITIVE", decisionStrategy: "UNANIMOUS",
    description: "Service account of clingrove-tenant-admin (CLG-117)", users: [$u]}')"
policy_id="$(find_policy "$POLICY")"
if [[ -z "$policy_id" ]]; then
  send POST "$AUTHZ/policy/user" "$policy_body"
  policy_id="$(find_policy "$POLICY")"
  log "created policy $POLICY"
else
  current="$(get "$AUTHZ/policy/user/$policy_id" | jq -c '{users: (.users | sort), logic}')"
  if [[ "$current" == "$(jq -nc --arg u "$sa_id" '{users: [$u], logic: "POSITIVE"}')" ]]; then
    log "unchanged policy $POLICY"
  else
    send PUT "$AUTHZ/policy/user/$policy_id" "$(jq -c --arg id "$policy_id" '. + {id: $id}' <<<"$policy_body")"
    log "updated policy $POLICY"
  fi
fi
[[ -n "$policy_id" ]] || die "policy $POLICY not found after create"

# apply_permission <name> <resourceType> <scopes JSON> <resources JSON> <description>
apply_permission() {
  local name="$1" type="$2" scopes="$3" resources="$4" desc="$5" id body want have
  body="$(jq -nc --arg n "$name" --arg t "$type" --arg d "$desc" --arg p "$policy_id" \
    --argjson s "$scopes" --argjson r "$resources" \
    '{name: $n, description: $d, resourceType: $t, scopes: $s, resources: $r, policies: [$p],
      logic: "POSITIVE", decisionStrategy: "UNANIMOUS"}')"
  id="$(find_policy "$name")"
  if [[ -z "$id" ]]; then
    send POST "$AUTHZ/permission/scope" "$body"
    log "created permission $name"
    return
  fi
  want="$(jq -nc --arg t "$type" --arg p "$policy_id" --argjson s "$scopes" --argjson r "$resources" \
    '{type: $t, scopes: ($s | sort), resources: ($r | sort), policies: [$p]}')"
  have="$(jq -nc \
    --arg t "$(get "$AUTHZ/permission/scope/$id" | jq -r '.resourceType // ""')" \
    --argjson s "$(get "$AUTHZ/policy/$id/scopes" | jq -c '[.[].name] | sort')" \
    --argjson r "$(get "$AUTHZ/policy/$id/resources" | jq -c '[.[].name] | sort')" \
    --argjson p "$(get "$AUTHZ/policy/$id/associatedPolicies" | jq -c '[.[].id] | sort')" \
    '{type: $t, scopes: $s, resources: $r, policies: $p}')"
  # A resource-type-wide permission reports the type resource itself (e.g. "Users").
  if [[ "$resources" == "[]" ]]; then
    have="$(jq -c --arg t "$type" '.resources -= [$t]' <<<"$have")"
  fi
  if [[ "$have" == "$want" ]]; then
    log "unchanged permission $name"
  else
    send PUT "$AUTHZ/permission/scope/$id" "$(jq -c --arg id "$id" '. + {id: $id}' <<<"$body")"
    log "updated permission $name"
  fi
}

# 2. Users: view and manage every user of the realm (create, update, disable, credentials
#    actions). map-roles is the user side of a role mapping: Keycloak needs it on the user
#    AND map-role on the role (step 3), so which roles can be mapped is decided only by
#    step 3. Tenant scoping (org attribute) is enforced by tenant-admin in code.
apply_permission "$PERM_USERS" Users '["view","manage","map-roles"]' '[]' \
  "clingrove-tenant-admin: view and manage users, map roles allowed by step 3 (CLG-117)"
# 3. Roles: map-role on ORG_ADMIN, DOCTOR and RECEPTIONIST only. SUPER_USER and every other role stay
#    unmappable by the service account.
apply_permission "$PERM_ROLES" Roles '["map-role"]' "$role_ids_json" \
  "clingrove-tenant-admin: map ORG_ADMIN, DOCTOR and RECEPTIONIST only (CLG-117, CLG-170)"

log "PASS admin permissions for $CLIENT_ID applied"
