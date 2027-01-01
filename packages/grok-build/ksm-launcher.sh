#!/bin/sh
# Grok Build is Electron, which cannot mark its memory mergeable for KSM by
# itself. Preload a small shim that calls prctl(PR_SET_MEMORY_MERGE, 1) at
# startup and periodically, but only when KSM is actually running; otherwise
# the extra mapping flags and refresh thread would have no scanner to use them.
ksm_shim=/usr/lib/grok-build/ksm-shim.so
if [ -r "$ksm_shim" ] && [ "$(cat /sys/kernel/mm/ksm/run 2>/dev/null)" = 1 ]; then
  case ":${LD_PRELOAD:-}:" in
    *":$ksm_shim:"*) ;;
    *) export LD_PRELOAD="${LD_PRELOAD:+$LD_PRELOAD:}$ksm_shim" ;;
  esac
fi

exec /usr/lib/grok-build/grokbuild "$@"
