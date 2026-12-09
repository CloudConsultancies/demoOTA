#!/usr/bin/env bash
# One Yocto build on the ephemeral EC2 builder (infra/build). Runs as root,
# started by the launcher in the launch template's user data, which then
# powers the instance off (= terminates it), whatever this script returns.
#
# From the launcher:  BUILD_COMMIT BUILD_KIND CACHE_BUCKET ARTIFACTS_BUCKET
#                     OUTPUTS_PREFIX REPOSITORY
# From the instance tags (set by scripts/build-remote.sh):
#                     BuildStamp (the output folder name, scripts/build-stamp.sh;
#                     checked against the commit after the clone),
#                     BuildBranch, BuildRun (optional, for the build-info file),
#                     BuildVariants (the image variants to build, #23, #52;
#                     default "green blue red-app-init red-app-run red-boot")
#
#   1. host packages, AWS CLI, kas (version pinned in the Makefile)
#   2. this repo at BUILD_COMMIT into /work/demoOTA (public, HTTPS)
#   3. caches from S3 into /work (downloads without the git clones in
#      git2/, which S3 breaks: the git mirror tarballs stand in for them,
#      #53; sstate, hash equivalence DB)
#   4. a throwaway signing key for the bundles (never uploaded), then for
#      each variant: make image (image and bundle), as the unprivileged user
#      builder (bitbake refuses root), in the same build directory, so the
#      variants share the sstate and only what depends on the variant is
#      built again; its outputs are copied off right away, because the next
#      variant writes the same deploy names. Main builds then sync the
#      caches back right away (also after a failed or timed-out make
#      image), so a later failing step can't lose them
#   5. checks on each variant's image: RAUC keyring is our CA, os-release
#      has the variant's version, /etc/demo-ota/image (web app) the version,
#      commit and colour, the reds broken in their way and the others not, no Wi-Fi credentials in the rootfs
#   6. outputs + a build-info file per variant to <prefix>/<stamp>/<variant>/,
#      named demo-ota-rpi4-<variant>-<what>_<stamp>.<ext> (#41), among them
#      the evidence (#24): SPDX SBOM, CVE report (JSON) and its summary
#      (Markdown, scripts/cve-summary.py), which build-remote.sh shows; the
#      throwaway-signed bundle under <variant>/unsigned/ (CI re-signs main
#      builds), green's SD card image without Wi-Fi under green/no-wifi/
#      (CI writes the fleet's Wi-Fi into it and publishes it, docs/wifi.md)
#
# Every run also writes runs/<instance ID>/build.log (re-uploaded every
# minute while it runs) and, last, runs/<instance ID>/status.json with the
# exit code. scripts/build-remote.sh streams the one and waits for the other.
# Branch builds never write the cache: the host role denies it, and step 3
# checks that the denial is in place.
set -Eeuo pipefail

for v in BUILD_COMMIT BUILD_KIND CACHE_BUCKET ARTIFACTS_BUCKET OUTPUTS_PREFIX REPOSITORY; do
  [[ -n ${!v:-} ]] || { echo "build-host: $v is not set (run by the launcher only)" >&2; exit 1; }
done
[[ $BUILD_KIND == main || $BUILD_KIND == branch ]] || { echo "build-host: BUILD_KIND '$BUILD_KIND'" >&2; exit 1; }

WORK=/work
REPO_DIR=$WORK/demoOTA
BUILD_DIR=$WORK/build                       # kas: KAS_WORK_DIR/build
OUT_DIR=$WORK/outputs
LOG=$WORK/build.log
MACHINE=raspberrypi4-64
IMAGE=demo-ota-image
BUNDLE=demo-ota-bundle
# Throwaway bundle signing key: the bundle recipe reads it from
# ${TOPDIR}/throwaway-signing (TOPDIR = BUILD_DIR)
THROWAWAY_DIR=$BUILD_DIR/throwaway-signing
BUILD_USER=builder

mkdir -p "$WORK" "$OUT_DIR"
exec > >(tee -a "$LOG") 2>&1

