#!/usr/bin/env bash
# Profile-guided optimisation (PGO) and BOLT helpers for PKGBUILDs.
#
# The build driver sources this file into the environment of a package build
# (PROFILE_LIB). A PKGBUILD sources it and its profile.conf, then asks for
# flags and training at the points where its build system needs them. This
# file is meant to be sourced, never executed.
#
# Stages
#   generate   build instrumented, install to $PROFILE_ROOT, run the training
#              workload, keep the collected profile
#   use        rebuild with -fprofile-use, with relocations kept for BOLT
#   bolt       instrument the final binaries, run the same workload, rewrite
#              the binaries with llvm-bolt
#
# Configuration (profile.conf, or the environment)
#   PROFILE_MODE       off | pgo | bolt | pgo+bolt
#   PROFILE_CC         gcc (default) or clang
#   PROFILE_TRAIN      training script, relative to the package directory
#   PROFILE_GUI        true to run GUI workloads under headless Weston
#   PROFILE_GUI_SECONDS  seconds a GUI workload runs before it is asked to quit
#   PROFILE_CMD_SECONDS  timeout for a single non-GUI training command
#   PROFILE_TRAIN_TIMEOUT  overall timeout for the training script
#   PROFILE_UI_WINDOW_WAIT  seconds to wait for a window to appear (X11)
#   PROFILE_UI_KEY_DELAY  milliseconds between synthetic keystrokes (X11)
#   PROFILE_UI_SCREEN  Xvfb geometry for interactive sessions
#   PROFILE_BOLT_ARGS  extra llvm-bolt options for executables
#   PROFILE_BOLT_SO_ARGS  extra llvm-bolt options for shared objects
#   PROFILE_BOLT_PROBES  shell snippets a rewritten binary must still pass
#   PROFILE_BOLT_START  associative array: package-relative path -> shell snippet
#                      run as `bash -c "$snippet" _ "$binary" "$pkgdir"` in place
#                      of the default `--version` check. A daemon that has no
#                      `--version` flag uses this to start, exercise a real code
#                      path and exit cleanly. A non-zero status rolls the rewrite
#                      back.
#
# The build driver sets PROFILE_ENABLE. Without it this file stays inert, so a
# plain `makepkg` or `makepkg --printsrcinfo` behaves exactly as before.

profile_log() { printf '==> profile: %s\n' "$*" >&2; }
profile_warn() { printf 'warning: profile: %s\n' "$*" >&2; }

profile_defaults() {
  if [[ ${PROFILE_ENABLE:-false} != true ]]; then
    PROFILE_MODE=off
  fi
  : "${PROFILE_MODE:=off}"
  : "${PROFILE_CC:=gcc}"
  : "${PROFILE_TRAIN:=profile-train.sh}"
  : "${PROFILE_GUI:=false}"
  : "${PROFILE_GUI_SECONDS:=45}"
  : "${PROFILE_CMD_SECONDS:=120}"
  : "${PROFILE_TRAIN_TIMEOUT:=1200}"
  : "${PROFILE_TIMEOUT:=120}"
  : "${PROFILE_BOLT_SLEEP_TIME:=5}"
  : "${PROFILE_UI_WINDOW_WAIT:=60}"
  : "${PROFILE_UI_KEY_DELAY:=40}"
  : "${PROFILE_UI_SCREEN:=1280x800}"
  : "${PROFILE_UI_CLICK:=true}"
  : "${PROFILE_UI_SETTLE:=2}"
  : "${PROFILE_PGO_DISABLED:=false}"
  PROFILE_LIB_DIR=${PROFILE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)}
  if ! declare -p PROFILE_BOLT_ARGS >/dev/null 2>&1; then
    PROFILE_BOLT_ARGS=(
      -reorder-blocks=ext-tsp
      -reorder-functions=hfsort+
      -split-functions
      -split-all-cold
      -split-eh
      -icf=1
      -use-gnu-stack
      -plt=hot
      -dyno-stats
    )
  fi
  if ! declare -p PROFILE_BOLT_SO_ARGS >/dev/null 2>&1; then
    PROFILE_BOLT_SO_ARGS=(
      -reorder-blocks=ext-tsp
      -reorder-functions=hfsort
      -split-functions
      -icf=1
      -use-gnu-stack
      -dyno-stats
    )
  fi
  if ! declare -p PROFILE_BOLT_PROBES >/dev/null 2>&1; then
    PROFILE_BOLT_PROBES=()
  fi
  if ! declare -p PROFILE_BOLT_START >/dev/null 2>&1; then
    declare -gA PROFILE_BOLT_START=()
  fi
}

profile_enabled() { [[ ${PROFILE_MODE:-off} != off ]]; }
profile_pgo_enabled() {
  [[ ${PROFILE_MODE:-off} == pgo || ${PROFILE_MODE:-off} == pgo+bolt ]] &&
    [[ ${PROFILE_PGO_DISABLED:-false} != true ]]
}
profile_bolt_enabled() {
  [[ ${PROFILE_MODE:-off} == bolt || ${PROFILE_MODE:-off} == pgo+bolt ]]
}
profile_disable_pgo() { PROFILE_PGO_DISABLED=true; }

# profile_prepare
# Creates the profile workspace and builds the small helpers. Safe to call more
# than once; the package build calls it from build() and again from package().
profile_prepare() {
  profile_defaults
  profile_enabled || return 0
  [[ ${_PROFILE_PREPARED:-false} == true ]] && return 0

  : "${PROFILE_DIR:=${srcdir:?srcdir is required for profiling}/.profile}"
  : "${PROFILE_ROOT:=$srcdir/profile-root}"
  mkdir -p "$PROFILE_DIR/logs"
  profile_build_term
  if profile_bolt_enabled; then
    profile_build_bolt_runtime
    _profile_drop_no_plt
  fi
  _PROFILE_PREPARED=true
  profile_log "mode=${PROFILE_MODE} cc=${PROFILE_CC} dir=${PROFILE_DIR}"
}

# profile_pgo_prepare
# Starts a fresh PGO run: removes profiles from an earlier build of this tree.
profile_pgo_prepare() {
  profile_prepare
  mkdir -p "$PROFILE_DIR"
  # GCC's -fprofile-abs-path mirrors the absolute object path below the profile
  # directory, so the counters are not all at the top level.
  find "$PROFILE_DIR" \( -name '*.gcda' -o -name '*.gcov' \
    -o -name '*.profraw' -o -name 'merged.profdata' \) -delete
  : >"$PROFILE_DIR/stats.txt"
}

