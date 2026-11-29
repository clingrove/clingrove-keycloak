#!/usr/bin/env bash
# Dev-content guard (CLG-94, G4/G5): realm/base/ is applied in every environment, so it
# must never hold dev clients, password grants, seed users or a users: list. Those live
# only in realm/dev/. Fails (exit 1) on the first kind of match and lists the lines.
# Usage: make lint   (also run in CI); optional arg: folder to check (default realm/base)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BASE_DIR="${1:-$REPO_DIR/realm/base}"

[[ -d "$BASE_DIR" ]] || { echo "check-no-dev-in-base: FAIL $BASE_DIR not found" >&2; exit 1; }

fail=0
check() {
  local what="$1"; shift
  local hits
  if hits="$(grep -rnE "$@" "$BASE_DIR" --include='*.yaml' --include='*.yml')"; then
    echo "check-no-dev-in-base: FAIL $what in realm/base/:" >&2
    echo "$hits" >&2
    fail=1
  fi
}

check "dev client (clingrove-dev-)"        -e 'clingrove-dev-'
check "password grant"                     -e 'directAccessGrantsEnabled:[[:space:]]*"?true"?'
check "dev user (@dev.local)"              -e '@dev\.local'
check "top-level users: key"               -e '^users:'

if [[ "$fail" -ne 0 ]]; then
  echo "check-no-dev-in-base: dev-only content belongs in realm/dev/" >&2
  exit 1
fi
echo "check-no-dev-in-base: PASS"
