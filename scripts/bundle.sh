#!/usr/bin/env bash
# The RAUC bundle of a build, from the builder's throwaway signature to the
# bundle signed with the release key (see docs/signing.md, "How CI signs").
# Run by the Build workflow through make; each command runs in its own job:
#
#   bundle.sh fetch main|branch   download the throwaway-signed bundle and
#                                 build-info.json of BUILD_COMMIT (build role)
#   bundle.sh check-unsigned      the bundle matches the build, and the CA
#                                 keyring refuses it (no secrets, no AWS)
#   bundle.sh sign                re-sign with the release key and check it
#                                 against the CA keyring ("release" environment,
#                                 no AWS)
#   bundle.sh verify-signed       the signed bundle chains to the CA and matches
#                                 the build (no secrets, no AWS)
#   bundle.sh upload              verify-signed, then upload the signed bundle to
#                                 builds/<sha>/ and add it to build-info.json
#                                 (role demo-ota-build, main builds only)
#
# Files, under BUNDLE_DIR (default build/bundle):
#   unsigned/demo-ota-bundle-raspberrypi4-64.raucb   throwaway-signed (builder)
#   signed/demo-ota-bundle-raspberrypi4-64.raucb     signed with the release key
#   build-info.json                                  of the build (builder)
#
# Environment:
#   BUILD_COMMIT          full SHA of the build (default: HEAD)
#   AWS_ARTIFACTS_BUCKET  artifacts bucket (fetch, upload)
#   AWS_REGION            default eu-north-1
#   RAUC_SIGNING_KEY / RAUC_SIGNING_CERT   PEM contents (sign; CI: secrets of
#                         the "release" environment), else $PKI_DIR/signing.*.pem
#   BUNDLE_KEYRING        CA certificate to check against (default: the
#                         committed keyring of the image; override for tests only)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RAUC_FILES="$REPO_ROOT/yocto/meta-demo-ota/recipes-core/rauc/files"
KEYRING="${BUNDLE_KEYRING:-$RAUC_FILES/ca.cert.pem}"
# rauc resolves a relative keyring path against the config file's directory
[[ -f $KEYRING ]] || { echo "error: no CA certificate at $KEYRING" >&2; exit 1; }
KEYRING=$(realpath "$KEYRING")
PKI_DIR="${PKI_DIR:-$HOME/.demo-ota-pki}"
DIR="${BUNDLE_DIR:-build/bundle}"
NAME=demo-ota-bundle-raspberrypi4-64.raucb
UNSIGNED="$DIR/unsigned/$NAME"
SIGNED="$DIR/signed/$NAME"
INFO="$DIR/build-info.json"

die() { echo "error: $*" >&2; exit 1; }

commit() {
  local c=${BUILD_COMMIT:-$(git -C "$REPO_ROOT" rev-parse HEAD)}
  [[ $c =~ ^[0-9a-f]{40}$ ]] || die "BUILD_COMMIT must be a full commit SHA, not '$c'"
  echo "$c"
}

# Temporary files, removed on exit. In CI the signing key exists only here.
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

need_rauc() {
  command -v rauc >/dev/null || die "rauc not found (Ubuntu: apt-get install rauc squashfs-tools)"
}

# The devices' compatible string (system.conf)
COMPATIBLE=$(sed -n 's/^compatible=//p' "$RAUC_FILES/system.conf")

# Minimal RAUC config with the given keyring, the same keyring settings
# as the devices' system.conf needs (check-purpose=codesign, see
# docs/signing.md > Notes)
rauc_conf() {
  local conf="$TMP/system-$RANDOM.conf"
  cat > "$conf" <<EOF
[system]
compatible=$COMPATIBLE
bootloader=noop
data-directory=$TMP/data

[keyring]
path=$1
check-purpose=codesign
EOF
  echo "$conf"
}

# compatible and version of a bundle, without checking its signature
manifest() { # manifest <bundle>
  rauc --conf="$(rauc_conf "$KEYRING")" info --no-verify --output-format=json "$1" \
    | jq -c '{compatible, version}'
}

# The bundle carries the devices' compatible string and the build's version
check_manifest() { # check_manifest <bundle>
  local want got
  [[ -f $INFO ]] || die "no $INFO: run fetch first"
  want=$(jq -c --arg c "$COMPATIBLE" '{compatible: $c, version}' "$INFO")
  got=$(manifest "$1")
  [[ $got == "$want" ]] || die "bundle manifest $got does not match the build $want"
  echo "ok  manifest $got"
}

signer() { # signer <bundle>: subject of the signing certificate
  rauc --conf="$(rauc_conf "$KEYRING")" info --no-verify --dump-cert "$1" 2>/dev/null \
    | sed -n 's/^ *Subject: *//p' | head -n1
}

