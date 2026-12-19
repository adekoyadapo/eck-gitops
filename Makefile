SHELL := /bin/bash
-include .env
export

.PHONY: help up reset teardown preflight validate cluster ingress eck argocd gitea gitea-repo watch minio \
        app-build app-deploy app-status traffic-peak traffic-offpeak traffic-pause app-stats app-logs \
        tools-argocd tools-mc argocd-repo-credentials argocd-login bootstrap-argocd \
        bootstrap-data gate0 snapshot-take snapshot-verify restore-drill scratch-branch clean-scratch upgrade-preflight upgrade-prepare \
        upgrade-push upgrade-sync upgrade verify-gates verify-gate0 verify-gate1 verify-gate2 \
        verify-gate3 verify-gate4 verify-smoke scenario-happy scenario-bad-tag \
        scenario-mid-upgrade-fail scenario-restore-rollback scenario-kibana-fail \
        port-forward creds status logs publish-sample push-github minio-wipe

help: ## Show available targets
	@grep -hE '^[a-zA-Z0-9_-]+:.*?## ' $(MAKEFILE_LIST) | sort | \
	  awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[36m%-26s\033[0m %s\n", $$1, $$2}'

# ── Lifecycle & Core Infrastructure ─────────────────────────────────────────

up: preflight validate cluster ingress eck argocd gitea gitea-repo minio bootstrap-argocd bootstrap-data app-deploy traffic-pause gate0 ## Full bootstrap through gate0

reset: teardown ## Full clean restart
	@rm -rf generated

teardown: ## Delete k3d cluster and clean up generated files
	@bash scripts/teardown.sh

preflight: ## Tool + RAM check; write generated/runtime.env
	@bash scripts/preflight.sh

validate: ## Confirm image tags exist on registry
	@bash scripts/validate_version.sh

cluster: ## Create k3d cluster (idempotent)
	@bash scripts/create_cluster.sh

ingress: ## Install ingress-nginx
	@bash scripts/install_ingress.sh

eck: ## Install ECK (CRDs -> operator -> license)
	@if [ -f scripts/install_eck.sh ]; then bash scripts/install_eck.sh; else echo "scripts/install_eck.sh not implemented yet"; fi

argocd: ## Install Argo CD in cluster
	@if [ -f scripts/install_argocd.sh ]; then bash scripts/install_argocd.sh; else echo "scripts/install_argocd.sh not implemented yet"; fi

gitea: ## Install in-cluster Gitea (Helm, SQLite, ingress)
	@bash scripts/install_gitea.sh

gitea-repo: ## Create eck-gitops repo in Gitea, wire Argo secret, push main
	@bash scripts/gitea_repo.sh

watch: ## Live view of stack pods and Argo CD apps (k9s if installed)
	@bash scripts/watch.sh

minio: ## Install MinIO with retained PVC and S3 credentials
	@if [ -f scripts/install_minio.sh ]; then bash scripts/install_minio.sh; else echo "scripts/install_minio.sh not implemented yet"; fi

# ── Tooling & GitOps Bootstrap ──────────────────────────────────────────────

tools-argocd: ## Install argocd CLI or wrap via container
	@if [ -f scripts/tools_argocd.sh ]; then bash scripts/tools_argocd.sh; else echo "scripts/tools_argocd.sh not implemented yet"; fi

tools-mc: ## Install MinIO client (mc) or wrap via container
	@if [ -f scripts/tools_mc.sh ]; then bash scripts/tools_mc.sh; else echo "scripts/tools_mc.sh not implemented yet"; fi

argocd-repo-credentials: ## Create Argo repo Secret for in-cluster Gitea (generated creds, never committed)
	@if [ -f scripts/bootstrap_repo.sh ]; then bash scripts/bootstrap_repo.sh; elif [ -f scripts/argocd_repo_credentials.sh ]; then bash scripts/argocd_repo_credentials.sh; else echo "scripts/bootstrap_repo.sh not implemented yet"; fi

argocd-login: ## CLI login via port-forward
	@if [ -f scripts/argocd_login.sh ]; then bash scripts/argocd_login.sh; else echo "scripts/argocd_login.sh not implemented yet"; fi

bootstrap-argocd: ## Apply Argo project and seed application
	@if [ -f scripts/bootstrap_argocd.sh ]; then bash scripts/bootstrap_argocd.sh; else echo "scripts/bootstrap_argocd.sh not implemented yet"; fi

bootstrap-data: ## Seed initial Elasticsearch data and indices
	@if [ -f scripts/bootstrap_data.sh ]; then bash scripts/bootstrap_data.sh; else echo "scripts/bootstrap_data.sh not implemented yet"; fi

gate0: ## SLM policy setup, baseline snapshot, and restore drill
	@bash scripts/gate0.sh

app-build: ## Build search-demo image and import into k3d
	@bash scripts/app_build.sh

app-deploy: app-build ## Elasticsearch app setup, secrets, and manifests
	@bash scripts/app_deploy.sh

app-status: ## Search-demo Deployment and traffic mode
	@bash -c 'source scripts/common.sh; kctl -n "$${APP_NAMESPACE:-search-demo}" get deploy,svc,pods 2>/dev/null; bash scripts/traffic.sh status'

app-stats: ## Fetch /stats JSON from search-demo
	@bash -c 'source scripts/common.sh; kctl -n "$${APP_NAMESPACE:-search-demo}" run stats-curl-$$(date +%s) --restart=Never --rm -i --image=curlimages/curl:8.11.1 --command -- curl -sf "http://$${APP_SERVICE:-search-demo}.$${APP_NAMESPACE:-search-demo}.svc.cluster.local:8080/stats"'

app-logs: ## Logs from search-demo pod
	@bash -c 'source scripts/common.sh; kctl -n "$${APP_NAMESPACE:-search-demo}" logs deploy/search-demo --tail=100'

traffic-peak: ## Set traffic mode peak
	@bash scripts/traffic.sh peak

traffic-offpeak: ## Set traffic mode offpeak
	@bash scripts/traffic.sh offpeak

traffic-pause: ## Pause search-demo traffic (gate0 baselines)
	@bash scripts/traffic.sh pause

snapshot-take: ## Execute SLM / on-demand snapshot to MinIO
	@bash scripts/snapshot_take.sh

snapshot-verify: ## Verify latest snapshot SUCCESS and freshness
	@bash scripts/snapshot_verify.sh

restore-drill: ## Restore drill with doc-count validation and cleanup
	@bash scripts/restore_drill.sh

# ── Branch & Upgrade Workflow ───────────────────────────────────────────────

scratch-branch: ## Create disposable scratch branch for upgrade run
	@if [ -f scripts/scratch_branch.sh ]; then bash scripts/scratch_branch.sh $(RUN_ID); else echo "scripts/scratch_branch.sh not implemented yet"; fi

clean-scratch: ## Clean up local and remote scratch branches
	@if [ -f scripts/clean_scratch.sh ]; then bash scripts/clean_scratch.sh $(RUN_ID); else echo "scripts/clean_scratch.sh not implemented yet"; fi

upgrade-preflight: ## Local preflight check mirroring PreSync hook
	@if [ -f scripts/upgrade_preflight.sh ]; then bash scripts/upgrade_preflight.sh; else echo "scripts/upgrade_preflight.sh not implemented yet"; fi

upgrade-prepare: ## Prepare cluster for upgrade (shard routing, primaries)
	@if [ -f scripts/upgrade_prepare.sh ]; then bash scripts/upgrade_prepare.sh; else echo "scripts/upgrade_prepare.sh not implemented yet"; fi

upgrade-push: ## Bump values to ES_VERSION_TO and commit scratch branch
	@if [ -f scripts/upgrade_push.sh ]; then bash scripts/upgrade_push.sh $(RUN_ID); else echo "scripts/upgrade_push.sh not implemented yet"; fi

upgrade-sync: ## Manual argocd app set + sync + wait
	@if [ -f scripts/upgrade_sync.sh ]; then bash scripts/upgrade_sync.sh $(RUN_ID); else echo "scripts/upgrade_sync.sh not implemented yet"; fi


# ── Verification Gates ──────────────────────────────────────────────────────

verify-gates: ## Run verification gates across the cluster
	@if [ -f scripts/verify_gates.sh ]; then bash scripts/verify_gates.sh; else echo "scripts/verify_gates.sh not implemented yet"; fi

verify-gate0: ## Verify Gate 0 (baseline SLM and restore drill)
	@if [ -f scripts/verify_gate0.sh ]; then bash scripts/verify_gate0.sh; else echo "scripts/verify_gate0.sh not implemented yet"; fi

verify-gate1: ## Verify Gate 1 (preflight & image validation)
	@if [ -f scripts/verify_gate1.sh ]; then bash scripts/verify_gate1.sh; else echo "scripts/verify_gate1.sh not implemented yet"; fi

verify-gate2: ## Verify Gate 2 (sync wave 10 - Elasticsearch upgrade)
	@if [ -f scripts/verify_gate2.sh ]; then bash scripts/verify_gate2.sh; else echo "scripts/verify_gate2.sh not implemented yet"; fi

verify-gate3: ## Verify Gate 3 (sync wave 20 - Kibana upgrade)
	@if [ -f scripts/verify_gate3.sh ]; then bash scripts/verify_gate3.sh; else echo "scripts/verify_gate3.sh not implemented yet"; fi

verify-gate4: ## Verify Gate 4 (sync wave 30 - PostSync health and counts)
	@if [ -f scripts/verify_gate4.sh ]; then bash scripts/verify_gate4.sh; else echo "scripts/verify_gate4.sh not implemented yet"; fi

verify-smoke: ## Run search and index smoke tests
	@if [ -f scripts/verify_smoke.sh ]; then bash scripts/verify_smoke.sh; else echo "scripts/verify_smoke.sh not implemented yet"; fi

# ── Scenarios ───────────────────────────────────────────────────────────────

scenario-happy: ## Scenario 1: Happy-path minor upgrade 9.5.3 -> 9.6.0
	@if [ -f scripts/scenario_happy.sh ]; then bash scripts/scenario_happy.sh; elif [ -f scripts/scenario_1.sh ]; then bash scripts/scenario_1.sh; else echo "scripts/scenario_happy.sh not implemented yet"; fi

scenario-bad-tag: ## Scenario 2: Upgrade with non-existent image tag
	@if [ -f scripts/scenario_bad_tag.sh ]; then bash scripts/scenario_bad_tag.sh; elif [ -f scripts/scenario_2.sh ]; then bash scripts/scenario_2.sh; else echo "scripts/scenario_bad_tag.sh not implemented yet"; fi

scenario-mid-upgrade-fail: ## Scenario 3: Failed verification / stuck health mid-upgrade
	@if [ -f scripts/scenario_mid_upgrade_fail.sh ]; then bash scripts/scenario_mid_upgrade_fail.sh; elif [ -f scripts/scenario_3.sh ]; then bash scripts/scenario_3.sh; else echo "scripts/scenario_mid_upgrade_fail.sh not implemented yet"; fi

scenario-restore-rollback: ## Scenario 4: Version/data rollback via snapshot restore
	@if [ -f scripts/scenario_restore_rollback.sh ]; then bash scripts/scenario_restore_rollback.sh; elif [ -f scripts/scenario_4.sh ]; then bash scripts/scenario_4.sh; elif [ -f scripts/restore_rollback.sh ]; then bash scripts/restore_rollback.sh; else echo "scripts/scenario_restore_rollback.sh not implemented yet"; fi

scenario-kibana-fail: ## Scenario 5: Kibana-only failure and feature-state rollback
	@if [ -f scripts/scenario_kibana_fail.sh ]; then bash scripts/scenario_kibana_fail.sh; elif [ -f scripts/scenario_5.sh ]; then bash scripts/scenario_5.sh; else echo "scripts/scenario_kibana_fail.sh not implemented yet"; fi

# ── Operations & Diagnostics ────────────────────────────────────────────────

port-forward: ## Offline ES/KB access via kubectl port-forward
	@if [ -f scripts/port_forward.sh ]; then bash scripts/port_forward.sh; else echo "scripts/port_forward.sh not implemented yet"; fi

creds: ## Print cluster credentials and service endpoints
	@bash -c 'set -euo pipefail; \
	  source scripts/common.sh; \
	  [[ -f generated/runtime.env ]] && source generated/runtime.env; \
	  host="$${HOST_IP_DASHED:-127-0-0-1}"; \
	  echo "Elasticsearch: $${ES_URL:-https://es01.$${host}.sslip.io}"; \
	  echo "Kibana:       $${KB_URL:-https://kb01.$${host}.sslip.io}"; \
	  echo "Gitea:        $${GITEA_URL:-http://gitea.$${host}.sslip.io}"; \
	  echo "Argo CD UI:   https://localhost:$${ARGOCD_LOCAL_PORT:-8080}  (make argocd-login)"; \
	  if [[ -f generated/gitea.env ]]; then echo "Gitea admin:  see generated/gitea.env"; fi'

status: ## Show cluster health, node versions, and Argo CD sync status
	@bash -c 'set -euo pipefail; \
	  source scripts/common.sh; \
	  [[ -f generated/runtime.env ]] && source generated/runtime.env; \
	  host="$${HOST_IP_DASHED:-127-0-0-1}"; \
	  echo "URLs:"; \
	  echo "  ES:    $${ES_URL:-https://es01.$${host}.sslip.io}"; \
	  echo "  KB:    $${KB_URL:-https://kb01.$${host}.sslip.io}"; \
	  echo "  Gitea: $${GITEA_URL:-http://gitea.$${host}.sslip.io}"; \
	  echo "  Argo:  http://localhost:$${ARGOCD_LOCAL_PORT:-8080}"; \
	  echo ""; \
	  kctl get elasticsearch,kibana -A 2>/dev/null || true; \
	  kctl get applications.argoproj.io -n "$${ARGOCD_NAMESPACE:-argocd}" 2>/dev/null || true'

logs: ## Tail ECK operator and stack logs
	@if [ -f scripts/logs.sh ]; then bash scripts/logs.sh; else echo "scripts/logs.sh not implemented yet"; fi

publish-sample: ## Redact docs/runs/<run-id> into docs/samples/<run-id>
	@if [ -f scripts/publish_sample.sh ]; then bash scripts/publish_sample.sh $(RUN_ID); elif [ -f scripts/collect_evidence.sh ]; then bash scripts/collect_evidence.sh $(RUN_ID); else echo "scripts/publish_sample.sh not implemented yet"; fi

push-github: ## Mirror main and committed docs/samples to GitHub
	@bash scripts/push_github.sh

minio-wipe: ## Wipe retained MinIO PVC data for full reset
	@if [ -f scripts/minio_wipe.sh ]; then bash scripts/minio_wipe.sh; else echo "scripts/minio_wipe.sh not implemented yet"; fi

upgrade: ## Run minor upgrade
	@bash scripts/upgrade.sh upgrade

patch: ## Run patch upgrade
	@bash scripts/upgrade.sh patch

upgrade-gated: ## Run minor upgrade with interactive gates
	@bash scripts/upgrade.sh upgrade-gated

patch-gated: ## Run patch upgrade with interactive gates
	@bash scripts/upgrade.sh patch-gated

rollback-config: ## Rollback config-only failure
	@bash scripts/rollback_config.sh

rollback-restore: ## Rollback version/data failure via snapshot restore
	@if [ -f scripts/scenario_restore_rollback.sh ]; then bash scripts/scenario_restore_rollback.sh; else bash scripts/restore_rollback.sh; fi

upgrade-status: ## Show upgrade status
	@bash scripts/upgrade_status.sh
