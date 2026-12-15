#!/usr/bin/env bash
# Releases (#98, docs/releasing.md): one step per command, each called by a
# make target in the Release workflow.
#
#   check            the version and the run are consistent (no AWS)
#   find-build       the newest complete main build that is current for
#                    RELEASE_COMMIT, or nothing: then the workflow builds
#                    (role demo-ota-release)
#   collect          download the build's release artefacts, check each
#                    against its build-info file (role demo-ota-release)
#   readme-pdf       README.md as PDF (pandoc + headless Chrome)
#   presentation-pdf the presentation variants as PDF, made from the
#                    Markdown and the templates (scripts/presentation.py +
#                    LibreOffice)
#   manifest         the release manifest and the GitHub release notes
#   upload           everything to release/R<x.y.z>/, new objects only,
#                    each locked in governance mode (role demo-ota-release)
#   tag              the annotated tag R<x.y.z> on RELEASE_COMMIT
#   github-release   the GitHub release of the tag, with the files that
#                    may be public
#   tag-ruleset      create the ruleset that protects R* tags (repo admin,
#                    once)
#
# Environment:
#   RELEASE_VERSION       x.y.z (check, collect ... github-release)
#   RELEASE_COMMIT        the commit to tag (default HEAD)
#   RELEASE_BUILD_COMMIT  the commit whose main build is released
#                         (collect, manifest; default RELEASE_COMMIT)
#   RELEASE_DIR           local folder (default build/release)
#   AWS_ARTIFACTS_BUCKET  the artifacts bucket (find-build, collect, upload)
#   GITHUB_REF, GITHUB_REPOSITORY, GITHUB_SERVER_URL, GITHUB_RUN_ID: set
#                         by GitHub Actions; check requires refs/heads/main
#                         when GITHUB_ACTIONS is set
#   GH_TOKEN              tag, github-release, check (Build runs of the
#                         commit), tag-ruleset
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STAMP_SH="$REPO_ROOT/scripts/build-stamp.sh"
DIR=${RELEASE_DIR:-build/release}
# The variants that are released: blue is the update (signed bundle), green
# the SD card image a device starts from (docs/releasing.md)
RELEASE_VARIANTS=(green blue)
LIFECYCLE_RULE=expire-releases # infra/storage: the retention days
TAG_PREFIX=R

