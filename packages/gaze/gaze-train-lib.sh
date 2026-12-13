#!/usr/bin/env bash
# Shared setup for Gaze's PGO/BOLT workloads.
#
# Gaze hardcodes /etc/gaze/config.toml, /var/cache/gaze and /var/lib/gaze, and
# the daemon connects to the system bus before it owns com.gundulabs.Gaze. A
# profiled build therefore needs root for the training copy and a private bus
# that it can tear down afterwards; neither is acceptable in a normal package
# build, so this file is only sourced by profile-train.sh and the BOLT start
# check.
#
# Every function assumes the caller has already called gaze_run_as_root.

# gaze_run_as_root <script> [args...]
# Re-executes <script> under sudo when the build is running as a normal user.
# The profile variables are passed explicitly: sudo's env_reset drops most of
# them, and without PROFILE_DIR the child would write its counters elsewhere.
gaze_run_as_root() {
  local script=$1
  shift
  # makepkg runs package() inside fakeroot, which reports uid 0 to `id` while
  # the real process is still the build user: writing /etc or /var/lib there
  # fails. FAKEROOTKEY is the reliable discriminator; only a process outside
  # fakeroot can skip the sudo hop.
  if [[ -z ${FAKEROOTKEY:-} && $(id -u) -eq 0 ]]; then
    return 0
  fi
  command -v sudo >/dev/null 2>&1 || {
    printf 'gaze: training needs root to write /etc/gaze and /var/lib/gaze, and sudo is missing\n' >&2
    return 1
  }
  local name
  local -a envs=()
  for name in PROFILE_STAGE PROFILE_ENABLE PROFILE_MODE PROFILE_ROOT PROFILE_DIR \
    PROFILE_DATA PROFILE_LIB PROFILE_TERM_SO PROFILE_CMD_SECONDS LLVM_PROFILE_FILE \
    PROFILE_BOLT_SLEEP_TIME; do
    [[ -n ${!name-} ]] && envs+=("$name=${!name}")
  done
  # -E keeps the profile variables, but it would also carry fakeroot's
  # LD_PRELOAD/FAKEROOTKEY into the real root process. Clear the preload before
  # sudo starts (fakeroot otherwise makes the dynamic loader warn) and unset the
  # fakeroot variables in the child.
  exec env -u LD_PRELOAD sudo -n -E env -u LD_LIBRARY_PATH -u FAKEROOTKEY \
    "${envs[@]}" bash "$script" "$@"
}

# gaze_prepare_work_root <directory>
# Creates the directories the daemon expects and a throwaway HOME. The model
# cache is deliberately not removed: a second profiled build reuses it, and the
# BOLT start check needs the same models the training run just downloaded.
gaze_prepare_work_root() {
  local work=$1
  GAZE_WORK=$work
  mkdir -p "$work/bus" "$work/home"
  export HOME=$work/home
  mkdir -p /run/gaze /var/cache/gaze /var/lib/gaze/users
  chmod 700 /run/gaze /var/cache/gaze /var/lib/gaze /var/lib/gaze/users
}

# gaze_config_prepare
# Writes a minimal no-TPM configuration and remembers the file it replaced.
# The upstream default enables template encryption, which fails closed on a
# build host without a TPM; training does not need biometric storage at all.
gaze_config_prepare() {
  GAZE_CONFIG_PATH=/etc/gaze/config.toml
  GAZE_CONFIG_BACKUP=''
  mkdir -p /etc/gaze
  if [[ -e $GAZE_CONFIG_PATH ]]; then
    GAZE_CONFIG_BACKUP=$(mktemp)
    cp -a "$GAZE_CONFIG_PATH" "$GAZE_CONFIG_BACKUP"
  fi
  cat >"$GAZE_CONFIG_PATH" <<'EOF'
[storage]
encrypt_templates = false

[inference]
execution_provider = "cpu"
device = "cpu"

[liveness]
enabled = true
EOF
  chmod 600 "$GAZE_CONFIG_PATH"
}

gaze_config_restore() {
  [[ -n ${GAZE_CONFIG_PATH:-} ]] || return 0
  if [[ -n ${GAZE_CONFIG_BACKUP:-} ]]; then
    mv -f "$GAZE_CONFIG_BACKUP" "$GAZE_CONFIG_PATH"
    GAZE_CONFIG_BACKUP=''
  else
    rm -f "$GAZE_CONFIG_PATH"
  fi
}

