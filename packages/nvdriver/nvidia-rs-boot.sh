#!/usr/bin/env bash
# Early-boot desktop loader for nvidia_rs.
#
# Adapted from upstream tools/install_desktop_boot.sh's nvidia-rs-boot.sh for
# Arch packaging (/usr/lib/nvdriver/ paths, /usr/lib/modules tree). It runs
# before display-manager.service and chooses the stack from the kernel command
# line:
#   nv_rs_desktop=stage1  nvidia_rs + modeset bridge + stock 580 modeset/drm
#   nv_rs_desktop=stage2  nvidia_rs + standalone nvidia_rs_modeset/drm
#   nv_rs_desktop=stock   leave stock NVIDIA modules alone (rollback entry)
# Without nv_rs_desktop=, Stage 2 is used unless stock NVIDIA modules are
# installed for this kernel, in which case the default boot is left to stock
# (the stock fallback path). /etc/nvdriver/desktop.conf can override the PCI
# target with NV_RS_PCI_TARGET=... (default: first NVIDIA display controller).
set -euo pipefail

# shellcheck source=/usr/lib/nvdriver/desktop-lib.sh
. /usr/lib/nvdriver/desktop-lib.sh

CONFIG="${NV_RS_DESKTOP_CONFIG:-/etc/nvdriver/desktop.conf}"
NV_RS_PCI_TARGET="${NV_RS_PCI_TARGET:-}"
NV_RS_DEFAULT_STAGE="${NV_RS_DEFAULT_STAGE:-}"
if [ -r "$CONFIG" ]; then
    # shellcheck disable=SC1090
    . "$CONFIG"
fi

KVER="$(uname -r)"
MOD_DIR="/usr/lib/modules/${KVER}/updates/nvdriver"
DRIVER_VERSION="${NV_RS_DRIVER_VERSION:-}"
if [ -z "$DRIVER_VERSION" ] && [ -d "$MOD_DIR" ]; then
    if bridge_probe="$(nv_rs_module_path "$MOD_DIR" nvidia_rs_modeset_bridge)"; then
        DRIVER_VERSION="$(modinfo -F version "$bridge_probe" 2>/dev/null || true)"
    fi
fi
DRIVER_VERSION="${DRIVER_VERSION:-580.178.04}"
RELEASE_ARGS=(gsp_abi=580 "driver_version=${DRIVER_VERSION}")

CMDLINE=""
if [ -r /proc/cmdline ]; then
    CMDLINE="$(cat /proc/cmdline)"
fi
CMDLINE_WORDS=()
if [ -n "$CMDLINE" ]; then
    IFS=$' \t' read -r -a CMDLINE_WORDS <<< "$CMDLINE"
fi

STAGE=""
STAGE_SET=0
for tok in "${CMDLINE_WORDS[@]}"; do
    case "$tok" in
        nv_rs_desktop=stage1) STAGE="stage1"; STAGE_SET=1 ;;
        nv_rs_desktop=stage2) STAGE="stage2"; STAGE_SET=1 ;;
        nv_rs_desktop=stock|nv_rs_desktop=none|nv_rs_desktop=off) STAGE="stock"; STAGE_SET=1 ;;
        nv_rs_desktop=*) STAGE="${tok#nv_rs_desktop=}"; STAGE_SET=1 ;;
    esac
done

case "$STAGE" in
    "") ;;
    stage1|stage2) ;;
    stock) exit 0 ;;
    *) echo "nvidia-rs-boot: unknown stage '${STAGE}'" >&2; exit 1 ;;
esac

nv_rs_stock_modules_present() {
    local name
    for name in nvidia nvidia_uvm nvidia_modeset nvidia_drm; do
        modinfo -k "$KVER" -n "$name" >/dev/null 2>&1 || return 1
    done
    return 0
}

nv_rs_stock_blacklisted_by_cmdline() {
    local tok
    for tok in "${CMDLINE_WORDS[@]}"; do
        case "$tok" in
            modprobe.blacklist=*nvidia*|module_blacklist=*nvidia*) return 0 ;;
        esac
    done
    return 1
}

if [ "$STAGE_SET" -eq 0 ]; then
    case "$NV_RS_DEFAULT_STAGE" in
        "")
            if nv_rs_stock_modules_present && ! nv_rs_stock_blacklisted_by_cmdline; then
                exit 0
            fi
            STAGE="stage2"
            ;;
        stage1|stage2) STAGE="$NV_RS_DEFAULT_STAGE" ;;
        stock|none|off) exit 0 ;;
        *)
            echo "nvidia-rs-boot: invalid NV_RS_DEFAULT_STAGE '${NV_RS_DEFAULT_STAGE}'" >&2
            exit 1
            ;;
    esac
fi

