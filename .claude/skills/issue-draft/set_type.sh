#!/usr/bin/env bash
# Sets the issue type of an issue of this repository (Task, Bug, Feature:
# the organization's issue types). It is GitHub's built-in type, not a
# label; gh 2.45 has no --type flag, so this uses the REST API.
#
#   set_type.sh <issue number> <type name>
#   set_type.sh 62 Task
set -euo pipefail

number=${1:?issue number}
type=${2:?type name: Task, Bug or Feature}

gh api -X PATCH "repos/{owner}/{repo}/issues/$number" -f type="$type" \
  --jq '"#\(.number): \(.type.name)"'
