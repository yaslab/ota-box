#!/usr/bin/env bash
# Swaps the API server image on the VPS (docs/spec.md §4, step 5 of the
# deploy flow; details in docs/design/infrastructure.md "デプロイスクリプト").
# Installed by Ansible as /usr/local/sbin/ota-box-deploy and run as root.
#
# Usage: ota-box-deploy sha256:<64 hex digits> [--rollback]
#
# Not yet implemented (see docs/plan/implementation-plan.md):
#   - artifact attestation verification (phase 1.5)
set -euo pipefail
umask 077

# Overridable for the shell tests (infra/tests/); production uses the
# default. The script runs as root from Ansible, so the environment is
# already trusted (OTA_BOX_NOTIFY_BIN below is overridable the same way).
readonly BASE_DIR="${OTA_BOX_BASE_DIR:-/srv/ota-box}"
readonly COMPOSE_DIR="$BASE_DIR/compose"
readonly IMAGE_ENV="$COMPOSE_DIR/.env"
readonly HOST_ENV="$BASE_DIR/.env"
readonly STATE_DIR="$BASE_DIR/state"
readonly HISTORY="$STATE_DIR/deploy-history.tsv"
readonly LOCK="$STATE_DIR/deploy.lock"
readonly DB_FILE="$BASE_DIR/data/db/ota-box.sqlite3"
readonly BACKUP_DIR="$BASE_DIR/backups/pre-deploy"
readonly IMAGE_REPO=ghcr.io/yaslab/ota-box-api
readonly APP_UID=10001
readonly BACKUP_KEEP=5
readonly ROLLBACK_WINDOW=5
# Overridable for the shell tests; production waits 60 seconds.
readonly HEALTH_TIMEOUT="${OTA_BOX_HEALTH_TIMEOUT:-60}"
readonly NOTIFY_BIN="${OTA_BOX_NOTIFY_BIN:-/usr/local/sbin/ota-box-notify}"
readonly SCHEMA_LABEL="io.github.yaslab.ota-box.schema-version"

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
usage() { die "usage: ota-box-deploy sha256:<64 hex digits> [--rollback]"; }

# --- Arguments -------------------------------------------------------------

digest=""
mode=deploy
for arg in "$@"; do
  case "$arg" in
    --rollback) mode=rollback ;;
    sha256:*) [ -z "$digest" ] || usage; digest="$arg" ;;
    *) usage ;;
  esac
