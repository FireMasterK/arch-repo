#!/usr/bin/env bash
# Track upstream nvdriver and the Arch `linux` kernel this package targets.
#
# Two things can make the published package wrong, so both are watched:
#   - a new nvdriver snapshot: the modules change;
#   - a new `linux` release: the modules must be rebuilt for its vermagic, and
#     `depends` must name the new version or pacman would refuse the update.
# A kernel bump keeps pkgver and raises pkgrel, so the repository publishes a
# newer package for the same driver.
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
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then
  auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fi

api_get() {
  curl "${curl_opts[@]}" -H 'Accept: application/vnd.github+json' "${auth[@]}" \
    -A "$ua" "$api$1"
}

# Arch publishes the authoritative kernel version in its package API.
kernelver=$(curl "${curl_opts[@]}" -A "$ua" \
  'https://archlinux.org/packages/core/x86_64/linux/json/' |
  jq -er '"\(.pkgver)-\(.pkgrel)" | select(test("^[0-9]"))') ||
  die 'nvdriver: failed to read the linux version from archlinux.org'

head_commit=$(api_get /commits/master | jq -er '.sha | select(test("^[0-9a-f]{40}$"))') ||
  die 'nvdriver: failed to resolve master; the GitHub API may be rate limited'

current_commit=$(pkgvar "$pkgbuild" _commit)
current_kernel=$(pkgvar "$pkgbuild" _kernelver)

if [[ $current_commit == "$head_commit" && $current_kernel == "$kernelver" ]]; then
  log "nvdriver: up to date ($kernelver)"
  exit 0
fi

if [[ $current_commit != "$head_commit" ]]; then
  tag=$(api_get /releases/latest | jq -er '.tag_name | select(type == "string")') ||
    die 'nvdriver: failed to resolve the latest release'
  [[ $tag =~ ^v([0-9]+(\.[0-9]+)+)$ ]] ||
    die "nvdriver: unexpected release tag: $tag"
  release=${BASH_REMATCH[1]}

  read -r status ahead_by < <(
    api_get "/compare/$tag...$head_commit" | jq -er '"\(.status) \(.ahead_by)"'
  ) || die "nvdriver: failed to compare $tag with ${head_commit:0:10}"
  # Release tags can diverge from master (v0.5.0 was cut from a release
  # branch), but ahead_by still counts master's commits past the merge base.
  [[ $status == ahead || ( $status == diverged && $ahead_by -gt 0 ) ]] ||
    die "nvdriver: master is not ahead of $tag (status: $status)"

  version="$release.r$ahead_by.g${head_commit:0:10}"
  set_pkgvar "$pkgbuild" _commit "$head_commit"
  set_pkgvar "$pkgbuild" pkgver "$version"
  set_pkgvar "$pkgbuild" pkgrel 1
  log "nvdriver: upstream ${current_commit:0:10} -> ${head_commit:0:10} ($version)"
fi

if [[ $current_kernel != "$kernelver" ]]; then
  set_pkgvar "$pkgbuild" _kernelver "$kernelver"
  # A new kernel is a new package even when the driver did not change.
  [[ $current_commit == "$head_commit" ]] && bump_pkgrel "$pkgbuild"
  log "nvdriver: kernel $current_kernel -> $kernelver"
fi
