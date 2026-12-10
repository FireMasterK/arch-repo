#!/usr/bin/env bash
# Training workload for bald, run by scripts/profile.sh while the installed
# build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT is the
# DESTDIR tree (PGO) or the package root (BOLT).
#
# A linker's cost is spread over parsing, symbol resolution, layout and writing,
# and those paths differ per output kind, so the workload links a corpus of real
# programs instead of only printing --help: executables (PIE and not), a shared
# object, a static archive link, LTO bitcode through the linker plugin, a
# many-object link that exercises the parallel layout, WebAssembly, and a relink
# that reuses the incremental cache.
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
root=${PROFILE_ROOT:?PROFILE_ROOT is required}
work=$PROFILE_DATA/train
mkdir -p "$work/src" "$work/obj" "$work/ldbin"

bin=$root/usr/bin/bald
for tool in bald bald-elf bald-macho bald-pe bald-wasm; do
  profile_run_cmd "$root/usr/bin/$tool" --version
done
profile_run_cmd "$bin" --help
profile_run_cmd "$bin" --help-all
for tool in bald-elf bald-macho bald-pe bald-wasm; do
  profile_run_cmd "$root/usr/bin/$tool" --help
done

# A directory GCC can be pointed at with -B: it looks for `ld` there first, so
# the same driver invocations Arch users already run go through Bald.
ln -sf "$bin" "$work/ldbin/ld"
ln -sf "$bin" "$work/ldbin/ld.bfd"
ln -sf "$bin" "$work/ldbin/ld.lld"

gcc_link=(gcc -B"$work/ldbin")
clang_link=(clang --ld-path="$bin")

# --- corpus --------------------------------------------------------------
cat >"$work/src/math.c" <<'EOF'
#include <stdint.h>

uint64_t mix(uint64_t x) {
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccdULL;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53ULL;
    x ^= x >> 33;
    return x;
}

uint64_t fold(const uint64_t *values, unsigned count) {
    uint64_t acc = 0;
    for (unsigned i = 0; i < count; i++) {
        acc = mix(acc + values[i]);
    }
    return acc;
}
EOF
cat >"$work/src/text.c" <<'EOF'
#include <string.h>

unsigned long count_lines(const char *text) {
    unsigned long lines = 1;
    for (const char *p = text; *p; p++) {
        if (*p == '\n') {
            lines++;
        }
    }
    return lines;
}

int same(const char *a, const char *b) {
    return strcmp(a, b) == 0;
}
EOF
cat >"$work/src/main.c" <<'EOF'
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern uint64_t fold(const uint64_t *values, unsigned count);
extern unsigned long count_lines(const char *text);

int main(int argc, char **argv) {
    uint64_t values[512];
    for (unsigned i = 0; i < 512; i++) {
        values[i] = i * 2654435761u;
    }
    const char *input = argc > 1 ? argv[1] : "a\nb\nc\n";
    printf("%llu %lu %zu\n", (unsigned long long)fold(values, 512),
           count_lines(input), strlen(input));
    return EXIT_SUCCESS;
}
EOF
cat >"$work/src/greet.cpp" <<'EOF'
#include <iostream>
#include <map>
#include <string>
#include <vector>

template <typename T>
struct Summer {
    T total{};
    void add(const T &value) { total += value; }
};

int main() {
    Summer<long> summer;
    std::map<std::string, long> counts;
    std::vector<long> values{1, 2, 3, 5, 8, 13};
    for (const long value : values) {
        summer.add(value);
        counts[std::to_string(value)] += value;
    }
    std::cout << std::string("sum=") << summer.total << " groups=" << counts.size() << '\n';
    return 0;
}
EOF
cat >"$work/src/lib.c" <<'EOF'
int shared_answer(void) {
    return 42;
}
EOF
cat >"$work/src/thread.c" <<'EOF'
#include <pthread.h>

static void *worker(void *argument) {
    long *value = argument;
    *value += 1;
    return 0;
}

long run_threads(void) {
    pthread_t threads[4];
    long value = 0;
    for (int i = 0; i < 4; i++) {
        pthread_create(&threads[i], 0, worker, &value);
    }
    for (int i = 0; i < 4; i++) {
        pthread_join(threads[i], 0);
    }
    return value;
}

#ifdef BALD_TRAIN_MAIN
#include <stdio.h>

int main(void) {
    printf("%ld\n", run_threads());
    return 0;
}
#endif
EOF
cat >"$work/src/wasm.c" <<'EOF'
__attribute__((export_name("add")))
int add(int a, int b) {
    return a + b;
}
EOF
# A wider link: many small translation units, which is the case the parallel
# layout and the symbol tables were built for.
for index in $(seq 1 48); do
  cat >"$work/src/unit$index.c" <<EOF
