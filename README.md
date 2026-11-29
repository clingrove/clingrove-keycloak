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
  dev/           dev-only content (seed users, test clients); never applied outside dev
docs/            spike notes (spike-config-cli.md: config-cli and Arabic on Keycloak 26)
scripts/         check-*.sh: assert the live realm (settings, user profile, roles, MFA flow; make test)
.github/workflows/ci.yml   yamllint + gitleaks on every PR and push to main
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
  must be safe to apply anywhere.
- One realm, `clingrove`, for all organisations (K1). Do not add other realms.
- **Clients: `fullScopeAllowed: false` and no default `roles` client scope.** Every Clingrove
  client must set `fullScopeAllowed: false` and must not have the built-in `roles` client
  scope (default or optional). Roles reach the token only as the flat `roles` claim of the
  `clingrove-api` scope, limited to the seven business roles by its scope mappings. With full
  scope allowed or the `roles` scope attached, the helper role `MFA_REQUIRED` (K5) and
  `realm_access` leak into tokens.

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

## Checks

```sh
make lint    # yamllint on realm/ (needs yamllint 1.38: pipx install yamllint==1.38.0)
make test    # check the live realm via the admin API (stack must be up)
```

CI runs `make lint` and gitleaks (full history) on every pull request and push to `main`.

## MFA at login (K5)

The realm's browser flow is `clingrove-browser` (`realm/base/40-flows.yaml`). TOTP is the
only second factor in v1.

- **Required** for users with the helper role `MFA_REQUIRED`, which comes with `ORG_ADMIN`,
  `CENTER_ADMIN` and `DOCTOR`. A user without TOTP set up is sent to TOTP setup on first login.
- **Optional** for everyone else: they are asked for a code only if they set up TOTP themselves.

After username and password there are two conditional subflows: `clingrove-mfa-required`
(has `MFA_REQUIRED`) and `clingrove-mfa-optional` (does not have `MFA_REQUIRED` and has TOTP
configured). The role conditions are opposites, so at most one subflow runs and nobody is asked
for a code twice. A single "user configured" check would not force setup for required users.
The direct grant flow stays the Keycloak default. `scripts/check-flow.sh` (`make test`) checks it.

## Decisions (E3)

The design decisions K1-K12 are recorded on the E3 · Keycloak epic in the Clingrove
Notion workspace. The ones this repo is built on:

- **K1** One realm, `clingrove`, for all organisations.
- **K8** The realm is code, applied by keycloak-config-cli.
- K2-K7, K9-K12: see the E3 epic.
