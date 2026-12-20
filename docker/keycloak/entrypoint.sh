#!/bin/bash
# Keycloak has no *_FILE env support: read the passwords from Docker secrets,
# export them only into this process environment and exec kc.sh (CLG-79).
# Never echo these values.
# Copied unchanged from clingrove-infra config/keycloak/entrypoint.sh for the clingrove-keycloak
# image (CLG-246).
set -euo pipefail

read_secret() {
  local file="/run/secrets/$1"
  if [ ! -r "$file" ]; then
    echo "entrypoint: missing secret $1" >&2
    exit 1
  fi
  # Strip a trailing newline, if any.
  local value
  value="$(cat "$file")"
  printf '%s' "${value%$'\n'}"
}

KC_DB_PASSWORD="$(read_secret db_keycloak)"
KC_BOOTSTRAP_ADMIN_PASSWORD="$(read_secret kc_admin)"
export KC_DB_PASSWORD KC_BOOTSTRAP_ADMIN_PASSWORD

exec /opt/keycloak/bin/kc.sh "$@"
