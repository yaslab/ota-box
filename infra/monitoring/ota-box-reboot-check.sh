#!/usr/bin/env bash
# Reboot notifications (docs/spec.md §4, docs/design/infrastructure.md):
# mail when an automatic reboot has happened, and mail when a pending
# reboot has been waiting for days. Installed to
# /usr/local/sbin/ota-box-reboot-check, run at boot and daily.
set -uo pipefail

readonly BASE_DIR="${OTA_BOX_BASE_DIR:-/srv/ota-box}"
readonly STATE_FILE="${OTA_BOX_REBOOT_STATE:-$BASE_DIR/state/reboot-check.state}"
readonly REBOOT_REQUIRED="${OTA_BOX_REBOOT_REQUIRED:-/var/run/reboot-required}"
readonly NOTIFY_BIN="${OTA_BOX_NOTIFY_BIN:-/usr/local/sbin/ota-box-notify}"
readonly PENDING_ALERT_DAYS="${OTA_BOX_REBOOT_PENDING_DAYS:-3}"

boot_id="${OTA_BOX_BOOT_ID:-}"
if [ -z "$boot_id" ] && [ -r /proc/sys/kernel/random/boot_id ]; then
  boot_id="$(cat /proc/sys/kernel/random/boot_id)"
fi
now_epoch="${OTA_BOX_NOW_EPOCH:-$(date +%s)}"

prev_boot_id=""
pending_since=""
pending_alerted=""
if [ -f "$STATE_FILE" ]; then
  prev_boot_id="$(sed -n 's/^boot_id=//p' "$STATE_FILE" | tail -n 1)"
  pending_since="$(sed -n 's/^pending_since=//p' "$STATE_FILE" | tail -n 1)"
  pending_alerted="$(sed -n 's/^pending_alerted=//p' "$STATE_FILE" | tail -n 1)"
fi

mkdir -p "$(dirname "$STATE_FILE")"

if [ -e "$REBOOT_REQUIRED" ]; then
  if [ -z "$pending_since" ]; then
    pending_since="$now_epoch"
    pending_alerted=""
  fi
  age_seconds=$((now_epoch - pending_since))
  if [ "$age_seconds" -ge $((PENDING_ALERT_DAYS * 86400)) ] && [ "$pending_alerted" != "1" ]; then
    "$NOTIFY_BIN" "再起動待ちが ${PENDING_ALERT_DAYS} 日以上続いています" \
      "/var/run/reboot-required が ${PENDING_ALERT_DAYS} 日以上残っています。自動再起動が実行されていない可能性があります。" \
      >/dev/null 2>&1 || true
    pending_alerted="1"
  fi
else
  if [ -n "$prev_boot_id" ] && [ -n "$boot_id" ] && [ "$prev_boot_id" != "$boot_id" ]; then
    "$NOTIFY_BIN" "再起動が実行されました" \
      "ホストの再起動を検出しました（boot_id が変わり、再起動待ちはありません）。" \
      >/dev/null 2>&1 || true
  fi
  pending_since=""
  pending_alerted=""
fi

{
  printf 'boot_id=%s\n' "$boot_id"
  printf 'pending_since=%s\n' "$pending_since"
  printf 'pending_alerted=%s\n' "$pending_alerted"
} >"$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
