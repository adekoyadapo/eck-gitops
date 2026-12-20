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
        helm-lint helm-template \
        helm-patch helm-upgrade helm-patch-gated helm-upgrade-gated \
        helm-upgrade-plan helm-upgrade-images helm-upgrade-preflight helm-upgrade-snapshot \
        helm-upgrade-apply helm-upgrade-verify helm-upgrade-status helm-history helm-prune-images \
        helm-app-stop helm-app-start helm-app-report helm-traffic-peak helm-traffic-offpeak helm-traffic-pause \
        helm-rollback helm-rollback-check helm-rollback-apply \
        helm-rollback-restore helm-restore-check helm-stack-remove helm-restore-snapshot helm-restore-verify \
        helm-scenario-app-stopped helm-scenario-live-traffic helm-scenario-bad-tag \
        helm-scenario-restore-rollback helm-scenario-kibana-fail helm-scenario-step

# ── Lifecycle ───────────────────────────────────────────────────────────────

helm-up: ## Helm path: full bootstrap (cluster, charts, data, app, baseline snapshot) and print access details
	@bash scripts/helm/up.sh

helm-teardown: ## Helm path: delete the eck-helm cluster and generated/helm (asks first; without a terminal it refuses unless FORCE=1)
	@bash scripts/helm/teardown.sh

helm-status: ## Helm path: releases, eck-stack history, Elasticsearch/Kibana health, node versions and roles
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

helm-stack-apply: ## Helm path: helm upgrade --install eck-stack only (HELM_ES_VERSION, HELM_KB_VERSION, HELM_STACK_KIBANA=0, HELM_STACK_EXTRA_VALUES)
	@bash scripts/helm/stack.sh apply

helm-stack-wait-es: ## Helm path: follow the operator node by node until es01 is green on the desired version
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

# ── Upgrade: the whole sequence ─────────────────────────────────────────────
# TARGET_VERSION picks the version; without it the catalog (config/versions.yaml)
# gives the next step. APP_DURING_UPGRADE=offpeak|peak|pause|keep|stop.

helm-patch: ## Helm path: upgrade to the latest patch of the current minor (TARGET_VERSION optional)
	@bash scripts/helm/upgrade.sh run patch

helm-upgrade: ## Helm path: upgrade to the next valid version, minor or major (TARGET_VERSION optional)
	@bash scripts/helm/upgrade.sh run upgrade

helm-patch-gated: ## Helm path: helm-patch, stopping before each step to explain it (GATED_YES=1 answers)
	@GATED=1 bash scripts/helm/upgrade.sh run patch

helm-upgrade-gated: ## Helm path: helm-upgrade, stopping before each step to explain it (GATED_YES=1 answers)
	@GATED=1 bash scripts/helm/upgrade.sh run upgrade

# ── Upgrade: the same steps by hand, in this order ──────────────────────────
#   helm-upgrade-plan, helm-upgrade-images, helm-upgrade-preflight,
#   helm-app-stop or helm-traffic-<mode>, helm-upgrade-snapshot, helm-upgrade-apply,
#   helm-stack-wait-es, helm-stack-wait-kb, helm-upgrade-verify,
#   helm-app-report, helm-app-start or helm-traffic-peak, helm-history

helm-upgrade-plan: ## Helm path: pick and validate the target version (UPGRADE_MODE=patch|upgrade, TARGET_VERSION)
	@bash scripts/helm/upgrade.sh step resolve

helm-upgrade-images: ## Helm path: confirm the Elasticsearch and Kibana images of the planned version exist
	@bash scripts/helm/upgrade.sh step images

helm-upgrade-preflight: ## Helm path: health, node versions, snapshot repository and deprecations before an upgrade
	@bash scripts/helm/upgrade.sh step preflight

helm-upgrade-snapshot: ## Helm path: record document counts and take the pre-upgrade snapshot
	@bash scripts/helm/upgrade.sh step snapshot

helm-upgrade-apply: ## Helm path: helm upgrade eck-stack to the planned version (the operator then rolls the nodes)
	@bash scripts/helm/upgrade.sh step apply

helm-upgrade-verify: ## Helm path: node versions, health, document counts against the baseline, index and search smoke test
	@bash scripts/helm/upgrade.sh step verify