imds() {
  local token
  token=$(curl -fsS -X PUT http://169.254.169.254/latest/api/token \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 300") || return 1
  curl -fsS -H "X-aws-ec2-metadata-token: $token" "http://169.254.169.254/latest/meta-data/$1"
}

INSTANCE_ID=$(imds instance-id)
AWS_DEFAULT_REGION=$(imds placement/region)
export AWS_DEFAULT_REGION
BRANCH=$(imds tags/instance/BuildBranch 2>/dev/null) || BRANCH=""
RUN_URL=$(imds tags/instance/BuildRun 2>/dev/null) || RUN_URL=""
INSTANCE_TYPE=$(imds instance-type)
# Needed before the clone (the log goes there from the start); its format
# is checked here, its value against the commit after the clone
STAMP=$(imds tags/instance/BuildStamp 2>/dev/null) || STAMP=""
[[ $STAMP =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}Z_${BUILD_COMMIT:0:7}(-branch)?$ ]] \
  || { echo "build-host: tag BuildStamp '$STAMP' is not a stamp of $BUILD_COMMIT" >&2; exit 1; }

# The image variants (#23), in build order. Red comes in three, one per way
# it is broken (#52, #54): red-app-init, red-app-run and red-boot
VARIANTS=$(imds tags/instance/BuildVariants 2>/dev/null) || VARIANTS="green blue red-app-init red-app-run red-boot"
read -ra VARIANTS <<<"$VARIANTS"
((${#VARIANTS[@]} > 0)) || { echo "build-host: tag BuildVariants names no variant" >&2; exit 1; }
declare -A SEEN=()
for variant in "${VARIANTS[@]}"; do
  [[ $variant =~ ^(green|blue|red-app-init|red-app-run|red-boot)$ ]] \
    || { echo "build-host: unknown variant '$variant' (green, blue, red-app-init, red-app-run, red-boot)" >&2; exit 1; }
  [[ -z ${SEEN[$variant]:-} ]] || { echo "build-host: variant $variant is named twice" >&2; exit 1; }
  SEEN[$variant]=1
done
# The colour of a variant (red-app-init, red-app-run, red-boot: red) and how
# it is broken (red-app-init: app-init, red-app-run: app-run, red-boot: boot,
# the others: nothing)
colour_of() { echo "${1%%-*}"; }
red_mode_of() { [[ $1 == red-* ]] && echo "${1#red-}" || true; }

# The version of each variant: <date>+<short sha>.<variant>[.branch]
SHORT_SHA=${BUILD_COMMIT:0:7}
DATE=$(date -u +%Y.%m.%d)
declare -A VERSION_OF
for variant in "${VARIANTS[@]}"; do
  VERSION_OF[$variant]="$DATE+$SHORT_SHA.$variant"
  [[ $BUILD_KIND == branch ]] && VERSION_OF[$variant]+=".branch"
done
STARTED=$(date -u +%Y-%m-%dT%H:%M:%SZ)

OUT_S3="s3://$ARTIFACTS_BUCKET/$OUTPUTS_PREFIX/$STAMP"
RUN_S3="$OUT_S3/runs/$INSTANCE_ID"
CACHE_S3="s3://$CACHE_BUCKET"

# --- Bookkeeping: steps, timings, status ------------------------------------
STEP=start
declare -A SECONDS_OF
step() {
  STEP=$1
  echo
  echo "=== build-host: $STEP ($(date -u +%H:%M:%S)) ==="
}
timed() { # timed <name> <command...>: run it and record its duration
  local name=$1 t0=$SECONDS
  shift
  "$@"
  SECONDS_OF[$name]=$((SECONDS - t0))
}

timings_json() {
  local k out="{}"
  for k in "${!SECONDS_OF[@]}"; do
    out=$(jq -c --arg k "$k" --argjson v "${SECONDS_OF[$k]}" '. + {($k): $v}' <<<"$out")
  done
  echo "$out"
}

upload_log() { aws s3 cp --only-show-errors "$LOG" "$RUN_S3/build.log" || true; }

finish() {
  local rc=$?
  set +e
  [[ -n ${LOG_LOOP:-} ]] && kill "$LOG_LOOP" 2>/dev/null
  if ! command -v aws >/dev/null || ! command -v jq >/dev/null; then
    echo "build-host: failed before the AWS CLI and jq were installed (exit $rc)"
    exit "$rc"
  fi
  echo
  echo "=== build-host: finished with exit code $rc (step: $STEP) ==="
  sleep 1 # let tee write the last lines
  upload_log
  local versions
  versions=$(for c in "${VARIANTS[@]}"; do jq -n --arg c "$c" --arg v "${VERSION_OF[$c]}" '{($c): $v}'; done | jq -cs 'add')
  jq -n --argjson rc "$rc" --arg step "$STEP" --argjson versions "$versions" \
    --arg kind "$BUILD_KIND" --arg commit "$BUILD_COMMIT" --arg instance "$INSTANCE_ID" \
    --arg type "$INSTANCE_TYPE" --arg started "$STARTED" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg outputs "$OUT_S3/" --argjson seconds "$(timings_json)" \
    '{exit_code: $rc, failed_step: (if $rc == 0 then null else $step end), versions: $versions,
      build_kind: $kind, commit: $commit, instance_id: $instance, instance_type: $type,
      started: $started, finished: $finished, outputs: $outputs, seconds: $seconds}' \
    > "$WORK/status.json"
  cat "$WORK/status.json"
  aws s3 cp --only-show-errors "$WORK/status.json" "$RUN_S3/status.json"
  exit "$rc"
}
trap finish EXIT

as_builder() { runuser -u "$BUILD_USER" -- env HOME="/home/$BUILD_USER" LANG=en_US.UTF-8 PATH="/opt/kas/bin:$PATH" "$@"; }

echo "build-host: $BUILD_KIND build of $BUILD_COMMIT on $INSTANCE_ID ($INSTANCE_TYPE)"
for variant in "${VARIANTS[@]}"; do
  echo "  variant $variant: version ${VERSION_OF[$variant]}"
done

# --- 1. Host ----------------------------------------------------------------
step "host packages"
install_host() {
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -q
  # Yocto scarthgap host packages (Ubuntu), plus jq, debugfs (e2fsprogs) and
  # python3-venv for kas
  apt-get install -y -q --no-install-recommends \
    build-essential chrpath cpio debianutils diffstat file gawk gcc git \
    iputils-ping libacl1 locales lz4 python3 python3-git python3-jinja2 \
    python3-pexpect python3-pip python3-subunit python3-venv socat texinfo \
    unzip wget xz-utils zstd jq e2fsprogs
  locale-gen en_US.UTF-8
  # AWS CLI v2 from its signed snap (not in the Ubuntu archive)
  snap install aws-cli --classic
  # Ubuntu 24.04 restricts unprivileged user namespaces, which bitbake
  # uses to cut tasks off the network
  sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
  id "$BUILD_USER" >/dev/null 2>&1 || useradd -m -s /bin/bash "$BUILD_USER"
  chown "$BUILD_USER:" "$WORK"
}
timed host install_host
export PATH="/snap/bin:$PATH"
aws configure set default.s3.max_concurrent_requests 64

# The log reaches S3 while the build runs; build-remote streams it
( while sleep 60; do upload_log; done ) &
LOG_LOOP=$!

# --- 2. Repository ----------------------------------------------------------
step "clone $REPOSITORY at $BUILD_COMMIT"
clone() {
  as_builder git clone -q "https://github.com/$REPOSITORY.git" "$REPO_DIR"
  as_builder git -C "$REPO_DIR" -c advice.detachedHead=false checkout -q "$BUILD_COMMIT"
}
timed clone clone
# The output names (#41), from the one script that defines them
# (as the clone's owner: git refuses a repository owned by another user)
out_name() { as_builder "$REPO_DIR/scripts/build-stamp.sh" "$BUILD_COMMIT" "$BUILD_KIND" "$@"; }
[[ $(out_name) == "$STAMP" ]] \
  || { echo "build-host: tag BuildStamp '$STAMP' is not the stamp of $BUILD_COMMIT ($(out_name))" >&2; exit 1; }
KAS_VERSION=$(make -s -C "$REPO_DIR" kas-version)
step "kas $KAS_VERSION"
python3 -m venv /opt/kas
/opt/kas/bin/pip install -q "kas==$KAS_VERSION"

# --- 3. Caches --------------------------------------------------------------
if [[ $BUILD_KIND == branch ]]; then
  step "check that the cache is read-only for branch builds"
  if echo probe | aws s3 cp - "$CACHE_S3/write-probe-$INSTANCE_ID" 2>"$WORK/probe.err"; then
    echo "build-host: a branch build could write to the cache: the host role is wrong" >&2
    exit 1
  fi
  grep -q AccessDenied "$WORK/probe.err" || { cat "$WORK/probe.err" >&2; exit 1; }
  echo "Cache write denied, as expected: $(tr -s '\n' ' ' <"$WORK/probe.err")"
fi

step "caches from S3"
# Never the bare git clones in downloads/git2/: S3 has no empty
# directories, so a clone comes back without refs/ and is no git
# repository; bitbake then fails updating it from its mirror tarball
# (#53). The tarballs (git2_*.tar.gz, BB_GENERATE_MIRROR_TARBALLS in the
# distro) are synced instead, and bitbake unpacks them into new clones.
GIT_CLONES='git2/*'
sync_down() {
  as_builder mkdir -p "$WORK/downloads" "$WORK/sstate-cache" "$BUILD_DIR/cache"
  aws s3 sync --only-show-errors --exclude "$GIT_CLONES" "$CACHE_S3/downloads/" "$WORK/downloads/"
  aws s3 sync --only-show-errors "$CACHE_S3/sstate-cache/" "$WORK/sstate-cache/"
  # bitbake's hash equivalence DB (BB_HASHSERVE=auto: PERSISTENT_DIR, i.e.
  # build/cache); without it, equivalent sstate objects are not found
  aws s3 cp --only-show-errors "$CACHE_S3/hashserv.db" "$BUILD_DIR/cache/hashserv.db" 2>/dev/null \
    || echo "No hash equivalence DB in the cache yet."
  chown -R "$BUILD_USER:" "$WORK/downloads" "$WORK/sstate-cache" "$BUILD_DIR"
  echo "downloads: $(du -sh "$WORK/downloads" | cut -f1), sstate: $(du -sh "$WORK/sstate-cache" | cut -f1)"
}
timed cache_down sync_down

# Main builds only: the caches back to S3 right after make image, whether
# it succeeded, failed or timed out, so its finished tasks are not built
# again even if a later step (outputs, checks) fails
sync_up() {
  aws s3 sync --only-show-errors --exclude '*.lock' --exclude "$GIT_CLONES" "$WORK/downloads/" "$CACHE_S3/downloads/"
  aws s3 sync --only-show-errors --exclude '*.lock' "$WORK/sstate-cache/" "$CACHE_S3/sstate-cache/"
  local db=$BUILD_DIR/cache/hashserv.db
  [[ -s $db ]] || return 0
  # Fold a leftover write-ahead log into the DB file before copying it
  python3 -c 'import sqlite3, sys; sqlite3.connect(sys.argv[1]).execute("PRAGMA wal_checkpoint(TRUNCATE)")' "$db"
  aws s3 cp --only-show-errors "$db" "$CACHE_S3/hashserv.db"
}

# --- 4. Build ---------------------------------------------------------------
# The launcher's power-off at the time limit (5 h after boot) would lose
# everything built so far. make image therefore gets the time until then,
# minus RESERVE_MIN for the uploads, and is interrupted after that (SIGINT:
# bitbake lets running tasks finish). A safety net: a cold build doesn't
# normally come near the limit (106 min on 8 vCPUs, #33). If it does, a main
# build still saves its sstate and the next run finishes the rest.
RESERVE_MIN=40
build_budget() { # seconds left for make image
  local now end usec
  now=$(date +%s)
  # Written by `shutdown -h +N` (systemd): the scheduled power-off
  usec=$(sed -n 's/^USEC=//p' /run/systemd/shutdown/scheduled 2>/dev/null || true)
  if [[ $usec =~ ^[0-9]+$ ]]; then
    end=$((usec / 1000000))
  else
    end=$((now + 4 * 3600 + RESERVE_MIN * 60))
  fi
  echo $((end - RESERVE_MIN * 60 - now))
}

# A new self-signed key for every build, never uploaded and gone with the
# instance. No device trusts it: CI re-signs the bundle of a main build
# with the release key (make bundle-sign, docs/signing.md)
step "throwaway signing key"
throwaway_key() {
  as_builder mkdir -p "$THROWAWAY_DIR"
  as_builder chmod 700 "$THROWAWAY_DIR"
  as_builder openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
    -keyout "$THROWAWAY_DIR/throwaway.key.pem" -out "$THROWAWAY_DIR/throwaway.cert.pem" \
    -days 2 -subj "/O=demoOTA/CN=demoOTA throwaway build key $SHORT_SHA $INSTANCE_ID" \
    -addext keyUsage=critical,digitalSignature -addext extendedKeyUsage=codeSigning 2>/dev/null
  openssl x509 -in "$THROWAWAY_DIR/throwaway.cert.pem" -noout -subject -enddate
}
throwaway_key

# --- Outputs of a variant -----------------------------------------------------
# The stable deploy names are symlinks to the timestamped files of the
# variant built last: each variant's outputs are copied off right after its
# build. Published under self-describing names (#41) in <variant>/; each
# file's Yocto name goes into the variant's build-info file.
DEPLOY=$BUILD_DIR/tmp/deploy/images/$MACHINE
BASE=$IMAGE-$MACHINE.rootfs
declare -A DEPLOY_NAME
publish() { # publish <deploy name> <output path>
  cp -L "$DEPLOY/$1" "$OUT_DIR/$2" || { echo "build-host: missing output $1" >&2; return 1; }
  DEPLOY_NAME[$2]=$1
}
# Output paths of a variant, relative to OUT_DIR:
# the rootfs files (+ .ext4, .manifest, .testdata.json, ...)
rootfs_of() { echo "$1/$(out_name "$1-rootfs")"; }
# The evidence (#24): the image's SPDX SBOM (create-spdx), its CVE report
# (cve-check, JSON) and the report's summary (scripts/cve-summary.py)
sbom_of() { echo "$1/$(out_name "$1-sbom").spdx.tar.zst"; }
cve_of() { echo "$1/$(out_name "$1-cve").json"; }
cve_summary_of() { echo "$1/$(out_name "$1-cve-summary").md"; }
# green only: .wic.xz and .wic.bmap, one base, so bmaptool finds the map.
# Without the fleet's Wi-Fi, which the builder never sees: kept apart under
# no-wifi/, and the name says so (CI publishes the card with Wi-Fi,
# scripts/sdcard-data.sh)
sdcard_of() { echo "$1/no-wifi/$(out_name "$1-sdcard-NO-WIFI")"; }
# Signed with the throwaway key only: kept apart under unsigned/, and the
# name says so when the file travels without its folder
bundle_of() { echo "$1/unsigned/$(out_name "$1-bundle-UNSIGNED").raucb"; }
info_of() { echo "$1/$(out_name "$1-build-info").json"; }

collect() { # collect <variant>: copy the variant's outputs off the deploy directory
  local variant=$1 rootfs sdcard link ext f want
  rootfs=$(rootfs_of "$variant")
  sdcard=$(sdcard_of "$variant")
  mkdir -p "$OUT_DIR/$variant/unsigned"
  [[ $variant == green ]] && mkdir -p "$OUT_DIR/$variant/no-wifi"
  while IFS= read -r -d '' link; do
    ext=${link#"$BASE."}
    case $ext in
      # Only green has an SD card image; after a green build its links are
      # still there when blue or a red is built
      wic*) [[ $variant == green ]] || continue
        publish "$link" "$sdcard.$ext" || return 1 ;;
      spdx.tar.zst) publish "$link" "$(sbom_of "$variant")" || return 1 ;;
      # cve-check's image report (CVE_CHECK_MANIFEST_JSON_SUFFIX json)
      json) publish "$link" "$(cve_of "$variant")" || return 1 ;;
      *) publish "$link" "$rootfs.$ext" || return 1 ;;
    esac
  done < <(find "$DEPLOY" -maxdepth 1 -type l -name "$BASE.*" -printf '%f\0')
  want=("$rootfs.ext4" "$rootfs.manifest" "$(sbom_of "$variant")" "$(cve_of "$variant")")
  [[ $variant == green ]] && want+=("$sdcard.wic.xz" "$sdcard.wic.bmap")
  for f in "${want[@]}"; do
    [[ -f $OUT_DIR/$f ]] || { echo "build-host: missing output $f" >&2; return 1; }
  done
  # Only the health check marks a slot good (#64): it is in the built image,
  # meta-rauc's rauc-mark-good isn't (manifest lines: <package> <arch> <version>)
  grep -q '^demo-ota-health ' "$OUT_DIR/$rootfs.manifest" ||
    { echo "build-host: $variant: demo-ota-health is not in the image" >&2; return 1; }
  if grep -q '^rauc-mark-good ' "$OUT_DIR/$rootfs.manifest"; then
    echo "build-host: $variant: rauc-mark-good is in the image" >&2
    return 1
  fi
  # RAUC grows the written slot with resize2fs (system.conf resize=true, #90)
  grep -q '^e2fsprogs-resize2fs ' "$OUT_DIR/$rootfs.manifest" ||
    { echo "build-host: $variant: e2fsprogs-resize2fs is not in the image" >&2; return 1; }
  python3 "$REPO_DIR/scripts/cve-summary.py" "$OUT_DIR/$(cve_of "$variant")" \
    "CVE report: $variant (${VERSION_OF[$variant]})" >"$OUT_DIR/$(cve_summary_of "$variant")" || return 1
  publish "$BUNDLE-$MACHINE.raucb" "$(bundle_of "$variant")"
}

