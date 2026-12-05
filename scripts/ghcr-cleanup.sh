#!/usr/bin/env bash
# Deletes old OTA Box container image versions from GHCR, keeping the most
# recent N (default 20). Requires a token with delete:packages permission,
# provided via GHCR_TOKEN. Dry-run by default; pass --apply to delete.
#
# Usage: GHCR_TOKEN=... ./scripts/ghcr-cleanup.sh [--apply] [keep-count]
set -euo pipefail

KEEP="${2:-20}"
APPLY="false"
[ "${1:-}" = "--apply" ] && APPLY="true"

: "${GHCR_TOKEN:?GHCR_TOKEN is required}"

versions=$(curl -sSL -H "Authorization: Bearer ${GHCR_TOKEN}" \
  -H "Accept: application/vnd.github+json" \
  "https://api.github.com/users/yaslab/packages/container/ota-box-api/versions?per_page=100")

count=$(echo "$versions" | jq 'length')
echo "Found ${count} versions; keeping the newest ${KEEP}."

echo "$versions" | jq -r ".[${KEEP}:][] | .id" | while read -r id; do
  if [ "$APPLY" = "true" ]; then
    echo "Deleting version ${id}"
    curl -sSL -X DELETE -H "Authorization: Bearer ${GHCR_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com/users/yaslab/packages/container/ota-box-api/versions/${id}"
  else
    echo "Would delete version ${id} (dry-run)"
  fi
done
