#!/usr/bin/env bash
# Terminate every builder of a kind that has not terminated yet (the
# teardown of infra/build's builders). Builders are found by their tags
# Project=demoOTA and BuildKind=<kind>.
#
#   scripts/build-host-down.sh main|branch   CI: the build role of that kind
#   scripts/build-host-down.sh               both kinds (a human, AWS_PROFILE=demo-k8s)
#
# Exit 0 when nothing is running. Needs the AWS CLI with credentials.
set -euo pipefail

region=${AWS_REGION:-eu-north-1}
kinds=("$@")
[[ ${#kinds[@]} -gt 0 ]] || kinds=(main branch)

for kind in "${kinds[@]}"; do
  [[ $kind == main || $kind == branch ]] || { echo "BUILD_KIND must be main or branch, not '$kind'." >&2; exit 1; }

  mapfile -t ids < <(aws ec2 describe-instances --region "$region" \
    --filters Name=tag:Project,Values=demoOTA "Name=tag:BuildKind,Values=$kind" \
              Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' --output text | tr '\t' '\n' | sed '/^$/d')

  if [[ ${#ids[@]} -eq 0 ]]; then
    echo "No $kind builder running."
    continue
  fi
  echo "Terminating $kind builder(s): ${ids[*]}"
  aws ec2 terminate-instances --region "$region" --instance-ids "${ids[@]}" \
    --query 'TerminatingInstances[].[InstanceId,CurrentState.Name]' --output text
  aws ec2 wait instance-terminated --region "$region" --instance-ids "${ids[@]}"
  echo "Terminated: ${ids[*]}"
done
