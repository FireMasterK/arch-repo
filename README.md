# arch-repo

A self-updating Arch Linux package repository, built and published by GitHub
Actions. It checks upstream every 30 minutes, rebuilds only the packages whose
version changed, and publishes a pacman database plus packages to an
S3-compatible bucket behind a CDN.

See [PACKAGES.md](PACKAGES.md) for the package list and where each version
comes from.

## How it works

```
schedule (*/30) ─► plan ─────────► build (matrix, archlinux container) ─► publish
                    │                 │                                  │
                    │ runs            │ one container per package        │ repo-add + aws s3 cp
                    │ packages/       │                                  │ commits refreshed PKGBUILDs
                    │ */update.sh     ▼                                  ▼
                │           smoke (matrix, headless Wayland)   S3 bucket (+ CDN)
                ▼                 │ re-checks published builds when deps moved
              matrix of changed pkgs
```

1. `plan` runs every `packages/*/update.sh`. An updater resolves the latest
   upstream version and rewrites `pkgver`, `pkgrel` and the upstream commit in
   the PKGBUILD. Unchanged packages are skipped. An updater may also rewrite
   package-specific helper variables (for example the Electron major a `.deb`
   bundles).
2. `build` runs one Arch container per changed package: `updpkgsums`,
   `makepkg --printsrcinfo`, `makepkg`, then uploads the package and refreshed
   metadata as a workflow artifact.
