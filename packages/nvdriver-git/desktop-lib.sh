# Shared helpers for nvdriver's desktop boot integration.
#
# Sourced by nvidia-rs-boot.sh, nvidia-rs-devnode-policy and
# nvdriver-desktop-boot. Keep this file side-effect free.
#
# The device-file policy functions are adapted from upstream
# tools/desktop_release.sh; the stock-module lookup paths are rooted at
# /usr/lib/modules as Arch installs kernel modules there.

nv_rs_module_path() { # nv_rs_module_path DIR NAME
    local dir="$1" name="$2" suffix
    for suffix in .ko.zst .ko.xz .ko.gz .ko; do
        if [ -f "${dir}/${name}${suffix}" ]; then
            printf '%s\n' "${dir}/${name}${suffix}"
            return 0
        fi
    done
    return 1
}

nv_rs_detect_pci_target() {
    local dev vendor class fallback=""
    for dev in /sys/bus/pci/devices/*; do
        [ -r "${dev}/vendor" ] || continue
        [ "$(cat "${dev}/vendor" 2>/dev/null || true)" = "0x10de" ] || continue
        class="$(cat "${dev}/class" 2>/dev/null || true)"
        case "${class}" in
            0x03*)
                printf '%s\n' "${dev##*/}"
                return 0
                ;;
        esac
        if [ -z "${fallback}" ]; then
            fallback="${dev##*/}"
        fi
    done
    if [ -n "${fallback}" ]; then
        printf '%s\n' "${fallback}"
        return 0
    fi
    return 1
}

# --- Stock 580 modules (Stage 1 / stock fallback detection) ----------------

nv_rs_stock_580_dkms_ko() { # nv_rs_stock_580_dkms_ko KVER MODULE [RELEASE]
    local path version
    for path in "/usr/lib/modules/$1/updates/dkms/$2.ko"{,.zst,.xz,.gz}; do
        if [ -f "$path" ]; then
            version="$(modinfo -F version "$path" 2>/dev/null)" || continue
            case "$version" in
                580.*)
                    [ -z "${3:-}" ] || [ "$version" = "$3" ] || continue
                    printf '%s\n' "$path"
                    return 0
                    ;;
            esac
        fi
    done
    return 1
}

nv_rs_stock_580_ko() { # nv_rs_stock_580_ko KVER MODULE
    local dir base path
    for dir in nvidia-580-open nvidia-580srv-open nvidia-580 nvidia-580srv; do
        base="/usr/lib/modules/$1/kernel/${dir}/$2.ko"
        for path in "$base"{,.zst,.xz,.gz}; do
            if [ -f "$path" ]; then
                printf '%s\n' "$path"
                return
            fi
        done
    done
    nv_rs_stock_580_dkms_ko "$1" "$2" && return
    printf '/usr/lib/modules/%s/kernel/nvidia-580-open/%s.ko\n' "$1" "$2"
}

nv_rs_stock_580_pair_ko() { # nv_rs_stock_580_pair_ko KVER MODULE
    local dir base path modeset_ok drm_ok
    for dir in nvidia-580-open nvidia-580srv-open nvidia-580 nvidia-580srv; do
        modeset_ok=0
        drm_ok=0
        for path in "/usr/lib/modules/$1/kernel/${dir}/nvidia-modeset.ko"{,.zst,.xz,.gz}; do
            if [ -f "$path" ]; then modeset_ok=1; break; fi
        done
        for path in "/usr/lib/modules/$1/kernel/${dir}/nvidia-drm.ko"{,.zst,.xz,.gz}; do
            if [ -f "$path" ]; then drm_ok=1; break; fi
        done
        if [ "${modeset_ok}" = 1 ] && [ "${drm_ok}" = 1 ]; then
            base="/usr/lib/modules/$1/kernel/${dir}/$2.ko"
            for path in "$base"{,.zst,.xz,.gz}; do
                if [ -f "$path" ]; then
                    printf '%s\n' "$path"
                    return
                fi
            done
        fi
    done
    local modeset drm version
    for modeset in "/usr/lib/modules/$1/updates/dkms/nvidia-modeset.ko"{,.zst,.xz,.gz}; do
        [ -f "$modeset" ] || continue
        version="$(modinfo -F version "$modeset" 2>/dev/null)" || continue
        [ -n "$version" ] || continue
        drm="$(nv_rs_stock_580_dkms_ko "$1" nvidia-drm "$version")" || continue
        case "$2" in
            nvidia-modeset) printf '%s\n' "$modeset"; return ;;
            nvidia-drm) printf '%s\n' "$drm"; return ;;
        esac
    done
    printf '/usr/lib/modules/%s/kernel/nvidia-580-open/%s.ko\n' "$1" "$2"
}

