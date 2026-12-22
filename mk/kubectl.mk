# kubectl path: the same Elasticsearch lifecycle as the GitOps and Helm paths,
# driven only by `kubectl apply` of plain YAML manifests (no Argo CD, no Gitea,
# no Helm). Included by the root Makefile; see docs/kubectl/README.md and
# docs/flow/CONTRACT.md.
#
# Cluster eck-kubectl, kube context k3d-eck-kubectl, manifests in
# kubectl/manifests/, state in generated/kubectl/. All three paths bind host
# ports 80/443, so only one of the three clusters runs at a time.

.PHONY: kubectl-up kubectl-teardown kubectl-status kubectl-creds kubectl-urls kubectl-verify \
        kubectl-preflight kubectl-cluster kubectl-ingress kubectl-operator kubectl-minio \
        kubectl-stack kubectl-stack-apply kubectl-stack-wait-es kubectl-stack-wait-kb kubectl-diff \
        kubectl-seed kubectl-app-build kubectl-app \
        kubectl-snapshot-setup kubectl-snapshot-baseline kubectl-snapshot kubectl-snapshot-verify kubectl-snapshot-list \
        kubectl-lint kubectl-template \
        kubectl-patch kubectl-upgrade kubectl-patch-gated kubectl-upgrade-gated \
        kubectl-upgrade-plan kubectl-upgrade-images kubectl-upgrade-preflight kubectl-upgrade-snapshot \
        kubectl-upgrade-apply kubectl-upgrade-apply-kibana kubectl-upgrade-verify kubectl-upgrade-status kubectl-history kubectl-prune-images \
        kubectl-app-stop kubectl-app-start kubectl-app-report kubectl-traffic-peak kubectl-traffic-offpeak kubectl-traffic-pause \
        kubectl-rollback kubectl-rollback-check kubectl-rollback-apply \
        kubectl-rollback-restore kubectl-restore-check kubectl-stack-remove kubectl-restore-snapshot kubectl-restore-verify \
        kubectl-scenario-app-stopped kubectl-scenario-live-traffic kubectl-scenario-bad-tag \
        kubectl-scenario-restore-rollback kubectl-scenario-kibana-fail kubectl-scenario-step

# ── Lifecycle ───────────────────────────────────────────────────────────────

kubectl-up: ## kubectl path: full bootstrap (cluster, manifests, data, app, baseline snapshot) and print access details
	@bash scripts/kubectl/up.sh

kubectl-teardown: ## kubectl path: delete the eck-kubectl cluster and generated/kubectl (asks first; without a terminal it refuses unless FORCE=1)
	@bash scripts/kubectl/teardown.sh

kubectl-status: ## kubectl path: workloads, applied manifests, Elasticsearch/Kibana health, node versions and roles
	@bash scripts/kubectl/status.sh

kubectl-creds: ## kubectl path: print every ingress URL and credential; write generated/kubectl/access.txt
	@bash scripts/kubectl/access.sh

kubectl-urls: ## kubectl path: print every ingress URL without passwords
	@bash scripts/kubectl/access.sh --urls-only

kubectl-verify: ## kubectl path: verify components, versions, topology, Kibana, app and snapshot through ingress
	@bash scripts/kubectl/verify.sh

# ── Stages of kubectl-up (each idempotent, each can be rerun alone) ────────────

kubectl-preflight: ## kubectl path: tool, Docker and port checks; write generated/kubectl/runtime.env
	@bash scripts/kubectl/preflight.sh

kubectl-cluster: ## kubectl path: create k3d cluster eck-kubectl (1 server, 3 agents)
	@bash scripts/kubectl/cluster.sh

kubectl-ingress: ## kubectl path: kubectl apply the ingress-nginx static manifest (pinned)
	@bash scripts/kubectl/ingress.sh

kubectl-operator: ## kubectl path: kubectl apply the ECK crds.yaml and operator.yaml (pinned)
	@bash scripts/kubectl/operator.sh

kubectl-minio: ## kubectl path: kubectl apply kubectl/manifests/minio (TLS, PVC, bucket)
	@bash scripts/kubectl/minio.sh

kubectl-stack: ## kubectl path: kubectl apply kubectl/manifests/stack and wait for Elasticsearch es01 and Kibana kb01
	@bash scripts/kubectl/stack.sh

kubectl-stack-apply: ## kubectl path: kubectl apply the stack manifests only (KUBECTL_ES_VERSION, KUBECTL_KB_VERSION, KUBECTL_STACK_KIBANA=0, KUBECTL_STACK_KB_PATCH_FILE)
	@bash scripts/kubectl/stack.sh apply

kubectl-diff: ## kubectl path: kubectl diff of the stack manifests against the cluster; changes nothing (KUBECTL_ES_VERSION to preview an upgrade)
	@bash scripts/kubectl/stack.sh diff