fetch() {
  local kind=${1:-} prefix bucket c region=${AWS_REGION:-eu-north-1}
  case $kind in
    main) prefix=builds ;;
    branch) prefix=branches ;;
    *) die "usage: $0 fetch main|branch (BUILD_KIND)" ;;
  esac
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  c=$(commit)
  mkdir -p "$DIR/unsigned"
  aws s3 cp --region "$region" --only-show-errors "s3://$bucket/$prefix/$c/unsigned/$NAME" "$UNSIGNED"
  aws s3 cp --region "$region" --only-show-errors "s3://$bucket/$prefix/$c/build-info.json" "$INFO"
  # The download is the file the builder hashed
  local want got
  want=$(jq -r --arg f "unsigned/$NAME" '.files[$f].sha256 // empty' "$INFO")
  got=$(sha256sum "$UNSIGNED" | cut -d' ' -f1)
  [[ -n $want && $got == "$want" ]] || die "SHA-256 of $UNSIGNED ($got) is not the one in build-info.json (${want:-none})"
  echo "Fetched $prefix/$c/unsigned/$NAME (sha256 $got, version $(jq -r .version "$INFO"))"
}

check_unsigned() {
  need_rauc
  [[ -f $UNSIGNED ]] || die "no bundle at $UNSIGNED: run fetch first"
  check_manifest "$UNSIGNED"
  echo "ok  signed by: $(signer "$UNSIGNED")"
  if rauc --conf="$(rauc_conf "$KEYRING")" info "$UNSIGNED" >"$TMP/info.log" 2>&1; then
    die "the throwaway-signed bundle verified against the CA keyring"
  fi
  # Refused for its signature, not because the keyring or bundle can't be read
  local reason
  reason=$(grep -m1 -iE 'signature verification failed|unable to get local issuer|self.signed' "$TMP/info.log") \
    || { cat "$TMP/info.log" >&2; die "rauc failed, but not with a signature error"; }
  echo "ok  the CA keyring refuses the throwaway signature: $reason"
}

sign() {
  need_rauc
  [[ -f $UNSIGNED ]] || die "no bundle at $UNSIGNED: run fetch first"
  local key="$TMP/signing.key.pem" cert="$TMP/signing.cert.pem"
  if [[ -n "${RAUC_SIGNING_KEY:-}" ]]; then
    [[ -n "${RAUC_SIGNING_CERT:-}" ]] || die "RAUC_SIGNING_CERT is empty"
    (umask 077; printf '%s\n' "$RAUC_SIGNING_KEY" > "$key")
    printf '%s\n' "$RAUC_SIGNING_CERT" > "$cert"
  elif [[ -f "$PKI_DIR/signing.key.pem" ]]; then
    (umask 077; cp "$PKI_DIR/signing.key.pem" "$key")
    cp "$PKI_DIR/signing.cert.pem" "$cert"
  else
    die "no signing key: RAUC_SIGNING_KEY is empty (CI outside the release environment?) and $PKI_DIR has none"
  fi

  mkdir -p "$DIR/signed"
  rm -f -- "$SIGNED"
  # --no-verify: the throwaway signature chains to nothing. With
  # --signing-keyring, rauc checks the new signature against the CA before
  # writing the bundle.
  rauc --conf="$(rauc_conf "$KEYRING")" resign --no-verify \
    --cert="$cert" --key="$key" --signing-keyring="$KEYRING" "$UNSIGNED" "$SIGNED"
  openssl x509 -in "$cert" -noout -subject -issuer -serial -enddate
  verify_signed
}

verify_signed() {
  need_rauc
  [[ -f $SIGNED ]] || die "no signed bundle at $SIGNED: run sign first"
  rauc --conf="$(rauc_conf "$KEYRING")" info "$SIGNED" >/dev/null \
    || die "the signed bundle does not verify against the CA keyring"
  echo "ok  verifies against the CA keyring, signed by: $(signer "$SIGNED")"
  check_manifest "$SIGNED"
}

upload() {
  local bucket c region=${AWS_REGION:-eu-north-1} sha subject run_url=""
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  c=$(commit)
  [[ -f $SIGNED ]] || die "no signed bundle at $SIGNED"
  # build-info.json from S3, not from the artifact of an earlier job
  aws s3 cp --region "$region" --only-show-errors "s3://$bucket/builds/$c/build-info.json" "$INFO"
  [[ $(jq -r .commit "$INFO") == "$c" ]] || die "build-info.json is not the one of $c"
  verify_signed
  sha=$(sha256sum "$SIGNED" | cut -d' ' -f1)
  subject=$(signer "$SIGNED")
  [[ -n ${GITHUB_RUN_ID:-} ]] && run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  jq --arg f "$NAME" --arg sha "$sha" --arg subject "$subject" --arg run "$run_url" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.files[$f] = {sha256: $sha}
     | .signed_bundle = {file: $f, sha256: $sha, signer: $subject, signed_at: $at, workflow_run: $run}' \
    "$INFO" > "$TMP/build-info.json"
  # The bundle first: build-info.json never names a bundle that isn't there
  aws s3 cp --region "$region" --only-show-errors "$SIGNED" "s3://$bucket/builds/$c/$NAME"
  aws s3 cp --region "$region" --only-show-errors "$TMP/build-info.json" "s3://$bucket/builds/$c/build-info.json"
  cp "$TMP/build-info.json" "$INFO"
  echo "Uploaded s3://$bucket/builds/$c/$NAME (sha256 $sha) and added it to build-info.json"
}

case "${1:-}" in
  fetch) fetch "${2:-}" ;;
  check-unsigned) check_unsigned ;;
  sign) sign ;;
  verify-signed) verify_signed ;;
  upload) upload ;;
  *) die "usage: $0 fetch main|branch | check-unsigned | sign | verify-signed | upload" ;;
esac
