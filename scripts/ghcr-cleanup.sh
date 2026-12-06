#!/usr/bin/env bash
# Deletes old OTA Box API image versions from GHCR (docs/spec.md §10; details
# in docs/design/infrastructure.md "GHCR の掃除"). Run on the admin's machine
# with a personal access token (classic) that has read:packages (to list
# versions) and delete:packages (to delete them); GitHub
# Packages does not accept fine-grained tokens. It never goes on the VPS.
#
# Never deleted:
#   - the last 5 successful deploys in the VPS deploy history
#     (the rollback targets, including the running image)
#   - versions created after the running image (built, not yet deployed)
#   - untagged versions
#
# Usage:
#   ssh <vps> sudo cat /srv/ota-box/state/deploy-history.tsv > history.tsv
#   GHCR_TOKEN=... ./scripts/ghcr-cleanup.sh --history history.tsv [--apply]
# Dry-run by default; pass --apply to delete.
set -euo pipefail

readonly VERSIONS_URL=https://api.github.com/users/yaslab/packages/container/ota-box-api/versions
readonly ROLLBACK_WINDOW=5

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { echo "usage: GHCR_TOKEN=... $0 --history FILE [--apply]" >&2; exit "${1:-1}"; }

apply=false
history=""
while [ $# -gt 0 ]; do
  case "$1" in
    --apply) apply=true ;;
    --history) [ $# -ge 2 ] || usage; history="$2"; shift ;;
    -h|--help) usage 0 ;;
    *) usage ;;
  esac
  shift
done
[ -n "$history" ] || usage
[ -r "$history" ] || die "cannot read $history"
: "${GHCR_TOKEN:?GHCR_TOKEN is required}"
command -v jq >/dev/null || die "jq is required"

api() {
  curl -fsSL \
    -H "Authorization: Bearer ${GHCR_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "$@"
}

# Same rule as the deploy script's rollback window.
protected=$(awk -F'\t' '$5 == "success" { print $4 }' "$history" | tail -n "$ROLLBACK_WINDOW")
[ -n "$protected" ] || die "no successful deploy in $history; refusing to delete anything"
running=$(printf '%s\n' "$protected" | tail -n 1)

tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
page=1
while :; do
  batch=$(api "${VERSIONS_URL}?per_page=100&page=${page}")
  [ "$(jq 'length' <<<"$batch")" -gt 0 ] || break
  jq -c '.[]' <<<"$batch" >> "$tmp"
  page=$((page + 1))
done

total=$(jq -s 'length' "$tmp")
cutoff=$(jq -rs --arg d "$running" 'map(select(.name == $d))[0].created_at // empty' "$tmp")
[ -n "$cutoff" ] || die "the running image $running is not in GHCR; refusing to delete anything"

keep_json=$(printf '%s\n' "$protected" | jq -R . | jq -s .)
candidates=$(jq -rs --arg cutoff "$cutoff" --argjson keep "$keep_json" '
  map(select(
    ((.metadata.container.tags // []) | length) > 0
    and .created_at < $cutoff
    and (.name as $n | $keep | index([$n]) | not)
  ))
  | sort_by(.created_at)
  | .[]
  | [.id, .name, .created_at, (.metadata.container.tags | join(","))]
  | @tsv' "$tmp")

echo "Found ${total} versions. Running: ${running} (created ${cutoff})."
if [ -z "$candidates" ]; then
  echo "Nothing to delete."
  exit 0
fi

while IFS=$'\t' read -r id name created tags; do
  if [ "$apply" = true ]; then
    echo "Deleting ${tags} (${name}, created ${created})"
    api -X DELETE "${VERSIONS_URL}/${id}" >/dev/null
  else
    echo "Would delete ${tags} (${name}, created ${created}) [dry-run]"
  fi
done <<<"$candidates"
