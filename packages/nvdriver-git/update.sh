#!/usr/bin/env bash
# Follow nvdriver's master branch and pin the revision in the PKGBUILD.
#
# The package is a DKMS source package, so the PKGBUILD stores one commit
# tarball. The version follows the AUR convention for VCS packages, <latest
# release>.r<commits since that release>.g<short hash>, which keeps pkgver
# ordered when upstream tags a release after a long series of snapshots.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
repo='nvdriver/nvdriver'
api="https://api.github.com/repos/$repo"
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)
# The workflow exports GITHUB_TOKEN; the three calls below fit in the anonymous
# hourly allowance but the plan job runs for every package on a schedule.
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then
  auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fi

# api_get <path>
api_get() {
  curl "${curl_opts[@]}" -H 'Accept: application/vnd.github+json' "${auth[@]}" \
    -A "$ua" "$api$1"
}

head_commit=$(api_get /commits/master | jq -er '.sha | select(test("^[0-9a-f]{40}$"))') ||
  die 'nvdriver-git: failed to resolve master; the GitHub API may be rate limited'

current_commit=$(pkgvar "$pkgbuild" _commit)
if [[ $current_commit == "$head_commit" ]]; then
  log "nvdriver-git: up to date (${current_commit:0:10})"
  exit 0
fi

tag=$(api_get /releases/latest | jq -er '.tag_name | select(type == "string")') ||
  die 'nvdriver-git: failed to resolve the latest release'
[[ $tag =~ ^v([0-9]+(\.[0-9]+)+)$ ]] ||
  die "nvdriver-git: unexpected release tag: $tag"
release=${BASH_REMATCH[1]}

# ahead_by counts the snapshots since the release, so the version keeps growing
# between releases instead of repeating a bare commit hash. Release tags can
# diverge from master (v0.5.0 was cut from a release branch), but ahead_by still
# counts master's commits past the merge base.
read -r status ahead_by < <(
  api_get "/compare/$tag...$head_commit" | jq -er '"\(.status) \(.ahead_by)"'
) || die "nvdriver-git: failed to compare $tag with ${head_commit:0:10}"
[[ $status == ahead || ( $status == diverged && $ahead_by -gt 0 ) ]] ||
  die "nvdriver-git: master is not ahead of $tag (status: $status)"

version="$release.r$ahead_by.g${head_commit:0:10}"
current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" && $current_commit == "$head_commit" ]]; then
  log "nvdriver-git: up to date ($version)"
  exit 0
fi

set_pkgvar "$pkgbuild" _commit "$head_commit"
set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "nvdriver-git: $current -> $version"
