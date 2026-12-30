# Convenience wrappers around bin/opengoose.
# Engine auto-detection (docker/podman) lives in the wrapper; override
# with OPS_ENGINE=podman make run etc. See README.md.
WRAPPER := ./bin/opengoose

.PHONY: init doctor build up run home goose shell verify logs logs-proxy down purge pin deb clean test help
help:
	@$(WRAPPER) --help

# Fast local checks (no container needed; see CI for package/compose checks).
test:
	sh -n bin/opengoose
	sh -n images/opencode/entrypoint.sh
	bash -n install.sh
	bash -n images/opencode/verify.sh
	./install.sh --help >/dev/null
	python3 -m py_compile bin/opengoose-pty.py bin/opengoose-sessions.py
	python3 -m unittest discover -s tests -v
	cd gateway && go vet ./... && go test ./...

init:        ; $(WRAPPER) init
doctor:      ; $(WRAPPER) doctor
build:       ; $(WRAPPER) build
up:          ; $(WRAPPER) up
# `make run` keeps its original meaning (dedicated workspace, via the
# `home` subcommand); bare `opengoose run "..."` is cwd-mode passthrough.
run:         ; $(WRAPPER) home
home:        ; $(WRAPPER) home
goose:       ; $(WRAPPER) goose
shell:       ; $(WRAPPER) shell
verify:      ; $(WRAPPER) verify
logs:        ; $(WRAPPER) logs gateway
logs-proxy:  ; $(WRAPPER) logs proxy
down:        ; $(WRAPPER) down
purge:       ; $(WRAPPER) purge
pin:         ; $(WRAPPER) pin

# Debian binary package (arch: all). Requires debhelper (>= 13):
#   sudo apt install debhelper dpkg-dev
# Output: ../opengoose_<ver>_all.deb  (dpkg-buildpackage convention)
deb:
	dpkg-buildpackage -us -uc -b
	@echo ">> built: ../opengoose_*_all.deb"
	@echo ">> install with: sudo apt install ../opengoose_*_all.deb"

clean:
	dh clean || true
	rm -f ../opengoose_*_all.deb ../opengoose_*_all.buildinfo ../opengoose_*_all.changes
	rm -rf debian/.debhelper debian/opengoose debian/files