die() { echo "release: $*" >&2; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c not found"; done; }

version() {
  local v=${RELEASE_VERSION:-}
  [[ $v =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] \
    || die "version must be x.y.z (digits, no leading zeros, no R), not '$v'"
  echo "$v"
}
tag_name() { echo "$TAG_PREFIX$(version)"; }
commit_of() { # commit_of <rev>: full SHA
  git -C "$REPO_ROOT" rev-parse --verify --quiet "$1^{commit}" || die "unknown commit '$1'"
}
release_commit() { commit_of "${RELEASE_COMMIT:-HEAD}"; }
build_commit() { commit_of "${RELEASE_BUILD_COMMIT:-${RELEASE_COMMIT:-HEAD}}"; }
bucket() { [[ -n ${AWS_ARTIFACTS_BUCKET:-} ]] || die "set AWS_ARTIFACTS_BUCKET"; echo "$AWS_ARTIFACTS_BUCKET"; }
prefix() { echo "release/$(tag_name)"; }
run_url() {
  [[ -n ${GITHUB_RUN_ID:-} ]] && echo "${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  return 0
}

# Tags R<x.y.z> on the remote, sorted by version, one per line, without R
remote_versions() {
  git -C "$REPO_ROOT" ls-remote --tags --refs origin "refs/tags/$TAG_PREFIX*" \
    | sed -n "s|.*refs/tags/$TAG_PREFIX\([0-9]*\.[0-9]*\.[0-9]*\)$|\1|p" | sort -V
}

# --- check ------------------------------------------------------------------
cmd_check() {
  local v tag commit newest runs
  v=$(version)
  tag=$(tag_name)
  commit=$(release_commit)
  if [[ -n ${GITHUB_ACTIONS:-} ]]; then
    [[ ${GITHUB_REF:-} == refs/heads/main ]] || die "releases are made from main only, not ${GITHUB_REF:-?}"
  fi
  git -C "$REPO_ROOT" fetch --quiet origin main
  git -C "$REPO_ROOT" merge-base --is-ancestor "$commit" origin/main \
    || die "$commit is not on main"
  if git -C "$REPO_ROOT" ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null; then
    die "tag $tag exists already: pick a new version"
  fi
  newest=$(remote_versions | tail -n 1)
  if [[ -n $newest ]]; then
    [[ $(printf '%s\n%s\n' "$newest" "$v" | sort -V | tail -n 1) == "$v" && $v != "$newest" ]] \
      || die "$v is not higher than the newest release $TAG_PREFIX$newest"
  fi
  # A Build of the commit that is still running would race the release's
  # own build for the one build slot: wait for it
  if [[ -n ${GH_TOKEN:-} ]]; then
    runs=$(gh run list --workflow build.yml --commit "$commit" --json status \
      --jq '[.[] | select(.status != "completed")] | length')
    ((runs == 0)) || die "a Build run of $commit is still running: start the release when it has finished"
  fi
  echo "Release $tag of $commit: version is new and higher than ${newest:+$TAG_PREFIX$newest}${newest:-any release so far}."
}

# --- find-build ---------------------------------------------------------------
# The paths that start a main build: the Build workflow's on.push.paths,
# the one place they are listed
image_paths() {
  python3 - "$REPO_ROOT/.github/workflows/build.yml" <<'EOF'
import re, sys
lines = open(sys.argv[1]).read().splitlines()
out, inside = [], False
for line in lines:
    if re.match(r"^    paths:\s*$", line):
        inside = True
        continue
    if inside:
        m = re.match(r'^      - "?([^"]+?)"?\s*$', line)
        if not m:
            break
        out.append(m.group(1))
if not out:
    sys.exit("release: no on.push.paths in " + sys.argv[1])
print("\n".join(out))
EOF
}

info_key() { # info_key <commit> <variant>
  echo "builds/$("$STAMP_SH" "$1" main)/$2/$("$STAMP_SH" "$1" main "$2-build-info").json"
}

# A main build of <commit> is complete when blue's bundle is signed and
# green's SD card image has the fleet's data (build-info files)
build_complete() { # build_complete <commit>
  local c=$1 b tmp card
  b=$(bucket)
  tmp=$(mktemp -d)
  # shellcheck disable=SC2064
  trap "rm -rf -- '$tmp'" RETURN
  aws s3 cp --only-show-errors "s3://$b/$(info_key "$c" blue)" "$tmp/blue.json" 2>/dev/null || return 1
  aws s3 cp --only-show-errors "s3://$b/$(info_key "$c" green)" "$tmp/green.json" 2>/dev/null || return 1
  card=$("$STAMP_SH" "$c" main green-sdcard).wic.xz
  jq -e '.signed_bundle.sha256' "$tmp/blue.json" >/dev/null || return 1
  jq -e --arg f "$card" '.files[$f].sha256' "$tmp/green.json" >/dev/null || return 1
}

cmd_find_build() {
  local head c n=0 paths=()
  need aws jq python3
  head=$(release_commit)
  # A missing build and missing access look the same below: fail on the
  # latter here instead of building for nothing
  aws s3 ls "s3://$(bucket)/builds/" >/dev/null || die "can't list s3://$(bucket)/builds/"
  while IFS= read -r p; do paths+=(":(glob)$p"); done < <(image_paths)
  while IFS= read -r c; do
    # Older commits than the last change of an image path can't be current
    git -C "$REPO_ROOT" diff --quiet "$c" "$head" -- "${paths[@]}" || break
    if build_complete "$c"; then
      echo "Current build: $c ($("$STAMP_SH" "$c" main)), $n commit(s) before $head" >&2
      echo "$c"
      return 0
    fi
    n=$((n + 1))
  done < <(git -C "$REPO_ROOT" rev-list --first-parent --max-count=200 "$head")
  echo "No complete main build is current for $head: the release builds it first" >&2
}

# --- collect -----------------------------------------------------------------
# The artefacts of a variant, relative to its folder in builds/<stamp>/
artefacts_of() { # artefacts_of <commit> <variant>
  local c=$1 v=$2
  n() { "$STAMP_SH" "$c" main "$1"; }
  n "$v-build-info" | sed 's/$/.json/'
  n "$v-sbom" | sed 's/$/.spdx.tar.zst/'
  n "$v-cve" | sed 's/$/.json/'
  n "$v-cve-summary" | sed 's/$/.md/'
  case $v in
    blue) n blue-bundle | sed 's/$/.raucb/' ;;
    green) n green-sdcard | sed 's/$/.wic.xz/'; n green-sdcard | sed 's/$/.wic.bmap/' ;;
  esac
}

