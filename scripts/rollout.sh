#!/usr/bin/env bash
# Fleet rollouts (#75, docs/rollout.md) and rollbacks (#76): a signed
# bundle of a main build, or a switch back to the other slot, as an AWS
# IoT job. One step per command, each called by a make target in the
# Rollout or the Rollback workflow.
#
#   create    create the install job for ROLLOUT_GROUP (canary or fleet):
#             job document from the variant's build-info file, pre-signed
#             URL, abort on any failure, in-progress timeout
#   rollback  create the rollback job for ROLLBACK_GROUP (canary, regular
#             or fleet) or ROLLBACK_THING (one device): abort on any
#             failure, in-progress timeout
#   wait      wait until job ROLLOUT_JOB_ID (a rollout or a rollback) is
#             done; after ROLLOUT_WAIT_MINUTES cancel it. Exit 0 only if it
#             completed and every device succeeded
#   summary   the job and one line per device (status, from and to version,
#             reason) as Markdown, for the workflow summary
#
# Environment:
#   ROLLOUT_JOB_ID        job ID, demo-ota-rollout-<letters, digits, -, _>
#                         (create: default demo-ota-rollout-<UTC time>-<group>);
#                         wait and summary take demo-ota-rollback-... too
#   ROLLBACK_JOB_ID       job ID, demo-ota-rollback-<letters, digits, -, _>
#                         (rollback: default demo-ota-rollback-<UTC time>)
#   ROLLOUT_GROUP         canary or fleet: thing group demo-ota-<group> (create)
#   ROLLBACK_GROUP        canary, regular or fleet: thing group
#                         demo-ota-<group> (rollback)
#   ROLLBACK_THING        a device's thing, demo-ota-<serial number> (rollback;
#                         exactly one of ROLLBACK_GROUP and ROLLBACK_THING)
#   BUILD_STAMP           a main build, e.g. 2026-12-10_1435Z_d06035e (create)
#   ROLLOUT_VARIANT       green, blue, red-app-init, red-app-run, red-boot
#                         (create; make sets it from VARIANT=...)
#   GITHUB_REF            in GitHub Actions, create and rollback require
#                         refs/heads/main
#   ROLLOUT_STARTED_BY    who started it, into the job description
#                         (create, rollback; default GITHUB_ACTOR, else $USER)
#   ROLLOUT_WAIT_MINUTES  wait at most this long, then cancel (wait; default 45)
#   ROLLOUT_POLL_SECONDS  between two looks at the job (wait; default 20)
#   AWS_REGION            default eu-north-1
#   AWS_ARTIFACTS_BUCKET  default demo-ota-artifacts-<account ID>
#   FLEET_JOBS_PRESIGN_ROLE_ARN  default role demo-ota-jobs-presign of the account
set -euo pipefail

PREFIX=demo-ota
JOB_PREFIX=$PREFIX-rollout-
ROLLBACK_PREFIX=$PREFIX-rollback-
VARIANTS=(green blue red-app-init red-app-run red-boot)
GROUPS_ALLOWED=(canary fleet)
ROLLBACK_GROUPS=(canary regular fleet)
# Abort on any failed, rejected or timed-out execution. AWS documents the
# threshold both as "met" and as "exceeded": 0 could cancel a job after
# its first success, so the smallest value above 0 (two decimals).
ABORT_THRESHOLD=0.01
# The agent gives the health check 20 minutes after the reboot, plus the
# download and install (docs/fleet-jobs.md); a rollback has no download
IN_PROGRESS_TIMEOUT_MINUTES=30
# IoT Jobs re-signs the URL each time it hands the job to a device
PRESIGN_EXPIRES_SEC=3600
POLL_SECONDS=${ROLLOUT_POLL_SECONDS:-20}

REGION=${AWS_REGION:-eu-north-1}
export AWS_REGION=$REGION

