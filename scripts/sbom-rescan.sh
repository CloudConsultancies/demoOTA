#!/usr/bin/env bash
# Re-scan of a released image for vulnerabilities found after the release
# (#119, docs/releasing.md "Re-scan of released SBOMs"). No rebuild, no AWS:
# everything comes from the public GitHub release and its git tag.
#
#   make sbom-rescan [RELEASE=R<x.y.z>]     default: the newest release
#
# 1. Downloads the release's SBOMs (green, blue) and manifest from the
#    GitHub release; checks each SBOM's SHA-256 against the manifest.
# 2. Per variant: one SPDX document of the image's recipes
#    (scripts/sbom-merge.py), scanned by Grype (CPE matching).
# 3. The Go modules of the agent and the web app (go.mod at the release
#    tag; the SBOM has no module versions): OSV-Scanner.
# 4. CISA's KEV catalogue, current; the kernel CVE status at the tag.
# 5. Per variant a JSON report and a Markdown summary
#    (scripts/sbom-rescan-report.py) in build/sbom-rescan/<release>/.
#
# The result is the release's current state, with no comparison to its
# build-time report (decision on #119). If a finding is in the KEV
# catalogue (actively exploited): with SBOM_RESCAN_ISSUE=true (the
# workflow) opens an issue labelled security, "Actively exploited CVEs in
# <release>", or comments on it if it is open; then exits non-zero, after
# writing every report. Other findings never fail the run.
#
# Environment:
#   RELEASE                 the release tag; empty: the newest release
#   GRYPE_IMAGE, OSV_IMAGE  the scanner containers, pinned (Makefile)
#   GH_REPO                 the repository (default: this checkout's)
#   SBOM_RESCAN_ISSUE       true: open or comment on the KEV issue (needs
#                           GH_TOKEN with issues: write)
#   GITHUB_SERVER_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID
#                           in Actions: the run's link in the KEV issue
#   GITHUB_STEP_SUMMARY     if set (in Actions), the summaries are added there
set -euo pipefail

: "${GRYPE_IMAGE:?set by make sbom-rescan}" "${OSV_IMAGE:?set by make sbom-rescan}"
KEV_URL=https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json
KERNEL_STATUS=yocto/meta-demo-ota/recipes-kernel/linux/linux-raspberrypi-cve-status.inc
GO_MODULES=(agent app)
# Docker (snap) can't mount the system's /tmp: everything is under build/
WORK=build/sbom-rescan