profile_build_term() {
  [[ -x ${PROFILE_TERM_SO:-} ]] && return 0
  PROFILE_TERM_SO=$PROFILE_DIR/profile-term.so
  # The helper only has to turn SIGTERM into exit(0), so it is built with the
  # same compiler the package uses when that one is present: a package that
  # builds with clang should not need gcc installed just for this.
  local cc=${PROFILE_CC:-gcc}
  command -v "$cc" >/dev/null || cc=gcc
  if ! command -v "$cc" >/dev/null; then
    profile_warn 'no C compiler; GUI training cannot flush profiles on SIGTERM'
    return 1
  fi
  if ! "$cc" -shared -fPIC -O2 -o "$PROFILE_TERM_SO" \
    "$PROFILE_LIB_DIR/profile-term.c" >>"$PROFILE_DIR/logs/helpers.log" 2>&1; then
    profile_warn 'could not build the profile exit helper'
    PROFILE_TERM_SO=''
    return 1
  fi
}

# profile_build_bolt_runtime
# Arch builds LLVM with GCC, and its libbolt_rt_instr.a carries
# R_X86_64_GOTPCRELX relocations that BOLT's JITLink rejects ("unsupported edge
# kind RequestGOTAndTransformToPCRel32GOTLoadRelaxable"). The runtime is a
# single self-contained C++ file; compiling it with clang produces relocations
# BOLT understands. It is tiny, so build it per package build.
profile_build_bolt_runtime() {
  [[ -s ${PROFILE_BOLT_RUNTIME:-} ]] && return 0
  PROFILE_BOLT_RUNTIME=$PROFILE_DIR/libbolt_rt_instr.a
  local src=$PROFILE_LIB_DIR/bolt-runtime
  if ! command -v clang++ >/dev/null || ! command -v ar >/dev/null; then
    profile_warn 'clang is missing; BOLT needs it for the instrumentation runtime'
    PROFILE_BOLT_RUNTIME=''
    return 1
  fi
  if ! clang++ -std=c++17 -O2 -ffreestanding -fno-exceptions -fno-rtti \
    -fno-stack-protector -fomit-frame-pointer -mno-sse -mgeneral-regs-only \
    -fPIC -I"$src" -c "$src/instr.cpp" -o "$PROFILE_DIR/instr.o" \
    >>"$PROFILE_DIR/logs/helpers.log" 2>&1; then
    profile_warn 'could not compile the BOLT instrumentation runtime'
    PROFILE_BOLT_RUNTIME=''
    return 1
  fi
  ar rcs "$PROFILE_BOLT_RUNTIME" "$PROFILE_DIR/instr.o"
  profile_log 'built the clang BOLT instrumentation runtime'
}

# _profile_drop_no_plt
# With -fno-plt the compiler emits `call *foo@GOTPCREL(%rip)` (an `ff 15`
# indirect call through the GOT), which the linker relaxes into a direct call by
# keeping the 6-byte form and spending a prefix byte on it: mold writes
# `rex / call / disp32`. The relocation that stays behind then reads
# R_X86_64_PC32, and BOLT patches a PC32 displacement by writing it at the
# instruction's second byte, assuming the usual `opcode, disp32` shape. On the
# relaxed call that second byte is the opcode, so every such call BOLT rewrites
# loses its opcode and its displacement is computed one byte short: the binary
# loads, runs, and jumps into the middle of an instruction as soon as one of
# those calls executes. Prefix-padded calls that carry R_X86_64_PLT32 (assembler
# alignment padding on an ordinary direct call) are patched correctly, so the
# trip is specific to the GOT-indirect form.
#
# Dropping -fno-plt makes the compiler emit an ordinary PLT32 call, which the
# linker turns into a plain 5-byte `e8` and BOLT patches correctly. Rust code is
# unaffected (rustc does not use -fno-plt); precompiled compiler-rt bitcode still
# carries the pattern, which is what scripts/bolt-reloc-audit.py catches.
_profile_drop_no_plt() {
  local var value
  for var in CFLAGS CXXFLAGS; do
    value=${!var-}
    [[ $value == *-fno-plt* ]] || continue
    # shellcheck disable=SC2206
    local -a flags=(${value//-fno-plt/})
    printf -v "$var" '%s' "${flags[*]}"
    export "${var?}"
    profile_log "dropped -fno-plt from $var: BOLT mis-patches prefix-padded calls"
  done
}

# profile_cflags <generate|use>
# Prints the compiler flags for the requested PGO stage.
profile_cflags() {
  local stage=$1
  if [[ ${PROFILE_CC:-gcc} == clang ]]; then
    case $stage in
    generate) printf '%s\n' "-fprofile-generate=$PROFILE_DIR" ;;
    use) printf '%s\n' "-fprofile-instr-use=$PROFILE_DIR/merged.profdata -Wno-profile-instr-unprofiled -Wno-profile-instr-out-of-date" ;;
    *) return 0 ;;
    esac
    return 0
  fi
  case $stage in
    generate) printf '%s\n' "-fprofile-generate=$PROFILE_DIR -fprofile-abs-path -fprofile-update=atomic" ;;
    use) printf '%s\n' "-fprofile-use=$PROFILE_DIR -fprofile-correction -fprofile-partial-training -fno-reorder-blocks-and-partition -Wno-missing-profile -Wno-coverage-mismatch" ;;
    *) return 0 ;;
  esac
}

# profile_rustflags <generate|use>
# rustc's own PGO flags. Rust is compiled by LLVM, so the flags name an LLVM
# profile: -Cprofile-generate writes .profraw through LLVM_PROFILE_FILE (which
# profile_train exports) and -Cprofile-use reads the merged.profdata that
# profile_pgo_finish produces. Cargo owns its own link step, so the profile
# runtime is linked from these flags too; nothing goes into LDFLAGS.
profile_rustflags() {
  local stage=$1
  case $stage in
  generate) printf '%s\n' "-Cprofile-generate=$PROFILE_DIR" ;;
  use) printf '%s\n' "-Cprofile-use=$PROFILE_DIR/merged.profdata" ;;
  *) return 0 ;;
  esac
}

# profile_ldflags <generate|use>
# The profiling runtime has to be linked in both stages, and BOLT needs the
# static relocations that --emit-relocs keeps.
profile_ldflags() {
  local stage=$1 out=''
  if [[ ${PROFILE_CC:-gcc} == clang ]]; then
    case $stage in
    generate) out="-fprofile-generate=$PROFILE_DIR" ;;
    use) out="-fprofile-instr-use=$PROFILE_DIR/merged.profdata" ;;
    *) return 0 ;;
    esac
  else
    case $stage in
    generate) out="-fprofile-generate=$PROFILE_DIR -fprofile-abs-path -fprofile-update=atomic" ;;
    use) out="-fprofile-use=$PROFILE_DIR -fprofile-correction -fprofile-partial-training -fno-reorder-blocks-and-partition" ;;
    *) return 0 ;;
    esac
  fi
  if profile_bolt_enabled; then
    out+=" -Wl,--emit-relocs"
  fi
  printf '%s\n' "$out"
}

