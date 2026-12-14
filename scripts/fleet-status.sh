#!/usr/bin/env bash
# Fleet status (#77, docs/fleet-status.md): one Markdown table of every
# demoOTA device, for a terminal or a workflow summary. Read-only calls
# only: CI runs it with the role demo-ota-plan, a human with their profile.
#
# Per device (thing demo-ota-<serial number>):
#   groups         its thing groups, without the demo-ota- prefix
#   version, colour, slot
#                  the shadow's reported state (the agent, agent/jobs.go)
#   last job       the thing's newest job execution in IoT Jobs (the
#                  authoritative result; also a job the device never
#                  picked up), with from/to version and reason from the
#                  shadow's last_job when it is the same job
#   last reported  when the agent last wrote its reported state (the
#                  shadow's metadata timestamp). The agent writes it at
#                  least every HEARTBEAT_MINUTES while connected: a device
#                  that hasn't for FLEET_STALE_MINUTES is stale
#
# Environment:
#   FLEET_STALE_MINUTES  default 30, at least MIN_STALE_MINUTES
#   AWS_REGION           default eu-north-1
set -euo pipefail

PREFIX=demo-ota
STALE_MINUTES=${FLEET_STALE_MINUTES:-30}
# A connected agent rewrites its shadow this often (shadowEvery in
# agent/agent.go), checked on a 30-second tick
HEARTBEAT_MINUTES=10
# A shorter stale limit would mark healthy devices stale between two
# heartbeats (#109): the heartbeat plus slack
MIN_STALE_MINUTES=15
# A reason longer than this is cut in the table (the job summaries of the
# Rollout and Rollback workflows have it in full)
REASON_MAX=120

REGION=${AWS_REGION:-eu-north-1}
export AWS_REGION=$REGION

die() { echo "fleet-status: $*" >&2; exit 1; }
need() { for c in "$@"; do command -v "$c" >/dev/null || die "$c not found"; done; }
iot() { aws iot --region "$REGION" "$@"; }

md() { # one table cell: no pipes or line breaks
  local s=${1//|/\\|}; s=${s//$'\n'/ }; echo "$s"
}

# ago <seconds>: "3 min ago", "2 h ago", "4 d ago"
ago() {
  local s=$1
  if (( s < 3600 )); then echo "$(( s / 60 )) min ago"
  elif (( s < 172800 )); then echo "$(( s / 3600 )) h ago"
  else echo "$(( s / 86400 )) d ago"
  fi
}

utc() { date -u -d "@$1" +'%Y-%m-%d %H:%MZ'; }

# operation of a job from its ID (rollout.sh names them)
operation() {
  case $1 in
    "$PREFIX"-rollout-*) echo install ;;
    "$PREFIX"-rollback-*) echo rollback ;;
    *) echo "" ;;
  esac
}

# shadow <thing> <file>: the classic shadow, or {} if the thing has none
shadow() {
  local err
  if ! err=$(aws iot-data get-thing-shadow --region "$REGION" --endpoint-url "https://$ENDPOINT" \
      --thing-name "$1" "$2" 2>&1 >/dev/null); then
    [[ $err == *ResourceNotFoundException* ]] || die "shadow of $1: $err"
    echo '{}' > "$2"
  fi
}

