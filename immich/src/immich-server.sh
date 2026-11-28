#!/bin/sh -eux
# We'll capture empty values on the way, don't worry.
# shellcheck disable=2155

# Immich requires at least a backing database; if one hasn't been made, exit.
[ "$(snapctl get postgresql.dbstate)" = "created" ] || {
    echo "INFO: the database has not been created yet; not starting immich"
    exit 0
}

# In general, we should anticipate the graphics stack to be connected.
snapctl is-connected graphics-core22 || {
    echo "INFO: graphics-core22 is not connected; not starting immich"
    exit 0
}

# Every option here is set (to a default, if nothing else) by the setup service
# and the post-refresh and configure hooks; see setup.sh for the defaults.
# Documentation for the variables immich reads is at
# https://immich.app/docs/install/environment-variables

# postgresql settings
export DB_HOSTNAME="$(snapctl get postgresql.hostname)"
export DB_PORT="$(snapctl get postgresql.port)"
export DB_DATABASE_NAME="$(snapctl get postgresql.dbname)"
export DB_USERNAME="$(snapctl get postgresql.username)"
# Not traced, so that the password stays out of the journal
{ set +x; } 2>/dev/null
DB_PASSWORD="$(snapctl get postgresql.password)"
export DB_PASSWORD
set -x

# redis settings
export REDIS_HOSTNAME="$(snapctl get redis.hostname)"
export REDIS_PORT="$(snapctl get redis.port)"

# immich settings
export IMMICH_HOST="$(snapctl get host)"
export IMMICH_PORT="$(snapctl get port)"
export UPLOAD_LOCATION="$(snapctl get location.upload)"
export IMMICH_MEDIA_LOCATION="$(snapctl get location.media)"
export IMMICH_API_METRICS_PORT=3004
export IMMICH_MICROSERVICES_METRICS_PORT=3005

# machine learning settings; the ml service is only running when this is true
export IMMICH_MACHINE_LEARNING_ENABLED="$(snapctl get ml.enabled)"
export IMMICH_MACHINE_LEARNING_URL=http://127.0.0.1:3003

export NVIDIA_DRIVER_CAPABILITIES=all
export NVIDIA_VISIBLE_DEVICES=all

: "${DB_HOSTNAME:?}" "${DB_PORT:?}" "${DB_DATABASE_NAME:?}" "${DB_USERNAME:?}" \
  "${REDIS_HOSTNAME:?}" "${REDIS_PORT:?}" "${IMMICH_HOST:?}" "${IMMICH_PORT:?}" \
  "${UPLOAD_LOCATION:?}" "${IMMICH_MEDIA_LOCATION:?}" "${IMMICH_MACHINE_LEARNING_ENABLED:?}"

# Node is dumb and requires package.json in $PWD for `node <foo>` to work
cd "${SNAP}/usr/lib/immich/app/server"

node dist/main