die() { echo "sbom-rescan: $*" >&2; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c not found"; done; }
summary() { [[ -n ${GITHUB_STEP_SUMMARY:-} ]] && cat >>"$GITHUB_STEP_SUMMARY" || cat >/dev/null; }

need gh git jq curl docker tar zstd sha256sum python3

release=${RELEASE:-}
if [[ -z $release ]]; then
  release=$(gh release view --json tagName -q .tagName) || die "no release found"
fi
[[ $release =~ ^R[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not a release tag: $release (R<x.y.z>)"

out=$WORK/$release
rm -rf "$out"
mkdir -p "$out/download" "$WORK/cache" "$WORK/tmp"
echo "Re-scan of $release into $out"

# --- 1. Release files, checked against the manifest ------------------------
gh release download "$release" --dir "$out/download" \
  -p '*-sbom_*.spdx.tar.zst' -p '*-release-manifest_*.json'
manifest=$(ls "$out"/download/*-release-manifest_*.json 2>/dev/null) || die "$release has no release manifest"
for f in "$out"/download/*; do
  name=${f##*/}
  [[ $f == "$manifest" ]] && continue
  want=$(jq -r --arg n "$name" '.files[] | select(.file == $n) | .sha256' "$manifest")
  [[ -n $want ]] || die "$name is not in the release manifest"
  [[ $(sha256sum "$f" | cut -d' ' -f1) == "$want" ]] || die "$name: SHA-256 differs from the release manifest"
done
echo "Release files match the manifest ($(jq -r .build.stamp "$manifest"))"

variants=()
for sbom in "$out"/download/*-sbom_*.spdx.tar.zst; do
  [[ -e $sbom ]] || die "$release has no SBOM"
  v=${sbom##*/demo-ota-rpi4-}; variants+=("${v%%-sbom_*}")
done

# --- 2. The tag's sources: kernel CVE status, go.mod -----------------------
git rev-parse -q --verify "refs/tags/$release" >/dev/null ||
  git fetch -q --depth 1 origin "refs/tags/$release:refs/tags/$release"
git show "$release:$KERNEL_STATUS" >"$out/kernel-cve-status.inc" 2>/dev/null ||
  die "$release has no $KERNEL_STATUS"
osv_args=()
for m in "${GO_MODULES[@]}"; do
  mkdir -p "$out/go/$m"
  git show "$release:$m/go.mod" >"$out/go/$m/go.mod" 2>/dev/null || { rm -r "$out/go/$m"; continue; }
  git show "$release:$m/go.sum" >"$out/go/$m/go.sum" 2>/dev/null || rm -f "$out/go/$m/go.sum"
  osv_args+=(-L "/work/$release/go/$m/go.mod")
done

# --- 3. Current data: KEV ---------------------------------------------------
curl -fsSL --retry 3 -o "$out/kev.json" "$KEV_URL" || die "could not download the KEV catalogue"
echo "KEV catalogue $(jq -r .catalogVersion "$out/kev.json"): $(jq -r .count "$out/kev.json") CVEs"

# --- 4. Scanners (containers, as this user, the work dir mounted) -----------
# Host network: on a dev machine Docker's bridge can be very slow (the
# Grype database is about 250 MB); the containers serve nothing.
scan() { # scan <image> <args...>
  docker run --rm --network host --user "$(id -u):$(id -g)" -v "$PWD/$WORK:/work" \
    -e HOME=/work/cache -e TMPDIR=/work/tmp -e GRYPE_DB_CACHE_DIR=/work/cache/grype \
    -e GRYPE_CHECK_FOR_APP_UPDATE=false "$@"
}
scan "$GRYPE_IMAGE" db update
grype_version=$(scan "$GRYPE_IMAGE" version -o json | jq -r .version)
grype_db=$(scan "$GRYPE_IMAGE" db status -o json | jq -r .built)
osv_json=
if (( ${#osv_args[@]} )); then
  # Exit code 1 means "vulnerabilities found": only 2 and up are errors
  scan "$OSV_IMAGE" scan source --format json --output-file "/work/$release/osv.json" "${osv_args[@]}" ||
    (( $? == 1 )) || die "OSV-Scanner failed"
  osv_json=$out/osv.json
fi
osv_version=$(scan "$OSV_IMAGE" --version | sed -n 's/^osv-scanner version: //p')
scanners=$(jq -nc --arg g "$grype_version" --arg d "$grype_db" --arg o "$osv_version" \
  '{grype: $g, grype_db: $d, osv_scanner: $o}')

kev_total=0
for v in "${variants[@]}"; do
  echo "=== $v ==="
  sbom=$(ls "$out"/download/demo-ota-rpi4-"$v"-sbom_*.spdx.tar.zst)
  mkdir -p "$out/$v/spdx"
  tar --zstd -xf "$sbom" -C "$out/$v/spdx"
  python3 scripts/sbom-merge.py "$out/$v/spdx" "$out/$v/recipes.spdx.json"
  rm -r "$out/$v/spdx"
  scan "$GRYPE_IMAGE" "sbom:/work/$release/$v/recipes.spdx.json" --by-cve -o json \
    --file "/work/$release/$v/grype.json"
  python3 scripts/sbom-rescan-report.py --release "$release" --variant "$v" \
    --grype "$out/$v/grype.json" ${osv_json:+--osv "$osv_json"} --kev "$out/kev.json" \
    --kernel-status "$out/kernel-cve-status.inc" --scanners "$scanners" \
    --json "$out/demo-ota-rpi4-$v-rescan_$release.json" \
    --markdown "$out/demo-ota-rpi4-$v-rescan_$release.md"
  summary <"$out/demo-ota-rpi4-$v-rescan_$release.md"
  counts=$(jq -c .counts "$out/demo-ota-rpi4-$v-rescan_$release.json")
  echo "$v: $counts"
  kev_total=$(( kev_total + $(jq .kev <<<"$counts") ))
done

rm -rf "$out/download"/*.spdx.tar.zst "$WORK/tmp"
echo "Reports: $out/demo-ota-rpi4-*-rescan_$release.{json,md}"
(( kev_total == 0 )) && exit 0

# --- 5. KEV: an issue anyone watching the repository is notified of --------
kev_issue() {
  local title="Actively exploited CVEs in $release" body=$out/kev-issue.md run= number
  [[ -n ${GITHUB_RUN_ID:-} ]] &&
    run="$GITHUB_SERVER_URL/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  {
    echo "The SBOM re-scan of $release on $(date -u +'%Y-%m-%d %H:%MZ') found components in"
    echo "CISA's Known Exploited Vulnerabilities catalogue $(jq -r .catalogVersion "$out/kev.json")."
    echo "These are actively exploited: fix them in a new release (docs/releasing.md,"
    echo "\"Re-scan of released SBOMs\")."
    echo
    echo "| CVE | Component | Version | Fixed in | Added to KEV | Variants |"
    echo "|---|---|---|---|---|---|"
    jq -rs '[.[] | .variant as $v | .findings[] | select(.kev) | . + {variant: $v}]
      | group_by(.id + .component)[]
      | "| [\(.[0].id)](https://nvd.nist.gov/vuln/detail/\(.[0].id)) | \(.[0].component) | \(.[0].version) | \(.[0].fixed_in // "-" | if . == "" then "-" else . end) | \(.[0].kev.dateAdded) | \(map(.variant) | join(", ")) |"' \
      "$out"/demo-ota-rpi4-*-rescan_"$release".json
    echo
    [[ -n $run ]] && echo "Run, with the full reports as an artifact: $run"
    echo
    echo "Opened by \`make sbom-rescan\`; each later run with a KEV match comments here."
    echo "Close this issue when the release that fixes them is out and its re-scan passes."
  } >"$body"
  number=$(gh issue list --state open --label security --search "in:title \"$title\"" \
    --json number,title | jq -r --arg t "$title" '[.[] | select(.title == $t)][0].number // empty')
  if [[ -n $number ]]; then
    gh issue comment "$number" --body-file "$body" >/dev/null
    echo "Commented on the open KEV issue #$number"
  else
    gh issue create --title "$title" --label security --body-file "$body"
  fi
}
if [[ ${SBOM_RESCAN_ISSUE:-} == true ]]; then
  kev_issue || echo "::error::Could not open or comment on the KEV issue"
fi
kev_cves=$(jq -rs '[.[].findings[] | select(.kev) | .id] | unique | join(", ")' \
  "$out"/demo-ota-rpi4-*-rescan_"$release".json)
die "actively exploited (CISA KEV) in $release: $kev_cves. See the summary."
