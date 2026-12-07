#!/usr/bin/env bash
# Daily backup (docs/spec.md §11, docs/design/infrastructure.md):
# SQLite online backup + build files to an S3-compatible restic
# repository outside the VPS. Installed to
# /usr/local/sbin/ota-box-backup and run by ota-box-backup.timer.
set -uo pipefail

readonly BASE_DIR="${OTA_BOX_BASE_DIR:-/srv/ota-box}"
readonly HOST_ENV="${OTA_BOX_HOST_ENV:-$BASE_DIR/.env}"
readonly DB_FILE="${OTA_BOX_DB_FILE:-$BASE_DIR/data/db/ota-box.sqlite3}"
readonly BUILDS_DIR="${OTA_BOX_BUILDS_DIR:-$BASE_DIR/data/builds}"
readonly SNAPSHOT_DB="${OTA_BOX_SNAPSHOT_DB:-$BASE_DIR/backups/snapshot/db/ota-box.sqlite3}"
readonly LOCK_FILE="${OTA_BOX_BACKUP_LOCK:-$BASE_DIR/state/backup.lock}"
readonly NOTIFY_BIN="${OTA_BOX_NOTIFY_BIN:-/usr/local/sbin/ota-box-notify}"
readonly RESTIC_BIN="${OTA_BOX_RESTIC_BIN:-restic}"
readonly SQLITE_BIN="${OTA_BOX_SQLITE_BIN:-sqlite3}"
readonly APP_UID="${OTA_BOX_APP_UID:-10001}"

log() { echo "[ota-box-backup] $*"; }

fail() {
  log "ERROR: $*"
  "$NOTIFY_BIN" "バックアップに失敗しました" "$*" >/dev/null 2>&1 || true
  exit 1
}

# Read KEY=VALUE lines from the host .env without sourcing it.
host_env_value() {
  [ -f "$HOST_ENV" ] || return 0
  sed -n "s/^$1=//p" "$HOST_ENV" | tail -n 1
}

for key in RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID \
           AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION BACKUP_PING_URL; do
  value="$(host_env_value "$key")"
  if [ -n "$value" ] && [ -z "${!key:-}" ]; then
    export "$key=$value"
  fi
done

mkdir -p "$(dirname "$LOCK_FILE")" || fail "state ディレクトリを作れません"
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
  log "another backup is running; skipping"
  exit 0
fi

command -v "$RESTIC_BIN" >/dev/null 2>&1 || fail "restic が見つかりません"
command -v "$SQLITE_BIN" >/dev/null 2>&1 || fail "sqlite3 が見つかりません"
[ -n "${RESTIC_REPOSITORY:-}" ] || fail "RESTIC_REPOSITORY が .env にありません"
[ -n "${RESTIC_PASSWORD:-}" ] || fail "RESTIC_PASSWORD が .env にありません"
[ -f "$DB_FILE" ] || fail "DB ファイルがありません: $DB_FILE"
[ -d "$BUILDS_DIR" ] || fail "ビルド保存ディレクトリがありません: $BUILDS_DIR"

mkdir -p "$(dirname "$SNAPSHOT_DB")" || fail "スナップショット置き場を作れません"
snapshot_tmp="$SNAPSHOT_DB.tmp"
rm -f "$snapshot_tmp"

# Online backup, never a plain copy of the live database file. Run as
# the API user so the snapshot stays readable by the same owner.
if [ "$(id -u)" = "0" ] && [ -n "$APP_UID" ]; then
  chown "$APP_UID:$APP_UID" "$(dirname "$SNAPSHOT_DB")" 2>/dev/null || true
  setpriv --reuid="$APP_UID" --regid="$APP_UID" --clear-groups \
    "$SQLITE_BIN" "$DB_FILE" ".backup '$snapshot_tmp'" \
    || fail "SQLite のオンラインバックアップに失敗しました"
else
  "$SQLITE_BIN" "$DB_FILE" ".backup '$snapshot_tmp'" \
    || fail "SQLite のオンラインバックアップに失敗しました"
fi
mv "$snapshot_tmp" "$SNAPSHOT_DB" || fail "スナップショットの配置に失敗しました"

log "restic backup"
"$RESTIC_BIN" backup --tag ota-box \
  --exclude "$BUILDS_DIR/.tmp" \
  "$(dirname "$SNAPSHOT_DB")" "$BUILDS_DIR" \
  || fail "restic backup に失敗しました"

log "restic forget (daily 14 / weekly 4 / monthly 6)"
"$RESTIC_BIN" forget --tag ota-box \
  --keep-daily 14 --keep-weekly 4 --keep-monthly 6 --prune \
  || fail "restic forget に失敗しました"

if [ -n "${BACKUP_PING_URL:-}" ]; then
  # Dead man's switch: the external service alerts when this ping
  # stops arriving. A failed ping must not fail the backup itself.
  curl -fsS -m 10 "$BACKUP_PING_URL" >/dev/null 2>&1 \
    || log "warning: backup ping failed"
fi

log "backup completed"
