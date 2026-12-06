#!/usr/bin/env bash
# Realm settings check (CLG-89): log in to the Keycloak Admin REST API and assert the
# settings of realm/base/00-realm.yaml on the live 'clingrove' realm.
#
# Env:
#   KC_URL                 Keycloak base URL (default http://127.0.0.1:8180)
#   CLINGROVE_KC_ADMIN_USER          admin user (default kcadmin)
#   CLINGROVE_KC_ADMIN_PASSWORD      admin password, or
#   CLINGROVE_KC_ADMIN_PASSWORD_FILE file holding it (default ../clingrove-infra/secrets/kc_admin)
#   KC_SMTP_HOST/PORT/FROM/FROM_NAME/STARTTLS/AUTH/USER  expected SMTP values (default: the
#                          dev values, see README "Realm email"; the password is not read back)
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

log() { echo "check-realm-settings: $*"; }
die() { echo "check-realm-settings: FAIL $*" >&2; exit 1; }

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

curl -sS -f -H "@$AUTH_HEADER" "$KC_URL/admin/realms/$REALM" >"$WORK_DIR/realm.json" ||
  die "GET /admin/realms/$REALM failed"

failures=0
# check <jq path> <expected JSON value>
check() {
  local path="$1" expected="$2" actual
  actual="$(jq -c "$path" "$WORK_DIR/realm.json" | tr -d '\r')"
  if [[ "$actual" == "$expected" ]]; then
    log "PASS $path = $actual"
  else
    echo "check-realm-settings: FAIL $path: expected $expected, got $actual" >&2
    failures=$((failures + 1))
  fi
}

check '.accessTokenLifespan' '300'
check '.ssoSessionIdleTimeout' '1800'
check '.ssoSessionMaxLifespan' '36000'
check '.revokeRefreshToken' 'true'
check '.refreshTokenMaxReuse' '0'
check '.bruteForceProtected' 'true'
check '.permanentLockout' 'false'
check '.failureFactor' '5'
check '.waitIncrementSeconds' '60'
check '.maxFailureWaitSeconds' '900'
check '.passwordPolicy' '"length(12) and notUsername and notEmail"'
check '.internationalizationEnabled' 'true'
check '.supportedLocales | sort' '["ar","en"]'
check '.defaultLocale' '"ar"'
check '.loginTheme' '"clingrove"'
check '.registrationAllowed' 'false'
check '.resetPasswordAllowed' 'true'
check '.rememberMe' 'false'
check '.loginWithEmailAllowed' 'true'
check '.duplicateEmailsAllowed' 'false'
check '.sslRequired' '"external"'
check '.smtpServer.host' "\"${KC_SMTP_HOST:-mailpit}\""
check '.smtpServer.port' "\"${KC_SMTP_PORT:-1025}\""
check '.smtpServer.from' "\"${KC_SMTP_FROM:-no-reply@clingrove.local}\""
check '.smtpServer.fromDisplayName' "\"${KC_SMTP_FROM_NAME:-Clingrove}\""
check '.smtpServer.starttls' "\"${KC_SMTP_STARTTLS:-false}\""
check '.smtpServer.auth' "\"${KC_SMTP_AUTH:-false}\""
check '.smtpServer.user // ""' "\"${KC_SMTP_USER:-}\""
check '.eventsEnabled' 'true'
check '.eventsExpiration' '7776000'
check '.adminEventsEnabled' 'true'
check '.adminEventsDetailsEnabled' 'false'

[[ "$failures" -eq 0 ]] || die "$failures setting(s) differ"
log "PASS all realm settings match"
