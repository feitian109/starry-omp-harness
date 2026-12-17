.PHONY: help prepare run test test-host

SUITE ?= all
TIMEOUT ?= 300
ARGS ?=
PYTHON ?= python3
HARNESS = $(PYTHON) -m harness

help:
	@echo 'make dev               Start a persistent StarryOS VM (NAME=default MEM=8G SMP=8)'
	@echo 'make dev-prepare       Initialize a development disk (DISK=64G API=true)'
	@echo 'make dev-info          Show development disk path and usage'
	@echo 'make dev-resize        Grow an offline development disk (DISK=128G)'
	@echo 'make prepare           Download OMP and prepare a private StarryOS image'
	@echo 'make run               Open the StarryOS shell in QEMU'
	@echo 'make test              Run OMP compatibility tests in StarryOS QEMU (SUITE=all TIMEOUT=300 ARGS=...)'
	@echo 'make test-host         Run C syscall/PTY probes directly on host Linux as baseline'

DEV_TARGETS := dev dev-prepare dev-info dev-resize
.PHONY: $(DEV_TARGETS)
# Only explicit make overrides, never ambient short names such as NAME on WSL.
dev_arg = $(if $(filter command line,$(origin $(1))),--$(2)="$${$(1)}")
$(DEV_TARGETS):
	@$(HARNESS) dev $(patsubst dev-%,%,$(filter dev-%,$@)) \
		$(call dev_arg,NAME,name) $(call dev_arg,DISK,disk) $(call dev_arg,MEM,mem) \
		$(call dev_arg,SMP,smp) $(call dev_arg,ACCEL,accel) $(call dev_arg,API,api)

prepare run:
	@$(HARNESS) $@

test:
	@$(HARNESS) test --suite "$(SUITE)" --timeout "$(TIMEOUT)" $(ARGS)

test-host:
	@$(HARNESS) test-host $(ARGS)
