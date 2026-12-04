#!/bin/sh -eux
# Upgrade a PostgreSQL 14 cluster to 18
#
# Generally I would handle this via a hook, but hooks will block in ways
# that services don't. As such, it's more cogent to stuff this (potentially
# long-running) work inside of a daemon. In testing, the migration takes very
# little time, but the test database is also quite small; for prod systems it
# could take quite a bit longer.

# 1. Copy the 14 cluster. The original is never modified, so epoch 0 can
#    still open it after a revert.
# 2. On the copy, with PostgreSQL 14, drop immich's vector indexes and the
#    vchord extension. vchord 1.1.0 no longer has C functions that 0.4.3's
#    catalog refers to, so pg_upgrade cannot carry it across. Nothing else
#    depends on it, and immich recreates the indexes itself.
# 3. initdb a PostgreSQL 18 cluster that matches the copy.
# 4. pg_upgrade --link the copy into it. The copy is disposable, so its
#    files can simply become the new cluster's.
# 5. On 18, create vchord, update the other extensions and statistics.
# 6. Switch postgresql.data to the new cluster, restart, delete the copy.

# shellcheck source=pg-common.sh
. "${SNAP}/usr/bin/pg-common.sh"

NEW="${PGDATA}-18"
COPY="${PGDATA}-14-copy"
WORK="${SNAP_COMMON}/postgresql/migration"
MARKER="${NEW}/.migrated-from-14"
OPTS="-c listen_addresses='' -c unix_socket_directories=${WORK}"

# Unlike the other services, this one has to stop and start services, and it
# waits for any change in progress anyway: retry while snapctl conflicts.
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
    # Stop any server left running on the copy or the new cluster
    if [ -n "${_bin14:-}" ] && _setpriv test -e "${COPY}/postmaster.pid"; then
        LD_LIBRARY_PATH="${_lib14}" _setpriv "${_bin14}/pg_ctl" -D "${COPY}" -m fast -w stop
    fi
    if [ -n "${_bin18:-}" ] && _setpriv test -e "${NEW}/postmaster.pid"; then
        LD_LIBRARY_PATH="${_lib18}" _setpriv "${_bin18}/pg_ctl" -D "${NEW}" -m fast -w stop
    fi
    _setpriv test -e "${MARKER}" || _setpriv rm -rf "${NEW}"
    _setpriv rm -rf "${COPY}"
    _blocked "${_failed:-failed}; still running PostgreSQL 14. See: snap logs ${SNAP_INSTANCE_NAME}.migrate"
    _snapctl start "${SNAP_INSTANCE_NAME}.postgresql" "${SNAP_INSTANCE_NAME}.server"
    exit 0
}

# Make sure component $1 is installed, as only a daemon can do synchronously
_component() {
    [ ! -d "${SNAP_COMPONENTS}/$1" ] || return 0
    log "INFO" "Installing the $1 component"
    _snapctl install "+$1"
}

[ "$(snapctl get postgresql.dbstate)" = "created" ] || { log "INFO" "no database yet"; exit 0; }
local_database || { log "INFO" "postgresql.hostname is ${_host}; nothing to upgrade"; exit 0; }

[ "$(cluster_major)" = 14 ] || { log "INFO" "no PostgreSQL 14 cluster to upgrade"; exit 0; }

# A complete 18 cluster from an earlier migration may hold newer data than this
# 14 cluster, after a revert to epoch 0 and a refresh back. Never overwrite it.
if _setpriv test -e "${MARKER}"; then
    _blocked "a PostgreSQL 18 cluster from an earlier upgrade exists at ${NEW} and may hold newer data than ${PGDATA}; move one of them away to continue"
    exit 0
fi

trap _cleanup EXIT
snapctl set-health --code=migration-pending waiting "Upgrading the database to PostgreSQL 18"

_component pg18
pg_find 14 >/dev/null || _component pg14
pg_find 14 && { _bin14="${_bin}"; _lib14="${_lib}"; }
pg_find 18 && { _bin18="${_bin}"; _lib18="${_lib}"; }
[ -n "${_bin14:-}" ] && [ -n "${_bin18:-}" ] || { _failed="PostgreSQL 14 or 18 is missing"; exit 1; }

_need=$(( $(_setpriv du -sk "${PGDATA}" | cut -f1) * 11 / 10 + 102400 ))
# df may not run under the snap's AppArmor profile; statfs through stat does.
# Available blocks times block size, in KB.
_free=$(_setpriv stat -f -c '%a %S' "${PGDATA%/*}" | awk '{ print int($1 * $2 / 1024) }')
[ "${_free}" -gt "${_need}" ] || {
    _failed="needs $(( _need / 1024 )) MB free next to ${PGDATA}, has $(( _free / 1024 )) MB"
    exit 1
}

_quiet
PGPASSWORD="$(snapctl get postgresql.initialized.password)"
export PGPASSWORD
_loud
_superuser="$(snapctl get postgresql.initialized.username)"

