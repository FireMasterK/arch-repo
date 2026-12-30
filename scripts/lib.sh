#!/usr/bin/env bash
# Shared helpers for the package update/build scripts.
# This file is meant to be sourced, not executed.

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf '==> %s\n' "$*" >&2
}

# fetch helpers
fetch_bin() {
  if [[ -n ${CURL_IMPERSONATE:-} ]]; then
    printf '%s\n' "$CURL_IMPERSONATE"
    return 0
  fi
  # curl-impersonate ships one wrapper per browser profile and each release
  # adds newer ones, so look for the newest chrome wrapper instead of keeping a
  # list here that goes stale. Platform variants (_macos, _android) are
  # skipped: their fingerprint does not match this machine.
  local newest
  newest=$(
    compgen -c curl_chrome 2>/dev/null |
      grep -E '^curl_chrome[0-9]+$' |
      sort -uV |
      tail -n 1
  )
  if [[ -n $newest && -x $(command -v "$newest") ]]; then
    printf '%s\n' "$newest"
    return 0
  fi
  printf 'curl\n'
}

# fetch <user-agent> <curl args...>
fetch() {
  local ua=$1 bin
  shift
  bin=$(fetch_bin)
  if [ "$bin" = curl ]; then
    curl -A "$ua" "$@"
  else
    "$bin" "$@"
  fi
}

# pkgvar <PKGBUILD> <variable>
# Prints the value of a simple `name=value` assignment from a PKGBUILD.
pkgvar() {
  [[ -f $1 ]] || die "missing file: $1"
  sed -n "s/^$2=//p" "$1" | head -n 1
}