done
[[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || usage

# --- Helpers ---------------------------------------------------------------

compose() {
  docker compose --project-directory "$COMPOSE_DIR" \
    -f "$COMPOSE_DIR/docker-compose.yml" "$@"
}

# Reads KEY=VALUE from the host .env without sourcing it as shell.
host_env() {
  sed -n "s/^$1=//p" "$HOST_ENV" | tail -n 1
}

current_digest() {
  if [ -f "$IMAGE_ENV" ]; then
    sed -n 's/^OTA_IMAGE_DIGEST=//p' "$IMAGE_ENV" | tail -n 1
  fi
}

write_digest() {
  local tmp
  tmp=$(mktemp "$COMPOSE_DIR/.env.XXXXXX") || return 1
  printf 'OTA_IMAGE_DIGEST=%s\n' "$1" > "$tmp" || return 1
  chmod 0644 "$tmp" || return 1
  mv -f "$tmp" "$IMAGE_ENV"
}

# Build date from the image label set by CI (UTC, ISO 8601), or empty.
build_date() {
  local value
  value=$(docker image inspect \
    --format '{{ index .Config.Labels "org.opencontainers.image.created" }}' \
    "$IMAGE_REPO@$1" 2>/dev/null || true)
  if [[ "$value" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
    printf '%s' "$value"
  fi
}

# Digests that a rollback may target: the newest successful deploys.
rollback_targets() {
  [ -f "$HISTORY" ] || return 0
  awk -F'\t' '$5 == "success" { print $4 }' "$HISTORY" | tail -n "$ROLLBACK_WINDOW"
}

record() {
  printf '%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    "$mode" "${current:--}" "$digest" "$1" >> "$HISTORY"
}

notify_failure() {
  # Mail problems must not change the deploy result (step 7).
  "$NOTIFY_BIN" "デプロイに失敗しました" "$*" >/dev/null 2>&1 || true
}

refuse() { record refused; notify_failure "$*"; die "$*"; }

# Schema version recorded by CI as an image label, or empty.
image_schema_version() {
  docker image inspect \
    --format "{{ index .Config.Labels \"$SCHEMA_LABEL\" }}" \
    "$IMAGE_REPO@$1" 2>/dev/null || true
}

# Compatibility floor recorded in the database. Prints the floor, or
# nothing when there is no database file / no migration record yet
# (first deploy) -- the only two cases where the check may be skipped.
# A database that exists but cannot be read (corrupt file, missing
# table, missing sqlite3) is an error: silently skipping the check
# would let an incompatible image replace a working one.
db_min_compatible_version() {
  [ -f "$DB_FILE" ] || return 0
  sqlite3 -readonly -batch "$DB_FILE" \
    "SELECT min_compatible_version FROM schema_migrations ORDER BY version DESC LIMIT 1;"
}

# Prints why the given image cannot run against the current database
# and returns 1, or returns 0 when it can. Used both before switching
# to a new image and before reverting to the previous one: the new
# image may have applied a migration that raised the floor, in which
# case reverting would leave an incompatible image running while the
# notification claims the deploy was reverted (docs/spec.md §4).
schema_compatibility_problem() {
  local floor image_version
  if ! floor=$(db_min_compatible_version); then
    printf 'Could not read the schema compatibility floor from %s' "$DB_FILE"
    return 1
  fi
  [ -n "$floor" ] || return 0
  if ! [[ "$floor" =~ ^[0-9]+$ ]]; then
    printf "The database compatibility floor '%s' is not a number" "$floor"
    return 1
  fi
  image_version=$(image_schema_version "$1")
  if ! [[ "$image_version" =~ ^[0-9]+$ ]]; then
    printf 'The image %s has no valid %s label, and the database requires schema >= %s' \
      "$1" "$SCHEMA_LABEL" "$floor"
    return 1
  fi
  if [ "$image_version" -lt "$floor" ]; then
    printf 'The image %s schema version %s is older than the database compatibility floor %s' \
      "$1" "$image_version" "$floor"
    return 1
  fi
  return 0
}

check_schema_compatibility() {
  local problem
  if ! problem=$(schema_compatibility_problem "$digest"); then
    refuse "$problem; refusing to switch."
  fi
}

# Recovery when reverting is impossible or does not help: restore the
# pre-deploy backup and start the previous image with the Ansible
# playbook (docs/spec.md §4 item 8).
restore_hint() {
  printf 'Recovery: run the Ansible playbook infra/ansible/playbooks/restore-db.yml to restore the database from the pre-deploy backup in %s and start the previous image. Data written after that backup will be lost.' \
    "$BACKUP_DIR"
}

backup_db() {
  if [ ! -f "$DB_FILE" ]; then
    log "No database yet; skipping the pre-deploy backup."
    return 0
  fi
  local out
  out="$BACKUP_DIR/ota-box-$(date -u +%Y%m%dT%H%M%SZ).sqlite3"
  # Run as the container's user so sqlite3 never creates root-owned -wal or
  # -shm files that the API server could not open afterwards.
  # Called from an `||` list, where `set -e` does not apply: check each step.
  setpriv --reuid="$APP_UID" --regid="$APP_UID" --clear-groups \
    sqlite3 "$DB_FILE" ".backup '$out'" || return 1
  log "Backed up the database to $out"
  find "$BACKUP_DIR" -maxdepth 1 -name 'ota-box-*.sqlite3' -type f -print \
    | sort -r | tail -n +"$((BACKUP_KEEP + 1))" | xargs -r rm -f --
}

# Prints the container states after a failed health check. The check goes
# through the Caddy container, so a stopped Caddy fails it even when the API
# server is fine; say which one it was.
report_containers() {
  if compose ps --status running --services 2>/dev/null | grep -qx caddy; then
    log "Caddy was running, so the API server did not answer /healthz."
  else
    log "Caddy was not running; the health check goes through it, so the API server may be fine."
  fi
  compose ps -a >&2 || true
}

healthy() {
  local waited=0
  while [ "$waited" -lt "$HEALTH_TIMEOUT" ]; do
    # The API port is not published on the host; ask from the Caddy
    # container, whose image ships busybox wget.
    if compose exec -T caddy wget -q -T 2 -O /dev/null http://api:8080/healthz 2>/dev/null; then
      return 0
    fi
    sleep 2
    waited=$((waited + 2))
  done
  return 1
}

switch_to() {
  write_digest "$1" || return 1
  compose up -d || return 1
}

prune_images() {
  local keep
  keep=$(rollback_targets)
  docker image ls --digests --format '{{.Digest}}' "$IMAGE_REPO" | sort -u |
    while read -r d; do
      [ "$d" = "<none>" ] && continue
      if ! printf '%s\n' "$keep" | grep -qxF "$d"; then
        if docker image rm "$IMAGE_REPO@$d" >/dev/null 2>&1; then
          log "Removed old local image $d" || true
        fi
      fi
    done
}

# --- Main ------------------------------------------------------------------

mkdir -p "$STATE_DIR"
exec 9> "$LOCK"
flock -n 9 || die "Another deploy is running."

current=$(current_digest)
if [ "$digest" = "$current" ]; then
  log "$digest is already running; nothing to do."
  exit 0
fi

if [ "$mode" = rollback ] && ! rollback_targets | grep -qxF "$digest"; then
  refuse "$digest is not among the last $ROLLBACK_WINDOW successful deploys; rollback refused."
fi

# Credentials are optional while the package is public. When set, log in
# only for the pull and log out again, so the token is not left in
# /root/.docker/config.json (docs/design/infrastructure.md).
user=""
token=""
if [ -f "$HOST_ENV" ]; then
  user=$(host_env GHCR_USERNAME)
  token=$(host_env GHCR_TOKEN)
fi
logged_in=false
if [ -n "$user" ] && [ -n "$token" ]; then
  printf '%s' "$token" | docker login ghcr.io -u "$user" --password-stdin >/dev/null \
    || refuse "Could not log in to GHCR."
  logged_in=true
elif [ -n "$user" ] || [ -n "$token" ]; then
  refuse "Set both GHCR_USERNAME and GHCR_TOKEN in $HOST_ENV, or neither."
fi
unset token

log "Pulling $IMAGE_REPO@$digest"
pulled=true
docker pull -q "$IMAGE_REPO@$digest" >/dev/null || pulled=false
if [ "$logged_in" = true ]; then
  docker logout ghcr.io >/dev/null 2>&1 || log "WARNING: docker logout ghcr.io failed."
fi
[ "$pulled" = true ] || refuse "Could not pull $IMAGE_REPO@$digest."

new_date=$(build_date "$digest")
[ -n "$new_date" ] || refuse "The image has no valid org.opencontainers.image.created label."
if [ "$mode" = deploy ] && [ -n "$current" ]; then
  current_date=$(build_date "$current")
  if [ -n "$current_date" ] && [[ "$new_date" < "$current_date" ]]; then
    refuse "The image was built at $new_date, before the running one ($current_date). Pass --rollback to go back."
  fi
fi

check_schema_compatibility

backup_db || refuse "The pre-deploy database backup failed."

log "Switching ${current:-<none>} -> $digest ($mode)"
if switch_to "$digest" && healthy; then
  record success
  log "Deployed $digest."
  prune_images
  compose ps >&2
  exit 0
fi

report_containers
if [ -n "$current" ]; then
  # The new image may have raised the compatibility floor by applying
  # a migration before failing; only revert when the previous image
  # can still run against the current database.
  if ! problem=$(schema_compatibility_problem "$current"); then
    record failed
    notify_failure "Deploy of $digest failed its health check and was NOT reverted to $current: $problem. The new image remains configured, so distribution is down. $(restore_hint)"
    die "Deploy of $digest failed its health check and was not reverted to $current: $problem. Distribution is down. $(restore_hint)"
  fi
  log "The new image did not start or failed its health check; switching back to $current."
  switch_to "$current" || true
  record failed
  if healthy; then
    notify_failure "Deploy of $digest failed its health check; reverted to $current."
    die "Deploy of $digest failed its health check; reverted to $current."
  fi
  report_containers
  notify_failure "Deploy of $digest failed and $current is not healthy either. Distribution is down. $(restore_hint)"
  die "Deploy of $digest failed and $current is not healthy either. Distribution is down. $(restore_hint)"
fi
record failed
notify_failure "Deploy of $digest failed its health check and there is no previous image to revert to."
die "Deploy of $digest failed its health check and there is no previous image to revert to."
