#!/usr/bin/env bash

source "$CEPH_ROOT/qa/standalone/ceph-helpers.sh"
source "$CEPH_ROOT/qa/standalone/mon-stretch/mon-stretch-helpers.sh"

function run() {
    export CEPH_MON_A="127.0.0.1:7560" # git grep '\<7560\>' : use a unique port
    export CEPH_MON_B="127.0.0.1:7561"
    export CEPH_MON_C="127.0.0.1:7562"
    export CEPH_MON="$CEPH_MON_A,$CEPH_MON_B,$CEPH_MON_C"
    if [[ -n "${CEPH_TEST:-}" ]]; then
        run_stretch_tests "$@" "$CEPH_TEST"
    else
        run_stretch_tests "$@"
    fi
}

function TEST_healthy_2zone_ec_write() {
    local dir=$1
    local pool=ec-stretch
    local object=test-object
    local pgid
    local osd
    local evidence_dir="$PWD/out/healthy-write-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-profile plugin=isa k=2 m=1 stripe_unit=4096 \
        || return 1
    ceph osd crush rule create-replicated stretch_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c stretch_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    echo "=== cluster health ==="
    ceph -s
    ceph osd pool ls detail
    ceph osd pool get "$pool" erasure_code_profile
    ceph osd pool get "$pool" size
    ceph osd pool get "$pool" num_zones

    dd if=/dev/urandom of="$dir/test-data" bs=4096 count=2 status=none \
        || return 1
    rados -p "$pool" put "$object" "$dir/test-data" || return 1
    rados -p "$pool" get "$object" "$dir/read-data" || return 1
    cmp "$dir/test-data" "$dir/read-data" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    echo "=== PG $pgid ==="
    ceph pg "$pgid" query
    ceph pg "$pgid" query -f json | jq \
        '.' \
        > "$dir/pg-active-clean.json" || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    echo "=== deep scrub ==="
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    echo "=== object placement ==="
    ceph osd map "$pool" "$object" -f json |
        tee "$dir/osd-map.json"
    ceph osd map "$pool" "$object"

    echo "=== per-zone acting set ==="
    for osd in $(ceph osd map "$pool" "$object" -f json |
        jq -r '.acting[]'); do
        zone=$(ceph osd find "$osd" -f json |
            jq -r '.crush_location.datacenter')
        echo "osd.$osd zone=$zone"
    done

    echo "=== per-shard store evidence ==="
    for osd in $(ceph osd map "$pool" "$object" -f json |
        jq -r '.acting[]'); do
        objectstore_tool "$dir" "$osd" "$object" get-bytes \
            "$dir/shard-osd.$osd" || return 1
        sha256sum "$dir/shard-osd.$osd"
    done

    echo "=== zone-primary trace ==="
    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite' \
        "$dir"/osd.*.log 2>/dev/null \
        > "$evidence_dir/zone-primary-trace.log" || true
    cat "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1
    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/pg-active-clean.json "$dir"/osd-map.json \
        "$dir"/inconsistent-objects.json "$evidence_dir"/
    cp -a "$dir"/test-data "$dir"/read-data "$dir"/shard-osd.* \
        "$evidence_dir"/

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    ceph -s

    echo "PASS: healthy 8 KiB EC 2+1 write/read round trip"
}

function TEST_healthy_2zone_ec_sequential_writes() {
    local dir=$1
    local pool=ec-stretch-sequential
    local object
    local i
    local pgid
    local evidence_dir="$PWD/out/sequential-write-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-sequential-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated sequential_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c sequential_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-sequential-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    echo "=== sequential write cluster health ==="
    ceph -s
    ceph osd pool ls detail

    for i in $(seq 0 3); do
        object="sequential-object-$i"
        dd if=/dev/urandom of="$dir/$object.write" \
            bs=4096 count=2 status=none || return 1
        rados -p "$pool" put "$object" "$dir/$object.write" || return 1
        rados -p "$pool" get "$object" "$dir/$object.read" || return 1
        cmp "$dir/$object.write" "$dir/$object.read" || return 1
        echo "PASS: sequential write $i ($object)"
    done

    object="sequential-same-object"
    for i in $(seq 0 3); do
        dd if=/dev/urandom of="$dir/$object.$i.write" \
            bs=4096 count=2 status=none || return 1
        rados -p "$pool" put "$object" "$dir/$object.$i.write" || return 1
        rados -p "$pool" get "$object" "$dir/$object.$i.read" || return 1
        cmp "$dir/$object.$i.write" "$dir/$object.$i.read" || return 1
        echo "PASS: same-object sequential write $i ($object)"
    done

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    echo "=== sequential PG $pgid ==="
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    echo "=== sequential deep scrub ==="
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    ceph -s

    echo "PASS: 4 writes to different objects and 4 full-stripe writes to 1 object"
}

