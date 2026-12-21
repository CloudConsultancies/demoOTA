# Single entry point for local work and CI. CI calls these targets and
# does not repeat their logic in workflow YAML.

SHELL := /bin/bash
.DEFAULT_GOAL := help

# --- AWS bootstrap (applied once, locally, by a human; never from CI) ------
# The account is shared with demoKubernetesCluster; the CLI profile is
# that project's (see .claude/CLAUDE.md > Environment).
BOOTSTRAP_DIR     := infra/bootstrap
BOOTSTRAP_PROFILE ?= demo-k8s
BOOTSTRAP_TF       = AWS_PROFILE=$(BOOTSTRAP_PROFILE) terraform -chdir=$(BOOTSTRAP_DIR)
# Evaluated only when used: demo-ota-tfstate-<account ID>
TFSTATE_BUCKET    ?= demo-ota-tfstate-$(shell AWS_PROFILE=$(BOOTSTRAP_PROFILE) aws sts get-caller-identity --query Account --output text)

.PHONY: help
help: ## List the targets
	@grep -hE '^[a-z0-9-]+:.*## ' $(MAKEFILE_LIST) | awk -F ':.*## ' '{printf "  %-24s %s\n", $$1, $$2}'

.PHONY: bootstrap-local
bootstrap-local: ## First apply only: use local state until the bucket exists
	printf 'terraform {\n  backend "local" {}\n}\n' > $(BOOTSTRAP_DIR)/backend_override.tf

# Every init here (bootstrap-init, infra-init, tf-check) uses
# -lockfile=readonly: a provider that does not match the committed
# .terraform.lock.hcl fails instead of being downloaded and locked
# silently (#108, HCSEC-2026-64). Provider versions change only with
# make tf-upgrade, in a pull request of their own
# (docs/terraform-versions.md).
.PHONY: bootstrap-init
bootstrap-init: ## terraform init of the bootstrap (S3 backend, or local with the override)
	@if [ -f $(BOOTSTRAP_DIR)/backend_override.tf ]; then \
	  $(BOOTSTRAP_TF) init -lockfile=readonly; \
	else \
	  $(BOOTSTRAP_TF) init -lockfile=readonly -backend-config="bucket=$(TFSTATE_BUCKET)"; \
	fi

# The plan is saved (tfplan, git-ignored) and bootstrap-apply applies
# exactly that plan, nothing re-planned. Terraform refuses a saved plan
# that is stale (state changed since), so re-run bootstrap-plan then.
# BOOTSTRAP_PLAN_ARGS passes extra plan options, for example
# BOOTSTRAP_PLAN_ARGS=-replace=aws_budgets_budget.demo
BOOTSTRAP_PLAN_ARGS ?=
.PHONY: bootstrap-plan
bootstrap-plan: ## terraform plan of the bootstrap, saved for bootstrap-apply (BOOTSTRAP_PLAN_ARGS: extra options)
	$(BOOTSTRAP_TF) plan -out=tfplan $(BOOTSTRAP_PLAN_ARGS)

.PHONY: bootstrap-validate
bootstrap-validate: ## Check the saved plan's IAM policies with IAM Access Analyzer (read-only)
	AWS_PROFILE=$(BOOTSTRAP_PROFILE) scripts/validate-iam-policies.sh $(BOOTSTRAP_DIR) tfplan

.PHONY: bootstrap-apply
bootstrap-apply: ## Apply exactly the plan saved by bootstrap-plan
	@[ -f $(BOOTSTRAP_DIR)/tfplan ] || { echo "No saved plan: run make bootstrap-plan first and review it."; exit 1; }
	$(BOOTSTRAP_TF) apply tfplan
	rm -f $(BOOTSTRAP_DIR)/tfplan

.PHONY: bootstrap-migrate
bootstrap-migrate: ## Move the local bootstrap state into the bucket (after the first apply)
	rm -f $(BOOTSTRAP_DIR)/backend_override.tf
	$(BOOTSTRAP_TF) init -migrate-state -backend-config="bucket=$(TFSTATE_BUCKET)"

.PHONY: bootstrap-outputs
bootstrap-outputs: ## Show the values to store as GitHub repository variables
	$(BOOTSTRAP_TF) output github_variables

# Reads the outputs (from the S3 state, hence the profile) and stores
# each one as a GitHub Actions repository variable of this repo.
.PHONY: bootstrap-github-vars
bootstrap-github-vars: ## Store the bootstrap outputs as GitHub repository variables
	@set -o pipefail; vars=$$($(BOOTSTRAP_TF) output -json github_variables) || exit 1; \
	jq -r 'to_entries[] | "\(.key) \(.value)"' <<<"$$vars" \
	  | while read -r key value; do gh variable set "$$key" --body "$$value"; done
	gh variable list

# --- Cost cap (budget action of the bootstrap) ------------------------------
# A human with the bootstrap profile; CI can't lift the freeze
# (DenyChangingBootstrap). See infra/bootstrap/README.md "Cost cap".
BUDGET_NAME ?= demo-ota-monthly
BUDGET_AWS   = AWS_PROFILE=$(BOOTSTRAP_PROFILE) aws budgets --region us-east-1
BUDGET_ACCT  = $(shell AWS_PROFILE=$(BOOTSTRAP_PROFILE) aws sts get-caller-identity --query Account --output text)

