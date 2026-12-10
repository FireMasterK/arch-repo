#!/usr/bin/env bash
# Training workload for rtk, run by scripts/profile.sh while the installed
# build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT is the
# DESTDIR tree (PGO) or the package root (BOLT).
#
# rtk spends its time in three places, and the workload covers each of them:
#
#   1. the rewrite decision engine, which every agent hook calls once per shell
#      tool call — fed here with a corpus of real commands through `rewrite`,
#      `hook check` and each host's hook entry point;
#   2. the output filters, one per tool family — fed here with canned tool
#      output through `pipe`, which runs the same filter a proxy invocation
#      would, and through `verify`, which executes every filter's inline tests;
#   3. the proxy subcommands themselves, which shell out, filter and record
#      savings — fed here with a scaffolded git project and a tree of sources.
#
# Everything runs against a throwaway HOME and tracking database, so the
# numbers that `gain`/`discover` report are the ones this run just recorded.
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

root=${PROFILE_ROOT:?PROFILE_ROOT is required}
bin=$root/usr/bin/rtk
work=$PROFILE_DATA/train
corpus=$work/corpus
proj=$work/proj
mkdir -p "$work/home" "$work/state" "$work/tee" "$work/config" "$work/data" \
  "$work/cache" "$corpus" "$proj"

export PATH="$root/usr/bin:$PATH"
export HOME=$work/home
export XDG_CONFIG_HOME=$work/config
export XDG_DATA_HOME=$work/data
export XDG_CACHE_HOME=$work/cache
# Isolated state: every recorded saving below lands in this database and this
# tee directory, and nothing leaks into the build host's own tracking.
export RTK_DATA_DIR=$work/state
export RTK_DB_PATH=$work/state/tracking.db
export RTK_TEE_DIR=$work/tee
export RTK_TELEMETRY_DISABLED=1
export NO_COLOR=1
export TERM=dumb
export PAGER=cat

# p <args...>     run and expect success
p() { profile_run_cmd "$bin" "$@"; }
# pi <args...>    run and ignore the exit status (proxies that report findings)
pi() { profile_run_cmd bash -c '_b=$1; shift; "$_b" "$@" || true' _ "$bin" "$@"; }
# pstdin <file> <args...>   run with the file on stdin, ignoring the status
pstdin() {
  local file=$1
  shift
  profile_run_cmd bash -c '_b=$1; _f=$2; shift 2; "$_b" "$@" <"$_f" || true' \
    _ "$bin" "$file" "$@"
}

# --- 1. argument surface --------------------------------------------------
p --version
p --help
p ls --help
p tree --help
p read --help
p git --help
# Nested help rendering. `git <cmd> --help` hands off to a man viewer, which a
# build container does not have, so the status is expected to be non-zero.
pi git diff --help
pi git log --help
p gain --help
p discover --help
p pipe --help
p rewrite --help
p hook --help
p hook check --help
p pipeline --help
p pipeline bench --help
p verify --help
p recall --help
p config --help
p methods --help
p plugins --help
p tasks --help
p session --help
p learn --help
p telemetry --help
p hook-audit --help
p cc-economics --help
p ls -la /usr/lib
p ls /usr/include
p tree -L 1 /usr/include
p env -f PATH
p env -f HOME
p config
p config recall

# --- 2. fixtures ----------------------------------------------------------
cat >"$corpus/cargo-test.txt" <<'EOF'
   Compiling proc-macro2 v1.0.86
   Compiling unicode-ident v1.0.12
   Compiling quote v1.0.36
   Compiling syn v2.0.72
   Compiling serde v1.0.204
    Finished `test` profile [unoptimized + debuginfo] target(s) in 12.44s
     Running unittests src/lib.rs (target/debug/deps/rtk-1a2b3c4d5e6f7890)

running 214 tests
test core::filter::tests::truncates_long_lines ... ok
test core::pipeline::tests::resolves_chain ... ok
test core::pipeline::tests::rejects_unknown_method ... ok
test cmds::git::tests::compacts_status ... ok
test cmds::git::tests::keeps_renames ... ok
test cmds::rust::tests::groups_failures ... FAILED
test cmds::rust::tests::drops_progress ... ok
test cmds::js::tests::parses_tsc_errors ... ok
test cmds::js::tests::parses_vitest_summary ... FAILED
test cmds::python::tests::parses_pytest_failures ... ok

failures:

---- cmds::rust::tests::groups_failures stdout ----
thread 'cmds::rust::tests::groups_failures' panicked at src/cmds/rust/cargo_cmd.rs:412:9:
assertion `left == right` failed
  left: "3 failures"
 right: "2 failures"
