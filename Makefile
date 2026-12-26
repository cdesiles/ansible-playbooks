# Ansible playbooks — developer entry points.
# `make` (or `make help`) lists the available targets.
#
# inventory/, inventory_data/, playbooks/ and issues/ are gitignored and private.
# Only the targets under "Operator" read them, and only when you invoke them.

SHELL := /bin/bash

PLAYBOOKS_DIR ?= playbooks
PLAYBOOK ?=
TAG ?=
LIMIT ?=
EXTRA_VARS ?=
BECOME ?= 1
CHECK ?=
ASK_PASS ?=
ASK_VAULT_PASS ?= 1
PRETTIER ?= npx --yes prettier

# Tracked files only: keeps private/untracked content out of the checks.
TRACKED ?= $(shell git ls-files '*.md' '*.yml' '*.yaml' '*.json')

.DEFAULT_GOAL := help
.PHONY: help setup hooks deps lint lint-fix lint-ansible lint-shell lint-format \
	secrets hooks-check syntax tags deploy clean

# Fail fast with an install hint instead of a cryptic "command not found".
require = @command -v $(1) >/dev/null 2>&1 || { echo "missing $(1) — $(2)"; exit 1; }

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; print "\nUsage:\n  make \033[36m<target>\033[0m"} \
		/^[a-zA-Z_-]+:.*?##/ {printf "  \033[36m%-14s\033[0m %s\n", $$1, $$2} \
		/^##@/ {printf "\n\033[1m%s\033[0m\n", substr($$0, 5)}' $(MAKEFILE_LIST)
	@echo

##@ Setup

setup: hooks deps ## Install git hooks + Ansible collections
	@echo "Ready. See 'make help' for the available targets."

hooks: ## Install the pre-commit git hook
	$(call require,pre-commit,brew install pre-commit)
	pre-commit install

deps: ## Install/update the Ansible collections from requirements.yml
	$(call require,ansible-galaxy,pip install ansible)
	ansible-galaxy collection install -r requirements.yml

##@ Lint & format

lint: lint-ansible lint-shell lint-format ## Read-only checks, modifies nothing
	@echo "lint: ok"

lint-fix: ## Apply every automatic fix (ansible-lint --fix, prettier --write)
	$(call require,ansible-lint,brew install ansible-lint)
	$(call require,npx,brew install node)
	ansible-lint --fix
	$(PRETTIER) --write $(TRACKED)

lint-ansible: ## ansible-lint, check only
	$(call require,ansible-lint,brew install ansible-lint)
	ansible-lint

lint-shell: ## shellcheck every tracked shell script
	$(call require,shellcheck,brew install shellcheck)
	@scripts="$$(git ls-files --cached --others --exclude-standard '*.sh')"; \
	if [ -z "$$scripts" ]; then echo "lint-shell: no shell scripts"; else shellcheck -x $$scripts; fi

lint-format: ## prettier, check only (no file modified)
	$(call require,npx,brew install node)
	$(PRETTIER) --check $(TRACKED)

##@ Security

secrets: ## Audit the whole git history for leaked secrets
	$(call require,gitleaks,brew install gitleaks)
	gitleaks git . --redact

hooks-check: ## Run every pre-commit hook against all files
	$(call require,pre-commit,brew install pre-commit)
	pre-commit run --all-files

##@ Operator (requires SSH access to the hosts)

syntax: ## Syntax-check the private playbooks
	@test -d $(PLAYBOOKS_DIR) || { echo "no $(PLAYBOOKS_DIR)/ directory"; exit 1; }
	$(call require,ansible-playbook,pip install ansible)
	ansible-playbook --syntax-check $(PLAYBOOKS_DIR)/*.yml

tags: ## List the tags declared across the playbooks
	@test -d $(PLAYBOOKS_DIR) || { echo "no $(PLAYBOOKS_DIR)/ directory"; exit 1; }
	$(call require,yq,brew install yq)
	@yq -N '.. | select(has("tags")) | .tags[]' $(PLAYBOOKS_DIR)/*.yml | sort -u

# Composed from the knobs above; keeps the recipe a single line.
deploy: ## Run a playbook: make deploy PLAYBOOK=<file> [TAG=..] [LIMIT=..]
	@test -n "$(PLAYBOOK)" || { echo "usage: make deploy PLAYBOOK=<file> [TAG=..] [LIMIT=..] [BECOME=0] [CHECK=1] [ASK_PASS=1] [ASK_VAULT_PASS=0] [EXTRA_VARS='k=v']"; exit 1; }
	@test -f "$(PLAYBOOKS_DIR)/$(PLAYBOOK)" || { echo "no such playbook: $(PLAYBOOKS_DIR)/$(PLAYBOOK)"; exit 1; }
	ansible-playbook "$(PLAYBOOKS_DIR)/$(PLAYBOOK)" --diff $(if $(filter 0,$(BECOME)),,--ask-become-pass) $(if $(TAG),--tags $(TAG)) $(if $(LIMIT),--limit $(LIMIT)) $(if $(EXTRA_VARS),--extra-vars '$(EXTRA_VARS)') $(if $(CHECK),--check) $(if $(ASK_PASS),--ask-pass) $(if $(filter 0,$(ASK_VAULT_PASS)),,--ask-vault-pass)

##@ Housekeeping

clean: ## Remove local artefacts (*.retry, __pycache__, .ansible)
	@rm -rf .ansible __pycache__ roles/*/__pycache__
	@find . -name '*.retry' -delete
	@echo "clean: done"
