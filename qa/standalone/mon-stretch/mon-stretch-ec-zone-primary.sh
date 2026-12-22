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

function capture_cross_zone_write_perf() {
    local dir=$1
    local label=$2
    local osd

    for osd in $(ceph osd ls -f json | jq -r '.[]'); do
        CEPH_ARGS='' ceph --admin-daemon "$(get_asok_path "osd.$osd")" \
            perf dump > "$dir/osd.$osd.$label.perf.json" || return 1
    done

    jq -s '
        [.[]?.osd] |
        {
            cross_zone_write_ops:
                ([.[]?.cross_zone_write_ops // 0] | add),
            cross_zone_write_bytes:
                ([.[]?.cross_zone_write_bytes // 0] | add),
            cross_zone_write_latency_count:
                ([.[]?.cross_zone_write_latency |
                    if type == "object"
                    then (.avgcount // .count // 0)
                    else 0
                    end] | add)
        }' "$dir"/osd.*."$label".perf.json
}

function TEST_healthy_2zone_ec_idle_roll_forward() {
    local dir=$1
    local pool=ec-stretch-roll-forward
    local object=idle-roll-forward
    local pgid primary primary_zone remote_zone zone_primary= osd zone version
    local all_advanced attempt
    local -a remote_osds=()

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1
    ceph osd set noscrub || return 1
    ceph osd set nodeep-scrub || return 1
    ceph osd erasure-code-profile set ec-roll-forward-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated roll_forward_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c roll_forward_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1
    ceph osd pool create "$pool" erasure ec-roll-forward-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    pgid=$(get_pg "$pool" "$object") || return 1
    ceph osd map "$pool" "$object" -f json > "$dir/placement.json" || return 1
    primary=$(jq -er '.acting_primary' "$dir/placement.json") || return 1
    primary_zone=$(ceph osd find "$primary" -f json |
        jq -er '.crush_location.datacenter') || return 1
    case "$primary_zone" in
        dc1) remote_zone=dc2 ;;
        dc2) remote_zone=dc1 ;;
        *) echo "unexpected primary zone: $primary_zone" >&2; return 1 ;;
    esac
    for osd in $(jq -r '.acting[]' "$dir/placement.json"); do
        zone=$(ceph osd find "$osd" -f json |
            jq -er '.crush_location.datacenter') || return 1
        if [ "$zone" = "$remote_zone" ]; then
            remote_osds+=("$osd")
            [ -n "$zone_primary" ] || zone_primary=$osd
        fi
    done
    [ "${#remote_osds[@]}" -eq 3 ] && [ -n "$zone_primary" ] || return 1

    dd if=/dev/urandom of="$dir/write-data" bs=8192 count=1 status=none \
        || return 1
    rados -p "$pool" put "$object" "$dir/write-data" || return 1
    ceph pg "$pgid" query -f json > "$dir/pg-after-write.json" || return 1
    version=$(jq -er '.info | select(.last_user_version == 1) | .last_update |
        select(. != "0\u00270")' "$dir/pg-after-write.json") || return 1

    for attempt in $(seq 1 30); do
        all_advanced=true
        for osd in "${remote_osds[@]}"; do
            CEPH_ARGS='' ceph --admin-daemon "$(get_asok_path "osd.$osd")" \
                log flush >/dev/null || return 1
            # The PG prefix omits pct when it equals last_update.
            if ! grep -F "pg[$pgid" "$dir/osd.$osd.log" |
                grep -F " v $version " | grep -F " crt=$version " |
                grep -F ' active' | grep -v ' pct=' |
                grep -Fq 'handle_sub_write queue_transactions='; then
                all_advanced=false
            fi
        done
        [ "$all_advanced" = true ] && break
        sleep 1
    done
    if [ "$all_advanced" != true ]; then
        echo "remote shards did not advance pg_committed_to to $version" >&2
        return 1
    fi
    grep -F 'MOSDECZoneReplicate' "$dir/osd.$zone_primary.log" |
        grep -F "at_version=0'0" |
        grep -F "pg_committed_to=$version" || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1
    echo "PASS: osd.$zone_primary and remote shards advanced PCT to $version"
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

    capture_cross_zone_write_perf "$dir" before > "$dir/cross-zone-before.json" \
        || return 1
    dd if=/dev/urandom of="$dir/test-data" bs=4096 count=2 status=none \
        || return 1
    rados -p "$pool" put "$object" "$dir/test-data" || return 1
    capture_cross_zone_write_perf "$dir" after > "$dir/cross-zone-after.json" \
        || return 1
    jq -n \
        --slurpfile before "$dir/cross-zone-before.json" \
        --slurpfile after "$dir/cross-zone-after.json" \
        '{
            before: $before[0],
            after: $after[0],
            delta: {
                cross_zone_write_ops:
                    ($after[0].cross_zone_write_ops -
                     $before[0].cross_zone_write_ops),
                cross_zone_write_bytes:
                    ($after[0].cross_zone_write_bytes -
                     $before[0].cross_zone_write_bytes),
                cross_zone_write_latency_count:
                    ($after[0].cross_zone_write_latency_count -
                     $before[0].cross_zone_write_latency_count)
            }
        }' | tee "$evidence_dir/cross-zone-counter-delta.json"
    test "$(jq '.delta.cross_zone_write_ops > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
    test "$(jq '.delta.cross_zone_write_bytes > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
    test "$(jq '.delta.cross_zone_write_latency_count > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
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

function TEST_healthy_2zone_ec_rados_model() {
    local dir=$1
    local pool=ec-stretch-rados-model
    local pgid
    local evidence_dir="$PWD/out/two-zone-rados-model-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-rados-model-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated rados_model_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c rados_model_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-rados-model-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    timeout 300 ceph_test_rados \
        --pool "$pool" \
        --objects 32 \
        --max-ops 200 \
        --max-in-flight 1 \
        --size 1048576 \
        --min-stride-size 4096 \
        --max-stride-size 8192 \
        --no-omap \
        --timestamps \
        --op write 100 \
        --op read 100 |
        tee "$evidence_dir/ceph-test-rados.log" || return 1

    wait_for_clean || return 1
    ceph -s | tee "$evidence_dir/ceph-status.txt"

    pgid=$(ceph pg ls-by-pool "$pool" -f json |
        jq -r '.pg_stats[0].pgid') || return 1
    test -n "$pgid" || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" --format=json |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpRead' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/

    echo "PASS: 2-zone 200-op ceph_test_rados EC overwrite workload"
}

function concurrent_rados_writes() {
    local pool=$1
    local oid1=$2
    local offset1=$3
    local file1=$4
    local oid2=$5
    local offset2=$6
    local file2=$7
    local log=$8

    python3 "$CEPH_ROOT/qa/standalone/mon-stretch/concurrent-rados-writes.py" \
        --pool "$pool" \
        --oid1 "$oid1" --offset1 "$offset1" --file1 "$file1" \
        --oid2 "$oid2" --offset2 "$offset2" --file2 "$file2" \
        --log "$log"
}

function TEST_healthy_2zone_ec_concurrent_partial_overwrites() {
    local dir=$1
    local pool=ec-stretch-concurrent-overwrite
    local pgid
    local stripe_unit=4096
    local evidence_dir="$PWD/out/two-zone-concurrent-overwrite-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-concurrent-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated concurrent_overwrite_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c concurrent_overwrite_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-concurrent-overwrite-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' 32768 '' | tr ' ' A > "$dir/concurrent-initial"
    printf '%*s' "$stripe_unit" '' | tr ' ' X > "$dir/concurrent-X"
    printf '%*s' "$stripe_unit" '' | tr ' ' Y > "$dir/concurrent-Y"

    echo "=== Scenario A: different objects ==="
    concurrent_rados_writes "$pool" \
        concurrent-object-A 0 "$dir/concurrent-X" \
        concurrent-object-B 0 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get concurrent-object-A "$dir/concurrent-object-A.read" ||
        return 1
    rados -p "$pool" get concurrent-object-B "$dir/concurrent-object-B.read" ||
        return 1
    cmp "$dir/concurrent-X" "$dir/concurrent-object-A.read" || return 1
    cmp "$dir/concurrent-Y" "$dir/concurrent-object-B.read" || return 1

    echo "=== Scenario B: same object, different stripes ==="
    rados -p "$pool" put concurrent-same-object-different \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-same-object-different 0 "$dir/concurrent-X" \
        concurrent-same-object-different 16384 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    cat "$dir/concurrent-X" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=4096 count=12288 status=none) \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=20480 count=12288 status=none) \
        > "$dir/concurrent-different.expected"
    rados -p "$pool" get concurrent-same-object-different \
        "$dir/concurrent-different.read" || return 1
    cmp "$dir/concurrent-different.expected" \
        "$dir/concurrent-different.read" || return 1

    echo "=== Scenario C: same stripe, non-overlapping writes ==="
    rados -p "$pool" put concurrent-same-stripe \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-same-stripe 8192 "$dir/concurrent-X" \
        concurrent-same-stripe 12288 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        "$dir/concurrent-X" \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=16384 count=16384 status=none) \
        > "$dir/concurrent-same-stripe.expected"
    rados -p "$pool" get concurrent-same-stripe \
        "$dir/concurrent-same-stripe.read" || return 1
    cmp "$dir/concurrent-same-stripe.expected" \
        "$dir/concurrent-same-stripe.read" || return 1

    echo "=== Scenario D: same stripe, overlapping writes ==="
    rados -p "$pool" put concurrent-overlap \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-overlap 8192 "$dir/concurrent-X" \
        concurrent-overlap 10240 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get concurrent-overlap \
        "$dir/concurrent-overlap.read" || return 1

    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        <(dd if="$dir/concurrent-X" bs=1 count=2048 status=none) \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=14336 count=18432 status=none) \
        > "$dir/concurrent-overlap.X-first.expected"
    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        "$dir/concurrent-X" \
        <(dd if="$dir/concurrent-Y" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/concurrent-initial" bs=1 skip=14336 count=18432 status=none) \
        > "$dir/concurrent-overlap.Y-first.expected"

    if cmp -s "$dir/concurrent-overlap.X-first.expected" \
        "$dir/concurrent-overlap.read"; then
        echo "PASS: overlap serialized X then Y"
    elif cmp -s "$dir/concurrent-overlap.Y-first.expected" \
        "$dir/concurrent-overlap.read"; then
        echo "PASS: overlap serialized Y then X"
    else
        return 1
    fi

    pgid=$(get_pg "$pool" concurrent-same-stripe)
    test -n "$pgid" || return 1
    wait_for_clean || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" --format=json |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpRead' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/concurrent-*.read "$dir"/concurrent-*.expected \
        "$evidence_dir"/ 2>/dev/null || true

    echo "PASS: 2-zone concurrent partial-overwrite scenarios A-D"
}

