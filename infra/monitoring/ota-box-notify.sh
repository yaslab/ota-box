#!/usr/bin/env bash
# Sends a host-side alert mail through msmtp (docs/spec.md §4/§10,
# docs/design/infrastructure.md). Usage:
#   ota-box-notify "subject" "body"
# When the alert address or msmtp is not configured this is a no-op
# success, so callers never fail just because mail is not set up yet.
set -uo pipefail

readonly BASE_DIR="${OTA_BOX_BASE_DIR:-/srv/ota-box}"
readonly MONITORING_ENV="${OTA_BOX_MONITORING_ENV:-$BASE_DIR/monitoring.env}"
readonly MSMTP_BIN="${OTA_BOX_MSMTP_BIN:-msmtp}"
readonly MSMTPRC="${OTA_BOX_MSMTPRC:-/etc/msmtprc}"

subject="${1:-OTA Box notification}"
body="${2:-}"
# A subject must stay one header line even if a caller passes newlines.
subject="$(printf '%s' "$subject" | tr -d '\r\n')"

alert_email=""
smtp_from=""
if [ -f "$MONITORING_ENV" ]; then
  alert_email="$(sed -n 's/^OTA_ALERT_EMAIL=//p' "$MONITORING_ENV" | tail -n 1)"
  smtp_from="$(sed -n 's/^OTA_SMTP_FROM=//p' "$MONITORING_ENV" | tail -n 1)"
fi
alert_email="${OTA_ALERT_EMAIL:-$alert_email}"
smtp_from="${OTA_SMTP_FROM:-$smtp_from}"

if [ -z "$alert_email" ] || [ ! -f "$MSMTPRC" ] || ! command -v "$MSMTP_BIN" >/dev/null 2>&1; then
  echo "ota-box-notify: mail is not configured; skipping: $subject" >&2
  exit 0
fi

{
  if [ -n "$smtp_from" ]; then
    printf 'From: %s\n' "$smtp_from"
  fi
  printf 'To: %s\n' "$alert_email"
  # RFC 2047 encoded-words: the subject is Japanese, and relays or mail
  # clients may garble or reject a raw 8-bit Subject header. One
  # encoded-word is at most 75 characters, so the subject is split
  # into 11-character chunks (at most 44 bytes each, 72 characters
  # encoded) joined by folding whitespace, which decoders ignore
  # between encoded-words.
  subject_text="[OTA Box] $subject"
  encoded_subject=""
  # Bash substring expansion counts characters in a multibyte locale;
  # cut would split UTF-8 sequences byte-wise.
  export LC_ALL=C.UTF-8
  while [ -n "$subject_text" ]; do
    chunk="${subject_text:0:11}"
    subject_text="${subject_text:11}"
    word="=?UTF-8?B?$(printf '%s' "$chunk" | base64 -w0)?="
    if [ -z "$encoded_subject" ]; then
      encoded_subject="$word"
    else
      encoded_subject="$encoded_subject
 $word"
    fi
  done
  printf 'Subject: %s\n' "$encoded_subject"
  printf 'MIME-Version: 1.0\n'
  printf 'Content-Type: text/plain; charset=utf-8\n'
  printf 'Content-Transfer-Encoding: 8bit\n'
  printf '\n'
  printf '%s\n' "$body"
} | "$MSMTP_BIN" --file="$MSMTPRC" "$alert_email"