# --- 4. Build ---------------------------------------------------------------
# The variants one after another, in the same build directory: they share
# the sstate, so after the first one only what depends on the variant and
# the version is built again (the web app's install, os-release, the image,
# the bundle).
failed_step=""
build_rc=0
for variant in "${VARIANTS[@]}"; do
  step "make image VARIANT=$variant"
  budget=$(build_budget)
  if ((budget <= 600)); then
    echo "build-host: only ${budget} s left before the time limit" >&2
    build_rc=124
    break
  fi
  echo "make image may run $((budget / 60)) min ($RESERVE_MIN min kept for the uploads before the time limit)"
  t0=$SECONDS
  as_builder env KAS_WORK_DIR="$WORK" DL_DIR="$WORK/downloads" SSTATE_DIR="$WORK/sstate-cache" \
    DEMO_OTA_VERSION="${VERSION_OF[$variant]}" DEMO_OTA_COMMIT="$BUILD_COMMIT" \
    timeout --signal=INT --kill-after=10m "$budget" \
    make -C "$REPO_DIR" image VARIANT="$variant" || build_rc=$?
  SECONDS_OF[build_$variant]=$((SECONDS - t0))
  ((build_rc == 0)) || break
  if ! collect "$variant"; then
    build_rc=1
    failed_step="outputs of $variant"
    break
  fi
