#!/bin/bash
# keycloak-config-cli wrapper (CLG-88): read the admin and dev-user passwords and the
# tenant-admin client secret (CLG-114) from Docker secrets, choose the import files for
# CLINGROVE_ENV and exec the CLI. The secrets are exported only into this process
# environment; never echo them.
# Copied from clingrove-infra config/keycloak-config/entrypoint.sh for the
# clingrove-keycloak-config image (CLG-246); the only change is where the dev-user secret is read.
set -euo pipefail

read_secret() {
  local file="/run/secrets/$1"
  if [ ! -r "$file" ]; then
    echo "entrypoint: missing secret $1" >&2
    exit 1
  fi
  local value
  value="$(cat "$file")"
  printf '%s' "${value%$'\n'}"
}

KEYCLOAK_PASSWORD="$(read_secret kc_admin)"
export KEYCLOAK_PASSWORD
# tenant-admin confidential client secret (CLG-114), all environments.
KC_TENANT_ADMIN_CLIENT_SECRET="$(read_secret kc_tenant_admin_client_secret)"
export KC_TENANT_ADMIN_CLIENT_SECRET
# patient-service confidential client secret (clingrove-patient), all environments.
KC_PATIENT_CLIENT_SECRET="$(read_secret kc_patient_client_secret)"
export KC_PATIENT_CLIENT_SECRET

# realm/base/*.yaml always; realm/dev/*.yaml only in dev. Files are imported in this
# order, sorted by name inside each folder (spike CLG-87 Q3).
CLINGROVE_ENV="${CLINGROVE_ENV:-dev}"
IMPORT_FILES_LOCATIONS="/config/base/*.yaml"
if [ "$CLINGROVE_ENV" = "dev" ]; then
  # config-cli fails on a pattern that matches nothing: add dev only if it has files.
  # The clingrove-keycloak-config image has no /config/dev (CLG-246): there the dev-user
  # secret is not needed, so it is read only when dev files are imported.
  if compgen -G "/config/dev/*.yaml" >/dev/null; then
    KC_DEV_USER_PASSWORD="$(read_secret kc_dev_user_password)"
    export KC_DEV_USER_PASSWORD
    IMPORT_FILES_LOCATIONS="$IMPORT_FILES_LOCATIONS,/config/dev/*.yaml"
  else
    echo "entrypoint: /config/dev has no *.yaml files; importing base only"
  fi
fi
export IMPORT_FILES_LOCATIONS
echo "entrypoint: CLINGROVE_ENV=$CLINGROVE_ENV IMPORT_FILES_LOCATIONS=$IMPORT_FILES_LOCATIONS"

exec java -Dpolyglot.engine.userResourceCache=/tmp/graalvm ${JAVA_OPTS:-} \
  -jar /app/keycloak-config-cli.jar "$@"
