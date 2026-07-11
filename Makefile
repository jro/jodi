SHELL := /bin/bash

SH_FILES := jodi.sh $(wildcard lib/*.sh scripts/*.sh tests/*.sh tests/cases/*.sh)
SHELLCHECK_FLAGS ?= -x

DEPS := qemu-system-x86 qemu-utils ovmf netcat-openbsd genisoimage expect sshpass socat shellcheck live-build dpkg-dev rsync

.PHONY: check syntax shellcheck shellcheck-errors smoke-live-iso clean mrproper deps

check: syntax shellcheck-errors

syntax:
	bash -n $(SH_FILES)

shellcheck:
	shellcheck $(SHELLCHECK_FLAGS) $(SH_FILES)

shellcheck-errors:
	shellcheck $(SHELLCHECK_FLAGS) -S error $(SH_FILES)

smoke-live-iso:
	tests/smoke-live-iso.sh

clean:
	@for vm_dir in tests/fixtures/vm-*; do \
	    [[ -d "$$vm_dir" ]] || continue; \
	    name=$$(basename "$$vm_dir" | sed 's/^vm-//'); \
	    VM_NAME="$$name" tests/vm.sh stop    2>/dev/null || true; \
	    VM_NAME="$$name" tests/vm.sh destroy 2>/dev/null || true; \
	done

mrproper: clean
	@echo "About to delete: dist/live-build-work (via sudo), dist/jodi-live.iso, tests/fixtures/debian-live.iso*, vmlinuz, initrd.img"
	@read -p "Type YES to proceed: " ans && [[ "$$ans" == "YES" ]] || { echo "aborted"; exit 1; }
	rm -f tests/fixtures/debian-live.iso tests/fixtures/debian-live.iso.url tests/fixtures/vmlinuz tests/fixtures/initrd.img
	sudo rm -rf dist/live-build-work
	rm -f dist/jodi-live.iso

deps:
	sudo apt-get install -y $(DEPS)
