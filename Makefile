.PHONY: test test-static test-mcp test-hardware rig-up rig-down deploy firmware install-router

# Acceptance tests: bring up the Docker rig once, run all three test files, tear it down.
# The first failing file does not stop the others; make fails if any of them failed.
# TESTS=T03LinkQuality runs one group of test_acceptance.py only (the panel and OpenAPI tests are skipped then).
# KEEP=1 leaves the rig running afterwards.
# rig/lock.sh makes concurrent runs (e.g. several agents) wait their turn instead of clashing.
test:
	@[ "$$NETSIM_RIG_LOCKED" = 1 ] || exec rig/lock.sh $(MAKE) test; \
	rig/rig.sh up || exit 1; \
	rc=0; \
	python3 rig/test_acceptance.py -v $(TESTS) || rc=1; \
	if [ -z "$(TESTS)" ]; then \
		NETSIM_REQUIRE_RIG=1 python3 rig/test_panel.py -v || rc=1; \
		NETSIM_REQUIRE_RIG=1 python3 rig/test_openapi.py -v || rc=1; \
		( cd mcp && { [ -d node_modules ] || npm ci --silent; } && npm run --silent build ) || rc=1; \
		NETSIM_REQUIRE_RIG=1 python3 rig/test_mcp.py -v || rc=1; \
		for t in link_options login scenarios phase3_net lookups power wifi uplink; do \
			echo ">> rig/test_$$t.py"; ( cd rig && python3 test_$$t.py -v ) || rc=1; done; \
	fi; \
	[ -n "$(KEEP)" ] || rig/rig.sh down; \
	exit $$rc

# Static checks only (panel size, no external URLs, panel calls vs docs/openapi.yaml, spec self-checks). No rig.
test-static:
	NETSIM_SKIP_LIVE=1 python3 rig/test_panel.py -v

# MCP server unit, stdio and schema tests (no rig).
test-mcp:
	cd mcp && { [ -d node_modules ] || npm ci --silent; } && npm run --silent build && npm test

# Hardware test plans against the real router, from a laptop on its LAN (rig/test_*_hw.py; skipped without NETSIM_URL).
# Read-only checks by default; NETSIM_HW_CHANGE=1 also runs the tests that change uplinks, modem or radios.
#   make test-hardware NETSIM_URL=http://192.168.1.1:8080 NETSIM_TOKEN=...
test-hardware:
	@rc=0; for t in rig/test_*_hw.py; do [ -e "$$t" ] || continue; echo ">> $$t"; \
		NETSIM_URL="$(NETSIM_URL)" NETSIM_TOKEN="$(NETSIM_TOKEN)" python3 "$$t" -v || rc=1; done; exit $$rc

rig-up:
	rig/rig.sh up

rig-down:
	rig/rig.sh down

deploy:
	rig/rig.sh deploy

# Firmware for the TL-MR6400 v7 with netsim built in -> image/out/ (see docs/INSTALL.md)
firmware:
	orb -m netsim-build ./image/build.sh

# Install or update netsim on a real router over SSH: make install-router ROUTER=root@192.168.1.1
ROUTER ?= root@192.168.1.1
install-router:
	router/deploy.sh $(ROUTER)
