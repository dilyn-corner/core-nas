#!/bin/sh -eux
# Everything about the bundled PostgreSQL cluster:
#
#   postgresql.sh init             create the cluster if there is none, and
#                                  record the options it was created with
#                                  (from default-configure and
#                                  connect-plug-postgresql)
#   postgresql.sh record           just the recording, for existing clusters
#   postgresql.sh remember         keep the record's digest for this revision
#   postgresql.sh local_database   whether postgresql.hostname is this cluster
#   postgresql.sh cluster_major    the cluster's major version, if any
#   postgresql.sh createdb         create immich's database in it
#   postgresql.sh start|stop|reload
#
# The cluster runs on whichever PostgreSQL matches its major version; see
# pg_find. migrate.sh upgrades a PostgreSQL 14 cluster to 18.

# shellcheck source=pg-common.sh
. "${SNAP}/usr/bin/pg-common.sh"

record() {
    [ -n "$(cluster_major)" ] || return 0

    _quiet
    for _key in username password dbname data; do
        [ -z "$(snapctl get "postgresql.initialized.${_key}")" ] || continue
        snapctl set "postgresql.initialized.${_key}=$(snapctl get "postgresql.${_key}")"
        log "INFO" "Recorded postgresql.${_key} for the existing cluster"
    done
    _loud
}

remember() {
    (umask 077; fingerprint > "${SNAP_DATA}/.postgresql-initialized")
}

fingerprint() {
    _quiet
    for _key in username password dbname data; do
        printf '%s\n' "$(snapctl get "postgresql.initialized.${_key}")"
    done | sha256sum | cut -d' ' -f1
    _loud
}

init() {
    local_database || {
        log "INFO" "postgresql.hostname is ${_host}; not creating a local cluster"
        snapctl set-health okay
        return 0
    }

    if [ -z "$(cluster_major)" ]; then
        pg_find 18 || pg_find 14 || {
            log "INFO" "no PostgreSQL available yet; waiting for dilyn-postgresql"
            snapctl set-health --code=postgresql-missing waiting "Waiting for dilyn-postgresql to provide PostgreSQL"
            exit 0
        }

        mkdir -p "${SNAP_COMMON}/postgresql"
        chown _daemon_:_daemon_ "${SNAP_COMMON}/postgresql"

        _pwfile="$(_setpriv mktemp)"
        _quiet
        snapctl get postgresql.password | _setpriv tee "${_pwfile}" >/dev/null
        _loud
        _pg initdb                    \
            --auth=md5                \
            --pgdata="${PGDATA}"      \
            --pwfile="${_pwfile}"     \
            --username="${_user}"     \
            --no-instructions
        _setpriv rm -f "${_pwfile}"

        # Load the vector extensions immich needs
        _setpriv sed -i "s|^#shared_preload_libraries.*|shared_preload_libraries = 'vector, vchord'|" \
            "${PGDATA}/postgresql.conf"
        printf 'jit = off\n' | _setpriv tee -a "${PGDATA}/postgresql.conf" >/dev/null

        log "INFO" "Created a PostgreSQL $(cluster_major) cluster in ${PGDATA}"
    fi

    record
    snapctl set-health okay
}

createdb() {
    [ "$(snapctl get postgresql.dbstate)" != "created" ] || exit 0

    _major="$(cluster_major)"
    if [ -n "${_major}" ]; then pg_find "${_major}"; else pg_find 18 || pg_find 14; fi || {
        log "INFO" "no PostgreSQL client tools yet; waiting for postgresql"
        exit 0
    }

    # libpq takes the password from the environment; not traced
    _quiet
    PGPASSWORD="$(snapctl get postgresql.password)"
    export PGPASSWORD
    _loud

    log "INFO" "Waiting for postgresql at ${_host}:${_port}"
    for _ in $(seq 60); do
        _pg pg_isready -q -h "${_host}" -p "${_port}" && break
        sleep 1
    done

    _pg psql -lqt -U "${_user}" -h "${_host}" -p "${_port}" |
        cut -d\| -f1 | tr -d ' ' | grep -qxF "${_dbname}" || {
        log "INFO" "Creating postgresql database ${_dbname}"
        _pg createdb                   \
            --no-password              \
            --host="${_host}"          \
            --port="${_port}"          \
            --username="${_user}"      \
            "${_dbname}"

        # vchord requires vector, which CASCADE creates; shared_preload_libraries
        # is set before postgres first starts, so no restart is needed.
        _pg psql                                                   \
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
    # The bundled cluster only ever listens locally. If immich uses a database
    # elsewhere, there is nothing to run.
    local_database || {
        log "INFO" "postgresql.hostname is ${_host}; not running a local cluster"
        exit 0
    }

    _major="$(cluster_major)"
    [ -n "${_major}" ] || {
        log "INFO" "no cluster yet; it is created by default-configure or connect-plug-postgresql"
        exit 0
    }

    # Without binaries for the cluster's version, wait rather than fail in a
    # restart loop: connect-plug-postgresql or migrate.sh start this again.
    pg_find "${_major}" || {
        log "INFO" "no PostgreSQL ${_major} available; waiting for postgresql or +pg${_major}"
        snapctl set-health --code=postgresql-missing waiting "Waiting for PostgreSQL ${_major}: postgresql or the pg${_major} component"
        exit 0
    }

    log "INFO" "Starting PostgreSQL ${_major} database"
    _pg postgres                       \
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