note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace

---- cmds::js::tests::parses_vitest_summary stdout ----
thread 'cmds::js::tests::parses_vitest_summary' panicked at src/cmds/js/vitest_cmd.rs:88:9:
no summary line found

failures:
    cmds::rust::tests::groups_failures
    cmds::js::tests::parses_vitest_summary

test result: FAILED. 212 passed; 2 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.41s

warning: unused variable: `mode`
  --> src/cmds/js/vitest_cmd.rs:41:9
   |
41 |     let mode = FormatMode::Compact;
   |         ^^^^ help: if this is intentional, prefix it with an underscore: `_mode`
   |
   = note: `#[warn(unused_variables)]` on by default

error[E0308]: mismatched types
  --> src/core/stream.rs:118:20
   |
118 |     let cap: usize = RAW_CAP;
   |                ----   ^^^^^^^ expected `usize`, found `&str`
   |                |
   |                expected `usize`, found `&str`
EOF

cat >"$corpus/pytest.txt" <<'EOF'
============================= test session starts ==============================
platform linux -- Python 3.12.4, pytest-8.2.2, pluggy-1.5.0
rootdir: /home/dev/project
configfile: pyproject.toml
plugins: cov-5.0.0, mock-3.14.0, asyncio-0.23.7
collected 143 items

tests/test_api.py ......................................             [ 26%]
tests/test_auth.py ....F.................................            [ 60%]
tests/test_models.py ..........................                       [ 78%]
tests/test_serializers.py .........................                   [ 96%]
tests/test_utils.py ....                                             [100%]

=================================== FAILURES ===================================
_________________________________ test_login_rejects _________________________________

client = <FlaskClient <Flask 'app'>>

    def test_login_rejects(client):
        response = client.post("/login", json={"user": "admin", "pass": ""})
>       assert response.status_code == 401
E       assert 200 == 401
E        +  where 200 = <WrapperTestResponse 42 bytes [200 OK]>.status_code

tests/test_auth.py:88: AssertionError
=============================== warnings summary ===============================
tests/test_models.py:12
  /home/dev/project/tests/test_models.py:12: PytestCollectionWarning: cannot collect
=========================== short test summary info ============================
FAILED tests/test_auth.py::test_login_rejects - assert 200 == 401
========================= 1 failed, 142 passed, 3 warnings in 4.82s ========================
EOF

cat >"$corpus/git-log.txt" <<'EOF'
commit 9f2c1ab4e8d3f0a71c5b6d2e8f9a0b1c2d3e4f50 (HEAD -> main, origin/main)
Author: Kavin <kavin@example.com>
Date:   Mon Dec 8 14:22:41 2026 +0530

    filter: drop progress lines before grouping cargo output

    The progress bar rewrites itself with \r, so the grouping key picked up the
    last rendered frame instead of the failure. Strip those lines first.

 src/cmds/rust/cargo_cmd.rs | 18 ++++++++++++++----
 tests/cargo_test.rs        | 24 ++++++++++++++++++++++++
 2 files changed, 38 insertions(+), 4 deletions(-)

commit 3c8d7e2a1f4b5c6d7e8f9a0b1c2d3e4f5a6b7c8d
Author: Kavin <kavin@example.com>
Date:   Sun Dec 7 09:11:02 2026 +0530

    pipeline: cache the resolved chain per (agent, tool, format)

    Resolution walks every TOML file on every hook call; the inputs are fixed
    for the lifetime of the process, so resolve once and reuse.

 src/core/pipeline_config.rs | 96 +++++++++++++++++++++++++++++++++++-----------
 src/core/pipeline_config.rs |  4 ++-
 2 files changed, 74 insertions(+), 26 deletions(-)

commit 1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d
Author: Kavin <kavin@example.com>
Date:   Sat Dec 6 21:45:19 2026 +0530

    git: keep rename headers when a compacted status is truncated

 src/cmds/git/git_cmd.rs | 12 ++++++++----
 1 file changed, 8 insertions(+), 4 deletions(-)
EOF

cat >"$corpus/git-diff.txt" <<'EOF'
diff --git a/src/core/filter.rs b/src/core/filter.rs
index 3f4a2b1..8c9d0e7 100644
--- a/src/core/filter.rs
+++ b/src/core/filter.rs
@@ -41,18 +41,29 @@ pub enum FilterLevel {
     None,
     Minimal,
     Aggressive,
 }
 
