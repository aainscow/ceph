# Helpers for the command files that run in the guest.
#
# From /kvt/env: KVT_MON_V1 and KVT_MON_V2 (comma separated mon addresses),
# KVT_NAME (cephx user without "client."), KVT_SECRET, KVT_FSID, and any
# VAR=value the host passed to kvt_vm_start.

# The monitors for a set of options: msgr2 unless they say ms_mode=legacy.
kc_mon() {
    case ",$1," in
        *,ms_mode=legacy,*) echo "$KVT_MON_V1" ;;
        *) echo "$KVT_MON_V2" ;;
    esac
}

kc_opts() {
    _o="name=$KVT_NAME,secret=$KVT_SECRET"
    case ",$1," in
        *,ms_mode=*) ;;
        *) _o="$_o,ms_mode=${KVT_MS_MODE:-prefer-crc}" ;;
    esac
    [ -n "$1" ] && _o="$_o,$1"
    echo "$_o"
}

# kc_mount [opts] [path]: mount CephFS at /mnt.
kc_mount() {
    mount -i -t ceph "$(kc_mon "$1"):${2:-/}" /mnt -o "$(kc_opts "$1")"
    _rc=$?
    echo "kc_mount: rc=$_rc"
    return $_rc
}

# kc_rbd_map <pool> <image> [opts]: sets KC_RBD_ID and KC_RBD_DEV.
kc_rbd_map() {
    _add=/sys/bus/rbd/add_single_major
    [ -e $_add ] || _add=/sys/bus/rbd/add
    _before=$(ls /sys/bus/rbd/devices 2>/dev/null)
    echo "$(kc_mon "$3") $(kc_opts "$3") $1 $2 -" > $_add
    _rc=$?
    KC_RBD_ID= KC_RBD_DEV=
    if [ $_rc = 0 ]; then
        for _d in $(ls /sys/bus/rbd/devices); do
            case " $(echo $_before) " in *" $_d "*) continue ;; esac
            KC_RBD_ID=$_d KC_RBD_DEV=/dev/rbd$_d
        done
    fi
    echo "kc_rbd_map: rc=$_rc dev=$KC_RBD_DEV"
    return $_rc
}

# kc_rbd_unmap <id>
kc_rbd_unmap() {
    _rm=/sys/bus/rbd/remove_single_major
    [ -e $_rm ] || _rm=/sys/bus/rbd/remove
    echo "$1" > $_rm
    _rc=$?
    echo "kc_rbd_unmap: rc=$_rc"
    return $_rc
}

# kc_mark <text>: a console line the host can wait for (kvt_vm_wait_mark).
kc_mark() {
    echo "KVT-MARK $*"
}

# kc_wait_host [seconds]: the next line the host sent (kvt_vm_send), on
# stdout.  Fails after the timeout (default 600).
kc_wait_host() {
    read -r -u 9 -t "${1:-600}" _line || return 1
    echo "$_line"
}

# kc_osdc: the client's requests in flight (debugfs).
kc_osdc() {
    cat /sys/kernel/debug/ceph/*/osdc
}

# kc_dmesg [regex]: ceph, libceph and rbd lines of the kernel log.
kc_dmesg() {
    dmesg | grep -iE "${1:-ceph|rbd}"
}
