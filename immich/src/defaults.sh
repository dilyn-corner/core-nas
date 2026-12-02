#!/bin/sh -eu
# Set every unset option to its default. This is the only place defaults are
# defined; everything else reads options with snapctl and expects them to be
# set. Services read them as they start, so this runs before they do:
#
#   default-configure  first install, just after gadget defaults are applied
#   post-refresh       refreshes, for options a previous revision did not set
#   configure          `snap unset` puts an option back to its default
#
# Not traced: options include the database password, and hook output is shown
# to whoever ran the command and kept in snapd's task logs.

_default() {
    [ -n "$(snapctl get "$1")" ] || {
        snapctl set "$1=$2"
        printf 'INFO: Set %s to its default\n' "$1"
    }
}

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
