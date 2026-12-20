# keycloak-config-cli with the shared realm config (CLG-246). Build context: repo root.
#   docker build -f docker/keycloak-config/Dockerfile -t clingrove-keycloak-config:test .
# Same config-cli image as clingrove-infra, pinned by digest (multi-arch index). Bump it
# together with the Keycloak image.
# Only realm/base/ goes in: realm/dev/ (seed users, dev clients) never reaches an image, so the
# entrypoint imports base only, whatever CLINGROVE_ENV says.

FROM adorsys/keycloak-config-cli:6.6.0-26.8.1@sha256:1fafe0823820981c5d33d0e7682a27a817f4a178ab6933387a5c2fca366f92f2

COPY realm/base/ /config/base/
# Reads the passwords from Docker secrets and picks the import files (same as clingrove-infra
# config/keycloak-config/entrypoint.sh).
COPY docker/keycloak-config/entrypoint.sh /opt/clingrove/entrypoint.sh

# Links the GHCR package to this repo, whatever labels the base image carries.
LABEL org.opencontainers.image.source="https://github.com/clingrove/clingrove-keycloak"

ENTRYPOINT ["/bin/bash", "/opt/clingrove/entrypoint.sh"]
