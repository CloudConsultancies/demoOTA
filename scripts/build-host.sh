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
#                     BuildBranch, BuildRun (optional, for the build-info file)
#
#   1. host packages, AWS CLI, kas (version pinned in the Makefile)
#   2. this repo at BUILD_COMMIT into /work/demoOTA (public, HTTPS)
#   3. caches from S3 into /work (downloads, sstate, hash equivalence DB)
#   4. a throwaway signing key for the bundle (never uploaded), then
#      make image (image and bundle), as the unprivileged user builder (bitbake refuses root);
#      main builds then sync the caches back right away (also after a failed
#      or timed-out make image), so a later failing step can't lose them
#   5. checks on the image: RAUC keyring is our CA, os-release has the
#      version, /etc/demo-ota/image (web app) the version and commit, no
#      Wi-Fi credentials in the rootfs
#   6. outputs + the build-info file to <prefix>/<stamp>/, named
#      demo-ota-rpi4-<what>_<stamp>.<ext> (#41), the throwaway-signed bundle
#      under <prefix>/<stamp>/unsigned/ (CI re-signs main builds), the SD
#      card image without Wi-Fi under <prefix>/<stamp>/no-wifi/ (CI writes
#      the fleet's Wi-Fi into it and publishes it, docs/wifi.md)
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

SHORT_SHA=${BUILD_COMMIT:0:7}
VERSION="$(date -u +%Y.%m.%d)+$SHORT_SHA"
[[ $BUILD_KIND == branch ]] && VERSION+=".branch"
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
  jq -n --argjson rc "$rc" --arg step "$STEP" --arg version "$VERSION" \
    --arg kind "$BUILD_KIND" --arg commit "$BUILD_COMMIT" --arg instance "$INSTANCE_ID" \
    --arg type "$INSTANCE_TYPE" --arg started "$STARTED" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg outputs "$OUT_S3/" --argjson seconds "$(timings_json)" \
    '{exit_code: $rc, failed_step: (if $rc == 0 then null else $step end), version: $version,
      build_kind: $kind, commit: $commit, instance_id: $instance, instance_type: $type,
      started: $started, finished: $finished, outputs: $outputs, seconds: $seconds}' \
    > "$WORK/status.json"
  cat "$WORK/status.json"
  aws s3 cp --only-show-errors "$WORK/status.json" "$RUN_S3/status.json"
  exit "$rc"
}
trap finish EXIT

as_builder() { runuser -u "$BUILD_USER" -- env HOME="/home/$BUILD_USER" LANG=en_US.UTF-8 PATH="/opt/kas/bin:$PATH" "$@"; }