function TEST_healthy_2zone_ec_full_stripe_overwrite() {
    local dir=$1
    local pool=ec-stretch-overwrite
    local object=overwrite-middle-stripe
    local pgid
    local stripe_width=8192
    local overwrite_offset=$stripe_width
    local evidence_dir="$PWD/out/full-stripe-overwrite-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated overwrite_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c overwrite_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-overwrite-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    echo "=== full-stripe overwrite cluster health ==="
    ceph -s
    ceph osd pool ls detail

    printf '%*s' 8192 '' | tr ' ' A > "$dir/stripe-A"
    printf '%*s' 8192 '' | tr ' ' B > "$dir/stripe-B"
    printf '%*s' 8192 '' | tr ' ' C > "$dir/stripe-C"
    printf '%*s' 8192 '' | tr ' ' D > "$dir/stripe-D"
    cat "$dir/stripe-A" "$dir/stripe-B" "$dir/stripe-C" "$dir/stripe-D" \
        > "$dir/initial-object"

    rados -p "$pool" put "$object" "$dir/initial-object" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    printf '%*s' 8192 '' | tr ' ' X > "$dir/middle-stripe-X"
    rados -p "$pool" put "$object" "$dir/middle-stripe-X" \
        --offset "$overwrite_offset" || return 1

    cat "$dir/stripe-A" "$dir/middle-stripe-X" \
        "$dir/stripe-C" "$dir/stripe-D" \
        > "$dir/expected-object"

    rados -p "$pool" get "$object" "$dir/read-object" || return 1
    cmp "$dir/expected-object" "$dir/read-object" || return 1

    test "$(stat -c %s "$dir/read-object")" = 32768 || return 1

    echo "=== full-stripe overwrite PG $pgid ==="
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    echo "=== full-stripe overwrite deep scrub ==="
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    echo "=== full-stripe overwrite object placement ==="
    ceph osd map "$pool" "$object" -f json |
        tee "$evidence_dir/osd-map.json"

    echo "=== full-stripe overwrite Zone Primary trace ==="
    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/initial-object "$dir"/expected-object \
        "$dir"/read-object "$evidence_dir"/

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    ceph -s

    echo "PASS: 32 KiB object middle 8 KiB full-stripe overwrite"
}

function TEST_healthy_2zone_ec_partial_stripe_overwrite() {
    local dir=$1
    local pool=ec-stretch-partial-overwrite
    local object=partial-overwrite-middle-stripe
    local pgid
    local stripe_width=8192
    local stripe_unit=4096
    local overwrite_offset=$stripe_width
    local evidence_dir="$PWD/out/partial-stripe-overwrite-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-partial-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated partial_overwrite_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c partial_overwrite_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-partial-overwrite-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    echo "=== partial-stripe overwrite cluster health ==="
    ceph -s
    ceph osd pool ls detail

    printf '%*s' "$stripe_unit" '' | tr ' ' A > "$dir/chunk-A"
    printf '%*s' "$stripe_unit" '' | tr ' ' B > "$dir/chunk-B"
    printf '%*s' "$stripe_unit" '' | tr ' ' C > "$dir/chunk-C"
    printf '%*s' "$stripe_unit" '' | tr ' ' D > "$dir/chunk-D"
    printf '%*s' "$stripe_unit" '' | tr ' ' E > "$dir/chunk-E"
    printf '%*s' "$stripe_unit" '' | tr ' ' F > "$dir/chunk-F"
    printf '%*s' "$stripe_unit" '' | tr ' ' G > "$dir/chunk-G"
    printf '%*s' "$stripe_unit" '' | tr ' ' H > "$dir/chunk-H"
    cat "$dir/chunk-A" "$dir/chunk-B" \
        "$dir/chunk-C" "$dir/chunk-D" \
        "$dir/chunk-E" "$dir/chunk-F" \
        "$dir/chunk-G" "$dir/chunk-H" \
        > "$dir/initial-object"

    rados -p "$pool" put "$object" "$dir/initial-object" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    printf '%*s' "$stripe_unit" '' | tr ' ' X > "$dir/partial-X"
    rados -p "$pool" put "$object" "$dir/partial-X" \
        --offset "$overwrite_offset" || return 1

    cat "$dir/chunk-A" "$dir/chunk-B" \
        "$dir/partial-X" "$dir/chunk-D" \
        "$dir/chunk-E" "$dir/chunk-F" \
        "$dir/chunk-G" "$dir/chunk-H" \
        > "$dir/expected-object"

    rados -p "$pool" get "$object" "$dir/read-object" || return 1
    cmp "$dir/expected-object" "$dir/read-object" || return 1

    test "$(stat -c %s "$dir/read-object")" = 32768 || return 1

    echo "=== partial-stripe overwrite PG $pgid ==="
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    echo "=== partial-stripe overwrite deep scrub ==="
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    echo "=== partial-stripe overwrite object placement ==="
    ceph osd map "$pool" "$object" -f json |
        tee "$evidence_dir/osd-map.json"

    echo "=== partial-stripe overwrite Zone Primary trace ==="
    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpRead' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/initial-object "$dir"/expected-object \
        "$dir"/read-object "$evidence_dir"/

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    ceph -s

    echo "PASS: 32 KiB object 4 KiB middle partial-stripe overwrite"
}

