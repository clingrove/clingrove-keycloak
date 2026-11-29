# Spike: keycloak-config-cli and Arabic on Keycloak 26 (CLG-87)

Result: **all six questions PASS**. keycloak-config-cli stays the way the realm is applied (K8);
the `--import-realm` fallback is not needed. The built-in login theme renders Arabic with RTL (K10).

## Versions used

| Component | Version | Source |
|---|---|---|
| Keycloak | `quay.io/keycloak/keycloak:26.8.2` (dev mode, `start-dev`) | pinned in `clingrove-infra/compose.yml` |
| keycloak-config-cli | `adorsys/keycloak-config-cli:6.6.0-26.8.1` | [v6.6.0 release](https://github.com/adorsys/keycloak-config-cli/releases/tag/v6.6.0) (2026-11-24) |
| image digest | `sha256:1fafe0823820981c5d33d0e7682a27a817f4a178ab6933387a5c2fca366f92f2` | Docker Hub |

Test setup (temp folder, not committed): one Keycloak container and config-cli run with
`docker run` on a shared network, realm `spike`, files `base/00-realm.yaml`,
`base/10-userprofile.yaml`, `dev/20-users.yaml`. Results were checked through the Admin REST
API and by fetching the login page.

## Q1 Release and image tag for Keycloak 26.8.2 — PASS

- Use **`adorsys/keycloak-config-cli:6.6.0-26.8.1`**. Tags are `<cli-version>-<keycloak-version>`;
  the suffix is the Keycloak admin-client version the image is built with. There is no
  `-26.8.2` build; 26.8.1 is the newest 26.8 build and talks to the 26.8.2 server without
  problems (log: `Server info available. Using version: 26.8.2`, all imports exit 0).
- 6.6.0 release notes: "Support for Keycloak 26.8.1 (default version, CI matrix, normalization
  baselines)" ([CHANGELOG 6.6.0](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/CHANGELOG.md)).
