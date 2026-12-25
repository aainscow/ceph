# A watch registered while its pool is full, guest side.
# Prints WF-TRY, maps SPEC with OPTS (the map registers the watch on the
# image's header and waits for it), prints WF-MAPPED rc=<rc> and unmaps.
# Meanwhile, from debugfs osdc and whenever they change: WF-LINGER uptime=<t>
# <osd> <pg> <object> <register_gen> <state> for the client's linger
# requests, and WF-REQ uptime=<t> <osd> <pg> <object> paused|sent <ops> for
# its watch requests in flight.
wf_up() { cut -d' ' -f1 /proc/uptime; }

(
    linger= req=
    while :; do
        l=$(awk -F'\t' '/^LINGER REQUESTS/ { l = 1; next } /^BACKOFFS/ { l = 0 }
                l && NF > 8 { print $2, $4, $8, $(NF-3), $NF }' \
                /sys/kernel/debug/ceph/*/osdc 2>/dev/null)
        if [ -n "$l" ] && [ "$l" != "$linger" ]; then
            echo "$l" | sed "s/^/WF-LINGER uptime=$(wf_up) /"
            linger=$l
        fi
        r=$(awk -F'\t' '/^LINGER REQUESTS/ { exit }
                $NF ~ /^watch/ { print $2, $4, $8, ($10 == "P" ? "paused" : "sent"), $NF }' \
                /sys/kernel/debug/ceph/*/osdc 2>/dev/null)
        if [ -n "$r" ] && [ "$r" != "$req" ]; then
            echo "$r" | sed "s/^/WF-REQ uptime=$(wf_up) /"
            req=$r
        fi
        sleep 0.5
    done
) &
wfmon=$!

echo "WF-TRY uptime=$(wf_up)"
wfrc=0
kc_rbd_map "${SPEC%%/*}" "${SPEC#*/}" "$OPTS" || wfrc=$?
echo "WF-MAPPED rc=$wfrc uptime=$(wf_up)"
sleep 2
kill $wfmon 2>/dev/null
[ $wfrc = 0 ] || return 1
kc_rbd_unmap "$KC_RBD_ID" > /dev/null
