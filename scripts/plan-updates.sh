#!/usr/bin/env bash
# Run every package's update.sh and report which packages need a rebuild.
#
# Outputs (to $GITHUB_OUTPUT when running in Actions):
#   matrix          - JSON array of package names to build
#   has_updates     - "true" when matrix is non-empty
#   test_candidates - JSON array of published source packages whose dependency
#                     drift should be checked (see scripts/plan-smoke-tests.sh)
#   failed          - comma separated list of packages whose updater failed
#   removed         - space separated package names to remove from the
#                     repository: the push's deletions plus published packages
#                     whose directory no longer exists
#
# Environment:
#   PACKAGES        - space separated package names to consider (default: all)
#   FORCE           - "true" to also rebuild a package whose upstream version
#                     did not change, with a pkgrel bump
#   FORCE_PACKAGES  - space separated names FORCE applies to (default: every
#                     package considered), so a push can force only what it
#                     touched instead of the whole repository
#   REMOVED_FROM_PUSH - space separated package names whose directories the
#                     pushed commit deleted
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/.." && pwd)
# shellcheck source=lib.sh
source "$here/lib.sh"

force=${FORCE:-false}
read -r -a filter <<<"${PACKAGES:-}"
read -r -a force_filter <<<"${FORCE_PACKAGES:-}"
push_removals=()
if [[ -n ${REMOVED_FROM_PUSH:-} ]]; then
  read -r -a push_removals <<<"$REMOVED_FROM_PUSH"
fi

contains() {
  local needle=$1 candidate
  shift
  for candidate in "$@"; do
    [[ $candidate == "$needle" ]] && return 0
  done
  return 1
}