.PHONY: budget-status
budget-status: ## Show the budget's spend and whether the freeze is in effect (read-only)
	@acct=$(BUDGET_ACCT); \
	$(BUDGET_AWS) describe-budget --account-id $$acct --budget-name $(BUDGET_NAME) \
	  --query 'Budget.{limit:BudgetLimit.Amount,actual:CalculatedSpend.ActualSpend.Amount,forecast:CalculatedSpend.ForecastedSpend.Amount}' --output table; \
	$(BUDGET_AWS) describe-budget-actions-for-budget --account-id $$acct --budget-name $(BUDGET_NAME) \
	  --query 'Actions[].{action:ActionId,status:Status,roles:join(`, `,Definition.IamActionDefinition.Roles)}' --output table

# Reverses the action: Budgets detaches the freeze policy again. Run it
# after raising budget_limit_usd (bootstrap-apply) or once a new month
# has brought the spend back under the limit.
.PHONY: budget-reset
budget-reset: ## Lift the freeze: reverse the budget action (detaches the deny policy)
	@set -euo pipefail; acct=$(BUDGET_ACCT); \
	read -r id status < <($(BUDGET_AWS) describe-budget-actions-for-budget --account-id $$acct \
	  --budget-name $(BUDGET_NAME) --query 'Actions[0].[ActionId,Status]' --output text); \
	if [ "$$status" = STANDBY ]; then echo "Budget action $$id is in STANDBY: no freeze to lift."; exit 0; fi; \
	echo "Reversing budget action $$id (status $$status)"; \
	$(BUDGET_AWS) execute-budget-action --account-id $$acct --budget-name $(BUDGET_NAME) \
	  --action-id $$id --execution-type REVERSE_BUDGET_ACTION --output text >/dev/null; \
	sleep 5; $(MAKE) --no-print-directory budget-status

# --- Infrastructure stacks (planned and applied by CI) ---------------------
# CI calls these with the OIDC role credentials in the environment and
# AWS_TFSTATE_BUCKET set from the repository variable. Locally, run them
# with AWS_PROFILE=demo-k8s (a human only; plan is read-only).
STACK     ?= storage
INFRA_DIR  = infra/$(STACK)
INFRA_TF   = terraform -chdir=$(INFRA_DIR)
# CI sets AWS_TFSTATE_BUCKET; locally it is derived like the bootstrap's
AWS_TFSTATE_BUCKET ?= $(TFSTATE_BUCKET)
PLAN_SUMMARY       = $(INFRA_DIR)/plan-summary.md
COST_SUMMARY       = $(INFRA_DIR)/cost-summary.md

.PHONY: infra-init
infra-init: ## terraform init of STACK (storage, build, fleet; default: storage) with the S3 backend
	$(INFRA_TF) init -input=false -lockfile=readonly -backend-config="bucket=$(AWS_TFSTATE_BUCKET)"

# Saves the plan (tfplan, git-ignored) and a Markdown summary of it
# (plan-summary.md, git-ignored) for the pull request comment.
.PHONY: infra-plan
infra-plan: infra-init ## terraform plan of STACK, saved for infra-apply
	$(INFRA_TF) plan -input=false -lock-timeout=5m -out=tfplan
	scripts/plan-summary.sh $(INFRA_DIR) tfplan $(STACK) > $(PLAN_SUMMARY)

.PHONY: infra-apply
infra-apply: ## Apply exactly the plan saved by infra-plan
	@[ -f $(INFRA_DIR)/tfplan ] || { echo "No saved plan: run make infra-plan first."; exit 1; }
	$(INFRA_TF) apply -input=false -lock-timeout=5m tfplan
	rm -f $(INFRA_DIR)/tfplan

# Needs GH_TOKEN (pull-requests: write) and PR, the pull request number.
# One comment per stack, updated on every push.
.PHONY: infra-plan-comment
infra-plan-comment: ## Post the plan summary of STACK to pull request PR
	@[ -n "$(PR)" ] || { echo "Set PR=<pull request number>."; exit 1; }
	@[ -f $(PLAN_SUMMARY) ] || { echo "No plan summary: run make infra-plan first."; exit 1; }
	scripts/pr-comment.sh "$(PR)" "<!-- infra-plan:$(STACK) -->" $(PLAN_SUMMARY)

# --- Cost estimate of a plan (Infracost) ------------------------------------
# Prices the plan saved by infra-plan: monthly cost before, after and the
# difference. Needs INFRACOST_API_KEY (CI: the secret) or a local
# `infracost auth login`; without a key it writes a "skipped" note.
# No AWS credentials needed.

.PHONY: cost-estimate
cost-estimate: ## Estimate the monthly cost change of STACK's saved plan (Infracost)
	@[ -f $(INFRA_DIR)/tfplan ] || { echo "No saved plan: run make infra-plan first."; exit 1; }
	scripts/cost-estimate.sh $(INFRA_DIR) tfplan $(STACK) > $(COST_SUMMARY)
	@cat $(COST_SUMMARY)

# Needs GH_TOKEN (pull-requests: write) and PR. One comment per stack.
.PHONY: cost-estimate-comment
cost-estimate-comment: ## Post the cost estimate of STACK to pull request PR
	@[ -n "$(PR)" ] || { echo "Set PR=<pull request number>."; exit 1; }
	@[ -f $(COST_SUMMARY) ] || { echo "No cost estimate: run make cost-estimate first."; exit 1; }
	scripts/pr-comment.sh "$(PR)" "<!-- infracost:$(STACK) -->" $(COST_SUMMARY)

