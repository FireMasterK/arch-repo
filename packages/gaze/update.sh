#!/usr/bin/env bash
# Resolve the latest Gaze release and update this PKGBUILD.
#
# The package builds from the tagged source tree (the release assets are
# prebuilt Arch packages, which this repository no longer ships), so the source
# URL needs only the tag. The Arch maintainer scriptlet still comes from
# upstream, because it owns the PAM stack setup.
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

source_url="https://github.com/GunduLabs/gaze/archive/refs/tags/v${version}.tar.gz"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" "$source_url" ||
  die "gaze: no source tarball for v${version}"

current=$(pkgvar "$pkgbuild" pkgver)

if [[ $current == "$version" ]]; then
  log "gaze: up to date ($version)"
  exit 0
fi

# The .INSTALL is upstream's Arch scriptlet. Their release tooling wraps the
# bare postinst/prerm bodies in the hook functions pacman calls, so the same
# wrapping is reproduced here from the source tree the update ships; copying a
# scriptlet verbatim would install a file whose hooks never run.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl "${curl_opts[@]}" -o "$tmp/gaze.tar.gz" -A "$ua" "$source_url" ||
  die "gaze: failed to download the source tarball"
for part in postinst prerm; do
  tar -xOzf "$tmp/gaze.tar.gz" \
    "gaze-${version}/packaging/scriptlets/${part}-arch.sh" >"$tmp/$part.sh" ||
    die "gaze: source tarball has no Arch ${part} scriptlet"
  [[ -s $tmp/$part.sh ]] || die "gaze: Arch ${part} scriptlet is empty"
done
{
  printf 'function post_install() {\n'
  cat "$tmp/postinst.sh"
  printf '\n}\n\nfunction post_upgrade() {\n'
  cat "$tmp/postinst.sh"
  printf '\n}\n\nfunction pre_remove() {\n'
  cat "$tmp/prerm.sh"
  printf '\n}\n\n'
} >"$tmp/install"
mv -f "$tmp/install" "$here/gaze.install"

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" pkgrel 1
log "gaze: $current -> $version"
