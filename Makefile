.PHONY: prepare run help

help:
	@echo 'make prepare   Download OMP and prepare a private StarryOS image'
	@echo 'make run       Open the StarryOS shell in QEMU'

prepare:
	@bash scripts/prepare.sh

run:
	@bash scripts/run.sh
