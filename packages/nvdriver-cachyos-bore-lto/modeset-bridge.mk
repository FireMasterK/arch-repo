# Package-local counterpart of upstream's `modeset-bridge` target.
#
# The upstream target ends by running tools/check_modeset_symbol_conformance.py,
# which compares the bridge against host-installed stock nvidia.ko,
# nvidia-modeset.ko and nvidia-drm.ko. Neither a clean Arch build chroot nor a
# DKMS host without nvidia-580xx-dkms has those proprietary modules, so the
# check cannot run there. This target builds the same bridge with the same
# upstream kbuild arguments and leaves the conformance check to hosts that
# have the stock 580 modules installed.
.PHONY: modeset-bridge-package
modeset-bridge-package: modules
	@test -n "$(NV_RS_MODESET_RELEASE)" || { echo "modeset-bridge-package: no single driver profile for target stock ABI $(NV_RS_MODESET_TARGET); set NV_RS_MODESET_RELEASE=<release>"; exit 2; }
	$(MAKE) $(NV_RS_KBUILD_ARGS) M=$(ROOT)/kernel-open/modeset_bridge \
		KBUILD_EXTRA_SYMBOLS=$(ROOT)/kernel-open/Module.symvers \
		NV_RS_MODESET_RELEASE=$(NV_RS_MODESET_RELEASE) modules