# Once, by a human: Infracost issues the free API key to a person
# (`infracost auth login` opens a browser). The key goes to gh on stdin,
# never on the command line; scripts/infracost-key.sh reads it from the
# file `infracost auth login` wrote.
.PHONY: infracost-github-secret
infracost-github-secret: ## Store your Infracost API key as the INFRACOST_API_KEY secret
	@scripts/infracost-key.sh | grep -q '^ico-' || { echo "No Infracost API key: run infracost auth login first."; exit 1; }
	@scripts/infracost-key.sh | gh secret set INFRACOST_API_KEY
	gh secret list

# --- Storage stack: steps a human runs locally ------------------------------
STORAGE_TF = AWS_PROFILE=$(BOOTSTRAP_PROFILE) terraform -chdir=infra/storage

# Reads the outputs (from the S3 state, hence the profile) and stores
# each one as a GitHub Actions repository variable of this repo. The
# names are fixed, so this is needed once after the first apply.
.PHONY: storage-github-vars
storage-github-vars: ## Store the storage bucket names as GitHub repository variables
	$(STORAGE_TF) init -input=false -backend-config="bucket=$(TFSTATE_BUCKET)" >/dev/null
	@set -o pipefail; vars=$$($(STORAGE_TF) output -json github_variables) || exit 1; \
	jq -r 'to_entries[] | "\(.key) \(.value)"' <<<"$$vars" \
	  | while read -r key value; do gh variable set "$$key" --body "$$value"; done
	gh variable list

# Teardown after a demo. Only the cache goes: artifacts and records are
# kept on purpose (prevent_destroy). Terraform shows the plan and asks
# for confirmation. The next infra-apply on main creates the cache again.
.PHONY: storage-destroy-cache
storage-destroy-cache: ## Destroy the cache bucket and its contents (asks first)
	$(STORAGE_TF) init -input=false -backend-config="bucket=$(TFSTATE_BUCKET)" >/dev/null
	$(STORAGE_TF) destroy -target=aws_s3_bucket.cache

# --- Fleet stack (infra/fleet): steps a human runs locally -----------------
# The claim key lives outside the repo, in FLEET_DIR (default
# ~/.demo-ota-fleet); only its CSR (fleet/claim.csr) is committed. See
# infra/fleet/README.md.
FLEET_ENV = AWS_PROFILE=$(BOOTSTRAP_PROFILE) TFSTATE_BUCKET=$(TFSTATE_BUCKET)

.PHONY: fleet-claim-init
fleet-claim-init: ## Create the claim key (FLEET_DIR) and its CSR fleet/claim.csr (once; commit the CSR)
	scripts/fleet.sh claim-init

.PHONY: fleet-claim-github-secret
fleet-claim-github-secret: ## Store the claim key as the FLEET_CLAIM_KEY secret
	scripts/fleet.sh claim-github-secret

.PHONY: fleet-github-vars
fleet-github-vars: ## Store the fleet outputs (IoT endpoint, claim certificate, ...) as GitHub repository variables
	$(FLEET_ENV) scripts/fleet.sh github-vars

# Teardown: things and device certificates come from provisioning, not
# from Terraform, and hold the device policy; they go first (asks first)
.PHONY: fleet-destroy
fleet-destroy: ## Remove the provisioned devices, then destroy infra/fleet (asks first)
	$(FLEET_ENV) scripts/fleet.sh destroy

# --- Fleet rollouts (CI: Rollout workflow; docs/rollout.md) -----------------
# A signed bundle of a main build as an IoT job for one thing group, with
# the AWS credentials in the environment (CI: role demo-ota-fleet). The
# values reach the script through the environment, never as recipe text:
# they are workflow inputs.
# VARIANT has a default (green) for image builds: a rollout takes it only
# when it is given, never the default.
ROLLOUT_GROUP   ?= $(GROUP)
ROLLOUT_VARIANT ?= $(if $(filter command line environment,$(origin VARIANT)),$(VARIANT))
export ROLLOUT_GROUP ROLLOUT_VARIANT ROLLOUT_JOB_ID ROLLOUT_WAIT_MINUTES ROLLOUT_STARTED_BY BUILD_STAMP

.PHONY: fleet-rollout
fleet-rollout: ## Create the install job of VARIANT from main build BUILD_STAMP for GROUP (canary|fleet); ROLLOUT_JOB_ID optional
	scripts/rollout.sh create

.PHONY: fleet-rollout-wait
fleet-rollout-wait: ## Wait for job ROLLOUT_JOB_ID; cancel it after ROLLOUT_WAIT_MINUTES (default 45); fail unless every device succeeded
	scripts/rollout.sh wait

.PHONY: fleet-rollout-summary
fleet-rollout-summary: ## Print job ROLLOUT_JOB_ID and each device's result, from and to version as Markdown
	@scripts/rollout.sh summary

# --- Fleet rollbacks (CI: Rollback workflow; docs/rollback.md) --------------
# A rollback job for one thing group or one device: each device switches
# back to its other slot. Same role, script and values-through-the-
# environment rule as the rollouts.
ROLLBACK_GROUP ?= $(GROUP)
ROLLBACK_THING ?= $(THING)
export ROLLBACK_GROUP ROLLBACK_THING ROLLBACK_JOB_ID

