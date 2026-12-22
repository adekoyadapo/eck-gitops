# ── Flow visualisation ──────────────────────────────────────────────────────
# Local bridge that serves live cluster state and step events to the animated
# UI in ui/flow. Read-only towards clusters. See docs/flow/README.md.

.PHONY: flow flow-stop flow-fg flow-record flow-record-ece flow-record-stop flow-record-status test-flow

FLOW_PORT ?= 8098

flow: ## Build the flow UI if needed and start the flow bridge on http://127.0.0.1:8098
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh start

flow-stop: ## Stop the background flow bridge
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh stop

flow-fg: ## Run the flow bridge in the foreground (Ctrl+C to stop)
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh fg

# make flow-record                      start; stops by itself once the next run has ended
# make flow-record TITLE="Patch es01"   start with a title
# make flow-record ACTION=stop          stop and save (also: make flow-record-stop)
flow-record: ## Record frames and events into tools/flow/replays (ACTION=start|stop|status, TITLE=, ID=)
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh record $(or $(ACTION),start) \
	  $(if $(TITLE),--title "$(TITLE)") $(if $(ID),--id "$(ID)") $(if $(filter 0,$(AUTO)),--no-auto)

# make flow-record-ece CMD="make ece-chain" ID=live-ece-chain TITLE="Live ECE chain"
flow-record-ece: ## Start the bridge on FLOW_PATH=ece and record an ECE run (CMD=, TITLE=, ID=)
	@FLOW_PORT=$(FLOW_PORT) FLOW_PATH=ece bash tools/flow/flow.sh record-ece \
	  $(if $(TITLE),--title "$(TITLE)") $(if $(ID),--id "$(ID)") $(if $(CMD),--cmd "$(CMD)")

flow-record-stop: ## Stop recording and save the replay
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh record stop

flow-record-status: ## Show whether the flow bridge is recording
	@FLOW_PORT=$(FLOW_PORT) bash tools/flow/flow.sh record status

test-flow: ## Run offline flow bridge and step-event tests
	@python3 -m unittest discover -s tools/flow -p 'test_*.py'

# `make up` is a chain of targets. This variable reaches every one of them and
# lets their scripts report into a single "bootstrap" run (scripts/lib/flow_events.sh).
up: export FLOW_RUN_SHARED := bootstrap
