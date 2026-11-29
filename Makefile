.DEFAULT_GOAL := help

LINT_PATHS := realm/

.PHONY: help lint test

help: ## List targets (default)
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

lint: ## Lint realm YAML (realm/) and check realm/base/ has no dev content
	yamllint -s $(LINT_PATHS)
	@bash scripts/check-no-dev-in-base.sh

test: ## Check the live realm (check-realm-settings.sh, check-user-profile.sh, check-roles.sh, check-flow.sh, check-clients.sh; stack must be up)
	@bash scripts/check-realm-settings.sh
	@bash scripts/check-user-profile.sh
	@bash scripts/check-roles.sh
	@bash scripts/check-flow.sh
	@bash scripts/check-clients.sh