# True when this package should be rebuilt even though its version is unchanged.
force_pkg() {
  [[ $force == true ]] || return 1
  ((${#force_filter[@]})) || return 0
  contains "$1" "${force_filter[@]}"
}

# The published repository is read at most once per run, and only when a
# package's version did not change. A package nobody has published (typically a
# binary repack added by a push that did not force it) has to be built once: its
# updater reports it as up to date from then on, so waiting for a version change
# would leave it out of the repository indefinitely.
published=''
published_state=
ensure_published() {
  [[ -n $published_state ]] && return 0
  if published=$("$here/published-packages.sh"); then
    published_state=known
  else
    log 'warning: could not list the published repository; skipping the unpublished-package check'
    published_state=unknown
  fi
}

# published_as <package-name>
# True when the repository lists this package. An unreadable repository counts
# as published, so a transient S3 error cannot schedule every package for a
# rebuild.
published_as() {
  [[ $published_state == known ]] || return 0
  awk -v name="$1" '$0 == name { found = 1 } END { exit !found }' <<<"$published"
}

# package_names <package-dir>
# Prints every pkgname the package builds (a split package has several). The
# directory name is the fallback so a missing .SRCINFO cannot make a published
# package look deleted.
package_names() {
  local names
  names=$(sed -n 's/^pkgname = //p' "$1/.SRCINFO" 2>/dev/null)
  if [[ -n $names ]]; then
    printf '%s\n' "$names"
  else
    basename "$1"
  fi
}

# package_published <package-dir>
# True when the repository lists any of the package's names.
package_published() {
  local name
  while IFS= read -r name; do
    published_as "$name" && return 0
  done < <(package_names "$1")
  return 1
}

changed=()
failed=()
# pkgver per package, used by the workflow to key the source-download cache.
declare -A versions=()

while IFS= read -r dir; do
  pkg=$(basename "$dir")

  if ((${#filter[@]})) && ! contains "$pkg" "${filter[@]}"; then
    continue
  fi

  # Packages without an updater are rebuilt when forced (a push that touched
  # them, or an explicit `force`), so they can be maintained by hand. A package
  # the repository has never published is scheduled anyway: nothing else would
  # notice it, and waiting for a manual force would leave it unpublished.
  if [[ ! -f $dir/update.sh ]]; then
    versions[$pkg]=$(pkgvar "$dir/PKGBUILD" pkgver)
    if force_pkg "$pkg"; then
      log "$pkg: no updater, scheduling rebuild"
      changed+=("$pkg")
    else
      ensure_published
      if ! package_published "$dir"; then
        log "$pkg: no updater and not in the published repository, scheduling a build"
        changed+=("$pkg")
      fi
    fi
    continue
  fi

  before_pkgbuild=$(<"$dir/PKGBUILD")

  if ! (cd "$dir" && bash update.sh); then
    printf '::warning title=Updater failed::%s\n' "$pkg" >&2
    failed+=("$pkg")
    continue
  fi

  after_pkgver=$(pkgvar "$dir/PKGBUILD" pkgver)
  after_pkgbuild=$(<"$dir/PKGBUILD")
  versions[$pkg]=$after_pkgver

  # Compare the whole PKGBUILD, not just pkgver. An updater can change the
  # package without moving pkgver: the precompiled nvdriver packages raise
  # pkgrel and move _kernelver when their kernel is rebuilt, and mpv raises
  # pkgrel when one of its vendored libraries moves. Any rewrite from the
  # updater has to schedule a build, or those updates never publish.
  if [[ $after_pkgbuild != "$before_pkgbuild" ]]; then
    changed+=("$pkg")
  elif force_pkg "$pkg"; then
    bump_pkgrel "$dir/PKGBUILD"
    changed+=("$pkg")
  else
    # Nothing changed upstream, but a package that has never been published
    # still needs one build. Use the packaged name, which can differ from the
    # directory name.
    ensure_published
    if ! package_published "$dir"; then
      log "$pkg: not in the published repository, scheduling a build"
      changed+=("$pkg")
    fi
  fi
done < <(package_dirs "$root")

# Published packages with no package directory are removals: a deleted directory
# is not a rebuild. Reconciling this way also catches a deletion whose push run
# was skipped because an older run was still going. The local name set is built
# from every package, not just the ones this run considers, so filtering with
# PACKAGES cannot make unrelated packages look deleted.
removed=("${push_removals[@]}")
all_names=()
while IFS= read -r dir; do
  while IFS= read -r name; do
    # makepkg also ships a `<name>-debug` package from the same directory when
    # debug is enabled, and that is a separate db entry of its own.
    all_names+=("$name" "$name-debug")
  done < <(package_names "$dir")
done < <(package_dirs "$root")

ensure_published
if [[ $published_state == known ]]; then
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    contains "$name" "${all_names[@]}" && continue
    log "$name: published but has no package directory, scheduling its removal"
    removed+=("$name")
  done <<<"$published"
fi
# A removed package's debug build has its own entry and files, so remove it too.
# Only when the repository says it exists: not every package ships one.
if [[ $published_state == known ]]; then
  companions=()
  for name in "${removed[@]}"; do
    [[ $name == *-debug ]] && continue
    published_as "$name-debug" && companions+=("$name-debug")
  done
  if ((${#companions[@]})); then
    removed+=("${companions[@]}")
  fi
fi
if ((${#removed[@]})); then
  mapfile -t removed < <(printf '%s\n' "${removed[@]}" | sort -u)
fi

# Source packages whose published build may no longer match the Arch packages
# it runs against. Packages built in this run are always tested; the rest are
# filtered by scripts/plan-smoke-tests.sh, which compares dependency versions
# once for the whole set so a quiet scheduled run starts no smoke jobs at all.
candidates=()
while IFS= read -r dir; do
  pkg=$(basename "$dir")

  if ((${#filter[@]})) && ! contains "$pkg" "${filter[@]}"; then
    continue
  fi
  contains "$pkg" "${changed[@]}" && continue
  builds_from_source "$root" "$pkg" || continue
  [[ -f $dir/build-env.txt ]] || continue
  candidates+=("$pkg")
done < <(package_dirs "$root")

# Packages that compile from source. The build job uses this to decide which
# matrix entries have anything to put in the compiler cache.
sources=()
while IFS= read -r dir; do
  pkg=$(basename "$dir")
  builds_from_source "$root" "$pkg" && sources+=("$pkg")
done < <(package_dirs "$root")

matrix='[]'
if ((${#changed[@]})); then
  matrix=$(printf '%s\n' "${changed[@]}" | jq -R . | jq -sc .)
fi

test_candidates='[]'
if ((${#candidates[@]})); then
  test_candidates=$(printf '%s\n' "${candidates[@]}" | jq -R . | jq -sc .)
fi

source_matrix='[]'
if ((${#sources[@]})); then
  source_matrix=$(printf '%s\n' "${sources[@]}" | jq -R . | jq -sc .)
fi

# package -> pkgver, so the build job can key its download cache by version: a
# new upstream release must not restore (and then throw away) the old sources.
versions_json=$(
  for pkg in "${!versions[@]}"; do
    printf '%s\t%s\n' "$pkg" "${versions[$pkg]}"
  done | jq -R 'split("\t") | {(.[0]): .[1]}' | jq -sc 'add // {}'
)

failed_csv=$(IFS=,; echo "${failed[*]-}")

emit() {
  if [[ -n ${GITHUB_OUTPUT:-} ]]; then
    printf '%s\n' "$1" >>"$GITHUB_OUTPUT"
  else
    printf '%s\n' "$1"
  fi
}

emit "matrix=$matrix"
emit "has_updates=$([[ ${#changed[@]} -gt 0 ]] && echo true || echo false)"
emit "test_candidates=$test_candidates"
emit "source_matrix=$source_matrix"
emit "versions=$versions_json"
emit "failed=$failed_csv"
emit "removed=${removed[*]-}"

if ((${#changed[@]})); then
  log "to build: ${changed[*]}"
else
  log 'all packages are up to date'
fi
if ((${#removed[@]})); then
  log "to remove from the repository: ${removed[*]}"
fi