extern int shared_answer(void);
int unit$index(int value) { return value * $index + shared_answer(); }
EOF
done
cat >"$work/src/units.c" <<'EOF'
#include <stdio.h>

int unit1(int);
int unit2(int);
int unit3(int);
int unit4(int);
int unit5(int);
int unit6(int);
int unit7(int);
int unit8(int);
int unit9(int);
int unit10(int);
int unit11(int);
int unit12(int);
int unit13(int);
int unit14(int);
int unit15(int);
int unit16(int);
int unit17(int);
int unit18(int);
int unit19(int);
int unit20(int);
int unit21(int);
int unit22(int);
int unit23(int);
int unit24(int);
int unit25(int);
int unit26(int);
int unit27(int);
int unit28(int);
int unit29(int);
int unit30(int);
int unit31(int);
int unit32(int);
int unit33(int);
int unit34(int);
int unit35(int);
int unit36(int);
int unit37(int);
int unit38(int);
int unit39(int);
int unit40(int);
int unit41(int);
int unit42(int);
int unit43(int);
int unit44(int);
int unit45(int);
int unit46(int);
int unit47(int);
int unit48(int);

int main(void) {
    int total = 0;
#define ADD(n) total += unit##n(total);
    ADD(1) ADD(2) ADD(3) ADD(4) ADD(5) ADD(6) ADD(7) ADD(8)
    ADD(9) ADD(10) ADD(11) ADD(12) ADD(13) ADD(14) ADD(15) ADD(16)
    ADD(17) ADD(18) ADD(19) ADD(20) ADD(21) ADD(22) ADD(23) ADD(24)
    ADD(25) ADD(26) ADD(27) ADD(28) ADD(29) ADD(30) ADD(31) ADD(32)
    ADD(33) ADD(34) ADD(35) ADD(36) ADD(37) ADD(38) ADD(39) ADD(40)
    ADD(41) ADD(42) ADD(43) ADD(44) ADD(45) ADD(46) ADD(47) ADD(48)
#undef ADD
    printf("%d\n", total);
    return 0;
}
EOF

obj=$work/obj
profile_run_cmd gcc -O2 -g -c "$work/src/math.c" -o "$obj/math.o"
profile_run_cmd gcc -O2 -g -c "$work/src/text.c" -o "$obj/text.o"
profile_run_cmd gcc -O2 -g -c "$work/src/main.c" -o "$obj/main.o"
profile_run_cmd gcc -O2 -g -c "$work/src/lib.c" -o "$obj/lib.o" -fPIC
# One object for the threaded link: the same translation unit compiled with a
# main, since a separate one would define run_threads twice.
profile_run_cmd gcc -O2 -g -DBALD_TRAIN_MAIN -c "$work/src/thread.c" -o "$obj/thread-main.o" -pthread
profile_run_cmd clang++ -O2 -g -c "$work/src/greet.cpp" -o "$obj/greet.o"
for index in $(seq 1 48); do
  profile_run_cmd gcc -O2 -g -c "$work/src/unit$index.c" -o "$obj/unit$index.o"
done
profile_run_cmd gcc -O2 -g -c "$work/src/units.c" -o "$obj/units.o"
profile_run_cmd gcc -O2 -g -c "$work/src/lib.c" -o "$obj/units-lib.o"

# --- links ---------------------------------------------------------------
# GNU driver selection, position independent executable, with debug info so
# Bald takes its incremental layout by default.
profile_run_cmd "${gcc_link[@]}" -o "$work/app" "$obj/main.o" "$obj/math.o" "$obj/text.o"
# The same inputs again: the second link is the one that reads the cache.
profile_run_cmd "${gcc_link[@]}" -o "$work/app" "$obj/main.o" "$obj/math.o" "$obj/text.o"
# A non-PIE executable goes through the different relocation and layout paths.
profile_run_cmd "${gcc_link[@]}" -no-pie -o "$work/app-nopie" \
  "$obj/main.o" "$obj/math.o" "$obj/text.o"
# Clang selects the linker by path, which is Bald's documented ELF setup.
profile_run_cmd "${clang_link[@]}" -o "$work/app-clang" \
  "$obj/main.o" "$obj/math.o" "$obj/text.o"
# The ELF-only frontend has its own entry point; drive real links through it so
# its profile is not limited to --version.
profile_run_cmd clang --ld-path="$root/usr/bin/bald-elf" \
  -o "$work/app-elf" "$obj/main.o" "$obj/math.o" "$obj/text.o"
# A C++ link pulls in the C++ runtime and its many shared-library symbols.
profile_run_cmd clang++ --ld-path="$bin" -o "$work/greet" "$obj/greet.o"
# A shared object and a link against it.
profile_run_cmd "${clang_link[@]}" -shared -fPIC -o "$work/libanswer.so" "$obj/lib.o"
profile_run_cmd "${clang_link[@]}" -o "$work/app-shared" \
  "$obj/main.o" "$obj/math.o" "$obj/text.o" -L"$work" -lanswer -Wl,-rpath,"$work"
