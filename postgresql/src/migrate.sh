#!/bin/sh -eux
# Upgrade this snap's PostgreSQL 14 cluster to 18

# The upgrade can potentially be shakey. Good luck, soldier.

# shellcheck source=pg-common.sh
. "${SNAP}/pg-common.sh"

BASE="${SNAP_COMMON}/pg18"
NEW="${BASE}/database"
COPY="${BASE}/copy"
WORK="${BASE}/work"
MARKER="${NEW}/.migrated-from-14"
OPTS="-c listen_addresses='' -c unix_socket_directories=${WORK} -c hba_file=${WORK}/pg_hba.conf"

# This service has to stop and start the server, and it waits for any change
# in progress anyway: retry while snapctl conflicts.
_snapctl() {
    for _ in $(seq 120); do
        snapctl "$@" && return 0
        sleep 5
    done
    snapctl "$@"
}

_blocked() {
    log "ERROR" "$1"
    snapctl set-health --code=migration-blocked blocked "PostgreSQL 18 upgrade: $1"
}

# On any failure, put everything back as it was. Health says why where that is
# something to act on (_failed); otherwise the log shows which step failed.
_cleanup() {
    _rc=$?
    [ "${_rc}" != 0 ] || return 0
    set +e
    if [ -n "${_bin14:-}" ] && _setpriv test -e "${COPY}/postmaster.pid"; then
        LD_LIBRARY_PATH="${_lib14}" _setpriv "${_bin14}/pg_ctl" -D "${COPY}" -m fast -w stop
    fi
    if [ -n "${_bin18:-}" ] && _setpriv test -e "${NEW}/postmaster.pid"; then
        LD_LIBRARY_PATH="${_lib18}" _setpriv "${_bin18}/pg_ctl" -D "${NEW}" -m fast -w stop
    fi
    _setpriv test -e "${MARKER}" || _setpriv rm -rf "${NEW}"
    _setpriv rm -rf "${COPY}" "${WORK}"
    _blocked "${_failed:-failed}; still running PostgreSQL 14. See: snap logs ${SNAP_INSTANCE_NAME}.migrate"
    _snapctl start "${SNAP_INSTANCE_NAME}.postgresql"
    exit 0
}

[ "$(cluster_major)" = 14 ] || { log "INFO" "no PostgreSQL 14 cluster to upgrade"; exit 0; }

# A complete 18 cluster from an earlier upgrade may hold newer data than this
# 14 cluster, after a revert to epoch 0 and a refresh back. Never overwrite it.
if _setpriv test -e "${MARKER}"; then
    _blocked "a PostgreSQL 18 cluster from an earlier upgrade exists at ${NEW} and may hold newer data than ${PGDATA}; move one of them away to continue"
    exit 0
fi

trap _cleanup EXIT
snapctl set-health --code=migration-pending waiting "Upgrading the database to PostgreSQL 18"

if [ ! -d "${SNAP_COMPONENTS}/pg18" ]; then
    log "INFO" "Installing the pg18 component"
    _snapctl install +pg18
fi
pg_find 14 && { _bin14="${_bin}"; _lib14="${_lib}"; }
pg_find 18 && { _bin18="${_bin}"; _lib18="${_lib}"; }
[ -n "${_bin14:-}" ] && [ -n "${_bin18:-}" ] || { _failed="PostgreSQL 14 or 18 is missing"; exit 1; }

_need=$(( $(_setpriv du -sk "${PGDATA}" | cut -f1) * 11 / 10 + 102400 ))
# df may not run under the snap's AppArmor profile; statfs through stat does.
# Available blocks times block size, in KB.
_free=$(stat -f -c '%a %S' "${SNAP_COMMON}" | awk '{ print int($1 * $2 / 1024) }')
[ "${_free}" -gt "${_need}" ] || {
    _failed="needs $(( _need / 1024 )) MB free in ${SNAP_COMMON}, has $(( _free / 1024 )) MB"
    exit 1
}

log "INFO" "Stopping PostgreSQL to upgrade it"
_snapctl stop "${SNAP_INSTANCE_NAME}.postgresql"
for _ in $(seq 60); do
    _setpriv test -e "${PGDATA}/postmaster.pid" || break
    sleep 1
done
# Not `! test`: sh -e ignores the status of negated commands
if _setpriv test -e "${PGDATA}/postmaster.pid"; then exit 1; fi