cmd_collect() {
  local c b stamp v info f want got
  need aws jq sha256sum
  version >/dev/null
  c=$(build_commit)
  b=$(bucket)
  stamp=$("$STAMP_SH" "$c" main)
  build_complete "$c" || die "the main build of $c ($stamp) is missing or not complete"
  rm -rf "$DIR" && mkdir -p "$DIR/files"
  for v in "${RELEASE_VARIANTS[@]}"; do
    info=$("$STAMP_SH" "$c" main "$v-build-info").json
    while IFS= read -r f; do
      aws s3 cp --only-show-errors "s3://$b/builds/$stamp/$v/$f" "$DIR/files/$f"
      [[ $f == "$info" ]] && continue
      want=$(jq -r --arg f "$f" '.files[$f].sha256 // empty' "$DIR/files/$info")
      [[ -n $want ]] || die "$f is not in $info"
      got=$(sha256sum "$DIR/files/$f" | cut -d' ' -f1)
      [[ $got == "$want" ]] || die "$f: sha256 $got, but $info says $want"
      echo "ok  $v/$f (sha256 $got)"
    done < <(artefacts_of "$c" "$v")
    [[ $(jq -r .commit "$DIR/files/$info") == "$c" ]] || die "$info is not the one of $c"
  done
}

# --- readme-pdf ----------------------------------------------------------------
chrome() {
  local c
  for c in google-chrome google-chrome-stable chromium chromium-browser; do
    command -v "$c" >/dev/null && { echo "$c"; return 0; }
  done
  die "no Chrome or Chromium found"
}

cmd_readme_pdf() {
  local tag commit html pdf
  need pandoc
  tag=$(tag_name)
  commit=$(release_commit)
  mkdir -p "$DIR/files"
  html="$DIR/README.html"
  pdf="$DIR/files/demo-ota-README_$tag.pdf"
  # The draw.io pictures (docs/*.drawio.svg) are embedded in the HTML
  (cd "$REPO_ROOT" && pandoc README.md --from gfm --standalone --embed-resources \
    --metadata pagetitle="demoOTA README, release $tag" \
    --css "$REPO_ROOT/scripts/release-readme.css" \
    --include-before-body <(printf '<p class="release">Release %s, commit %s</p>\n' "$tag" "$commit") \
    --output -) >"$html"
  "$(chrome)" --headless --no-sandbox --disable-gpu --no-pdf-header-footer \
    --print-to-pdf="$pdf" "file://$(realpath "$html")" 2>/dev/null
  [[ -s $pdf ]] || die "no PDF written"
  echo "Wrote $pdf"
}

# --- presentation-pdf ----------------------------------------------------------
cmd_presentation_pdf() {
  local tag
  tag=$(tag_name)
  # One PDF per template, demo-ota-presentation_<n>_R<x.y.z>.pdf. The title
  # slide shows the release tag (make presentation: the build stamp) and the
  # date of the released commit; the script checks both in every PDF
  "$REPO_ROOT/scripts/presentation.py" --stamp "$tag" --suffix "_$tag" --pdf "$DIR/files" \
    "$REPO_ROOT/docs/presentation/demo-ota.md" "$DIR/presentation"
  compgen -G "$DIR/files/demo-ota-presentation_*_$tag.pdf" >/dev/null || die "no PDF written"
}

