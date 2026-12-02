#!/bin/sh -eux

_setpriv() {
    setpriv --clear-groups --reuid _daemon_ --regid _daemon_ -- "$@"
}

log() {
    printf '%s: %s\n' "$1" "$2"
}

_host="$(snapctl get postgresql.hostname)"
_port="$(snapctl get postgresql.port)"
_user="$(snapctl get postgresql.username)"
_dbname="$(snapctl get postgresql.dbname)"
PGDATA="$(snapctl get postgresql.data)"

: "${_host:?}" "${_port:?}" "${_user:?}" "${_dbname:?}" "${PGDATA:?}"
export PGDATA

# Services must not start, stop or disable services with snapctl: from a
# service that conflicts with any change in progress for this snap, such as
# the install that started it. Ordering in snapcraft.yaml does that job.
createdb() {
    [ "$(snapctl get postgresql.dbstate)" != "created" ] || exit 0

    # psql and createdb come from the provider; connect-plug-postgresql starts
    # this again once it is connected
    snapctl is-connected postgresql || {
        log "INFO" "postgresql interface not connected; waiting for dilyn-postgresql"
        exit 0
    }

    log "INFO" "Waiting for postgresql at ${_host}:${_port}"
    for _ in $(seq 60); do
        _setpriv pg_isready -q -h "${_host}" -p "${_port}" && break
        sleep 1
    done

    _setpriv psql -lqt -U "${_user}" -h "${_host}" -p "${_port}" |
        cut -d\| -f1 | tr -d ' ' | grep -qxF "${_dbname}" || {
        log "INFO" "Creating postgresql database ${_dbname}"
        _setpriv createdb              \
            --no-password              \
            --host="${_host}"          \
            --port="${_port}"          \
            --username="${_user}"      \
            "${_dbname}"

        # We need the extension control file but that's not in the normal search path
        # and not modifiable until postgresql 18:
        # https://github.com/postgres/postgres/commit/4f7f7b0375854e2f89876473405a8f21c95012af
        # Thus, pgvecto.rs and vchord must be provided by the postgres snap.
        # shared_preload_libraries is set before postgres first starts, so
        # no restart is needed.
        _setpriv psql                                              \
            --no-password                                          \
            -h "${_host}"                                          \
            -p "${_port}"                                          \
            -U "${_user}"                                          \
            -d "${_dbname}"                                        \
            -c "CREATE EXTENSION IF NOT EXISTS vchord CASCADE"     \
            -c "CREATE EXTENSION IF NOT EXISTS earthdistance CASCADE"
    }

    snapctl set postgresql.dbstate=created
}

start() {
    # Without the provider there are no binaries to run. Wait for it to come
    # back rather than failing in a restart loop; connect-plug-postgresql
    # restarts this once it does.
    snapctl is-connected postgresql || {
        log "INFO" "postgresql interface not connected; waiting for postgresql"
        snapctl set-health --code=postgresql-missing waiting "Waiting for postgresql to provide PostgreSQL"
        exit 0
    }

    # The bundled cluster only ever listens locally. If immich uses a database
    # elsewhere, there is nothing to run.
    "${SNAP}/usr/bin/setup.sh" local_database || {
        log "INFO" "postgresql.hostname is ${_host}; not running a local cluster"
        exit 0
    }

    log "INFO" "Starting postgresql database"
    _setpriv postgres                  \
        -h 127.0.0.1                   \
        -p "${_port}"                  \
        -k "${SNAP_COMMON}/postgresql" \
        -D "${PGDATA}"
}

# start() exits without running postgres when it has nothing to run, after
# which systemd still runs this; that must not fail, or neither does the start.
_pg_pid="$(_setpriv head -1 "${PGDATA}/postmaster.pid" 2>/dev/null || true)"

stop() {
    [ -n "${_pg_pid}" ] || {
        log "INFO" "postgresql is not running"
        return 0
    }

    log "WARN" "Stopping postgresql database"
    _setpriv kill -INT "${_pg_pid}" 2>/dev/null || log "INFO" "postgresql had already exited"
}

# postgres rereads its configuration on SIGHUP
reload() {
    [ -n "${_pg_pid}" ] || {
        log "INFO" "postgresql is not running"
        return 0
    }

    log "INFO" "Reloading postgresql configuration"
    _setpriv kill -HUP "${_pg_pid}" 2>/dev/null || log "INFO" "postgresql had already exited"
}

"$@"
