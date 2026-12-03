#!/usr/bin/env bash
# Resolve the latest LiquidLauncher release and update this package's PKGBUILD.
#
# Upstream publishes a versioned .deb on GitHub. The filename carries the
# architecture but no Debian revision, so a new version only changes pkgver.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)

release_url=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' -A "$ua" \
  'https://github.com/CCBlueX/LiquidLauncher/releases/latest') ||
  die 'liquidlauncher: failed to resolve the latest GitHub release'

[[ $release_url =~ /releases/tag/v([0-9]+(\.[0-9]+)+)$ ]] ||
  die "liquidlauncher: unexpected latest release URL: $release_url"
version=${BASH_REMATCH[1]}

asset="LiquidLauncher_${version}_amd64.deb"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/CCBlueX/LiquidLauncher/releases/download/v${version}/${asset}" ||
  die "liquidlauncher: ${asset} is missing from release v${version}"

current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" ]]; then
  log "liquidlauncher: up to date ($version)"
  exit 0
fi

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "liquidlauncher: $current -> $version"
