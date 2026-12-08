#!/usr/bin/env bash
# Resolve the newest Ladybird release and update this package's PKGBUILD.
#
# Upstream builds its .deb in an apt repository, one suite per Ubuntu release
# it supports, and ships no GitHub release for it. A suite's Packages index
# names the versioned pool path the PKGBUILD downloads, so the version and the
# source can never disagree. The newest version across the suites wins; a tie
# picks the newer Ubuntu (resolute over noble), matching what the AUR packages.
#
# The Debian revision in the file name is tracked as `_debrel`, because it also
# names the suite the deb was built for.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
pool='https://apt.ladybird.org'
suites=(resolute noble)
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)

tmpdir=$(mktemp -d) || die 'ladybird: cannot create a temporary directory'
trap 'rm -rf "$tmpdir"' EXIT

# One tab-separated "version, pool path, sha256" line per published package.
for suite in "${suites[@]}"; do
  index="$pool/dists/$suite/main/binary-amd64/Packages"
  fetch "$ua" "${curl_opts[@]}" --output "$tmpdir/$suite.Packages" "$index" ||
    die "ladybird: failed to fetch the $suite apt Packages index"

  awk 'BEGIN { RS = "" }
    $0 !~ /(^|\n)Package: ladybird(\n|$)/ { next }
    {
      version = filename = sha256 = ""
      count = split($0, lines, "\n")
      for (i = 1; i <= count; i++) {
        if (lines[i] ~ /^Version: /) version = substr(lines[i], 10)
        else if (lines[i] ~ /^Filename: /) filename = substr(lines[i], 11)
        else if (lines[i] ~ /^SHA256: /) sha256 = substr(lines[i], 9)
      }
      if (version != "" && filename != "" && sha256 != "")
        print version "\t" filename "\t" sha256
    }' "$tmpdir/$suite.Packages" >>"$tmpdir/versions"
done

[[ -s $tmpdir/versions ]] || die 'ladybird: no ladybird package in the apt indexes'

newest=$(sort -V -k1,1 "$tmpdir/versions" | tail -n 1)
read -r deb_version deb_filename deb_sha256 <<<"$newest"

[[ $deb_version =~ ^([0-9]+(\.[0-9]+)+)-([0-9][^[:space:]]*)$ ]] ||
  die "ladybird: unexpected deb version '$deb_version'"
version=${BASH_REMATCH[1]}
debrel=${BASH_REMATCH[3]}
# A stanza without a checksum is incomplete or a mirror index; refuse it rather
# than trust a half-read entry. The checksum in the PKGBUILD is refreshed from
# the downloaded file at build time.
[[ $deb_sha256 =~ ^[0-9a-f]{64}$ ]] || die "ladybird: unexpected SHA256 '$deb_sha256'"

expected="pool/main/l/ladybird/ladybird_${deb_version}_amd64.deb"
if [[ $deb_filename != "$expected" ]]; then
  die "ladybird: deb path layout changed
  expected: $expected
  actual:   $deb_filename"
fi

current=$(pkgvar "$pkgbuild" pkgver)
current_debrel=$(pkgvar "$pkgbuild" _debrel)

if [[ $current == "$version" && $current_debrel == "$debrel" ]]; then
  log "ladybird: up to date ($version-$debrel)"
  exit 0
fi

# Publishing a version that cannot be downloaded would only fail the build
# later, so check the pool file and the licence tag before rewriting anything.
fetch "$ua" "${curl_opts[@]}" --range 0-0 --output /dev/null "$pool/$deb_filename" ||
  die "ladybird: $pool/$deb_filename is not downloadable"
fetch "$ua" "${curl_opts[@]}" --range 0-0 --output /dev/null \
  "https://raw.githubusercontent.com/LadybirdBrowser/ladybird/${version}/LICENSE" ||
  die "ladybird: upstream has no $version tag to take the licence from"

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" _debrel "$debrel"
set_pkgvar "$pkgbuild" pkgrel 1
log "ladybird: $current-$current_debrel -> $version-$debrel"
