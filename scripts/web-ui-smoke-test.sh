#!/usr/bin/env bash
# Web UI smoke test against a container image of the API server
# (docs/design/infrastructure.md "Web UI のスモークテスト").
#
# Boots the image with a throwaway database, creates an admin account
# with `ota-box create-admin` (mail is not configured, so it prints the
# activation URL), and runs the Playwright test in
# tools/web-ui-smoke-test against it. The container is removed
# afterwards; its log is printed when the test fails.
#
# Usage: scripts/web-ui-smoke-test.sh <image> [playwright test options...]
# Needs Docker, Node.js and the test's dependencies:
#   (cd tools/web-ui-smoke-test && npm ci && npx playwright install chromium)
# OTA_BOX_SMOKE_PORT changes the host port (default 8080).
set -euo pipefail

image=${1:?"usage: $0 <image> [playwright test options...]"}
shift
port=${OTA_BOX_SMOKE_PORT:-8080}
name=ota-box-web-ui-smoke
base_url="http://localhost:$port"
admin_email=smoke-admin@example.com
root=$(cd "$(dirname "$0")/.." && pwd)

docker rm -f "$name" > /dev/null 2>&1 || true
# PUBLIC_BASE_URL must be the URL the browser uses: the CSRF check
# compares the Origin header with it.
docker run -d --name "$name" -p "127.0.0.1:$port:8080" \
  -e MASTER_KEY="$(head -c 32 /dev/urandom | base64)" \
  -e PUBLIC_BASE_URL="$base_url" \
  "$image" > /dev/null

status=1
cleanup() {
  if [ "$status" -ne 0 ]; then
    echo "--- server log ---"
    docker logs "$name" 2>&1 || true
  fi
  docker rm -f "$name" > /dev/null 2>&1 || true
}
trap cleanup EXIT

ok=""
for _ in $(seq 1 30); do
  if curl -fs "$base_url/healthz" > /dev/null; then
    ok=1
    break
  fi
  sleep 1
done
if [ -z "$ok" ]; then
  echo "The server did not become healthy" >&2
  exit 1
fi

output=$(docker exec "$name" /app/ota-box create-admin --email "$admin_email" --name "Smoke Admin")
activation_url=$(printf '%s\n' "$output" | sed -n 's/^.*Activation URL: \(.*\)$/\1/p')
if [ -z "$activation_url" ]; then
  echo "No activation URL in the create-admin output:" >&2
  printf '%s\n' "$output" >&2
  exit 1
fi

cd "$root/tools/web-ui-smoke-test"
OTA_BOX_BASE_URL="$base_url" \
  OTA_BOX_ACTIVATION_URL="$activation_url" \
  OTA_BOX_ADMIN_EMAIL="$admin_email" \
  npx playwright test "$@"
status=0