# A static archive: Bald parses the members and resolves their symbols.
profile_run_cmd ar rcs "$work/libmath.a" "$obj/math.o" "$obj/text.o"
profile_run_cmd "${gcc_link[@]}" -o "$work/app-static" "$obj/main.o" \
  -L"$work" -Wl,-Bstatic -lmath -Wl,-Bdynamic
# Threaded code needs the shared pthread definitions resolved rather than a
# direct libc binding.
profile_run_cmd "${gcc_link[@]}" -o "$work/app-threads" "$obj/thread-main.o" -pthread
# Many inputs: the parallel layout, the symbol table and the hash tables are
# exercised at a size a single-object link never reaches.
profile_run_cmd "${gcc_link[@]}" -o "$work/units" "$obj/units.o" \
  $(for index in $(seq 1 48); do printf '%s ' "$obj/unit$index.o"; done) "$obj/units-lib.o"
# Statistics and a reproducer archive run the reporting paths. The compiler
# driver forwards both options, so the link keeps GCC's default search paths.
profile_run_cmd "${gcc_link[@]}" -Wl,--stats -o "$work/app-stats" \
  "$obj/main.o" "$obj/math.o" "$obj/text.o"
(
  cd "$work" || exit 1
  profile_run_cmd "${gcc_link[@]}" -Wl,--repro -o "$work/app-repro" \
    "$obj/main.o" "$obj/math.o" "$obj/text.o"
)
# --gc-sections, a build ID and RELRO/now are the flags distributions pass.
profile_run_cmd "${gcc_link[@]}" -Wl,--gc-sections -Wl,--build-id=sha1 \
  -Wl,-z,relro,-z,now -o "$work/app-hardened" \
  "$obj/main.o" "$obj/math.o" "$obj/text.o"

# --- LTO -----------------------------------------------------------------
# gcc emits GIMPLE bitcode, which Bald hands to the LLVM plugin, so the whole
# link goes through gcc. clang emits LLVM bitcode, which the same plugin
# compiles for a clang-driven link; both objects must come from one compiler.
profile_run_cmd gcc -O2 -flto=auto -c "$work/src/math.c" -o "$obj/math-lto.o"
profile_run_cmd gcc -O2 -flto=auto -c "$work/src/main.c" -o "$obj/main-lto.o"
profile_run_cmd gcc -O2 -flto=auto -c "$work/src/text.c" -o "$obj/text-lto.o"
profile_run_cmd "${gcc_link[@]}" -flto=auto -o "$work/app-lto" \
  "$obj/main-lto.o" "$obj/math-lto.o" "$obj/text-lto.o"
profile_run_cmd clang -O2 -flto -c "$work/src/text.c" -o "$obj/text-clang-lto.o"
profile_run_cmd clang -O2 -flto -c "$work/src/main.c" -o "$obj/main-clang-lto.o"
profile_run_cmd clang -O2 -flto -c "$work/src/math.c" -o "$obj/math-clang-lto.o"
profile_run_cmd "${clang_link[@]}" -flto -o "$work/app-clang-lto" \
  "$obj/main-clang-lto.o" "$obj/math-clang-lto.o" "$obj/text-clang-lto.o"

# --- WebAssembly ---------------------------------------------------------
# The wasm frontend has its own writer and relocation model; --no-entry keeps
# the module free of a WASI runtime.
profile_run_cmd clang --target=wasm32 -O2 -c "$work/src/wasm.c" -o "$obj/wasm.o"
profile_run_cmd "$root/usr/bin/bald-wasm" --no-entry --export=add \
  -o "$work/module.wasm" "$obj/wasm.o"
profile_run_cmd "$root/usr/bin/bald-wasm" --no-entry --export=add \
  -o "$work/module.wasm" "$obj/wasm.o"
profile_run_cmd "$bin" --no-entry --export=add -o "$work/module.wasm" "$obj/wasm.o"

# Mach-O and PE/COFF frontends: inputs for those formats are not produced by an
# Arch toolchain, and their links do not terminate against a Linux sysroot, so
# only their reporting paths are driven. --help and --version cover the argument
# parsing, format detection and version reporting code.

# A failed link still walks argument parsing and early error reporting. The
# inverse test keeps the expected failure out of the workload's warnings.
profile_run_cmd bash -c '! "$1" -o "$2" "$3"' _ "$bin" "$work/missing" "$obj/does-not-exist.o"

# The links above are the profile: run the binaries to prove the outputs are
# loadable, not just written.
for produced in app app-nopie app-clang app-elf greet app-shared \
  app-static app-threads units app-lto app-clang-lto app-hardened; do
  [[ -x $work/$produced ]] && profile_run_cmd "$work/$produced"
done

profile_log 'bald workload finished'