.PHONY: fleet-rollback
fleet-rollback: ## Create the rollback job for GROUP (canary|regular|fleet) or THING (demo-ota-<serial>); ROLLBACK_JOB_ID optional
	scripts/rollout.sh rollback

.PHONY: fleet-rollback-wait
fleet-rollback-wait: ## Wait for job ROLLBACK_JOB_ID; cancel it after ROLLOUT_WAIT_MINUTES (default 45); fail unless every device succeeded
	ROLLOUT_JOB_ID="$$ROLLBACK_JOB_ID" scripts/rollout.sh wait

.PHONY: fleet-rollback-summary
fleet-rollback-summary: ## Print job ROLLBACK_JOB_ID and each device's result, from and to version as Markdown
	@ROLLOUT_JOB_ID="$$ROLLBACK_JOB_ID" scripts/rollout.sh summary

# --- Fleet status (CI: Fleet status workflow; docs/fleet-status.md) ---------
# Read-only. CI: role demo-ota-plan; locally the profile in AWS_PROFILE,
# else the bootstrap profile.
FLEET_STALE_MINUTES ?= 30
export FLEET_STALE_MINUTES

.PHONY: fleet-status
fleet-status: ## Print every device's groups, version, colour, slot, last job and result, last report as Markdown (stale: FLEET_STALE_MINUTES)
	@$(if $(GITHUB_ACTIONS),,AWS_PROFILE=$(or $(AWS_PROFILE),$(BOOTSTRAP_PROFILE))) scripts/fleet-status.sh

# The pre-provisioning hook with a fake IoT client: no AWS
.PHONY: fleet-hook-test
fleet-hook-test: ## Unit tests of the pre-provisioning hook (allow-list, roles, revoking older certificates)
	cd infra/fleet/hook && python3 -B -m unittest -v test_hook

# --- Signing PKI for RAUC bundles (a human runs these locally) --------------
# The PKI lives outside the repo, in PKI_DIR (default ~/.demo-ota-pki);
# only the CA certificate is committed. See docs/signing.md.

.PHONY: pki-init
pki-init: ## Create the root CA and the first signing certificate (once)
	scripts/pki.sh init

.PHONY: pki-rotate
pki-rotate: ## Issue a new signing certificate (CA_KEY=<offline copy of the CA key>)
	scripts/pki.sh rotate

.PHONY: pki-github-secrets
pki-github-secrets: ## Create the release environment (main only) and store the signing secrets
	scripts/pki.sh github-secrets

# --- Dummy bundle: proves the signing chain (CI: signing workflow) -----------
BUNDLE_DIR ?= build/bundle-dummy

.PHONY: bundle-dummy
bundle-dummy: ## Sign a dummy RAUC bundle (key from RAUC_SIGNING_KEY or PKI_DIR)
	scripts/bundle-dummy.sh sign $(BUNDLE_DIR)

.PHONY: bundle-verify
bundle-verify: ## Verify the dummy bundle with the committed CA certificate
	scripts/bundle-dummy.sh verify $(BUNDLE_DIR)

# Run by a job outside the release environment: the secret must be empty
.PHONY: signing-key-absent
signing-key-absent: ## Fail if RAUC_SIGNING_KEY is set (jobs outside the release environment)
	@[ -z "$$RAUC_SIGNING_KEY" ] || { echo "RAUC_SIGNING_KEY is visible outside the release environment."; exit 1; }
	@echo "RAUC_SIGNING_KEY is empty here, as expected."

# --- Release bundle: throwaway signature -> release key (CI: Build workflow) --
# Each target runs in its own job and handles every variant in VARIANTS
# (one bundle each, #23); see docs/signing.md "How CI signs".
# Files under BUNDLE_DIR (default build/bundle)/<variant>/, named after
# BUILD_COMMIT (default HEAD) and BUILD_KIND (default main) as in S3 (make
# build-stamp).
RELEASE_BUNDLE_DIR ?= build/bundle
BUNDLE_ENV = BUNDLE_DIR=$(RELEASE_BUNDLE_DIR) VARIANTS="$(VARIANTS)"

.PHONY: bundle-fetch
bundle-fetch: ## Download the throwaway-signed bundles of BUILD_COMMIT (build role of BUILD_KIND)
	@[ -n "$(BUILD_KIND)" ] || { echo "Set BUILD_KIND=main|branch."; exit 1; }
	$(BUNDLE_ENV) scripts/bundle.sh fetch $(BUILD_KIND)

.PHONY: bundle-check-unsigned
bundle-check-unsigned: ## Check each bundle matches its build and the CA keyring refuses its throwaway signature
	$(BUNDLE_ENV) BUILD_KIND=$(BUILD_KIND) scripts/bundle.sh check-unsigned

.PHONY: bundle-sign
bundle-sign: ## Re-sign the bundles with the release key (RAUC_SIGNING_KEY/CERT) and check them against the CA
	$(BUNDLE_ENV) scripts/bundle.sh sign

.PHONY: bundle-verify-signed
bundle-verify-signed: ## Check the signed bundles chain to the CA keyring and match their builds
	$(BUNDLE_ENV) scripts/bundle.sh verify-signed

.PHONY: bundle-upload
bundle-upload: ## Upload the signed bundles to builds/<stamp>/<variant>/ and add them to the build-info files (role demo-ota-build)
	$(BUNDLE_ENV) scripts/bundle.sh upload