if [ -z "${NV_RS_PCI_TARGET}" ]; then
    NV_RS_PCI_TARGET="$(nv_rs_detect_pci_target || true)"
fi
if [ -z "${NV_RS_PCI_TARGET}" ]; then
    if [ "$STAGE_SET" -eq 0 ] && [ -z "${NV_RS_DEFAULT_STAGE}" ]; then
        echo "nvidia-rs-boot: no NVIDIA PCI device found; leaving the GPU driver unloaded"
        exit 0
    fi
    echo "nvidia-rs-boot: no NVIDIA PCI device found" >&2
    exit 1
fi
case "$NV_RS_PCI_TARGET" in
    \*|[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F].[0-7]) ;;
    *) echo "nvidia-rs-boot: invalid PCI target '${NV_RS_PCI_TARGET}'" >&2; exit 1 ;;
esac

if [ ! -d "$MOD_DIR" ]; then
    echo "nvidia-rs-boot: modules for kernel ${KVER} are not installed at ${MOD_DIR}" >&2
    exit 1
fi

nv_rs_required_module() {
    local name="$1" path
    if ! path="$(nv_rs_module_path "$MOD_DIR" "$name")"; then
        echo "nvidia-rs-boot: missing ${name}.ko* in ${MOD_DIR}" >&2
        return 1
    fi
    printf '%s\n' "$path"
}

BRIDGE_KO=""
STOCK_MODESET=""
STOCK_DRM=""
if [ "$STAGE" = stage1 ]; then
    BRIDGE_KO="$(nv_rs_required_module nvidia_rs_modeset_bridge)" || exit 1
    if [ -d /sys/module/nvidia_rs_modeset ] || [ -d /sys/module/nvidia_rs_drm ]; then
        echo "nvidia-rs-boot: Stage 1 requires nvidia_rs_modeset/nvidia_rs_drm not to be loaded" >&2
        exit 1
    fi
    STOCK_MODESET="$(nv_rs_stock_580_pair_ko "$KVER" nvidia-modeset)"
    STOCK_DRM="$(nv_rs_stock_580_pair_ko "$KVER" nvidia-drm)"
    if [ ! -f "$STOCK_MODESET" ] || [ ! -f "$STOCK_DRM" ]; then
        echo "nvidia-rs-boot: Stage 1 needs the stock 580 nvidia-modeset/nvidia-drm modules for ${KVER}" >&2
        exit 1
    fi
    nv_rs_check_release "$STOCK_MODESET" "$DRIVER_VERSION" || exit 1
    nv_rs_check_release "$STOCK_DRM" "$DRIVER_VERSION" || exit 1
    nv_rs_check_release "$BRIDGE_KO" "$DRIVER_VERSION" || exit 1
fi

nv_rs_collect_configured_devfile_args
CORE_KO=""
if [ ! -d /sys/module/nvidia_rs ]; then
    CORE_KO="$(nv_rs_required_module nvidia_rs)" || exit 1
    nv_rs_filter_configured_devfile_args "$CORE_KO" || exit 1
else
    nv_rs_filter_loaded_devfile_args || exit 1
fi

if [ "$STAGE" = stage1 ]; then
    nv_rs_load_stock_deps "$STOCK_MODESET" || exit 1
    nv_rs_load_stock_deps "$STOCK_DRM" || exit 1
fi

mkdir -p /run/modprobe.d
if [ "$STAGE" = stage2 ]; then
    MASK_TMP="/run/modprobe.d/.nvidia-rs-mask.conf.$$"
    cat > "$MASK_TMP" <<'MASK'
install nvidia /bin/true
install nvidia_uvm /bin/true
install nvidia_modeset /bin/true
install nvidia_drm /bin/true
MASK
else
    MASK_TMP="/run/modprobe.d/.nvidia-rs-mask.conf.$$"
    cat > "$MASK_TMP" <<'MASK'
install nvidia /bin/true
install nvidia_uvm /bin/true
MASK
fi
mv -f "$MASK_TMP" /run/modprobe.d/nvidia-rs-mask.conf

modprobe drm_ttm_helper || true
modprobe video || true

nv_rs_check_param() { # MOD PARAM EXPECTED
    local mod="$1" param="$2" expected="$3"
    local pfile="/sys/module/${mod}/parameters/${param}" actual
    if [ ! -r "$pfile" ]; then
        echo "nvidia-rs-boot: cannot read loaded ${mod} parameter '${param}' (${pfile})" >&2
        exit 1
    fi
    actual="$(cat "$pfile")"
    if [ "${expected}" = "__BOOL_TRUE__" ]; then
        case "${actual}" in
            Y|1) return 0 ;;
        esac
        echo "nvidia-rs-boot: loaded ${mod} parameter ${param}='${actual}' does not match expected enabled (Y/1)" >&2
        exit 1
    elif [ "${actual}" != "${expected}" ]; then
        echo "nvidia-rs-boot: loaded ${mod} parameter ${param}='${actual}' does not match expected '${expected}'" >&2
        exit 1
    fi
}

