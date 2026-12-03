#!/usr/bin/env bash
# Resolve the latest ente Photos desktop release and update this package's
# PKGBUILD.
#
# Upstream publishes an Arch package (.pacman) and a .deb on GitHub. The
# .pacman one already carries the desktop entry, icons and appdata file, so it
# is the only artifact this repack needs.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)

release_url=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' -A "$ua" \
  'https://github.com/ente-io/photos-desktop/releases/latest') ||
  die 'ente-desktop: failed to resolve the latest GitHub release'

[[ $release_url =~ /releases/tag/v([0-9]+(\.[0-9]+)+)$ ]] ||
  die "ente-desktop: unexpected latest release URL: $release_url"
version=${BASH_REMATCH[1]}

# Some releases are macOS/Windows only, so require the x64 pacman asset.
asset="ente-${version}-x64.pacman"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/ente-io/photos-desktop/releases/download/v${version}/${asset}" ||
  die "ente-desktop: ${asset} is missing from release v${version}"

current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" ]]; then
  log "ente-desktop: up to date ($version)"
  exit 0
fi

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "ente-desktop: $current -> $version"
