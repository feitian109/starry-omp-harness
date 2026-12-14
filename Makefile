.PHONY: help prepare run test test-host docker-prepare docker-run docker-test docker-test-host docker-shell

SUITE ?= all
TIMEOUT ?= 300
ARGS ?=
DOCKER_IMAGE ?= ghcr.io/rcore-os/tgoskits-container:latest
DOCKER_SHM_SIZE ?= 2g
DOCKER_USER ?= auto
DOCKER_NETWORK ?=
DOCKER_ARGS ?=

help:
	@echo 'make prepare           Download OMP and prepare a private StarryOS image'
	@echo 'make run               Open the StarryOS shell in QEMU'
	@echo 'make test              Run OMP compatibility tests in StarryOS QEMU (SUITE=all TIMEOUT=300 ARGS=...)'
	@echo 'make test-host         Run C syscall/PTY probes directly on host Linux as baseline'
	@echo 'make docker-prepare    Run prepare inside an ephemeral TGOSKits Docker container'
	@echo 'make docker-run        Run StarryOS shell in QEMU inside Docker'
	@echo 'make docker-test       Run OMP compatibility tests inside Docker (SUITE=all TIMEOUT=300 ARGS=...)'
	@echo 'make docker-test-host  Run C syscall/PTY probes inside Docker Linux as baseline'
	@echo 'make docker-shell      Open an interactive shell inside the TGOSKits Docker container'

prepare:
	@bash scripts/prepare.sh

run:
	@bash scripts/run.sh

test:
	@bash scripts/test.sh --suite "$(SUITE)" --timeout "$(TIMEOUT)" $(ARGS)

test-host:
	@bash scripts/test.sh --host-only $(ARGS)

docker-prepare:
	@DOCKER_IMAGE="$(DOCKER_IMAGE)" DOCKER_SHM_SIZE="$(DOCKER_SHM_SIZE)" DOCKER_USER="$(DOCKER_USER)" DOCKER_NETWORK="$(DOCKER_NETWORK)" DOCKER_ARGS="$(DOCKER_ARGS)" bash scripts/docker.sh prepare

docker-run:
	@DOCKER_IMAGE="$(DOCKER_IMAGE)" DOCKER_SHM_SIZE="$(DOCKER_SHM_SIZE)" DOCKER_USER="$(DOCKER_USER)" DOCKER_NETWORK="$(DOCKER_NETWORK)" DOCKER_ARGS="$(DOCKER_ARGS)" bash scripts/docker.sh run

docker-test:
	@DOCKER_IMAGE="$(DOCKER_IMAGE)" DOCKER_SHM_SIZE="$(DOCKER_SHM_SIZE)" DOCKER_USER="$(DOCKER_USER)" DOCKER_NETWORK="$(DOCKER_NETWORK)" DOCKER_ARGS="$(DOCKER_ARGS)" bash scripts/docker.sh test --suite "$(SUITE)" --timeout "$(TIMEOUT)" $(ARGS)

docker-test-host:
	@DOCKER_IMAGE="$(DOCKER_IMAGE)" DOCKER_SHM_SIZE="$(DOCKER_SHM_SIZE)" DOCKER_USER="$(DOCKER_USER)" DOCKER_NETWORK="$(DOCKER_NETWORK)" DOCKER_ARGS="$(DOCKER_ARGS)" bash scripts/docker.sh test-host $(ARGS)

docker-shell:
	@DOCKER_IMAGE="$(DOCKER_IMAGE)" DOCKER_SHM_SIZE="$(DOCKER_SHM_SIZE)" DOCKER_USER="$(DOCKER_USER)" DOCKER_NETWORK="$(DOCKER_NETWORK)" DOCKER_ARGS="$(DOCKER_ARGS)" bash scripts/docker.sh shell
