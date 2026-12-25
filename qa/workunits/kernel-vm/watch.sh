# Checks of a kernel RBD client's watch on its image header, for the tests
# whose guest runs guest/mig-watch.cmd.  Sourced after lib.sh.  The test
# sets: vm (the guest), console (its console file), spec (pool/image), hpool
# and header (the header object and its pool), gid (the guest's client id)
# and size (the image's size in MiB, which resize adds to).

# rbd_rm <spec>: a watch of a client that was killed holds the image for
# up to 30 s
rbd_rm() {
    local t
    rbd info "$1" > /dev/null 2>&1 || return 0
    for t in 1 2 3 4 5 6; do
        rbd rm --no-progress "$1" > /dev/null 2>&1 && return 0
        sleep 10
    done
    return 0
}
resize() {      # <when>
    local t0 t1
    size=$((size + 1))
    t0=$(date +%s.%N)
    timeout 300 rbd resize --no-progress --size ${size}M $spec ||
        { kvt_fail "resize to $size MiB ($1)"; return 0; }
    t1=$(date +%s.%N)
    echo "resize to $size MiB ($1) took $(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.1f", b - a }')s"
    kvt_vm_wait_mark $vm "MW-SIZE $size uptime" 120 ||
        kvt_fail "the guest's kernel did not see the size $size MiB ($1)"
}
notify() {      # <when>
    local out acks
    out=$(python3 "$KVT_HOME/kvt_mig.py" notify $hpool $header 10000 2>&1 | grep '^NOTIFY') || true
    acks=$(echo "$out" | sed -n 's/.* acks=\([^ ]*\).*/\1/p')
    case ",$acks," in
        *",$gid,"*) echo "notify ($1): $out" ;;
        *) kvt_fail "notify ($1): no ack from client.$gid: $out" ;;
    esac
}
check() {       # <when>
    resize "$1"
    notify "$1"
    timeout 120 rbd status $spec | grep -q "client\.$gid " ||
        kvt_fail "rbd status ($1) does not list client.$gid as a watcher"
}
# the kernel's linger request on the header, as the guest saw it last:
# "<osd> <pg> <register_gen> <state>"
linger() {
    grep -ao "MW-LINGER uptime=[0-9.]* osd[0-9]* [0-9a-f.]* $header [0-9]* [^ ]*" "$console" |
        tail -1 | awk '{ print $3, $4, $6, $7 }'
}