# gaze_bus_start <directory>
# Starts a private bus and points DBUS_SYSTEM_BUS_ADDRESS at it. zbus'
# Connection::system() honours that variable, so the daemon uses this bus
# without needing a service unit or the host's system bus.
gaze_bus_start() {
  GAZE_BUS_DIR=$1
  mkdir -p "$GAZE_BUS_DIR"
  export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$GAZE_BUS_DIR/system.sock"
  local pid
  pid=$(dbus-daemon --session --fork --nopidfile \
    --address="$DBUS_SYSTEM_BUS_ADDRESS" --print-pid=1 \
    2>"$GAZE_BUS_DIR/dbus.log") || {
    cat "$GAZE_BUS_DIR/dbus.log" >&2
    return 1
  }
  GAZE_BUS_PID=${pid//[^0-9]/}
  [[ -n $GAZE_BUS_PID ]]
}

gaze_bus_stop() {
  [[ -n ${GAZE_BUS_PID:-} ]] || return 0
  kill "$GAZE_BUS_PID" 2>/dev/null || true
  GAZE_BUS_PID=''
}

# gaze_daemon_start <binary> <package-root> <logfile>
# Starts the daemon with the staged ONNX Runtime and the SIGTERM-to-exit helper,
# so PGO counters and BOLT .fdata are flushed when the workload ends.
gaze_daemon_start() {
  local bin=$1 root=$2 log=$3
  [[ -r "$root/usr/lib/gaze/libonnxruntime.so" ]] || {
    printf 'gaze: missing staged ONNX Runtime under %s\n' "$root" >&2
    return 1
  }
  env DBUS_SYSTEM_BUS_ADDRESS="$DBUS_SYSTEM_BUS_ADDRESS" \
    GAZE_CPU_ORT_PATH="$root/usr/lib/gaze/libonnxruntime.so" \
    LD_PRELOAD="${PROFILE_TERM_SO:-}" \
    RUST_LOG="${RUST_LOG:-info}" \
    "$bin" >>"$log" 2>&1 &
  GAZE_DAEMON_PID=$!
}

# gaze_daemon_wait <pid> <logfile> [seconds]
# The daemon downloads models before claiming its name, so the first run can
# legitimately take minutes. Once the name is owned, startup has completed.
gaze_daemon_wait() {
  local pid=$1 log=$2 timeout=${3:-900}
  local deadline=$((SECONDS + timeout))
  while ((SECONDS < deadline)); do
    if ! kill -0 "$pid" 2>/dev/null; then
      printf 'gaze: daemon exited before claiming its bus name\n' >&2
      tail -n 40 "$log" >&2 || true
      return 1
    fi
    if dbus-send --bus="$DBUS_SYSTEM_BUS_ADDRESS" --print-reply \
      --reply-timeout=1000 --dest=org.freedesktop.DBus / \
      org.freedesktop.DBus.GetNameOwner string:com.gundulabs.Gaze \
      >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  printf 'gaze: daemon did not claim com.gundulabs.Gaze within %ss\n' "$timeout" >&2
  tail -n 40 "$log" >&2 || true
  return 1
}

gaze_daemon_stop() {
  local pid=${GAZE_DAEMON_PID:-}
  [[ -n $pid ]] || return 0
  kill -TERM "$pid" 2>/dev/null || true
  local _
  for _ in $(seq 1 30); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  GAZE_DAEMON_PID=''
}

# gaze_benchmark
# Runs the daemon's own detector/recognizer/liveness benchmark. Root is the
# caller, so the method needs no polkit authorization.
gaze_benchmark() {
  dbus-send --bus="$DBUS_SYSTEM_BUS_ADDRESS" --print-reply \
    --reply-timeout=120000 --dest=com.gundulabs.Gaze \
    /com/gundulabs/Gaze com.gundulabs.Gaze.Benchmark
}

gaze_cleanup() {
  gaze_daemon_stop
  gaze_bus_stop
  gaze_config_restore
  # The workload runs under sudo and leaves root-owned files behind: a private
  # HOME and bus socket, PGO .profraw counters, and BOLT's 0600 .fdata files.
  # profile.sh reads and merges those as the build user, and makepkg removes the
  # tree afterwards, so hand everything it owns back to that user.
  if [[ -n ${SUDO_UID:-} ]]; then
    local dir
    for dir in "${GAZE_WORK:-}" "${PROFILE_DIR:-}"; do
      [[ -n $dir && -d $dir ]] || continue
      chown -R "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$dir" 2>/dev/null || true
    done
  fi
}
