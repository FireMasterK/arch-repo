#!/usr/bin/env bash
# Resolve the latest Grok Bot release and update this package's PKGBUILD.
#
# https://grok.com/bot/download lists one hashed URL per artifact:
#   https://api2.cursor.sh/updates/download/stable/linux-x64/grok-bot-<hash>
# That URL 302-redirects to the versioned .deb:
#   https://downloads.cursor.com/grokbot/stable/<commit>/linux/x64/grok-bot_<ver>_amd64.deb
# The hash changes on every build, so we read the current link from the download
# page, resolve the redirect and take the version + commit from the final URL.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
page_url='https://grok.com/bot/download'
ua='Mozilla/5.0 (X11; Linux x86_64) arch-repo-updater/1.0'

curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2 --retry-all-errors --max-time 60)

page=$(fetch "$ua" "${curl_opts[@]}" "$page_url") ||
  die 'grok-bot: failed to fetch grok.com/bot/download'

# The page renders one anchor per artifact, labelled by extension. Match the
# .deb one: the AppImage and RPM links share the linux-x64 prefix but carry
# different hashes, so a bare linux-x64 match is ambiguous.
deb_re='>\.deb</span><a href="[^"]*/linux-x64/grok-bot-([0-9a-f]{8,})"'
[[ $page =~ $deb_re ]] ||
  die 'grok-bot: no .deb download link found on grok.com/bot/download'

download_url="https://api2.cursor.sh/updates/download/stable/linux-x64/grok-bot-${BASH_REMATCH[1]}"

final_url=$(fetch "$ua" "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' "$download_url") ||
  die "grok-bot: failed to resolve $download_url"

if [[ $final_url =~ /grokbot/stable/([0-9a-f]{40})/linux/x64/grok-bot_([0-9][0-9.]*)_amd64\.deb$ ]]; then
  commit=${BASH_REMATCH[1]}
  version=${BASH_REMATCH[2]}
else
  die "grok-bot: unexpected download URL: $final_url"
fi

current=$(pkgvar "$pkgbuild" pkgver)
current_commit=$(pkgvar "$pkgbuild" _commit)

if [[ $current == "$version" && $current_commit == "$commit" ]]; then
  log "grok-bot: up to date ($version, $commit)"
  exit 0
fi

set_pkgvar "$pkgbuild" pkgver "$version"
set_pkgvar "$pkgbuild" _commit "$commit"
set_pkgvar "$pkgbuild" pkgrel 1
log "grok-bot: $current ($current_commit) -> $version ($commit)"
