#!/usr/bin/env bash
# Start one Yocto build on an ephemeral on-demand builder (infra/build), stream
# its log, wait for it to end and exit with the build's exit code.
# Run on the GitHub runner by make build-remote, with the build role of the
# same kind (demo-ota-build or demo-ota-build-branch).
#
#   scripts/build-remote.sh main|branch
#
# Environment:
#   BUILD_COMMIT          full SHA to build; must be on GitHub (default: HEAD)
#   BUILD_BRANCH          branch name for the build-info file (default: current)
#   BUILD_VARIANTS        image variants to build, in this order (#23; default
#                         "green blue red", make build-remote: VARIANTS)
#   RED_MODE              how the red image is broken: app or boot (default app)
#   AWS_ARTIFACTS_BUCKET  artifacts bucket (repository variable)
#   AWS_REGION            default eu-north-1
#   GITHUB_STEP_SUMMARY   if set (in Actions), the job summary is written there,
#                         with the CVE summary of each variant (#24)
#
# The builder writes <prefix>/<stamp>/runs/<instance ID>/build.log while it
# runs and status.json when it ends (scripts/build-host.sh). The stamp
# (scripts/build-stamp.sh) reaches the builder as the instance tag
# BuildStamp: it uploads the log before it has cloned the repo. No status.json
# after the instance has gone means it hit the time limit or the launcher
# failed; the console output and the state reason are shown then.
set -euo pipefail

kind=${1:-}
case $kind in
  main)   template=demo-ota-build;        prefix=builds ;;
  branch) template=demo-ota-build-branch; prefix=branches ;;
  *) echo "Usage: $0 main|branch (BUILD_KIND)" >&2; exit 2 ;;
esac

region=${AWS_REGION:-eu-north-1}
bucket=${AWS_ARTIFACTS_BUCKET:?Set AWS_ARTIFACTS_BUCKET (the artifacts bucket)}
commit=${BUILD_COMMIT:-$(git rev-parse HEAD)}
branch=${BUILD_BRANCH:-$(git rev-parse --abbrev-ref HEAD)}
run_url=""
[[ -n ${GITHUB_RUN_ID:-} ]] && run_url="${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "BUILD_COMMIT must be a full commit SHA, not '$commit'." >&2; exit 2; }
read -ra variant_list <<<"${BUILD_VARIANTS:-green blue red}"
variants="${variant_list[*]}" # one space between names
red_mode=${RED_MODE:-app}
[[ $variants =~ ^(green|blue|red)( (green|blue|red))*$ ]] \
  || { echo "BUILD_VARIANTS must name green, blue or red, not '$variants'." >&2; exit 2; }
[[ $red_mode =~ ^(app|boot)$ ]] || { echo "RED_MODE must be app or boot, not '$red_mode'." >&2; exit 2; }
stamp=$("$(dirname "$0")/build-stamp.sh" "$commit" "$kind")

# Allowed by the build roles (bootstrap: build_instance_types), cheapest
# first, tried in this order when on-demand capacity is short
instance_types=(c6i.4xlarge c7i.4xlarge c7a.4xlarge)
poll=30

ec2() { aws ec2 --region "$region" "$@"; }
s3api() { aws s3api --region "$region" "$@"; }

summary() { [[ -n ${GITHUB_STEP_SUMMARY:-} ]] && cat >>"$GITHUB_STEP_SUMMARY" || true; }

# --- Launch -----------------------------------------------------------------
# The build roles require Project and BuildKind in the request; the
# launcher reads BuildCommit, build-host.sh BuildStamp, BuildBranch, BuildRun,
# BuildVariants and BuildRedMode
tag_spec=$(jq -nc --arg kind "$kind" --arg name "$template" --arg commit "$commit" \
  --arg stamp "$stamp" --arg branch "$branch" --arg run "$run_url" \
  --arg variants "$variants" --arg red_mode "$red_mode" \
  '[{ResourceType: "instance", Tags: ([
      {Key: "Project", Value: "demoOTA"}, {Key: "BuildKind", Value: $kind},
      {Key: "Name", Value: $name}, {Key: "BuildCommit", Value: $commit},
      {Key: "BuildStamp", Value: $stamp},
      {Key: "BuildBranch", Value: $branch}, {Key: "BuildRun", Value: $run},
      {Key: "BuildVariants", Value: $variants}, {Key: "BuildRedMode", Value: $red_mode}
    ] | map(select(.Value != "")))}]')

instance=""
for type in "${instance_types[@]}"; do
  echo "Starting a $kind builder ($type, on-demand) for $commit, variants $variants (red: $red_mode) ..."
  if out=$(ec2 run-instances --launch-template "LaunchTemplateName=$template" \
      --instance-type "$type" --tag-specifications "$tag_spec" \
      --query 'Instances[0].InstanceId' --output text 2>&1); then
    instance=$out
    break
  fi
  echo "$out" >&2
  case $out in
    *InsufficientInstanceCapacity*|*Unsupported*)
      echo "No on-demand capacity for $type, trying the next type." >&2 ;;
    *VcpuLimitExceeded*|*InstanceLimitExceeded*)
      echo "On-demand vCPU quota reached (L-1216C47A, 24 vCPUs, shared with demoKubernetesCluster): a builder needs 16, and another builder or demoKubernetesCluster instances are using more than 8." >&2
      exit 1 ;;
    *) exit 1 ;;
  esac
