#!/usr/bin/env bash
# Resolve the latest mpv release plus the versions of the vendored media stack
# and update this PKGBUILD.
#
# The package builds mpv and the libraries it decodes with (FFmpeg, libplacebo,
# libass, dav1d) from source, so all five versions are pins that have to move
# together with the source list.
#
# The GitHub releases are resolved through the /releases/latest redirect, which
# needs no API token and cannot be rate limited. dav1d is the exception: its
# GitHub releases stopped at 0.1.0 in 2018 and the real versions only exist as
# tags, so that one reads the tags API (with $GITHUB_TOKEN when the workflow
# provides it).
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../scripts/lib.sh
source "$here/../../scripts/lib.sh"

pkgbuild=$here/PKGBUILD
ua='arch-repo-updater/1.0 (+https://github.com/FireMasterK/arch-repo)'
curl_opts=(--fail --silent --show-error --location --retry 5 --retry-delay 2
  --retry-all-errors --max-time 60)
auth=()
if [[ -n ${GITHUB_TOKEN:-} ]]; then
  auth=(-H "Authorization: Bearer $GITHUB_TOKEN")
fi

# latest_tag <github repo> <tag pattern>
# Follows /releases/latest and returns the captured version without its prefix.
latest_tag() {
  local repo=$1 pattern=$2 url
  url=$(curl "${curl_opts[@]}" --head -o /dev/null -w '%{url_effective}' \
    -A "$ua" "https://github.com/$repo/releases/latest") ||
    die "mpv: failed to resolve the latest $repo release"
  [[ $url =~ /releases/tag/$pattern$ ]] ||
    die "mpv: unexpected latest $repo release URL: $url"
  printf '%s\n' "${BASH_REMATCH[1]}"
}

# latest_dav1d
# Numeric tags only: the repository also carries old experimental names.
latest_dav1d() {
  local tags tag
  tags=$(curl "${curl_opts[@]}" -H 'Accept: application/vnd.github+json' \
    "${auth[@]}" -A "$ua" \
    'https://api.github.com/repos/videolan/dav1d/tags?per_page=100') ||
    die 'mpv: failed to list dav1d tags; the GitHub API may be rate limited'
  tag=$(jq -r '.[].name' <<<"$tags" |
    grep -E '^[0-9]+(\.[0-9]+){2}$' | sort -V | tail -n 1)
  [[ -n $tag ]] || die 'mpv: no usable dav1d tag found'
  printf '%s\n' "$tag"
}