3. `smoke` installs each built package into a clean `archlinux:latest`
   container, starts it under a headless Wayland compositor, and checks that it
   actually opens a window (see [Startup checks](#startup-checks)). Source
   packages that were not rebuilt are re-checked too, but only when one of their
   runtime dependencies has a new version. A package built in this run is tested
   as-is; a failure opens a GitHub issue with the logs and is never followed by
   another build of the same package. A published build that fails its
   dependency-drift re-check is rebuilt once against the current Arch packages
   and retested; if it still fails, an issue is opened. Failures do not block
   publishing.
4. `publish` restores the current `arch-repo.db` from S3, removes the entries of
   packages whose directory the push deleted, runs `repo-add`,
   uploads the packages first and the database last (so the db never points at
   a missing object), prunes old versions, and commits the refreshed PKGBUILDs
   back to `main`. A package rebuilt by the smoke job replaces the original
   build of the same version. When a run only re-checked published builds and
   nothing was rebuilt, this job leaves the bucket alone and commits at most the
   re-check records.

Because the publishing token is `GITHUB_TOKEN`, the bot's commit does not
re-trigger the workflow.

### Caching

The workflow stores three things in the Actions cache so a run only downloads
what actually changed:

| Cache key | Contents | Used by |
| --- | --- | --- |
| `curl-impersonate-<version>-*` | the extracted curl-impersonate binary (newest release, resolved per run) | `plan` |
| `srcdest-<package>-<pkgver>` | upstream sources in makepkg's `SRCDEST` | `build`, published re-check rebuild in `smoke` |
| `kache-<package>-*` | kache compiler results | source builds in `build`, published re-check rebuild in `smoke` |

Only source packages (`build()` in the PKGBUILD) use kache; the binary repacks
have nothing to compile.
`scripts/container-build.sh` installs the Kache client and engine from the
release matching `packages/kache/PKGBUILD` and puts its compiler-name farm
(`/usr/lib/kache`) first on `PATH` through `/etc/makepkg.conf.d`, replacing
makepkg's `ccache` `BUILDENV`; `RUSTC_WRAPPER` routes Cargo/rustc invocations
through it too, so no PKGBUILD needs to change. Both C/C++ and Rust compiles are
cached, and the store is capped at 1 GiB (`KACHE_MAX_SIZE`). The build pins
`SOURCE_DATE_EPOCH=0` (kache's default) because makepkg otherwise stamps each
run with the current time, which kache includes in C/C++ cache keys. Each build
job prints `kache stats`, which shows whether a compile was served from the
cache.

The download cache is keyed by the version the plan job resolved, so a new
upstream release starts from an empty `SRCDEST` instead of restoring the old
release and throwing it away; a rebuild of the same version (push, `force`, or
a published re-check retry) reuses it. kache is restored by key prefix (newest first)
because its entries are content-addressed and stay valid across versions; it is
saved once per package version and `gcc` version, so repeated rebuilds do not
keep adding multi-hundred-megabyte cache entries.

`scripts/prune-srcdest.sh` runs after every build and deletes downloads that the
version just built does not reference, in case a cache outlives the sources it
was created for (Grok Build's deb alone is ~225 MiB). kache evicts its own entries
above `KACHE_MAX_SIZE`, and `smoke` only restores it (restore-only, never saves)
for a possible published re-check rebuild.

Arch package downloads are deliberately not cached: a fresh `archlinux` image
typically needs only a few MiB of upgrades and ~30 MiB of makedepends, which is
less than restoring a package cache would cost. Docker images are not cached
either; `archlinux:latest` is pulled per smoke job.

To inspect or clear the caches, use the repository's *Actions → Caches* page or
`gh cache list` / `gh cache delete`. Deleting a cache only costs one slower run.

### Why S3 and a CDN?

Package files are 100–250 MiB each, and the db is rewritten on every publish.
Object storage keeps both out of git entirely, lets the db be replaced in place
with a short TTL, and serves packages with a long immutable cache — none of
which a git repository or GitHub Pages can do at this size.

MEGA S4 is used because it is S3-compatible and has no egress fees; any
S3-compatible store works, including AWS S3, R2 and MinIO.

## Installing packages

Replace `REPO_URL` with the public base URL of the bucket (the CDN hostname, or
`https://<bucket>.<endpoint>`):

```ini
[arch-repo]
SigLevel = Optional TrustAll
Server = https://REPO_URL
```

Then:

```bash
sudo pacman -Sy arch-repo
sudo pacman -S <package>
```

Pacman appends `arch-repo.db`, `arch-repo.files` and package filenames to that
URL, so the bucket must serve those objects at its root (or set `S3_PREFIX` and
append it to `Server`).

The database is cached for at most 60 seconds; package files are served
`immutable` for a year. If a CDN sits in front of the bucket, set
`CLOUDFRONT_DISTRIBUTION_ID` so the db is invalidated right after each publish
instead of waiting for the TTL.

> The repo is unsigned by default. `SigLevel = Optional TrustAll` is required.
> See [Signing](#signing).

## Adding a package

Create `packages/<name>/PKGBUILD` and, if it should auto-update,
`packages/<name>/update.sh`.

An updater is a normal bash script. It receives no arguments, runs with the
package directory as `$PWD` (but should resolve its own directory), may change
`pkgver`, `pkgrel` and any `_upstream` variables in the PKGBUILD, and exits
non-zero if it cannot resolve a version. `scripts/lib.sh` provides:

```bash
source "$(dirname "$0")/../../scripts/lib.sh"
pkgvar PKGBUILD pkgver        # read a variable
set_pkgvar PKGBUILD pkgver X  # write a variable
bump_pkgrel PKGBUILD          # pkgrel += 1
die "message"                 # fail the updater with a clean error
```

Two hard requirements:

- Keep the integrity arrays (e.g. `sha256sums`) valid. CI runs `updpkgsums`
  before every build, so you can leave new entries as `'SKIP'`.
- Sources must be deterministic for a given `pkgver` (no unpinned `-git`
  checkouts), otherwise every 30-minute check will rebuild the package. A
  `-git` package may follow a branch as long as its source URL pins the exact
  commit (see `nvdriver-git`): the tarball a `pkgver` names then never changes.

`makedepends` are installed by `scripts/build-package.sh` before building, so a
source package only needs to list them. Entries that are not in the configured
repos (for example a sibling package from this repo) are skipped, because
`makepkg` runs with `--nodeps`; `depends` and `checkdepends` are never
installed. Updaters that query the GitHub API can read `$GITHUB_TOKEN`, which
the workflow provides to avoid the anonymous rate limit.

A package that has to outrank an Arch package (see `mpv`) can set `epoch`.
`makepkg` (pacman 7) puts the epoch into the package filename, and a colon
cannot be uploaded as a CI artifact or used unescaped in a URL, so
`scripts/build-package.sh` publishes it as `name-version-rel-arch` and leaves
the epoch in `.PKGINFO` alone — that is what pacman compares, so `2:0.42.0-1`
still beats `1:0.42.0-3`.

Packages without an `update.sh` are built only when forced (by a push that
touched them, below, or by a manual `force`), so they can be maintained by
hand. A push to `main` also rebuilds the packages it touched, with a `pkgrel`
bump; that is how hand-edited PKGBUILDs get published.

Source packages (a PKGBUILD with a `build()`) are rebuilt on every such push.
Binary repacks are rebuilt only when the push changes what they download —
`pkgver`, `pkgrel` or a `_`-prefixed helper — or when the package is new.
An edit to their comments, dependencies or `smoke.conf` is skipped, because
rebuilding only re-packs the same upstream artifact, and their new versions
come from their updater alone. To ship such an edit, run the workflow manually
with `force` (and `packages` set to it, if you like).

A package the repository has never published is scheduled anyway, even when its
version did not change. Otherwise a binary repack added by a push that skipped
it would stay out of the repository until upstream happened to bump its
version. The plan job lists the published db with
`scripts/published-packages.sh` and builds such a package once; if the
repository cannot be read, it schedules nothing extra.

A push that changes `scripts/build-package.sh` forces every package, because
that script decides how all of them are compiled. Other scripts under
`scripts/` do not change what a package contains, so a push touching only them
forces nothing. `scripts/changed-packages.sh` works out which case a push is.

To push something under `packages/**` or `scripts/**` that should not rebuild,
put `[skip build]` in the head commit's message:

```bash
git commit -m "chore(docs): explain the smoke config [skip build]"
```

No package is force-rebuilt then; the run only does what a scheduled run does,
so an upstream version change in the same window still builds. This suits
metadata refreshes and comment or README edits. A different marker can be set
with `SKIP_MARKER` when running the script by hand.

## Profiling (PGO + BOLT)

A source package can opt into a profiled build by shipping a `profile.conf`
next to its PKGBUILD:

```bash
PROFILE_MODE='pgo+bolt'   # or 'pgo' / 'bolt'
PROFILE_CC='gcc'
PROFILE_TRAIN='profile-train.sh'
PROFILE_GUI=true
PROFILE_GUI_SECONDS=90
PROFILE_CMD_SECONDS=120
PROFILE_DEPS=(hunspell-en_us)   # extra packages, training only
PROFILE_BOLT_PROBES=('"$1" ls /usr/lib >/dev/null')   # must still work after BOLT
# Daemons without a --version flag can replace the default start check; the
# snippet gets the binary as $1 and the package root as $2.
PROFILE_BOLT_START=([usr/bin/mydaemon]='my-start-check "$1" "$2"')
```

`scripts/build-package.sh` installs the profiling tools (`clang`, `llvm-bolt`,
`weston`, `Xvfb`, `xdotool`, `dbus`), exports `PROFILE_LIB`, and the PKGBUILD
calls the helpers in `scripts/profile.sh`:

| Helper | Called from | What it does |
| --- | --- | --- |
| `profile_cflags <generate\|use>` | `build()` | `-fprofile-generate` / `-fprofile-use` flags |
| `profile_rustflags <generate\|use>` | `build()` | rustc's `-Cprofile-generate` / `-Cprofile-use` |
| `profile_pgo_prepare` | `build()` | starts a fresh PGO run |
| `profile_train <pgo\|bolt>` | `build()`, BOLT | runs `profile-train.sh` |
| `profile_pgo_finish` | `build()` | merges the profile and checks that it landed |
| `profile_bolt_apply <pkgdir> <bin>` | `package()` | instruments, trains, rewrites, verifies |

`build()` compiles the package three times: an instrumented pass, the training
workload, then a `-fprofile-use` pass. `package()` then instruments the
installed binary with BOLT, runs the same workload through it, merges the
`.fdata` and rewrites the binary in place. Every stage is best-effort: a
training run that produces no profile leaves the package exactly as built.

Rust packages use the same pipeline with LLVM's own profile format: the PKGBUILD
puts `profile_rustflags` into `RUSTFLAGS` (cargo links the binaries itself, so
nothing goes into `LDFLAGS`), the instrumented build writes `.profraw` through
`LLVM_PROFILE_FILE`, and `profile_pgo_finish` merges them with `llvm-profdata`
into the `merged.profdata` that `-Cprofile-use` reads. `packages/kache` and
`packages/bald` do this; a mixed tree can have both `.gcda` and `.profraw`.

Training runs against either a private headless Weston session
(`profile_gui_session`) or a private X server with `Xvfb` (`profile_ui_session`),
so a workload can type, click and open dialogs. Two helpers exist because the
two cover different code: Weston exercises the Wayland platform plugin, X11 the
input-driven paths. `profile-term.so` turns the `SIGTERM` that ends a session
into `exit(0)`, which is what makes libgcov flush and BOLT write its profile.

A workload is a normal script receiving `PROFILE_ROOT` (the tree to run) and
`PROFILE_STAGE` (`pgo` or `bolt`). The workloads in this repository:

- `packages/gnome-text-editor-without-save-dialog/profile-train.sh` opens
  documents in several languages, types, undoes, saves, walks the primary menu,
  opens preferences and the shortcuts window, and runs search/replace.
- `packages/lightning-matrix/profile-train.sh` starts a throwaway Synapse
  (`profile-homeserver.py`, seeded by `profile-seed.py` with rooms, messages,
  avatars and images), runs the headless Rust SDK harness twice (fresh and
  persistent store), then logs the real client in, switches conversations,
  pages through timelines, loads the seeded images (PNG, GIF, JPEG and WebP),
  types misspellings so the spell checker runs, searches the local index and
  sends a plain and an encrypted message that are verified on the homeserver
  afterwards.
- `packages/kache/profile-train.sh` walks the cache client (help, completions,
  JSON reports, `init --check`, `doctor --probe`, stats and miss explanations)
  and then gives the engine work: a Cargo workspace whose binary sits on a path
  library, a build-dependency and a proc macro, so one build is a library unit,
  a host build-dependency, a host proc macro, the build script's own compile and
  its run, and the binary; it is built twice so the second build is a cache hit.
  The same C object is compiled twice through the shim farm. The reports the run
  prints are the profile.
- `packages/bald/profile-train.sh` links a small corpus with gcc, clang, the
  `-B` driver trick, `--ld-path`, a shared object, a static archive, GNU-ld
  behaviour, `--stats`, a reproducer archive, gcc and clang LTO bitcode and a
  WebAssembly module, then relinks to exercise the cache.
- `packages/mpv/profile-train.sh` streams H.264, HEVC, VP9 and AV1 clips from
  `test-videos.co.uk` into a headless Weston session and plays each three times
  at 4× speed, once with `vo=gpu-next` and once through the legacy `vo=gpu` with
  a `lavfi` filter chain, a seek and an ASS subtitle file, so the vendored
  FFmpeg decoders, the HTTP/TLS protocols, libass and libplacebo are all
  exercised. A short encode pass then drives the encoders mpv exposes through
  `--o` (mpeg4 and ffv1 for video, aac and flac for audio, the latter fed by a
  generated tone because the clips are video-only), so those paths get counters
  instead of being compiled as cold code. The vendored libraries are built once
  per profiling stage, so the instrumented FFmpeg/libplacebo/libass/dav1d
  archives decode and encode the training material and the shipped ones are
  compiled with that profile (`-fprofile-instr-use`); BOLT then reorders the
  linked player, whose text contains that whole stack. Compiler probes that
  configure and meson run also write profiles; those are dropped before the
  merge, since they describe no code in the player.

`scripts/build-package.sh` prints the collected statistics to the job summary:
profile file counts and sizes, and BOLT's "N out of M functions have non-empty
execution profile" line.

BOLT's ELF writer does not understand `DT_RELR`. A binary linked with
`-z pack-relative-relocs` (the Arch default) is rewritten with a shifted dynamic
table and aborts in `ld.so` with a `_dl_setup_hash` assertion. Packages that ask
for BOLT therefore link with `-Wl,-z,nopack-relative-relocs` in their profiled
build; `packages/lightning-matrix/PKGBUILD` shows the conditional.

Rust packages reach the linker through rustc, so the same two points are made
with rustc flags: `packages/bald` adds `-C link-arg=-Wl,--emit-relocs` when BOLT
is enabled, because its build script links the release binary with `-no-pie`
(no relative relocations, hence no `DT_RELR`, but also no rebase data for BOLT
to instrument). A binary that stays PIE and links with
`-z pack-relative-relocs` hits the `DT_RELR` failure described above.

BOLT can also produce code that loads but misbehaves. `packages/lightning-matrix`
runs PGO only for that reason: a BOLT pass driven by a real profile rewrites the
271 MiB Qt/Rust executable into something that dies in a constructor at startup
(SIGILL), with every combination of `-reorder-blocks`, `-reorder-functions`,
`-split-functions` and `-icf`, while a pass without profile data keeps working.
The first build looked healthy only because the workload had produced almost no
profile (0.5% of functions); always train with something that executes real work
before trusting a "BOLT applied" line.

The third failure mode is the subtlest, and it is a linker interaction rather
than a reordering problem. Arch's `-fno-plt` makes the compiler emit
`call *foo@GOTPCREL(%rip)`; the linker relaxes that into a direct call by
keeping the 6-byte encoding and spending an extra byte on a prefix
(`rex / call / disp32`), and the relocation that stays behind reads
`R_X86_64_PC32`. BOLT patches a PC32 displacement assuming the usual
`opcode, disp32` shape, so on those calls it writes the displacement over the
opcode and measures it from one byte short. The result loads, prints its
version, and jumps into the middle of an instruction the first time one of
those calls runs - `rtk ls` did it whenever a listing was long enough to
truncate. Calls that carry `R_X86_64_PLT32` (an ordinary direct call padded with
the same prefix for alignment) are patched correctly, which is why the crash
looked like a reordering bug in one code path.

`profile_prepare` therefore drops `-fno-plt` from `CFLAGS`/`CXXFLAGS` for a
BOLT build, and `scripts/bolt-reloc-audit.py` checks every rewrite against the
relocation table of the binary it was made from; a rewrite with a corrupted
call site is rolled back the same way one that fails to start is. Precompiled
compiler-rt bitcode still carries the pattern (u128 division, for instance), so
the audit can reject a rewrite even with the flag gone - `kache-engine` keeps
its PGO build that way.


## Removing a package

Delete its `packages/<name>/` directory and push. The plan reports the package
names from the deleted `.SRCINFO` (so a directory whose `pkgname` differs still
resolves), and `publish` removes those names from `arch-repo.db` and
`arch-repo.files` with `repo-remove`, then deletes their uploaded files. A
`-debug` package shipped from the same directory is removed with it. The
objects are deleted only after the updated database is in place, so a client
still holding the previous (60-second cached) db does not hit a missing file.

The plan job also reconciles the published database against `packages/` on every
run: a published package with no directory left is removed too. That covers a
deletion whose push run skipped itself because an earlier run was going, so a
removal cannot be lost by a skipped workflow. `[skip build]` does not suppress a
removal. Removing a package that was never published is a no-op; the publisher
logs a warning for the missing entry.

## Startup checks

Every package is started once in a disposable `archlinux:latest` container
before publishing, so a package that builds but cannot launch (usually a
missing runtime dependency or a broken Electron wrapper) is caught
immediately. GUI packages are started inside
[Weston](https://wayland.freedesktop.org/)'s `headless-backend`, which is a
virtual framebuffer with no display, GPU or seat required.

A GUI package passes when:

1. it installs together with its dependencies (sibling packages built in the
   same run are installed too),
2. Weston's scene graph contains an `xdg_toplevel` window owned by the package,
3. the app is still running a few seconds later, and
4. if `SMOKE_DEVTOOLS_PORT` is set, Chromium reports a loaded renderer page
   (catches a blank/crashed workbench or renderer).

CLI packages instead run a command and check its exit status and output.

Testing is configured per package in `packages/<name>/smoke.conf`, which is
sourced by `scripts/smoke-runner.sh` inside the container:

| Variable | Meaning |
| --- | --- |
| `SMOKE_WAYLAND` | `true` to start a headless compositor, `false` for CLI tools |
| `SMOKE_CMD` | argv to launch (use `$SMOKE_LOG_DIR` for log paths) |
| `SMOKE_WINDOW_PATTERN` | regex matched against `weston-debug scene-graph` to detect the window |
| `SMOKE_PROCESS_PATTERN` | how to find the app process (needed when the launcher forks) |
| `SMOKE_DEVTOOLS_PORT` | optional Chromium remote-debugging port for the renderer check |
| `SMOKE_TIMEOUT` | seconds to wait for the window (default 90) |
| `SMOKE_EXPECT_OUTPUT` | CLI only: regex the output must match |
| `SMOKE_REBUILD_ON_FAILURE` | optional `true`/`false`; overrides the published re-check rebuild decision described below |

A package without a `smoke.conf` gets a default `--version` check.

### When a package is checked

A package that was just built is always tested. A source package that was *not*
built is re-checked against the current Arch packages only when one of its
runtime dependencies has a different version than the one it was compiled
against — otherwise every scheduled run would start a container to prove that
nothing changed.

That decision is made while planning (`scripts/plan-smoke-tests.sh`), before the
matrix is expanded, so packages with no drift get no smoke job at all. The Arch
databases are read once and compared in a single process (about 1 ms per
package, so the plan stage stays flat as the repository grows), and only
packages with drift (or a build from this run) appear in `test_matrix`.

`scripts/dep-drift.sh` compares the dependency values recorded at publish time
(`packages/<name>/build-env.txt`, taken from the published package's
`.BUILDINFO`) with the versions in the current Arch repositories. Build-only
dependencies (makedepends, the toolchain) are ignored, and reported drift looks
like:

```text
glibc 2.43-2 2.44+r50+g1848099f063e-1
libarchive 3.7.7-1 3.8.11-1
```

What counts as a dependency is the libraries the binary actually links:
`packages/<name>/link-env.txt` records `soname<TAB>package` for every
`DT_NEEDED` entry, resolved against the file database at publish time. Only
those packages are compared, so a data-only package that the declared
dependencies pull in — a CA bundle, for example — cannot trigger a re-check.
Packages published before `link-env.txt` existed fall back to walking the
declared runtime closure from `.SRCINFO`, resolving sonames such as
`libncursesw.so=6` to the package that provides them.

Only source packages are tracked this way: a binary repack cannot be rebuilt, so
re-checking it would only cost time.

The re-check runs against the *published* package, which that run did not build,
so the smoke job reads the repository itself (`scripts/fetch-published.sh`):
`S3_PUBLIC_BASE_URL` when it is set, otherwise signed requests using the same
`S3_BUCKET`, `S3_ENDPOINT`, `S3_PREFIX` and `AWS_*` credentials the publisher
uses. When none of that works — no public URL and no credentials, no `aws` CLI,
the package is not published yet, or the download fails — the re-check is
skipped with a warning instead of failing the job, so a missing setting costs a
delayed check rather than a red run.

A re-check that passes records the exact dependency set it proved still works in
`packages/<name>/smoke-verified.txt` (the smoke job uploads it, and `publish`
commits it). `plan` skips a package whose drift matches that record, so a
library update costs one check instead of one per run until the package is
rebuilt; the record is deleted when a new build's baseline replaces it.

### Rebuilding published builds when a re-check fails

Packages with a `build()` function are compiled against whatever Arch packages
exist on the day they are built, so an old binary can stop starting after a
glibc, gcc or library update even though nothing in this repo changed. When a
*re-check of a published* package fails, the workflow rebuilds it once against
the current Arch packages (`pkgrel` bumped, upstream version untouched) and
tests the result. A package that was built in the current run is never rebuilt
after a smoke failure: the build job already compiled it against the current
Arch packages, so the failure is reported instead of paying for another build.

* rebuild passes — the rebuilt package is uploaded as a `retry-<package>`
  artifact, the publish job prefers it over the original build, and the run
  continues with a warning instead of an issue;
* the rebuild itself fails — the original failure is reported as an issue, and
  the first attempt's logs are the ones attached;
* the rebuilt package still fails — the retest's logs are reported, and the
  rebuilt package is still published (it is at least built against current
  Arch packages).

Binary repacks have no `build()` and cannot be rebuilt, so they fail
immediately. `SMOKE_REBUILD_ON_FAILURE` in `smoke.conf` overrides the decision
for a published re-check either way; freshly built artifacts are never rebuilt.

The retest writes to `smoke-logs/<package>/retry/` so the failing attempt's logs
are preserved. Both modes share one entry point: `scripts/smoke-package.sh`
tests what was built, or falls back to re-checking the published build when its
dependencies moved.

When a check fails, the workflow uploads a `smoke-logs-<package>-<attempt>`
artifact, then opens an issue labelled `smoke-test` (or comments on the existing
open one with the same title) containing the failure reason plus `app.log`,
`chrome.log`, `scene-graph.txt`, `weston.log`, `devtools.json` and the pacman
output. To keep noise down the issue title is stable per package and version, so
repeated failures of the same build update one issue instead of opening many.

Smoke test failures do not block publishing: the package is still shipped and
the issue is the signal to fix it. Packages that failed to build are skipped
rather than reported as broken.

Run the same checks locally against `out/` (or any directory with
`PKG_DIR=/path`):

```bash
./scripts/local-smoke.sh                 # every package with a built artifact
./scripts/local-smoke.sh grok-build      # one package
LOG_DIR=/tmp/logs ./scripts/local-smoke.sh grok-bot
./scripts/dep-drift.sh valgrind-codspeed # did its runtime dependencies move?
./scripts/link-audit.sh lightning-matrix # what does it actually link to?
./scripts/fetch-published.sh valgrind-codspeed /tmp/pub   # download the published build
REPORT_DRY_RUN=1 ./scripts/report-smoke-failure.sh grok-bot   # print the issue body
```

`dep-drift.sh` compares the dependency closure declared in `depends=`.
`link-audit.sh` reads the binaries instead: it scans every ELF file in the built
package for its `DT_NEEDED` entries and reports which Arch package owns each
soname, split into `direct` (named in `depends=`), `transitive` (reached through
another dependency), `undeclared` (nothing in `depends=` leads to it) and
`unresolved`. It exits 1 when something is undeclared, so a library the app
links but never declared cannot hide behind the declared closure.

The same scan is what `publish` uses to write `packages/<name>/link-env.txt`, so
the drift check and this report always agree on what the binary links.

Ownership comes from the `provides` entries in the package database, which is
fast but incomplete — Qt and GStreamer declare no sonames at all. Add
`--file-db` to resolve against `pacman -F` instead, which is authoritative but
downloads the file databases (about 15 s in a warm image):

```bash
./scripts/link-audit.sh --file-db lightning-matrix
./scripts/link-audit.sh --verbose grok-bot   # one line per soname
```

Logs land in `smoke-logs/<package>/`, which is gitignored. Build products staged
for the container live in a temporary directory and are cleaned up on exit. A
failing check of an artifact in `out/` is reported without rebuilding it; the
CI-only retry for published dependency-drift re-checks writes its retest logs to
`smoke-logs/<package>/retry/`.

## Running locally

Requires Docker and an `archlinux:base-devel` image (pulled automatically):

```bash
./scripts/local-build.sh                 # build every package
./scripts/local-build.sh grok-build      # build one package
FORCE=true ./scripts/local-build.sh      # bump pkgrel and rebuild
./scripts/local-publish.sh               # repo-add dry run, no GitHub calls
```

`out/` receives `*.pkg.tar.zst`, `PKGBUILD.<pkg>` and `SRCINFO.<pkg>`.
`local-publish.sh` assembles `_repo/arch-repo.db` and the packages for
inspection. Nothing is uploaded and no commits are made.

Local builds share CI's compiler cache in `.kache/` (gitignored, capped at
1 GiB); delete it to force a full recompile. Downloaded sources stay in
`.srcdest/`.

To test only the version checks on the host (needs `bash`, `curl`, `jq`, and
`bsdtar` or `ar` plus `tar` for Grok Build's deb inspection):

```bash
./scripts/plan-updates.sh
```

To see which published source builds the next run would re-check (needs
`docker` to read the Arch databases):

```bash
BUILT='[]' CANDIDATES='["valgrind-codspeed"]' ./scripts/plan-smoke-tests.sh
```

## Scheduled workflow caveats

- GitHub's minimum schedule interval is 5 minutes; runs are queued and can be
  delayed at busy times. `*/30` is best-effort.
- GitHub disables scheduled workflows in public repositories after 60 days
  without repository activity. The bot's commits count as activity; if no
  package changes for 60 days, re-enable the workflow manually or watch it
  fail.
- `workflow_dispatch` lets you run a check on demand, with an optional package
  filter and `force` rebuild.
- A scheduled run that starts while an earlier run is still going skips itself
  (the `guard` job) rather than queueing behind it, so a long build does not
  leave a backlog of ticks that each re-check the same upstream state. Pushes
  and manual runs are never skipped.
- The `publish` job has its own `concurrency` group, so the only step that
  touches the bucket and `main` never overlaps. Everything before it runs
  independently, which is what lets a newer run start early enough to notice
  the older one.

## Signing

Unsigned is the default because it requires no secrets. To sign the database:

1. Export a signing key: `gpg --armor --export-secret-keys <KEY_ID> | base64 -w0`.
2. Add repository secrets `GPG_PRIVATE_KEY` (the base64 blob) and
   `GPG_KEY_ID`.
3. Import the key in `scripts/publish.sh` before `repo-add` and pass
   `--sign --key "$GPG_KEY_ID"`; the publisher already uploads any
   `arch-repo.db.sig` it finds next to the database.
4. Publish the public key and set
   `SigLevel = Required DatabaseRequired` plus `TrustedOnly` after adding the
   key with `pacman-key --add`.

Packages themselves are not signed by `makepkg`; sign them too (or use
`repo-add` with `.sig` files present) before switching to `Required`.
