#!/usr/bin/env bash
# Wait for the Infra run (.github/workflows/infra.yml) of the commit a main
# build is about to build, so the builder starts from the launch templates
# and roles that commit applies, not from the ones before it.
# Run on the GitHub runner by make build-wait-infra, before any AWS step.
#
#   scripts/wait-infra.sh
#
# Environment:
#   GITHUB_EVENT_NAME    only "push" waits; anything else (workflow_dispatch,
#                        local runs) returns at once
#   BUILD_COMMIT         full SHA of the build (default: HEAD)
#   GITHUB_REPOSITORY    owner/repo (default: the gh default repository)
#   GH_TOKEN             token with actions: read
#   WAIT_INFRA_TIMEOUT   seconds to wait at most (default 1800)
#   WAIT_INFRA_POLL      seconds between checks (default 20)
#   GITHUB_STEP_SUMMARY  if set (in Actions), the outcome is written there
#
# Exit codes: 0 no Infra run for the commit, or it succeeded; 1 it failed,
# was cancelled or did not finish in time.
set -euo pipefail

event=${GITHUB_EVENT_NAME:-}
commit=${BUILD_COMMIT:-$(git rev-parse HEAD)}
repo=${GITHUB_REPOSITORY:-$(gh repo view --json nameWithOwner --jq .nameWithOwner)}
timeout=${WAIT_INFRA_TIMEOUT:-1800}
poll=${WAIT_INFRA_POLL:-20}

summary() { [[ -n ${GITHUB_STEP_SUMMARY:-} ]] && echo "$*" >> "$GITHUB_STEP_SUMMARY"; return 0; }

if [[ $event != push ]]; then
  echo "Event '${event:-none}': no wait for Infra (only builds started by a push wait)."
  exit 0
fi
[[ $commit =~ ^[0-9a-f]{40}$ ]] || { echo "BUILD_COMMIT must be a full commit SHA, not '$commit'." >&2; exit 2; }

# The newest Infra run started by a push of this commit, as "id status
# conclusion url" (empty if there is none). GitHub creates every run of a
# push together, before any job starts, so one lookup is enough.
infra_run() {
  gh api "repos/$repo/actions/workflows/infra.yml/runs?event=push&head_sha=$commit&per_page=10" \
    --jq '.workflow_runs | sort_by(.created_at) | last // empty
          | "\(.id) \(.status) \(.conclusion // "-") \(.html_url)"'
}

# An API error stops the script here (set -e) rather than reading as "no run"
run=$(infra_run)
if [[ -z $run ]]; then
  echo "No Infra run for ${commit:0:12}: the build starts now."
  exit 0
fi

read -r _ status conclusion url <<<"$run"
echo "Infra run for ${commit:0:12}: $url"
deadline=$((SECONDS + timeout))
while [[ $status != completed ]]; do
  if (( SECONDS >= deadline )); then
    echo "::error::Infra run $url did not finish within $((timeout / 60)) min; the build stops before touching EC2."
    summary "Build stopped: the [Infra run]($url) of this commit did not finish within $((timeout / 60)) min."
    exit 1
  fi
  echo "Infra is $status; waiting ${poll}s."
  sleep "$poll"
  run=$(infra_run)
  read -r _ status conclusion url <<<"$run"
done

if [[ $conclusion != success ]]; then
  echo "::error::Infra run $url ended with '$conclusion'; the build stops before touching EC2."
  summary "Build stopped: the [Infra run]($url) of this commit ended with \`$conclusion\`."
  exit 1
fi
echo "Infra run succeeded: the build starts now."
summary "Waited for the [Infra run]($url) of this commit (success) before starting the builder."
