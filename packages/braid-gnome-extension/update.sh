#!/usr/bin/env bash
# Track braid's main branch and pin the revision in this PKGBUILD.
#
# Upstream has no tagged releases yet, so the package follows main. As with
# nvdriver-git, pkgver is <workspace version>.r<commits>.g<short hash>; the
# source URL pins `_commit`, so the tarball a pkgver names never changes.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkg=$(basename "$here")
pkgbuild=$here/PKGBUILD
repo='FireMasterK/braid'
api="https://api.github.com/repos/$repo"
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then
  auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fi

headers=$(mktemp)
trap 'rm -f "$headers"' EXIT

commits_json=$(curl "${curl_opts[@]}" -D "$headers" \
  -H 'Accept: application/vnd.github+json' "${auth[@]}" -A "$ua" \
  "$api/commits?sha=main&per_page=1") ||
  die "$pkg: failed to resolve main; the GitHub API may be rate limited"

head_commit=$(jq -er '.[0].sha | select(test("^[0-9a-f]{40}$"))' <<<"$commits_json") ||
  die "$pkg: unexpected commits response"
# The last page of a one-commit-per-page listing is the number of commits.
commits=$(tr -d '\r' <"$headers" |
  sed -n 's/^[Ll]ink:.*[?&]page=\([0-9][0-9]*\)>; rel="last".*/\1/p' | tail -n 1)
[[ $commits =~ ^[0-9]+$ ]] || commits=1

cargo_toml=$(curl "${curl_opts[@]}" -A "$ua" \
  "https://raw.githubusercontent.com/$repo/$head_commit/Cargo.toml") ||
  die "$pkg: failed to fetch Cargo.toml for ${head_commit:0:10}"
version=$(awk '
  /^\[workspace\.package\]/ { section = 1; next }
  /^\[/ { section = 0 }
  section && $1 == "version" {
    value = $3
    gsub(/"/, "", value)
    print value
    exit
  }
' <<<"$cargo_toml")
[[ $version =~ ^[0-9]+(\.[0-9]+)+$ ]] ||
  die "$pkg: could not read the workspace version from Cargo.toml"

new_pkgver="$version.r$commits.g${head_commit:0:10}"
current=$(pkgvar "$pkgbuild" pkgver)
current_commit=$(pkgvar "$pkgbuild" _commit)

if [[ $current == "$new_pkgver" && $current_commit == "$head_commit" ]]; then
  log "$pkg: up to date ($new_pkgver)"
  exit 0
fi

set_pkgvar "$pkgbuild" _commit "$head_commit"
set_pkgvar "$pkgbuild" pkgver "$new_pkgver"
set_pkgvar "$pkgbuild" pkgrel 1
log "$pkg: $current -> $new_pkgver"
