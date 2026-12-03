#!/usr/bin/env bash
# The fleet's Wi-Fi in the SD card image (#45, docs/wifi.md). The builder
# uploads the card without Wi-Fi under no-wifi/; the Build workflow's build
# job (main and branch builds) then writes the Wi-Fi config into its data
# partition and publishes the card under its final name. The credentials
# never reach the builder, and the RAUC bundles (rootfs only) never hold
# them. Run through make:
#
#   sdcard-wifi.sh check            the Wi-Fi secrets are set and usable (no AWS)
#   sdcard-wifi.sh fetch main|branch
#                                   download the card without Wi-Fi, its block
#                                   map and the build-info file of BUILD_COMMIT
#                                   (build role)
#   sdcard-wifi.sh write            write /data/network/wpa_supplicant-wlan0.conf
#                                   into the data partition (root, 0600), check
#                                   where the key is and isn't, make a new block
#                                   map and compress the card (no AWS)
#   sdcard-wifi.sh upload           upload the card and its block map, add them
#                                   to the build-info file and delete the copy
#                                   without Wi-Fi (build role)
#   sdcard-wifi.sh github-secrets   a human: store WIFI_SSID and WIFI_PASSWORD
#                                   as GitHub secrets and WIFI_COUNTRY as a
#                                   variable, read from the file WIFI_FILE
#                                   (default ~/demo-ota-wifi.env)
#
# Only the green variant has an SD card image (#23). Files, under
# SDCARD_DIR (default build/sdcard), with the names they have in S3 under
# <builds|branches>/<stamp>/ (scripts/build-stamp.sh, #41):
#   green/no-wifi/demo-ota-rpi4-green-sdcard-NO-WIFI_<stamp>.wic.xz, .wic.bmap  (builder)
#   green/demo-ota-rpi4-green-sdcard_<stamp>.wic.xz, .wic.bmap                  (write)
#   green/demo-ota-rpi4-green-build-info_<stamp>.json                           (builder)
#
# Environment:
#   WIFI_SSID, WIFI_PASSWORD  the fleet's Wi-Fi (CI: GitHub secrets)
#   WIFI_COUNTRY          regulatory domain, two capital letters (CI: the
#                         repository variable; default DE)
#   BUILD_COMMIT          full SHA of the build (default: HEAD)
#   BUILD_KIND            main|branch, for the names (default: main; fetch
#                         takes it as its argument)
#   BUNDLE_DIR            where make bundle-fetch put the throwaway-signed
#                         bundles (default build/bundle): write checks the
#                         rootfs of green's
#   AWS_ARTIFACTS_BUCKET  artifacts bucket (fetch, upload)
#   AWS_REGION            default eu-north-1
#
# The derived key (PSK) is masked in GitHub Actions logs like the secrets
# themselves; nothing here prints the network name, the passphrase or the key.
set -Eeuo pipefail
# A command that fails outside a check (set -e) says where, instead of the
# step ending with no message. It prints the command as written, so never
# the values of the secrets or the key.
trap 'echo "error: ${BASH_SOURCE[0]}:$LINENO: \"$BASH_COMMAND\" failed (exit $?)" >&2' ERR

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIR="${SDCARD_DIR:-build/sdcard}"
BUNDLE_DIR="${BUNDLE_DIR:-build/bundle}"
# Where the device's demo-ota-wifi.service reads it (demo-ota-wifi recipe);
# the data partition is mounted at /data
CONF_IN_DATA=/network/wpa_supplicant-wlan0.conf
COUNTRY=${WIFI_COUNTRY:-DE}
# The variant with the SD card image (DEMO_OTA_SDCARD, yocto/kas/variants/)
COLOUR=green

die() { echo "error: $*" >&2; exit 1; }