# --- SD card image with the fleet's data (CI: Build workflow, build job) ----
# Green only (#23). The builder uploads its card without Wi-Fi
# (green/no-wifi/); the build job writes what every device of the fleet
# gets in its data partition and publishes the card: the fleet's Wi-Fi
# (secrets WIFI_SSID, WIFI_PASSWORD, variable WIFI_COUNTRY; docs/wifi.md)
# and the provisioning claim (secret FLEET_CLAIM_KEY, variables
# FLEET_CLAIM_CERT, FLEET_IOT_ENDPOINT, FLEET_PROVISIONING_TEMPLATE;
# docs/provisioning.md).
SDCARD_DIR ?= build/sdcard
SDCARD_ENV  = SDCARD_DIR=$(SDCARD_DIR) BUNDLE_DIR=$(RELEASE_BUNDLE_DIR) BUILD_KIND=$(BUILD_KIND)

.PHONY: sdcard-data-check
sdcard-data-check: ## Fail unless the Wi-Fi secrets and the fleet claim (key matches certificate, endpoint, template) are set and usable
	scripts/sdcard-data.sh check

.PHONY: sdcard-fetch
sdcard-fetch: ## Download green's SD card image without Wi-Fi of BUILD_COMMIT (build role of BUILD_KIND)
	@[ -n "$(BUILD_KIND)" ] || { echo "Set BUILD_KIND=main|branch."; exit 1; }
	$(SDCARD_ENV) scripts/sdcard-data.sh fetch $(BUILD_KIND)

.PHONY: sdcard-data
sdcard-data: ## Write the Wi-Fi config and the fleet claim into the card's data partition, check where the keys are, new block map
	$(SDCARD_ENV) scripts/sdcard-data.sh write

.PHONY: sdcard-upload
sdcard-upload: ## Upload the card with its data, add it to the build-info file, delete the one without (build role)
	$(SDCARD_ENV) scripts/sdcard-data.sh upload

# Once, by a human, and again to change the Wi-Fi (then: a new build and a
# reflash). Reads the values from WIFI_FILE (default ~/demo-ota-wifi.env,
# outside the repo; see docs/wifi.md); they go to gh on stdin.
.PHONY: wifi-github-secrets
wifi-github-secrets: ## Store the fleet's Wi-Fi from WIFI_FILE (default ~/demo-ota-wifi.env) as GitHub secrets/variable
	scripts/sdcard-data.sh github-secrets

# --- Releases (CI: Release workflow; docs/releasing.md) ---------------------
# One target per step, in the order the workflow runs them. RELEASE_VERSION
# is x.y.z, the tag R<x.y.z>; RELEASE_COMMIT (default HEAD) is tagged,
# RELEASE_BUILD_COMMIT (default RELEASE_COMMIT) is the main build released.
# They reach the script through the environment, never as recipe text: the
# version is a workflow input.
export RELEASE_VERSION RELEASE_COMMIT RELEASE_BUILD_COMMIT RELEASE_BUILT RELEASE_DIR

.PHONY: release-check
release-check: ## Check RELEASE_VERSION (x.y.z): new, higher than the newest R* tag, run on main
	scripts/release.sh check

.PHONY: release-find-build
release-find-build: ## Print the newest complete main build commit that is current for HEAD, or nothing (role demo-ota-release)
	@scripts/release.sh find-build

.PHONY: release-collect
release-collect: ## Download the release artefacts of the build and check them against its build-info files (role demo-ota-release)
	scripts/release.sh collect

.PHONY: release-readme-pdf
release-readme-pdf: ## README.md as PDF (pandoc, headless Chrome)
	scripts/release.sh readme-pdf

.PHONY: release-presentation-pdf
release-presentation-pdf: ## The presentation variants as PDF for the release (LibreOffice, pdftotext)
	scripts/release.sh presentation-pdf

.PHONY: release-manifest
release-manifest: ## Write the release manifest and the GitHub release notes
	scripts/release.sh manifest

.PHONY: release-upload
release-upload: ## Upload the release to release/R<x.y.z>/, new objects only, locked (role demo-ota-release)
	scripts/release.sh upload

.PHONY: release-tag
release-tag: ## Tag RELEASE_COMMIT as R<x.y.z> (annotated) and push the tag
	scripts/release.sh tag

.PHONY: release-github
release-github: ## Create the GitHub release of the tag with the files that may be public
	scripts/release.sh github-release

.PHONY: release-tag-ruleset
release-tag-ruleset: ## Create the ruleset that protects R* tags from deletion and moves (repo admin, once)
	scripts/release.sh tag-ruleset

# --- Re-scan of released SBOMs (CI: SBOM re-scan workflow; docs/releasing.md)
# A released image against current vulnerability data, without a rebuild
# (#119): its SBOMs from the GitHub release, Grype and OSV-Scanner in
# containers, CISA's KEV catalogue. RELEASE (R<x.y.z>, default the newest
# release) reaches the script through the environment, as above. Fails on
# an actively exploited (KEV) finding. Reports in build/sbom-rescan/<release>/.
# The scanners are pinned by version and digest; bump both together.
GRYPE_IMAGE := anchore/grype:v0.124.0@sha256:4a04a5aa499cf7b31034a7a64adc098d642ab35b76535db878503dfacf8e9a77
OSV_IMAGE   := ghcr.io/google/osv-scanner:v2.8.0@sha256:ac5adadd5ad1bedcb2b09b68f7955084237754dbcc2cb77220fdb05d3d71cb7e
export RELEASE GRYPE_IMAGE OSV_IMAGE

