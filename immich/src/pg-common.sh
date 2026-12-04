# Helpers shared by postgresql.sh and migrate.sh.
# shellcheck shell=sh

_setpriv() {
    setpriv --clear-groups --reuid _daemon_ --regid _daemon_ -- "$@"
}

log() {
    printf '%s: %s\n' "$1" "$2"
}

# Tracing is turned off wherever an option's value could be printed, since
# options include the database password and service output goes to the journal.
# _loud restores whatever tracing was before _quiet.
_quiet() {
    case "$-" in *x*) _tracing=1 ;; *) _tracing= ;; esac
    { set +x; } 2>/dev/null
}
_loud() { [ -z "${_tracing}" ] || set -x; }

_host="$(snapctl get postgresql.hostname)"
_port="$(snapctl get postgresql.port)"
_user="$(snapctl get postgresql.username)"
_dbname="$(snapctl get postgresql.dbname)"
PGDATA="$(snapctl get postgresql.data)"

: "${_host:?}" "${_port:?}" "${_user:?}" "${_dbname:?}" "${PGDATA:?}"
export PGDATA

# The major version of the cluster in PGDATA, or nothing if there is none.
# Read as _daemon_: the AppArmor profiles deny root the capabilities to look
# inside _daemon_'s 0700 data directory.
cluster_major() {
    _setpriv test -e "${PGDATA}/PG_VERSION" || return 0
    _setpriv cat "${PGDATA}/PG_VERSION"
}

# Whether postgresql.hostname is the bundled cluster
local_database() {
    case "${_host}" in
        127.0.0.1|localhost|::1) return 0 ;;
        *) return 1 ;;
    esac
}

# Find PostgreSQL - most relevant for a migration from pg14 -> pg18.
# Sets _bin and _lib, or returns 1 if neither has it.
pg_find() {
    if snapctl is-connected postgresql &&
       [ -x "${SNAP}/postgresql/usr/lib/postgresql/$1/bin/postgres" ]; then
        _bin="${SNAP}/postgresql/usr/lib/postgresql/$1/bin"
        _lib="${SNAP}/postgresql/usr/lib/${PG_TRIPLET}"
    elif [ -x "${SNAP_COMPONENTS}/pg$1/usr/lib/postgresql/$1/bin/postgres" ]; then
        _bin="${SNAP_COMPONENTS}/pg$1/usr/lib/postgresql/$1/bin"
        _lib="${SNAP_COMPONENTS}/pg$1/usr/lib/${PG_TRIPLET}"
    else
        return 1
    fi
    log "INFO" "Using PostgreSQL $1 from ${_bin}"
}

# Run PostgreSQL tool from the version pg_find found
_pg() {
    _tool="$1"
    shift
    LD_LIBRARY_PATH="${_lib}${LD_LIBRARY_PATH:+:${LD_LIBRARY_PATH}}" _setpriv "${_bin}/${_tool}" "$@"
}