die() { echo "rollout: $*" >&2; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c not found"; done; }
iot() { aws iot --region "$REGION" "$@"; }
account_id() { aws sts get-caller-identity --query Account --output text; }
one_of() { # one_of <value> <allowed...>
  local v=$1; shift
  local a; for a in "$@"; do [[ $v == "$a" ]] && return 0; done
  return 1
}

# job_id <variable> <prefix>...: the job ID in the variable, one of the
# prefixes, then letters, digits, - or _
job_id() {
  local var=$1; shift
  local id=${!var:-} p
  if (( ${#id} <= 64 )); then
    for p in "$@"; do
      [[ $id =~ ^${p}[A-Za-z0-9_-]+$ ]] && { echo "$id"; return 0; }
    done
  fi
  local want=""
  for p in "$@"; do want+="${want:+ or }$p<letters, digits, - or _>"; done
  die "$var must be $want (at most 64 characters), not '$id'"
}

on_main() {
  if [[ -n ${GITHUB_ACTIONS:-} ]]; then
    [[ ${GITHUB_REF:-} == refs/heads/main ]] || die "$1 run from main only, not ${GITHUB_REF:-?}"
  fi
}

started_by() {
  local run=""
  [[ -n ${GITHUB_RUN_ID:-} ]] && run=" in ${GITHUB_SERVER_URL:-https://github.com}/$GITHUB_REPOSITORY/actions/runs/$GITHUB_RUN_ID"
  echo "started by ${ROLLOUT_STARTED_BY:-${GITHUB_ACTOR:-${USER:-unknown}}}$run"
}

# Cancel the job on its first failed, rejected or timed-out execution
abort_config() {
  echo "{\"criteriaList\":[{\"failureType\":\"ALL\",\"action\":\"CANCEL\",\"thresholdPercentage\":$ABORT_THRESHOLD,\"minNumberOfExecutedThings\":1}]}"
}

# --- create -----------------------------------------------------------------
cmd_create() {
  need aws jq
  on_main rollouts
  local group=${ROLLOUT_GROUP:-} stamp=${BUILD_STAMP:-} variant=${ROLLOUT_VARIANT:-}
  one_of "$group" "${GROUPS_ALLOWED[@]}" || die "ROLLOUT_GROUP must be one of: ${GROUPS_ALLOWED[*]} (not '$group')"
  one_of "$variant" "${VARIANTS[@]}" || die "the variant (VARIANT=) must be one of: ${VARIANTS[*]} (not '$variant')"
  # Main builds only: branch builds (-branch) have no signed bundle
  [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{4}Z_[0-9a-f]{7}$ ]] \
    || die "BUILD_STAMP must be the stamp of a main build, e.g. 2026-12-10_1435Z_d06035e (not '$stamp')"
  [[ -n ${ROLLOUT_JOB_ID:-} ]] || ROLLOUT_JOB_ID="${JOB_PREFIX}$(date -u +%Y%m%dT%H%M%SZ)-$group"
  local id; id=$(job_id ROLLOUT_JOB_ID "$JOB_PREFIX")

  local acct bucket presign_role thing_group dir info_key
  acct=$(account_id)
  bucket=${AWS_ARTIFACTS_BUCKET:-$PREFIX-artifacts-$acct}
  presign_role=${FLEET_JOBS_PRESIGN_ROLE_ARN:-arn:aws:iam::$acct:role/$PREFIX-jobs-presign}
  thing_group="$PREFIX-$group"
  dir="builds/$stamp/$variant"
  info_key="$dir/demo-ota-rpi4-$variant-build-info_$stamp.json"

  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  aws s3 cp --only-show-errors "s3://$bucket/$info_key" "$tmp/info.json" \
    || die "no build-info file s3://$bucket/$info_key: is $stamp a main build with $variant?"

  local version file sha
  version=$(jq -r '.version // empty' "$tmp/info.json")
  file=$(jq -r '.signed_bundle.file // empty' "$tmp/info.json")
  sha=$(jq -r '.signed_bundle.sha256 // empty' "$tmp/info.json")
  [[ -n $file ]] || die "$info_key names no signed bundle: the build was not signed and published"
  [[ $file == "demo-ota-rpi4-$variant-bundle_$stamp.raucb" ]] || die "unexpected signed bundle '$file' in $info_key"
  [[ $sha =~ ^[0-9a-f]{64}$ ]] || die "malformed signed_bundle.sha256 in $info_key"
  [[ $version == *".$variant" ]] || die "version '$version' in $info_key is not one of variant $variant"

  # The job document of docs/fleet-jobs.md; IoT Jobs replaces the
  # placeholder with a pre-signed URL (role demo-ota-jobs-presign)
  jq -n --arg v "$version" --arg sha "$sha" \
    --arg url "\${aws:iot:s3-presigned-url:https://s3.$REGION.amazonaws.com/$bucket/$dir/$file}" \
    '{operation: "install", version: $v, url: $url, sha256: $sha}' > "$tmp/document.json"

  local description="Rollout of $version to $thing_group, $(started_by)"

  iot create-job \
    --job-id "$id" \
    --targets "arn:aws:iot:$REGION:$acct:thinggroup/$thing_group" \
    --target-selection SNAPSHOT \
    --document "file://$tmp/document.json" \
    --description "${description:0:2028}" \
    --presigned-url-config "roleArn=$presign_role,expiresInSec=$PRESIGN_EXPIRES_SEC" \
    --abort-config "$(abort_config)" \
    --timeout-config "inProgressTimeoutInMinutes=$IN_PROGRESS_TIMEOUT_MINUTES" \
    --tags "Key=Project,Value=demoOTA" "Key=BuildStamp,Value=$stamp" "Key=Variant,Value=$variant" \
    >/dev/null
  echo "Created job $id: $version to $thing_group"
  echo "  bundle s3://$bucket/$dir/$file (sha256 $sha)"
  echo "  $description"
}

# --- rollback ---------------------------------------------------------------
# Each device switches to its other slot if RAUC sees it as good, and
# reports after the health check (docs/fleet-jobs.md)
cmd_rollback() {
  need aws
  on_main rollbacks
  local group=${ROLLBACK_GROUP:-} thing=${ROLLBACK_THING:-} target name
  if [[ -n $group && -z $thing ]]; then
    one_of "$group" "${ROLLBACK_GROUPS[@]}" || die "ROLLBACK_GROUP must be one of: ${ROLLBACK_GROUPS[*]} (not '$group')"
    target=thinggroup name=$PREFIX-$group
  elif [[ -n $thing && -z $group ]]; then
    [[ $thing =~ ^$PREFIX-[0-9a-f]{16}$ ]] \
      || die "ROLLBACK_THING must be a device's thing, $PREFIX-<16 hex digits of its serial number> (not '$thing')"
    target=thing name=$thing
  else
    die "give exactly one of GROUP= (${ROLLBACK_GROUPS[*]}) and THING= ($PREFIX-<serial number>)"
  fi
  [[ -n ${ROLLBACK_JOB_ID:-} ]] || ROLLBACK_JOB_ID="${ROLLBACK_PREFIX}$(date -u +%Y%m%dT%H%M%SZ)"
  local id; id=$(job_id ROLLBACK_JOB_ID "$ROLLBACK_PREFIX")

  local acct description
  acct=$(account_id)
  description="Rollback of $name to the other slot, $(started_by)"
  iot create-job \
    --job-id "$id" \
    --targets "arn:aws:iot:$REGION:$acct:$target/$name" \
    --target-selection SNAPSHOT \
    --document '{"operation":"rollback"}' \
    --description "${description:0:2028}" \
    --abort-config "$(abort_config)" \
    --timeout-config "inProgressTimeoutInMinutes=$IN_PROGRESS_TIMEOUT_MINUTES" \
    --tags "Key=Project,Value=demoOTA" "Key=Operation,Value=rollback" \
    >/dev/null
  echo "Created job $id: rollback of $name"
  echo "  $description"
}

# --- wait -------------------------------------------------------------------
# Prints the job's status and counts; true while it is still running
job_state() {
  iot describe-job --job-id "$1" --query 'job.{status: status, d: jobProcessDetails}' --output json \
    | jq -r '[.status, (.d.numberOfQueuedThings // 0), (.d.numberOfInProgressThings // 0),
              (.d.numberOfSucceededThings // 0), (.d.numberOfFailedThings // 0),
              (.d.numberOfRejectedThings // 0), (.d.numberOfTimedOutThings // 0),
              (.d.numberOfCanceledThings // 0), (.d.numberOfRemovedThings // 0)] | @tsv'
}

cmd_wait() {
  need aws jq
  local id minutes=${ROLLOUT_WAIT_MINUTES:-45} deadline line last=""
  id=$(job_id ROLLOUT_JOB_ID "$JOB_PREFIX" "$ROLLBACK_PREFIX")
  [[ $minutes =~ ^[1-9][0-9]*$ ]] || die "ROLLOUT_WAIT_MINUTES must be a number of minutes, not '$minutes'"
  deadline=$(( $(date +%s) + minutes * 60 ))
  local status queued progress ok failed rejected timedout canceled removed
  while :; do
    line=$(job_state "$id")
    read -r status queued progress ok failed rejected timedout canceled removed <<<"$line"
    if [[ $line != "$last" ]]; then
      echo "$(date -u +%H:%M:%SZ) $id: $status; queued $queued, in progress $progress, succeeded $ok, failed $failed, rejected $rejected, timed out $timedout, canceled $canceled, removed $removed"
      last=$line
    fi
    [[ $status == IN_PROGRESS || $status == SCHEDULED ]] || break
    if (( $(date +%s) >= deadline )); then
      echo "Not done after $minutes minutes: cancelling $id (devices that started finish their update)"
      iot cancel-job --job-id "$id" --reason-code WAIT_TIMEOUT \
        --comment "The workflow waited $minutes minutes" >/dev/null
      die "$id timed out in the workflow and was cancelled"
    fi
    sleep "$POLL_SECONDS"
  done
  local total=$((queued + progress + ok + failed + rejected + timedout + canceled + removed))
  [[ $status == COMPLETED ]] || die "$id ended $status (aborted or cancelled)"
  (( total > 0 )) || die "$id reached no device: the group is empty"
  (( ok == total )) || die "$id: $ok of $total devices succeeded"
  echo "$id: all $total devices succeeded"
}

# --- summary ----------------------------------------------------------------
md() { # one table cell: no pipes or line breaks
  local s=${1//|/\\|}; s=${s//$'\n'/ }; echo "$s"
}

cmd_summary() {
  need aws jq
  local id job things thing ex
  id=$(job_id ROLLOUT_JOB_ID "$JOB_PREFIX" "$ROLLBACK_PREFIX")
  job=$(iot describe-job --job-id "$id" --output json) || die "no job $id"
  jq -r '.job | "### \(.targets[0] | sub(".*/"; "")): job `\(.jobId)`", "",
    "- **Status:** \(.status)\(if .reasonCode then " (\(.reasonCode))" else "" end)",
    "- **Description:** \(.description // "")",
    "- **Created:** \(.createdAt // "")",
    (if .completedAt then "- **Completed:** \(.completedAt)" else empty end)' <<<"$job"
  echo
  things=$(iot list-job-executions-for-job --job-id "$id" --query 'executionSummaries[].thingArn' --output text \
    | tr '\t' '\n' | sed 's|.*/||' | sort)
  if [[ -z $things || $things == None ]]; then
    echo "No device in this job."
    return 0
  fi
  echo "| Device | Result | From | To | Reason |"
  echo "|---|---|---|---|---|"
  for thing in $things; do
    ex=$(iot describe-job-execution --job-id "$id" --thing-name "$thing" --output json)
    local status from to reason
    status=$(jq -r '.execution.status' <<<"$ex")
    from=$(jq -r '.execution.statusDetails.detailsMap.from_version // ""' <<<"$ex")
    to=$(jq -r '.execution.statusDetails.detailsMap.to_version // ""' <<<"$ex")
    reason=$(jq -r '.execution.statusDetails.detailsMap.reason // .execution.statusDetails.detailsMap.phase // ""' <<<"$ex")
    echo "| \`$thing\` | $status | $(md "$from") | $(md "$to") | $(md "$reason") |"
  done
}

case ${1:-} in
  create) cmd_create ;;
  rollback) cmd_rollback ;;
  wait) cmd_wait ;;
  summary) cmd_summary ;;
  *) die "usage: $0 create|rollback|wait|summary (see the header)" ;;
esac
