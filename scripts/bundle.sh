#!/usr/bin/env bash
# The RAUC bundles of a build, one per image variant (green, blue,
# red-app-init, red-app-run, red-boot; #23, #52, #54), from the builder's throwaway signature to the
# bundles signed with the release key (see docs/signing.md, "How CI signs").
# Run by the Build workflow through make; each command runs in its own job
# and handles every variant in VARIANTS:
#
#   bundle.sh fetch main|branch   download the throwaway-signed bundles and
#                                 build-info files of BUILD_COMMIT (build role)
#   bundle.sh check-unsigned      each bundle matches its build, and the CA
#                                 keyring refuses it (no secrets, no AWS)
#   bundle.sh sign                re-sign with the release key and check it
#                                 against the CA keyring ("release" environment,
#                                 no AWS)
#   bundle.sh verify-signed       the signed bundles chain to the CA and match
#                                 their builds (no secrets, no AWS)
#   bundle.sh upload              verify-signed, then upload each signed bundle
#                                 to builds/<stamp>/<variant>/ and add it to that
#                                 variant's build-info file (role
#                                 demo-ota-build, main builds only)
#
# Files, under BUNDLE_DIR (default build/bundle), with the names they have
# in S3 under <builds|branches>/<stamp>/ (scripts/build-stamp.sh, #41):
#   <variant>/unsigned/demo-ota-rpi4-<variant>-bundle-UNSIGNED_<stamp>.raucb  throwaway-signed (builder)
#   <variant>/signed/demo-ota-rpi4-<variant>-bundle_<stamp>.raucb             signed with the release key
#                                                         (in S3: <variant>/ without signed/)
#   <variant>/demo-ota-rpi4-<variant>-build-info_<stamp>.json                 build-info file (builder)
#
# Environment:
#   BUILD_COMMIT          full SHA of the build (default: HEAD)
#   BUILD_KIND            main|branch, for the names (default: main; fetch
#                         takes it as its argument)
#   VARIANTS              the image variants of the build (default: green blue
#                         red-app-init red-app-run red-boot)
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

die() { echo "error: $*" >&2; exit 1; }

commit() {
  local c=${BUILD_COMMIT:-$(git -C "$REPO_ROOT" rev-parse HEAD)}
  [[ $c =~ ^[0-9a-f]{40}$ ]] || die "BUILD_COMMIT must be a full commit SHA, not '$c'"
  echo "$c"
}

KIND=${BUILD_KIND:-main}
[[ ${1:-} == fetch ]] && KIND=${2:-}
case $KIND in
  main) PREFIX=builds ;;
  branch) PREFIX=branches ;;
  *) die "usage: $0 fetch main|branch (BUILD_KIND), or BUILD_KIND=main|branch" ;;
esac
COMMIT=$(commit)
STAMP=$("$REPO_ROOT/scripts/build-stamp.sh" "$COMMIT" "$KIND")
read -ra VARIANT_LIST <<<"${VARIANTS:-green blue red-app-init red-app-run red-boot}"
for c in "${VARIANT_LIST[@]}"; do
  [[ $c =~ ^(green|blue|red-app-init|red-app-run|red-boot)$ ]] \
    || die "unknown variant '$c' in VARIANTS (green, blue, red-app-init, red-app-run, red-boot)"
