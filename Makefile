# Makefile for h9
#
# A front door for the common tasks; zig build does the work. Run `make`
# to see the tasks. The variables can be overridden by environment
# variables or on the command line (e.g. `make dist VERSION=0.1.0` for a release).
#
NAME		?= h9
VERSION 	?= 0.1-$(shell git rev-parse --short HEAD)
ZIGARGS		?=
BIN 		?= /usr/local/bin
DIST_DIR	?= .local/dist
# macOS signing. Empty SIGN_IDENTITY signs ad hoc, which runs on the Mac
# that built it but which Gatekeeper blocks for browser downloads. A
# "Developer ID Application: ..." identity signs for distribution, and
# NOTARY_PROFILE (a keychain profile saved with `xcrun notarytool
# store-credentials`) has `make dist` notarize the macOS h9 zip.
SIGN_IDENTITY	?=
NOTARY_PROFILE	?=

# What scripts/env.sh sets up, so the tasks work without sourcing it.
export H9_ROOT			:= $(CURDIR)
export H9_LOCAL			:= $(CURDIR)/.local
export ZIG_GLOBAL_CACHE_DIR	?= $(H9_LOCAL)/cache/zig
ifeq ($(shell uname),Darwin)
export SDKROOT			?= $(shell xcrun --show-sdk-path 2>/dev/null)
endif

## Link the built h9 into the bin directory
link: build
	[ -f "$(BIN)/$(NAME)" ] && rm "$(BIN)/$(NAME)" || true
	ln -fs "$(CURDIR)/zig-out/bin/$(NAME)" "$(BIN)/$(NAME)"
.PHONY: link

## Build h9 into zig-out/bin (signed on macOS, as SIGN_IDENTITY if set)
build:
	zig build $(if $(SIGN_IDENTITY),-Dsign-identity="$(SIGN_IDENTITY)") $(ZIGARGS)
.PHONY: build

## Fetch the pinned 9front release and other sources
fetch:
	./scripts/fetch.sh
.PHONY: fetch

## Run the unit and engine tests
test:
	zig build test $(ZIGARGS)
.PHONY: test

## Run the integration cases against the root tree
integration:
	zig build integration $(ZIGARGS)
.PHONY: integration

## Validate design proposals
design-check:
	zig build design -- check
.PHONY: design-check

## Build the web host into zig-out/web
web:
	zig build web $(ZIGARGS)
.PHONY: web

## Build the release archives and SHA256SUMS into .local/dist/VERSION (on macOS;
## SIGN_IDENTITY signs the macOS binaries, and NOTARY_PROFILE notarizes h9's zip)
dist:
	H9_DIST="$(abspath $(DIST_DIR))" SIGN_IDENTITY="$(SIGN_IDENTITY)" NOTARY_PROFILE="$(NOTARY_PROFILE)" \
		./scripts/release.sh $(VERSION)
	ls -lah "$(DIST_DIR)/$(VERSION)"
.PHONY: dist

## Remove zig-out, .zig-cache, and .local/dist
clean:
	rm -rf zig-out .zig-cache "$(DIST_DIR)"
.PHONY: clean

.DEFAULT_GOAL := show-help

# Inspired by <http://marmelab.com/blog/2016/02/29/auto-documented-makefile.html>
# sed script explained:
# /^##/:
# 	* save line in hold space
# 	* purge line
# 	* Loop:
# 		* append newline + line to hold space
# 		* go to next line
# 		* if line starts with doc comment, strip comment character off and loop
# 	* remove target prerequisites
# 	* append hold space (+ newline) to line
# 	* replace newline plus comments by `---`
# 	* print line
# Separate expressions are necessary because labels cannot be delimited by
# semicolon; see <http://stackoverflow.com/a/11799865/1968>
.PHONY: show-help
show-help:
	@echo "$$(tput bold)Available rules:$$(tput sgr0)"
	@echo
	@sed -n -e "/^## / { \
		h; \
		s/.*//; \
		:doc" \
		-e "H; \
		n; \
		s/^## //; \
		t doc" \
		-e "s/:.*//; \
		G; \
		s/\\n## /---/; \
		s/\\n/ /g; \
		p; \
	}" ${MAKEFILE_LIST} \
	| LC_ALL='C' sort --ignore-case \
	| awk -F '---' \
		-v ncol=$$(tput cols) \
		-v indent=19 \
		-v col_on="$$(tput setaf 6)" \
		-v col_off="$$(tput sgr0)" \
	'{ \
		printf "%s%*s%s ", col_on, -indent, $$1, col_off; \
		n = split($$2, words, " "); \
		line_length = ncol - indent; \
		for (i = 1; i <= n; i++) { \
			line_length -= length(words[i]) + 1; \
			if (line_length <= 0) { \
				line_length = ncol - indent - length(words[i]) - 1; \
				printf "\n%*s ", -indent, " "; \
			} \
			printf "%s ", words[i]; \
		} \
		printf "\n"; \
	}' \
	| more $(shell test $(shell uname) = Darwin && echo '--no-init --raw-control-chars')