nv_rs_stock_deps() { # nv_rs_stock_deps PATH
    local deps dep
    case "$1" in
        /*) ;;
        *) echo "error: nv_rs_stock_deps needs the module's absolute path, not '$1'" >&2; return 1 ;;
    esac
    if [ ! -f "$1" ] || ! deps="$(modinfo -F depends "$1" 2>/dev/null)"; then
        echo "error: $1 cannot be read: its dependencies are read from there" >&2
        return 1
    fi
    for dep in ${deps//,/ }; do
        case "${dep//-/_}" in
            nvidia | nvidia_modeset | nvidia_drm | nvidia_uvm) ;;
            *) printf '%s\n' "${dep}" ;;
        esac
    done
}

nv_rs_load_stock_deps() { # nv_rs_load_stock_deps PATH
    local deps dep
    deps="$(nv_rs_stock_deps "$1")" || return 1
    for dep in ${deps}; do
        if ! modprobe "${dep}"; then
            echo "error: modprobe ${dep} (a dependency of $1) failed" >&2
            return 1
        fi
    done
}

nv_rs_check_release() { # nv_rs_check_release KO RELEASE
    local v
    v="$(modinfo -F version "$1" 2>/dev/null)" || v=""
    if [ "${v}" = "$2" ]; then
        return 0
    fi
    echo "error: $1 is version '${v:-<none>}', not $2" >&2
    return 1
}

# --- NVreg device-file policy ---------------------------------------------

nv_rs_is_u32_dec() {
    local v="$1"
    local LC_ALL=C
    [[ "$v" =~ ^[0-9]+$ ]] || return 1
    v="${v#"${v%%[!0]*}"}"
    [ -n "$v" ] || return 0
    [ "${#v}" -lt 10 ] && return 0
    [ "${#v}" -eq 10 ] && [[ ! "$v" > "4294967295" ]]
}

nv_rs_parse_u32_any() {
    local v="$1" body
    local LC_ALL=C
    v="${v#+}"
    [ -n "$v" ] || return 1
    if [[ "$v" =~ ^0[xX] ]]; then
        [[ "$v" =~ ^0[xX][0-9a-fA-F]+$ ]] || return 1
        body="${v:2}"
        body="${body#"${body%%[!0]*}"}"
        if [ -z "$body" ]; then
            printf '0\n'
            return 0
        fi
        [ "${#body}" -le 8 ] || return 1
        printf '%u\n' "$(( 16#$body ))"
        return 0
    fi
    if [[ "$v" =~ ^0. ]]; then
        [[ "$v" =~ ^0[0-7]+$ ]] || return 1
        body="${v#"${v%%[!0]*}"}"
        if [ -z "$body" ]; then
            printf '0\n'
            return 0
        fi
        if [ "${#body}" -lt 11 ] || { [ "${#body}" -eq 11 ] && [[ ! "$body" > "37777777777" ]]; }; then
            printf '%u\n' "$(( 8#$body ))"
            return 0
        fi
        return 1
    fi
    nv_rs_is_u32_dec "$v" || return 1
    printf '%u\n' "$(( 10#$v ))"
}

nv_rs_split_option_tokens() {
    local line="$1"
    local i=0 len=${#line} ch quote="" tok=""
    NV_RS_OPT_TOKENS=()
    while [ "$i" -lt "$len" ]; do
        ch="${line:i:1}"
        if [ -n "$quote" ]; then
            if [ "$ch" = "$quote" ]; then
                quote=""
            else
                tok+="$ch"
            fi
        else
            case "$ch" in
                '"'|"'" ) quote="$ch" ;;
                [[:space:]])
                    if [ -n "$tok" ]; then
                        NV_RS_OPT_TOKENS+=("$tok")
                        tok=""
                    fi
                    ;;
                *) tok+="$ch" ;;
            esac
        fi
        i=$(( i + 1 ))
    done
    [ -z "$quote" ] || return 1
    if [ -n "$tok" ]; then
        NV_RS_OPT_TOKENS+=("$tok")
    fi
}

nv_rs_record_devfile_opt() {
    local k="${1//-/_}" v="$2"
    case "$k" in
        NVreg_DeviceFileUID)  NV_RS_CFG_UID_SET=1;  NV_RS_CFG_UID_RAW="$v" ;;
        NVreg_DeviceFileGID)  NV_RS_CFG_GID_SET=1;  NV_RS_CFG_GID_RAW="$v" ;;
        NVreg_DeviceFileMode) NV_RS_CFG_MODE_SET=1; NV_RS_CFG_MODE_RAW="$v" ;;
    esac
}

nv_rs_parse_modprobe_conf_file() {
    local path="$1" raw="" logical="" trail="" trimmed="" kw="" mod="" rest="" tok="" eof=0
    if [ ! -r "$path" ]; then
        echo "error: cannot read modprobe config ${path}" >&2
        return 1
    fi
    while [ "$eof" -eq 0 ]; do
        if IFS= read -r raw; then
            raw="${raw%$'\r'}"
            trail="${raw##*[!\\]}"
            if [ $(( ${#trail} % 2 )) -eq 1 ]; then
                logical+="${raw%\\}"
                continue
            fi
            logical+="$raw"
        else
            eof=1
            raw="${raw%$'\r'}"
            logical+="$raw"
        fi
        trimmed="${logical#"${logical%%[![:space:]]*}"}"
        logical=""
        case "$trimmed" in
            ""|\#*) continue ;;
        esac
        read -r kw mod rest <<< "$trimmed"
        [ "$kw" = "options" ] || continue
        mod="${mod//-/_}"
        [ "$mod" = "nvidia_rs" ] || continue
        nv_rs_split_option_tokens "$rest" || {
            echo "error: malformed modprobe options line in ${path} for nvidia_rs" >&2
            return 1
        }
        for tok in "${NV_RS_OPT_TOKENS[@]}"; do
            if [[ "$tok" == *=* ]]; then
                nv_rs_record_devfile_opt "${tok%%=*}" "${tok#*=}"
            else
                nv_rs_record_devfile_opt "$tok" ""
            fi
        done
    done < "$path"
}

nv_rs_kernel_params() { # nv_rs_kernel_params CMDLINE
    local LC_ALL=C s="$1" n p=0 i c start quoted inq equals arg cut vs param value has_value sp
    printf -v sp ' \t\n\v\f\r\240'
    NV_RS_KERNEL_PARAM_NAMES=()
    NV_RS_KERNEL_PARAM_VALUES=()
    NV_RS_KERNEL_PARAM_HAS_VALUE=()
    n=${#s}
    while :; do
        while [ "${p}" -lt "${n}" ] && [[ "${sp}" == *"${s:p:1}"* ]]; do p=$((p + 1)); done
        [ "${p}" -lt "${n}" ] || return 0
        quoted=0
        inq=0
        if [ "${s:p:1}" = '"' ]; then
            p=$((p + 1))
            quoted=1
            inq=1
        fi
        start=${p}
        i=0
        equals=0
        while [ $((start + i)) -lt "${n}" ]; do
            c="${s:start+i:1}"
            if [ "${inq}" = 0 ] && [[ "${sp}" == *"${c}"* ]]; then break; fi
            if [ "${equals}" = 0 ] && [ "${c}" = = ]; then equals=${i}; fi
            if [ "${c}" = '"' ]; then inq=$((1 - inq)); fi
            i=$((i + 1))
        done
        arg="${s:start:i}"
        p=$((start + i + 1))
        cut=${i}
        if [ "${equals}" = 0 ]; then
            has_value=0
        else
            has_value=1
            vs=$((equals + 1))
            if [ "${arg:vs:1}" = '"' ]; then
                vs=$((vs + 1))
                if [ "${arg:i-1:1}" = '"' ]; then cut=$((i - 1)); fi
            fi
        fi
        if [ "${quoted}" = 1 ] && [ "${i}" -gt 0 ] && [ "${arg:i-1:1}" = '"' ]; then cut=$((i - 1)); fi
        if [ "${has_value}" = 0 ]; then
            param="${arg:0:cut}"
            [ "${param}" != "--" ] || return 0
            value=""
        else
            param="${arg:0:equals}"
            value=""
            if [ "${cut}" -gt "${vs}" ]; then value="${arg:vs:cut-vs}"; fi
        fi
        NV_RS_KERNEL_PARAM_NAMES+=("${param}")
        NV_RS_KERNEL_PARAM_VALUES+=("${value}")
        NV_RS_KERNEL_PARAM_HAS_VALUE+=("${has_value}")
    done
}

nv_rs_collect_configured_devfile_args() {
    local use_explicit_cmdline=0 explicit_cmdline=""
    if [ "${1:-}" = "--cmdline" ]; then
        use_explicit_cmdline=1
        explicit_cmdline="${2:-}"
    fi
    local cmdline_file="${NV_RS_PROC_CMDLINE:-/proc/cmdline}"
    local -a cfg_paths=() bases=()
    local -A seen=() path_by_base=()
    local p="" f="" base="" parsed=""
    NV_RS_CFG_UID_SET=0
    NV_RS_CFG_GID_SET=0
    NV_RS_CFG_MODE_SET=0
    NV_RS_CFG_UID_RAW=""
    NV_RS_CFG_GID_RAW=""
    NV_RS_CFG_MODE_RAW=""
    NV_RS_CONFIGURED_DEVFILE_ARGS=()

    if [ -n "${NV_RS_MODPROBE_CONFIG_DIR:-}" ]; then
        IFS=: read -r -a cfg_paths <<< "${NV_RS_MODPROBE_CONFIG_DIR}"
    else
        cfg_paths=(/etc/modprobe.d /run/modprobe.d /usr/local/lib/modprobe.d /usr/lib/modprobe.d /lib/modprobe.d)
    fi
    for p in "${cfg_paths[@]}"; do
        if [ -d "$p" ]; then
            for f in "$p"/*.conf; do
                [ -e "$f" ] || [ -L "$f" ] || continue
                [ -d "$f" ] && continue
                base="${f##*/}"
                if [ -z "${seen["$base"]+x}" ]; then
                    seen["$base"]=1
                    if [ -e "$f" ]; then
                        path_by_base["$base"]="$f"
                        bases+=("$base")
                    fi
                fi
            done
        elif [ -e "$p" ] && [ ! -d "$p" ]; then
            nv_rs_parse_modprobe_conf_file "$p" || return 1
        fi
    done
    if [ "${#bases[@]}" -gt 1 ]; then
        local LC_ALL=C i j key
        for (( i = 1; i < ${#bases[@]}; i++ )); do
            key="${bases[i]}"
            j=$(( i - 1 ))
            while [ "$j" -ge 0 ] && [[ "${bases[j]}" > "$key" ]]; do
                bases[j + 1]="${bases[j]}"
                j=$(( j - 1 ))
            done
            bases[j + 1]="$key"
        done
    fi
    for base in "${bases[@]}"; do
        nv_rs_parse_modprobe_conf_file "${path_by_base["$base"]}" || return 1
    done

    local cmdline=""
    if [ "$use_explicit_cmdline" -eq 1 ]; then
        cmdline="$explicit_cmdline"
    elif [ -e "$cmdline_file" ]; then
        if [ ! -r "$cmdline_file" ]; then
            echo "error: cannot read ${cmdline_file} for configured DeviceFile options" >&2
            return 1
        fi
        IFS= read -r cmdline < "$cmdline_file" || true
    fi
    if [ -n "$cmdline" ]; then
        local k param value has_value
        local -a NV_RS_KERNEL_PARAM_NAMES=() NV_RS_KERNEL_PARAM_VALUES=() NV_RS_KERNEL_PARAM_HAS_VALUE=()
        nv_rs_kernel_params "$cmdline"
        for k in "${!NV_RS_KERNEL_PARAM_NAMES[@]}"; do
            param="${NV_RS_KERNEL_PARAM_NAMES[k]}"
            value="${NV_RS_KERNEL_PARAM_VALUES[k]}"
            has_value="${NV_RS_KERNEL_PARAM_HAS_VALUE[k]}"
            case "${param//-/_}" in
                nvidia_rs.NVreg_DeviceFileUID|nvidia_rs.NVreg_DeviceFileGID|nvidia_rs.NVreg_DeviceFileMode)
                    if [ "${has_value}" = 1 ]; then
                        nv_rs_record_devfile_opt "${param#*.}" "${value}"
                    else
                        nv_rs_record_devfile_opt "${param#*.}" ""
                    fi
                    ;;
            esac
        done
    fi

    if [ "$NV_RS_CFG_UID_SET" -eq 1 ]; then
        parsed="$(nv_rs_parse_u32_any "$NV_RS_CFG_UID_RAW")" || {
            echo "error: invalid configured NVreg_DeviceFileUID='${NV_RS_CFG_UID_RAW}'" >&2
            return 1
        }
        if [ "$parsed" -eq 4294967295 ]; then
            echo "error: unsupported sentinel NVreg_DeviceFileUID=4294967295" >&2
            return 1
        fi
        NV_RS_CONFIGURED_DEVFILE_ARGS+=("NVreg_DeviceFileUID=${parsed}")
    fi
    if [ "$NV_RS_CFG_GID_SET" -eq 1 ]; then
        parsed="$(nv_rs_parse_u32_any "$NV_RS_CFG_GID_RAW")" || {
            echo "error: invalid configured NVreg_DeviceFileGID='${NV_RS_CFG_GID_RAW}'" >&2
            return 1
        }
        if [ "$parsed" -eq 4294967295 ]; then
            echo "error: unsupported sentinel NVreg_DeviceFileGID=4294967295" >&2
            return 1
        fi
        NV_RS_CONFIGURED_DEVFILE_ARGS+=("NVreg_DeviceFileGID=${parsed}")
    fi
    if [ "$NV_RS_CFG_MODE_SET" -eq 1 ]; then
        parsed="$(nv_rs_parse_u32_any "$NV_RS_CFG_MODE_RAW")" || {
            echo "error: invalid configured NVreg_DeviceFileMode='${NV_RS_CFG_MODE_RAW}'" >&2
            return 1
        }
        NV_RS_CONFIGURED_DEVFILE_ARGS+=("NVreg_DeviceFileMode=${parsed}")
    fi
    return 0
}

nv_rs_devfile_args_are_defaults() {
    local -n _def_ref="$1"
    local arg
    for arg in "${_def_ref[@]}"; do
        case "$arg" in
            NVreg_DeviceFileUID=0|NVreg_DeviceFileGID=0|NVreg_DeviceFileMode=438) ;;
            *) return 1 ;;
        esac
    done
    return 0
}

