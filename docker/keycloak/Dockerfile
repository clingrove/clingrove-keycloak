# Keycloak server with the Clingrove login theme (CLG-246). Build context: repo root.
#   docker build -f docker/keycloak/Dockerfile -t clingrove-keycloak:test .
# Same Keycloak version as clingrove-infra, pinned by digest (multi-arch index). Bump the tag
# and digest together with clingrove-infra and the config-cli image.
# Build options (DB vendor, health) are baked in by kc.sh build; hostname, proxy, DB URL and
# DB user stay runtime env set by clingrove-infra. Passwords come from Docker secrets.

FROM quay.io/keycloak/keycloak:26.8.2@sha256:8671e6d0c04be1cbad611282a4f01180c548af08a2b028686b00245e90c24406 AS builder

ENV KC_DB=postgres \
    KC_HEALTH_ENABLED=true

COPY --chown=1000:0 themes/clingrove /opt/keycloak/themes/clingrove

RUN /opt/keycloak/bin/kc.sh build

FROM quay.io/keycloak/keycloak:26.8.2@sha256:8671e6d0c04be1cbad611282a4f01180c548af08a2b028686b00245e90c24406

COPY --from=builder --chown=1000:0 /opt/keycloak/ /opt/keycloak/
# Reads db_keycloak and kc_admin from /run/secrets, then execs kc.sh (same as
# clingrove-infra config/keycloak/entrypoint.sh).
COPY docker/keycloak/entrypoint.sh /opt/clingrove/entrypoint.sh

# Points GHCR at this repo. Without it the image inherits the base image's
# org.opencontainers.image.source (keycloak-rel/keycloak-rel), and GHCR denies the push.
LABEL org.opencontainers.image.source="https://github.com/clingrove/clingrove-keycloak"

# Non-root user of the base image (uid 1000, group root).
USER 1000

ENTRYPOINT ["/bin/bash", "/opt/clingrove/entrypoint.sh"]
CMD ["start", "--optimized"]