done

if ((build_rc != 0)); then
  if ((build_rc == 124 || build_rc == 137)); then
    echo "build-host: make image ran out of time (variant $variant)" >&2
  elif [[ -z $failed_step ]]; then
    echo "build-host: make image failed for variant $variant (exit $build_rc)" >&2
  fi
  failed_step=${failed_step:-"make image VARIANT=$variant"}
  if [[ $BUILD_KIND == main ]]; then
    step "caches to S3 (what was built so far)"
    timed cache_up sync_up
    echo "build-host: the caches hold the tasks that finished; a re-run continues from there" >&2
  fi
  STEP=$failed_step
  exit "$build_rc"
fi

# The sstate of a main build is valid whatever the checks below say (the
# commit is on main, so it was reviewed): save it before they run
if [[ $BUILD_KIND == main ]]; then
  step "caches to S3"
  timed cache_up sync_up
fi

# --- 5. Checks ----------------------------------------------------------------
# The red images' drop-ins for failure modes app-init and app-run
# (demo-ota-app recipe). The image is usrmerge (scarthgap's systemd), so
# units are under /usr/lib.
DROPIN_DIR=/usr/lib/systemd/system/demo-ota-app.service.d
DROPIN_INIT=$DROPIN_DIR/red-app-init-fails.conf
DROPIN_RUN=$DROPIN_DIR/red-app-run-crashes.conf