# SNAP_COMMON is root's; everything under BASE is _daemon_'s
mkdir -p "${BASE}"
chown _daemon_:_daemon_ "${BASE}"
_setpriv chmod 0700 "${BASE}"
_setpriv rm -rf "${COPY}" "${NEW}" "${WORK}"
_setpriv mkdir -m 0700 "${WORK}"
printf 'local all all trust\n' | _setpriv tee "${WORK}/pg_hba.conf" >/dev/null

log "INFO" "Copying ${PGDATA}"
_setpriv cp -a "${PGDATA}" "${COPY}"

log "INFO" "Checking the copy"
_bin="${_bin14}"; _lib="${_lib14}"
_pg pg_ctl -D "${COPY}" -o "${OPTS} -p 50432" -w start
_q14() { _pg psql -h "${WORK}" -p 50432 -U postgres -At "$@"; }
_locale="$(_q14 -d template1 -c "select datcollate||' '||datctype||' '||pg_encoding_to_char(encoding) from pg_database where datname = 'template1'")"
_vchord="$(_q14 -d template1 -c "select datname from pg_database where datallowconn" |
    while IFS= read -r _db; do
        [ -z "$(_q14 -d "${_db}" -c "select 1 from pg_extension where extname = 'vchord'")" ] || printf '%s ' "${_db}"
    done)"
_pg pg_ctl -D "${COPY}" -m fast -w stop
[ -z "${_vchord}" ] || {
    _failed="the vchord extension cannot be upgraded in place; it is used by: ${_vchord}"
    exit 1
}

log "INFO" "Creating the PostgreSQL 18 cluster (${_locale})"
_bin="${_bin18}"; _lib="${_lib18}"
# pg_upgrade needs the same locale and checksum setting. Every cluster this
# migrates was made by PostgreSQL 14's initdb, which leaves checksums off; 18's
# turns them on unless told otherwise. Authentication comes from the old
# cluster's pg_hba.conf, copied over below.
# shellcheck disable=2086 # split "collate ctype encoding" on purpose
set -- ${_locale}
_pg initdb --pgdata="${NEW}" --username=postgres --auth=trust \
    --lc-collate="$1" --lc-ctype="$2" --encoding="$3" --no-data-checksums --no-instructions

log "INFO" "pg_upgrade --link"
# pg_upgrade writes its scripts to the working directory, which is _daemon_'s
_upgrade() {
    # shellcheck disable=2016 # $1 is the inner shell's
    LD_LIBRARY_PATH="${_lib18}:${_lib14}" _setpriv sh -c 'cd "$1" && shift && exec "$@"' sh "${WORK}" \
        "${_bin18}/pg_upgrade" -b "${_bin14}" -B "${_bin18}" -d "${COPY}" -D "${NEW}" -U postgres \
        -o "${OPTS}" -O "${OPTS}" -s "${WORK}" -p 50432 -P 50433 --link "$@"
}
_upgrade --check
_upgrade

log "INFO" "Carrying the configuration over"
for _file in postgresql.conf postgresql.auto.conf pg_hba.conf pg_ident.conf; do
    if _setpriv test -e "${COPY}/${_file}"; then
        _setpriv cp "${COPY}/${_file}" "${NEW}/${_file}"
    fi
done

log "INFO" "Updating extensions and statistics"
_failed="PostgreSQL 18 would not start with this cluster's configuration; see snap logs ${SNAP_INSTANCE_NAME}.migrate"
_pg pg_ctl -D "${NEW}" -o "${OPTS} -p 50433" -w start
unset _failed
if _setpriv test -e "${WORK}/update_extensions.sql"; then
    _pg psql -h "${WORK}" -p 50433 -U postgres -d postgres -f "${WORK}/update_extensions.sql"
fi
_pg vacuumdb -h "${WORK}" -p 50433 -U postgres --all --analyze-in-stages --missing-stats-only
_pg pg_ctl -D "${NEW}" -m fast -w stop
_setpriv touch "${MARKER}"

log "INFO" "Switching to the PostgreSQL 18 cluster"
printf '%s\n' "${NEW}" > "${SNAP_DATA}/data-directory"
trap - EXIT
_setpriv rm -rf "${COPY}" "${WORK}"
_snapctl start "${SNAP_INSTANCE_NAME}.postgresql"
snapctl set-health okay
log "INFO" "Upgraded to PostgreSQL 18 in ${NEW}; the PostgreSQL 14 cluster in ${PGDATA} is kept for reverting to an earlier revision"