# --- manifest ------------------------------------------------------------------
# Files that go onto the GitHub release (the repo is public): no SD card
# image (the fleet's Wi-Fi and the claim key are in its data partition), no
# bundle, no build-info files
public() { [[ $1 =~ (-sbom_.*\.spdx\.tar\.zst|-cve-summary_.*\.md|README_.*\.pdf|presentation_.*\.pdf|-release-manifest_.*\.json)$ ]]; }

retention_days() {
  aws s3api get-bucket-lifecycle-configuration --bucket "$(bucket)" \
    --query "Rules[?ID=='$LIFECYCLE_RULE'].Expiration.Days | [0]" --output text
}

cmd_manifest() {
  local tag commit c days until built manifest files f
  need jq sha256sum
  tag=$(tag_name)
  commit=$(release_commit)
  c=$(build_commit)
  days=${RELEASE_RETENTION_DAYS:-$(retention_days)}
  [[ $days =~ ^[1-9][0-9]*$ ]] || die "no retention days in the lifecycle rule $LIFECYCLE_RULE (got '$days')"
  until=$(date -u -d "+$days days" +%Y-%m-%dT%H:%M:%SZ)
  built=$([[ $c == "$commit" && ${RELEASE_BUILT:-} == true ]] && echo true || echo false)
  manifest="$DIR/files/demo-ota-release-manifest_$tag.json"
  rm -f "$manifest"
  files=$(cd "$DIR/files" && for f in *; do
    jq -n --arg f "$f" --arg sha "$(sha256sum "$f" | cut -d' ' -f1)" \
      --argjson public "$(public "$f" && echo true || echo false)" \
      '{file: $f, sha256: $sha, on_github_release: $public}'
  done | jq -s .)
  jq -n --arg tag "$tag" --arg version "$(version)" --arg commit "$commit" \
    --arg bcommit "$c" --arg stamp "$("$STAMP_SH" "$c" main)" --argjson built "$built" \
    --arg bucket "$(bucket)" --arg prefix "$(prefix)/" --arg until "$until" \
    --argjson days "$days" --arg run "$(run_url)" \
    --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --argjson files "$files" \
    '{release: $tag, version: $version, commit: $commit,
      build: {commit: $bcommit, stamp: $stamp, built_for_this_release: $built,
              source: ("s3://" + $bucket + "/builds/" + $stamp + "/")},
      location: ("s3://" + $bucket + "/" + $prefix),
      retention: {days: $days, object_lock: "GOVERNANCE", retain_until: $until},
      presentations: [$files[].file | select(startswith("demo-ota-presentation_"))],
      released_at: $at, workflow_run: $run, files: $files}' >"$manifest"
  cat "$manifest"
  # The GitHub release's notes; GitHub appends its generated changelog
  jq -r '"Release **\(.release)** of commit \(.commit).\n",
    "- Image build: \(.build.stamp) (commit \(.build.commit)\(if .build.built_for_this_release then ", built for this release" else "" end))",
    "- Artefacts: `\(.location)`, locked until \(.retention.retain_until) (\(.retention.days) days, Object Lock in governance mode)",
    "- Presentation, one PDF per variant (docs/presentation): \(.presentations | map("`\(.)`") | join(", "))",
    "- The SD card image and the signed bundle are in S3 only: the card has the fleet'"'"'s Wi-Fi and the provisioning claim in its data partition.\n",
    "| File | SHA-256 | Here |", "|---|---|---|",
    (.files[] | "| `\(.file)` | `\(.sha256)` | \(if .on_github_release then "yes" else "S3 only" end) |"),
    "| `demo-ota-release-manifest_\(.release).json` | in the asset | yes |"' \
    "$manifest" >"$DIR/notes.md"
}