nv_rs_ko_has_params() { # nv_rs_ko_has_params KO PARAM...
    local ko="$1" parms="" p
    shift
    parms="$(modinfo -F parm "$ko" 2>/dev/null)" || return 2
    for p in "$@"; do
        printf '%s\n' "$parms" | grep -qE "^${p}(:|$)" || return 1
    done
    return 0
}

nv_rs_filter_devfile_args_for_ko() {
    local ko="$1" arr_name="$2" context="$3"
    local -n _args_ref="$arr_name"
    local -a param_names=()
    local arg rc=0
    [ "${#_args_ref[@]}" -gt 0 ] || return 0
    for arg in "${_args_ref[@]}"; do
        param_names+=("${arg%%=*}")
    done
    nv_rs_ko_has_params "$ko" "${param_names[@]}" || rc=$?
    if [ "$rc" -eq 2 ]; then
        echo "error: cannot inspect module parameters of ${ko} via modinfo" >&2
        return 1
    elif [ "$rc" -ne 0 ]; then
        if nv_rs_devfile_args_are_defaults "$arr_name"; then
            _args_ref=()
            return 0
        fi
        echo "error: ${ko} does not support NVreg_DeviceFile* parameters required for ${context} policy (${_args_ref[*]})" >&2
        return 1
    fi
}