kubectl-stack-wait-es: ## kubectl path: follow the operator node by node until es01 is green on the desired version
	@bash scripts/kubectl/stack.sh wait-es

kubectl-stack-wait-kb: ## kubectl path: wait until kb01 is available
	@bash scripts/kubectl/stack.sh wait-kb

kubectl-seed: ## kubectl path: ILM policies, index templates, orders index and logs data stream
	@bash scripts/kubectl/seed.sh

kubectl-app-build: ## kubectl path: build search-demo and import it into eck-kubectl
	@bash scripts/kubectl/app_build.sh

kubectl-app: ## kubectl path: kubectl apply kubectl/manifests/search-demo (KUBECTL_TRAFFIC_MODE=peak|offpeak|pause)
	@bash scripts/kubectl/app.sh

kubectl-snapshot-setup: ## kubectl path: register the MinIO snapshot repository and the SLM policy
	@bash scripts/kubectl/snapshot.sh setup

kubectl-snapshot-baseline: ## kubectl path: take the baseline snapshot unless one exists for this version (FORCE_SNAPSHOT=1)
	@bash scripts/kubectl/snapshot.sh baseline

# ── Snapshots ───────────────────────────────────────────────────────────────

kubectl-snapshot: ## kubectl path: take a snapshot now and wait for SUCCESS (SNAPSHOT_NAME optional)
	@bash scripts/kubectl/snapshot.sh take

kubectl-snapshot-verify: ## kubectl path: check a snapshot is SUCCESS (SNAPSHOT_NAME, default latest)
	@bash scripts/kubectl/snapshot.sh verify

kubectl-snapshot-list: ## kubectl path: list snapshots in the MinIO repository
	@bash scripts/kubectl/snapshot.sh list

# ── Upgrade: the whole sequence ─────────────────────────────────────────────
# TARGET_VERSION picks the version; without it the catalog (config/versions.yaml)
# gives the next step. APP_DURING_UPGRADE=offpeak|peak|pause|keep|stop.

kubectl-patch: ## kubectl path: upgrade to the latest patch of the current minor (TARGET_VERSION optional)
	@bash scripts/kubectl/upgrade.sh run patch

kubectl-upgrade: ## kubectl path: upgrade to the next valid version, minor or major (TARGET_VERSION optional)
	@bash scripts/kubectl/upgrade.sh run upgrade

kubectl-patch-gated: ## kubectl path: kubectl-patch, stopping before each step to explain it (GATED_YES=1 answers)
	@GATED=1 bash scripts/kubectl/upgrade.sh run patch

kubectl-upgrade-gated: ## kubectl path: kubectl-upgrade, stopping before each step to explain it (GATED_YES=1 answers)
	@GATED=1 bash scripts/kubectl/upgrade.sh run upgrade

# ── Upgrade: the same steps by hand, in this order ──────────────────────────
#   kubectl-upgrade-plan, kubectl-upgrade-images, kubectl-upgrade-preflight,
#   kubectl-app-stop or kubectl-traffic-<mode>, kubectl-upgrade-snapshot, kubectl-upgrade-apply,
#   kubectl-stack-wait-es, kubectl-upgrade-apply-kibana, kubectl-stack-wait-kb, kubectl-upgrade-verify,
#   kubectl-app-report, kubectl-app-start or kubectl-traffic-peak, kubectl-history

kubectl-upgrade-plan: ## kubectl path: pick and validate the target version (UPGRADE_MODE=patch|upgrade, TARGET_VERSION)
	@bash scripts/kubectl/upgrade.sh step resolve

kubectl-upgrade-images: ## kubectl path: confirm the Elasticsearch and Kibana images of the planned version exist
	@bash scripts/kubectl/upgrade.sh step images

kubectl-upgrade-preflight: ## kubectl path: health, node versions, snapshot repository and deprecations before an upgrade
	@bash scripts/kubectl/upgrade.sh step preflight

kubectl-upgrade-snapshot: ## kubectl path: record document counts and take the pre-upgrade snapshot
	@bash scripts/kubectl/upgrade.sh step snapshot

kubectl-upgrade-apply: ## kubectl path: kubectl apply the planned version to Elasticsearch (the operator then rolls the nodes; Kibana follows in its own apply)
	@bash scripts/kubectl/upgrade.sh step apply

kubectl-upgrade-apply-kibana: ## kubectl path: kubectl apply the planned version to Kibana, once every Elasticsearch node runs it
	@bash scripts/kubectl/upgrade.sh step apply-kibana

kubectl-upgrade-verify: ## kubectl path: node versions, health, document counts against the baseline, index and search smoke test
	@bash scripts/kubectl/upgrade.sh step verify