# row <thing>: one table line; prints "stale" on fd 3 for a stale device
row() {
  local thing=$1 groups execs newest sh
  groups=$(iot list-thing-groups-for-thing --thing-name "$thing" \
    --query 'thingGroups[].groupName' --output text | tr '\t' '\n' \
    | sed "s/^$PREFIX-//" | { grep -v '^None$' || true; } | sort | paste -sd, - | sed 's/,/, /g')

  sh="$TMP/$thing.json"
  shadow "$thing" "$sh"

  # Newest execution: the latest queuedAt (the order of the list is not documented)
  execs=$(iot list-job-executions-for-thing --thing-name "$thing" --output json)
  newest=$(jq -c '[.executionSummaries[]?] | max_by(.jobExecutionSummary.queuedAt) // empty' <<<"$execs")

  local version colour slot reported last_job result
  version=$(jq -r '.state.reported.version // ""' "$sh")
  colour=$(jq -r '.state.reported.colour // ""' "$sh")
  slot=$(jq -r '.state.reported.slot // ""' "$sh")
  reported=$(jq -r '.metadata.reported.version.timestamp // empty' "$sh")

  # Last job: the newest execution; the shadow's last_job adds from, to
  # and reason when it is the same job (or when IoT Jobs has none left)
  local id="" status="" op from to reason
  if [[ -n $newest ]]; then
    id=$(jq -r '.jobId' <<<"$newest")
    status=$(jq -r '.jobExecutionSummary.status' <<<"$newest")
  fi
  local sid
  sid=$(jq -r '.state.reported.last_job.id // ""' "$sh")
  if [[ -n $sid && ( -z $id || $sid == "$id" ) ]]; then
    id=$sid
    [[ -n $status ]] || status=$(jq -r '.state.reported.last_job.result // ""' "$sh")
    op=$(jq -r '.state.reported.last_job.operation // ""' "$sh")
    from=$(jq -r '.state.reported.last_job.from_version // ""' "$sh")
    to=$(jq -r '.state.reported.last_job.to_version // ""' "$sh")
    reason=$(jq -r '.state.reported.last_job.reason // ""' "$sh")
  else
    op="" from="" to="" reason=""
  fi
  [[ -n $op || -z $id ]] || op=$(operation "$id")

  if [[ -n $id ]]; then
    last_job="\`$id\`${op:+ ($op)}"
    result="**$status**"
    [[ -n $from || -n $to ]] && result+=" $(md "${from:-?}") → $(md "${to:-?}")"
    if [[ -n $reason ]]; then
      (( ${#reason} > REASON_MAX )) && reason="${reason:0:REASON_MAX}…"
      result+=": $(md "$reason")"
    fi
  else
    last_job="none" result=""
  fi

  local when
  if [[ -n $reported ]]; then
    local age=$(( NOW - reported ))
    when="$(utc "$reported") ($(ago "$age"))"
    if (( age > STALE_MINUTES * 60 )); then
      when="**stale**: $when"
      echo stale >&3
    fi
  else
    when="**stale**: never"
    echo stale >&3
  fi

  echo "| \`$thing\` | $(md "$groups") | $(md "$version") | $(md "$colour") | $(md "$slot") | $last_job | $result | $when |"
}

main() {
  need aws jq
  [[ $STALE_MINUTES =~ ^[1-9][0-9]*$ ]] || die "FLEET_STALE_MINUTES must be a number of minutes, not '$STALE_MINUTES'"
  (( STALE_MINUTES >= MIN_STALE_MINUTES )) || die "FLEET_STALE_MINUTES must be at least $MIN_STALE_MINUTES, not $STALE_MINUTES: a connected agent reports only every $HEARTBEAT_MINUTES minutes, so a shorter limit marks healthy devices stale"
  TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
  NOW=$(date +%s)
  ENDPOINT=$(iot describe-endpoint --endpoint-type iot:Data-ATS --query endpointAddress --output text)

  local things
  things=$(iot list-things --query "things[?starts_with(thingName, '$PREFIX-')].thingName" --output text \
    | tr '\t' '\n' | grep -v '^None$' | grep . | sort || true)

  echo "### Fleet status"
  echo
  if [[ -z $things ]]; then
    echo "No device is provisioned (no thing $PREFIX-*)."
    return 0
  fi

  local rows count stale
  rows=$(for t in $things; do row "$t"; done 3>"$TMP/stale")
  count=$(wc -l <<<"$things")
  stale=$(grep -c . "$TMP/stale" || true)
  echo "$count device(s) at $(utc "$NOW"), $stale stale (no report for more than $STALE_MINUTES minutes; a connected agent reports every $HEARTBEAT_MINUTES)."
  echo
  echo "| Device | Groups | Version | Colour | Slot | Last job | Result | Last reported |"
  echo "|---|---|---|---|---|---|---|---|"
  echo "$rows"
}

main "$@"