echo "build-host: $BUILD_KIND build of $BUILD_COMMIT (version $VERSION) on $INSTANCE_ID ($INSTANCE_TYPE)"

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
sync_down() {
  as_builder mkdir -p "$WORK/downloads" "$WORK/sstate-cache" "$BUILD_DIR/cache"
  aws s3 sync --only-show-errors "$CACHE_S3/downloads/" "$WORK/downloads/"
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
  aws s3 sync --only-show-errors --exclude '*.lock' "$WORK/downloads/" "$CACHE_S3/downloads/"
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

step "make image"
budget=$(build_budget)
((budget > 600)) || { echo "build-host: only ${budget} s left before the time limit" >&2; exit 1; }
echo "make image may run $((budget / 60)) min ($RESERVE_MIN min kept for the uploads before the time limit)"
t0=$SECONDS
build_rc=0
as_builder env KAS_WORK_DIR="$WORK" DL_DIR="$WORK/downloads" SSTATE_DIR="$WORK/sstate-cache" \
  DEMO_OTA_VERSION="$VERSION" DEMO_OTA_COMMIT="$BUILD_COMMIT" timeout --signal=INT --kill-after=10m "$budget" \
  make -C "$REPO_DIR" image || build_rc=$?
SECONDS_OF[build]=$((SECONDS - t0))

if ((build_rc != 0)); then
  if ((build_rc == 124 || build_rc == 137)); then
    echo "build-host: make image ran out of time ($((budget / 60)) min)" >&2
  else
    echo "build-host: make image failed (exit $build_rc)" >&2
  fi
  if [[ $BUILD_KIND == main ]]; then
    step "caches to S3 (what was built so far)"
    timed cache_up sync_up
    echo "build-host: the caches hold the tasks that finished; a re-run continues from there" >&2
  fi
  STEP="make image"
  exit "$build_rc"
fi

# The sstate of a main build is valid whatever the checks below say (the
# commit is on main, so it was reviewed): save it before they run
if [[ $BUILD_KIND == main ]]; then
  step "caches to S3"
  timed cache_up sync_up
fi

# --- 5. Checks and outputs --------------------------------------------------
step "outputs"
DEPLOY=$BUILD_DIR/tmp/deploy/images/$MACHINE
BASE=$IMAGE-$MACHINE.rootfs
# Published under self-describing names (#41); each file's Yocto name goes
# into the build-info file
ROOTFS=$(out_name rootfs)    # .ext4, .manifest, .spdx.tar.zst, ...
# .wic.bz2 and .wic.bmap: one base, so bmaptool finds the map. Without the
# fleet's Wi-Fi, which the builder never sees: kept apart under no-wifi/,
# and the name says so (CI publishes the card with Wi-Fi, scripts/sdcard-wifi.sh)
SDCARD=no-wifi/$(out_name sdcard-NO-WIFI)
UNSIGNED_BUNDLE=unsigned/$(out_name bundle-UNSIGNED).raucb
INFO_FILE=$(out_name build-info).json
declare -A DEPLOY_NAME
publish() { # publish <deploy name> <output path>
  cp -L "$DEPLOY/$1" "$OUT_DIR/$2" || { echo "build-host: missing output $1" >&2; exit 1; }
  DEPLOY_NAME[$2]=$1
}
# The stable names are symlinks to the timestamped files: copy their targets
mkdir -p "$OUT_DIR/no-wifi"
while IFS= read -r -d '' link; do
  ext=${link#"$BASE."}
  case $ext in
    wic*) publish "$link" "$SDCARD.$ext" ;;
    *) publish "$link" "$ROOTFS.$ext" ;;
  esac
done < <(find "$DEPLOY" -maxdepth 1 -type l -name "$BASE.*" -printf '%f\0')
for f in "$ROOTFS.ext4" "$ROOTFS.manifest" "$SDCARD.wic.bz2" "$SDCARD.wic.bmap"; do
  [[ -f $OUT_DIR/$f ]] || { echo "build-host: missing output $f" >&2; exit 1; }
done
# Signed with the throwaway key only: kept apart under unsigned/, and the
# name says so when the file travels without its folder
mkdir -p "$OUT_DIR/unsigned"
publish "$BUNDLE-$MACHINE.raucb" "$UNSIGNED_BUNDLE"

step "checks on the image"
debugfs -R "cat /etc/rauc/ca.cert.pem" "$OUT_DIR/$ROOTFS.ext4" >"$WORK/keyring.pem" 2>/dev/null
cmp -s "$WORK/keyring.pem" "$REPO_DIR/yocto/meta-demo-ota/recipes-core/rauc/files/ca.cert.pem" \
  || { echo "build-host: the image's RAUC keyring is not the demoOTA CA certificate" >&2; exit 1; }
echo "ok  RAUC keyring /etc/rauc/ca.cert.pem is the demoOTA CA certificate"
# Poky writes VERSION="<DISTRO_VERSION> (<DISTRO_CODENAME>)" and
# VERSION_ID=<DISTRO_VERSION> with "+" replaced by "-" (os-release format)
debugfs -R "cat /usr/lib/os-release" "$OUT_DIR/$ROOTFS.ext4" >"$WORK/os-release" 2>/dev/null
os_version=$(sed -n 's/^VERSION=//p' "$WORK/os-release")
os_version_id=$(sed -n 's/^VERSION_ID=//p' "$WORK/os-release")
if [[ $os_version_id != "${VERSION//+/-}" ]] ||
  [[ $os_version != "\"$VERSION\"" && $os_version != "\"$VERSION ("*")\"" ]]; then
  echo "build-host: os-release does not have VERSION=\"${VERSION} (<codename>)\" and VERSION_ID=${VERSION//+/-}:" >&2
  cat "$WORK/os-release" >&2
  exit 1