if [ -d /sys/module/nvidia ] && [ ! -L /sys/module/nvidia ]; then
    echo "nvidia-rs-boot: stock nvidia module is loaded; use the stock entry or add modprobe.blacklist=nvidia,nvidia_drm,nvidia_modeset,nvidia_uvm to the kernel command line" >&2
    exit 1
fi

if [ ! -d /sys/module/nvidia_rs ]; then
    insmod "$CORE_KO" \
        compat_chardev_major=1 \
        uvm_sysfs_compat=1 \
        pci_target="$NV_RS_PCI_TARGET" \
        runtime_engines=1 \
        "${RELEASE_ARGS[@]}" \
        "${NV_RS_CONFIGURED_DEVFILE_ARGS[@]}"
else
    nv_rs_check_param nvidia_rs compat_chardev_major __BOOL_TRUE__
    nv_rs_check_param nvidia_rs uvm_sysfs_compat __BOOL_TRUE__
    nv_rs_check_param nvidia_rs pci_target "$NV_RS_PCI_TARGET"
    nv_rs_check_param nvidia_rs runtime_engines __BOOL_TRUE__
    for arg in "${RELEASE_ARGS[@]}" "${NV_RS_CONFIGURED_DEVFILE_ARGS[@]}"; do
        nv_rs_check_param nvidia_rs "${arg%%=*}" "${arg#*=}"
    done
fi

if [ "$NV_RS_PCI_TARGET" = "*" ]; then
    BOUND=0
    for dev in /sys/bus/pci/drivers/nvidia_rs/????:*; do
        if [ -e "$dev" ]; then
            BOUND=1
            break
        fi
    done
    if [ "$BOUND" -ne 1 ]; then
        echo "nvidia-rs-boot: nvidia_rs did not bind any NVIDIA PCI device" >&2
        exit 1
    fi
else
    if [ ! -e "/sys/bus/pci/drivers/nvidia_rs/${NV_RS_PCI_TARGET}" ]; then
        echo "${NV_RS_PCI_TARGET}" > /sys/bus/pci/drivers/nvidia_rs/bind 2>/dev/null || true
    fi
    if [ ! -e "/sys/bus/pci/drivers/nvidia_rs/${NV_RS_PCI_TARGET}" ]; then
        echo "nvidia-rs-boot: failed to bind ${NV_RS_PCI_TARGET} to nvidia_rs" >&2
        exit 1
    fi
fi

if command -v udevadm >/dev/null 2>&1; then
    udevadm settle --timeout=10 || true
fi
if [ -e /dev/nvidia-rs-uvm ] && [ ! -e /dev/nvidia-uvm ]; then
    ln -sf nvidia-rs-uvm /dev/nvidia-uvm
fi

if [ "$STAGE" = stage1 ]; then
    insmod "$BRIDGE_KO"
    insmod "$STOCK_MODESET"
    if [ ! -e /dev/nvidia-modeset ] && [ ! -L /dev/nvidia-modeset ]; then
        nv_rs_load_devnode_policy || exit 1
        mknod -m 0000 /dev/nvidia-modeset c 195 254
        nv_rs_apply_devnode_policy /dev/nvidia-modeset || exit 1
    fi
    insmod "$STOCK_DRM" modeset=1
elif [ "$STAGE" = stage2 ]; then
    MODESET_KO="$(nv_rs_required_module nvidia_rs_modeset)" || exit 1
    if [ ! -d /sys/module/nvidia_rs_modeset ]; then
        insmod "$MODESET_KO"
    fi
    if command -v udevadm >/dev/null 2>&1; then
        udevadm settle --timeout=10 || true
    fi
    if [ -e /dev/nvidia-rs-modeset ] && [ ! -e /dev/nvidia-modeset ]; then
        ln -sf nvidia-rs-modeset /dev/nvidia-modeset
    fi
    DRM_KO="$(nv_rs_required_module nvidia_rs_drm)" || exit 1
    if [ ! -d /sys/module/nvidia_rs_drm ]; then
        insmod "$DRM_KO" modeset=1 compat_drm_name=1
    else
        nv_rs_check_param nvidia_rs_drm modeset __BOOL_TRUE__
        nv_rs_check_param nvidia_rs_drm compat_drm_name __BOOL_TRUE__
    fi
fi

if command -v udevadm >/dev/null 2>&1; then
    udevadm trigger --subsystem-match=drm --action=add || true
    udevadm settle --timeout=10 || true
fi
