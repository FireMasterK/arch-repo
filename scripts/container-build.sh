#!/usr/bin/env bash
# Used by both GitHub Actions and scripts/local-build.sh. Bootstraps an Arch
# container and builds every package listed in $PACKAGES.
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=$(cd -- "$here/.." && pwd)

pacman-key --init >/dev/null
pacman-key --populate archlinux >/dev/null
pacman -Syu --noconfirm --needed git sudo jq python pacman-contrib curl >/dev/null

# install_kache
# Installs the Kache client and engine from the release matching
# packages/kache/PKGBUILD, plus the unversioned compiler-name farm that the
# package itself installs under /usr/lib/kache. The farm goes first on PATH for
# build(), so every C/C++ compiler call goes through Kache without touching a
# PKGBUILD; RUSTC_WRAPPER gives it the Cargo/rustc invocations too.
install_kache() {
  local version arch asset name tmp
  version=$(sed -n 's/^pkgver=//p' "$root/packages/kache/PKGBUILD" | head -n 1)
  [[ -n $version ]] || {
    echo 'kache: cannot read pkgver from packages/kache/PKGBUILD' >&2
    exit 1
  }
  case $(uname -m) in
  x86_64) arch=x86_64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *)
    echo "kache: unsupported architecture $(uname -m)" >&2
    exit 1
    ;;
  esac
  asset="kache-${arch}-unknown-linux-musl.tar.gz"
  tmp=$(mktemp -d)
  curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --max-time 120 \
    -o "$tmp/$asset" \
    "https://github.com/kunobi-ninja/kache/releases/download/v${version}/${asset}"
  curl -fsSL --retry 5 --retry-delay 2 --retry-all-errors --max-time 120 \
    -o "$tmp/$asset.sha256" \
    "https://github.com/kunobi-ninja/kache/releases/download/v${version}/${asset}.sha256"
  (cd "$tmp" && sha256sum -c "$asset.sha256") >/dev/null
  tar -xzf "$tmp/$asset" -C "$tmp"
  install -Dm755 "$tmp/kache" /usr/bin/kache
  install -Dm755 "$tmp/kache-engine" /usr/bin/kache-engine
  install -d /usr/lib/kache
  for name in cc c++ gcc g++ clang clang++ cargo rustdoc; do
    ln -sf /usr/bin/kache "/usr/lib/kache/$name"
  done
  # Marks the farm so another kache on PATH skips it.
  : >/usr/lib/kache/.kache-shims
  rm -rf "$tmp"
}

install_kache

# Kache replaces makepkg's `ccache` BUILDENV: its compiler farm is first on
# PATH for makepkg, and RUSTC_WRAPPER covers Cargo and rustc. The store lives
# in the workspace so CI can restore/save it between runs; the runtime
# directory (sockets, logs, event log) stays on scratch space.
mkdir -p /etc/makepkg.conf.d
# Arch's stock makepkg.conf leaves MAKEFLAGS commented out, which makes plain
# `make` calls run serially. Set it here so every non-CMake/Ninja stage uses
# all cores without each PKGBUILD repeating -j$(nproc).
printf 'BUILDENV=(!distcc color !ccache check !sign)\nPATH="/usr/lib/kache:$PATH"\nMAKEFLAGS="-j%s"\n' "$(nproc)" \
  >/etc/makepkg.conf.d/10-kache.conf
export KACHE_CACHE_DIR=${KACHE_CACHE_DIR:-$root/.kache}
export KACHE_RUNTIME_DIR=${KACHE_RUNTIME_DIR:-/tmp/kache-runtime}
export KACHE_MAX_SIZE=${KACHE_MAX_SIZE:-1G}
export RUSTC_WRAPPER=${RUSTC_WRAPPER:-/usr/bin/kache}
# makepkg exports SOURCE_DATE_EPOCH=$(date +%s) when it is unset, and kache
# includes that value in every C/C++ cache key. Pin it to 0 (kache's own
# default) so the same compile hits across runs instead of missing every time.
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-0}

uid=${LOCAL_UID:-1000}
gid=${LOCAL_GID:-1000}
if ! id builder >/dev/null 2>&1; then
  group=$(getent group "$gid" | cut -d: -f1 || true)
  if [[ -z $group ]]; then
    groupadd -g "$gid" builder
    group=builder
  fi
  useradd -m -u "$uid" -g "$group" builder || useradd -m builder
fi
printf 'builder ALL=(ALL) NOPASSWD: ALL\n' >/etc/sudoers.d/builder
chmod 0440 /etc/sudoers.d/builder
mkdir -p "$KACHE_CACHE_DIR" "$KACHE_RUNTIME_DIR"
chown -R "$uid:$gid" "$root"
chown "$uid:$gid" "$KACHE_CACHE_DIR" "$KACHE_RUNTIME_DIR"
runuser -u builder -- env \
  HOME=/home/builder \
  KACHE_CACHE_DIR="$KACHE_CACHE_DIR" \
  KACHE_RUNTIME_DIR="$KACHE_RUNTIME_DIR" \
  KACHE_MAX_SIZE="$KACHE_MAX_SIZE" \
  SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
  kache daemon start >/dev/null

export GITHUB_WORKSPACE=$root
export PACKAGER='Kavin <20838718+FireMasterK@users.noreply.github.com>'
for pkg in ${PACKAGES:-}; do
  echo "==> building $pkg"
  runuser -u builder -- env \
    HOME=/home/builder \
    GITHUB_WORKSPACE="$root" \
    PACKAGE="$pkg" \
    FORCE="${FORCE:-false}" \
    SKIP_UPDATE="${SKIP_UPDATE:-false}" \
    KACHE_CACHE_DIR="$KACHE_CACHE_DIR" \
    KACHE_RUNTIME_DIR="$KACHE_RUNTIME_DIR" \
    KACHE_MAX_SIZE="$KACHE_MAX_SIZE" \
    RUSTC_WRAPPER="$RUSTC_WRAPPER" \
    SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH" \
    GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-}" \
    GITHUB_TOKEN="${GITHUB_TOKEN:-}" \
    PROFILE_ENABLE="${PROFILE_ENABLE:-true}" \
    bash "$root/scripts/build-package.sh"
done
