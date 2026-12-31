# kernel-deb
#   make            build vanilla + vm (nothing leaves this machine; asks before rebuilding, FORCE=1 to skip asking)
#   make upload     push the last build to packagecloud   (V=x.y.z for another version, NEXUS=1 for Nexus too)
#   make publish    commit configs, tag and create the GitHub release
#   make release    all three in a row
#   make page       deploy the website now (publish does this by itself)
#   make help       everything else

# Per-machine overrides (gitignored), e.g. USE_LOCAL_MIRROR=true or CCACHE_HOST_DIR=/fast/disk/ccache
-include local.mk

export COMPOSE_PROJECT_NAME = dockerbuild
export USE_LOCAL_MIRROR ?= false
export CCACHE_HOST_DIR ?= ./ccache
DOCKER_COMPOSE = docker compose
SERVICE = kernel-builder
CROSS_SERVICE = kernel-builder-cross
IMAGE = kernel-deb-builder:latest
CROSS_IMAGE = kernel-deb-builder-cross:latest

REPO_NAME := $(notdir $(abspath ..))
PARENT_DIR := $(abspath ../..)

V ?=
BUILD_ARGS ?=
NEXUS ?=
FORCE ?=
KEEP ?= 2
UPLOAD_ARGS = $(if $(NEXUS),--nexus)
FORCE_ARGS = $(if $(FORCE),--force)

# Rebuild the image whenever anything it is built from changes
export IMAGE_HASH := $(shell cat Dockerfile docker-compose.yml kbuild2.sh test_enrich_diff.sh | sha256sum | cut -c1-16)

# buildtime needs sqlite3 and uuidgen on the host; skip timing if they are missing
BUILDTIME := $(shell command -v sqlite3 >/dev/null 2>&1 && command -v uuidgen >/dev/null 2>&1 && echo ./buildtime || echo true)

# Bind-mount sources must exist, otherwise Docker creates them as root-owned directories
$(shell mkdir -p build release patches ccache keys; [ -f config.json ] || cp config.json.sample config.json; [ -f .packagecloud ] || touch .packagecloud)

# Runs $(2) and records its time under variant $(1); $(3) is the build record buildtime reads.
# Exit code 3 means kbuild2 skipped an already-built version: not timed, not an error.
define timed
	@$(BUILDTIME) start $(1)
	@$(2); status=$$?; \
	if [ $$status -eq 0 ]; then $(BUILDTIME) stop $(1) $(3); \
	elif [ $$status -eq 3 ]; then $(BUILDTIME) cancel $(1); \
	else $(BUILDTIME) failed $(1) $(3); exit $$status; fi
endef

# Builds share build/ and release/: never run them in parallel
.NOTPARALLEL:
.PHONY: help default vanilla vm upload publish release page menuconfig shell build build-cross check-image \
        check-cross-image cross cross-shell keygen bundle doctor prune clean clean-ccache mrproper test-enrich
.DEFAULT_GOAL := default

##@ Everyday

default: vanilla vm  ## Build vanilla + vm kernels (no uploads; FORCE=1 rebuilds without asking)

upload: check-image  ## Push a built version to packagecloud (V=x.y.z, default: last build; NEXUS=1 adds Nexus)
	$(DOCKER_COMPOSE) run --rm $(SERVICE) --upload $(UPLOAD_ARGS) $(V)

publish: check-image  ## Commit configs, tag and create the GitHub release (V=x.y.z, default: last build)
	$(DOCKER_COMPOSE) run --rm $(SERVICE) --publish $(V)

release:  ## Build, upload and publish in one go
	$(MAKE) default
	$(MAKE) upload
	$(MAKE) publish

page: check-image  ## Deploy the website now, without a kernel release
	$(DOCKER_COMPOSE) run --rm $(SERVICE) --page

##@ Single builds

vanilla: check-image  ## Build the vanilla kernel (V=x.y.z, BUILD_ARGS=...)
	$(call timed,vanilla,$(DOCKER_COMPOSE) run --rm $(SERVICE) $(V) $(FORCE_ARGS) $(BUILD_ARGS),release/.last-build-vanilla-x86_64)

vm: check-image  ## Build the VM kernel
	$(call timed,vm,$(DOCKER_COMPOSE) run --rm $(SERVICE) $(V) --vm $(FORCE_ARGS) $(BUILD_ARGS),release/.last-build-vm-x86_64)

