.DEFAULT_GOAL := help

LINT_PATHS := realm/

.PHONY: help lint test

help: ## List targets (default)
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

lint: ## Lint realm YAML (realm/) and check realm/base/ has no dev content
	yamllint -s $(LINT_PATHS)
	@bash scripts/check-no-dev-in-base.sh

test: ## Run every scripts/check-*.sh, then scripts/test-realm.sh (live realm; stack must be up)
	@set -e; for s in scripts/check-*.sh; do echo "== $$s"; bash "$$s"; done
	@echo "== scripts/test-realm.sh"
	@bash scripts/test-realm.sh