function TEST_healthy_2zone_ec_unaligned_cross_stripe_overwrites() {
    local dir=$1
    local pool=ec-stretch-cross-stripe
    local pgid
    local stripe_unit=4096
    local stripe_width=8192
    local evidence_dir="$PWD/out/two-zone-cross-stripe-evidence"
    mkdir -p "$evidence_dir"

    two_zone_cluster "$dir" 3 || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-cross-stripe-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-replicated cross_stripe_replicated_rule \
        default datacenter || return 1
    ceph mon enable_stretch_mode c cross_stripe_replicated_rule datacenter \
        || return 1
    wait_for_stretch_state 0 0 || return 1

    ceph osd pool create "$pool" erasure ec-cross-stripe-profile \
        --num_zones 2 --pg_num 1 --pgp_num 1 || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' 32768 '' | tr ' ' A > "$dir/cross-stripe-initial"
    printf '%*s' 4096 '' | tr ' ' X > "$dir/cross-stripe-X"
    printf '%*s' 4096 '' | tr ' ' Y > "$dir/cross-stripe-Y"

    echo "=== Unaligned single cross-stripe write ==="
    rados -p "$pool" put cross-stripe-single \
        "$dir/cross-stripe-initial" || return 1
    rados -p "$pool" put cross-stripe-single \
        "$dir/cross-stripe-X" --offset 6144 || return 1

    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=10240 count=22528 status=none) \
        > "$dir/cross-stripe-single.expected"
    rados -p "$pool" get cross-stripe-single \
        "$dir/cross-stripe-single.read" || return 1
    cmp "$dir/cross-stripe-single.expected" \
        "$dir/cross-stripe-single.read" || return 1

    echo "=== Concurrent unaligned cross-stripe writes ==="
    rados -p "$pool" put cross-stripe-concurrent \
        "$dir/cross-stripe-initial" || return 1
    concurrent_rados_writes "$pool" \
        cross-stripe-concurrent 6144 "$dir/cross-stripe-X" \
        cross-stripe-concurrent 8192 "$dir/cross-stripe-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get cross-stripe-concurrent \
        "$dir/cross-stripe-concurrent.read" || return 1

    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 count=2048 status=none) \
        "$dir/cross-stripe-Y" \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=12288 count=20480 status=none) \
        > "$dir/cross-stripe-X-first.expected"
    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        "$dir/cross-stripe-X" \
        <(dd if="$dir/cross-stripe-Y" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=12288 count=20480 status=none) \
        > "$dir/cross-stripe-Y-first.expected"

    if cmp -s "$dir/cross-stripe-X-first.expected" \
        "$dir/cross-stripe-concurrent.read"; then
        echo "PASS: cross-stripe overlap serialized X then Y"
    elif cmp -s "$dir/cross-stripe-Y-first.expected" \
        "$dir/cross-stripe-concurrent.read"; then
        echo "PASS: cross-stripe overlap serialized Y then X"
    else
        return 1
    fi

    pgid=$(get_pg "$pool" cross-stripe-concurrent)
    test -n "$pgid" || return 1
    wait_for_clean || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" --format=json |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply|MOSDECSubOpRead|MOSDECSubOpReadReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/cross-stripe-*.read "$dir"/cross-stripe-*.expected \
        "$evidence_dir"/ 2>/dev/null || true

    echo "PASS: 2-zone unaligned cross-stripe overwrite scenarios"
}

