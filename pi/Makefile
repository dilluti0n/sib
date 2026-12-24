# The extension is type-checked against the installed Pi.
PI_INSTALL = ${HOME}/.pi/agent/install
PI_NODE_MODULES ?= ${PI_INSTALL}/releases/$(shell cat ${PI_INSTALL}/current-version 2>/dev/null)/node_modules
BIOME = npx --yes @biomejs/biome@2.6.11
TSC = npx --yes -p typescript@7.0.2 tsc

lint:
	ln -sfn "${PI_NODE_MODULES}" node_modules
	${BIOME} check && ${TSC} --noEmit

format:
	${BIOME} check --write

.PHONY: lint format
