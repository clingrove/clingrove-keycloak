#!/usr/bin/env bash
# MFA flow check (CLG-92): log in to the Keycloak Admin REST API and assert the browser flow,
# its execution tree and role conditions, and the OTP policy (40-flows.yaml).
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

log() { echo "check-flow: $*"; }
die() { echo "check-flow: FAIL $*" >&2; exit 1; }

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

api "" >"$WORK_DIR/realm.json"
api "authentication/required-actions/CONFIGURE_TOTP" >"$WORK_DIR/totp.json"
api "authentication/flows/clingrove-browser/executions" >"$WORK_DIR/executions.json"

failures=0
# check <file> <jq path> <expected JSON value>
check() {
  local file="$1" path="$2" expected="$3" actual
  actual="$(jq -c "$path" "$WORK_DIR/$file" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $path = $actual"
  else
    echo "check-flow: FAIL $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

# Realm flow bindings: browser is clingrove-browser; direct grant stays the default.
check realm.json '.browserFlow' '"clingrove-browser"'
check realm.json '.directGrantFlow' '"direct grant"'

# OTP policy and the TOTP setup required action.
check realm.json '{otpPolicyType, otpPolicyAlgorithm, otpPolicyDigits, otpPolicyPeriod, otpPolicyLookAheadWindow}' \
  '{"otpPolicyType":"totp","otpPolicyAlgorithm":"HmacSHA1","otpPolicyDigits":6,"otpPolicyPeriod":30,"otpPolicyLookAheadWindow":1}'
check totp.json '.enabled' 'true'

# Execution tree, in order: "level | flow alias or provider | requirement".
EXPECTED_TREE='["0|auth-cookie|ALTERNATIVE","0|clingrove-browser-forms|ALTERNATIVE","1|auth-username-password-form|REQUIRED","1|clingrove-mfa-required|CONDITIONAL","2|conditional-user-role|REQUIRED","2|auth-otp-form|REQUIRED","1|clingrove-mfa-optional|CONDITIONAL","2|conditional-user-role|REQUIRED","2|conditional-user-configured|REQUIRED","2|auth-otp-form|REQUIRED"]'
check executions.json '[.[] | "\(.level)|\(if .authenticationFlow then .displayName else .providerId end)|\(.requirement)"]' "$EXPECTED_TREE"

# Role conditions: same client role clingrove-mfa.MFA_REQUIRED, not negated in mfa-required, negated in mfa-optional.
for pair in "clingrove-mfa-required:false" "clingrove-mfa-optional:true"; do
  flow="${pair%%:*}" negate="${pair##*:}"
  config_id="$(jq -r --arg f "$flow" '
    (map(.displayName) | index($f)) as $i
    | .[$i + 1] | select(.providerId == "conditional-user-role") | .authenticationConfig // empty' \
    "$WORK_DIR/executions.json" | tr -d '\r')"
  if [[ -z "$config_id" ]]; then
    echo "check-flow: FAIL $flow: no conditional-user-role config" >&2
    failures=$((failures + 1))
    continue
  fi
  api "authentication/config/$config_id" >"$WORK_DIR/config-$flow.json"
  check "config-$flow.json" '{alias, role: .config.condUserRole, negate: .config.negate}' \
    "{\"alias\":\"$flow-role\",\"role\":\"clingrove-mfa.MFA_REQUIRED\",\"negate\":\"$negate\"}"
done

[[ "$failures" -eq 0 ]] || die "$failures check(s) failed"
log "PASS browser flow, OTP policy and CONFIGURE_TOTP match"