function TEST_healthy_3zone_ec_concurrent_partial_overwrites() {
    local dir=$1
    local pool=ec-three-zone-concurrent-overwrite
    local pgid
    local stripe_unit=4096
    local evidence_dir="$PWD/out/three-zone-concurrent-overwrite-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-concurrent-overwrite-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-concurrent-overwrite-rule \
        ec-three-concurrent-overwrite-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-concurrent-overwrite-profile \
        ec-three-concurrent-overwrite-rule --num_zones 3 --pg_num 1 --pgp_num 1 \
        || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' 32768 '' | tr ' ' A > "$dir/concurrent-initial"
    printf '%*s' "$stripe_unit" '' | tr ' ' X > "$dir/concurrent-X"
    printf '%*s' "$stripe_unit" '' | tr ' ' Y > "$dir/concurrent-Y"

    echo "=== Scenario A: different objects ==="
    concurrent_rados_writes "$pool" \
        concurrent-object-A 0 "$dir/concurrent-X" \
        concurrent-object-B 0 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get concurrent-object-A "$dir/concurrent-object-A.read" ||
        return 1
    rados -p "$pool" get concurrent-object-B "$dir/concurrent-object-B.read" ||
        return 1
    cmp "$dir/concurrent-X" "$dir/concurrent-object-A.read" || return 1
    cmp "$dir/concurrent-Y" "$dir/concurrent-object-B.read" || return 1

    echo "=== Scenario B: same object, different stripes ==="
    rados -p "$pool" put concurrent-same-object-different \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-same-object-different 0 "$dir/concurrent-X" \
        concurrent-same-object-different 16384 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    cat "$dir/concurrent-X" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=4096 count=12288 status=none) \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=20480 count=12288 status=none) \
        > "$dir/concurrent-different.expected"
    rados -p "$pool" get concurrent-same-object-different \
        "$dir/concurrent-different.read" || return 1
    cmp "$dir/concurrent-different.expected" \
        "$dir/concurrent-different.read" || return 1

    echo "=== Scenario C: same stripe, non-overlapping writes ==="
    rados -p "$pool" put concurrent-same-stripe \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-same-stripe 8192 "$dir/concurrent-X" \
        concurrent-same-stripe 12288 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        "$dir/concurrent-X" \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=16384 count=16384 status=none) \
        > "$dir/concurrent-same-stripe.expected"
    rados -p "$pool" get concurrent-same-stripe \
        "$dir/concurrent-same-stripe.read" || return 1
    cmp "$dir/concurrent-same-stripe.expected" \
        "$dir/concurrent-same-stripe.read" || return 1

    echo "=== Scenario D: same stripe, overlapping writes ==="
    rados -p "$pool" put concurrent-overlap \
        "$dir/concurrent-initial" || return 1
    concurrent_rados_writes "$pool" \
        concurrent-overlap 8192 "$dir/concurrent-X" \
        concurrent-overlap 10240 "$dir/concurrent-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get concurrent-overlap \
        "$dir/concurrent-overlap.read" || return 1

    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        <(dd if="$dir/concurrent-X" bs=1 count=2048 status=none) \
        "$dir/concurrent-Y" \
        <(dd if="$dir/concurrent-initial" bs=1 skip=14336 count=18432 status=none) \
        > "$dir/concurrent-overlap.X-first.expected"
    cat \
        <(dd if="$dir/concurrent-initial" bs=1 count=8192 status=none) \
        "$dir/concurrent-X" \
        <(dd if="$dir/concurrent-Y" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/concurrent-initial" bs=1 skip=14336 count=18432 status=none) \
        > "$dir/concurrent-overlap.Y-first.expected"

    if cmp -s "$dir/concurrent-overlap.X-first.expected" \
        "$dir/concurrent-overlap.read"; then
        echo "PASS: overlap serialized X then Y"
    elif cmp -s "$dir/concurrent-overlap.Y-first.expected" \
        "$dir/concurrent-overlap.read"; then
        echo "PASS: overlap serialized Y then X"
    else
        return 1
    fi

    pgid=$(get_pg "$pool" concurrent-same-stripe)
    test -n "$pgid" || return 1
    wait_for_clean || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" --format=json |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply|MOSDECSubOpRead|MOSDECSubOpReadReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/concurrent-*.read "$dir"/concurrent-*.expected \
        "$evidence_dir"/ 2>/dev/null || true

    echo "PASS: 3-zone concurrent partial-overwrite scenarios A-D"
}