log "INFO" "Stopping immich to upgrade its database"
_snapctl stop "${SNAP_INSTANCE_NAME}.server" "${SNAP_INSTANCE_NAME}.postgresql"
for _ in $(seq 60); do
    _setpriv test -e "${PGDATA}/postmaster.pid" || break
    sleep 1
done
# Not `! test`: sh -e ignores the status of negated commands
if _setpriv test -e "${PGDATA}/postmaster.pid"; then exit 1; fi

_setpriv mkdir -p -m 0700 "${WORK}"
_setpriv rm -rf "${COPY}" "${NEW}"

log "INFO" "Copying ${PGDATA}"
_setpriv cp -a "${PGDATA}" "${COPY}"

log "INFO" "Dropping vchord from the copy"
_bin="${_bin14}"; _lib="${_lib14}"
_pg pg_ctl -D "${COPY}" -o "${OPTS} -p 50432" -w start
_q14() { _pg psql -h "${WORK}" -p 50432 -U "${_superuser}" -At "$@"; }
_locale="$(_q14 -d template1 -c "select datcollate||' '||datctype||' '||pg_encoding_to_char(encoding) from pg_database where datname = 'template1'")"
_q14 -d "${_dbname}" -c "DROP INDEX IF EXISTS clip_index" -c "DROP INDEX IF EXISTS face_index" -c "DROP EXTENSION IF EXISTS vchord"
_pg pg_ctl -D "${COPY}" -m fast -w stop

log "INFO" "Creating the PostgreSQL 18 cluster (${_locale})"
_bin="${_bin18}"; _lib="${_lib18}"
_pwfile="$(_setpriv mktemp)"
_quiet
printf '%s\n' "${PGPASSWORD}" | _setpriv tee "${_pwfile}" >/dev/null
_loud
# pg_upgrade needs the same locale and checksum setting. Every cluster this
# migrates was made by PostgreSQL 14's initdb, which leaves checksums off;
# 18's turns them on unless told otherwise.
# shellcheck disable=2086 # split "collate ctype encoding" on purpose
set -- ${_locale}
_pg initdb --pgdata="${NEW}" --username="${_superuser}" --pwfile="${_pwfile}" --auth=md5 \
    --lc-collate="$1" --lc-ctype="$2" --encoding="$3" --no-data-checksums --no-instructions
_setpriv rm -f "${_pwfile}"
_setpriv sed -i "s|^#shared_preload_libraries.*|shared_preload_libraries = 'vector, vchord'|" "${NEW}/postgresql.conf"
printf 'jit = off\n' | _setpriv tee -a "${NEW}/postgresql.conf" >/dev/null

log "INFO" "pg_upgrade --link"
# pg_upgrade writes its scripts to the working directory, which is _daemon_'s
_upgrade() {
    # shellcheck disable=2016 # $1 is the inner shell's
    LD_LIBRARY_PATH="${_lib18}:${_lib14}" _setpriv sh -c 'cd "$1" && shift && exec "$@"' sh "${WORK}" \
        "${_bin18}/pg_upgrade" -b "${_bin14}" -B "${_bin18}" -d "${COPY}" -D "${NEW}" -U "${_superuser}" \
        -o "${OPTS}" -O "${OPTS}" -s "${WORK}" -p 50432 -P 50433 --link "$@"
}
_upgrade --check
_upgrade

log "INFO" "Recreating vchord and refreshing statistics"
_pg pg_ctl -D "${NEW}" -o "${OPTS} -p 50433" -w start
_q18() { _pg psql -h "${WORK}" -p 50433 -U "${_superuser}" -At "$@"; }
_q18 -d "${_dbname}" -c "CREATE EXTENSION IF NOT EXISTS vchord CASCADE"
if _setpriv test -e "${WORK}/update_extensions.sql"; then
    _q18 -d postgres -f "${WORK}/update_extensions.sql"
fi
_pg vacuumdb -h "${WORK}" -p 50433 -U "${_superuser}" --all --analyze-in-stages --missing-stats-only
_pg pg_ctl -D "${NEW}" -m fast -w stop
_setpriv touch "${MARKER}"

log "INFO" "Switching to the PostgreSQL 18 cluster"
# The record changes with the data directory, and so does this revision's digest
# of it.
snapctl set postgresql.data="${NEW}" postgresql.initialized.data="${NEW}"
postgresql.sh remember
trap - EXIT
_setpriv rm -rf "${COPY}" "${WORK}"
_snapctl start "${SNAP_INSTANCE_NAME}.postgresql" "${SNAP_INSTANCE_NAME}.server"
snapctl set-health okay
log "INFO" "Upgraded to PostgreSQL 18 in ${NEW}; the PostgreSQL 14 cluster in ${PGDATA} is kept for reverting to an earlier revision"