done
[[ -n $instance ]] || { echo "No on-demand capacity for any of: ${instance_types[*]}" >&2; exit 1; }
echo "Builder $instance ($type) started."

run_key="$prefix/$stamp/runs/$instance"
outputs="s3://$bucket/$prefix/$stamp/"

# --- Wait, streaming the log --------------------------------------------------
offset=0
chunk=$(mktemp)
trap 'rm -f "$chunk"' EXIT

stream_log() { # print what was added to build.log since the last call
  local size
  size=$(s3api head-object --bucket "$bucket" --key "$run_key/build.log" \
    --query ContentLength --output text 2>/dev/null) || return 0
  ((size > offset)) || return 0
  s3api get-object --bucket "$bucket" --key "$run_key/build.log" \
    --range "bytes=$offset-$((size - 1))" "$chunk" >/dev/null || return 0
  cat "$chunk"
  offset=$size
}

state() {
  ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].State.Name' --output text
}

start=$SECONDS
while :; do
  stream_log
  s=$(state) || s=unknown # a failed poll is retried, not fatal
  [[ $s == shutting-down || $s == terminated ]] && break
  sleep "$poll"
done
stream_log
elapsed=$((SECONDS - start))

# --- Result ------------------------------------------------------------------
status=$(mktemp)
if ! s3api get-object --bucket "$bucket" --key "$run_key/status.json" "$status" >/dev/null 2>&1; then
  reason=$(ec2 describe-instances --instance-ids "$instance" \
    --query 'Reservations[0].Instances[0].StateReason.Message' --output text 2>/dev/null || true)
  echo "::error::The builder ended without a result (state reason: ${reason:-unknown}): time limit or launcher error."
  echo "--- console output of $instance ---"
  ec2 get-console-output --instance-id "$instance" --latest --query Output --output text 2>/dev/null \
    || echo "(no console output)"
  summary <<EOF
### Build failed: no result

| | |
|---|---|
| Build kind | \`$kind\` |
| Commit | \`$commit\` |
| Builder | \`$instance\` (\`$type\`) |
| Reason | ${reason:-unknown} |
EOF
  exit 1
fi

rc=$(jq -r .exit_code "$status")
versions=$(jq -r '.versions // {} | to_entries | map("\(.key) \(.value)") | join(", ")' "$status")
failed=$(jq -r '.failed_step // empty' "$status")
times=$(jq -r '.seconds | to_entries | map("\(.key) \(.value / 60 | floor) min \(.value % 60) s") | join(", ")' "$status")
echo
echo "Build $([[ $rc == 0 ]] && echo succeeded || echo "failed in step '$failed'") after $((elapsed / 60)) min: $versions"
echo "Step times: $times"
echo "Outputs: $outputs   Log: s3://$bucket/$run_key/build.log"

summary <<EOF
### Build $([[ $rc == 0 ]] && echo succeeded || echo failed)

| | |
|---|---|
| Build kind | \`$kind\` |
| Versions | $versions |
| Red failure mode | \`$red_mode\` |
| Commit | \`$commit\` (\`$branch\`) |
| Outputs | \`$outputs\` |
| Log | \`s3://$bucket/$run_key/build.log\` |
| Builder | \`$instance\` (\`$type\`) |
| Total time | $((elapsed / 60)) min |
| Step times | $times |
$([[ $rc == 0 ]] || echo "| Failed step | $failed |")
EOF

# A short CVE summary of each variant (#24), from its CVE report: counts by
# severity and recipe, the CVE_SUMMARY_MAX highest-scored CVEs and where the
# builder's full summary is. GitHub drops a job summary over 1 MB, and an
# image's list runs to thousands of CVEs (the kernel's).
CVE_SUMMARY_MAX=20
if [[ $rc == 0 ]]; then
  for colour in "${variant_list[@]}"; do
    dir="$prefix/$stamp/$colour"
    report="$dir/$("$(dirname "$0")/build-stamp.sh" "$commit" "$kind" "$colour-cve").json"
    full="$dir/$("$(dirname "$0")/build-stamp.sh" "$commit" "$kind" "$colour-cve-summary").md"
    if s3api get-object --bucket "$bucket" --key "$report" "$chunk" >/dev/null 2>&1 &&
      python3 "$(dirname "$0")/cve-summary.py" --max-cves "$CVE_SUMMARY_MAX" --full "s3://$bucket/$full" \
        "$chunk" "CVE report: $colour ($(jq -r --arg c "$colour" '.versions[$c] // empty' "$status"))" >"$chunk.md"; then
      echo "CVE summary of $colour: s3://$bucket/$full"
      summary <"$chunk.md"
    else
      echo "::warning::No CVE report of $colour at s3://$bucket/$report"
    fi
  done
  rm -f "$chunk.md"
fi
exit "$rc"
