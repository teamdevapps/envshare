#!/usr/bin/env bash
# Starts an image with its own Redis and REST proxy, the way compose.yml does, and checks that it
# serves the home page and that a secret can be stored, read once, and is then gone.
#   smoke.sh <image>
set -euo pipefail
image=${1:?image}
id=$$
net=envshare-smoke-$id
token=$(openssl rand -hex 16)
cleanup() {
  docker rm -f "envshare-smoke-app-$id" "envshare-smoke-srh-$id" "envshare-smoke-redis-$id" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker network create "$net" >/dev/null
docker run -d --name "envshare-smoke-redis-$id" --network "$net" --network-alias redis redis:7.4-alpine >/dev/null
docker run -d --name "envshare-smoke-srh-$id" --network "$net" --network-alias srh \
  -e SRH_MODE=env -e SRH_TOKEN="$token" -e SRH_CONNECTION_STRING=redis://redis:6379 hiett/serverless-redis-http:0.0.10 >/dev/null
docker run -d --name "envshare-smoke-app-$id" --network "$net" --init --read-only --tmpfs /tmp \
  --tmpfs /app/.next/cache:uid=1001,gid=1001 --cap-drop ALL --security-opt no-new-privileges -p 127.0.0.1::8080 \
  -e UPSTASH_REDIS_REST_URL=http://srh:80 -e UPSTASH_REDIS_REST_TOKEN="$token" "$image" >/dev/null
url=http://$(docker port "envshare-smoke-app-$id" 8080/tcp | head -1)

fail() { echo "FAILED: $1"; docker logs --tail 40 "envshare-smoke-app-$id"; docker logs --tail 20 "envshare-smoke-srh-$id"; exit 1; }
for _ in $(seq 1 40); do
  curl -fsS -o /dev/null "$url/" 2>/dev/null && break
  [ "$(docker inspect -f '{{.State.Running}}' "envshare-smoke-app-$id")" = true ] || break
  sleep 1
done
[[ $(curl -fsS "$url/") == *'Documents Encrypted'* ]] || fail "the home page"

# SRH can take a moment longer than the app to accept connections.
for _ in $(seq 1 20); do
  stored=$(curl -fsS -X POST -H 'content-type: application/json' "$url/api/v1/store" \
    -d '{"encrypted":"c2VjcmV0","iv":"aXY","reads":1,"ttl":60}' 2>/dev/null) && break
  sleep 1
done
secret=$(printf '%s' "${stored:-}" | sed -n 's/.*"id":"\([A-Za-z0-9]*\)".*/\1/p')
[ -n "$secret" ] || fail "storing a secret (got: ${stored:-nothing})"
[[ $(curl -fsS "$url/api/v1/load?id=$secret") == *'"encrypted":"c2VjcmV0"'* ]] || fail "reading the secret back"
[ "$(curl -s -o /dev/null -w '%{http_code}' "$url/api/v1/load?id=$secret")" = 404 ] || fail "a one-read secret should be gone after it is read"
[ "$(docker exec "envshare-smoke-app-$id" id -u)" = 1001 ] || fail "it should not run as root"
echo "OK: $image"
