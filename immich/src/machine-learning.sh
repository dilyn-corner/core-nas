#!/bin/sh -eux

# This service starts by default; it only runs when machine learning is
# enabled, and the configure hook starts or stops it when that changes.
[ "$(snapctl get ml.enabled)" = "true" ] || {
    echo "INFO: ml.enabled is not true; not starting machine learning"
    exit 0
}

MACHINE_LEARNING_CACHE_FOLDER="$(snapctl get ml.cache)"
: "${MACHINE_LEARNING_CACHE_FOLDER:?}"

export MACHINE_LEARNING_CACHE_FOLDER
export TRANSFORMERS_CACHE="${MACHINE_LEARNING_CACHE_FOLDER}"

gunicorn immich_ml.main:app                           \
  --log-config-json "${SNAP}/etc/log_conf.json"       \
  --worker-class immich_ml.config.CustomUvicornWorker \
  --bind 127.0.0.1:3003 --workers 1                   \
  --keep-alive 2 --timeout 120 --graceful-timeout 10
