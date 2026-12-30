#!/usr/bin/env bash
# Confirm the pinned nvdriver-firmware releases still publish their archives.
# The package stays hand-maintained: a newer firmware release must not move the
# pin, because nvdriver selects a specific release and 580 is the default.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkg=$(basename "$here")
pkgbuild=$here/PKGBUILD
mapfile -t releases < <(pkgvar "$pkgbuild" _releases | grep -oE '[0-9]+\.[0-9]+\.[0-9]+')
((${#releases[@]})) || die "$pkg: PKGBUILD names no pinned firmware release"

curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60 --head)
for release in "${releases[@]}"; do
  asset="nvidia-linux-x86_64-${release}-firmware.tar.zst"
  url="https://github.com/nvdriver/nvdriver-firmware/releases/download/linux-v${release}/${asset}"
  curl "${curl_opts[@]}" -A 'arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)' \
    "$url" >/dev/null || die "$pkg: pinned firmware $release is not downloadable"
done

log "$pkg: pinned firmware still published (${releases[*]})"