# latest_ffmpeg
# FFmpeg publishes no GitHub releases; its release directory is the index of
# stable tarballs. Pre-release snapshots and the .bz2 duplicates are skipped.
latest_ffmpeg() {
  local list tag
  list=$(curl "${curl_opts[@]}" -A "$ua" https://ffmpeg.org/releases/) ||
    die 'mpv: failed to read the FFmpeg release index'
  tag=$(grep -oE 'ffmpeg-[0-9]+(\.[0-9]+){1,2}\.tar\.xz' <<<"$list" |
    sed -e 's/^ffmpeg-//' -e 's/\.tar\.xz$//' | sort -V -u | tail -n 1)
  [[ -n $tag ]] || die 'mpv: no usable FFmpeg tarball found'
  printf '%s\n' "$tag"
}

# latest_glad <libplacebo tag>
# libplacebo generates its OpenGL loader with glad, which it carries as a git
# submodule; the GitHub tarball has an empty 3rdparty/glad. The pinned commit is
# recorded in the tree at the tag, so the submodule is followed rather than kept
# as a hand-maintained version. Prints nothing when the API cannot be reached;
# the caller then keeps the commit already in the PKGBUILD, and a glad too old
# for a new libplacebo fails the build loudly.
latest_glad() {
  local ref=$1 sha
  sha=$(curl "${curl_opts[@]}" -H 'Accept: application/vnd.github+json' \
    "${auth[@]}" -A "$ua" \
    "https://api.github.com/repos/haasn/libplacebo/contents/3rdparty/glad?ref=v$ref" 2>/dev/null |
    jq -r '.sha // empty' 2>/dev/null) || return 0
  [[ $sha =~ ^[0-9a-f]{40}$ ]] && printf '%s\n' "$sha"
  return 0
}

mpvver=$(latest_tag mpv-player/mpv 'v([0-9]+(\.[0-9]+)+)')
libplacebover=$(latest_tag haasn/libplacebo 'v([0-9]+(\.[0-9]+)+)')
libassver=$(latest_tag libass/libass '([0-9]+(\.[0-9]+)+)')
dav1dver=$(latest_dav1d)
ffmpegver=$(latest_ffmpeg)
gladcommit=$(latest_glad "$libplacebover")

# Every source has to exist before the version is recorded: a typo in one of the
# resolvers must fail the updater, not a two-hour build.
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/mpv-player/mpv/archive/refs/tags/v$mpvver.tar.gz" ||
  die "mpv: no source tarball for v$mpvver"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/haasn/libplacebo/archive/refs/tags/v$libplacebover.tar.gz" ||
  die "mpv: no libplacebo tarball for v$libplacebover"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/libass/libass/archive/refs/tags/$libassver.tar.gz" ||
  die "mpv: no libass tarball for $libassver"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://github.com/videolan/dav1d/archive/refs/tags/$dav1dver.tar.gz" ||
  die "mpv: no dav1d tarball for $dav1dver"
curl "${curl_opts[@]}" --head -o /dev/null -A "$ua" \
  "https://ffmpeg.org/releases/ffmpeg-$ffmpegver.tar.xz" ||
  die "mpv: no FFmpeg tarball for $ffmpegver"

current=$(pkgvar "$pkgbuild" pkgver)
cur_ffmpeg=$(pkgvar "$pkgbuild" _ffmpegver)
cur_placebo=$(pkgvar "$pkgbuild" _libplacebover)
cur_ass=$(pkgvar "$pkgbuild" _libassver)
cur_dav1d=$(pkgvar "$pkgbuild" _dav1dver)
cur_glad=$(pkgvar "$pkgbuild" _gladcommit)

changed=false

if [[ $current != "$mpvver" ]]; then
  set_pkgvar "$pkgbuild" pkgver "$mpvver"
  log "mpv: $current -> $mpvver"
  changed=true
fi
if [[ $cur_ffmpeg != "$ffmpegver" ]]; then
  set_pkgvar "$pkgbuild" _ffmpegver "$ffmpegver"
  log "mpv: FFmpeg $cur_ffmpeg -> $ffmpegver"
  changed=true
fi
if [[ $cur_placebo != "$libplacebover" ]]; then
  set_pkgvar "$pkgbuild" _libplacebover "$libplacebover"
  log "mpv: libplacebo $cur_placebo -> $libplacebover"
  changed=true
fi
if [[ $cur_ass != "$libassver" ]]; then
  set_pkgvar "$pkgbuild" _libassver "$libassver"
  log "mpv: libass $cur_ass -> $libassver"
  changed=true
fi
if [[ $cur_dav1d != "$dav1dver" ]]; then
  set_pkgvar "$pkgbuild" _dav1dver "$dav1dver"
  log "mpv: dav1d $cur_dav1d -> $dav1dver"
  changed=true
fi
# Only when the libplacebo pin moved: an unchanged libplacebo keeps the glad
# commit it was already built with, whatever an API hiccup would report.
if [[ $cur_placebo != "$libplacebover" && -n $gladcommit && $cur_glad != "$gladcommit" ]]; then
  set_pkgvar "$pkgbuild" _gladcommit "$gladcommit"
  log "mpv: glad $cur_glad -> $gladcommit"
  changed=true
fi

if [[ $current == "$mpvver" ]]; then
  if [[ $changed == true ]]; then
    # The player version did not move, but the package it produces did.
    bump_pkgrel "$pkgbuild"
  else
    log "mpv: up to date ($mpvver)"
  fi
else
  set_pkgvar "$pkgbuild" pkgrel 1
fi