function three_zone_cluster() {
    local dir=$1
    local osd

    run_mon "$dir" a --public-addr "$CEPH_MON_A" || return 1
    run_mon "$dir" b --public-addr "$CEPH_MON_B" || return 1
    run_mon "$dir" c --public-addr "$CEPH_MON_C" || return 1
    wait_for_quorum 300 3 || return 1
    run_mgr "$dir" x || return 1

    for osd in $(seq 0 8); do
        run_osd "$dir" "$osd" || return 1
    done

    ceph mon set_location a datacenter=dc1 || return 1
    ceph mon set_location b datacenter=dc2 || return 1
    ceph mon set_location c datacenter=dc3 || return 1

    for dc in dc1 dc2 dc3; do
        ceph osd crush add-bucket "$dc" datacenter || return 1
        ceph osd crush move "$dc" root=default || return 1
    done

    for osd in $(seq 0 8); do
        host=host$osd
        dc=dc$((osd / 3 + 1))
        ceph osd crush add-bucket "$host" host || return 1
        ceph osd crush move "$host" datacenter="$dc" || return 1
        ceph osd crush set osd.$osd 1.0 host="$host" || return 1
    done
    ceph config set osd osd_crush_update_on_start false || return 1
}

function TEST_healthy_3zone_ec_write() {
    local dir=$1
    local pool=ec-three-zone
    local object=three-zone-object
    local pgid
    local evidence_dir="$PWD/out/three-zone-write-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-rule \
        ec-three-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-profile \
        ec-three-rule --num_zones 3 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    dd if=/dev/urandom of="$dir/test-data" bs=4096 count=2 status=none \
        || return 1
    rados -p "$pool" put "$object" "$dir/test-data" || return 1
    rados -p "$pool" get "$object" "$dir/read-data" || return 1
    cmp "$dir/test-data" "$dir/read-data" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    ceph osd map "$pool" "$object" -f json |
        tee "$evidence_dir/osd-map.json"

    grep -R -E -n \
        'handle_zone_replicate|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/test-data "$dir"/read-data \
        "$evidence_dir"/

    echo "PASS: healthy 8 KiB EC 2+1 three-zone write/read round trip"
}

function TEST_healthy_3zone_ec_full_stripe_overwrite() {
    local dir=$1
    local pool=ec-three-zone-full-overwrite
    local object=three-zone-full-overwrite
    local pgid
    local stripe_width=8192
    local overwrite_offset=$stripe_width
    local evidence_dir="$PWD/out/three-zone-full-stripe-overwrite-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-full-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-full-overwrite-rule \
        ec-three-full-overwrite-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-full-overwrite-profile \
        ec-three-full-overwrite-rule --num_zones 3 --pg_num 1 --pgp_num 1 \
        || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' 8192 '' | tr ' ' A > "$dir/stripe-A"
    printf '%*s' 8192 '' | tr ' ' B > "$dir/stripe-B"
    printf '%*s' 8192 '' | tr ' ' C > "$dir/stripe-C"
    printf '%*s' 8192 '' | tr ' ' D > "$dir/stripe-D"
    cat "$dir/stripe-A" "$dir/stripe-B" "$dir/stripe-C" "$dir/stripe-D" \
        > "$dir/initial-object"
    rados -p "$pool" put "$object" "$dir/initial-object" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    printf '%*s' 8192 '' | tr ' ' X > "$dir/middle-stripe-X"
    rados -p "$pool" put "$object" "$dir/middle-stripe-X" \
        --offset "$overwrite_offset" || return 1

    cat "$dir/stripe-A" "$dir/middle-stripe-X" \
        "$dir/stripe-C" "$dir/stripe-D" \
        > "$dir/expected-object"
    rados -p "$pool" get "$object" "$dir/read-object" || return 1
    cmp "$dir/expected-object" "$dir/read-object" || return 1
    test "$(stat -c %s "$dir/read-object")" = 32768 || return 1

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    ceph osd map "$pool" "$object" -f json |
        tee "$evidence_dir/osd-map.json"
    grep -R -E -n \
        'handle_zone_replicate|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/initial-object "$dir"/expected-object \
        "$dir"/read-object "$evidence_dir"/

    echo "PASS: 3-zone 32 KiB object middle 8 KiB full-stripe overwrite"
}