kubectl-upgrade-status: ## kubectl path: where an upgrade stands (plan, applied manifests, operator status, node versions)
	@bash scripts/kubectl/upgrade_status.sh

kubectl-history: ## kubectl path: every set of stack manifests that was applied (generated/kubectl/applied.tsv) and the node table
	@bash scripts/kubectl/upgrade.sh step history

kubectl-prune-images: ## kubectl path: remove unused container images from the k3d nodes (each upgrade leaves the old version's images behind)
	@bash scripts/kubectl/prune_images.sh

# ── App control ─────────────────────────────────────────────────────────────

kubectl-app-stop: ## kubectl path: kubectl scale search-demo to zero
	@bash scripts/kubectl/app.sh stop

kubectl-app-start: ## kubectl path: kubectl apply search-demo again with at least one replica (KUBECTL_TRAFFIC_MODE optional)
	@bash scripts/kubectl/app.sh start

kubectl-app-report: ## kubectl path: app error rate since the upgrade preflight (APP_MAX_FAIL_PCT)
	@bash scripts/kubectl/upgrade.sh step app-report

kubectl-traffic-peak: ## kubectl path: set search-demo traffic to peak
	@bash scripts/kubectl/app.sh traffic peak

kubectl-traffic-offpeak: ## kubectl path: set search-demo traffic to offpeak
	@bash scripts/kubectl/app.sh traffic offpeak

kubectl-traffic-pause: ## kubectl path: pause search-demo traffic (the pod keeps running)
	@bash scripts/kubectl/app.sh traffic pause

# ── Rollback ────────────────────────────────────────────────────────────────

kubectl-rollback: ## kubectl path: kubectl apply the saved manifests of the last good revision; refuses once a node runs the newer version
	@bash scripts/kubectl/rollback.sh run

kubectl-rollback-check: ## kubectl path: say whether applying the previous manifests is safe, and which revision (ROLLBACK_REVISION optional)
	@bash scripts/kubectl/rollback.sh step check

kubectl-rollback-apply: ## kubectl path: check, then kubectl apply the previous manifests (follow with kubectl-stack-wait-es, -kb, kubectl-verify)
	@bash scripts/kubectl/rollback.sh step apply

kubectl-rollback-restore: ## kubectl path: reinstall the pre-upgrade version and restore the pre-upgrade snapshot (FORCE=1 skips the prompt)
	@bash scripts/kubectl/restore.sh run

kubectl-restore-check: ## kubectl path: find and check the restore point (RESTORE_VERSION, SNAPSHOT_NAME optional)
	@bash scripts/kubectl/restore.sh step check

kubectl-stack-remove: ## kubectl path: kubectl delete Elasticsearch and Kibana and wait until nodes and volumes are gone (MinIO keeps the snapshots)
	@bash scripts/kubectl/stack.sh delete

kubectl-restore-snapshot: ## kubectl path: restore the checked snapshot into the freshly installed cluster, through the API
	@bash scripts/kubectl/restore.sh step restore

kubectl-restore-verify: ## kubectl path: compare document counts with the snapshot's baseline
	@bash scripts/kubectl/restore.sh step verify

# ── Scenarios (each runs start to finish and leaves the cluster healthy) ────

kubectl-scenario-app-stopped: ## kubectl path scenario: stop the app, snapshot, upgrade, verify, start the app
	@bash scripts/kubectl/scenario.sh run app-stopped

kubectl-scenario-live-traffic: ## kubectl path scenario: upgrade under live traffic; fails above APP_MAX_FAIL_PCT
	@bash scripts/kubectl/scenario.sh run live-traffic

kubectl-scenario-bad-tag: ## kubectl path scenario: upgrade to an image that does not exist; recover by applying the previous manifests
	@bash scripts/kubectl/scenario.sh run bad-tag

kubectl-scenario-restore-rollback: ## kubectl path scenario: a finished upgrade is declared broken; the rollback is refused; recover by restore
	@bash scripts/kubectl/scenario.sh run restore-rollback

kubectl-scenario-kibana-fail: ## kubectl path scenario: break Kibana only through its manifest; recover by applying the previous manifests
	@bash scripts/kubectl/scenario.sh run kibana-fail

kubectl-scenario-step: ## kubectl path: one scenario step by hand (STEP=healthy|break-kibana|es-unaffected|serving|declare-broken)
	@bash scripts/kubectl/scenario.sh step $(STEP)

# ── Checks ──────────────────────────────────────────────────────────────────

kubectl-lint: ## kubectl path: parse the manifests with sample values and shellcheck scripts/kubectl
	@bash scripts/kubectl/lint.sh

kubectl-template: ## kubectl path: print the manifests filled in with sample values (no cluster needed)
	@bash scripts/kubectl/lint.sh --template