.PHONY: sbom-rescan
sbom-rescan: ## Re-scan RELEASE's SBOMs (default the newest release) against current CVE data and CISA KEV; fails on a KEV match
	scripts/sbom-rescan.sh

# --- Yocto image (kas) ------------------------------------------------------
# The image is built only on the EC2 builder (scripts/build-host.sh), which sets the work,
# download and sstate directories (the caches synced from S3). Upstream
# versions: yocto/kas/demo-ota.yml + demo-ota.lock.yml. See yocto/README.md.
KAS_FILE      := yocto/kas/demo-ota.yml
# Image variants (#23): kas overlays on KAS_FILE, yocto/kas/variants/<variant>.yml.
# VARIANT: the one make image builds. VARIANTS: those make build-remote
# builds, in one builder run. Red comes in three variants, one per way it
# is broken (#52, #54): red-app-init, red-app-run and red-boot.
VARIANT_DIR   := yocto/kas/variants
ALL_VARIANTS  := green blue red-app-init red-app-run red-boot
VARIANT       ?= green
VARIANTS      ?= $(ALL_VARIANTS)
KAS_VERSION   := 5.5
KAS_IMAGE     := ghcr.io/siemens/kas/kas:$(KAS_VERSION)
# Local kas runs (image-check, kas-lock): kas container, git-ignored dirs.
# Shallow clones (latest commit only): a full poky clone is several hundred
# MB. The container starts as root and switches to the builder user.
KAS_LOCAL_DIR := build/kas
KAS_CONTAINER  = docker run --rm --user root -v $(CURDIR):/repo -w /repo \
  -e USER_ID=$$(id -u) -e GROUP_ID=$$(id -g) -e KAS_CLONE_DEPTH=1 \
  -e KAS_WORK_DIR=/repo/$(KAS_LOCAL_DIR) \
  -e DL_DIR=/repo/$(KAS_LOCAL_DIR)/downloads \
  -e SSTATE_DIR=/repo/$(KAS_LOCAL_DIR)/sstate-cache \
  $(KAS_IMAGE)

# Fails unless $(1) is a known variant
check-variant = case " $(ALL_VARIANTS) " in *" $(1) "*) ;; \
	  *) echo "Unknown variant '$(1)': one of $(ALL_VARIANTS)."; exit 1 ;; esac

.PHONY: image
image: ## Build VARIANT (green, blue, red-app-init, red-app-run, red-boot) with kas (on the builder: KAS_WORK_DIR, DL_DIR, SSTATE_DIR set)
	@for v in KAS_WORK_DIR DL_DIR SSTATE_DIR; do \
	  [ -n "$${!v}" ] || { echo "Set $$v: the image is built on the builder (make build-remote), not here."; exit 1; }; \
	done
	@$(call check-variant,$(VARIANT))
	kas build $(KAS_FILE):$(VARIANT_DIR)/$(VARIANT).yml

# Parses every recipe and checks the configuration of each variant
# (image-check.py gets the variant's name); builds nothing
.PHONY: image-check
image-check: ## Parse-only check of the Yocto configuration of every variant (kas container, no build)
	mkdir -p $(KAS_LOCAL_DIR)
	@set -e; for variant in $(ALL_VARIANTS); do \
	  echo "=== image-check: $$variant ==="; \
	  $(KAS_CONTAINER) shell $(KAS_FILE):$(VARIANT_DIR)/$$variant.yml \
	    -c "bitbake -g demo-ota-image demo-ota-bundle >/dev/null && EXPECT_VARIANT=$$variant python3 /repo/scripts/image-check.py"; \
	done

# Kernel CVE status (#56): the kernel CVEs our kernel version has the fix
# for, from the kernel's own CVE records (vulns.git, shallow clone in
# build/, refreshed on every run). Run after a kernel bump (make image-check
# fails until then) or to refresh the data; review the diff and commit it.
VULNS_URL        := https://git.kernel.org/pub/scm/linux/security/vulns.git
VULNS_DIR        := build/vulns
KERNEL_CVE_FILE  := yocto/meta-demo-ota/recipes-kernel/linux/linux-raspberrypi-cve-status.inc
.PHONY: kernel-cve-status
kernel-cve-status: ## Regenerate the kernel's CVE status from vulns.git (kas container); commit the result
	mkdir -p $(KAS_LOCAL_DIR)
	@if [ -d $(VULNS_DIR)/.git ]; then \
	  echo "Updating $(VULNS_DIR)"; \
	  git -C $(VULNS_DIR) fetch -q --depth 1 origin HEAD && git -C $(VULNS_DIR) reset -q --hard FETCH_HEAD; \
	else \
	  echo "Cloning $(VULNS_URL) (latest commit only) into $(VULNS_DIR)"; \
	  git clone -q --depth 1 $(VULNS_URL) $(VULNS_DIR); \
	fi
	@# The kernel recipe requires the file: an empty one lets it parse the first time
	@[ -f $(KERNEL_CVE_FILE) ] || touch $(KERNEL_CVE_FILE)
	$(KAS_CONTAINER) shell $(KAS_FILE):$(VARIANT_DIR)/green.yml \
	  -c "/repo/scripts/kernel-cve-status.sh /repo/$(VULNS_DIR) /repo/$(KERNEL_CVE_FILE)"

