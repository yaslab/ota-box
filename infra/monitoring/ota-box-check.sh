#!/usr/bin/env bash
# Daily host checks (docs/spec.md §10, docs/design/infrastructure.md):
# disk usage of the filesystem holding the builds, and the remaining
# TLS certificate lifetime. Installed to /usr/local/sbin/ota-box-check
# and run by ota-box-check.timer.
set -uo pipefail

readonly BASE_DIR="${OTA_BOX_BASE_DIR:-/srv/ota-box}"
readonly MONITORING_ENV="${OTA_BOX_MONITORING_ENV:-$BASE_DIR/monitoring.env}"
readonly BUILDS_DIR="${OTA_BOX_BUILDS_DIR:-$BASE_DIR/data/builds}"
readonly NOTIFY_BIN="${OTA_BOX_NOTIFY_BIN:-/usr/local/sbin/ota-box-notify}"
readonly DISK_THRESHOLD="${OTA_BOX_DISK_THRESHOLD:-80}"

domain=""
if [ -f "$MONITORING_ENV" ]; then
  domain="$(sed -n 's/^OTA_DOMAIN=//p' "$MONITORING_ENV" | tail -n 1)"
fi
domain="${OTA_DOMAIN:-$domain}"

alerts=""

# Disk: usage percent of the filesystem containing the builds.
disk_percent="${OTA_BOX_CHECK_DF_PERCENT:-}"
if [ -z "$disk_percent" ]; then
  disk_percent="$(df -P "$BUILDS_DIR" 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}')"
fi
if [ -z "$disk_percent" ]; then
  alerts="${alerts}ディスク使用率を取得できませんでした（$BUILDS_DIR）。
"
elif [ "$disk_percent" -gt "$DISK_THRESHOLD" ] 2>/dev/null; then
  alerts="${alerts}ディスク使用率が ${disk_percent}% で、しきい値 ${DISK_THRESHOLD}% を超えています（$BUILDS_DIR）。
"
fi

# TLS: alert when less than a quarter of the total validity remains
# (Caddy renews at one third, so this means renewal is failing).
if [ -n "$domain" ]; then
  not_before="${OTA_BOX_TLS_NOT_BEFORE:-}"
  not_after="${OTA_BOX_TLS_NOT_AFTER:-}"
  if [ -z "$not_before" ] || [ -z "$not_after" ]; then
    dates="$(echo | openssl s_client -connect "$domain:443" -servername "$domain" 2>/dev/null \
      | openssl x509 -noout -dates 2>/dev/null)"
    not_before="$(printf '%s\n' "$dates" | sed -n 's/^notBefore=//p')"
    not_after="$(printf '%s\n' "$dates" | sed -n 's/^notAfter=//p')"
  fi
  if [ -z "$not_before" ] || [ -z "$not_after" ]; then
    alerts="${alerts}TLS 証明書を取得できませんでした（$domain:443）。
"
  else
    start_epoch="$(date -d "$not_before" +%s 2>/dev/null)"
    end_epoch="$(date -d "$not_after" +%s 2>/dev/null)"
    now_epoch="${OTA_BOX_NOW_EPOCH:-$(date +%s)}"
    if [ -z "$start_epoch" ] || [ -z "$end_epoch" ] || [ "$end_epoch" -le "$start_epoch" ]; then
      alerts="${alerts}TLS 証明書の日付を解釈できませんでした（$domain）。
"
    else
      total=$((end_epoch - start_epoch))
      remaining=$((end_epoch - now_epoch))
      if [ $((remaining * 4)) -lt "$total" ]; then
        alerts="${alerts}TLS 証明書の残り期間が有効期間の 1/4 未満です（$domain、有効期限 $not_after）。Caddy の更新が失敗している可能性があります。
"
      fi
    fi
  fi
fi

if [ -n "$alerts" ]; then
  echo "[ota-box-check] $alerts" >&2
  "$NOTIFY_BIN" "監視チェックで異常を検出しました" "$alerts" >/dev/null 2>&1 || true
  exit 1
fi

echo "[ota-box-check] disk and TLS checks passed"
