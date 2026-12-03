#!/usr/bin/env bash
# Resolve the latest Gaze release and update this package's PKGBUILD.
#
# Upstream publishes ready-made Arch packages on GitHub. Because this wrapper
# reuses upstream's .INSTALL (the PAM setup), the hook is refreshed from the new
# package whenever the version changes, so it cannot go stale.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 120)

release_url=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' -A "$ua" \
  'https://github.com/GunduLabs/gaze/releases/latest') ||
  die 'gaze: failed to resolve the latest GitHub release'

[[ $release_url =~ /releases/tag/v([0-9]+(\.[0-9]+)+)$ ]] ||
  die "gaze: unexpected latest release URL: $release_url"
version=${BASH_REMATCH[1]}

asset="gaze-${version}-1-x86_64.pkg.tar.zst"
asset_url="https://github.com/GunduLabs/gaze/releases/download/v${version}/${asset}"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" "$asset_url" ||
  die "gaze: ${asset} is missing from release v${version}"

current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" ]]; then
  log "gaze: up to date ($version)"
  exit 0
fi

# The .INSTALL is upstream's; refresh it from the release this update ships.
# bsdtar is what the build container uses, but the plan runner may not have it,
# in which case the checked-in copy stays and the build still works.
if command -v bsdtar >/dev/null 2>&1; then
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' EXIT
  fetch "$ua" "${curl_opts[@]}" -o "$tmp/$asset" "$asset_url" ||
    die "gaze: failed to download $asset"
  bsdtar -xOf "$tmp/$asset" .INSTALL >"$tmp/install" 2>/dev/null ||
    die "gaze: $asset has no .INSTALL"
  [[ -s $tmp/install ]] || die "gaze: $asset has an empty .INSTALL"
  mv -f "$tmp/install" "$here/gaze.install"
else
  log 'gaze: bsdtar is unavailable, keeping the checked-in .INSTALL'
fi

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "gaze: $current -> $version"