-/// Collapses runs of blank lines to one and trims trailing whitespace.
-pub fn normalize(input: &str) -> String {
-    let mut out = String::with_capacity(input.len());
-    let mut blank = false;
-    for line in input.lines() {
-        let trimmed = line.trim_end();
-        if trimmed.is_empty() {
-            if blank {
-                continue;
-            }
-            blank = true;
-        } else {
-            blank = false;
-        }
-        out.push_str(trimmed);
-        out.push('\n');
-    }
-    out
+/// Collapses runs of blank lines to one, trims trailing whitespace and drops
+/// lines the caller asked to elide.
+pub fn normalize(input: &str, level: FilterLevel) -> String {
+    let mut out = String::with_capacity(input.len());
+    let mut blank = false;
+    for line in input.lines() {
+        let trimmed = line.trim_end();
+        if trimmed.is_empty() {
+            if blank {
+                continue;
+            }
+            blank = true;
+        } else {
+            blank = false;
+        }
+        if level == FilterLevel::Aggressive && trimmed.starts_with("//") {
+            continue;
+        }
+        out.push_str(trimmed);
+        out.push('\n');
+    }
+    out
 }
diff --git a/src/cmds/git/git_cmd.rs b/src/cmds/git/git_cmd.rs
index 1b2c3d4..5e6f7a8 100644
--- a/src/cmds/git/git_cmd.rs
+++ b/src/cmds/git/git_cmd.rs
@@ -210,7 +210,7 @@ pub fn format_status_output(raw: &str) -> String {
         let path = &line[3..];
         match code {
             "M " | " M" => modified.push(path),
-            "??" => untracked.push(path),
+            "??" | "A " => untracked.push(path),
             _ => other.push(line),
         }
     }
EOF

cat >"$corpus/git-status.txt" <<'EOF'
On branch main
Your branch is up to date with 'origin/main'.

Changes not staged for commit:
  (use "git add <file>..." to update what will be committed)
  (use "git restore <file>..." to discard changes in working directory)
	modified:   src/core/filter.rs
	modified:   src/cmds/git/git_cmd.rs
	modified:   tests/filter_test.rs

Untracked files:
  (use "git add <file>..." to include in what will be committed)
	src/core/pipeline_cache.rs
	tests/pipeline_cache_test.rs
EOF

cat >"$corpus/grep.txt" <<'EOF'
src/core/pipeline.rs:41:    pub fn resolve(&self, agent: &str, tool: &str) -> Result<&Pipeline> {
src/core/pipeline.rs:58:            let resolved = self.resolve(&agent, &tool)?;
src/core/pipeline.rs:96:        let chain = self.resolve(agent, tool).unwrap_or_default();
src/core/pipeline_config.rs:117:    fn resolve_chain(&self, subject: Subject) -> Vec<&Method> {
src/core/pipeline_config.rs:203:    /// resolve walks the TOML files in precedence order.
src/cmds/git/git_cmd.rs:88:    resolve_pager();
src/hooks/hook_cmd.rs:412:    let decision = resolve_decision(cmd);
tests/pipeline_test.rs:12:    fn resolves_default_chain() {
tests/pipeline_test.rs:28:    fn resolves_agent_override() {
tests/pipeline_test.rs:44:    fn resolve_is_cached() {
EOF

cat >"$corpus/find.txt" <<'EOF'
./src/core/pipeline.rs
./src/core/pipeline_config.rs
./src/core/filter.rs
./src/core/stream.rs
./src/core/truncate.rs
./src/core/guard.rs
./src/cmds/git/git_cmd.rs
./src/cmds/rust/cargo_cmd.rs
./src/cmds/js/tsc_cmd.rs
./src/cmds/python/pytest_cmd.rs
./src/hooks/hook_cmd.rs
./tests/pipeline_test.rs
./tests/filter_test.rs
./tests/cargo_test.rs
EOF

cat >"$corpus/tsc.txt" <<'EOF'
src/components/Composer.tsx(41,18): error TS2339: Property 'send' does not exist on type 'ComposerRef'.
src/components/Composer.tsx(58,9): error TS7006: Parameter 'event' implicitly has an 'any' type.
src/components/Sidebar.tsx(12,7): error TS2741: Property 'unread' is missing in type '{ id: string; }' but required in type 'Chat'.
src/hooks/useMessages.ts(88,22): error TS18048: 'response.body' is possibly 'undefined'.
src/hooks/useMessages.ts(96,14): error TS2345: Argument of type 'string | undefined' is not assignable to parameter of type 'string'.
src/pages/index.tsx(7,1): error TS6133: 'useMemo' is declared but its value is never read.

Found 6 errors in 4 files.

Errors  Files
     2  src/components/Composer.tsx:41
     1  src/components/Sidebar.tsx:12
     2  src/hooks/useMessages.ts:88
     1  src/pages/index.tsx:7
EOF

cat >"$corpus/vitest.txt" <<'EOF'
 RUN  v2.0.5 /home/dev/app

 ✓ src/lib/format.test.ts (12 tests) 18ms
 ✓ src/lib/tokens.test.ts (8 tests) 9ms
 ❯ src/lib/composer.test.ts (6 tests | 1 failed) 24ms
   × sends a message on enter
     → expected "send" to be called with 1 argument

 Test Files  1 failed | 2 passed (3)
      Tests  1 failed | 25 passed (26)
   Start at  14:41:02
   Duration  1.12s
EOF

cat >"$corpus/mypy.txt" <<'EOF'
src/app/api.py:41: error: Argument 1 to "loads" has incompatible type "bytes | None"; expected "str | bytes"  [arg-type]
src/app/api.py:88: note: Revealed type is "Any"
src/app/models.py:12: error: Missing return statement  [return]
src/app/services.py:203: error: "None" has no attribute "get"  [union-attr]
src/app/services.py:204: error: Item "None" of "dict[str, Any] | None" has no attribute "__iter__"  [union-attr]
Found 4 errors in 3 files (checked 27 source files)
EOF

cat >"$corpus/ruff.json" <<'EOF'
[
  {"code": "F401", "message": "`os` imported but unused", "filename": "src/app/api.py", "location": {"row": 3, "column": 8}, "end_location": {"row": 3, "column": 10}, "fix": {"applicability": "safe"}},
  {"code": "E501", "message": "Line too long (102 > 88)", "filename": "src/app/models.py", "location": {"row": 41, "column": 89}, "end_location": {"row": 41, "column": 103}, "fix": null},
  {"code": "B008", "message": "Do not perform function call `Depends()` in argument defaults", "filename": "src/app/services.py", "location": {"row": 12, "column": 22}, "end_location": {"row": 12, "column": 31}, "fix": null}
]
EOF

cat >"$corpus/ruff-format.txt" <<'EOF'
Would reformat: src/app/api.py
Would reformat: src/app/models.py
Would reformat: src/app/services.py
3 files would be reformatted, 24 files already formatted
EOF

cat >"$corpus/prettier.txt" <<'EOF'
Checking formatting...
[warn] src/components/Composer.tsx
[warn] src/components/Sidebar.tsx
[warn] src/hooks/useMessages.ts
[warn] Code style issues found in 3 files. Run Prettier with --write to fix.
EOF

cat >"$corpus/phpunit.txt" <<'EOF'
PHPUnit 11.2.5 by Sebastian Bergmann and contributors.

Runtime:       PHP 8.3.8
Configuration: /var/www/html/phpunit.xml

......F..........                                                 17 / 17 (100%)

Time: 00:00.412, Memory: 12.00 MB

There was 1 failure:

1) Tests\Unit\UserTest::test_name_is_required
Failed asserting that 'null' is not null.

/var/www/html/tests/Unit/UserTest.php:41
/var/www/html/vendor/phpunit/phpunit/src/Framework/TestCase.php:1613

FAILURES!
Tests: 17, Assertions: 42, Failures: 1.
EOF

cat >"$corpus/phpstan.json" <<'EOF'
{"totals":{"errors":0,"file_errors":3},"files":{"/app/src/User.php":{"errors":1,"messages":[{"message":"Property App\\User::$email is never written, only read.","line":18,"ignorable":true}]},"/app/src/Order.php":{"errors":2,"messages":[{"message":"Cannot call method getName() on App\\User|null.","line":64,"ignorable":true},{"message":"Parameter #1 $id of method App\\Order::find() expects int, string given.","line":91,"ignorable":true}]}},"errors":[]}
EOF

cat >"$corpus/pint.json" <<'EOF'
{"tool":"pint","result":"fail","files":[{"path":"app/Models/User.php","fixers":["fully_qualified_strict_types","ordered_imports"]},{"path":"app/Http/Controllers/OrderController.php","fixers":["no_unused_imports"]}]}
EOF

cat >"$corpus/pest.txt" <<'EOF'
   PASS  Tests\Unit\ExampleTest
  ✓ example

   FAIL  Tests\Feature\CheckoutTest
  ✓ cart adds an item
  ⨯ checkout requires a payment method
  ✓ checkout records an order
  ⨯ receipt is generated

  ---

  • Tests\Feature\CheckoutTest > checkout requires a payment method
   Failed asserting that 500 is identical to 422.

  at tests/Feature/CheckoutTest.php:41

  Tests:    2 failed, 5 passed (7 assertions)
  Duration: 0.38s
EOF

cat >"$corpus/ecs.txt" <<'EOF'
1) app/Models/User.php:12
   ---------- begin diff ----------
-    private $email;
+    private string $email;
   ----------- end diff -----------
2) app/Http/Controllers/OrderController.php:41
   ---------- begin diff ----------
-    use App\Services\Payment;
   ----------- end diff -----------
EOF

cat >"$corpus/go-test.txt" <<'EOF'
=== RUN   TestParseRewrite
--- PASS: TestParseRewrite (0.00s)
=== RUN   TestParseRewriteNested
--- PASS: TestParseRewriteNested (0.00s)
=== RUN   TestFilterCargo
--- PASS: TestFilterCargo (0.01s)
=== RUN   TestFilterGitDiff
    filter_test.go:41: got 3 hunks, want 2
--- FAIL: TestFilterGitDiff (0.00s)
=== RUN   TestStoreSavings
--- PASS: TestStoreSavings (0.02s)
FAIL
exit status 1
FAIL	github.com/rtk-ai/rtk	0.041s
EOF

cat >"$corpus/go-build.txt" <<'EOF'
# github.com/rtk-ai/rtk/core
core/filter.go:41:18: undefined: RawCap
core/stream.go:88:2: declared and not used: mode
# github.com/rtk-ai/rtk/cmds
cmds/git.go:12:6: cannot use cfg (variable of type *Config) as string value in argument to New
EOF

cat >"$corpus/ctest.txt" <<'EOF'
Test project /home/dev/build
    Start 1: unit.filter
1/6 Test #1: unit.filter ......................   Passed    0.02 sec
    Start 2: unit.pipeline
2/6 Test #2: unit.pipeline ....................   Passed    0.01 sec
    Start 3: unit.rewrite
3/6 Test #3: unit.rewrite ....................***Failed    0.03 sec
    Start 4: integration.git
4/6 Test #4: integration.git .................   Passed    0.11 sec
    Start 5: integration.js
5/6 Test #5: integration.js ..................***Failed    0.42 sec
    Start 6: integration.python
6/6 Test #6: integration.python ..............   Passed    0.21 sec

33% tests passed, 2 tests failed out of 6

Total Test time (real) =   0.80 sec

The following tests FAILED:
	  3 - unit.rewrite (Failed)
	  5 - integration.js (Failed)
Errors while running CTest
EOF

cat >"$corpus/log.txt" <<'EOF'
2026-12-08T14:22:41.101Z INFO  rtk::hook: resolved pipeline agent=claude-code tool=Bash methods=3
2026-12-08T14:22:41.104Z INFO  rtk::hook: rewrite git status -> rtk git status
2026-12-08T14:22:41.108Z DEBUG rtk::core::tracker: recorded saving 412 tokens
2026-12-08T14:22:41.109Z DEBUG rtk::core::tracker: recorded saving 412 tokens
2026-12-08T14:22:41.109Z DEBUG rtk::core::tracker: recorded saving 412 tokens
2026-12-08T14:22:42.887Z WARN  rtk::core::guard: filter produced more output than input, keeping raw
2026-12-08T14:22:43.002Z INFO  rtk::cmds::rust::cargo_cmd: grouped 3 failures
2026-12-08T14:22:43.004Z ERROR rtk::core::pipeline_config: unknown method "cargo-testt", skipping
2026-12-08T14:22:44.510Z INFO  rtk::cmds::git::git_cmd: compacted status, 8 files
2026-12-08T14:22:44.512Z DEBUG rtk::core::tracker: recorded saving 1204 tokens
2026-12-08T14:22:44.512Z DEBUG rtk::core::tracker: recorded saving 1204 tokens
2026-12-08T14:22:51.220Z INFO  rtk::hook: resolved pipeline agent=cursor tool=Bash methods=2
2026-12-08T14:22:51.223Z WARN  rtk::core::guard: filter produced more output than input, keeping raw
2026-12-08T14:22:51.224Z WARN  rtk::core::guard: filter produced more output than input, keeping raw
2026-12-08T14:22:52.001Z ERROR rtk::cmds::js::tsc_cmd: no diagnostics parsed, passing through
EOF

cat >"$corpus/sqlfluff.json" <<'EOF'
[{"filepath":"models/orders.sql","violations":[{"line_no":4,"code":"LT01","description":"Expected only single space before 'AS' keyword."},{"line_no":9,"code":"L010","description":"Keywords must be consistently upper case."}]},{"filepath":"models/users.sql","violations":[{"line_no":1,"code":"LT12","description":"Files must end with a single trailing newline."}]}]
EOF

cat >"$corpus/next.txt" <<'EOF'
   ▲ Next.js 14.2.5
   - Environments: .env.local

   Creating an optimized production build ...
 ✓ Compiled successfully
 ✓ Linting and checking validity of types
Failed to compile.

./src/app/chat/page.tsx:41:18
Type error: Property 'send' does not exist on type 'ComposerRef'.

  39 |   const send = async () => {
  40 |     const composer = composerRef.current;
> 41 |     await composer.send(text);
     |                    ^
  42 |   };
EOF

cat >"$corpus/npm-run.txt" <<'EOF'
> app@1.0.0 build
> next build

info  - Loaded env from .env.local
info  - Linting and checking validity of types
warn  - ESLint: 3 warnings
info  - Creating an optimized production build
info  - Compiled successfully
Route (app)                              Size     First Load JS
┌ ○ /                                    1.2 kB         88.4 kB
├ ○ /chat                                4.1 kB         92.1 kB
└ ○ /settings                            2.8 kB         90.6 kB
EOF

# --- 3. filters, fed through the pipe mode --------------------------------
pipef() { # pipef <filter|-> <file>
  local filter=$1 file=$2
  if [[ $filter == - ]]; then
    pstdin "$file" pipe
  else
    pstdin "$file" pipe --filter "$filter"
  fi
}

# Every registered filter, fed the tool output it exists to compress. The
# second pass without a filter name exercises content-based auto-detection.
for pair in \
  cargo-test:cargo-test.txt pytest:pytest.txt git-log:git-log.txt \
  git-diff:git-diff.txt git-status:git-status.txt grep:grep.txt \
  find:find.txt tsc:tsc.txt vitest:vitest.txt mypy:mypy.txt \
  ruff-check:ruff.json ruff-format:ruff-format.txt prettier:prettier.txt \
  phpunit:phpunit.txt phpstan:phpstan.json pint:pint.json pest:pest.txt \
  ecs:ecs.txt go-test:go-test.txt go-build:go-build.txt ctest:ctest.txt \
  log:log.txt sqlfluff-lint:sqlfluff.json; do
  pipef "${pair%%:*}" "$corpus/${pair#*:}"
done
# Aliases that resolve to the same functions, kept cheap.
pipef cargo "$corpus/cargo-test.txt"
pipef rg "$corpus/grep.txt"
pipef fd "$corpus/find.txt"
pipef php-test "$corpus/pest.txt"
pipef paratest "$corpus/pest.txt"
# Auto-detection: the same corpus with no filter named.
for file in cargo-test.txt pytest.txt git-log.txt git-diff.txt tsc.txt \
  vitest.txt log.txt go-test.txt ctest.txt next.txt npm-run.txt; do
  pipef - "$corpus/$file"
done
# stdin that is not a known format at all, which must pass through untouched.
pipef - "$corpus/git-status.txt"
pstdin "$corpus/npm-run.txt" pipe --passthrough

# The pipeline's own tests: every filter carries inline fixtures, and this runs
# all of them in one process.
p verify
p verify --filter cargo-test
p verify --filter git-diff
p verify --filter pytest
p pipeline show
p pipeline validate
p pipeline test
p pipeline status
p pipeline explain --command 'git status'
p pipeline explain --agent cursor --command 'cargo test'
p pipeline explain --tool Read --file "$corpus/log.txt"
pi pipeline bench "$corpus/cargo-test.txt"
pi pipeline bench "$corpus/git-diff.txt"

# --- 4. the rewrite decision engine ---------------------------------------
# The hook calls one of these per shell tool call; the corpus is the kinds of
# command an agent actually runs, including ones that must not be rewritten.
commands=(
  'git status' 'git diff' 'git diff --stat' 'git log' 'git log --oneline -20'
  'git show HEAD' 'git add .' 'git commit -m wip' 'git push origin main'
  'ls -la' 'ls' 'find . -name *.rs' 'tree -L 2' 'cat src/main.rs'
  'rg pattern src' 'grep -rn pattern .' 'wc -l src/main.rs'
  'cargo build' 'cargo test' 'cargo test --release' 'cargo clippy' 'cargo check'
  'cargo nextest run' 'cargo fmt' 'cargo run -- --help'
  'npm test' 'npm run build' 'npx tsc --noEmit' 'pnpm install' 'bun run dev'
  'pytest -q' 'python -m pytest tests/' 'mypy src' 'ruff check .' 'ruff format .'
  'go test ./...' 'go build ./...' 'dotnet test' 'mvn test' 'gradlew build'
  'docker ps' 'docker logs api' 'kubectl get pods' 'kubectl logs deploy/api'
  'gh pr list' 'glab mr list' 'psql -c select 1' 'aws s3 ls'
  'echo hello' 'sudo systemctl status nginx' 'rm -rf node_modules' 'curl https://example.com'
  'git status && git diff' 'cargo test 2>&1 | tail -20'
  'cd /tmp && ls -la' 'timeout 30 cargo test'
)
i=0
for command in "${commands[@]}"; do
  i=$((i + 1))
  pi rewrite "$command"
  pi rewrite -- "$command"
  pi hook check --agent claude "$command"
  pi hook check --agent cursor "$command"
  pi hook check --agent codex "$command"
  # Each host reads its own payload shape and its own tool name for the shell,
  # so the corpus is replayed once per parser rather than only once.
  printf '{"session_id":"train-%d","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"%s","description":"training"}}\n' \
    "$i" "$command" >"$corpus/hook.json"
  for agent in claude cursor copilot droid; do
    pstdin "$corpus/hook.json" hook "$agent"
  done
  printf '{"hook_event_name":"PreToolUse","permission_mode":"default","tool_name":"Bash","tool_input":{"command":"%s"}}\n' \
    "$command" >"$corpus/hook-codex.json"
  pstdin "$corpus/hook-codex.json" hook codex
  printf '{"tool_name":"RunCommand","tool_input":{"command":"%s"}}\n' \
    "$command" >"$corpus/hook-trae.json"
  pstdin "$corpus/hook-trae.json" hook trae
  printf '{"tool_name":"bash","tool_input":{"command":"%s"}}\n' \
    "$command" >"$corpus/hook-vibe.json"
  pstdin "$corpus/hook-vibe.json" hook vibe
  printf '{"tool_name":"run_shell_command","tool_input":{"command":"%s"}}\n' \
    "$command" >"$corpus/hook-gemini.json"
  pstdin "$corpus/hook-gemini.json" hook gemini
  printf '{"toolCall":{"name":"run_command","args":{"CommandLine":"%s"}}}\n' \
    "$command" >"$corpus/hook-antigravity.json"
  pstdin "$corpus/hook-antigravity.json" hook antigravity
  pi hook opencode --agent build "$command"
done
# Malformed and empty stdin: the hooks must fail open without panicking.
printf 'not json\n' >"$corpus/hook-bad.json"
pstdin "$corpus/hook-bad.json" hook claude
pstdin "$corpus/hook-bad.json" hook cursor
pstdin /dev/null hook claude
pstdin /dev/null hook gemini

# --- 5. the proxy subcommands, against a real tree ------------------------
cd "$proj" || exit 0
git init -q .
git config user.email training@example.com
git config user.name Training
mkdir -p src/core src/cmds tests docs

cat >Cargo.toml <<'EOF'
[package]
name = "fixture"
version = "0.1.0"
edition = "2021"

[dependencies]
serde = { version = "1", features = ["derive"] }
serde_json = "1"
anyhow = "1"
EOF

cat >package.json <<'EOF'
{
  "name": "fixture",
  "private": true,
  "scripts": { "build": "next build", "test": "vitest run" },
  "dependencies": { "next": "14.2.5", "react": "18.3.1" },
  "devDependencies": { "typescript": "5.5.4", "vitest": "2.0.5" }
}
EOF

cat >pyproject.toml <<'EOF'
[project]
name = "fixture"
version = "0.1.0"
dependencies = ["flask>=3.0", "pydantic>=2.7", "httpx>=0.27"]

[project.optional-dependencies]
dev = ["pytest>=8.2", "mypy>=1.10", "ruff>=0.5"]
EOF

printf 'target/\nnode_modules/\n__pycache__/\n' >.gitignore
# A source file long enough for the read filters to truncate meaningfully.
{
  printf '// Fixture module used by the rtk training workload.\n\nuse std::collections::HashMap;\n\n'
  for n in $(seq 1 60); do
    printf 'pub fn handler_%02d(input: &str) -> Option<String> {\n    let trimmed = input.trim();\n    if trimmed.is_empty() {\n        return None;\n    }\n    Some(trimmed.to_uppercase())\n}\n\n' "$n"
  done
} >src/core/main.rs
cp "$corpus/cargo-test.txt" build.log
cp "$corpus/git-diff.txt" src/core/patch.diff
cp "$corpus/ruff.json" report.json
{
  printf '{\n  "name": "fixture",\n  "workspace": {\n    "root": "/home/dev",\n    "packages": [\n'
  for n in $(seq 1 40); do
    printf '      {"name": "pkg-%02d", "version": "1.0.%d", "private": true}%s\n' "$n" "$n" \
      "$([[ $n -lt 40 ]] && printf ,)"
  done
  printf '    ]\n  }\n}\n'
} >data.json
{
  for n in $(seq 1 80); do
    printf 'line %03d: the quick brown fox jumps over the lazy dog and keeps on running past the fence\n' "$n"
  done
} >docs/notes.txt

git add -A
git commit -qm 'initial fixture'
for n in 1 2 3; do
  printf 'more work %d\n' "$n" >>docs/notes.txt
  git add -A
  git commit -qm "fixture commit $n"
done
printf '\n// training edit\n' >>src/core/main.rs
printf 'dirty\n' >>docs/untracked.txt
cp docs/notes.txt docs/notes-mod.txt
sed -i 's/fox/cat/g' docs/notes-mod.txt

# Every proxy subcommand the CLI exposes for a local repository.
pi git status
pi git status --porcelain
pi git status -s
pi git diff
pi git diff --stat
pi git diff docs/notes.txt
pi git log
pi git log --oneline
pi git log -n 2 --stat
pi git show HEAD
pi git show --stat HEAD~1
pi ls -la
pi ls -R src
pi tree -L 2 .
pi tree -d -L 1 .
pi read src/core/main.rs
pi read --level minimal src/core/main.rs
pi read --level aggressive src/core/main.rs
pi read --max-lines 20 src/core/main.rs
pi read --head-lines 10 docs/notes.txt
pi read --tail-lines 10 docs/notes.txt
pi read -n src/core/main.rs
pi read Cargo.toml package.json pyproject.toml
pi smart src/core/main.rs
pi smart docs/notes.txt
pi wc -l docs/notes.txt
pi wc -c docs/notes.txt data.json
pi wc docs/notes.txt data.json src/core/main.rs
pi find -name '*.rs'
pi find . -type f
pi grep handler_ src
pi grep -n handler_ src
pi rg handler_ src
pi rg 'fn handler_1' src
pi diff docs/notes.txt docs/notes-mod.txt
pi json data.json
pi json --keys-only data.json
pi json -d 2 report.json
pi deps .
pi env
pi env -f PATH
pi log build.log
pi summary 'ls -la /usr/lib'
pi summary 'git log --oneline'
pi err 'gcc -c missing.c'
pi err 'sh -c "echo error: link failed >&2; exit 1"'
pi test 'bash -c "cat build.log"'
pi run -c 'ls -la src'
pi run echo hello
pi bypass ls -la
pi cargo --version
pi docker ps
pi kubectl get pods
pi recall --list

# --- 6. the accounting the proxies just recorded --------------------------
cd "$proj" || exit 0
pi gain --text
pi gain --text --history
pi gain --graph
pi gain --daily
pi gain --weekly
pi gain --monthly
pi gain --all
pi gain --format json
pi gain --format csv
pi gain --quota --tier pro
pi gain --project
pi gain --failures
pi gain --recalls
pi gain --by-method
pi gain --by-rule
pi gain --by-layer
pi gain --by-pipeline
pi gain --shadow
p discover
pi discover --all --limit 5
pi discover --project fixture
pi session
pi learn
pi learn --format json
pi learn --all --since 7
pi methods list
pi plugins list
pi tasks list
pi telemetry status
pi hook-audit
pi cc-economics
pi cc-economics --daily
pi recall --list

# --- 7. second pass -------------------------------------------------------
# Profile counters are per-edge, but the second pass catches the paths whose
# first hit was dominated by one-off setup (database creation, config load).
for command in "${commands[@]:0:40}"; do
  pi rewrite "$command"
  pi hook check --agent claude "$command"
done
for pair in cargo-test:cargo-test.txt pytest:pytest.txt git-log:git-log.txt \
  git-diff:git-diff.txt grep:grep.txt find:find.txt tsc:tsc.txt; do
  pipef "${pair%%:*}" "$corpus/${pair#*:}"
done
pi gain --format json
pi discover --all

# Leave the build with the evidence, in the log rather than on the terminal.
printf '\n=== rtk training summary ===\n'
"$bin" gain --format json 2>&1 | head -c 2000 || true
printf '\n'
