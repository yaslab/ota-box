#!/usr/bin/env bash
# Tests for the host-side shell scripts (backup / check / notify /
# reboot-check / deploy schema check), run in CI with shellcheck.
# Everything external (docker, restic, msmtp, the notify command) is
# replaced with mocks through the scripts' OTA_BOX_* overrides and PATH.
set -uo pipefail

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Keep the ambient environment from leaking into the scripts under test.
unset RESTIC_REPOSITORY RESTIC_PASSWORD AWS_ACCESS_KEY_ID \
  AWS_SECRET_ACCESS_KEY AWS_DEFAULT_REGION BACKUP_PING_URL \
  OTA_ALERT_EMAIL OTA_SMTP_FROM OTA_DOMAIN

pass=0
fail=0
ok() {
  pass=$((pass + 1))
  echo "ok - $1"
}
not_ok() {
  fail=$((fail + 1))
  echo "FAIL - $1" >&2
}
assert_eq() { # description expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else
    not_ok "$1 (expected [$2], got [$3])"
  fi
}
assert_contains() { # description file needle
  if grep -qF -- "$3" "$2" 2>/dev/null; then ok "$1"; else
    not_ok "$1 ([$3] not found in $2)"
  fi
}
assert_not_contains() { # description file needle
  if grep -qF -- "$3" "$2" 2>/dev/null; then
    not_ok "$1 ([$3] unexpectedly found in $2)"
  else
    ok "$1"
  fi
}

mockbin="$work/mockbin"
mkdir -p "$mockbin"

# Mock notify command: records "subject|body" lines.
export NOTIFY_LOG="$work/notify.log"
cat >"$mockbin/notify" <<'EOF'
#!/usr/bin/env bash
printf '%s|%s\n' "${1:-}" "${2:-}" >>"$NOTIFY_LOG"
EOF

# Mock msmtp: captures the mail on stdin.
export MSMTP_CAPTURE="$work/msmtp.capture"
cat >"$mockbin/msmtp" <<'EOF'
#!/usr/bin/env bash
cat >"$MSMTP_CAPTURE"
EOF

# Mock restic: records its arguments, fails when MOCK_RESTIC_EXIT is set.
export RESTIC_LOG="$work/restic.log"
cat >"$mockbin/restic" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$RESTIC_LOG"
exit "${MOCK_RESTIC_EXIT:-0}"
EOF

# Mock docker for the deploy script. The schema label comes from
# MOCK_SCHEMA_LABEL (MOCK_CURRENT_SCHEMA_LABEL for the previous image,
# whose digest starts with b); unset means the label is absent
# ("<no value>", which is what `docker image inspect` prints for a
# missing label). `compose exec ... wget` is the health check:
# MOCK_HEALTH_MODE=always-fail fails it, =unhealthy-new fails it only
# while the new digest (starting with a) is configured in
# $MOCK_COMPOSE_ENV. `compose up` optionally raises the database
# compatibility floor (MOCK_MIGRATE_FLOOR, applied to $MOCK_DB_FILE
# when the new digest is configured), modelling a migration applied
# by the new image before it fails its health check.
cat >"$mockbin/docker" <<'EOF'
#!/usr/bin/env bash
configured_digest() {
  if [ -n "${MOCK_COMPOSE_ENV:-}" ] && [ -f "$MOCK_COMPOSE_ENV" ]; then
    sed -n 's/^OTA_IMAGE_DIGEST=//p' "$MOCK_COMPOSE_ENV" | tail -n 1
  fi
}
case "${1:-} ${2:-}" in
  "image inspect")
    format=""
    prev=""
    last=""
    for arg in "$@"; do
      if [ "$prev" = "--format" ]; then format="$arg"; fi
      prev="$arg"
      last="$arg"
    done
    case "$format" in
      *schema-version*)
        case "$last" in
          *@sha256:b*) printf '%s\n' "${MOCK_CURRENT_SCHEMA_LABEL-<no value>}" ;;
          *) printf '%s\n' "${MOCK_SCHEMA_LABEL-<no value>}" ;;
        esac
        ;;
      *created*)
        case "$last" in
          *@sha256:b*) printf '%s\n' "${MOCK_CURRENT_CREATED:-2026-12-06T00:00:00Z}" ;;
          *) printf '%s\n' "${MOCK_CREATED:-2026-12-07T00:00:00Z}" ;;
        esac
        ;;
    esac
    ;;
  "image ls") ;;
  pull) exit "${MOCK_PULL_EXIT:-0}" ;;
  compose\ *)
    case " $* " in
      *" exec "*)
        case "${MOCK_HEALTH_MODE:-ok}" in
          always-fail) exit 1 ;;
          unhealthy-new)
            case "$(configured_digest)" in
              sha256:a*) exit 1 ;;
            esac
            ;;
        esac
        ;;
      *" up "*)
        if [ -n "${MOCK_MIGRATE_FLOOR:-}" ] && [ -n "${MOCK_DB_FILE:-}" ]; then
          case "$(configured_digest)" in
            sha256:a*)
              sqlite3 "$MOCK_DB_FILE" \
                "UPDATE schema_migrations SET min_compatible_version = $MOCK_MIGRATE_FLOOR;"
              ;;
          esac
        fi
        ;;
    esac
    ;;
  *) ;;
