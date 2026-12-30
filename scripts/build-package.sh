#!/usr/bin/env bash
# Build one package and stage the build products plus the refreshed metadata.
#
# Environment:
#   PACKAGE  - package directory name (required)
#   FORCE    - "true" to bump pkgrel and rebuild an unchanged version
#   SKIP_UPDATE - "true" to rebuild without running update.sh
#   GITHUB_WORKSPACE - repo root (defaults to this script's parent)
#   SRCDEST  - makepkg download cache (defaults to <repo>/.srcdest)
set -euo pipefail

: "${PACKAGE:?PACKAGE is required}"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${GITHUB_WORKSPACE:-$(cd -- "$here/.." && pwd)}
# shellcheck source=lib.sh
source "$here/lib.sh"

dir=$root/packages/$PACKAGE
[[ -f $dir/PKGBUILD ]] || die "no PKGBUILD for package '$PACKAGE'"

cd "$dir"

# An updater can be skipped to rebuild the version already in the tree (used by
# the smoke-test retry, which must not pick up a new upstream release).
if [[ -f update.sh && ${SKIP_UPDATE:-false} != true ]]; then
  before_pkgbuild=$(<PKGBUILD)
  bash update.sh
  after_pkgbuild=$(<PKGBUILD)
else
  before_pkgbuild='' after_pkgbuild=''
fi

# Only bump pkgrel when the updater left the PKGBUILD untouched; a fresh
# upstream version or kernel pin already sets pkgrel itself (to 1 or +1).
if [[ ${FORCE:-false} == true && $before_pkgbuild == "$after_pkgbuild" ]]; then
  bump_pkgrel PKGBUILD
fi

