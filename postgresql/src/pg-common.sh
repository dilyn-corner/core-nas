# Helpers for launch-postgresql, migrate.sh, the app wrappers and hooks;
# sourced, not run.
# shellcheck shell=sh

_setpriv() {
    setpriv --clear-groups --reuid _daemon_ --regid _daemon_ -- "$@"
}

log() {
    printf '%s: %s\n' "$1" "$2"
}

# The cluster's data directory: where the PostgreSQL 18 upgrade put it, or
# where epoch 0 revisions always kept it. It is recorded in SNAP_DATA, which
# snapd copies on refresh and keeps per revision on revert, just as it does
# configuration, so a revert to epoch 0 runs the untouched 14 cluster.
PGDATA="$(cat "${SNAP_DATA}/data-directory" 2>/dev/null || echo "${SNAP_COMMON}/database")"
export PGDATA

# The major version of the cluster, or nothing if there is none.
cluster_major() {
    _setpriv test -e "${PGDATA}/PG_VERSION" || return 0
    _setpriv cat "${PGDATA}/PG_VERSION"
}

# PostgreSQL $1: 14 is this snap's own. 18 is the pg18 component. Sets _bin and
# _lib, and fails if that version is not there.
pg_find() {
    case "$1" in
        14) _bin="${SNAP}/usr/lib/postgresql/14/bin"
            _lib="${SNAP}/usr/lib/${PG_TRIPLET}" ;;
        *)  _bin="${SNAP_COMPONENTS}/pg$1/usr/lib/postgresql/$1/bin"
            _lib="${SNAP_COMPONENTS}/pg$1/usr/lib/${PG_TRIPLET}" ;;
    esac
    [ -x "${_bin}/postgres" ]
}

# Run PostgreSQL tool from the version pg_find found
_pg() {
    _tool="$1"
    shift
    LD_LIBRARY_PATH="${_lib}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" _setpriv "${_bin}/${_tool}" "$@"
}
