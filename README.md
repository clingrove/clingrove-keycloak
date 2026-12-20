# clingrove-keycloak

Keycloak realm configuration for Clingrove, kept as code. The YAML files here describe the
single `clingrove` realm (clients, roles, flows and settings) and are applied to Keycloak by
[keycloak-config-cli](https://github.com/adorsys/keycloak-config-cli), which runs from the
sibling repo `clingrove-infra`. This repo holds no runtime code.

## Layout

```
realm/
  base/          realm config shared by every environment
    00-realm.yaml  realm name and core settings (more files added per E3 task)
  dev/           dev-only content; never applied outside dev
    10-dev.yaml    dev clients clingrove-dev-cli / clingrove-dev-noaud and 14 seed users
themes/clingrove/login/   Clingrove login theme (CLG-160): parent keycloak.v2, CSS overrides
                 (resources/css/login.css), logo SVGs copied from clingrove-web and self-hosted
                 woff2 fonts (SIL OFL, licences in resources/fonts/); realm loginTheme: clingrove
docs/            spike notes (spike-config-cli.md: config-cli and Arabic on Keycloak 26)
scripts/         check-*.sh: assert the live realm (settings, user profile, roles, MFA flow; make test)
                 test-realm.sh: end-to-end token, clingrove-web and admin-only checks (make test)
ci/compose.yml   Keycloak + Mailpit + config-cli (realm/base + realm/dev) for the CI realm-tests job
                 check-no-dev-in-base.sh: realm/base/ has no dev content (make lint, CI)
docker/keycloak/          Dockerfile + entrypoint: Keycloak with the clingrove theme (release image)
docker/keycloak-config/   Dockerfile + entrypoint: keycloak-config-cli with realm/base only (release image)
.github/workflows/ci.yml   yamllint + gitleaks + image-build + realm-tests on every PR and push to main
.github/workflows/release.yml  tag vX.Y.Z: build, scan and push the two images to GHCR
.yamllint, .gitleaks.toml  same rules as clingrove-infra
Makefile         help, lint, test
```

Files in a folder are applied in name order, so they are prefixed `00-`, `10-`, ...

## Rules

- **No secrets.** Client secrets, passwords and SMTP credentials are never written here.
  Use keycloak-config-cli variable substitution, e.g. `secret: $(env:KC_CLIENT_SECRET)`;
  the values come from env variables set by `clingrove-infra`. gitleaks runs in CI on the
  full history and fails on any literal password.
- **No real users.** Real people are created in Keycloak at runtime, never in this repo.
- **Dev-only content lives only under `realm/dev/`.** Seed users, test clients and anything
  else that must not reach a shared environment goes there, and only there. `realm/base/`
  must be safe to apply anywhere. `scripts/check-no-dev-in-base.sh` (run by `make lint` and
  CI) fails if `realm/base/` contains `clingrove-dev-`, `directAccessGrantsEnabled: true`,
  `@dev.local` or a top-level `users:` key.
- One realm, `clingrove`, for all organisations (K1). Do not add other realms.
- **Clients: `fullScopeAllowed: false` and no default `roles` client scope.** Every Clingrove
  client must set `fullScopeAllowed: false` and must not have the built-in `roles` client
  scope (default or optional). Roles reach the token only as the flat `roles` claim of the
  `clingrove-api` scope, limited to the seven business roles by its scope mappings. With full
  scope allowed or the `roles` scope attached, `realm_access`, `resource_access` and the
  helper role `MFA_REQUIRED` (K5) leak into tokens.
- **Helper roles are client roles, never realm-role composites.** Keycloak expands composites
  when it checks scope mappings, so a realm role inside `DOCTOR` would reach the `roles` claim.
  `MFA_REQUIRED` is therefore the client role `clingrove-mfa.MFA_REQUIRED`
  (`25-clients.yaml`, `30-roles.yaml`); the realm-role mapper never emits client roles.
- **realm/dev/ repeats the `clients` list**, so config-cli must run with
  `IMPORT_MANAGED_CLIENT=no-delete` in dev (clingrove-infra, `ci/compose.yml`); otherwise the
  dev import deletes the base clients (spike Q3).

## How it is applied

The realm is applied by a keycloak-config-cli container defined in `clingrove-infra`, which
reads this repo from a sibling folder. Clone both repos next to each other:

```
<workspace>/
  clingrove-infra/
  clingrove-keycloak/
```

```sh
git clone https://github.com/clingrove/clingrove-infra.git
git clone https://github.com/clingrove/clingrove-keycloak.git
cd clingrove-infra && make up    # start Keycloak; then run the config-cli target there
```

Pinned keycloak-config-cli image (matches Keycloak 26.8.2 in `clingrove-infra`):

```
adorsys/keycloak-config-cli:6.6.0-26.8.1
```

Pin this exact tag, not the moving `6.6.0-26` / `latest-26` aliases. Bump it together with the
Keycloak image. Findings and required settings: [docs/spike-config-cli.md](docs/spike-config-cli.md).

In dev, config-cli imports `realm/base/` then `realm/dev/`; elsewhere only `realm/base/`.
See the `clingrove-infra` README for the exact make target and env variables.

After config-cli, run `scripts/apply-admin-permissions.sh` (idempotent; `make kc-apply` in
`clingrove-infra` and the CI `realm-tests` job call it). See the next section.

## Release (CLG-246)

A tag `vX.Y.Z` runs `.github/workflows/release.yml`, which builds two images, scans each with
grype (anchore/scan-action, fails on a critical CVE) before it is pushed, and pushes
`:X.Y.Z` and `:sha-<short>` to GHCR:

| Image | Content |
| --- | --- |
| `ghcr.io/clingrove/clingrove-keycloak:X.Y.Z` | Keycloak 26.8.2 (pinned by digest) with `themes/clingrove`, built with `KC_DB=postgres` and health enabled; runs `start --optimized` |
| `ghcr.io/clingrove/clingrove-keycloak-config:X.Y.Z` | keycloak-config-cli 6.6.0-26.8.1 (pinned by digest) with `realm/base/` only in `/config/base/` |

- Only tags of the form `v<major>.<minor>.<patch>` publish; any other tag fails the job.
  Tags are never moved or reused: a failed release ships as the next patch version.
  `v0.1.0` has no images; the first image release is `v0.1.1`.
- Both images read their passwords from Docker secrets in `/run/secrets`, like the
  `clingrove-infra` entrypoints (`db_keycloak`, `kc_admin` for Keycloak; `kc_admin`,
  `kc_tenant_admin_client_secret`, `kc_patient_client_secret` for config-cli). Hostname, proxy,
  DB URL and the realm variables (`CLINGROVE_*`, `KC_SMTP_*`) stay runtime env set by
  `clingrove-infra`.
- `realm/dev/` is never in an image (`.dockerignore`). The config image imports base only,
  even with `CLINGROVE_ENV=dev`, and then does not need the `kc_dev_user_password` secret.
- **Staging** pulls these images. **Dev** keeps the mounts from `clingrove-infra` (theme and
  `realm/` from this checkout, `start-dev`), so theme and realm edits show without a build.
- The CI `image-build` job builds both images on every PR (no push).

Build locally (repo root):

```sh
docker build -f docker/keycloak/Dockerfile -t clingrove-keycloak:test .
docker build -f docker/keycloak-config/Dockerfile -t clingrove-keycloak-config:test .
```

Bump the Keycloak and config-cli tags and digests together, and with `clingrove-infra`.

## Realm email (CLG-124)

`smtpServer` in `realm/base/00-realm.yaml` takes every value from env, with no fallbacks, so
environments differ only by env and the SMTP password is never in Git. config-cli stops if a
variable other than `KC_SMTP_USER` / `KC_SMTP_PASSWORD` (which may be empty) is missing.

| Env | smtpServer field | Dev value (Mailpit) |
|---|---|---|
| `KC_SMTP_HOST` | `host` | `mailpit` |
| `KC_SMTP_PORT` | `port` | `1025` |
| `KC_SMTP_FROM` | `from` | `no-reply@clingrove.local` |
| `KC_SMTP_FROM_NAME` | `fromDisplayName` | `Clingrove` |
| `KC_SMTP_STARTTLS` | `starttls` | `false` |
| `KC_SMTP_AUTH` | `auth` | `false` |
| `KC_SMTP_USER` | `user` | unset (empty) |
| `KC_SMTP_PASSWORD` | `password` | unset (empty); elsewhere a secret, never in Git |

`clingrove-infra` sets these for its `keycloak-config` service; `ci/compose.yml` sets the
same dev values and runs Mailpit. Mailpit accepts every message and shows it at
<http://127.0.0.1:8025>. `test-realm.sh` T15 sends `execute-actions-email` to
`doctor.a@dev.local` and checks Mailpit receives it.

## tenant-admin service account (CLG-117)

`clingrove-tenant-admin` (`realm/base/50-clients.yaml`, LLD-TA-01 §11.1, §11.2) is a
confidential client with only the service account turned on (no browser, implicit or
password logins). Its secret comes only from `KC_TENANT_ADMIN_CLIENT_SECRET` (a Docker secret
in `clingrove-infra`), never from Git.

Least privilege uses **admin permissions v2** (Keycloak 26.2+; `adminPermissionsEnabled` in
`00-realm.yaml`). The service-account user has no `realm-management` roles. Its rights come
from three entries in the `admin-permissions` client, written by
`scripts/apply-admin-permissions.sh`:

| Name | Kind | Grants |
|---|---|---|
| `clingrove-tenant-admin-sa` | user policy | the service-account user only |
| `clingrove-tenant-admin-users` | Users permission | `view`, `manage`, `map-roles` on all users |
| `clingrove-tenant-admin-map-roles` | Roles permission | `map-role` on `ORG_ADMIN`, `DOCTOR` and `RECEPTIONIST` only |

To map a role, Keycloak needs `map-roles` on the user **and** `map-role` on the role, so only
ORG_ADMIN, DOCTOR and RECEPTIONIST can be mapped. SUPER_USER, the other realm roles, clients, realm
settings and flows are refused (403). keycloak-config-cli cannot write these entries: the
`admin-permissions` client rejects its resource-server import, and role permissions are
keyed by role id, which differs per realm. Tenant scoping (which users belong to which
organization) is still enforced by tenant-admin in code.

Each Keycloak user is linked to its tenant-admin `org_user` by the user-profile attribute
`clingrove_user_id` (UUID, admin-only, single value; `10-user-profile.yaml`, LLD-TA-01 §11); the
sync consumer looks a user up by it (`q=clingrove_user_id:<uuid>`) before creating one. No
protocol mapper reads it, so it is never in a token.

The client also has the built-in `kc-admin-api` default scope. Since Keycloak 26.8.2 the
Admin API accepts only tokens with the Admin API audience, and that scope adds it. Without
it every call returns 401. The service account cannot read `GET /roles/{name}` (403); it
reads role representations from `GET /users/{id}/role-mappings/realm/available`, which
lists only the roles it can map (ORG_ADMIN, DOCTOR, RECEPTIONIST).

## Checks

```sh
make lint    # yamllint on realm/ (needs yamllint 1.38: pipx install yamllint==1.38.0)
             # + check-no-dev-in-base.sh
make test    # every scripts/check-*.sh, then scripts/test-realm.sh (stack must be up,
             # realm/dev applied; passwords from ../clingrove-infra/secrets or env)
```

`scripts/test-realm.sh` gets tokens from `clingrove-dev-cli` (`KC_DEV_USER_PASSWORD`) and
checks the token contract (T1-T3), that `clingrove-web` refuses password login, missing PKCE
and unknown return addresses (T4-T6), and via the admin API that `org_id` / `center_ids` are
admin-only and the MFA composites and browser flow are set (T7-T8). T15 sends a realm email
to `doctor.a@dev.local` and finds it in Mailpit (`MAILPIT_URL`, default
`http://127.0.0.1:8025`); messages to that address are deleted before and after. T16 creates
a user with `clingrove_user_id` and finds it by that attribute. Each check
prints PASS/FAIL.

`check-realm-settings.sh` expects the dev SMTP values (table above) unless `KC_SMTP_*` is set.

CI runs `make lint` (yamllint and the dev-content guard) and gitleaks (full history) on every
pull request and push to `main`. The `realm-tests` job starts `ci/compose.yml` with random
admin and dev-user passwords, applies the realm, runs `make test` and tears the stack down.
Locally:

```sh
export KC_ADMIN_PASSWORD=... KC_DEV_USER_PASSWORD=... CLINGROVE_KC_ADMIN_PASSWORD=...
export KC_TENANT_ADMIN_CLIENT_SECRET=... KC_PATIENT_CLIENT_SECRET=...
docker compose -f ci/compose.yml up -d --wait keycloak mailpit
docker compose -f ci/compose.yml run --rm keycloak-config
bash scripts/apply-admin-permissions.sh
make test
docker compose -f ci/compose.yml down -v
```

## Dev users and clients (dev only)

`realm/dev/10-dev.yaml` is imported only when `CLINGROVE_ENV=dev` (G4, G5). It holds fake
test data only; none of these UUIDs belong to a real tenant.

Clients (public, password grant only, `fullScopeAllowed: false`):

| Client                | Default scopes                           | Use                                 |
|-----------------------|------------------------------------------|-------------------------------------|
| `clingrove-dev-cli`   | `clingrove-api`, basic, profile, email   | get a token for local testing       |
| `clingrove-dev-noaud` | basic, profile, email                    | wrong-audience test only (no `aud clingrove-api`) |

Organisations and centers:

| Name     | UUID                                   |
|----------|----------------------------------------|
| Org A    | `3f6c2a1e-8b4d-4e7a-9c15-2d8e6f0a4b71` |
| Center A1 | `c41b7e92-5d3a-4f6c-8e21-0a9d3b6f7c54` |
| Center A2 | `6e8d0f13-2a7c-4b95-b3e6-9c1f5a8d2e07` |
| Org B    | `9a2e5d7c-1f3b-4c8e-a6d2-7b9f0e3c5a18` |
| Center B1 | `d27a9c40-6b1e-4d83-9f5a-3e8c7b2d1a96` |
| Center B2 | `81f4b6e5-3c9d-4a27-8d0b-5f2e9a6c4b38` |

Users (`<org>` is `a` or `b`; same password for all, from `KC_DEV_USER_PASSWORD`, i.e.
`clingrove-infra/secrets/kc_dev_user_password`):

| Username                     | Realm role      | org_id    | center_ids        |
|------------------------------|-----------------|-----------|-------------------|
| `orgadmin.<org>@dev.local`     | `ORG_ADMIN`     | Org A / B | none              |
| `centeradmin.<org>@dev.local`  | `CENTER_ADMIN`  | Org A / B | A1 / B1           |
| `doctor.<org>@dev.local`       | `DOCTOR`        | Org A / B | A1 / B1           |
| `nurse.<org>@dev.local`        | `NURSE`         | Org A / B | A1, A2 / B1, B2   |
| `receptionist.<org>@dev.local` | `RECEPTIONIST`  | Org A / B | A1 / B1           |
| `billing.<org>@dev.local`      | `BILLING_CLERK` | Org A / B | A1 / B1           |
| `lab.<org>@dev.local`          | `LAB`           | Org A / B | A1 / B1           |

Get a token (from this repo, with `clingrove-infra` next to it and the stack up):

```sh
curl -s -X POST http://127.0.0.1:8180/realms/clingrove/protocol/openid-connect/token   -d client_id=clingrove-dev-cli -d grant_type=password   -d username=doctor.a@dev.local -d password="$(cat ../clingrove-infra/secrets/kc_dev_user_password)"
```

The password grant uses Keycloak's default direct grant flow, so no TOTP is asked for unless
the user has set one up.

## MFA at login (K5)

The realm's browser flow is `clingrove-browser` (`realm/base/40-flows.yaml`). TOTP is the
only second factor in v1.

- **Required** for users with the helper client role `clingrove-mfa.MFA_REQUIRED`, which
  comes with `ORG_ADMIN`,
  `CENTER_ADMIN` and `DOCTOR`. A user without TOTP set up is sent to TOTP setup on first login.
- **Optional** for everyone else: they are asked for a code only if they set up TOTP themselves.

After username and password there are two conditional subflows: `clingrove-mfa-required`
(has `clingrove-mfa.MFA_REQUIRED`) and `clingrove-mfa-optional` (does not have `MFA_REQUIRED` and has TOTP
configured). The role conditions are opposites, so at most one subflow runs and nobody is asked
for a code twice. A single "user configured" check would not force setup for required users.
The direct grant flow stays the Keycloak default. `scripts/check-flow.sh` (`make test`) checks it.

## Decisions (E3)

The design decisions K1-K12 are recorded on the E3 · Keycloak epic in the Clingrove
Notion workspace. The ones this repo is built on:

- **K1** One realm, `clingrove`, for all organisations.
- **K8** The realm is code, applied by keycloak-config-cli.
- K2-K7, K9-K12: see the E3 epic.