# install_deps <label> <dependency>...
# Installs the dependencies that exist in the configured repos. Entries that do
# not (for example a sibling package from this repo) are skipped, because
# makepkg runs with --nodeps.
install_deps() {
  local label=$1 dep
  shift
  local -a available=()

  for dep in "$@"; do
    dep=${dep%%[<>=]*}
    [[ -n $dep ]] || continue
    if pacman -Si "$dep" >/dev/null 2>&1; then
      available+=("$dep")
    else
      log "skipping $label '$dep' (not in the sync repos)"
    fi
  done

  ((${#available[@]})) || return 0
  log "installing $label: ${available[*]}"
  sudo pacman -S --needed --noconfirm --asdeps "${available[@]}"
}

# srcinfo_field <field>
# Prints the values of a .SRCINFO field, one per line, without version bounds.
srcinfo_field() {
  makepkg --printsrcinfo |
    sed -n "s/^[[:space:]]*$1 = //p" |
    sed 's/[<>=].*//' |
    sort -u
}

install_makedepends() {
  local -a deps=()
  mapfile -t deps < <(srcinfo_field makedepends)
  install_deps makedepends "${deps[@]}"
}

# Profiling is opt-in per package through profile.conf. PROFILE_ENABLE defaults
# to true so CI, local builds and smoke retries all produce the same artifact;
# set it to false for a quick unprofiled build. A package without profile.conf
# is never profiled.
profile_conf=$dir/profile.conf
profile_on=false
profile_mode=off
profile_gui=false
profile_extra_deps=()
if [[ -f $profile_conf && ${PROFILE_ENABLE:-true} == true ]]; then
  # The recipe is read in a subshell so a typo in it cannot change this shell,
  # then handed back as tab-separated fields.
  profile_state=$(PROFILE_ENABLE=true bash -c '
    source "$1"
    source "$2"
    printf "%s\t%s\t%s\n" "${PROFILE_MODE:-off}" "${PROFILE_GUI:-false}" "${PROFILE_DEPS[*]:-}"
  ' _ "$here/profile.sh" "$profile_conf")
  IFS=$'\t' read -r profile_mode profile_gui profile_deps_extra <<<"$profile_state"
  read -r -a profile_extra_deps <<<"$profile_deps_extra"
  [[ $profile_mode != off ]] && profile_on=true
fi

export PROFILE_ENABLE=$profile_on
if [[ $profile_on == true ]]; then
  export PROFILE_LIB=$here/profile.sh
  export PROFILE_LIB_DIR=$here
  # Instrumented and profile-use objects are single-use; keeping them in the
  # shared ccache would evict useful entries and never produce a hit.
  export CCACHE_DISABLE=1
  log "profiling $PACKAGE: mode=$profile_mode gui=$profile_gui (ccache disabled)"
fi

install_makedepends
if [[ $profile_on == true ]]; then
  # Running the training workload needs the package's runtime dependencies, not
  # just its build dependencies. BOLT needs clang for its instrumentation
  # runtime; a GUI workload needs a compositor and a software renderer.
  profile_deps=()
  if [[ $profile_mode == *bolt* ]]; then
    profile_deps+=(clang llvm-bolt file)
  fi
  if [[ $profile_gui == true ]]; then
    # Weston covers the Wayland paths; Xvfb, a small window manager and xdotool
    # let a workload type into the application and open its dialogs.
    profile_deps+=(weston mesa dbus xorg-server-xvfb xdotool openbox)
  fi
  profile_deps+=("${profile_extra_deps[@]}")
  mapfile -t runtime_deps < <(srcinfo_field depends)
  install_deps 'profile dependencies' "${profile_deps[@]}" "${runtime_deps[@]}"
fi

export SRCDEST=${SRCDEST:-$root/.srcdest}
mkdir -p "$SRCDEST"

log "updating checksums ($PACKAGE)"
updpkgsums

log "generating .SRCINFO ($PACKAGE)"
makepkg --printsrcinfo >.SRCINFO

log "building $PACKAGE $(pkgvar PKGBUILD pkgver)-$(pkgvar PKGBUILD pkgrel)"

# Remove packages from earlier builds first; makepkg names its output, so a
# leftover file would otherwise be copied to out/ as if it were just built.
rm -f ./*.pkg.tar.zst

makepkg --nodeps --nocheck --noconfirm --force

shopt -s nullglob
built=(./*.pkg.tar.zst)
((${#built[@]})) || die "makepkg produced no package for '$PACKAGE'"

out=$root/out
mkdir -p "$out"
# Drop stale packages for this package so out/ only holds the new build; the
# smoke retry selects the newest file there. Match the package name exactly so
# a longer sibling (nvdriver-firmware-615) is not removed with nvdriver-firmware.
while IFS= read -r stale; do
  [[ -n $stale ]] || continue
  rm -f "$stale"
done < <(package_files "$out" "$PACKAGE")
rm -f "$out/$PACKAGE"-debug-*.pkg.tar.zst

# makepkg (pacman 7) writes the epoch into the package filename, as in
# "mpv-2:0.42.0-1-x86_64.pkg.tar.zst". A colon is rejected by
# actions/upload-artifact, has to be percent-encoded in a URL and is reserved on
# some filesystems, so the published file keeps the usual name-version-rel-arch
# shape. The epoch stays in .PKGINFO, which is what pacman compares versions
# with, so the package still outranks the same version without one.
staged_name() { basename "$1" | sed -E 's/-[0-9]+:/-/'; }

for file in "${built[@]}"; do
  cp -f "$file" "$out/$(staged_name "$file")"
done
cp -f PKGBUILD "$out/PKGBUILD.$PACKAGE"
cp -f .SRCINFO "$out/SRCINFO.$PACKAGE"

# Profiles are build inputs, not package contents, but the counters and BOLT
# statistics are the only evidence of what the training run actually covered.
if [[ $profile_on == true && -s $dir/src/.profile/stats.txt ]]; then
  cp -f "$dir/src/.profile/stats.txt" "$out/PROFILE.$PACKAGE.txt"
  if [[ -n ${GITHUB_STEP_SUMMARY:-} ]]; then
    {
      printf '### Profile: %s\n\n```\n' "$PACKAGE"
      cat "$dir/src/.profile/stats.txt"
      printf '```\n'
    } >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
fi

log "staged $(staged_name "${built[0]}")"
