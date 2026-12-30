#!/usr/bin/env bash
# Training workload for kache, run by scripts/profile.sh while the installed
# build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT is the
# DESTDIR tree (PGO) or the package root (BOLT).
#
# The workload has two halves. The first walks the client: argument parsing, the
# completion generator, the JSON envelope, setup checks and the store
# diagnostics. The second gives the engine real work to cache: a Cargo workspace
# whose binary sits on top of a library, a build-dependency and a proc macro,
# built twice (miss, then hit), a C object compiled through the shim farm, and
# the statistics that describe both.
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${PROFILE_ROOT:?PROFILE_ROOT is required}
bin=$root/usr/bin/kache
work=$PROFILE_DATA/train
shims=$root/usr/lib/kache
mkdir -p "$work/home" "$work/cargo" "$work/cache" "$work/config" "$work/data"

export PATH="$root/usr/bin:$PATH"
export HOME="$work/home"
export CARGO_HOME="$work/cargo"
export XDG_CACHE_HOME="$work/cache"
export XDG_CONFIG_HOME="$work/config"
export XDG_DATA_HOME="$work/data"
# Keep the reports one line each; colors and paging read the terminal.
export NO_COLOR=1
export TERM=dumb
export KACHE_PAGER=cat
# The profiled build exports the shared store's settings with caching disabled;
# this workload exercises the installed client's cache itself, so give it a
# private store, runtime and daemon instead of the build's.
unset KACHE_DISABLED KACHE_CACHE_DIR KACHE_RUNTIME_DIR KACHE_MAX_SIZE RUSTC_WRAPPER
export KACHE_CACHE_DIR="$work/cache/store"
export KACHE_RUNTIME_DIR="$work/runtime"

# --- client surfaces ------------------------------------------------------
profile_run_cmd "$bin" --version
profile_run_cmd "$bin" --json --version
profile_run_cmd "$bin" --help
profile_run_cmd "$bin" --json --help
profile_run_cmd "$bin" doctor
profile_run_cmd "$bin" doctor --json
# The probe compiles, stores and restores a tiny translation unit in an
# isolated local cache, which is the whole cache path in one command.
profile_run_cmd "$bin" doctor --probe
profile_run_cmd "$bin" init --check
profile_run_cmd "$bin" stats
profile_run_cmd "$bin" stats --json
profile_run_cmd "$bin" list --no-pager
profile_run_cmd "$bin" explain
profile_run_cmd "$bin" targets
profile_run_cmd "$bin" clean --dry-run
profile_run_cmd "$bin" daemon status
profile_run_cmd "$bin" key --help
shell=
for shell in bash zsh fish elvish; do
  profile_run_cmd "$bin" completions "$shell"
done

# --- engine work ----------------------------------------------------------
# A workspace, not a lone crate: the binary depends on a normal library, a
# build-dependency that its build script runs, and a proc macro the compiler
# loads, so one build is several distinct rustc units instead of just the root
# crate. All of them are path dependencies, which keeps the workload offline:
# nothing is fetched from a registry, and the cache paths are the build's own.
proj=$work/proj
mkdir -p "$proj/app/src" "$proj/deps/knum/src" "$proj/deps/kbuild/src" \
  "$proj/deps/kmacros/src"
cat >"$proj/Cargo.toml" <<'EOF'
[workspace]
resolver = "2"
members = ["app", "deps/knum", "deps/kbuild", "deps/kmacros"]
# The dependencies are built because the binary asks for them, the way a real
# workspace builds, not as standalone targets of their own.
default-members = ["app"]

[profile.release]
lto = false
EOF

# A normal library dependency: compiled for the target, linked into the binary.
cat >"$proj/deps/knum/Cargo.toml" <<'EOF'
[package]
name = "knum"
version = "0.1.0"
edition = "2021"
EOF
cat >"$proj/deps/knum/src/lib.rs" <<'EOF'
pub fn mix(mut value: u64) -> u64 {
    value ^= value >> 33;
    value = value.wrapping_mul(0xff51_afd7_ed55_8ccd);
    value ^= value >> 33;
    value = value.wrapping_mul(0xc4ce_b9fe_1a85_ec53);
    value ^ (value >> 33)
}

pub fn fold(values: &[u64]) -> u64 {
    values.iter().fold(0, |hash, &value| mix(hash ^ value))
}
EOF

# A build-dependency: compiled for the host and linked into build.rs.
cat >"$proj/deps/kbuild/Cargo.toml" <<'EOF'
[package]
name = "kbuild"
version = "0.1.0"
edition = "2021"
EOF
cat >"$proj/deps/kbuild/src/lib.rs" <<'EOF'
pub fn primes(count: usize) -> Vec<u64> {
    let mut found: Vec<u64> = Vec::with_capacity(count);
    let mut candidate = 2u64;
    while found.len() < count {
        if found.iter().all(|prime| candidate % prime != 0) {
            found.push(candidate);
        }
        candidate += 1;
    }
    found
}
EOF

