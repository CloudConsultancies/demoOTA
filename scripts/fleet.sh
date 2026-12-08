#!/usr/bin/env bash
# Fleet backend steps a human runs locally (infra/fleet/README.md); never
# from CI.
#
#   fleet.sh claim-init           claim key (outside the repo) + fleet/claim.csr
#   fleet.sh claim-github-secret  store the claim key as secret FLEET_CLAIM_KEY
#   fleet.sh github-vars          store the stack's outputs as repository variables
#   fleet.sh destroy              remove provisioned things and certificates,
#                                 then terraform destroy of infra/fleet
#
# Environment:
#   FLEET_DIR       where the claim key lives (default ~/.demo-ota-fleet), outside the repo
#   TFSTATE_BUCKET  state bucket (github-vars, destroy; set by make)
#   AWS_PROFILE     credentials of a human (github-vars, destroy; set by make)
set -euo pipefail

FLEET_DIR="${FLEET_DIR:-$HOME/.demo-ota-fleet}"
CLAIM_KEY="$FLEET_DIR/claim.key.pem"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAIM_CSR="$REPO_ROOT/fleet/claim.csr"
STACK_DIR="$REPO_ROOT/infra/fleet"
PREFIX=demo-ota

umask 077

die() { echo "error: $*" >&2; exit 1; }

public_key() { openssl pkey -pubout -outform DER "$@" | sha256sum | cut -d' ' -f1; }

cmd_claim_init() {
  command -v openssl >/dev/null || die "openssl not found"
  [[ -e "$CLAIM_KEY" ]] && die "a claim key exists in $FLEET_DIR; nothing changed. To rotate it, move it away first (infra/fleet/README.md)"
  mkdir -p "$FLEET_DIR"
  openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$CLAIM_KEY"
  openssl req -new -key "$CLAIM_KEY" -subj "/O=demoOTA/CN=demoOTA fleet provisioning claim" \
    -out "$CLAIM_CSR"
  chmod 644 "$CLAIM_CSR"
  cat <<EOF

Claim key created:
  $CLAIM_KEY
      private key: store it with make fleet-claim-github-secret
  ${CLAIM_CSR#"$REPO_ROOT"/}
      certificate signing request: commit it; the Infra workflow
      registers the claim certificate from it
EOF
}

cmd_claim_github_secret() {
  command -v gh >/dev/null || die "gh not found"
  [[ -f "$CLAIM_KEY" ]] || die "no claim key in $FLEET_DIR: run make fleet-claim-init"
  [[ -f "$CLAIM_CSR" ]] || die "no ${CLAIM_CSR#"$REPO_ROOT"/}"
  # The key must be the one the committed CSR (and so the certificate) belongs to
  [[ "$(public_key -in "$CLAIM_KEY")" == "$(openssl req -in "$CLAIM_CSR" -pubkey -noout | public_key -pubin)" ]] \
    || die "the claim key does not match ${CLAIM_CSR#"$REPO_ROOT"/}"
  gh secret set FLEET_CLAIM_KEY < "$CLAIM_KEY"
  gh secret list
}

terraform_init() {
  [[ -n "${TFSTATE_BUCKET:-}" ]] || die "TFSTATE_BUCKET is not set: run this through make"
  terraform -chdir="$STACK_DIR" init -input=false -backend-config="bucket=$TFSTATE_BUCKET" >/dev/null
}

cmd_github_vars() {
  command -v gh >/dev/null || die "gh not found"
  terraform_init
  local vars key
  vars="$(terraform -chdir="$STACK_DIR" output -json github_variables)"
  # Values on stdin: the claim certificate spans several lines
  for key in $(jq -r 'keys[]' <<<"$vars"); do
    jq -r --arg k "$key" '.[$k]' <<<"$vars" | gh variable set "$key"
  done
  gh variable list
}

cmd_destroy() {
  command -v aws >/dev/null || die "aws not found"
  local things certs out
  # Every provisioned thing is in the fleet group; every device certificate
  # (revoked ones too) keeps the device policy. A failed call stops here.
  out="$(aws iot list-things-in-thing-group --thing-group-name "$PREFIX-fleet" \
    --recursive --query 'things[]' --output text)"
  mapfile -t things < <(tr '\t' '\n' <<<"$out" | grep -v -e '^None$' -e '^$' || true)
  out="$(aws iot list-targets-for-policy --policy-name "$PREFIX-device" \
    --query 'targets[]' --output text)"
  mapfile -t certs < <(tr '\t' '\n' <<<"$out" | grep -v -e '^None$' -e '^$' || true)

  echo "This removes the fleet: ${#things[@]} thing(s) with their job history, ${#certs[@]} device certificate(s),"
  echo "then everything in infra/fleet (groups, policies, claim certificate, template, hook)."
  local t c
  for t in "${things[@]}"; do [[ -n "$t" ]] && echo "  thing        $t"; done
  for c in "${certs[@]}"; do [[ -n "$c" ]] && echo "  certificate  ${c##*/}"; done
  read -r -p "Type 'destroy' to continue: " answer
  [[ "$answer" == destroy ]] || die "nothing changed"

  for t in "${things[@]}"; do
    [[ -n "$t" ]] || continue
    for c in $(aws iot list-thing-principals --thing-name "$t" --query 'principals[]' --output text | grep -v '^None$' || true); do
      aws iot detach-thing-principal --thing-name "$t" --principal "$c"
    done
  done
  for c in "${certs[@]}"; do
    [[ -n "$c" ]] || continue
    aws iot detach-policy --policy-name "$PREFIX-device" --target "$c"
    local id="${c##*/}" status
    status="$(aws iot describe-certificate --certificate-id "$id" --query 'certificateDescription.status' --output text)"
    [[ "$status" == ACTIVE ]] && aws iot update-certificate --certificate-id "$id" --new-status INACTIVE
    aws iot delete-certificate --certificate-id "$id"
    echo "deleted certificate $id"
  done
  for t in "${things[@]}"; do
    [[ -n "$t" ]] || continue
    aws iot delete-thing --thing-name "$t"
    echo "deleted thing $t"
  done

  terraform_init
  terraform -chdir="$STACK_DIR" destroy
}

case "${1:-}" in
  claim-init) cmd_claim_init ;;
  claim-github-secret) cmd_claim_github_secret ;;
  github-vars) cmd_github_vars ;;
  destroy) cmd_destroy ;;
  *) die "usage: $0 claim-init|claim-github-secret|github-vars|destroy" ;;
esac