# --- Secrets ------------------------------------------------------------------
check_secrets() {
  local missing=()
  [[ -n ${WIFI_SSID:-} ]] || missing+=(WIFI_SSID)
  [[ -n ${WIFI_PASSWORD:-} ]] || missing+=(WIFI_PASSWORD)
  ((${#missing[@]} == 0)) || die "the GitHub secret(s) ${missing[*]} are not set: without them the SD card image would have no Wi-Fi. Store them with make wifi-github-secrets (docs/wifi.md)."
  ((${#WIFI_SSID} <= 32)) || die "WIFI_SSID is longer than 32 bytes"
  [[ ${#WIFI_PASSWORD} -ge 8 && ${#WIFI_PASSWORD} -le 63 ]] \
    || die "WIFI_PASSWORD must be 8 to 63 characters (WPA2 passphrase), it has ${#WIFI_PASSWORD}"
  local LC_ALL=C
  [[ $WIFI_PASSWORD =~ ^[[:print:]]+$ ]] || die "WIFI_PASSWORD must be printable ASCII (WPA2 passphrase)"
  [[ $COUNTRY =~ ^[A-Z]{2}$ ]] || die "WIFI_COUNTRY must be a two-letter country code such as DE, not '$COUNTRY'"
}

check() {
  check_secrets
  echo "ok  WIFI_SSID and WIFI_PASSWORD are set, WIFI_COUNTRY is $COUNTRY"
}

# --- Names --------------------------------------------------------------------
names() {
  KIND=${BUILD_KIND:-main}
  [[ ${1:-} == fetch ]] && KIND=${2:-}
  case $KIND in
    main) PREFIX=builds ;;
    branch) PREFIX=branches ;;
    *) die "usage: $0 fetch main|branch (BUILD_KIND), or BUILD_KIND=main|branch" ;;
  esac
  COMMIT=${BUILD_COMMIT:-$(git -C "$REPO_ROOT" rev-parse HEAD)}
  [[ $COMMIT =~ ^[0-9a-f]{40}$ ]] || die "BUILD_COMMIT must be a full commit SHA, not '$COMMIT'"
  local stamp=("$REPO_ROOT/scripts/build-stamp.sh" "$COMMIT" "$KIND")
  STAMP=$("${stamp[@]}")
  # The names are relative to the variant's folder, <stamp>/green/
  OUT_PREFIX=$PREFIX/$STAMP/$COLOUR
  NOWIFI_NAME=no-wifi/$("${stamp[@]}" "$COLOUR-sdcard-NO-WIFI")   # + .wic.xz / .wic.bmap
  CARD_NAME=$("${stamp[@]}" "$COLOUR-sdcard")
  INFO_NAME=$("${stamp[@]}" "$COLOUR-build-info").json
  BUNDLE="$BUNDLE_DIR/$COLOUR/unsigned/$("${stamp[@]}" "$COLOUR-bundle-UNSIGNED").raucb"
  NOWIFI="$DIR/$COLOUR/$NOWIFI_NAME"
  CARD="$DIR/$COLOUR/$CARD_NAME"
  INFO="$DIR/$COLOUR/$INFO_NAME"
}

TMP=""
tmpdir() {
  [[ -n $TMP ]] && return
  # Next to the card, not in /tmp: the uncompressed card is ~2.4 GB (sparse)
  mkdir -p "$DIR/$COLOUR"
  TMP="$(mktemp -d "$DIR/$COLOUR/tmp.XXXXXX")"
  trap 'rm -rf -- "$TMP"' EXIT
}

need() {
  local t
  for t in "$@"; do
    command -v "$t" >/dev/null || die "$t not found (Ubuntu: apt-get install bmap-tools e2fsprogs fdisk python3 xz-utils squashfs-tools)"
  done
}

s3() { aws s3 --region "${AWS_REGION:-eu-north-1}" "$@"; }

sha_of() { # sha_of <build-info key>: SHA-256 the build-info file has for it
  jq -r --arg f "$1" '.files[$f].sha256 // empty' "$INFO"
}

# --- fetch ----------------------------------------------------------------------
fetch() {
  local bucket out f want got
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  out="s3://$bucket/$OUT_PREFIX"
  mkdir -p "$DIR/$COLOUR/no-wifi"
  s3 cp --only-show-errors "$out/$INFO_NAME" "$INFO"
  [[ $(jq -r .commit "$INFO") == "$COMMIT" ]] || die "$INFO_NAME is not the one of $COMMIT"
  for f in "$NOWIFI_NAME.wic.xz" "$NOWIFI_NAME.wic.bmap"; do
    s3 cp --only-show-errors "$out/$f" "$DIR/$COLOUR/$f"
    want=$(sha_of "$f")
    got=$(sha256sum "$DIR/$COLOUR/$f" | cut -d' ' -f1)
    [[ -n $want && $got == "$want" ]] || die "SHA-256 of $f ($got) is not the one in $INFO_NAME (${want:-none})"
    echo "Fetched $OUT_PREFIX/$f (sha256 $got)"
  done
}

# --- write ----------------------------------------------------------------------
# The wpa_supplicant config: network name (hex, so any byte is fine) and the
# derived key, not the passphrase. In GitHub Actions the key is masked
# before anything else happens with it.
make_conf() { # make_conf <file>
  local psk ssid_hex
  need python3
  # The WPA2 key as wpa_passphrase derives it: PBKDF2-HMAC-SHA1 of the
  # passphrase, salted with the network name, 4096 rounds, 32 bytes. Read
  # from the environment, so neither is on a command line. Not
  # wpa_passphrase itself: version 2.11 (Ubuntu 26.04) reads the passphrase
  # from stdin only on a terminal, and as an argument it would be visible.
  psk=$(WIFI_SSID=$WIFI_SSID WIFI_PASSWORD=$WIFI_PASSWORD python3 -I -c 'import hashlib, os
print(hashlib.pbkdf2_hmac("sha1", os.environb[b"WIFI_PASSWORD"], os.environb[b"WIFI_SSID"], 4096, 32).hex())') \
    || die "could not derive the Wi-Fi key"
  [[ $psk =~ ^[0-9a-f]{64}$ ]] || die "the derived Wi-Fi key is not 64 hex digits"
  [[ ${GITHUB_ACTIONS:-} == true ]] && echo "::add-mask::$psk"
  PSK=$psk
  ssid_hex=$(printf '%s' "$WIFI_SSID" | od -An -v -tx1 | tr -d ' \n')
  (
    umask 077
    cat >"$1" <<EOF
# The fleet's Wi-Fi, written into the SD card image by CI
# (scripts/sdcard-wifi.sh, docs/wifi.md). Read by demo-ota-wifi.service.
# Changing it takes a new build and a reflash.
ctrl_interface=/run/wpa_supplicant
country=$COUNTRY

network={
	ssid=$ssid_hex
	psk=$PSK
	key_mgmt=WPA-PSK
}
EOF
  )
}

# Partition $1 (1-4) of the card: offset and size in bytes
part() { # part <card> <n>
  sfdisk --json "$1" | jq -r --argjson n "$2" \
    '.partitiontable as $t | ($t.sectorsize // 512) as $s | $t.partitions[$n - 1] | "\(.start * $s) \(.size * $s)"'
}

# Is $1 in the bytes of the command's output? Reads all of it (no SIGPIPE)
holds() { # holds <needle> <command...>
  local needle=$1
  shift
  "$@" | grep -aFc -- "$needle" >/dev/null
}

range() { # range <file> <offset> <size>: those bytes on stdout
  dd if="$1" bs=4M iflag=skip_bytes,count_bytes skip="$2" count="$3" status=none
}

# The checks on the key: in the data partition, nowhere else on the card,
# not in the bundle's rootfs
check_key() { # check_key <card>
  local n off size
  for n in 1 2 3 4; do
    read -r off size < <(part "$1" "$n")
    if ((n == 4)); then
      holds "$PSK" range "$1" "$off" "$size" || die "the Wi-Fi key is not in the data partition (p4)"
      echo "ok  p4 (data) holds the Wi-Fi key"
    else
      ! holds "$PSK" range "$1" "$off" "$size" || die "the Wi-Fi key is in partition p$n"
      echo "ok  p$n holds no Wi-Fi key"
    fi
  done
}

check_bundle() {
  local ext4
  [[ -f $BUNDLE ]] || die "no bundle at $BUNDLE: run make bundle-fetch first"
  ext4=$(unsquashfs -lc "$BUNDLE" | sed -n 's|^squashfs-root/||p' | grep -m1 '\.ext4$') \
    || die "no ext4 rootfs in $BUNDLE"
  ! holds "$PSK" unsquashfs -cat "$BUNDLE" "$ext4" || die "the Wi-Fi key is in the bundle's rootfs ($ext4)"
  echo "ok  the bundle's rootfs ($ext4) holds no Wi-Fi key"
}

# The config is in the card's data partition: content, owner and mode.
# Returns 1 with a message, so the caller can show more.
check_conf() { # check_conf <card> <conf>
  local off size fs stat
  read -r off size < <(part "$1" 4)
  fs="$1?offset=$off"
  if ! cmp -s "$2" <(debugfs -R "cat $CONF_IN_DATA" "$fs" 2>/dev/null); then
    echo "error: $CONF_IN_DATA in the data partition is not the config written" >&2
    return 1
  fi
  stat=$(debugfs -R "stat $CONF_IN_DATA" "$fs" 2>/dev/null)
  if ! grep -qE 'Type: regular +Mode: +0600 ' <<<"$stat" || ! grep -qE 'User: +0 +Group: +0 ' <<<"$stat"; then
    echo "error: $CONF_IN_DATA is not a regular file of root:root with mode 0600" >&2
    return 1
  fi
  if ! e2fsck -fn "$fs" >"$TMP/fsck.log" 2>&1; then
    cat "$TMP/fsck.log" >&2
    echo "error: e2fsck finds errors in the data partition" >&2
    return 1
  fi
}

write() {
  need bmaptool debugfs e2fsck sfdisk unsquashfs jq od xz
  check_secrets
  [[ -f $NOWIFI.wic.xz && -f $NOWIFI.wic.bmap ]] || die "no card at $NOWIFI.wic.xz: run make sdcard-fetch first"
  tmpdir
  local wic="$TMP/card.wic" conf="$TMP/wpa_supplicant-wlan0.conf" off size label fs

  # Unpacked by bmaptool: only the mapped blocks are written, so the file
  # stays sparse and the new block map lists what the old one did, plus
  # the blocks written below. bmaptool also checks the old map's checksums.
  echo "Unpacking $NOWIFI_NAME.wic.xz"
  bmaptool -q copy --bmap "$NOWIFI.wic.bmap" "$NOWIFI.wic.xz" "$wic"
  [[ $(sfdisk --json "$wic" | jq '.partitiontable.partitions | length') == 4 ]] \
    || die "the card does not have 4 partitions"
  read -r off size < <(part "$wic" 4)
  fs="$wic?offset=$off"
  # debugfs, not dumpe2fs: dumpe2fs 1.47.2 (Ubuntu 26.04 runner) no longer
  # takes the file?offset= form and fails with "Unable to resolve"
  label=$(debugfs -R stats "$fs" 2>/dev/null | sed -n 's/^Filesystem volume name: *//p')
  [[ $label == data ]] || die "p4 is not the ext4 data partition (label '$label')"
  ! debugfs -R "stat /network" "$fs" 2>&1 | grep -q 'Inode:' || die "the data partition already has /network"

  make_conf "$conf"
  ! grep -aqF -- "$WIFI_PASSWORD" "$conf" || die "the config holds the passphrase"
  # debugfs copies owner and mode of the local file: both are set after
  debugfs -w -f - "$fs" >"$TMP/debugfs.log" 2>&1 <<EOF
mkdir /network
set_inode_field /network uid 0
set_inode_field /network gid 0
set_inode_field /network mode 040755
write $conf $CONF_IN_DATA
set_inode_field $CONF_IN_DATA uid 0
set_inode_field $CONF_IN_DATA gid 0
set_inode_field $CONF_IN_DATA mode 0100600
EOF
  # debugfs exits 0 even when a command fails: check the result instead
  check_conf "$wic" "$conf" || { cat "$TMP/debugfs.log" >&2; exit 1; }
  echo "ok  /data$CONF_IN_DATA is in p4 (root:root, 0600, country $COUNTRY), e2fsck clean"
  check_key "$wic"
  check_bundle

  echo "New block map and compressed card"
  rm -f -- "$CARD.wic.xz" "$CARD.wic.bmap"
  bmaptool -q create -o "$CARD.wic.bmap" "$wic"
  # All cores; .xz because Raspberry Pi Imager (Windows) opens it, and .bz2 not
  xz -T0 -c "$wic" >"$CARD.wic.xz"
  rm -f -- "$wic"

  # As a flash with bmaptool does it: the new map's checksums match the
  # compressed card, and the config is among the blocks it copies
  bmaptool -q copy --bmap "$CARD.wic.bmap" "$CARD.wic.xz" "$wic"
  check_conf "$wic" "$conf" || exit 1
  check_key "$wic" >/dev/null
  rm -f -- "$wic"
  echo "ok  a bmaptool copy of $CARD_NAME.wic.xz with its new block map has the config"
  ls -l "$CARD.wic.xz" "$CARD.wic.bmap"
}

# --- upload ---------------------------------------------------------------------
upload() {
  local bucket out run_url="" wic_sha bmap_sha f
  bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
  out="s3://$bucket/$OUT_PREFIX"
  [[ -f $CARD.wic.xz && -f $CARD.wic.bmap ]] || die "no card at $CARD.wic.xz: run make sdcard-wifi first"
  tmpdir
  # The build-info file from S3, as it is now
  s3 cp --only-show-errors "$out/$INFO_NAME" "$INFO"
  [[ $(jq -r .commit "$INFO") == "$COMMIT" ]] || die "$INFO_NAME is not the one of $COMMIT"
  wic_sha=$(sha256sum "$CARD.wic.xz" | cut -d' ' -f1)
  bmap_sha=$(sha256sum "$CARD.wic.bmap" | cut -d' ' -f1)
  [[ -n ${GITHUB_RUN_ID:-} ]] && run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
  # The copy without Wi-Fi leaves the file list (it is deleted below); its
  # hash stays as the source of the published card
  jq --arg card "$CARD_NAME.wic.xz" --arg bmap "$CARD_NAME.wic.bmap" \
    --arg from "$NOWIFI_NAME.wic.xz" --arg from_bmap "$NOWIFI_NAME.wic.bmap" \
    --arg sha "$wic_sha" --arg bmap_sha "$bmap_sha" --arg country "$COUNTRY" \
    --arg conf "/data$CONF_IN_DATA" --arg run "$run_url" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.files[$from] as $src
     | .files |= del(.[$from], .[$from_bmap])
     | .files[$card] = {sha256: $sha, deploy_name: $src.deploy_name, wifi_written_into: $from, source_sha256: $src.sha256}
     | .files[$bmap] = {sha256: $bmap_sha}
     | .sdcard_wifi = {file: $card, config: $conf, country: $country, written_at: $at, workflow_run: $run}' \
    "$INFO" >"$TMP/build-info.json"
  # The card first: the build-info file never names a card that isn't there
  s3 cp --only-show-errors "$CARD.wic.xz" "$out/$CARD_NAME.wic.xz"
  s3 cp --only-show-errors "$CARD.wic.bmap" "$out/$CARD_NAME.wic.bmap"
  s3 cp --only-show-errors "$TMP/build-info.json" "$out/$INFO_NAME"
  cp "$TMP/build-info.json" "$INFO"
  # Versioned bucket: a delete marker; the old version expires with the
  # other noncurrent versions (infra/storage)
  for f in "$NOWIFI_NAME.wic.xz" "$NOWIFI_NAME.wic.bmap"; do
    s3 rm --only-show-errors "$out/$f"
  done
  echo "Uploaded $out/$CARD_NAME.wic.xz (sha256 $wic_sha) and .wic.bmap, added them to $INFO_NAME, deleted $NOWIFI_NAME.*"
}

# --- github-secrets -------------------------------------------------------------
# The file holds KEY=value lines (WIFI_SSID, WIFI_PASSWORD, optional
# WIFI_COUNTRY); blank lines and lines starting with # are skipped. It is
# read as text, never sourced: the value is everything after the first =,
# spaces and quotes included (no quoting needed). Windows line ends are
# fine. It must be outside the repository, so it can't be committed.
github_secrets() {
  need gh
  local file=${WIFI_FILE:-$HOME/demo-ota-wifi.env} line key value ssid="" pass="" country="" n=0 mode
  [[ -f $file ]] || die "no file $file. Create it with these lines (no quotes needed), or set WIFI_FILE:
WIFI_SSID=<network name>
WIFI_PASSWORD=<passphrase>
WIFI_COUNTRY=DE"
  case "$(realpath "$file")/" in
    "$REPO_ROOT"/*) die "$file is inside the repository: keep it outside, so it can't be committed" ;;
  esac
  mode=$(stat -c %a "$file")
  [[ $mode =~ 00$ ]] || echo "warning: $file can be read by other users (mode $mode): chmod 600 $file" >&2
  while IFS= read -r line || [[ -n $line ]]; do
    n=$((n + 1))
    line=${line%$'\r'}
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    [[ $line == *=* ]] || die "$file line $n: not KEY=value"
    key=${line%%=*}
    key=${key//[[:space:]]/}
    value=${line#*=}
    case $key in
      WIFI_SSID) ssid=$value ;;
      WIFI_PASSWORD) pass=$value ;;
      WIFI_COUNTRY) country=$value ;;
      *) die "$file line $n: unknown key '$key' (WIFI_SSID, WIFI_PASSWORD, WIFI_COUNTRY)" ;;
    esac
  done <"$file"
  [[ -n $ssid ]] || die "$file has no WIFI_SSID=<network name> line"
  [[ -n $pass ]] || die "$file has no WIFI_PASSWORD=<passphrase> line"
  COUNTRY=${country:-$COUNTRY}
  WIFI_SSID=$ssid WIFI_PASSWORD=$pass check_secrets
  # On stdin: never on a command line
  printf '%s' "$ssid" | gh secret set WIFI_SSID
  printf '%s' "$pass" | gh secret set WIFI_PASSWORD
  gh variable set WIFI_COUNTRY --body "$COUNTRY"
  gh secret list
  gh variable list
  echo "Stored the Wi-Fi from $file (country $COUNTRY). You can delete the file now: rm $file"
  echo "The next build writes this Wi-Fi into its SD card image; cards flashed before keep the old one (docs/wifi.md)."
}

case "${1:-}" in
  check) check ;;
  fetch) names "$@"; fetch ;;
  write) names; write ;;
  upload) names; upload ;;
  github-secrets) github_secrets ;;
  *) die "usage: $0 check | fetch main|branch | write | upload | github-secrets" ;;
esac
