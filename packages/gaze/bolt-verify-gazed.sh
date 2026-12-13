#!/usr/bin/env bash
# BOLT start check for the rewritten gazed binary.
#
# `gazed` deliberately accepts no arguments, so the generic `--version` check in
# scripts/profile.sh cannot prove that a BOLT rewrite still starts. This starts
# the real daemon on a private bus, waits for com.gundulabs.Gaze and runs one
# inference benchmark. It is called by profile.sh as:
#
#   bolt-verify-gazed.sh <binary> <package-root>
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=gaze-train-lib.sh
source "$here/gaze-train-lib.sh"

gaze_run_as_root "$0" "$@" || exit 1

bin=${1:?rewritten gazed path is required}
root=${2:?package root is required}
work=$(mktemp -d)
trap 'gaze_cleanup; rm -rf "$work"' EXIT

gaze_prepare_work_root "$work"
gaze_config_prepare || exit 1
gaze_bus_start "$work/bus" || exit 1
gaze_daemon_start "$bin" "$root" "$work/gazed.log" || exit 1

# Startup alone exercises constructors and model/session setup; the benchmark
# also runs the detector, recognizer and liveness kernels a rewrite could have
# reordered incorrectly.
if gaze_daemon_wait "$GAZE_DAEMON_PID" "$work/gazed.log" 120; then
  gaze_benchmark >/dev/null
  exit $?
fi
exit 1