nv_rs_filter_configured_devfile_args() {
    nv_rs_filter_devfile_args_for_ko "$1" NV_RS_CONFIGURED_DEVFILE_ARGS "configured"
}

nv_rs_filter_loaded_devfile_args() {
    local pdir="${NV_RS_MODULE_PARAMS_DIR:-/sys/module/nvidia_rs/parameters}"
    local arg p expected actual missing=0 present=0
    [ "${#NV_RS_CONFIGURED_DEVFILE_ARGS[@]}" -gt 0 ] || return 0
    for arg in "${NV_RS_CONFIGURED_DEVFILE_ARGS[@]}"; do
        p="${arg%%=*}"
        expected="${arg#*=}"
        if [ ! -e "${pdir}/${p}" ]; then
            missing=1
            continue
        fi
        present=1
        if [ ! -r "${pdir}/${p}" ] || ! actual="$(cat "${pdir}/${p}" 2>/dev/null)"; then
            echo "error: cannot read loaded nvidia_rs parameter '${p}' (${pdir}/${p})" >&2
            return 1
        fi
        if [ "$actual" != "$expected" ]; then
            echo "error: loaded nvidia_rs parameter ${p}='${actual}' does not match configured '${expected}'" >&2
            return 1
        fi
    done
    [ "$missing" -eq 0 ] || {
        if [ "$present" -eq 0 ] && nv_rs_devfile_args_are_defaults NV_RS_CONFIGURED_DEVFILE_ARGS; then
            NV_RS_CONFIGURED_DEVFILE_ARGS=()
            return 0
        fi
        echo "error: loaded nvidia_rs does not support NVreg_DeviceFile* parameters required for configured policy (${NV_RS_CONFIGURED_DEVFILE_ARGS[*]})" >&2
        return 1
    }
}