check_image() { # check_image <variant>
  local variant=$1 version=${VERSION_OF[$1]} colour brk ext4 dir os_version os_version_id wifi
  colour=$(colour_of "$variant")
  brk=$(red_mode_of "$variant")
  ext4=$OUT_DIR/$(rootfs_of "$variant").ext4
  dir=$WORK/check-$variant
  mkdir -p "$dir"
  fail() { echo "build-host: $variant: $*" >&2; exit 1; }
  echo "--- variant $variant (version $version)"

  debugfs -R "cat /etc/rauc/ca.cert.pem" "$ext4" >"$dir/keyring.pem" 2>/dev/null
  cmp -s "$dir/keyring.pem" "$REPO_DIR/yocto/meta-demo-ota/recipes-core/rauc/files/ca.cert.pem" \
    || fail "the image's RAUC keyring is not the demoOTA CA certificate"
  echo "ok  RAUC keyring /etc/rauc/ca.cert.pem is the demoOTA CA certificate"

  # Poky writes VERSION="<DISTRO_VERSION> (<DISTRO_CODENAME>)" and
  # VERSION_ID=<DISTRO_VERSION> with "+" replaced by "-" (os-release format)
  debugfs -R "cat /usr/lib/os-release" "$ext4" >"$dir/os-release" 2>/dev/null
  os_version=$(sed -n 's/^VERSION=//p' "$dir/os-release")
  os_version_id=$(sed -n 's/^VERSION_ID=//p' "$dir/os-release")
  if [[ $os_version_id != "${version//+/-}" ]] ||
    [[ $os_version != "\"$version\"" && $os_version != "\"$version ("*")\"" ]]; then
    cat "$dir/os-release" >&2
    fail "os-release does not have VERSION=\"$version (<codename>)\" and VERSION_ID=${version//+/-}"
  fi
  echo "ok  os-release: $(grep -E '^(VERSION|VERSION_ID)=' "$dir/os-release" | tr '\n' ' ')"

  # The web app's values (demo-ota-app recipe): this variant's version and
  # colour (red for every red), this build's commit
  debugfs -R "cat /etc/demo-ota/image" "$ext4" >"$dir/demo-ota-image" 2>/dev/null
  if ! grep -qxF "VERSION=$version" "$dir/demo-ota-image" ||
    ! grep -qxF "COMMIT=$BUILD_COMMIT" "$dir/demo-ota-image" ||
    ! grep -qxF "COLOUR=$colour" "$dir/demo-ota-image"; then
    cat "$dir/demo-ota-image" >&2
    fail "/etc/demo-ota/image does not have VERSION=$version, COMMIT=$BUILD_COMMIT and COLOUR=$colour"
  fi
  echo "ok  /etc/demo-ota/image: $(grep -v '^#' "$dir/demo-ota-image" | tr '\n' ' ')"

  # Broken the way the variant should be, and the others not (#23)
  debugfs -R "stat /sbin/init" "$ext4" >"$dir/init-stat" 2>/dev/null
  debugfs -R "cat /sbin/init" "$ext4" >"$dir/init" 2>/dev/null
  if [[ $brk == boot ]]; then
    grep -q 'failure mode boot' "$dir/init" || fail "/sbin/init is not the init that exits (failure mode boot)"
    echo "ok  /sbin/init exits at once (failure mode boot)"
  else
    grep -q 'Type: symlink' "$dir/init-stat" || fail "/sbin/init is not the symlink to systemd"
    echo "ok  /sbin/init is the symlink to systemd"
  fi
  debugfs -R "ls -p $DROPIN_DIR" "$ext4" 2>/dev/null >"$dir/dropin-ls"
  debugfs -R "cat $DROPIN_INIT" "$ext4" >"$dir/dropin-init" 2>/dev/null
  debugfs -R "cat $DROPIN_RUN" "$ext4" >"$dir/dropin-run" 2>/dev/null
  case $brk in
  app-init)
    grep -q '^ExecStartPre=.*exit 1' "$dir/dropin-init" || fail "$DROPIN_INIT is missing (failure mode app-init)"
    [[ ! -s $dir/dropin-run ]] || fail "the image also has $DROPIN_RUN"
    echo "ok  $DROPIN_INIT makes the web app fail at start (failure mode app-init)"
    ;;
  app-run)
    grep -qE '^RuntimeMaxSec=[1-9][0-9]*s$' "$dir/dropin-run" || fail "$DROPIN_RUN is missing or has no RuntimeMaxSec=<n>s (failure mode app-run)"
    [[ ! -s $dir/dropin-init ]] || fail "the image also has $DROPIN_INIT"
    echo "ok  $DROPIN_RUN stops the web app as failed after $(sed -n 's/^RuntimeMaxSec=//p' "$dir/dropin-run") (failure mode app-run)"
    ;;
  *)
    ! awk -F/ 'NF > 5 && $6 != "." && $6 != ".."' "$dir/dropin-ls" | grep -q . \
      || fail "the image has drop-ins in $DROPIN_DIR, which break the web app"
    echo "ok  no drop-in breaks the web app"
    ;;
  esac

  # The fleet's Wi-Fi is never in the rootfs (and so never in a bundle): the
  # mount point /data is empty, and no file in /etc has a network name or key
  # (ssid=, psk=; poky's /etc/wpa_supplicant.conf has only an open network
  # block without them). CI writes them into the SD card's data partition.
  debugfs -R "ls -p /data" "$ext4" 2>/dev/null >"$dir/data-ls"
  if awk -F/ 'NF > 5 && $6 != "." && $6 != ".."' "$dir/data-ls" | grep -q .; then
    cat "$dir/data-ls" >&2
    fail "the rootfs has files in /data, which is the data partition's mount point"
  fi
  mkdir -p "$dir/rootfs-etc"
  debugfs -R "rdump /etc $dir/rootfs-etc" "$ext4" >/dev/null 2>&1
  [[ -f $dir/rootfs-etc/etc/demo-ota/image ]] || fail "could not copy /etc out of the rootfs"
  if wifi=$(grep -rlE '^[[:space:]]*(ssid|psk)=' "$dir/rootfs-etc"); then
    fail "the rootfs has Wi-Fi credentials in: $wifi"
  fi
  echo "ok  no Wi-Fi credentials in the rootfs (/data empty, no ssid= or psk= in /etc)"
}

