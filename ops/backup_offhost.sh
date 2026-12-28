#!/usr/bin/env bash
# Daily backup, prune, client-side age encryption, optional off-host upload, and healthchecks ping.
# Run from host cron, e.g.:
#   15 2 * * * /srv/guard/app/ops/backup_offhost.sh
#
# Environment variables (optional unless noted):
#   GUARD_APP_DIR            Path to app compose files (default: /srv/guard/app)
#   GUARD_DATA_HOST_DIR      Host mount of /data (default: /srv/guard/data)
#   GUARD_AGE_RECIPIENT      age public key for encrypting the off-host archive
#   GUARD_BACKUP_UPLOAD_CMD  Command receiving the encrypted archive path as $1 (e.g. "rclone copyto")
#   GUARD_BACKUP_PING_URL    healthchecks.io style URL (pinged on success; /fail on error)

set -euo pipefail

APP_DIR="${GUARD_APP_DIR:-/srv/guard/app}"
DATA_HOST_DIR="${GUARD_DATA_HOST_DIR:-/srv/guard/data}"
COMPOSE_FILES=(-f "$APP_DIR/docker-compose.yml" -f "$APP_DIR/docker-compose.oci.yml")
PING_URL="${GUARD_BACKUP_PING_URL:-}"
TMP_ARCHIVE=""

cleanup() {
  if [[ -n "$TMP_ARCHIVE" && -f "$TMP_ARCHIVE" ]]; then
    rm -f "$TMP_ARCHIVE"
  fi
}

on_error() {
  cleanup
  if [[ -n "$PING_URL" ]]; then
    curl -fsS -m 10 "${PING_URL%/}/fail" >/dev/null || true
  fi
}

trap on_error ERR
trap cleanup EXIT

cd "$APP_DIR"

docker compose "${COMPOSE_FILES[@]}" exec -T worker python -m guard.storage.backup backup --dest /data/backups
docker compose "${COMPOSE_FILES[@]}" exec -T worker python -m guard.storage.backup prune --dest /data/backups

if [[ -n "${GUARD_AGE_RECIPIENT:-}" ]]; then
  LATEST_DIR=$(find "$DATA_HOST_DIR/backups" -mindepth 1 -maxdepth 1 -type d -name 'backup-*' | sort | tail -n 1)
  if [[ -z "$LATEST_DIR" ]]; then
    echo "No backup directory found under $DATA_HOST_DIR/backups" >&2
    exit 1
  fi
  BACKUP_NAME=$(basename "$LATEST_DIR")
  TMP_ARCHIVE="/tmp/${BACKUP_NAME}.tar.gz.age"
  umask 077
  tar -C "$DATA_HOST_DIR/backups" -czf - "$BACKUP_NAME" | age -r "$GUARD_AGE_RECIPIENT" -o "$TMP_ARCHIVE"

  if [[ -n "${GUARD_BACKUP_UPLOAD_CMD:-}" ]]; then
    # shellcheck disable=SC2086
    $GUARD_BACKUP_UPLOAD_CMD "$TMP_ARCHIVE"
  fi
fi

if [[ -n "$PING_URL" ]]; then
  curl -fsS -m 10 --retry 3 "$PING_URL" >/dev/null
fi
