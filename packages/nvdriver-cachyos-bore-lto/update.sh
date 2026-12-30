#!/usr/bin/env bash
# Track upstream nvdriver and the CachyOS kernel this package targets.
#
# CachyOS publishes no version API for its kernels, so the repository database
# is the source of truth: it names both the kernel and its headers package, and
# therefore the exact file this PKGBUILD downloads.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
repo='nvdriver/nvdriver'
api="https://api.github.com/repos/$repo"
db_url='https://mirror.cachyos.org/repo/x86_64_v3/cachyos-v3/cachyos-v3.db'
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 120)
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then
  auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fi

api_get() {
  curl "${curl_opts[@]}" -H 'Accept: application/vnd.github+json' "${auth[@]}" \
    -A "$ua" "$api$1"
}

tmpdir=$(mktemp -d) || die 'nvdriver-cachyos-bore-lto: cannot create a temporary directory'
trap 'rm -rf "$tmpdir"' EXIT

# db_field <db> <package-name> <field>
# Prints a field of the named package's desc entry in a pacman database.
db_field() {
  local db=$1 name=$2 field=$3 entry
  entry=$(tar --zstd -tf "$db" |
    sed -n "s|^\($name-[0-9][^/]*\)/desc$|\1|p" | sort -V | tail -n 1)
  [[ -n $entry ]] || return 1
  tar --zstd -xOf "$db" "$entry/desc" | sed -n "/^%$field%$/{n;p;q}"
}

curl "${curl_opts[@]}" -A "$ua" -o "$tmpdir/db" "$db_url" ||
  die 'nvdriver-cachyos-bore-lto: failed to fetch the CachyOS database'

kernelver=$(db_field "$tmpdir/db" linux-cachyos-bore-lto VERSION) ||
  die 'nvdriver-cachyos-bore-lto: no linux-cachyos-bore-lto in cachyos-v3'
# The headers must exist for the same version, or the build cannot start.
headers=$(db_field "$tmpdir/db" linux-cachyos-bore-lto-headers FILENAME) ||
  die 'nvdriver-cachyos-bore-lto: no matching headers package'
[[ $headers == "linux-cachyos-bore-lto-headers-$kernelver-x86_64_v3.pkg.tar.zst" ]] ||
  die "nvdriver-cachyos-bore-lto: headers '$headers' does not match kernel $kernelver"

head_commit=$(api_get /commits/master | jq -er '.sha | select(test("^[0-9a-f]{40}$"))') ||
  die 'nvdriver-cachyos-bore-lto: failed to resolve master; the GitHub API may be rate limited'

current_commit=$(pkgvar "$pkgbuild" _commit)
current_kernel=$(pkgvar "$pkgbuild" _kernelver)

if [[ $current_commit == "$head_commit" && $current_kernel == "$kernelver" ]]; then
  log "nvdriver-cachyos-bore-lto: up to date ($kernelver)"
  exit 0
fi

if [[ $current_commit != "$head_commit" ]]; then
  tag=$(api_get /releases/latest | jq -er '.tag_name | select(type == "string")') ||
    die 'nvdriver-cachyos-bore-lto: failed to resolve the latest release'
  [[ $tag =~ ^v([0-9]+(\.[0-9]+)+)$ ]] ||
    die "nvdriver-cachyos-bore-lto: unexpected release tag: $tag"
  release=${BASH_REMATCH[1]}

  read -r status ahead_by < <(
    api_get "/compare/$tag...$head_commit" | jq -er '"\(.status) \(.ahead_by)"'
  ) || die "nvdriver-cachyos-bore-lto: failed to compare $tag"
  # Release tags can diverge from master (v0.5.0 was cut from a release
  # branch), but ahead_by still counts master's commits past the merge base.
  [[ $status == ahead || ( $status == diverged && $ahead_by -gt 0 ) ]] ||
    die "nvdriver-cachyos-bore-lto: master is not ahead of $tag (status: $status)"

  version="$release.r$ahead_by.g${head_commit:0:10}"
  set_pkgvar "$pkgbuild" _commit "$head_commit"
  set_pkgvar "$pkgbuild" pkgver "$version"
  set_pkgvar "$pkgbuild" pkgrel 1
  log "nvdriver-cachyos-bore-lto: upstream -> $version"
fi

if [[ $current_kernel != "$kernelver" ]]; then
  set_pkgvar "$pkgbuild" _kernelver "$kernelver"
  [[ $current_commit == "$head_commit" ]] && bump_pkgrel "$pkgbuild"
  log "nvdriver-cachyos-bore-lto: kernel $current_kernel -> $kernelver"
fi