done
((${#VARIANT_LIST[@]} > 0)) || die "VARIANTS names no variant"

# The names of one variant's files, from the commit, the build kind and
# the variant. The *_NAME values are relative to the variant's folder.
names() { # names <variant>
  local stamp=("$REPO_ROOT/scripts/build-stamp.sh" "$COMMIT" "$KIND")
  VARIANT=$1
  OUT_PREFIX=$PREFIX/$STAMP/$VARIANT
  UNSIGNED_NAME=unsigned/$("${stamp[@]}" "$VARIANT-bundle-UNSIGNED").raucb
  SIGNED_NAME=$("${stamp[@]}" "$VARIANT-bundle").raucb
  INFO_NAME=$("${stamp[@]}" "$VARIANT-build-info").json
  UNSIGNED="$DIR/$VARIANT/$UNSIGNED_NAME"
  SIGNED="$DIR/$VARIANT/signed/$SIGNED_NAME"
  INFO="$DIR/$VARIANT/$INFO_NAME"
  echo "--- $VARIANT"
}

# Temporary files, removed on exit. In CI the signing key exists only here.
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

need_rauc() {
  command -v rauc >/dev/null || die "rauc not found (Ubuntu: apt-get install rauc squashfs-tools)"
}

# The devices' compatible string (system.conf)
COMPATIBLE=$(sed -n 's/^compatible=//p' "$RAUC_FILES/system.conf")

# The devices' [keyring] settings except path (check-purpose=codesign,
# ...; docs/signing.md > Notes), from system.conf: CI checks bundles the
# way the devices do (#88)
KEYRING_SETTINGS=$(awk -F= '/^\[/ { s = ($0 == "[keyring]") } s && /^[a-z]/ && $1 != "path"' \
  "$RAUC_FILES/system.conf")
[[ $KEYRING_SETTINGS == *check-purpose=* ]] || die "system.conf: no check-purpose in [keyring]"

# Minimal RAUC config with the given keyring and the devices' keyring
# settings
rauc_conf() {
  local conf="$TMP/system-$RANDOM.conf"
  cat > "$conf" <<EOF
[system]
compatible=$COMPATIBLE
bootloader=noop
data-directory=$TMP/data

[keyring]
path=$1
$KEYRING_SETTINGS
EOF
  echo "$conf"
}

# compatible and version of a bundle, without checking its signature
manifest() { # manifest <bundle>
  rauc --conf="$(rauc_conf "$KEYRING")" info --no-verify --output-format=json "$1" \
    | jq -c '{compatible, version}'
}

# The bundle carries the devices' compatible string and its variant's
# version, and the build-info file is the one of this variant: its
# variant, colour, red mode (red-<mode>: <mode>, others: none)
# and a version that ends in .<variant>[.branch] (#52)
check_manifest() { # check_manifest <bundle>
  local want got colour=${VARIANT%%-*} mode="" suffix=".$VARIANT"
  [[ $VARIANT == red-* ]] && mode=${VARIANT#red-}
  [[ $KIND == branch ]] && suffix+=".branch"
  [[ -f $INFO ]] || die "no $INFO: run fetch first"
  got=$(jq -c '{variant, colour, red_mode}' "$INFO")
  want=$(jq -nc --arg v "$VARIANT" --arg c "$colour" --arg m "$mode" \
    '{variant: $v, colour: $c, red_mode: (if $m == "" then null else $m end)}')
  [[ $got == "$want" ]] || die "$INFO is not the build-info file of variant $VARIANT: $got, not $want"
  [[ $(jq -r .version "$INFO") == *"$suffix" ]] || die "version $(jq -r .version "$INFO") in $INFO does not end in $suffix"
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
  local bucket region=${AWS_REGION:-eu-north-1} out want got
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  out="s3://$bucket/$OUT_PREFIX"
  mkdir -p "$DIR/$VARIANT/unsigned"
  aws s3 cp --region "$region" --only-show-errors "$out/$UNSIGNED_NAME" "$UNSIGNED"
  aws s3 cp --region "$region" --only-show-errors "$out/$INFO_NAME" "$INFO"
  [[ $(jq -r .commit "$INFO") == "$COMMIT" ]] || die "$INFO_NAME is not the one of $COMMIT"
  # The download is the file the builder hashed
  want=$(jq -r --arg f "$UNSIGNED_NAME" '.files[$f].sha256 // empty' "$INFO")
  got=$(sha256sum "$UNSIGNED" | cut -d' ' -f1)
  [[ -n $want && $got == "$want" ]] || die "SHA-256 of $UNSIGNED ($got) is not the one in $INFO_NAME (${want:-none})"
  echo "Fetched $OUT_PREFIX/$UNSIGNED_NAME (sha256 $got, version $(jq -r .version "$INFO"))"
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

# The release key and certificate into $TMP, once for all variants
KEY="$TMP/signing.key.pem"
CERT="$TMP/signing.cert.pem"
signing_key() {
  if [[ -n "${RAUC_SIGNING_KEY:-}" ]]; then
    [[ -n "${RAUC_SIGNING_CERT:-}" ]] || die "RAUC_SIGNING_CERT is empty"
    (umask 077; printf '%s\n' "$RAUC_SIGNING_KEY" > "$KEY")
    printf '%s\n' "$RAUC_SIGNING_CERT" > "$CERT"
  elif [[ -f "$PKI_DIR/signing.key.pem" ]]; then
    (umask 077; cp "$PKI_DIR/signing.key.pem" "$KEY")
    cp "$PKI_DIR/signing.cert.pem" "$CERT"
  else
    die "no signing key: RAUC_SIGNING_KEY is empty (CI outside the release environment?) and $PKI_DIR has none"
  fi
  openssl x509 -in "$CERT" -noout -subject -issuer -serial -enddate
}

sign() {
  need_rauc
  [[ -f $UNSIGNED ]] || die "no bundle at $UNSIGNED: run fetch first"
  mkdir -p "$DIR/$VARIANT/signed"
  rm -f -- "$SIGNED"
  # --no-verify: the throwaway signature chains to nothing. With
  # --signing-keyring, rauc checks the new signature against the CA before
  # writing the bundle.
  rauc --conf="$(rauc_conf "$KEYRING")" resign --no-verify \
    --cert="$CERT" --key="$KEY" --signing-keyring="$KEYRING" "$UNSIGNED" "$SIGNED"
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
  local bucket region=${AWS_REGION:-eu-north-1} sha subject run_url="" out
  [[ $KIND == main ]] || die "only main builds publish a signed bundle"
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  out="s3://$bucket/$OUT_PREFIX"
  [[ -f $SIGNED ]] || die "no signed bundle at $SIGNED"
  # The build-info file from S3, not from the artifact of an earlier job
  aws s3 cp --region "$region" --only-show-errors "$out/$INFO_NAME" "$INFO"
  [[ $(jq -r .commit "$INFO") == "$COMMIT" ]] || die "$INFO_NAME is not the one of $COMMIT"
  verify_signed
  sha=$(sha256sum "$SIGNED" | cut -d' ' -f1)
  subject=$(signer "$SIGNED")
  [[ -n ${GITHUB_RUN_ID:-} ]] && run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  jq --arg f "$SIGNED_NAME" --arg from "$UNSIGNED_NAME" --arg sha "$sha" \
    --arg subject "$subject" --arg run "$run_url" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.files[$f] = {sha256: $sha, resigned_from: $from}
     | .signed_bundle = {file: $f, sha256: $sha, signer: $subject, signed_at: $at, workflow_run: $run}' \
    "$INFO" > "$TMP/build-info.json"
  # The bundle first: the build-info file never names a bundle that isn't there
  aws s3 cp --region "$region" --only-show-errors "$SIGNED" "$out/$SIGNED_NAME"
  aws s3 cp --region "$region" --only-show-errors "$TMP/build-info.json" "$out/$INFO_NAME"
  cp "$TMP/build-info.json" "$INFO"
  echo "Uploaded $out/$SIGNED_NAME (sha256 $sha) and added it to $INFO_NAME"
}

each() { # each <command>: run it for every variant
  local c
  for c in "${VARIANT_LIST[@]}"; do
    names "$c"
    "$1"
  done
}

case "${1:-}" in
  fetch) each fetch ;;
  check-unsigned) each check_unsigned ;;
  sign) signing_key; each sign ;;
  verify-signed) each verify_signed ;;
  upload) each upload ;;
  *) die "usage: $0 fetch main|branch | check-unsigned | sign | verify-signed | upload" ;;
esac