helm-upgrade-status: ## Helm path: where an upgrade stands (plan, release history, operator status, node versions)
	@bash scripts/helm/upgrade_status.sh

helm-history: ## Helm path: helm history of eck-stack and the node table
	@bash scripts/helm/upgrade.sh step history

helm-prune-images: ## Helm path: remove unused container images from the k3d nodes (each upgrade leaves the old version's images behind)
	@bash scripts/helm/prune_images.sh

# ── App control (through the search-demo release) ───────────────────────────

helm-app-stop: ## Helm path: scale search-demo to zero through its Helm release
	@bash scripts/helm/app.sh stop

helm-app-start: ## Helm path: scale search-demo back up through its Helm release (HELM_TRAFFIC_MODE optional)
	@bash scripts/helm/app.sh start

helm-app-report: ## Helm path: app error rate since the upgrade preflight (APP_MAX_FAIL_PCT)
	@bash scripts/helm/upgrade.sh step app-report

helm-traffic-peak: ## Helm path: set search-demo traffic to peak
	@bash scripts/helm/app.sh traffic peak

helm-traffic-offpeak: ## Helm path: set search-demo traffic to offpeak
	@bash scripts/helm/app.sh traffic offpeak

helm-traffic-pause: ## Helm path: pause search-demo traffic (the pod keeps running)
	@bash scripts/helm/app.sh traffic pause

# ── Rollback ────────────────────────────────────────────────────────────────

helm-rollback: ## Helm path: helm rollback eck-stack to the last good revision; refuses once a node runs the newer version
	@bash scripts/helm/rollback.sh run

helm-rollback-check: ## Helm path: say whether a Helm rollback is safe, and to which revision (ROLLBACK_REVISION optional)
	@bash scripts/helm/rollback.sh step check

helm-rollback-apply: ## Helm path: check, then helm rollback eck-stack (follow with helm-stack-wait-es, -kb, helm-verify)
	@bash scripts/helm/rollback.sh step apply

helm-rollback-restore: ## Helm path: reinstall the pre-upgrade version and restore the pre-upgrade snapshot (FORCE=1 skips the prompt)
	@bash scripts/helm/restore.sh run

helm-restore-check: ## Helm path: find and check the restore point (RESTORE_VERSION, SNAPSHOT_NAME optional)
	@bash scripts/helm/restore.sh step check

helm-stack-remove: ## Helm path: helm uninstall eck-stack and wait until nodes and volumes are gone (MinIO keeps the snapshots)
	@bash scripts/helm/stack.sh uninstall

helm-restore-snapshot: ## Helm path: restore the checked snapshot into the freshly installed cluster, through the API
	@bash scripts/helm/restore.sh step restore

helm-restore-verify: ## Helm path: compare document counts with the snapshot's baseline
	@bash scripts/helm/restore.sh step verify

# ── Scenarios (each runs start to finish and leaves the cluster healthy) ────

helm-scenario-app-stopped: ## Helm path scenario: stop the app, snapshot, upgrade, verify, start the app
	@bash scripts/helm/scenario.sh run app-stopped

helm-scenario-live-traffic: ## Helm path scenario: upgrade under live traffic; fails above APP_MAX_FAIL_PCT
	@bash scripts/helm/scenario.sh run live-traffic

helm-scenario-bad-tag: ## Helm path scenario: upgrade to an image that does not exist; recover with helm rollback
	@bash scripts/helm/scenario.sh run bad-tag

helm-scenario-restore-rollback: ## Helm path scenario: a finished upgrade is declared broken; helm rollback refuses; recover by restore
	@bash scripts/helm/scenario.sh run restore-rollback

helm-scenario-kibana-fail: ## Helm path scenario: break Kibana only through Helm values; recover with helm rollback
	@bash scripts/helm/scenario.sh run kibana-fail

helm-scenario-step: ## Helm path: one scenario step by hand (STEP=healthy|break-kibana|es-unaffected|serving|declare-broken)
	@bash scripts/helm/scenario.sh step $(STEP)

# ── Checks ──────────────────────────────────────────────────────────────────

helm-lint: ## Helm path: helm lint the local charts and shellcheck scripts/helm
	@bash scripts/helm/lint.sh

helm-template: ## Helm path: render the local charts with sample values (no cluster needed)
	@bash scripts/helm/lint.sh --template
