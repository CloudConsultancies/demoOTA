#!/usr/bin/env bash
# Compare the provider hashes in each stack's .terraform.lock.hcl with the
# SHA256SUMS HashiCorp publishes for that release (releases.hashicorp.com).
# The "zh:" entries of a lock file are exactly the lines of that file
# (every platform's zip plus the manifest), so the two sets must be equal.
# A difference means the release was changed after it was locked, or the
# lock file was edited by hand: treat it as a security incident (#108,
# docs/terraform-versions.md). Only hashicorp/* providers are checked.
#
# Usage: scripts/check-provider-hashes.sh <stack dir>...
# Needs network access; read-only. Exit 1 on any difference or failure.
set -euo pipefail

[ $# -gt 0 ] || { echo "usage: $0 <stack dir>..." >&2; exit 2; }

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
status=0

for dir in "$@"; do
  lock="$dir/.terraform.lock.hcl"
  [ -f "$lock" ] || { echo "$lock: missing" >&2; status=1; continue; }
  # One line per provider: <namespace/name> <version>
  providers=$(awk '/^provider "/ { split($2, a, "/"); src = a[2] "/" a[3]; gsub(/"/, "", src) }
       /^ *version *=/ { v = $3; gsub(/"/, "", v); print src, v }' "$lock")
  while read -r src version; do
    name=${src#*/}
    if [ "${src%%/*}" != hashicorp ]; then
      echo "$lock $src $version SKIP (not a HashiCorp provider)"
      continue
    fi
    url="https://releases.hashicorp.com/terraform-provider-$name/$version/terraform-provider-${name}_${version}_SHA256SUMS"
    if ! curl -sSf -m 60 "$url" -o "$tmp/sums"; then
      echo "$lock $src $version FAIL (cannot fetch $url)"
      status=1
      continue
    fi
    awk '{ print $1 }' "$tmp/sums" | sort > "$tmp/published"
    awk -v p="provider \"registry.terraform.io/$src\"" \
      'index($0, p) == 1 { on = 1 } on && /^}/ { on = 0 } on' "$lock" |
      grep -o '"zh:[0-9a-f]*"' | tr -d '"' | cut -c4- | sort > "$tmp/locked"
    if cmp -s "$tmp/locked" "$tmp/published"; then
      echo "$lock $src $version MATCH ($(wc -l < "$tmp/locked") hashes)"
    else
      echo "$lock $src $version DIFF:"
      comm -3 "$tmp/locked" "$tmp/published" | sed 's/^\t/  published only: /; t; s/^/  locked only:    /'
      status=1
    fi
  done <<< "$providers"
done

exit $status