# The boot-disk scripts of the image (demo-ota-disk), on a fake sysfs and a
# disk image file: no root, no device (sfdisk, parted, jq)
.PHONY: disk-test
disk-test: ## Test the boot-disk scripts of the image (/dev/demo-ota links, first-boot setup)
	scripts/disk-test.sh

# The health check script of the image (demo-ota-health), with stubs of
# curl, systemctl, rauc and sleep: no root, no device
.PHONY: health-test
health-test: ## Test the health check script of the image (mark good, mark bad and reboot, reboot only)
	scripts/health-test.sh

# The builder installs this kas version (scripts/build-host.sh)
.PHONY: kas-version
kas-version: ## Print the pinned kas version
	@echo $(KAS_VERSION)

.PHONY: kas-lock
kas-lock: ## Bump the upstream pins to the branch heads (demo-ota.lock.yml)
	mkdir -p $(KAS_LOCAL_DIR)
	$(KAS_CONTAINER) lock --update $(KAS_FILE)

# --- Build host (infra/build) ------------------------------------------------
# Ephemeral on-demand builders, two kinds: main (cache read/write) and branch
# (cache read only). See infra/build/README.md.
BUILD_KIND ?=

# The build kind of a git ref: main builds on main, branch builds on
# issue/* branches, nothing else (CI picks the role from it, before AWS)
.PHONY: build-kind
build-kind: ## Print the build kind of REF (refs/heads/main: main, refs/heads/issue/*: branch)
	@case "$(REF)" in \
	  refs/heads/main) echo main ;; \
	  refs/heads/issue/*) echo branch ;; \
	  *) echo "No builds for '$(REF)': only main (main builds) and issue/* branches (branch builds)." >&2; exit 1 ;; \
	esac

# Main builds started by a push wait for the Infra run of the same commit
# (launch templates applied first). Needs GH_TOKEN (actions: read) and
# GITHUB_EVENT_NAME; any other event returns at once. No AWS access.
.PHONY: build-wait-infra
build-wait-infra: ## Wait for the Infra run of BUILD_COMMIT (push builds only); fail if it failed
	scripts/wait-infra.sh

# Folder and file names of a build: <builds|branches>/<stamp>/ and
# demo-ota-rpi4-<what>_<stamp>.<ext> (scripts/build-stamp.sh, #41)
.PHONY: build-stamp
build-stamp: ## Print the build stamp of BUILD_COMMIT (default HEAD) and BUILD_KIND (main|branch)
	@[ -n "$(BUILD_KIND)" ] || { echo "Set BUILD_KIND=main|branch." >&2; exit 1; }
	@scripts/build-stamp.sh $${BUILD_COMMIT:-$$(git rev-parse HEAD)} $(BUILD_KIND)

# Needs the build role of BUILD_KIND (CI) and AWS_ARTIFACTS_BUCKET. The
# commit (BUILD_COMMIT, default HEAD) must be pushed: the builder fetches
# it from GitHub. CI then always runs build-host-down.
.PHONY: build-remote
build-remote: ## Build VARIANTS (default ALL_VARIANTS) on an on-demand builder of BUILD_KIND (main|branch), stream the log
	@[ -n "$(BUILD_KIND)" ] || { echo "Set BUILD_KIND=main|branch."; exit 1; }
	@$(foreach v,$(VARIANTS),$(call check-variant,$(v));) true
	BUILD_VARIANTS="$(VARIANTS)" scripts/build-remote.sh $(BUILD_KIND)

# Teardown: CI runs it at the end of every build with its kind's role.
# Without BUILD_KIND it stops both kinds (a human, AWS_PROFILE=demo-k8s).
.PHONY: build-host-down
build-host-down: ## Terminate every running builder of BUILD_KIND (main|branch; empty: both)
	scripts/build-host-down.sh $(BUILD_KIND)

# Locally, a human: AWS_PROFILE=demo-k8s make infra-plan STACK=build first
.PHONY: infra-validate
infra-validate: ## Check the IAM policies of STACK's saved plan with IAM Access Analyzer (read-only)
	scripts/validate-iam-policies.sh $(INFRA_DIR) tfplan

# --- Demo web app (app/; CI: app workflow) ------------------------------------
# Go only, no Yocto: the image recipe (demo-ota-app) builds the same code.
# app/go.mod sets the Go version (that of Yocto scarthgap). APP_ADDR: where
# app-run listens.
APP_DIR  := app
APP_ADDR ?= 127.0.0.1:8080

.PHONY: app-test
app-test: ## Check formatting, vet and run the unit tests of the web app
	@unformatted=$$(cd $(APP_DIR) && gofmt -l .); \
	  [ -z "$$unformatted" ] || { echo "Not gofmt-formatted (run gofmt -w $(APP_DIR)):"; echo "$$unformatted"; exit 1; }
	cd $(APP_DIR) && go vet ./... && go test -count=1 ./...

.PHONY: app-run
app-run: ## Run the web app locally on APP_ADDR with the sample values in app/testdata
	cd $(APP_DIR) && go run . -addr $(APP_ADDR) -image testdata/image -cmdline testdata/cmdline \
	  -mountinfo testdata/mountinfo -sys-block testdata/sys/block \
	  -uboot-env testdata/uboot.env -rauc-status testdata/central.raucs \
	  -health-dir testdata/health -boot-id testdata/boot_id -agent-status testdata/agent-status.json

# --- Device agent (agent/; CI: agent workflow) -------------------------------
# Go, like the app; the image recipe (demo-ota-agent) builds the same code.
# The dependencies are vendored (agent/vendor/): bitbake allows no network
# while compiling. agent-vendor updates them after a change to go.mod;
# commit the result.
AGENT_DIR := agent

.PHONY: agent-test
agent-test: ## Check formatting, vet and run the unit tests of the device agent (vendored dependencies)
	@unformatted=$$(cd $(AGENT_DIR) && find . -name '*.go' -not -path './vendor/*' -print0 | xargs -0 gofmt -l); \
	  [ -z "$$unformatted" ] || { echo "Not gofmt-formatted (run gofmt -w):"; echo "$$unformatted"; exit 1; }
	cd $(AGENT_DIR) && go vet -mod=vendor ./... && go test -mod=vendor -count=1 ./...

.PHONY: agent-vendor
agent-vendor: ## Tidy agent/go.mod and copy its dependencies into agent/vendor (commit the result)
	cd $(AGENT_DIR) && GOTOOLCHAIN=local go mod tidy && GOTOOLCHAIN=local go mod vendor

# --- Checks (no cloud access) ----------------------------------------------
# Own data directory (.terraform-check, git-ignored): a stack already
# initialised with the S3 backend would otherwise need credentials.

TF_STACKS := $(BOOTSTRAP_DIR) infra/storage infra/build infra/fleet

.PHONY: tf-check
tf-check: ## terraform fmt and validate of every stack (offline)
	terraform fmt -check -recursive infra
	@set -e; for dir in $(TF_STACKS); do \
	  echo "validate $$dir"; \
	  TF_DATA_DIR=.terraform-check terraform -chdir=$$dir init -backend=false -input=false -lockfile=readonly >/dev/null; \
	  TF_DATA_DIR=.terraform-check terraform -chdir=$$dir validate; \
	done

# Terraform and provider versions (docs/terraform-versions.md). While
# TF_VERSION_FREEZE names an open advisory, tf-upgrade refuses to run;
# the pull request that lifts the freeze empties it.
TF_VERSION_FREEZE := HCSEC-2026-64 (\#108)

.PHONY: tf-provider-hashes
tf-provider-hashes: ## Compare every lock file's provider hashes with HashiCorp's published SHA256SUMS (network, read-only)
	scripts/check-provider-hashes.sh $(TF_STACKS)

.PHONY: tf-upgrade
tf-upgrade: ## Upgrade STACK's providers (storage, build, fleet, bootstrap) within versions.tf and re-lock; refused while TF_VERSION_FREEZE is set
	@if [ -n "$(TF_VERSION_FREEZE)" ]; then \
	  echo "Terraform versions are frozen: $(TF_VERSION_FREEZE). See docs/terraform-versions.md."; exit 1; \
	fi
	TF_DATA_DIR=.terraform-check terraform -chdir=infra/$(STACK) init -backend=false -input=false -upgrade >/dev/null
	scripts/check-provider-hashes.sh infra/$(STACK)
	git diff --stat -- infra/$(STACK)/.terraform.lock.hcl

# --- CI ---------------------------------------------------------------------

.PHONY: aws-identity
aws-identity: ## Show the AWS identity of the current credentials
	aws sts get-caller-identity

# --- Presentation ------------------------------------------------------------
# The source is the Markdown; every docs/presentation/template-<n>.otp is a
# variant (0 no branding, 1 Cloud Consultancies) with the same content. The
# .odp and PDF files are made in build/presentation/ (git-ignored; a release
# attaches the PDFs). The templates' title slide shows PRESENTATION_STAMP,
# the build stamp of HEAD (scripts/build-stamp.sh) plus "-dirty" when
# docs/presentation has uncommitted changes (a release shows its tag:
# scripts/release.sh presentation-pdf), and PRESENTATION_DATE, by default
# the commit date of HEAD in UTC, e.g. "December 15, 2026" (set in
# scripts/presentation.py).

PRESENTATION_MD := docs/presentation/demo-ota.md
PRESENTATION_OUT := build/presentation
PRESENTATION_STAMP ?= $(shell scripts/build-stamp.sh $$(git rev-parse HEAD) main)$(if $(shell git status --porcelain -- docs/presentation),-dirty)
PRESENTATION_DATE ?=
PRESENTATION_ARGS = --stamp '$(PRESENTATION_STAMP)' $(if $(PRESENTATION_DATE),--date '$(PRESENTATION_DATE)')

.PHONY: presentation
presentation: ## Build the presentation variants (.odp) from the Markdown and the Impress templates, in build/presentation/
	scripts/presentation.py $(PRESENTATION_ARGS) $(PRESENTATION_MD) $(PRESENTATION_OUT)

.PHONY: presentation-pdf
presentation-pdf: ## The presentation variants as .odp and PDF in build/presentation/ (needs LibreOffice, pdftotext)
	scripts/presentation.py $(PRESENTATION_ARGS) --pdf $(PRESENTATION_OUT) $(PRESENTATION_MD) $(PRESENTATION_OUT)