function TEST_healthy_3zone_ec_partial_stripe_overwrite() {
    local dir=$1
    local pool=ec-three-zone-partial-overwrite
    local object=three-zone-partial-overwrite
    local pgid
    local stripe_width=8192
    local stripe_unit=4096
    local overwrite_offset=$stripe_width
    local evidence_dir="$PWD/out/three-zone-partial-stripe-overwrite-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-partial-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-partial-overwrite-rule \
        ec-three-partial-overwrite-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-partial-overwrite-profile \
        ec-three-partial-overwrite-rule --num_zones 3 --pg_num 1 --pgp_num 1 \
        || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' "$stripe_unit" '' | tr ' ' A > "$dir/chunk-A"
    printf '%*s' "$stripe_unit" '' | tr ' ' B > "$dir/chunk-B"
    printf '%*s' "$stripe_unit" '' | tr ' ' C > "$dir/chunk-C"
    printf '%*s' "$stripe_unit" '' | tr ' ' D > "$dir/chunk-D"
    printf '%*s' "$stripe_unit" '' | tr ' ' E > "$dir/chunk-E"
    printf '%*s' "$stripe_unit" '' | tr ' ' F > "$dir/chunk-F"
    printf '%*s' "$stripe_unit" '' | tr ' ' G > "$dir/chunk-G"
    printf '%*s' "$stripe_unit" '' | tr ' ' H > "$dir/chunk-H"
    cat "$dir/chunk-A" "$dir/chunk-B" \
        "$dir/chunk-C" "$dir/chunk-D" \
        "$dir/chunk-E" "$dir/chunk-F" \
        "$dir/chunk-G" "$dir/chunk-H" \
        > "$dir/initial-object"
    rados -p "$pool" put "$object" "$dir/initial-object" || return 1

    pgid=$(get_pg "$pool" "$object")
    test -n "$pgid" || return 1

    printf '%*s' "$stripe_unit" '' | tr ' ' X > "$dir/partial-X"
    rados -p "$pool" put "$object" "$dir/partial-X" \
        --offset "$overwrite_offset" || return 1
    cat "$dir/chunk-A" "$dir/chunk-B" \
        "$dir/partial-X" "$dir/chunk-D" \
        "$dir/chunk-E" "$dir/chunk-F" \
        "$dir/chunk-G" "$dir/chunk-H" \
        > "$dir/expected-object"

    rados -p "$pool" get "$object" "$dir/read-object" || return 1
    cmp "$dir/expected-object" "$dir/read-object" || return 1
    test "$(stat -c %s "$dir/read-object")" = 32768 || return 1

    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" |
        jq '.inconsistents | length')" = 0 || return 1

    ceph osd map "$pool" "$object" -f json |
        tee "$evidence_dir/osd-map.json"
    grep -R -E -n \
        'handle_zone_replicate|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpRead|MOSDECSubOpWriteReply|MOSDECSubOpReadReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/initial-object "$dir"/expected-object \
        "$dir"/read-object "$evidence_dir"/

    echo "PASS: 3-zone 32 KiB object 4 KiB middle partial-stripe overwrite"
}

function TEST_healthy_3zone_ec_rados_bench() {
    local dir=$1
    local pool=ec-three-zone-bench
    local evidence_dir="$PWD/out/three-zone-rados-bench-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-bench-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-bench-rule \
        ec-three-bench-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-bench-profile \
        ec-three-bench-rule --num_zones 3 --pg_num 1 --pgp_num 1 \
        || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    timeout 90 rados -p "$pool" bench 30 write \
        -b 4096 -t 16 --no-cleanup \
        --run-name r2-3zone |
        tee "$evidence_dir/rados-bench.log" || return 1

    wait_for_clean || return 1
    ceph -s | tee "$evidence_dir/ceph-status.txt"

    grep -R -E -n \
        'MOSDECZoneReplicate|handle_zone_replicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/

    echo "PASS: 3-zone 30-second 4 KiB rados bench"
}

main mon-stretch-ec-healthy-write "$@"