step "checks on the images"
for variant in "${VARIANTS[@]}"; do
  check_image "$variant"
done

# --- 6. Build-info files and upload ---------------------------------------------
# One per variant, in its folder: files: {<name in the folder>: {sha256, deploy_name}}
# kernel_cve_status (#56): what the kernel's CVE status in the CVE report is
# based on, from the header of the generated file (make kernel-cve-status)
KERNEL_CVE_FILE=$REPO_DIR/yocto/meta-demo-ota/recipes-kernel/linux/linux-raspberrypi-cve-status.inc
kernel_cve_header() { # kernel_cve_header <field>
  sed -n "s/^# $1: \(.*\)$/\1/p;/^[^#]/q" "$KERNEL_CVE_FILE" 2>/dev/null | head -n 1
}
write_info() { # write_info <variant>
  local variant=$1 info f
  info=$(info_of "$variant")
  (
    cd "$OUT_DIR/$variant"
    find . -type f -printf '%P\0' | sort -z | xargs -0 sha256sum -- | jq -R 'split("  ") | {(.[1]): {sha256: .[0]}}' | jq -s 'add'
  ) >"$WORK/hashes-$variant.json"
  for f in "${!DEPLOY_NAME[@]}"; do
    [[ $f == "$variant/"* ]] || continue
    jq -n --arg f "${f#"$variant/"}" --arg d "${DEPLOY_NAME[$f]}" '{($f): {deploy_name: $d}}'
  done | jq -s 'add // {}' >"$WORK/deploy-names-$variant.json"
  jq -n --arg commit "$BUILD_COMMIT" --arg branch "$BRANCH" --arg kind "$BUILD_KIND" \
    --arg version "${VERSION_OF[$variant]}" --arg variant "$variant" \
    --arg colour "$(colour_of "$variant")" --arg red_mode "$(red_mode_of "$variant")" \
    --arg started "$STARTED" --arg built "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg run "$RUN_URL" --arg instance "$INSTANCE_ID" --arg type "$INSTANCE_TYPE" \
    --arg machine "$MACHINE" --arg image "$IMAGE" --arg stamp "$STAMP" \
    --arg prefix "$OUTPUTS_PREFIX/$STAMP/$variant/" --arg variants "${VARIANTS[*]}" \
    --arg kcve_kernel "$(kernel_cve_header Kernel)" --arg kcve_data "$(kernel_cve_header Data)" \
    --arg kcve_commit "$(kernel_cve_header 'Data commit')" --arg kcve_date "$(kernel_cve_header 'Data date')" \
    --arg kcve_generated "$(kernel_cve_header Generated)" \
    --slurpfile files "$WORK/hashes-$variant.json" --slurpfile names "$WORK/deploy-names-$variant.json" \
    '{commit: $commit, branch: $branch, build_kind: $kind, version: $version,
      variant: $variant, colour: $colour, red_mode: (if $red_mode == "" then null else $red_mode end),
      variants: ($variants | split(" ")), stamp: $stamp,
      output_prefix: $prefix, build_started: $started, build_time: $built, workflow_run: $run,
      builder: {instance_id: $instance, instance_type: $type},
      machine: $machine, image: $image,
      kernel_cve_status: (if $kcve_kernel == "" then null else
        {kernel: $kcve_kernel, data: $kcve_data, data_commit: $kcve_commit,
         data_date: $kcve_date, generated: $kcve_generated} end),
      files: ($files[0] * $names[0])}' >"$OUT_DIR/$info"
  cat "$OUT_DIR/$info"
}

for variant in "${VARIANTS[@]}"; do
  step "build-info file $(info_of "$variant")"
  write_info "$variant"
done

step "upload outputs to $OUT_S3/"
timed outputs_up aws s3 cp --only-show-errors --recursive "$OUT_DIR/" "$OUT_S3/"

STEP="done"
