.DEFAULT_GOAL := help

LINT_PATHS := realm/

.PHONY: help lint test

help: ## List targets (default)
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

lint: ## Lint realm YAML (realm/)
	yamllint -s $(LINT_PATHS)

test: ## Run tests (placeholder)
	@echo "no tests yet"
