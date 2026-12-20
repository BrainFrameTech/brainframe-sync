# This Source Code Form is subject to the terms of the Mozilla Public
# License, v. 2.0. If a copy of the MPL was not distributed with this
# file, You can obtain one at https://mozilla.org/MPL/2.0/.

# brainframe-sync development. `make` on its own lists every target.
#
# Adding a target: give it a `## description` on its rule line and the list
# picks it up; a `##@ Heading` line starts a new group.
#
# Variables, given on the command line as `make example-run DEVICE=emulator-5554`:
#
#   DEVICE   the device `example-run` installs on (default: Flutter asks)
#   ARGS     extra arguments for the `setup` targets, the tests and the demo
#
# On Windows, run make from Git Bash; `make setup` there runs
# scripts/install.ps1. macOS ships GNU make 3.81, which ignores .ONESHELL, so
# each line of a recipe has to work as a shell of its own.

SHELL := bash
.SHELLFLAGS := -euo pipefail -c
.ONESHELL:
.DELETE_ON_ERROR:
.SUFFIXES:
.DEFAULT_GOAL := help

ifeq ($(OS),Windows_NT)
  HOST_OS := Windows
  ifeq ($(MSYSTEM),)
    $(error On Windows, run make from Git Bash)
  endif
else
  HOST_OS := $(shell uname -s)
endif

PLUGIN  := brainframe_sync_flutter
EXAMPLE := $(PLUGIN)/example
DEVICE  :=
ARGS    :=

# What each package's formatter and analyzer look at. CI checks the same.
DART_DIRS   := lib test tool example
PLUGIN_DIRS := lib test example/lib

# $(call need,TOOLS): stop early, naming the setup target to run.
need = for tool in $(1); do command -v $$tool >/dev/null || { echo "error: no $$tool; run: make setup" >&2; exit 1; }; done

##@ General

.PHONY: help
help: ## List the targets (the default)
	@awk 'BEGIN { FS = ":.*## " } /^##@ / { printf "\n%s\n", substr($$0, 5) } /^[a-z0-9][a-z0-9 -]*:.*## / { printf "  %-16s %s\n", $$1, $$2 }' $(MAKEFILE_LIST)
	@echo
	@echo "New here? Run: make setup, then make check."

# -K asks for the sudo password that installing packages needs.
PLAYBOOK := ansible-playbook -K -i localhost,
INSTALL_PS1 := powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/install.ps1
.PHONY: setup setup-check
setup: ## Set up this machine for development (Debian/Ubuntu or Windows)
setup-check: ## Report what setup would change, without changing it
ifeq ($(HOST_OS),Windows)
setup:
	@$(INSTALL_PS1) $(ARGS)
setup-check:
	@$(INSTALL_PS1) -Check $(ARGS)
else
setup: _on-linux _have-ansible
	$(PLAYBOOK) ansible/dev-environment.yml $(ARGS)
setup-check: _on-linux _have-ansible
	$(PLAYBOOK) ansible/dev-environment.yml --check $(ARGS)
endif

##@ Checks: what CI runs, here

.PHONY: check format format-check analyze lint test coverage plugin-coverage
check: format-check analyze lint coverage plugin-coverage ## Run every check CI runs, except the app builds
	@echo "All checks passed."

format: _packages ## Format the Dart code in place
	@$(call need,dart)
	dart format $(DART_DIRS)
	cd $(PLUGIN) && dart format $(PLUGIN_DIRS)

format-check: _packages ## Fail if any Dart code is not formatted
	@$(call need,dart)
	dart format --output=none --set-exit-if-changed $(DART_DIRS)
	cd $(PLUGIN) && dart format --output=none --set-exit-if-changed $(PLUGIN_DIRS)

analyze: _packages ## Analyze the package and the plugin
	@$(call need,dart flutter)
	dart analyze --fatal-infos
	cd $(PLUGIN) && flutter analyze

lint: ## Lint the Markdown
	@$(call need,markdownlint-cli2)
	markdownlint-cli2

test: _dart-packages ## Run the package's tests, without coverage
	@$(call need,dart)
	dart test $(ARGS)

coverage: _dart-packages ## Run the package's tests and check its 90% coverage
	@$(call need,dart)
	dart run tool/coverage.dart

plugin-coverage: _packages ## Run the plugin's tests and check its 90% coverage
	@$(call need,dart flutter)
	cd $(PLUGIN) && dart run ../tool/coverage.dart

.PHONY: interop
interop: _dart-packages ## Run live handshakes against snow, a Noise implementation in Rust
	@$(call need,dart cargo)
	dart run tool/noise_interop.dart

##@ Try it

.PHONY: discover example-apk example-run
discover: _dart-packages ## List the peers on this network until Ctrl+C (run on two devices)
	@$(call need,dart)
	dart run example/discover.dart $(ARGS)

example-apk: _packages ## Build the plugin's example app for Android, as CI does
	@$(call need,flutter)
	cd $(EXAMPLE) && flutter build apk --debug
	echo "Built $(EXAMPLE)/build/app/outputs/flutter-apk/app-debug.apk"

example-run: _packages ## Run the plugin's example app on a phone or emulator (DEVICE=...)
	@$(call need,flutter)
	cd $(EXAMPLE) && flutter run $(if $(DEVICE),-d $(DEVICE))

##@ Housekeeping

# Only what these targets write. Packages stay, since fetching them again is
# slow; `flutter clean` in each package removes those too.
.PHONY: clean
clean: ## Remove coverage reports and build output
	rm -rf coverage $(PLUGIN)/coverage $(EXAMPLE)/build tool/noise_interop/target

# ── Helpers ────────────────────────────────────────────────────────────────

# Fetches a package's dependencies when they are missing or older than its
# pubspec.yaml. pubspec.lock is not committed, since this is a library: each
# app that uses it resolves its own versions.
fetch = if [ ! .dart_tool/package_config.json -nt pubspec.yaml ]; then \
	  echo "==> fetching the packages in $(1)"; $(2) pub get; fi
.PHONY: _dart-packages _packages
_dart-packages:
	@$(call need,dart)
	$(call fetch,.,dart)
_packages: _dart-packages
	@$(call need,flutter)
	cd $(PLUGIN) && $(call fetch,$(PLUGIN),flutter)
	cd $(CURDIR)/$(EXAMPLE) && $(call fetch,$(EXAMPLE),flutter)

on_os = [ "$(HOST_OS)" = $(1) ] || { echo "error: this target runs on $(2), not $(HOST_OS)" >&2; exit 1; }
.PHONY: _on-linux _have-ansible
_on-linux: ; @$(call on_os,Linux,Linux)
_have-ansible:
	@command -v ansible-playbook >/dev/null || { echo "error: no ansible-playbook; run: sudo apt install ansible" >&2; exit 1; }