cross: check-cross-image  ## Build for the cross target (arm64)
	$(call timed,cross,$(DOCKER_COMPOSE) run --rm $(CROSS_SERVICE) $(V) $(FORCE_ARGS) $(BUILD_ARGS),release/.last-build-vanilla-arm64)

menuconfig: check-image  ## Edit a config (BUILD_ARGS=--vm for the VM config)
	$(DOCKER_COMPOSE) run --rm $(SERVICE) --menuconfig $(V) $(BUILD_ARGS)

##@ Machines and keys

keygen: check-image  ## One time: create the signing key (keys/) and public cert (../certs/)
	@mkdir -p ../certs
	@docker run --rm -v "$(CURDIR)/keys:/keys" -v "$(CURDIR)/../certs:/certs" -v "$(CURDIR)/keygen.sh:/keygen.sh:ro" \
		-e HOST_UID=$$(id -u) -e HOST_GID=$$(id -g) --entrypoint bash $(IMAGE) /keygen.sh

bundle:  ## Pack the whole folder incl. secrets and git history (no build output) to move machines
	@out="$(PARENT_DIR)/$(REPO_NAME)-$$(date +%Y%m%d).bundle.tar.gz"; \
	umask 077; tar -C "$(PARENT_DIR)" -czf "$$out" \
		--exclude="$(REPO_NAME)/dockerbuild/build" \
		--exclude="$(REPO_NAME)/dockerbuild/release" \
		--exclude="$(REPO_NAME)/dockerbuild/ccache" \
		"$(REPO_NAME)" && \
	echo "Bundle: $$out ($$(du -h "$$out" | cut -f1); contains secrets: config.json, .packagecloud, keys/)" && \
	echo "On the other machine: tar xzf $$(basename "$$out") && cd $(REPO_NAME)/dockerbuild && make doctor && make"

doctor:  ## Check this machine: tools, secrets, signing key, image, disk
	@./doctor.sh

##@ Housekeeping

prune:  ## Delete all but the newest KEEP versions (default 2) from release/ and build/
	$(DOCKER_COMPOSE) run --rm $(SERVICE) --prune --keep $(KEEP)

clean:  ## Remove all build output (build/ and release/)
	$(DOCKER_COMPOSE) run --rm --entrypoint bash shell -c 'rm -rf /build/* /build/.[!.]* /release/* /release/.[!.]*'

clean-ccache:  ## Empty the ccache
	$(DOCKER_COMPOSE) run --rm --entrypoint ccache shell -C

mrproper: clean clean-ccache  ## clean + clean-ccache + prune Docker
	docker system prune -f

##@ Image and debugging

build:  ## (Re)build the Docker image (USE_LOCAL_MIRROR=true for the local apt mirror)
	@$(BUILDTIME) start kbuild-container
	@$(DOCKER_COMPOSE) build $(SERVICE) && $(BUILDTIME) stop kbuild-container || ( $(BUILDTIME) failed kbuild-container; exit 1 )

build-cross:  ## (Re)build the cross image
	$(DOCKER_COMPOSE) build $(CROSS_SERVICE)

check-image:
	@if [ "$$(docker image inspect -f '{{ index .Config.Labels "kernel-deb.hash" }}' $(IMAGE) 2>/dev/null)" != "$(IMAGE_HASH)" ]; then \
		echo "Image $(IMAGE) is missing or out of date; building it..."; \
		$(MAKE) --no-print-directory build; \
	fi

check-cross-image:
	@if [ "$$(docker image inspect -f '{{ index .Config.Labels "kernel-deb.hash" }}' $(CROSS_IMAGE) 2>/dev/null)" != "$(IMAGE_HASH)" ]; then \
		$(MAKE) --no-print-directory build-cross; \
	fi

shell: check-image  ## Interactive shell in the build container
	$(DOCKER_COMPOSE) run --rm shell

cross-shell: check-cross-image  ## Interactive shell in the cross container
	$(DOCKER_COMPOSE) run --rm shell-cross

test-enrich: check-image  ## Run the config-diff enricher on a diff (DIFF=/release/config_changes-....diff)
	$(DOCKER_COMPOSE) run --rm --entrypoint bash shell /dockerbuild/test_enrich_diff.sh $(DIFF)

help:  ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z_-]+:.*?##/ { printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)