esac
exit 0
EOF

# Mock setpriv: drop its options and run the command as-is (the deploy
# script uses it to run sqlite3 as uid 10001; tests are not root).
cat >"$mockbin/setpriv" <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do
  case "$1" in
    --*) shift ;;
    *) break ;;
  esac
done
exec "$@"
EOF
chmod +x "$mockbin"/*
export PATH="$mockbin:$PATH"

reset_notify() { : >"$NOTIFY_LOG"; }

# --- ota-box-notify ----------------------------------------------------

notify_dir="$work/notify"
mkdir -p "$notify_dir"
printf 'OTA_ALERT_EMAIL=admin@example.com\nOTA_SMTP_FROM=OTA Box <no-reply@example.com>\n' \
  >"$notify_dir/monitoring.env"
: >"$notify_dir/msmtprc"
OTA_BOX_MONITORING_ENV="$notify_dir/monitoring.env" \
  OTA_BOX_MSMTPRC="$notify_dir/msmtprc" \
  OTA_BOX_MSMTP_BIN="$mockbin/msmtp" \
  "$repo_root/infra/monitoring/ota-box-notify.sh" \
  "バックアップに失敗しました" "本文です"
assert_eq "notify: exit status" 0 $?
assert_contains "notify: MIME-Version header" "$MSMTP_CAPTURE" "MIME-Version: 1.0"
assert_contains "notify: Content-Transfer-Encoding header" "$MSMTP_CAPTURE" \
  "Content-Transfer-Encoding: 8bit"
encoded_words="$(grep -o '=?UTF-8?B?[^?]*?=' "$MSMTP_CAPTURE")"
decoded=""
for word in $encoded_words; do
  if [ "${#word}" -gt 75 ]; then
    not_ok "notify: encoded-word within 75 characters (${#word})"
  fi
  decoded="$decoded$(printf '%s' "$word" | sed 's/^=?UTF-8?B?//; s/?=$//' | base64 -d)"
done
assert_eq "notify: Subject is RFC 2047 encoded" \
  "[OTA Box] バックアップに失敗しました" "$decoded"
assert_contains "notify: body is passed through" "$MSMTP_CAPTURE" "本文です"

rm -f "$MSMTP_CAPTURE"
OTA_BOX_MONITORING_ENV="$notify_dir/absent.env" \
  OTA_BOX_MSMTPRC="$notify_dir/absent-msmtprc" \
  OTA_BOX_MSMTP_BIN="$mockbin/msmtp" \
  "$repo_root/infra/monitoring/ota-box-notify.sh" "件名" "本文" 2>/dev/null
assert_eq "notify: unconfigured is a no-op success" 0 $?
if [ -e "$MSMTP_CAPTURE" ]; then
  not_ok "notify: unconfigured sends nothing"
else
  ok "notify: unconfigured sends nothing"
fi

# --- ota-box-check -----------------------------------------------------

run_check() { # disk_percent now_epoch
  OTA_BOX_MONITORING_ENV="$work/absent-monitoring.env" \
    OTA_DOMAIN="ota.example.com" \
    OTA_BOX_NOTIFY_BIN="$mockbin/notify" \
    OTA_BOX_CHECK_DF_PERCENT="$1" \
    OTA_BOX_TLS_NOT_BEFORE="@0" \
    OTA_BOX_TLS_NOT_AFTER="@34560000" \
    OTA_BOX_NOW_EPOCH="$2" \
    "$repo_root/infra/monitoring/ota-box-check.sh" >/dev/null 2>&1
}

# Certificate validity is 400 days (34560000s); a quarter remaining is
# now = 34560000 - 8640000 = 25920000. Exactly a quarter is not an alert.
reset_notify
run_check 80 25920000
assert_eq "check: disk at threshold and TLS at exactly 1/4 passes" 0 $?
assert_eq "check: no notification when passing" "" "$(cat "$NOTIFY_LOG")"

reset_notify
run_check 81 25920000
assert_eq "check: disk over threshold alerts" 1 $?
assert_contains "check: disk alert is notified" "$NOTIFY_LOG" "ディスク使用率"

reset_notify
run_check 10 25920001
assert_eq "check: TLS under 1/4 remaining alerts" 1 $?
assert_contains "check: TLS alert is notified" "$NOTIFY_LOG" "TLS 証明書"

reset_notify
OTA_BOX_MONITORING_ENV="$work/absent-monitoring.env" \
  OTA_DOMAIN="ota.example.com" \
  OTA_BOX_NOTIFY_BIN="$mockbin/notify" \
  OTA_BOX_CHECK_DF_PERCENT=10 \
  OTA_BOX_TLS_NOT_BEFORE="not a date" \
  OTA_BOX_TLS_NOT_AFTER="also not a date" \
  "$repo_root/infra/monitoring/ota-box-check.sh" >/dev/null 2>&1
assert_eq "check: unparsable TLS dates alert" 1 $?

# --- ota-box-reboot-check ----------------------------------------------

reboot_dir="$work/reboot"
mkdir -p "$reboot_dir"
run_reboot_check() { # now_epoch boot_id
  OTA_BOX_REBOOT_STATE="$reboot_dir/state" \
    OTA_BOX_REBOOT_REQUIRED="$reboot_dir/reboot-required" \
    OTA_BOX_NOTIFY_BIN="$mockbin/notify" \
    OTA_BOX_BOOT_ID="$2" \
    OTA_BOX_NOW_EPOCH="$1" \
    "$repo_root/infra/monitoring/ota-box-reboot-check.sh"
}

reset_notify
: >"$reboot_dir/reboot-required"
run_reboot_check 1000000 boot-a
assert_eq "reboot-check: pending reboot under 3 days is quiet" \
  "" "$(cat "$NOTIFY_LOG")"
run_reboot_check $((1000000 + 3 * 86400 - 1)) boot-a
assert_eq "reboot-check: still quiet just before 3 days" \
  "" "$(cat "$NOTIFY_LOG")"
run_reboot_check $((1000000 + 3 * 86400)) boot-a
assert_contains "reboot-check: pending reboot of 3 days alerts" \
  "$NOTIFY_LOG" "再起動待ち"
run_reboot_check $((1000000 + 4 * 86400)) boot-a
assert_eq "reboot-check: pending alert is sent only once" \
  1 "$(grep -c '再起動待ち' "$NOTIFY_LOG")"

reset_notify
rm -f "$reboot_dir/reboot-required"
run_reboot_check $((1000000 + 5 * 86400)) boot-b
assert_contains "reboot-check: a reboot is notified" \
  "$NOTIFY_LOG" "再起動が実行されました"

# --- ota-box-backup ----------------------------------------------------

backup_dir="$work/backup"
mkdir -p "$backup_dir/data/db" "$backup_dir/data/builds"
sqlite3 "$backup_dir/data/db/ota-box.sqlite3" "CREATE TABLE t (x);"
printf 'build file\n' >"$backup_dir/data/builds/app.ipa"
printf 'RESTIC_REPOSITORY=s3:example.invalid/bucket\nRESTIC_PASSWORD=test\n' \
  >"$backup_dir/.env"
run_backup() {
  OTA_BOX_BASE_DIR="$backup_dir" \
    OTA_BOX_NOTIFY_BIN="$mockbin/notify" \
    OTA_BOX_RESTIC_BIN="$mockbin/restic" \
    OTA_BOX_APP_UID="" \
    "$repo_root/infra/backup/ota-box-backup.sh" >/dev/null 2>&1
}

reset_notify
: >"$RESTIC_LOG"
run_backup
assert_eq "backup: exit status" 0 $?
if [ -f "$backup_dir/backups/snapshot/db/ota-box.sqlite3" ]; then
  ok "backup: SQLite snapshot is created"
else
  not_ok "backup: SQLite snapshot is created"
fi
assert_contains "backup: restic backup runs" "$RESTIC_LOG" "backup --tag ota-box"
assert_contains "backup: restic forget keeps GFS generations" "$RESTIC_LOG" \
  "forget --tag ota-box --keep-daily 14 --keep-weekly 4 --keep-monthly 6 --prune"

reset_notify
MOCK_RESTIC_EXIT=1 run_backup
assert_eq "backup: restic failure fails the backup" 1 $?
assert_contains "backup: failure is notified" "$NOTIFY_LOG" "バックアップに失敗"

# --- ota-box-deploy schema compatibility -------------------------------

digest="sha256:$(printf 'a%.0s' $(seq 1 64))"
current_digest="sha256:$(printf 'b%.0s' $(seq 1 64))"
setup_deploy() { # name
  deploy_base="$work/deploy-$1"
  mkdir -p "$deploy_base/compose" "$deploy_base/data/db" \
    "$deploy_base/state" "$deploy_base/backups/pre-deploy"
  : >"$deploy_base/.env"
  reset_notify
}
make_db() { # floor, or "empty" for a table with no rows, or "corrupt"
  case "$1" in
    corrupt) printf 'this is not a database\n' >"$deploy_base/data/db/ota-box.sqlite3" ;;
    empty)
      sqlite3 "$deploy_base/data/db/ota-box.sqlite3" \
        "CREATE TABLE schema_migrations (version INTEGER, min_compatible_version INTEGER);"
      ;;
    *)
      sqlite3 "$deploy_base/data/db/ota-box.sqlite3" \
        "CREATE TABLE schema_migrations (version INTEGER, min_compatible_version INTEGER);
         INSERT INTO schema_migrations VALUES (5, $1);"
      ;;
  esac
}
run_deploy() {
  OTA_BOX_BASE_DIR="$deploy_base" \
    OTA_BOX_NOTIFY_BIN="$mockbin/notify" \
    OTA_BOX_HEALTH_TIMEOUT=2 \
    MOCK_COMPOSE_ENV="$deploy_base/compose/.env" \
    MOCK_DB_FILE="$deploy_base/data/db/ota-box.sqlite3" \
    "$repo_root/infra/deploy/ota-box-deploy.sh" "$digest" >/dev/null 2>&1
}
set_current() {
  printf 'OTA_IMAGE_DIGEST=%s\n' "$current_digest" >"$deploy_base/compose/.env"
}
configured() {
  sed -n 's/^OTA_IMAGE_DIGEST=//p' "$deploy_base/compose/.env" | tail -n 1
}
setup_deploy label-missing
make_db 3
history="$deploy_base/state/deploy-history.tsv"
run_deploy
assert_eq "deploy: missing schema label is refused" 1 $?
assert_contains "deploy: refusal is recorded" "$history" "refused"
assert_contains "deploy: refusal is notified" "$NOTIFY_LOG" "デプロイに失敗"

setup_deploy label-invalid
make_db 3
MOCK_SCHEMA_LABEL="abc" run_deploy
assert_eq "deploy: invalid schema label is refused" 1 $?

setup_deploy label-too-old
make_db 3
MOCK_SCHEMA_LABEL=2 run_deploy
assert_eq "deploy: schema older than the floor is refused" 1 $?

setup_deploy label-ok
make_db 3
MOCK_SCHEMA_LABEL=3 run_deploy
assert_eq "deploy: schema at the floor deploys" 0 $?
history="$deploy_base/state/deploy-history.tsv"
assert_contains "deploy: success is recorded" "$history" "success"

setup_deploy db-corrupt
make_db corrupt
MOCK_SCHEMA_LABEL=5 run_deploy
assert_eq "deploy: unreadable database is refused, not skipped" 1 $?
assert_contains "deploy: unreadable database is notified" \
  "$NOTIFY_LOG" "デプロイに失敗"

setup_deploy db-absent
run_deploy
assert_eq "deploy: no database yet skips the schema check" 0 $?

setup_deploy db-empty
make_db empty
run_deploy
assert_eq "deploy: no migration record yet skips the schema check" 0 $?

# Health-check failure paths. The new image applies a migration that
# raises the floor to 5 before failing (MOCK_MIGRATE_FLOOR).
setup_deploy revert-ok
make_db 3
set_current
MOCK_SCHEMA_LABEL=5 MOCK_CURRENT_SCHEMA_LABEL=5 \
  MOCK_MIGRATE_FLOOR=5 MOCK_HEALTH_MODE=unhealthy-new run_deploy
assert_eq "deploy: unhealthy new image fails the deploy" 1 $?
assert_eq "deploy: compatible previous image is restored" \
  "$current_digest" "$(configured)"
assert_contains "deploy: revert is notified" "$NOTIFY_LOG" "reverted to"
history="$deploy_base/state/deploy-history.tsv"
assert_contains "deploy: failure is recorded" "$history" "failed"

setup_deploy revert-incompatible
make_db 3
set_current
MOCK_SCHEMA_LABEL=6 MOCK_CURRENT_SCHEMA_LABEL=5 \
  MOCK_MIGRATE_FLOOR=6 MOCK_HEALTH_MODE=unhealthy-new run_deploy
assert_eq "deploy: incompatible revert fails the deploy" 1 $?
assert_eq "deploy: incompatible previous image is not restored" \
  "$digest" "$(configured)"
assert_contains "deploy: non-revert is notified" "$NOTIFY_LOG" "NOT reverted"
assert_contains "deploy: distribution down is notified" \
  "$NOTIFY_LOG" "distribution is down"
assert_contains "deploy: restore playbook is named" \
  "$NOTIFY_LOG" "restore-db.yml"

setup_deploy revert-unhealthy
make_db 3
set_current
MOCK_SCHEMA_LABEL=5 MOCK_CURRENT_SCHEMA_LABEL=5 \
  MOCK_MIGRATE_FLOOR=5 MOCK_HEALTH_MODE=always-fail run_deploy
assert_eq "deploy: unhealthy revert fails the deploy" 1 $?
assert_eq "deploy: previous image stays configured" \
  "$current_digest" "$(configured)"
assert_contains "deploy: unhealthy revert is notified" \
  "$NOTIFY_LOG" "not healthy either"
assert_contains "deploy: restore playbook is named after unhealthy revert" \
  "$NOTIFY_LOG" "restore-db.yml"

setup_deploy no-previous
make_db 3
MOCK_SCHEMA_LABEL=5 MOCK_HEALTH_MODE=always-fail run_deploy
assert_eq "deploy: no previous image fails the deploy" 1 $?
assert_contains "deploy: no previous image is notified" \
  "$NOTIFY_LOG" "no previous image"

# --- Caddy access-log token redaction -----------------------------------
# Apply the regexp from the Caddyfile (RE2 syntax; sed -E needs the
# non-capturing groups rewritten) to representative URIs.
caddy_regexp="$(sed -n 's/.*request>uri regexp "\([^"]*\)".*/\1/p' \
  "$repo_root/infra/caddy/Caddyfile")"