# profile_pgo_finish
# Merges an LLVM profile and verifies that the training run produced something.
# Both Clang's and rustc's instrumentation write .profraw, so one merge serves
# a C/C++ package, a Rust one, and a tree that mixes them.
profile_pgo_finish() {
  local count size profdata
  local -a raw gcda
  mapfile -t raw < <(find "$PROFILE_DIR" -maxdepth 1 -name '*.profraw' -type f)
  mapfile -t gcda < <(find "$PROFILE_DIR" -name '*.gcda' -type f)
  if ((${#raw[@]} > 0)); then
    if ! command -v llvm-profdata >/dev/null; then
      profile_warn 'llvm-profdata is missing; cannot merge the LLVM profile'
      return 1
    fi
    if ! llvm-profdata merge -o "$PROFILE_DIR/merged.profdata" "${raw[@]}" \
      >>"$PROFILE_DIR/logs/profdata.log" 2>&1; then
      profile_warn 'llvm-profdata merge failed'
      return 1
    fi
    profdata=$PROFILE_DIR/merged.profdata
    count=${#raw[@]}
    size=$(du -cb "${raw[@]}" "$profdata" | tail -n 1 | cut -f1)
  elif ((${#gcda[@]} == 0)); then
    profile_warn 'training produced no profile files'
    return 1
  else
    count=${#gcda[@]}
    size=$(du -cb "${gcda[@]}" | tail -n 1 | cut -f1)
  fi
  profile_log "collected ${count} profile file(s), ${size} bytes"
  {
    printf 'PGO profiles: %s file(s), %s bytes\n' "$count" "$size"
  } >>"$PROFILE_DIR/stats.txt"
}

# profile_train <pgo|bolt>
# Runs the package's training script with the profile roots and timeouts set.
profile_train() {
  local stage=$1 rc=0
  profile_prepare
  local script=${PROFILE_TRAIN:-profile-train.sh}
  [[ $script == /* ]] || script=${startdir:-$PWD}/$script
  if [[ ! -r $script ]]; then
    profile_warn "no training script at $script"
    return 1
  fi
  export PROFILE_STAGE=$stage
  export PROFILE_ENABLE PROFILE_MODE PROFILE_CC PROFILE_BOLT_SLEEP_TIME
  export PROFILE_ROOT PROFILE_DIR PROFILE_DATA=$PROFILE_DIR PROFILE_LIB
  export PROFILE_TERM_SO PROFILE_GUI PROFILE_GUI_SECONDS PROFILE_CMD_SECONDS
  export LLVM_PROFILE_FILE="$PROFILE_DIR/%m_%p.profraw"
  profile_log "training ($stage) with $(basename "$script")"
  timeout --foreground --kill-after=15 "$PROFILE_TRAIN_TIMEOUT" \
    bash "$script" >>"$PROFILE_DIR/logs/train-$stage.log" 2>&1 || rc=$?
  if ((rc == 124 || rc == 137)); then
    profile_warn "training timed out after ${PROFILE_TRAIN_TIMEOUT}s"
  elif ((rc != 0)); then
    profile_warn "training script exited $rc (best-effort)"
  fi
  # A training script is allowed to exit non-zero for a best-effort workload;
  # what matters is whether profile data actually landed, and that is checked by
  # profile_pgo_finish / the BOLT step below.
  return 0
}

# profile_run_cmd <command...>
# Runs one training command outside a compositor. The exit helper is preloaded
# for both stages: PGO needs it so libgcov flushes, and BOLT's runtime writes
# its .fdata from the DT_FINI hook. SIGTERM then becomes a clean exit(0).
profile_run_cmd() {
  local log
  log=$PROFILE_DIR/logs/cmd-$(date +%s%N).log
  local -a pre=()
  if [[ -n ${PROFILE_TERM_SO:-} ]]; then
    pre=(env "LD_PRELOAD=$PROFILE_TERM_SO")
  fi
  local rc=0
  timeout --foreground --kill-after=10 --signal=TERM "${PROFILE_CMD_SECONDS:-120}" \
    "${pre[@]}" "$@" >>"$log" 2>&1 || rc=$?
  if ((rc == 124 || rc == 137)); then
    profile_log "command ran for its full ${PROFILE_CMD_SECONDS}s: $*"
  elif ((rc != 0)); then
    profile_warn "training command exited $rc: $* (see $(basename "$log"))"
  fi
  return 0
}

# profile_gui_session <command...>
# Starts a private headless Weston and a session bus, runs the command for
# PROFILE_GUI_SECONDS, then asks it to quit. profile-term.so turns SIGTERM into
# exit(0), which is what lets libgcov flush for PGO and BOLT's DT_FINI hook
# write the .fdata for BOLT. The session runs in a subshell so its HOME, XDG_*
# and WAYLAND_DISPLAY exports cannot leak into the surrounding build.
profile_gui_session() {
  ( _profile_gui_session "$@" )
}

_profile_gui_session() {
  local dir
  dir=$PROFILE_DIR/logs/gui-$(date +%s%N)
  mkdir -p "$dir"
  export XDG_RUNTIME_DIR=$dir/xdg
  export XDG_CONFIG_HOME=$dir/home/.config
  export XDG_CACHE_HOME=$dir/home/.cache
  export XDG_DATA_HOME=$dir/home/.local/share
  export HOME=$dir/home
  mkdir -p "$XDG_RUNTIME_DIR" "$HOME"
  chmod 700 "$XDG_RUNTIME_DIR"

  if command -v dbus-launch >/dev/null; then
    eval "$(dbus-launch --sh-syntax)"
  fi

  weston --backend=headless-backend.so --socket=wl-profile \
    --width=1280 --height=800 --idle-time=0 \
    --log="$dir/weston.log" >"$dir/weston.out" 2>&1 &
  # Deliberately not local: the EXIT trap below runs after this function's
  # locals are gone, so it can only see shell-wide variables in the subshell.
  weston_pid=$!
  cleanup() {
    kill "$weston_pid" 2>/dev/null || true
    [[ -n ${DBUS_SESSION_BUS_PID:-} ]] && kill "$DBUS_SESSION_BUS_PID" 2>/dev/null || true
  }
  trap cleanup EXIT
  local _
  for _ in $(seq 1 100); do
    [[ -S $XDG_RUNTIME_DIR/wl-profile ]] && break
    kill -0 "$weston_pid" 2>/dev/null || break
    sleep 0.1
  done
  if [[ ! -S $XDG_RUNTIME_DIR/wl-profile ]]; then
    profile_warn "headless Weston did not start (see $dir/weston.log)"
    return 1
  fi

  export WAYLAND_DISPLAY=wl-profile
  export GDK_BACKEND=wayland
  export QT_QPA_PLATFORM=wayland
  export LIBGL_ALWAYS_SOFTWARE=1
  export FONTCONFIG_NO_CHECK_CACHE_VERSION=1

  local -a pre=()
  if [[ -n ${PROFILE_TERM_SO:-} ]]; then
    pre=(env "LD_PRELOAD=$PROFILE_TERM_SO")
  fi
  profile_log "GUI workload: $* (${PROFILE_GUI_SECONDS}s)"
  "${pre[@]}" "$@" >"$dir/app.log" 2>&1 &
  local app_pid=$!
  local deadline=$((SECONDS + PROFILE_GUI_SECONDS))
  while ((SECONDS < deadline)); do
    kill -0 "$app_pid" 2>/dev/null || break
    sleep 1
  done
  if kill -0 "$app_pid" 2>/dev/null; then
    kill -TERM "$app_pid" 2>/dev/null || true
    for _ in $(seq 1 20); do
      kill -0 "$app_pid" 2>/dev/null || break
      sleep 0.5
    done
    kill -KILL "$app_pid" 2>/dev/null || true
  fi
  wait "$app_pid" 2>/dev/null || true
  return 0
}

# ---------------------------------------------------------------------------
# Interactive sessions
#
# A headless Weston session runs the real Wayland paths, but it accepts no
# synthetic input: a workload that has to type into a search bar, open a
# preferences dialog or pick a menu item needs an input device. Xvfb plus
# xdotool is one, and the applications' X11 backend runs the same code as the
# Wayland one below GDK/Qt. The workload gets a driver function which launches
# the application itself, so one session can open as many windows as it needs.
# ---------------------------------------------------------------------------

# profile_ui_session <driver> [args...]
# Runs <driver> (a shell function or a script) inside a private X server and
# session bus. Everything the driver starts is killed when it returns, and the
# application is ended with SIGTERM so libgcov flushes and BOLT writes .fdata.
profile_ui_session() {
  local driver=$1
  shift
  ( _profile_ui_session "$driver" "$@" )
}

_profile_ui_session() {
  local driver=$1
  shift
  if ! command -v Xvfb >/dev/null || ! command -v xdotool >/dev/null; then
    profile_warn 'Xvfb and xdotool are missing; skipping the interactive workload'
    return 1
  fi

  local dir
  dir=$PROFILE_DIR/logs/ui-$(date +%s%N)
  mkdir -p "$dir"
  export XDG_RUNTIME_DIR=$dir/xdg
  export XDG_CONFIG_HOME=$dir/home/.config
  export XDG_CACHE_HOME=$dir/home/.cache
  export XDG_DATA_HOME=$dir/home/.local/share
  export HOME=$dir/home
  mkdir -p "$XDG_RUNTIME_DIR" "$HOME"
  chmod 700 "$XDG_RUNTIME_DIR"
  export _PROFILE_UI_DIR=$dir
  export _PROFILE_UI_PID=''

  if command -v dbus-launch >/dev/null; then
    eval "$(dbus-launch --sh-syntax)"
  fi

  # Claim a free display number: a runner can build several packages at once,
  # and each training run starts its own server.
  local num=${PROFILE_UI_DISPLAY:-91}
  while ((num < 190)); do
    [[ ! -e /tmp/.X11-unix/X$num && ! -e /tmp/.X$num-lock ]] && break
    num=$((num + 1))
  done
  export DISPLAY=:$num
  local screen=${PROFILE_UI_SCREEN:-1280x800}
  Xvfb "$DISPLAY" -screen 0 "${screen}x24" -nolisten tcp \
    >"$dir/xvfb.log" 2>&1 &
  export _PROFILE_UI_WIDTH=${screen%x*}
  export _PROFILE_UI_HEIGHT=${screen#*x}
  # Deliberately not local: the EXIT trap runs after these locals are gone.
  xvfb_pid=$!
  # Xvfb has no window manager, and without one no window is ever active, so
  # forceActiveFocus() inside a Qt Quick text field does nothing and typed keys
  # go nowhere. Any small ICCCM window manager is enough: it maps the window,
  # gives it the input focus and honours the activation request.
  wm_pid=''
  local wm
  for wm in openbox fluxbox matchbox-window-manager; do
    command -v "$wm" >/dev/null || continue
    "$wm" >"$dir/wm.log" 2>&1 &
    wm_pid=$!
    break
  done
  cleanup_ui() {
    [[ -n ${_PROFILE_UI_PID:-} ]] && kill -TERM "$_PROFILE_UI_PID" 2>/dev/null
    [[ -n ${wm_pid:-} ]] && kill "$wm_pid" 2>/dev/null
    kill "$xvfb_pid" 2>/dev/null || true
    [[ -n ${DBUS_SESSION_BUS_PID:-} ]] && kill "$DBUS_SESSION_BUS_PID" 2>/dev/null
  }
  trap cleanup_ui EXIT

  local _
  for _ in $(seq 1 100); do
    [[ -S /tmp/.X11-unix/X$num ]] && break
    kill -0 "$xvfb_pid" 2>/dev/null || break
    sleep 0.1
  done
  if [[ ! -S /tmp/.X11-unix/X$num ]]; then
    profile_warn "Xvfb did not start (see $dir/xvfb.log)"
    return 1
  fi

  export GDK_BACKEND=x11
  export QT_QPA_PLATFORM=xcb
  export LIBGL_ALWAYS_SOFTWARE=1
  export FONTCONFIG_NO_CHECK_CACHE_VERSION=1
  profile_log "interactive session on $DISPLAY (driver: $driver)"

  "$driver" "$@"
}

# profile_ui_launch <command...>
# Starts the application, waits for its first window and gives it the input
# focus. Profile data survives the session only if the application is asked to
# quit, which profile_ui_kill (and the session's exit trap) does.
profile_ui_launch() {
  local -a pre=()
  if [[ -n ${PROFILE_TERM_SO:-} ]]; then
    pre=(env "LD_PRELOAD=$PROFILE_TERM_SO")
  fi
  profile_log "UI workload: $*"
  "${pre[@]}" "$@" >>"$_PROFILE_UI_DIR/app.log" 2>&1 &
  _PROFILE_UI_PID=$!
  local deadline=$((SECONDS + ${PROFILE_UI_WINDOW_WAIT:-60}))
  while ((SECONDS < deadline)); do
    if ! kill -0 "$_PROFILE_UI_PID" 2>/dev/null; then
      profile_warn "the application exited before its window appeared"
      return 1
    fi
    [[ -n $(_profile_ui_windows) ]] && break
    sleep 0.5
  done
  _profile_ui_focus || return 1
  # A freshly mapped window does not reliably hand keyboard focus to the widget
  # the workload wants to type into, and GTK/Qt both need a moment after the
  # click before the first keystroke is accepted.
  if [[ ${PROFILE_UI_CLICK:-true} == true ]]; then
    profile_ui_pause "${PROFILE_UI_SETTLE:-2}"
    profile_ui_click_window
    profile_ui_pause 1
  fi
  profile_ui_titles
  return 0
}

# profile_ui_kill
# Ends the running application with SIGTERM, which profile-term.so turns into
# exit(0), and waits for it so the profile is on disk before the next step.
profile_ui_kill() {
  [[ -n ${_PROFILE_UI_PID:-} ]] || return 0
  local pid=$_PROFILE_UI_PID
  _PROFILE_UI_PID=''
  kill -TERM "$pid" 2>/dev/null || true
  local _
  for _ in $(seq 1 20); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  return 0
}

# _profile_ui_windows
# Prints "<id> <title>" for every mapped window with a title.
_profile_ui_windows() {
  local id title
  for id in $(xdotool search --onlyvisible --name '.+' 2>/dev/null); do
    title=$(xdotool getwindowname "$id" 2>/dev/null) || continue
    [[ -n $title ]] && printf '%s %s\n' "$id" "$title"
  done
  return 0
}

# _profile_ui_focus [title-regex]
# Focuses the most recently created window whose id or title matches, so later
# keys and clicks land in it. Xvfb runs without a window manager, so
# windowactivate cannot be used and the focus has to be set directly.
_profile_ui_focus() {
  local pattern=${1:-.} last
  last=$(_profile_ui_windows |
    awk -v p="$pattern" '$0 ~ p { id = $1 } END { print id }')
  [[ -n $last ]] || return 1
  xdotool windowfocus "$last" 2>/dev/null || true
  return 0
}

# profile_ui_wait_window <title-regex> [seconds]
# Waits for a window to appear and focuses it; used after an action that opens
# a dialog, so the driver can tell whether it opened at all.
profile_ui_wait_window() {
  local pattern=$1 deadline=$((SECONDS + ${2:-20}))
  while ((SECONDS < deadline)); do
    if _profile_ui_focus "$pattern" 2>/dev/null; then
      return 0
    fi
    sleep 0.25
  done
  profile_warn "no window matched '$pattern'"
  return 1
}

# profile_ui_keys <xdotool key sequence>...
# Sends keysyms ("ctrl+f", "Return", "Escape", "Down", "Tab").
profile_ui_keys() {
  xdotool key --clearmodifiers --delay "${PROFILE_UI_KEY_DELAY:-40}" "$@" \
    2>>"$_PROFILE_UI_DIR/input.log"
  return 0
}

# profile_ui_type <text>
# Types the text into the focused widget.
profile_ui_type() {
  xdotool type --clearmodifiers --delay "${PROFILE_UI_KEY_DELAY:-25}" -- "$*" \
    2>>"$_PROFILE_UI_DIR/input.log"
  return 0
}

# profile_ui_click <x> <y>
profile_ui_click() {
  xdotool mousemove "$1" "$2" click 1 2>>"$_PROFILE_UI_DIR/input.log"
  return 0
}

# profile_ui_focus_attention [x-fraction] [y-fraction]
# Clicks once inside the focused window. A freshly mapped GTK window does not
# always hand keyboard focus to a text widget by itself, and a click both moves
# the X input focus and (in an editor) places the caret.
profile_ui_click_window() {
  local fx=${1:-0.35} fy=${2:-0.6} x y id
  id=$(xdotool getwindowfocus 2>/dev/null) || return 1
  eval "$(xdotool getwindowgeometry --shell "$id" 2>/dev/null)" || return 1
  x=$(awk -v a="$X" -v b="$WIDTH" -v f="$fx" 'BEGIN { printf "%d", a + b * f }')
  y=$(awk -v a="$Y" -v b="$HEIGHT" -v f="$fy" 'BEGIN { printf "%d", a + b * f }')
  profile_ui_click "$x" "$y"
  return 0
}

# profile_ui_pause [seconds]
# Lets the application process the input and redraw before the next step.
profile_ui_pause() {
  sleep "${1:-1}"
}

# profile_ui_titles
# Records the window titles currently on screen. A workload that claims to open
# a dialog leaves evidence here even when nothing else about it is asserted.
profile_ui_titles() {
  {
    printf -- '--- %s\n' "$(date +%H:%M:%S)"
    _profile_ui_windows
  } >>"$_PROFILE_UI_DIR/windows.log" 2>/dev/null || true
  return 0
}

# profile_ui_shot <name>
# Saves the current screen as a PNG under the session's log directory. A
# workload that claims to reach a dialog or a composer leaves a picture behind,
# which is the difference between a training run that ran and one that merely
# typed into a window that was not there.
profile_ui_shot() {
  local name=$1 out
  command -v ffmpeg >/dev/null || return 0
  [[ -n ${DISPLAY:-} && -n ${_PROFILE_UI_DIR:-} ]] || return 0
  mkdir -p "$_PROFILE_UI_DIR/shots"
  out=$_PROFILE_UI_DIR/shots/${name:-screen}.png
  ffmpeg -loglevel error -y -f x11grab -draw_mouse 1 \
    -video_size "${_PROFILE_UI_WIDTH:-1280}x${_PROFILE_UI_HEIGHT:-800}" \
    -i "$DISPLAY" -frames:v 1 "$out" >/dev/null 2>&1 || return 0
  return 0
}

# profile_replace <source> <destination>
# Replaces a binary by rename. cp onto a path whose inode is still mapped by
# the training process (or by BOLT's forked profile watcher) fails with
# "Text file busy"; rename swaps the directory entry and leaves the old inode
# to the processes that still hold it.
_profile_replace() {
  local src=$1 dest=$2 tmp
  tmp=$dest.profile-new
  if cp -a "$src" "$tmp" && mv -f "$tmp" "$dest"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# _profile_is_shared <path>
# True for an ELF shared object. `file` reports a PIE executable as
# "pie executable", so a rewrite target of either kind is classified correctly.
_profile_is_shared() {
  file -b "$1" 2>/dev/null | grep -q 'shared object'
}

# _profile_binary_runs <path>
# A BOLT rewrite can produce a binary that no longer starts, or one that starts
# and then spins; --version is the one flag every CLI accepts, and the timeout
# keeps a hung rewrite from stalling the build. A shared object has no entry
# point to start, so it is loaded instead: dlopen runs its initialisers and
# fails on a rewrite that cannot be mapped or relocated.
_profile_binary_runs() {
  local bin=$1
  if _profile_is_shared "$bin"; then
    command -v python3 >/dev/null || return 0
    timeout "${PROFILE_BOLT_VERIFY_TIMEOUT:-30}" python3 -c \
      'import ctypes, sys; ctypes.CDLL(sys.argv[1])' "$bin" >/dev/null 2>&1
    return
  fi
  timeout "${PROFILE_BOLT_VERIFY_TIMEOUT:-30}" "$bin" --version >/dev/null 2>&1
}

# _profile_binary_probes <path>
# Runs the snippets in PROFILE_BOLT_PROBES against a rewritten binary. `--version`
# only proves that the entry point and constructors survived; profile-guided
# block reordering can also corrupt a specific code path (a jump table, a lazy
# initialiser) that the measured workload never visits, and such a binary starts
# and reports its version perfectly. A package that has one of those paths lists
# it here, and a probe that fails rolls the rewrite back. Each entry runs under
# `bash -c`, so it can build its own fixture; the binary under test is $1.
# Probes are written against a program's command line, so the caller runs them
# for executables only: a shared object has no interface to probe that way.
_profile_binary_probes() {
  local bin=$1 probe
  ((${#PROFILE_BOLT_PROBES[@]})) || return 0
  for probe in "${PROFILE_BOLT_PROBES[@]}"; do
    if ! ( cd "${TMPDIR:-/tmp}" &&
      timeout "${PROFILE_BOLT_VERIFY_TIMEOUT:-30}" bash -c "$probe" _ "$bin" ) \
      >>"$PROFILE_DIR/logs/bolt-probes.log" 2>&1; then
      profile_warn "probe failed after the rewrite: $probe"
      return 1
    fi
  done
  return 0
}

# _profile_bolt_audit <pre-bolt binary> <rewritten binary> <label>
# Compares the rewrite with the binary it was made from and fails when BOLT
# patched a call's displacement over its opcode. See
# scripts/bolt-reloc-audit.py for what that means and how it is detected. A
# missing python or an unreadable pair is not a reason to drop the optimisation,
# so those cases only warn.
_profile_bolt_audit() {
  local before=$1 after=$2 label=$3 rc=0 report
  local audit=$PROFILE_LIB_DIR/bolt-reloc-audit.py
  if [[ ! -r $audit ]] || ! command -v python3 >/dev/null; then
    return 0
  fi
  report=$(python3 "$audit" "$before" "$after" 2>&1) || rc=$?
  printf '%s\n' "$report" >>"$PROFILE_DIR/logs/bolt-audit.log"
  case $rc in
    0) return 0 ;;
    1)
      printf '%s\n' "$report" | sed 's/^/    /' >&2
      return 1
      ;;
    *)
      profile_warn "could not audit the $label rewrite; keeping it as built"
      return 0
      ;;
  esac
}

# _profile_bolt_text_mib <binary>
# Prints the size of the binary's .text section in MiB.
_profile_bolt_text_mib() {
  local size
  size=$(readelf -SW "$1" 2>/dev/null |
    awk '{ for (i = 1; i <= NF; i++) if ($i == ".text") { print $(i + 4); exit } }')
  [[ -n $size ]] || return 1
  printf '%d' $(( (16#$size + 1048575) / 1048576 ))
}

# _profile_bolt_needs_hot_list <binary>
# True when the binary holds enough code that the unrestricted instrumentation
# pass is expected to run out of memory. Across the builds so far llvm-bolt's
# peak is roughly 200 MiB per MiB of .text: a 21 MiB player needs 3.5 GiB, and
# a statically linked 90 MiB Qt client is killed on a 16 GiB runner at every
# level of parallelism. The pass is not worth starting when that does not fit
# in half of the memory the machine has free.
_profile_bolt_needs_hot_list() {
  local text avail
  text=$(_profile_bolt_text_mib "$1") || return 1
  avail=$(awk '/^MemAvailable:/ { print int($2 / 1024); exit }' /proc/meminfo 2>/dev/null)
  [[ -n $avail ]] || return 1
  (( text * 200 > avail * 50 / 100 ))
}

# _profile_bolt_hot_list <profdata> <out> <keep>
# Writes, one name per line, the functions to hand BOLT as a list, hottest
# first, named the way BOLT matches them against the symbol table. <keep> is
# either "all", meaning every function the compiler profile saw execute at
# least once, or a divisor such as 2 for the hottest half of those.
#
# BOLT only skips cold functions when it is given a profile, and the
# instrumentation pass by definition runs before one exists, so this is how that
# pass gets told what the compiler already knows: the functions the training ran
# are the ones worth disassembling, and everything else is as cold as a
# perf-based profile would have shown it to be.
_profile_bolt_hot_list() {
  local profdata=$1 out=$2 keep=$3
  [[ -s $profdata ]] || return 1
  command -v llvm-profdata >/dev/null || return 1
  # The report has two shapes: a frontend profile prints "Function count:" for
  # every function, while an IR profile (which is what a Rust build produces)
  # prints only the block counts, the largest of which is the function's own
  # entry count.
  llvm-profdata show --all-functions --counts "$profdata" 2>>"$out.log" |
    awk '
      function flush() {
        if (name == "") return
        if (fncount != "") print fncount "\t" name
        else if (maxblock != "") print maxblock "\t" name
        name = ""; fncount = ""; maxblock = ""
      }
      /^  [^ ]/ {
        flush()
        name = substr($0, 3)
        sub(/:$/, "", name)
        next
      }
      /^[[:space:]]+Function count: / { fncount = $3; next }
      /^[[:space:]]+Block counts: \[/ {
        counts = $0
        sub(/.*\[/, "", counts)
        sub(/\].*/, "", counts)
        maxblock = 0
        fields = split(counts, part, /,[[:space:]]*/)
        for (i = 1; i <= fields; i++)
          if (part[i] + 0 > maxblock) maxblock = part[i] + 0
        next
      }
      END { flush() }
    ' |
    # A function the training never entered is the definition of cold.
    awk '$1 + 0 > 0' |
    sort -k1,1nr |
    awk -v keep="$keep" '
      { n++; name[n] = $2 }
      END {
        if (n == 0) exit 1
        limit = n
        if (keep != "all") {
          limit = int(n / keep)
          if (limit < 1) limit = 1
        }
        for (i = 1; i <= limit; i++) print name[i]
      }
    ' |
    # A profile names a function "<file>;<symbol>" (IR) or "<file>:<symbol>"
    # (frontend); the symbol is what the binary's symbol table holds.
    sed 's/^.*[;:]//' >"$out"
  [[ -s $out ]]
}

# _profile_bolt_exec <workdir> <log> <peak-var> <command>...
# Runs one llvm-bolt invocation from <workdir>, appends its output to <log>, and
# stores the process' peak resident set (MiB) in <peak-var>. BOLT keeps a
# disassembly of every function it is handed, so its working set is what decides
# whether it survives on a small runner. The number is the only evidence a run
# that was killed leaves behind, and it is what a later build can be compared
# against.
_profile_bolt_exec() {
  local dir=$1 log=$2 out=$3
  shift 3
  ( cd "$dir" && exec "$@" ) >>"$log" 2>&1 &
  local pid=$! hi=0 rc=0 value
  while kill -0 "$pid" 2>/dev/null; do
    value=$(sed -n 's/^VmHWM:[[:space:]]*\([0-9]*\).*/\1/p' "/proc/$pid/status" 2>/dev/null)
    [[ -n $value ]] && (( value > hi )) && hi=$value
    sleep 0.2
  done
  wait "$pid" || rc=$?
  printf -v "$out" '%d' $(( hi / 1024 ))
  return "$rc"
}

# profile_bolt_apply <pkgdir> <package-relative binary>...
# Instruments the installed binaries, runs the training workload against the
# package tree, then rewrites each binary with its merged profile. A target
# whose training produced no data is restored untouched, and a rewrite that
# fails the start check or a PROFILE_BOLT_PROBES probe is rolled back, so a
# failed BOLT run can only cost build time, never a broken package.
profile_bolt_apply() {
  local pkgdir=$1
  shift
  profile_bolt_enabled || return 0
  profile_prepare
  if [[ -z ${PROFILE_BOLT_RUNTIME:-} ]]; then
    profile_warn 'BOLT runtime unavailable; leaving binaries untouched'
    return 0
  fi
  if ! command -v llvm-bolt >/dev/null || ! command -v merge-fdata >/dev/null; then
    profile_warn 'llvm-bolt or merge-fdata is missing; leaving binaries untouched'
    return 0
  fi

  local work=$PROFILE_DIR/bolt
  rm -rf "$work"
  mkdir -p "$work/orig" "$work/instrumented" "$work/fdata" "$work/out"

  # Training runs against a private copy of the package tree rather than the
  # package directory. The instrumented binary has to sit at a path that
  # nothing replaces while it runs: BOLT's runtime finds its own file through
  # /proc/self/map_files, and a binary that was overwritten (or unlinked by a
  # rename) there fails to open or loses its .bolt.instr.tables section.
  # Hardlinks make the copy cheap; the binaries below are all installed by
  # rename, which breaks the link instead of editing the shared inode.
  local run=$work/run
  if ! cp -al "$pkgdir" "$run" 2>/dev/null; then
    rm -rf "$run"
    if ! cp -a "$pkgdir" "$run"; then
      profile_warn 'could not stage the package tree for training'
      return 0
    fi
  fi

  local -a rels=()
  local -A ids=()
  local rel bin id
  for rel in "$@"; do
    bin=$pkgdir/$rel
    if [[ ! -f $bin ]]; then
      profile_warn "BOLT target missing: $rel"
      continue
    fi
    id=${rel//\//_}
    ids[$rel]=$id
    cp -a "$bin" "$work/orig/$id"
    # llvm-bolt keeps a disassembly of every function it is handed for the whole
    # run, and without a profile it cannot tell cold code from hot. Asking for
    # less parallelism does not move that peak, so a large binary is offered
    # less code instead: --funcs-file-no-regex limits the pass to functions the
    # compiler profile saw execute, and each retry keeps the hottest half of
    # what the previous one tried. The retries are what calibrate the machine's
    # real ceiling; nothing else predicts it well enough to pick a size up front.
    #
    # The instrumented binary reserves its counter buffer with mmap and commits
    # only the pages the counts land on, so the 1 GiB below costs address space
    # rather than memory unless the counts really need it; llvm-bolt's 100 MiB
    # default is sized for a single function's worth of counters.
    local attempt instrumented=false peak=0 rc=0 keep='' hot_file=''
    local -a ladder=('' '--tasks-per-thread=1' '--no-threads')
    if _profile_bolt_needs_hot_list "$bin"; then
      # The ladder needs the compiler's profile to know what to leave out; without
      # one there is nothing better to try than the plain pass.
      if [[ -s $PROFILE_DIR/merged.profdata ]] && command -v llvm-profdata >/dev/null; then
        profile_log "$rel holds code too large for the plain pass; starting from the functions the training ran"
        ladder=(all 2 4 8)
      else
        profile_warn "no compiler profile to limit the pass for $rel with; trying it unabridged"
      fi
    fi
    # BOLT records the command line it was given inside the output binary, and
    # makepkg flags any package file that mentions $srcdir. Running from the
    # workspace with relative paths keeps that record free of build paths.
    if [[ ! -e $work/libbolt_rt_instr.a ]]; then
      cp -f "$PROFILE_BOLT_RUNTIME" "$work/libbolt_rt_instr.a"
    fi
    for attempt in "${ladder[@]}"; do
      local -a lean=() restrict=()
      case $attempt in
      all | [0-9]*) keep=$attempt ;;
      # The empty entry is the unrestricted pass with llvm-bolt's own threading.
      '') ;;
      *) lean=("$attempt") ;;
      esac
      if [[ -n $keep ]]; then
        if ! _profile_bolt_hot_list "$PROFILE_DIR/merged.profdata" \
          "$work/hot-$id.txt" "$keep"; then
          profile_warn "could not derive a hot function list for $rel"
          head -n 3 "$work/hot-$id.txt.log" 2>/dev/null | sed 's/^/    /' >&2 || true
          break
        fi
        restrict=(--funcs-file-no-regex="hot-$id.txt")
        hot_file=$work/hot-$id.txt
        if [[ $keep == all ]]; then
          profile_log "instrumenting $rel from the $(wc -l <"$hot_file") functions the training ran"
        else
          profile_log "instrumenting $rel from the hottest $(wc -l <"$hot_file") functions the training ran"
        fi
      fi
      rc=0
      _profile_bolt_exec "$work" "$work/instrument-$id.log" peak \
        llvm-bolt "orig/$id" --instrument \
        --runtime-instrumentation-lib=libbolt_rt_instr.a \
        --instrumentation-file="$work/fdata/$id.fdata" \
        --instrumentation-file-append-pid \
        --instrumentation-sleep-time="${PROFILE_BOLT_SLEEP_TIME:-5}" \
        --instrumentation-no-counters-clear \
        --instrumentation-max-size=0x40000000 \
        "${lean[@]}" "${restrict[@]}" \
        -o "instrumented/$id" || rc=$?
      ((rc == 0)) && {
        instrumented=true
        break
      }
      if ((rc == 137 || rc == 9)); then
        profile_warn "instrumenting $rel ran out of memory at ${peak} MiB (attempt $attempt)"
      else
        profile_warn "instrumenting $rel failed with status $rc (attempt $attempt)"
      fi
    done
    if [[ $instrumented != true ]]; then
      profile_warn "could not instrument $rel"
      # llvm-bolt's own message is the only clue for why it refused the binary
      # (an unsupported section, a full disk, an allocation failure), and it is
      # otherwise lost with the build directory.
      tail -n 5 "$work/instrument-$id.log" 2>/dev/null | sed 's/^/    /' >&2 || true
      continue
    fi
    if ! _profile_replace "$work/instrumented/$id" "$run/$rel"; then
      profile_warn "could not install the instrumented $rel"
      continue
    fi
    rels+=("$rel")
    if [[ -n $hot_file ]]; then
      profile_log "instrumented $rel (${peak} MiB peak, $(wc -l <"$hot_file") functions of profile)"
    else
      profile_log "instrumented $rel (${peak} MiB peak)"
    fi
  done

  if ((${#rels[@]} == 0)); then
    profile_warn 'no binary could be instrumented; leaving the package as built'
    return 0
  fi

  PROFILE_ROOT=$run profile_train bolt || true

  # BOLT's runtime writes the profile from the watcher process it forks at
  # startup, so the data lands a moment after the workload exits rather than
  # during training. Give it a few seconds before deciding a target is empty.
  local waited=0 ready rel
  while ((waited < 15)); do
    ready=1
    for rel in "${rels[@]}"; do
      # The runtime creates the file before the watcher has written to it, so
      # existence is not enough: wait until some run has actually recorded data.
      local seen=0 file
      for file in "$work"/fdata/"${ids[$rel]}".fdata*; do
        [[ -s $file ]] && { seen=1; break; }
      done
      ((seen)) || ready=0
    done
    ((ready)) && break
    sleep 1
    waited=$((waited + 1))
  done

  for rel in "${rels[@]}"; do
    id=${ids[$rel]}
    bin=$pkgdir/$rel
    local recorded=0 file
    for file in "$work"/fdata/"$id".fdata*; do
      [[ -s $file ]] && { recorded=1; break; }
    done
    if ((recorded == 0)); then
      profile_warn "no BOLT profile for $rel; publishing the unabridged build"
      # The runtime's own diagnostics are the only clue for why a run produced
      # nothing, and they land in the workload's log.
      grep -h 'BOLT' "$PROFILE_DIR"/logs/gui-*/app.log "$PROFILE_DIR"/logs/cmd-*.log \
        2>/dev/null | sort -u | tail -5 | sed 's/^/    /' >&2 || true
      continue
    fi
    # Each process writes its own file (--instrumentation-file-append-pid), so
    # a daemon that forks workers cannot interleave records.
    # shellcheck disable=SC2086
    merge-fdata "$work"/fdata/"$id".fdata* >"$work/fdata/$id.merged" \
      2>>"$work/merge-$id.log" || {
      profile_warn "could not merge the BOLT profile for $rel"
      continue
    }
    if [[ ! -s $work/fdata/$id.merged ]]; then
      profile_warn "the merged BOLT profile for $rel is empty"
      continue
    fi
    local -a args=()
    if _profile_is_shared "$bin"; then
      args=("${PROFILE_BOLT_SO_ARGS[@]}")
    else
      args=("${PROFILE_BOLT_ARGS[@]}")
    fi
    # The rewrite disassembles the binary again. With a profile in hand BOLT can
    # leave cold functions alone, which is what keeps this pass smaller than the
    # instrumentation one, but the same memory ceiling applies to a large enough
    # binary, so a failure is retried with one task per thread.
    local peak=0 rc=0
    _profile_bolt_exec "$work" "$work/optimize-$id.log" peak \
      llvm-bolt "orig/$id" -data "fdata/$id.merged" \
      -o "out/$id" "${args[@]}" || rc=$?
    if ((rc != 0)); then
      profile_warn "llvm-bolt failed for $rel at ${peak} MiB (status $rc); retrying with one task per thread"
      rc=0
      _profile_bolt_exec "$work" "$work/optimize-$id.log" peak \
        llvm-bolt "orig/$id" -data "fdata/$id.merged" -o "out/$id" \
        --tasks-per-thread=1 "${args[@]}" || rc=$?
    fi
    if ((rc == 0)); then
      # A rewrite can be silently wrong in a way `--version` cannot see: if the
      # link relaxed a call into a prefix-padded instruction, BOLT writes its
      # displacement over the opcode, and the result only crashes when that
      # particular call is executed. The audit compares the rewrite against the
      # binary it was made from and a corrupted rewrite is never installed.
      if [[ ${PROFILE_BOLT_VERIFY:-true} == true ]] &&
        ! _profile_bolt_audit "$work/orig/$id" "$work/out/$id" "$rel"; then
        profile_warn "the optimised $rel has corrupted call sites; keeping the build it was made from"
        continue
      fi
      if ! _profile_replace "$work/out/$id" "$bin"; then
        profile_warn "could not install the optimised $rel"
        continue
      fi
      # Start-check every rewrite; run the package's probes for executables,
      # whose probes drive a command line. A shared object is covered by the
      # load check and by the relocation audit above.
      local verified=true
      if [[ ${PROFILE_BOLT_VERIFY:-true} == true ]]; then
        if [[ -n ${PROFILE_BOLT_START[$rel]:-} ]]; then
          if ! ( cd "${TMPDIR:-/tmp}" &&
            timeout "${PROFILE_BOLT_VERIFY_TIMEOUT:-30}" \
              bash -c "${PROFILE_BOLT_START[$rel]}" _ "$bin" "$pkgdir" ) \
            >>"$PROFILE_DIR/logs/bolt-start.log" 2>&1; then
            verified=false
          fi
        elif ! _profile_binary_runs "$bin"; then
          verified=false
        fi
        if [[ $verified == true ]] && ! _profile_is_shared "$bin" &&
          ! _profile_binary_probes "$bin"; then
          verified=false
        fi
      fi
      if [[ $verified != true ]]; then
        _profile_replace "$work/orig/$id" "$bin" ||
          profile_warn "could not restore the unoptimised $rel"
        profile_warn "the optimised $rel failed verification; keeping the build it was made from"
        continue
      fi
      profile_log "BOLT applied to $rel (${peak} MiB peak)"
      grep -E 'BOLT-INFO: (Functions|Basic blocks|.*execution profile)' \
        "$work/optimize-$id.log" >>"$PROFILE_DIR/stats.txt" 2>/dev/null || true
      printf 'BOLT %s: %s bytes of profile\n' "$rel" \
        "$(stat -c %s "$work/fdata/$id.merged")" >>"$PROFILE_DIR/stats.txt"
    else
      profile_warn "llvm-bolt failed for $rel; the package keeps the build it was made from"
    fi
  done
  return 0
}

# profile_summary
# Prints the profile workspace state for build logs and the job summary.
profile_summary() {
  profile_enabled || return 0
  profile_prepare
  local gcda profraw fdata
  gcda=$(find "$PROFILE_DIR" -name '*.gcda' -type f 2>/dev/null | wc -l)
  profraw=$(find "$PROFILE_DIR" -name '*.profraw' -type f 2>/dev/null | wc -l)
  fdata=$(find "$PROFILE_DIR/bolt/fdata" -name '*.fdata' -type f 2>/dev/null | wc -l)
  profile_log "summary: mode=$PROFILE_MODE gcda=$gcda profraw=$profraw fdata=$fdata"
}

profile_defaults
