# ECE path: upgrading Elasticsearch on Elastic Cloud Enterprise via Deployments API.
# Included by the root Makefile; see docs/ece/README.md.

.PHONY: ece-up ece-teardown ece-status ece-creds \
        ece-preflight ece-upgrade ece-chain ece-lint ece-help \
        ece-clean ece-scenario-fail ece-rollback \
        ece-app-start ece-app-stop ece-app-mode ece-app-report

ece-help: ## Show ECE targets
	@grep -hE '^ece-[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | sort | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-26s\033[0m %s\n", $$1, $$2}'

ece-preflight: ## Check ECE credentials, connectivity, versions, and capacity
	@bash scripts/ece/preflight.sh

ece-up: ## Create eck-flow deployment on ECE and start search-demo app
	@ECE_CALLER_MAKE_UP=1 bash scripts/ece/up.sh
	@if [ "$${ECE_DEPLOY_APP:-1}" != "0" ]; then \
	  ECE_UP_SOFT=1 bash scripts/ece/app_start.sh || { \
	    if [ "$${ECE_APP_REQUIRED:-0}" = "1" ]; then exit 1; fi; \
	  }; \
	else \
	  echo "Skipping search-demo app startup (ECE_DEPLOY_APP=0)."; \
	fi

ece-upgrade: ## Upgrade ECE deployment to ECE_TARGET_VERSION
	@bash scripts/ece/upgrade.sh

ece-chain: ## Run a chain of upgrades (ECE_PATH)
	@bash scripts/ece/chain.sh

ece-teardown: ## Delete eck-flow deployment (requires FORCE=1)
	@bash scripts/ece/teardown.sh

ece-status: ## Show ECE deployment and search-demo app status
	@bash scripts/ece/status.sh

ece-creds: ## Write ECE credentials to a file and print path
	@bash scripts/ece/creds.sh

ece-lint: ## Lint ECE scripts
	@bash scripts/ece/lint.sh

ece-clean: ## Delete all shut down/failed eck-flow deployments and clean local state
	@bash scripts/ece/clean.sh

ece-scenario-fail: ## Trigger a plan failure safely
	@bash scripts/ece/scenario_fail.sh

ece-rollback: ## Cancel a pending failed plan to rollback
	@bash scripts/ece/rollback.sh

ece-app-start: ## Start local search-demo app against ECE deployment
	@bash scripts/ece/app_start.sh

ece-app-stop: ## Stop local search-demo app
	@bash scripts/ece/app_stop.sh

ece-app-mode: ## Set search-demo traffic mode (MODE=offpeak|peak)
	@bash scripts/ece/app_mode.sh

ece-app-report: ## Report search-demo traffic stats
	@bash scripts/ece/app_report.sh
