#!/bin/sh -eux
# Configuration defaults and one-time database setup.
#
#   setup.sh defaults  set every unset option to its default
#   setup.sh record    remember the options an existing cluster was created with
#   setup.sh verify    fail if what was recorded has been changed
#   setup.sh run       set defaults, create the cluster, then record settings
#
# This is the only place defaults are defined. Everything else reads options
# with snapctl and expects them to be set, which this guarantees for all paths:
# the setup service runs before the database services start (on install, on
# every boot), and the post-refresh and configure hooks call `defaults` too.
#
# postgresql.{username,password,dbname,data} only take effect when the
# cluster and database are created. What they were then is recorded under
# postgresql.initialized, and the configure hook refuses to change them later.
# Those records are facts about the cluster, so they must never change either;
# since configure cannot see an option's previous value, a digest of them is
# kept to tell what they should be set to.

_setpriv() {
    setpriv --clear-groups --reuid _daemon_ --regid _daemon_ -- "$@"
}

log() {
    printf '%s: %s\n' "$1" "$2"
}

# Identify the version of the cluster.
cluster_major() {
    _setpriv test -e "${PGDATA}/PG_VERSION" || return 0
    _setpriv cat "${PGDATA}/PG_VERSION"
}

FINGERPRINT="${SNAP_COMMON}/.postgresql-initialized"

# Tracing is turned off wherever an option's value could be printed, since
# options include the database password and service output goes to the journal.
# _loud restores whatever tracing was before _quiet.
_quiet() {
    case "$-" in *x*) _tracing=1 ;; *) _tracing= ;; esac
    { set +x; } 2>/dev/null
}
_loud() { [ -z "${_tracing}" ] || set -x; }

_default() {
    _quiet
    [ -n "$(snapctl get "$1")" ] || {
        snapctl set "$1=$2"
        log "INFO" "Set $1 to its default"
    }
    _loud
}

defaults() {
    # immich
    _default host                0.0.0.0
    _default port                3001
    _default location.upload     "${SNAP_COMMON}/upload"
    _default location.media      "${SNAP_COMMON}/media"

    # machine learning
    _default ml.enabled          false
    _default ml.cache            "${SNAP_COMMON}/cache"

    # valkey
    _default redis.hostname      127.0.0.1
    _default redis.port          6379

    # postgresql
    _default postgresql.hostname 127.0.0.1
    _default postgresql.port     5433
    _default postgresql.username postgres
    _default postgresql.password postgres
    _default postgresql.dbname   immich
    _default postgresql.data     "${SNAP_COMMON}/postgresql/database"
}

record() {
    PGDATA="$(snapctl get postgresql.data)"
    _major="$(cluster_major)"
    [ -n "${_major}" ] || return 0

    _quiet
    for _key in username password dbname data; do
        [ -z "$(snapctl get "postgresql.initialized.${_key}")" ] || continue
        snapctl set "postgresql.initialized.${_key}=$(snapctl get "postgresql.${_key}")"
        log "INFO" "Recorded postgresql.${_key} for the existing cluster"
    done
    # Revisions that recorded these before the digest existed adopt them as
    # they are
    [ -e "${FINGERPRINT}" ] || (umask 077; _fingerprint > "${FINGERPRINT}")
    _loud
}

_fingerprint() {
    for _key in username password dbname data; do
        printf '%s\n' "$(snapctl get "postgresql.initialized.${_key}")"
    done | sha256sum | cut -d' ' -f1
}

verify() {
    _quiet
    [ -e "${FINGERPRINT}" ] || return 0
    [ "$(_fingerprint)" = "$(cat "${FINGERPRINT}")" ] || {
        echo "postgresql.initialized records how the database was created and cannot be changed." >&2
        echo "If you did not try to change it, this snap's configuration may have been tampered with." >&2
        exit 1
    }
    _loud
}

# Whether postgresql.hostname is the bundled cluster
local_database() {
    case "$(snapctl get postgresql.hostname)" in
        127.0.0.1|localhost|::1) return 0 ;;
        *) return 1 ;;
    esac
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

run() {
    # Before anything that needs the provider, so that options are set even
    # while waiting for it
    defaults

    # initdb comes from the provider. Without it, wait: connect-plug-postgresql
    # starts this again once the provider is connected.
    snapctl is-connected postgresql || {
        log "INFO" "postgresql interface not connected; waiting for dilyn-postgresql"
        snapctl set-health --code=postgresql-missing waiting "Waiting for dilyn-postgresql to provide PostgreSQL 14"
        exit 0
    }

    local_database || {
        log "INFO" "postgresql.hostname is $(snapctl get postgresql.hostname); not creating a local cluster"
        snapctl set-health okay
        return 0
    }

    PGDATA="$(snapctl get postgresql.data)"

    # SNAP_COMMON is root's; everything under postgresql/ is _daemon_'s, and
    # the AppArmor profile denies root the capabilities to work in it.
    mkdir -p "${SNAP_COMMON}/postgresql"
    chown _daemon_:_daemon_ "${SNAP_COMMON}/postgresql"
    _setpriv mkdir -p -m 0750 "${SNAP_COMMON}/postgresql/logs" "${SNAP_COMMON}/postgresql/history"
    _write_pgpass

    _major="$(cluster_major)"
    if [ -z "${_major}" ]; then
        # PGDATA's parent may be _daemon_'s (the default) or root's
        _setpriv mkdir -p "${PGDATA}" 2>/dev/null || {
            mkdir -p "${PGDATA}"
            chown _daemon_:_daemon_ "${PGDATA}"
        }
        _setpriv chmod 0700 "${PGDATA}"

        _pwfile="$(_setpriv mktemp)"
        _quiet
        # shellcheck disable=2016
        snapctl get postgresql.password | _setpriv sh -c 'cat > "$1"' sh "${_pwfile}"
        _loud
        _setpriv initdb                                       \
            --auth=md5                                        \
            --pgdata="${PGDATA}"                              \
            --pwfile="${_pwfile}"                             \
            --username="$(snapctl get postgresql.username)"   \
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

"$@"
