.PHONY: prepare run test test-host help

SUITE ?= all
TIMEOUT ?= 300
ARGS ?=

help:
	@echo 'make prepare    Download OMP and prepare a private StarryOS image'
	@echo 'make run        Open the StarryOS shell in QEMU'
	@echo 'make test       Run OMP compatibility tests in StarryOS QEMU (SUITE=all TIMEOUT=300 ARGS=...)'
	@echo 'make test-host  Run C syscall/PTY probes directly on host Linux as baseline'

prepare:
	@bash scripts/prepare.sh

run:
	@bash scripts/run.sh

test:
	@bash scripts/test.sh --suite "$(SUITE)" --timeout "$(TIMEOUT)" $(ARGS)

test-host:
	@bash scripts/test.sh --host-only $(ARGS)