nv_rs_load_devnode_policy_sysfs() {
    local pdir="${NV_RS_MODULE_PARAMS_DIR:-/sys/module/nvidia_rs/parameters}"
    local any=0 p pfile val parsed uid="" gid="" mode_dec=""
    NV_RS_DEVFILE_UID=0
    NV_RS_DEVFILE_GID=0
    NV_RS_DEVFILE_MODE_RAW=384
    NV_RS_DEVFILE_MODE_OCT="0600"
    NV_RS_DEVFILE_POLICY_PRESENT=0
    for p in NVreg_DeviceFileUID NVreg_DeviceFileGID NVreg_DeviceFileMode; do
        if [ -e "${pdir}/${p}" ]; then
            any=1
            break
        fi
    done
    [ "$any" -eq 1 ] || return 0
    for p in NVreg_DeviceFileUID NVreg_DeviceFileGID NVreg_DeviceFileMode; do
        pfile="${pdir}/${p}"
        if [ ! -r "${pfile}" ]; then
            echo "error: cannot read live ${p} from ${pfile}" >&2
            return 1
        fi
        val="$(cat "${pfile}" 2>/dev/null || true)"
        if ! nv_rs_is_u32_dec "${val}"; then
            echo "error: invalid live ${p}='${val}' in ${pfile}" >&2
            return 1
        fi
        parsed="$(( 10#$val ))"
        if { [ "$p" = "NVreg_DeviceFileUID" ] || [ "$p" = "NVreg_DeviceFileGID" ]; } && [ "$parsed" -eq 4294967295 ]; then
            echo "error: unsupported sentinel live ${p}=4294967295 in ${pfile}" >&2
            return 1
        fi
        case "$p" in
            NVreg_DeviceFileUID)  uid="$parsed" ;;
            NVreg_DeviceFileGID)  gid="$parsed" ;;
            NVreg_DeviceFileMode) mode_dec="$parsed" ;;
        esac
    done
    NV_RS_DEVFILE_UID="$uid"
    NV_RS_DEVFILE_GID="$gid"
    NV_RS_DEVFILE_MODE_RAW="$mode_dec"
    NV_RS_DEVFILE_MODE_OCT="$(printf '%04o' "$(( mode_dec & 0666 ))")"
    NV_RS_DEVFILE_POLICY_PRESENT=1
}