# --- upload ------------------------------------------------------------------
cmd_upload() {
  local tag b p until f key have sha manifest files=()
  need aws jq openssl
  tag=$(tag_name)
  b=$(bucket)
  p=$(prefix)
  manifest=demo-ota-release-manifest_$tag.json
  until=$(jq -r .retention.retain_until "$DIR/files/$manifest")
  # The manifest last: a release with a manifest is complete
  for f in "$DIR"/files/*; do
    [[ ${f##*/} == "$manifest" ]] || files+=("${f##*/}")
  done
  for f in "${files[@]}" "$manifest"; do
    key="$p/$f"
    sha=$(openssl dgst -sha256 -binary "$DIR/files/$f" | base64)
    have=$(aws s3api head-object --bucket "$b" --key "$key" --checksum-mode ENABLED \
      --query ChecksumSHA256 --output text 2>/dev/null || true)
    if [[ -n $have ]]; then
      # A re-run: the manifest differs (time), everything else must match
      if [[ $f == *-release-manifest_* ]]; then
        echo "kept  $key (the release is complete already)"
      elif [[ $have == "$sha" ]]; then
        echo "kept  $key (same SHA-256)"
      else
        die "$key exists with another SHA-256: not overwritten"
      fi
      continue
    fi
    aws s3api put-object --bucket "$b" --key "$key" --body "$DIR/files/$f" \
      --if-none-match '*' --checksum-algorithm SHA256 --checksum-sha256 "$sha" \
      --object-lock-mode GOVERNANCE --object-lock-retain-until-date "$until" >/dev/null
    echo "put   $key (locked until $until)"
  done
}

# --- tag, github-release -------------------------------------------------------
cmd_tag() {
  local tag commit have
  tag=$(tag_name)
  commit=$(release_commit)
  have=$(git -C "$REPO_ROOT" ls-remote --tags origin "refs/tags/$tag^{}" | cut -f1)
  if [[ -n $have ]]; then
    [[ $have == "$commit" ]] || die "tag $tag exists on $have, not on $commit"
    echo "Tag $tag exists on $commit already"
    return 0
  fi
  git -C "$REPO_ROOT" -c user.name="github-actions[bot]" \
    -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    tag -a "$tag" -m "Release $tag" -m "Artefacts: s3://$(bucket)/$(prefix)/" ${GITHUB_RUN_ID:+-m "Workflow run: $(run_url)"} "$commit"
  git -C "$REPO_ROOT" push origin "refs/tags/$tag"
  echo "Tagged $commit as $tag"
}

cmd_github_release() {
  local tag assets=() f
  need gh
  tag=$(tag_name)
  if gh release view "$tag" >/dev/null 2>&1; then
    echo "GitHub release $tag exists already"
    return 0
  fi
  for f in "$DIR"/files/*; do public "$(basename "$f")" && assets+=("$f"); done
  gh release create "$tag" --verify-tag --title "Release $tag" \
    --notes-file "$DIR/notes.md" --generate-notes "${assets[@]}"
}

# --- tag-ruleset -----------------------------------------------------------------
RULESET_NAME="Protect release tags"
cmd_tag_ruleset() {
  local repo
  need gh
  repo=$(gh repo view --json nameWithOwner --jq .nameWithOwner)
  if gh api "repos/$repo/rulesets" --jq '.[].name' | grep -qxF "$RULESET_NAME"; then
    echo "Ruleset '$RULESET_NAME' exists already"
    return 0
  fi
  # Creating a tag stays allowed (the Release workflow); moving or deleting
  # one doesn't, for anybody
  gh api --method POST "repos/$repo/rulesets" --input - <<EOF
{
  "name": "$RULESET_NAME",
  "target": "tag",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/tags/$TAG_PREFIX*"], "exclude": []}},
  "rules": [{"type": "deletion"}, {"type": "update"}, {"type": "non_fast_forward"}],
  "bypass_actors": []
}
EOF
  echo
  echo "Created ruleset '$RULESET_NAME' for refs/tags/$TAG_PREFIX*"
}

case ${1:-} in
  check) cmd_check ;;
  find-build) cmd_find_build ;;
  collect) cmd_collect ;;
  readme-pdf) cmd_readme_pdf ;;
  presentation-pdf) cmd_presentation_pdf ;;
  manifest) cmd_manifest ;;
  upload) cmd_upload ;;
  tag) cmd_tag ;;
  github-release) cmd_github_release ;;
  tag-ruleset) cmd_tag_ruleset ;;
  *) die "usage: $0 check|find-build|collect|readme-pdf|presentation-pdf|manifest|upload|tag|github-release|tag-ruleset" ;;
esac
