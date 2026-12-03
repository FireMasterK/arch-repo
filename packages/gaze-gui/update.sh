#!/usr/bin/env bash
# Resolve the latest Gaze release and update this package's PKGBUILD.
#
# Gaze ships all of its components from one GitHub release, so this updater only
# watches the tag and the GUI asset; the version is shared with gaze.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)

release_url=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' -A "$ua" \
  'https://github.com/GunduLabs/gaze/releases/latest') ||
  die 'gaze-gui: failed to resolve the latest GitHub release'

[[ $release_url =~ /releases/tag/v([0-9]+(\.[0-9]+)+)$ ]] ||
  die "gaze-gui: unexpected latest release URL: $release_url"
version=${BASH_REMATCH[1]}

asset="gaze-gui-${version}-1-x86_64.pkg.tar.zst"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/GunduLabs/gaze/releases/download/v${version}/${asset}" ||
  die "gaze-gui: ${asset} is missing from release v${version}"

current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" ]]; then
  log "gaze-gui: up to date ($version)"
  exit 0
fi

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "gaze-gui: $current -> $version"
