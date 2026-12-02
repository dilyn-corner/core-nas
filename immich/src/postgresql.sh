#!/bin/sh -eux
# Everything about the bundled PostgreSQL cluster:
#
#   postgresql.sh init             create the cluster if there is none, and
#                                  record the options it was created with
#                                  (from default-configure and
#                                  connect-plug-postgresql)
#   postgresql.sh record           just the recording, for existing clusters
#   postgresql.sh local_database   whether postgresql.hostname is this cluster
#   postgresql.sh createdb         create immich's database in it
#   postgresql.sh start|stop|reload
#
# Options are set before any of this runs; see defaults.sh.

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

# Identify the version of the cluster.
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

# Tracing is turned off wherever an option's value could be printed, since
# options include the database password and service output goes to the journal.
# _loud restores whatever tracing was before _quiet.
_quiet() {
    case "$-" in *x*) _tracing=1 ;; *) _tracing= ;; esac
    { set +x; } 2>/dev/null
}
_loud() { [ -z "${_tracing}" ] || set -x; }

# postgresql.{username,password,dbname,data} only take effect when the cluster
# and database are created. Record what they were then under
# postgresql.initialized; the configure hook refuses to change them, or the
# record, afterwards.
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

# Write the password postgres was initialized with for libpq to find. ':' and
# '\' must be escaped in .pgpass.
_write_pgpass() {
    _quiet
    _escaped="$(snapctl get postgresql.password | sed 's/[\\:]/\\&/g')"
    # shellcheck disable=2016
    _setpriv sh -c 'umask 077; printf "*:*:*:*:%s\n" "$1" > "$2"' sh "${_escaped}" "${PGPASSFILE}"
    _loud
}

init() {
    # initdb comes from the provider. Without it, wait: connect-plug-postgresql
    # runs this again once the provider is connected.
    snapctl is-connected postgresql || {
        log "INFO" "postgresql interface not connected; waiting for dilyn-postgresql"
        snapctl set-health --code=postgresql-missing waiting "Waiting for dilyn-postgresql to provide PostgreSQL 14"
        exit 0
    }

    local_database || {
        log "INFO" "postgresql.hostname is ${_host}; not creating a local cluster"
        snapctl set-health okay
        return 0
    }

    # SNAP_COMMON is root's; everything under postgresql/ is _daemon_'s, and
    # the AppArmor profile denies root the capabilities to work in it.
    mkdir -p "${SNAP_COMMON}/postgresql"
    chown _daemon_:_daemon_ "${SNAP_COMMON}/postgresql"
    _write_pgpass

    if [ -z "$(cluster_major)" ]; then
        # initdb creates PGDATA itself, mode 0700, so its parent must be
        # writable by _daemon_; the default, under postgresql/, is.
        _pwfile="$(_setpriv mktemp)"
        _quiet
        # shellcheck disable=2016
        snapctl get postgresql.password | _setpriv sh -c 'cat > "$1"' sh "${_pwfile}"
        _loud
        _setpriv initdb               \
            --auth=md5                \
            --pgdata="${PGDATA}"      \
            --pwfile="${_pwfile}"     \
            --username="${_user}"     \
            --no-instructions
        _setpriv rm -f "${_pwfile}"

        # Load the vector extensions immich needs
        _setpriv sed -i "s|^#shared_preload_libraries.*|shared_preload_libraries = 'vector, vchord'|" \
            "${PGDATA}/postgresql.conf"

        log "INFO" "Created a PostgreSQL $(cluster_major) cluster in ${PGDATA}"
    fi

    record
    snapctl set-health okay
}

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
    local_database || {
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
