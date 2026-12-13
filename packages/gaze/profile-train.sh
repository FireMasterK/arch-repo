#!/usr/bin/env bash
# Training workload for Gaze, run by scripts/profile.sh while the installed
# build is instrumented. PROFILE_STAGE is pgo or bolt; PROFILE_ROOT is the
# DESTDIR tree (PGO) or the package root (BOLT).
#
# The workload starts the real daemon, waits for it to claim com.gundulabs.Gaze,
# and drives its inference benchmark. That covers model loading, ONNX Runtime
# session setup, SCRFD/ArcFace/MiniFASNet execution, the DBus method path and
# the CLI's doctor/benchmark client. Camera capture and enrollment need real
# hardware and are not part of a package build.
set -uo pipefail
# shellcheck source=../../scripts/profile.sh
source "${PROFILE_LIB:?PROFILE_LIB is required}"

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=gaze-train-lib.sh
source "$here/gaze-train-lib.sh"

gaze_run_as_root "$0" "$@" || exit 1

root=${PROFILE_ROOT:?PROFILE_ROOT is required}
bin=$root/usr/bin/gazed
work=${PROFILE_DATA:?PROFILE_DATA is required}/train
mkdir -p "$work"

gaze_prepare_work_root "$work"
trap gaze_cleanup EXIT

gaze_config_prepare
gaze_bus_start "$work/bus" || exit 1
gaze_daemon_start "$bin" "$root" "$work/gazed.log" || exit 1
gaze_daemon_wait "$GAZE_DAEMON_PID" "$work/gazed.log" 900 || exit 1

# The benchmark warms up each session for three iterations and then times
# fifteen, so a few calls give the profile enough samples without making the
# build wait on the models repeatedly.
for _ in 1 2 3; do
  gaze_benchmark >/dev/null || exit 1
done

# Client paths: argument parsing, the DBus proxy, and doctor's benchmark call.
profile_run_cmd "$root/usr/bin/gaze" --version
profile_run_cmd "$root/usr/bin/gaze" --help
profile_run_cmd "$root/usr/bin/gaze" doctor
profile_run_cmd "$root/usr/bin/gaze" doctor --benchmark

gaze_daemon_stop