fi
echo "ok  os-release: $(grep -E '^(VERSION|VERSION_ID)=' "$WORK/os-release" | tr '\n' ' ')"
# The web app's values (demo-ota-app recipe): this build's version and
# commit, and a colour it knows
debugfs -R "cat /etc/demo-ota/image" "$OUT_DIR/$ROOTFS.ext4" >"$WORK/demo-ota-image" 2>/dev/null
if ! grep -qxF "VERSION=$VERSION" "$WORK/demo-ota-image" ||
  ! grep -qxF "COMMIT=$BUILD_COMMIT" "$WORK/demo-ota-image" ||
  ! grep -qxE "COLOUR=(green|blue|red)" "$WORK/demo-ota-image"; then
  echo "build-host: /etc/demo-ota/image does not have VERSION=$VERSION, COMMIT=$BUILD_COMMIT and COLOUR=green|blue|red:" >&2
  cat "$WORK/demo-ota-image" >&2
  exit 1
fi
echo "ok  /etc/demo-ota/image: $(grep -v '^#' "$WORK/demo-ota-image" | tr '\n' ' ')"
# The fleet's Wi-Fi is never in the rootfs (and so never in a bundle): the
# mount point /data is empty, and no file in /etc has a network name or key
# (ssid=, psk=; poky's /etc/wpa_supplicant.conf has only an open network
# block without them). CI writes them into the SD card's data partition.
debugfs -R "ls -p /data" "$OUT_DIR/$ROOTFS.ext4" 2>/dev/null >"$WORK/data-ls"
if awk -F/ 'NF > 5 && $6 != "." && $6 != ".."' "$WORK/data-ls" | grep -q .; then
  echo "build-host: the rootfs has files in /data, which is the data partition's mount point:" >&2
  cat "$WORK/data-ls" >&2
  exit 1
fi
mkdir -p "$WORK/rootfs-etc"
debugfs -R "rdump /etc $WORK/rootfs-etc" "$OUT_DIR/$ROOTFS.ext4" >/dev/null 2>&1
[[ -f $WORK/rootfs-etc/etc/demo-ota/image ]] || { echo "build-host: could not copy /etc out of the rootfs" >&2; exit 1; }
if wifi=$(grep -rlE '^[[:space:]]*(ssid|psk)=' "$WORK/rootfs-etc"); then
  echo "build-host: the rootfs has Wi-Fi credentials in: $wifi" >&2
  exit 1
fi
echo "ok  no Wi-Fi credentials in the rootfs (/data empty, no ssid= or psk= in /etc)"

step "build-info file $INFO_FILE"
# files: {<published name>: {sha256, deploy_name}}
(
  cd "$OUT_DIR"
  find . -type f -printf '%P\0' | sort -z | xargs -0 sha256sum -- | jq -R 'split("  ") | {(.[1]): {sha256: .[0]}}' | jq -s 'add' >"$WORK/hashes.json"
)
for f in "${!DEPLOY_NAME[@]}"; do
  jq -n --arg f "$f" --arg d "${DEPLOY_NAME[$f]}" '{($f): {deploy_name: $d}}'
done | jq -s 'add' >"$WORK/deploy-names.json"
jq -n --arg commit "$BUILD_COMMIT" --arg branch "$BRANCH" --arg kind "$BUILD_KIND" \
  --arg version "$VERSION" --arg started "$STARTED" --arg built "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg run "$RUN_URL" --arg instance "$INSTANCE_ID" --arg type "$INSTANCE_TYPE" \
  --arg machine "$MACHINE" --arg image "$IMAGE" --arg stamp "$STAMP" \
  --arg prefix "$OUTPUTS_PREFIX/$STAMP/" \
  --slurpfile files "$WORK/hashes.json" --slurpfile names "$WORK/deploy-names.json" \
  '{commit: $commit, branch: $branch, build_kind: $kind, version: $version, stamp: $stamp,
    output_prefix: $prefix, build_started: $started, build_time: $built, workflow_run: $run,
    builder: {instance_id: $instance, instance_type: $type},
    machine: $machine, image: $image, files: ($files[0] * $names[0])}' >"$OUT_DIR/$INFO_FILE"
cat "$OUT_DIR/$INFO_FILE"

step "upload outputs to $OUT_S3/"
timed outputs_up aws s3 cp --only-show-errors --recursive "$OUT_DIR/" "$OUT_S3/"

STEP="done"