nv_rs_udev_devnode_policy() {
    nv_rs_load_devnode_policy_sysfs || return 1
    if [ "${NV_RS_DEVFILE_POLICY_PRESENT:-0}" -ne 1 ] \
        || [ "${NV_RS_DEVFILE_MODE_OCT}" = "0000" ]; then
        return 0
    fi
    printf 'NV_RS_DEVFILE_APPLY=1\n'
    printf 'NV_RS_DEVFILE_UID=%s\n' "${NV_RS_DEVFILE_UID}"
    printf 'NV_RS_DEVFILE_GID=%s\n' "${NV_RS_DEVFILE_GID}"
    printf 'NV_RS_DEVFILE_MODE=%s\n' "${NV_RS_DEVFILE_MODE_OCT}"
}

nv_rs_load_devnode_policy() {
    local params="${NV_RS_PROC_PARAMS:-/proc/driver/nvidia/params}"
    local uid="" gid="" mode_dec="" key val
    NV_RS_DEVFILE_UID=0
    NV_RS_DEVFILE_GID=0
    NV_RS_DEVFILE_MODE_RAW=384
    NV_RS_DEVFILE_MODE_OCT="0600"
    NV_RS_DEVFILE_POLICY_PRESENT=0
    if [ ! -e "$params" ]; then
        if [ -z "${NV_RS_PROC_PARAMS:-}" ] || [ -n "${NV_RS_MODULE_PARAMS_DIR:-}" ]; then
            nv_rs_load_devnode_policy_sysfs || return 1
        fi
        return 0
    fi
    if [ ! -r "$params" ]; then
        echo "error: cannot read ${params} for device-file policy" >&2
        return 1
    fi
    while IFS=: read -r key val; do
        val="${val#"${val%%[![:space:]]*}"}"
        val="${val%"${val##*[![:space:]]}"}"
        case "$key" in
            DeviceFileUID)  uid="$val" ;;
            DeviceFileGID)  gid="$val" ;;
            DeviceFileMode) mode_dec="$val" ;;
        esac
    done < "$params"
    if ! nv_rs_is_u32_dec "$uid" || ! nv_rs_is_u32_dec "$gid" || ! nv_rs_is_u32_dec "$mode_dec" \
        || [ "$(( 10#$uid ))" -eq 4294967295 ] || [ "$(( 10#$gid ))" -eq 4294967295 ]; then
        echo "error: incomplete or invalid DeviceFile policy in ${params}" >&2
        return 1
    fi
    NV_RS_DEVFILE_UID="$(( 10#$uid ))"
    NV_RS_DEVFILE_GID="$(( 10#$gid ))"
    NV_RS_DEVFILE_MODE_RAW="$(( 10#$mode_dec ))"
    NV_RS_DEVFILE_MODE_OCT="$(printf '%04o' "$(( 10#$mode_dec & 0666 ))")"
    NV_RS_DEVFILE_POLICY_PRESENT=1
}

nv_rs_apply_devnode_policy() {
    local dst="$1"
    local target_uid="${NV_RS_DEVFILE_UID:-0}"
    local target_gid="${NV_RS_DEVFILE_GID:-0}"
    local target_mode="${NV_RS_DEVFILE_MODE_OCT:-0600}"
    local policy_present="${NV_RS_DEVFILE_POLICY_PRESENT:-0}"
    [ -c "$dst" ] && [ ! -L "$dst" ] || return 0
    if [ "$policy_present" -eq 0 ] || [ "$target_mode" = "0000" ]; then
        target_uid=0
        target_gid=0
        target_mode="0600"
    fi
    if ! chmod 0000 "$dst" \
        || ! chown --no-dereference "${target_uid}:${target_gid}" "$dst" \
        || ! chmod "$target_mode" "$dst"; then
        rm -f "$dst" 2>/dev/null || true
        return 1
    fi
}
