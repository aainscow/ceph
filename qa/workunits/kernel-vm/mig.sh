# What the pool migration tests share.  Sourced after lib.sh.

# mig <command> ...: kvt_mig.py (migration state and progress, the OSDs' op
# histories, notifies, a librbd writer)
mig() { python3 "$KVT_HOME/kvt_mig.py" "$@"; }

# mig_require: only clients that follow a pool migration may connect.  Newer
# monitors take the feature by name, older ones want the release.
mig_require() {
    ceph osd set-require-min-compat-client pool_migration > /dev/null 2>&1 ||
        ceph osd set-require-min-compat-client pool_migration --yes-i-really-mean-it > /dev/null 2>&1 ||
        ceph osd set-require-min-compat-client vampire --yes-i-really-mean-it > /dev/null
}

# Pool migration is experimental and needs require_min_compat_client
# pool_migration; mig_undo puts back what mig_prepare changed.
exp_opt=enable_experimental_unrecoverable_data_corrupting_features
exp_old= exp_set= req_set= bal_set=
mig_prepare() {
    local f
    f=$(ceph config get mon $exp_opt)
    case ",${f//[ ;=]/,}," in
        *,poolmigration,*|*,\*,*) ;;
        *) ceph config set mon $exp_opt "${f:+$f,}poolmigration"
           exp_old=$f exp_set=1 ;;
    esac
    if ! ceph osd dump | grep -q '^flags .*require_pool_migration'; then
        mig_require
        req_set=1
    fi
    # an upmap from the balancer changes the interval of a source PG, which
    # can stop a migration for good (https://tracker.ceph.com/issues/84516)
    if [ "$(ceph balancer status -f json |
            python3 -c 'import json, sys; print(json.load(sys.stdin)["active"])')" = True ]; then
        ceph balancer off
        bal_set=1
    fi
}
mig_undo() {
    if [ -n "$exp_set" ] && [ -n "$exp_old" ]; then
        ceph config set mon $exp_opt "$exp_old" || true
    elif [ -n "$exp_set" ]; then
        ceph config rm mon $exp_opt || true
    fi
    [ -z "$req_set" ] ||
        ceph osd unset-require-min-compat-client pool_migration > /dev/null 2>&1 || true
    ceph config rm mon mon_pool_migration_max_pg_ratio || true
    [ -z "$bal_set" ] || ceph balancer on || true
}