- Pin the exact tag, not `6.6.0-26` or `latest-26`: those aliases move to the newest Keycloak
  build of the major line ([#1741](https://github.com/adorsys/keycloak-config-cli/issues/1741)).
- 6.6.0 also protects `admin`, `create-realm` and all `realm-management` client roles from
  updates (`import.protected-roles.*`); we should not define them in our files anyway.
- [Docker Hub tags](https://hub.docker.com/r/adorsys/keycloak-config-cli/tags?name=6.6.0)

## Q2 Env variable substitution — PASS

- Enable with **`import.var-substitution.enabled=true`** (env: `IMPORT_VARSUBSTITUTION_ENABLED=true`).
  It is **off by default**.
- Syntax: **`$(env:NAME)`** (default prefix `$(` and suffix `)`, settings
  `import.var-substitution.prefix` / `.suffix`). Keycloak's own message keys like `${username}`
  are not touched because the prefix differs.
- `import.var-substitution.undefined-is-error=true` is the default: a missing variable fails the
  run instead of writing an empty value.
- Also available: `$(file:UTF-8:/run/secrets/x)` to read a Docker secret file.
- Verified: client secret `$(env:SPIKE_CLIENT_SECRET)` arrived in Keycloak as the env value.
- Source: [README · Variable substitution](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/README.md#variable-substitution)

```yaml
# realm/base/20-clients.yaml (example)
realm: clingrove
clients:
  - clientId: clingrove-backend
    publicClient: false
    serviceAccountsEnabled: true
    secret: "$(env:KC_BACKEND_CLIENT_SECRET)"
```

## Q3 Multiple import files and their order — PASS (with one rule)

- **`import.files.locations`** (env `IMPORT_FILES_LOCATIONS`) takes a comma-separated list of
  locations; each can be an Ant-style pattern
  ([docs/IMPORT.md](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/docs/IMPORT.md)).
- Order: locations in the order given; inside one location, files **sorted by name**
  ([`KeycloakImportProvider`](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/src/main/java/de/adorsys/keycloak/config/provider/KeycloakImportProvider.java),
  `.sorted(Map.Entry.comparingByKey())`). Verified with
  `IMPORT_FILES_LOCATIONS=/config/base/*.yaml,/config/dev/*.yaml`: log shows
  `00-realm` → `10-userprofile` → `dev/20-users`, and a `displayName` set in all three ended up
  as the value of the last file.
- **Rule:** files are **not merged**. Each file is imported on its own, in order. Fully managed
  lists (`clients`, `roles`, `groups`, `clientScopes`, `authenticationFlows`, `components`,
  `identityProviders`, `requiredActions`, ... see
  [docs/MANAGED.md](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/docs/MANAGED.md))
  are replaced by the later file. Verified: `dev/20-users.yaml` with a `clients:` list deleted
  the client defined in `base/00-realm.yaml`. So **each managed list lives in exactly one file**,
  and `realm/dev/` must not repeat a list that `realm/base/` owns.

```yaml
# clingrove-infra (example): config-cli service environment
IMPORT_FILES_LOCATIONS: "/config/base/*.yaml,/config/dev/*.yaml"   # dev
# IMPORT_FILES_LOCATIONS: "/config/base/*.yaml"                    # every other env
```

## Q4 Users not in the files are never deleted or modified — PASS

- **No extra setting is required.** Users are not a fully managed resource (they are absent
  from the table in [docs/MANAGED.md](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/docs/MANAGED.md)),
  so config-cli only creates/updates the users listed in `users:` and never deletes others.
- Keep **`import.remote-state.enabled=true`** (env `IMPORT_REMOTESTATE_ENABLED`, the default):
  purges then touch only resources config-cli created itself.
- Verified: a user created and later edited through the Admin API (`manual.user`) was unchanged
  (field-by-field diff empty) after three runs, including a run with a `users:` list and a run
  without any users. User count stayed 2.
- Note: users that *are* listed in a file are updated on every run, and `seed.user` was not
  deleted when `realm/dev/` was dropped. That is fine because seed users live only in
  `realm/dev/` (README rule). For listed users, `import.users.merge-roles` /
  `import.users.merge-groups` keep roles/groups added at runtime.

```yaml
# realm/dev/90-seed-users.yaml (example, dev only)
realm: clingrove
users:
  - username: dev.clinician
    enabled: true
    email: dev.clinician@example.test
    firstName: Dev
    lastName: Clinician
    credentials:
      - type: password
        value: "$(env:KC_DEV_SEED_PASSWORD)"
        temporary: false
```

## Q5 Declarative user profile — PASS (with one gotcha)

- Put the profile under the realm key **`userProfile`** with `attributes`, `groups` and
  **`unmanagedAttributePolicy`** (`ENABLED`, `ADMIN_VIEW`, `ADMIN_EDIT`; omit = disabled). The
  shape is the same as "Realm settings → User profile → JSON editor"
  ([CHANGELOG 5.7.0 and 6.1.10](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/CHANGELOG.md),
  [Keycloak: user profile](https://www.keycloak.org/docs/latest/server_admin/index.html#user-profile)).
- **Gotcha:** config-cli only imports `userProfile` if the same file sets the realm attribute
  **`userProfileEnabled: "true"`**. Without it the block is skipped silently (no log line at INFO),
  even though Keycloak 26 always has the user profile on
  ([`UserProfileImportService`](https://github.com/adorsys/keycloak-config-cli/blob/v6.6.0/src/main/java/de/adorsys/keycloak/config/service/UserProfileImportService.java)).
  Verified: first run without it left the default profile; second run with it applied
  `unmanagedAttributePolicy: ADMIN_VIEW` and the `org_id` attribute with admin-only permissions.
- The list replaces the whole profile, so keep the built-in `username`, `email`, `firstName`,
  `lastName` attributes in it.

```yaml
# realm/base/10-user-profile.yaml (example)
realm: clingrove
attributes:
  userProfileEnabled: "true"        # required, or config-cli skips userProfile
userProfile:
  unmanagedAttributePolicy: ADMIN_VIEW
  attributes:
    - name: username
      displayName: "${username}"
      validations:
        length: {min: 3, max: 255}
        username-prohibited-characters: {}
        up-username-not-idn-homograph: {}
      permissions: {view: [admin, user], edit: [admin, user]}
    - name: email
      displayName: "${email}"
      validations: {email: {}, length: {max: 255}}
      required: {roles: [user]}
      permissions: {view: [admin, user], edit: [admin, user]}
    # firstName, lastName as in the Keycloak default ...
    - name: org_id
      displayName: "Organisation"
      permissions: {view: [admin], edit: [admin]}
  groups:
    - name: user-metadata
      displayHeader: "User metadata"
```

## Q6 Built-in login theme renders Arabic with RTL — PASS

- Realm settings: `internationalizationEnabled: true`, `supportedLocales: [ar, en]`,
  `defaultLocale: en` ([Keycloak: internationalization](https://www.keycloak.org/docs/latest/server_admin/index.html#_internationalization)).
- Login page with `ui_locales=ar`, both built-in themes:

| Theme | `<html>` | Title / button |
|---|---|---|
| `keycloak.v2` (current built-in) | `lang="ar" dir="rtl"` | تسجيل الدخول إلى حسابك / تسجيل دخول |
| `keycloak` (v1) | `lang="ar" dir="rtl"` | تسجيل الدخول إلى حسابك / تسجيل دخول |
| `keycloak.v2`, `ui_locales=en` | `lang="en" dir="ltr"` | Sign in to your account / Sign In |

- The page shows a language switcher (`kc_locale=ar`, `kc_locale=en`). Recommendation: set
  `loginTheme: keycloak.v2`, the current built-in theme.

```yaml
# realm/base/00-realm.yaml (addition)
internationalizationEnabled: true
supportedLocales: [ar, en]
defaultLocale: en
loginTheme: keycloak.v2
```

## Settings summary for clingrove-infra

| Setting (env) | Value |
|---|---|
| image | `adorsys/keycloak-config-cli:6.6.0-26.8.1` |
| `KEYCLOAK_URL` | `http://keycloak:8080` |
| `KEYCLOAK_USER` / `KEYCLOAK_PASSWORD` | admin from Docker secret (`$(file:...)` or wrapper) |
| `KEYCLOAK_AVAILABILITYCHECK_ENABLED` | `true` (wait for Keycloak) |
| `IMPORT_VARSUBSTITUTION_ENABLED` | `true` |
| `IMPORT_FILES_LOCATIONS` | dev: `/config/base/*.yaml,/config/dev/*.yaml`; else `/config/base/*.yaml` |
| `IMPORT_REMOTESTATE_ENABLED` | `true` (default, keep) |

## Fallback

Not needed: Q1 and Q4 pass. The built-in `--import-realm` stays unused.