# _replace_pkgvar <PKGBUILD> <variable> <value>
# Rewrites a variable without interpolating the value in sed.
_replace_pkgvar() {
  local file=$1 key=$2 value=$3 tmp
  tmp=$(mktemp)
  awk -v key="$key" -v val="$value" '
    index($0, key "=") == 1 { print key "=" val; next }
    { print }
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

# set_pkgvar <PKGBUILD> <variable> <value>
set_pkgvar() {
  local file=$1 key=$2 value=$3
  if grep -qE "^${key}=" "$file"; then
    _replace_pkgvar "$file" "$key" "$value"
  else
    printf '\n%s=%s\n' "$key" "$value" >> "$file"
  fi
}

# bump_pkgrel <PKGBUILD>
bump_pkgrel() {
  local file=$1 rel
  rel=$(pkgvar "$file" pkgrel)
  [[ $rel =~ ^[0-9]+$ ]] || die "unexpected pkgrel in $file: '$rel'"
  set_pkgvar "$file" pkgrel "$((rel + 1))"
  log "$(basename "$(dirname "$(realpath "$file")")"): pkgrel $rel -> $((rel + 1))"
}

# package_dirs <repo-root>
# Prints one absolute path per package directory (sorted).
package_dirs() {
  local root=$1 dir
  for dir in "$root"/packages/*/; do
    [[ -f $dir/PKGBUILD ]] && printf '%s\n' "${dir%/}"
  done
}

# builds_from_source <repo-root> <package>
# True when the package compiles from source (it has a build() function) rather
# than repacking an upstream binary, so its binaries depend on the Arch libraries
# that existed on the day it was built.
builds_from_source() {
  grep -qE '^[[:space:]]*build[[:space:]]*\(\)' "$1/packages/$2/PKGBUILD"
}

# package_filename_matches <filename> <pkgname>
# True when <filename> is exactly <pkgname>-<pkgver>-<pkgrel>-<arch>.pkg.tar.zst
# (a trailing .sig is ignored). pkgver cannot contain a hyphen, so a longer
# package whose name starts with this one — nvdriver-firmware-615 next to
# nvdriver-firmware — does not match.
package_filename_matches() {
  local file=${1##*/} name=$2 rest ver rel arch
  file=${file%.sig}
  [[ $file == *.pkg.tar.zst ]] || return 1
  rest=${file%.pkg.tar.zst}
  arch=${rest##*-}
  [[ -n $arch && $arch != "$rest" ]] || return 1
  rest=${rest%-"$arch"}
  rel=${rest##*-}
  [[ $rel =~ ^[0-9]+$ ]] || return 1
  rest=${rest%-"$rel"}
  [[ $rest == "$name"-* ]] || return 1
  ver=${rest#"$name"-}
  [[ -n $ver && $ver != *-* ]]
}

# package_files <directory> <pkgname>
# Prints every package file in <directory> that belongs to <pkgname>.
package_files() {
  local dir=$1 name=$2 file
  [[ -d $dir ]] || return 0
  for file in "$dir"/*.pkg.tar.zst; do
    [[ -e $file ]] || continue
    package_filename_matches "$file" "$name" && printf '%s\n' "$file"
  done
}

# newest_package_file <directory> <pkgname>
# Prints the newest package file for <pkgname> in <directory>, or nothing.
newest_package_file() {
  package_files "$1" "$2" | sort -V | tail -n 1
}

# published_filename <repo-url> <db-name> <package>
# Prints the newest published package file for <package>, or nothing when the
# package is not in the published repository.
published_filename() {
  local repo_url=$1 db_name=$2 name=$3 db names file
  [[ -n $repo_url ]] || return 1
  db=$(mktemp)
  if ! curl -fsSL --retry 2 --max-time 60 "${repo_url%/}/$db_name.db" -o "$db"; then
    rm -f "$db"
    return 1
  fi
  names=$(tar -xzOf "$db" --wildcards '*/desc' 2>/dev/null || true)
  rm -f "$db"
  while IFS= read -r file; do
    package_filename_matches "$file" "$name" && printf '%s\n' "$file"
  done < <(grep -E '^[^/]+\.pkg\.tar\.zst$' <<<"$names") | sort -V | tail -n 1
}

# sync_verified <verified-dir> <repo-root>
# Copies the verified-dependency records written by a passing re-check
# (`.smoke-verified/<package>.txt`) into packages/<package>/smoke-verified.txt,
# where the plan job reads them to skip a drift set that already passed.
sync_verified() {
  local verified=$1 root=$2 file pkg
  [[ -d $verified ]] || return 0
  for file in "$verified"/*.txt; do
    [[ -f $file ]] || continue
    pkg=$(basename "$file" .txt)
    [[ -f $root/packages/$pkg/PKGBUILD ]] || continue
    cp -f "$file" "$root/packages/$pkg/smoke-verified.txt"
    log "$pkg: recorded that this dependency set passed its re-check"
  done
}

# commit_packages <repo-root>
# Records the shipped package metadata (refreshed PKGBUILDs, dependency
# baselines and verified-dependency records) on the branch. Publishing is the
# only writer, so this is the only place that commits.
commit_packages() {
  local root=$1 pkg_status pkg_list pushed=false attempt
  # Capture the status first: inside a command substitution a failing git (for
  # example "dubious ownership" when the checkout is owned by another user)
  # would look like a clean tree and silently skip the commit.
  pkg_status=$(git -C "$root" status --porcelain -- packages) ||
    die 'git status failed; cannot record the shipped package metadata'
  [[ -n $pkg_status ]] || return 0

  pkg_list=$(printf '%s\n' "$pkg_status" | awk '{print $2}' |
    awk -F/ '{print $2}' | sort -u | paste -sd, -)
  git -C "$root" config user.name 'github-actions[bot]'
  git -C "$root" config user.email '41898282+github-actions[bot]@users.noreply.github.com'
  git -C "$root" add packages
  git -C "$root" commit -m "chore(packages): update ${pkg_list:-metadata}"
  for attempt in 1 2 3; do
    if git -C "$root" push origin "HEAD:${GITHUB_REF_NAME:-main}"; then
      pushed=true
      break
    fi
    git -C "$root" pull --rebase --autostash || true
    sleep $((attempt * 5))
  done
  $pushed || die 'failed to push the updated package metadata'
}
