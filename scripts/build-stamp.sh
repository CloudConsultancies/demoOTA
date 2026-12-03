#!/usr/bin/env bash
# The build stamp and the output names of a build (#41): the one place that
# defines them. Used on the runner (build-remote.sh, bundle.sh) and on the
# builder (build-host.sh, after its clone).
#
#   scripts/build-stamp.sh <sha> main|branch          the stamp
#   scripts/build-stamp.sh <sha> main|branch <what>   a file name base
#
# Stamp: the commit's committer date in UTC and its short SHA, plus
# "-branch" for branch builds, e.g. 2026-12-01_1432Z_e36c315. It depends
# on the commit only, so every job works out the same names on its own; the
# output folder is <builds|branches>/<stamp>/.
#
# File name base: demo-ota-rpi4-<what>_<stamp>, e.g.
# demo-ota-rpi4-green-sdcard_2026-12-01_1432Z_e36c315 (the caller adds
# .wic.xz; the image variant, #23, is part of <what>).
#
# The commit must be in the local repository (a shallow checkout of it is
# enough).
set -euo pipefail

NAME_PREFIX=demo-ota-rpi4

sha=${1:-} kind=${2:-} what=${3:-}
die() { echo "build-stamp: $*" >&2; exit 2; }
[[ $sha =~ ^[0-9a-f]{40}$ ]] || die "usage: $0 <full sha> main|branch [what] (got sha '$sha')"
case $kind in
  main) suffix="" ;;
  branch) suffix="-branch" ;;
  *) die "build kind must be main or branch, not '$kind'" ;;
esac
[[ -z $what || $what =~ ^[a-z][A-Za-z0-9-]*$ ]] || die "invalid name part '$what'"

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
date=$(TZ=UTC git -C "$repo" show -s --format=%cd --date=format-local:%Y-%m-%d_%H%MZ "$sha" 2>/dev/null) \
  || die "commit $sha is not in $repo (fetch it first)"
stamp="${date}_${sha:0:7}$suffix"

if [[ -n $what ]]; then
  echo "${NAME_PREFIX}-${what}_$stamp"
else
  echo "$stamp"
fi