# A proc macro: compiled for the host, then loaded by rustc during the build.
# It needs nothing but `proc_macro`, so the workspace still stays offline.
cat >"$proj/deps/kmacros/Cargo.toml" <<'EOF'
[package]
name = "kmacros"
version = "0.1.0"
edition = "2021"

[lib]
proc-macro = true
EOF
cat >"$proj/deps/kmacros/src/lib.rs" <<'EOF'
use proc_macro::TokenStream;

/// `fib_table!(N)` expands to `pub const FIB_TABLE: [u64; N]` with the first N
/// Fibonacci numbers computed here, in the macro.
#[proc_macro]
pub fn fib_table(input: TokenStream) -> TokenStream {
    let count: usize = input.to_string().trim().parse().expect("expected a count");
    let mut values = Vec::with_capacity(count);
    let (mut low, mut high) = (0u64, 1u64);
    for _ in 0..count {
        values.push(low);
        let next = low.wrapping_add(high);
        low = high;
        high = next;
    }
    let body = values
        .iter()
        .map(|value| format!("{value}u64"))
        .collect::<Vec<_>>()
        .join(", ");
    format!("pub const FIB_TABLE: [u64; {count}] = [{body}];")
        .parse()
        .expect("generated tokens")
}
EOF

cat >"$proj/app/Cargo.toml" <<'EOF'
[package]
name = "kache-probe"
version = "0.1.0"
edition = "2021"

[dependencies]
knum = { path = "../deps/knum" }
kmacros = { path = "../deps/kmacros" }

[build-dependencies]
kbuild = { path = "../deps/kbuild" }
EOF
# The build script runs the build-dependency and writes a generated table into
# OUT_DIR, which the binary then `include!`s: a cached build-script run.
cat >"$proj/app/build.rs" <<'EOF'
use std::env;
use std::fs;
use std::path::PathBuf;

fn main() {
    let out_dir = PathBuf::from(env::var_os("OUT_DIR").expect("cargo sets OUT_DIR"));
    let primes = kbuild::primes(24);
    let body = primes
        .iter()
        .map(|value| format!("{value}u64"))
        .collect::<Vec<_>>()
        .join(", ");
    let source = format!("pub const PRIMES: [u64; {}] = [{body}];\n", primes.len());
    fs::write(out_dir.join("primes.rs"), source).expect("write the generated table");
    println!("cargo:rerun-if-changed=build.rs");
}
EOF
cat >"$proj/app/src/main.rs" <<'EOF'
use knum::fold;

kmacros::fib_table!(24);

mod primes {
    include!(concat!(env!("OUT_DIR"), "/primes.rs"));
}

fn main() {
    let mut values = [0u64; 24];
    for (index, slot) in values.iter_mut().enumerate() {
        *slot = FIB_TABLE[index] ^ primes::PRIMES[index];
    }
    println!("{}", fold(&values));
}
EOF

# A first build fills the cache -- the proc macro, the build-dependency, the
# build-script run and the binary -- and a second one asks for exactly the same
# rustc invocations, which is where a hit is measured.
(
  cd "$proj" || exit 1
  export RUSTC_WRAPPER="$bin"
  profile_run_cmd cargo build --release --offline
  profile_run_cmd env CARGO_TARGET_DIR="$proj/target-again" \
    cargo build --release --offline
)

# The C half goes through the compiler-name farm, the way `kache init` wires a
# Make or CMake build: the same object compiled twice.
cat >"$work/probe.c" <<'EOF'
#include <stdio.h>

static unsigned long collatz(unsigned long n) {
    unsigned long steps = 0;
    while (n != 1) {
        n = n % 2 ? 3 * n + 1 : n / 2;
        steps++;
    }
    return steps;
}

int main(void) {
    unsigned long total = 0;
    for (unsigned long n = 1; n < 5000; n++) {
        total += collatz(n);
    }
    printf("%lu\n", total);
    return 0;
}
EOF
if [[ -x $shims/gcc ]]; then
  profile_run_cmd "$shims/gcc" -O2 -c "$work/probe.c" -o "$work/probe.o"
  profile_run_cmd "$shims/gcc" -O2 -c "$work/probe.c" -o "$work/probe-again.o"
fi

# The reports now describe a real build: hits, misses and the daemon that served
# them. The JSON form runs the report path that integrations consume.
profile_run_cmd "$bin" stats
profile_run_cmd "$bin" stats --last-build
profile_run_cmd "$bin" stats --full --json
profile_run_cmd "$bin" explain
profile_run_cmd "$bin" daemon status
profile_run_cmd "$bin" daemon stop

profile_log 'kache workload finished'