function TEST_healthy_3zone_ec_unaligned_cross_stripe_overwrites() {
    local dir=$1
    local pool=ec-three-zone-cross-stripe
    local pgid
    local stripe_unit=4096
    local evidence_dir="$PWD/out/three-zone-cross-stripe-evidence"
    mkdir -p "$evidence_dir"

    three_zone_cluster "$dir" || return 1
    ceph tell osd.* config set debug_osd 20/20 || return 1
    ceph tell osd.* config set debug_ms 1/1 || return 1

    ceph osd erasure-code-profile set ec-three-cross-stripe-profile \
        plugin=isa k=2 m=1 stripe_unit=4096 || return 1
    ceph osd crush rule create-erasure ec-three-cross-stripe-rule \
        ec-three-cross-stripe-profile --num_zones 3 || return 1
    ceph osd pool create "$pool" erasure ec-three-cross-stripe-profile \
        ec-three-cross-stripe-rule --num_zones 3 --pg_num 1 --pgp_num 1 \
        || return 1
    ceph osd pool set "$pool" allow_ec_overwrites true || return 1
    ceph osd pool set "$pool" allow_ec_optimizations true || return 1
    ceph osd pool set "$pool" pg_autoscale_mode off || return 1
    ceph osd pool application enable "$pool" rados || return 1
    wait_for_clean || return 1

    printf '%*s' 32768 '' | tr ' ' A > "$dir/cross-stripe-initial"
    printf '%*s' 4096 '' | tr ' ' X > "$dir/cross-stripe-X"
    printf '%*s' 4096 '' | tr ' ' Y > "$dir/cross-stripe-Y"

    echo "=== Unaligned single cross-stripe write ==="
    rados -p "$pool" put cross-stripe-single \
        "$dir/cross-stripe-initial" || return 1
    rados -p "$pool" put cross-stripe-single \
        "$dir/cross-stripe-X" --offset 6144 || return 1

    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=10240 count=22528 status=none) \
        > "$dir/cross-stripe-single.expected"
    rados -p "$pool" get cross-stripe-single \
        "$dir/cross-stripe-single.read" || return 1
    cmp "$dir/cross-stripe-single.expected" \
        "$dir/cross-stripe-single.read" || return 1

    echo "=== Concurrent unaligned cross-stripe writes ==="
    rados -p "$pool" put cross-stripe-concurrent \
        "$dir/cross-stripe-initial" || return 1
    concurrent_rados_writes "$pool" \
        cross-stripe-concurrent 6144 "$dir/cross-stripe-X" \
        cross-stripe-concurrent 8192 "$dir/cross-stripe-Y" \
        "$evidence_dir/concurrent-submit.log" || return 1
    rados -p "$pool" get cross-stripe-concurrent \
        "$dir/cross-stripe-concurrent.read" || return 1

    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        <(dd if="$dir/cross-stripe-X" bs=1 count=2048 status=none) \
        "$dir/cross-stripe-Y" \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=12288 count=20480 status=none) \
        > "$dir/cross-stripe-X-first.expected"
    cat \
        <(dd if="$dir/cross-stripe-initial" bs=1 count=6144 status=none) \
        "$dir/cross-stripe-X" \
        <(dd if="$dir/cross-stripe-Y" bs=1 skip=2048 count=2048 status=none) \
        <(dd if="$dir/cross-stripe-initial" bs=1 skip=12288 count=20480 status=none) \
        > "$dir/cross-stripe-Y-first.expected"

    if cmp -s "$dir/cross-stripe-X-first.expected" \
        "$dir/cross-stripe-concurrent.read"; then
        echo "PASS: cross-stripe overlap serialized X then Y"
    elif cmp -s "$dir/cross-stripe-Y-first.expected" \
        "$dir/cross-stripe-concurrent.read"; then
        echo "PASS: cross-stripe overlap serialized Y then X"
    else
        return 1
    fi

    pgid=$(get_pg "$pool" cross-stripe-concurrent)
    test -n "$pgid" || return 1
    wait_for_clean || return 1
    ceph pg "$pgid" query -f json |
        jq -e '.state == "active+clean"' >/dev/null || return 1

    pg_deep_scrub "$pgid" || return 1
    rados list-inconsistent-obj "$pgid" --format=json-pretty |
        tee "$evidence_dir/inconsistent-objects.json"
    test "$(rados list-inconsistent-obj "$pgid" --format=json |
        jq '.inconsistents | length')" = 0 || return 1

    grep -R -E -n \
        'handle_zone_replicate|zone_replicate_started|zone_replicate_all_committed|zone replicate all committed|MOSDECZoneReplicate|MOSDECSubOpWrite|MOSDECSubOpWriteReply|MOSDECSubOpRead|MOSDECSubOpReadReply' \
        "$dir"/osd.*.log 2>/dev/null |
        tee "$evidence_dir/zone-primary-trace.log"
    test -s "$evidence_dir/zone-primary-trace.log" || return 1

    cp -a "$dir"/osd.*.log "$evidence_dir"/
    cp -a "$dir"/cross-stripe-*.read "$dir"/cross-stripe-*.expected \
        "$evidence_dir"/ 2>/dev/null || true

    echo "PASS: 3-zone unaligned cross-stripe overwrite scenarios"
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

    capture_cross_zone_write_perf "$dir" before > "$dir/cross-zone-before.json" \
        || return 1
    dd if=/dev/urandom of="$dir/test-data" bs=4096 count=2 status=none \
        || return 1
    rados -p "$pool" put "$object" "$dir/test-data" || return 1
    capture_cross_zone_write_perf "$dir" after > "$dir/cross-zone-after.json" \
        || return 1
    jq -n \
        --slurpfile before "$dir/cross-zone-before.json" \
        --slurpfile after "$dir/cross-zone-after.json" \
        '{
            before: $before[0],
            after: $after[0],
            delta: {
                cross_zone_write_ops:
                    ($after[0].cross_zone_write_ops -
                     $before[0].cross_zone_write_ops),
                cross_zone_write_bytes:
                    ($after[0].cross_zone_write_bytes -
                     $before[0].cross_zone_write_bytes),
                cross_zone_write_latency_count:
                    ($after[0].cross_zone_write_latency_count -
                     $before[0].cross_zone_write_latency_count)
            }
        }' | tee "$evidence_dir/cross-zone-counter-delta.json"
    test "$(jq '.delta.cross_zone_write_ops > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
    test "$(jq '.delta.cross_zone_write_bytes > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
    test "$(jq '.delta.cross_zone_write_latency_count > 0' \
        "$evidence_dir/cross-zone-counter-delta.json")" = true || return 1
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

main mon-stretch-ec-zone-primary "$@"