caddy_sed_regexp="$(printf '%s' "$caddy_regexp" | sed 's/(?:/(/g')"
# Group 5 is the kept suffix; groups 2-4 are the (?:...) alternations
# that sed -E cannot express as non-capturing.
redact() { printf '%s' "$1" | sed -E "s#$caddy_sed_regexp#\\1***\\5#"; }
assert_eq "caddy log: page token is redacted" \
  "/d/***" "$(redact "/d/TOKEN")"
assert_eq "caddy log: page token query is dropped" \
  "/d/***" "$(redact "/d/TOKEN?x=1")"
assert_eq "caddy log: download token is redacted" \
  "/i/***/app.ipa" "$(redact "/i/TOKEN/app.ipa")"
assert_eq "caddy log: activation token is redacted" \
  "/auth/activate/***/confirm" "$(redact "/auth/activate/TOKEN/confirm")"
assert_eq "caddy log: distribution-pages token is redacted" \
  "/api/distribution-pages/***" "$(redact "/api/distribution-pages/TOKEN")"
assert_eq "caddy log: password-reset page token is redacted" \
  "/password-reset/***" "$(redact "/password-reset/TOKEN")"
assert_eq "caddy log: totp-reset page token is redacted" \
  "/totp-reset/***" "$(redact "/totp-reset/TOKEN")"
assert_eq "caddy log: activate page token is redacted" \
  "/activate/***" "$(redact "/activate/TOKEN")"
assert_eq "caddy log: auth password-reset token is redacted" \
  "/auth/password-reset/***" \
  "$(redact "/auth/password-reset/TOKEN")"
assert_eq "caddy log: auth totp-reset token is redacted" \
  "/auth/totp-reset/***/confirm" \
  "$(redact "/auth/totp-reset/TOKEN/confirm")"
assert_eq "caddy log: page token with suffix path is redacted" \
  "/d/***/releases/1/artifacts/2" \
  "$(redact "/d/TOKEN/releases/1/artifacts/2")"
assert_eq "caddy log: download token query is dropped" \
  "/i/***/app.ipa" "$(redact "/i/TOKEN/app.ipa?x=1")"
assert_eq "caddy log: tokenless auth path is kept" \
  "/auth/password-reset" "$(redact "/auth/password-reset")"
assert_eq "caddy log: page ID path is kept" \
  "/distribution/1" "$(redact "/distribution/1")"
assert_eq "caddy log: ordinary query is kept" \
  "/api/apps?x=1" "$(redact "/api/apps?x=1")"

echo
echo "shell tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
