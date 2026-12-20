# Helm path: the same Elasticsearch lifecycle as the GitOps path, driven only by
# Helm (no Argo CD, no Gitea, no kubectl apply). Included by the root Makefile;
# see docs/helm/README.md and docs/flow/CONTRACT.md.
#
# Cluster eck-helm, kube context k3d-eck-helm, state in generated/helm/. Both
# paths bind host ports 80/443, so only one of the two clusters runs at a time.

.PHONY: helm-up helm-teardown helm-status helm-creds helm-urls helm-verify \
        helm-preflight helm-cluster helm-ingress helm-operator helm-minio \
        helm-stack helm-stack-apply helm-stack-wait-es helm-stack-wait-kb \
        helm-seed helm-app-build helm-app \
        helm-snapshot-setup helm-snapshot-baseline helm-snapshot helm-snapshot-verify helm-snapshot-list \
        helm-lint helm-template

# ── Lifecycle ───────────────────────────────────────────────────────────────

helm-up: ## Helm path: full bootstrap (cluster, charts, data, app, baseline snapshot) and print access details
	@bash scripts/helm/up.sh

helm-teardown: ## Helm path: delete the eck-helm cluster and generated/helm (FORCE=1 skips the prompt)
	@bash scripts/helm/teardown.sh

helm-status: ## Helm path: releases, Elasticsearch/Kibana health, node versions and roles
	@bash scripts/helm/status.sh

helm-creds: ## Helm path: print every ingress URL and credential; write generated/helm/access.txt
	@bash scripts/helm/access.sh

helm-urls: ## Helm path: print every ingress URL without passwords
	@bash scripts/helm/access.sh --urls-only

helm-verify: ## Helm path: verify releases, versions, topology, Kibana, app and snapshot through ingress
	@bash scripts/helm/verify.sh

# ── Stages of helm-up (each idempotent, each can be rerun alone) ────────────

helm-preflight: ## Helm path: tool, Helm, Docker and port checks; write generated/helm/runtime.env
	@bash scripts/helm/preflight.sh

helm-cluster: ## Helm path: create k3d cluster eck-helm (1 server, 3 agents)
	@bash scripts/helm/cluster.sh

helm-ingress: ## Helm path: install ingress-nginx (official chart, pinned)
	@bash scripts/helm/ingress.sh

helm-operator: ## Helm path: install the ECK operator (elastic/eck-operator, pinned)
	@bash scripts/helm/operator.sh

helm-minio: ## Helm path: install MinIO (local chart: TLS, retained PVC, bucket)
	@bash scripts/helm/minio.sh

helm-stack: ## Helm path: install eck-stack and wait for Elasticsearch es01 and Kibana kb01
	@bash scripts/helm/stack.sh

helm-stack-apply: ## Helm path: helm upgrade --install eck-stack only (HELM_ES_VERSION / HELM_KB_VERSION optional)
	@bash scripts/helm/stack.sh apply

helm-stack-wait-es: ## Helm path: wait until es01 is green on the desired version
	@bash scripts/helm/stack.sh wait-es

helm-stack-wait-kb: ## Helm path: wait until kb01 is available
	@bash scripts/helm/stack.sh wait-kb

helm-seed: ## Helm path: ILM policies, index templates, orders index and logs data stream
	@bash scripts/helm/seed.sh

helm-app-build: ## Helm path: build search-demo and import it into eck-helm
	@bash scripts/helm/app_build.sh

helm-app: ## Helm path: install search-demo (local chart; HELM_TRAFFIC_MODE=peak|offpeak|pause)
	@bash scripts/helm/app.sh

helm-snapshot-setup: ## Helm path: register the MinIO snapshot repository and the SLM policy
	@bash scripts/helm/snapshot.sh setup

helm-snapshot-baseline: ## Helm path: take the baseline snapshot unless one exists for this version (FORCE_SNAPSHOT=1)
	@bash scripts/helm/snapshot.sh baseline

# ── Snapshots ───────────────────────────────────────────────────────────────

helm-snapshot: ## Helm path: take a snapshot now and wait for SUCCESS (SNAPSHOT_NAME optional)
	@bash scripts/helm/snapshot.sh take

helm-snapshot-verify: ## Helm path: check a snapshot is SUCCESS (SNAPSHOT_NAME, default latest)
	@bash scripts/helm/snapshot.sh verify

helm-snapshot-list: ## Helm path: list snapshots in the MinIO repository
	@bash scripts/helm/snapshot.sh list

# ── Checks ──────────────────────────────────────────────────────────────────

helm-lint: ## Helm path: helm lint the local charts and shellcheck scripts/helm
	@bash scripts/helm/lint.sh

helm-template: ## Helm path: render the local charts with sample values (no cluster needed)
	@bash scripts/helm/lint.sh --template
