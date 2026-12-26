#!/usr/bin/env bash
# Starts the image in front of stub frontend and backend upstreams and checks where each
# route ends up, also after the upstreams were recreated. The stubs run the image under
# test with their own config, so no other image is pulled.
# Usage: scripts/smoke-test-image.sh <image>
set -euo pipefail

image="${1:?usage: $0 <image>}"
network="proxy-smoke-$$"
tmp=$(mktemp -d)
containers=()

cleanup() {
  if [ "${#containers[@]}" -gt 0 ]; then
    docker rm -f "${containers[@]}" >/dev/null 2>&1 || true
  fi
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

fail() {
  echo "FAIL $*" >&2
  if [ -n "${proxy:-}" ]; then
    docker logs "$proxy" >&2 || true
  fi
  exit 1
}

# stub <name>: an upstream reachable as <name> on ports 80 and 8080 that answers every
# request with its own name and the request details the proxy is responsible for.
stub() {
  local name=$1 id
  cat >"$tmp/$name.conf" <<EOF
events {}
http {
  server {
    listen 80;
    listen 8080;
    location / {
      default_type text/plain;
      return 200 "$name uri=\$request_uri upgrade=\$http_upgrade connection=\$http_connection for=\$http_x_forwarded_for proto=\$http_x_forwarded_proto port=\$http_x_forwarded_port forwarded=\$http_forwarded\n";
    }
  }
}
EOF
  id=$(docker create --network "$network" --network-alias "$name" --name "$network-$name" \
    --entrypoint nginx "$image" -g 'daemon off;' -c /stub.conf)
  containers+=("$id")
  docker cp "$tmp/$name.conf" "$id:/stub.conf" >/dev/null
  docker start "$id" >/dev/null
}

# check <path> <expected status> [expected pattern in headers+body]
# Extra curl arguments can be given through CURL_ARGS.
check() {
  local path=$1 status=$2 pattern=${3:-} response
  # shellcheck disable=SC2086
  response=$(curl -s -D - ${CURL_ARGS:-} "$base$path" | tr -d '\r') || fail "$path: request failed"
  if ! head -n 1 <<<"$response" | grep -q " $status"; then
    fail "$path expected status $status, got $(head -n 1 <<<"$response")"
  fi
  if [ -n "$pattern" ] && ! grep -qE "$pattern" <<<"$response"; then
    fail "$path does not match '$pattern'"
  fi
  echo "ok   $path -> $status ${pattern:+($pattern)}"
}

docker network create "$network" >/dev/null

# start [env...]: the proxy under test, at $base once its own HEALTHCHECK passes
start() {
  local env=() setting
  for setting in "$@"; do env+=(-e "$setting"); done
  proxy=$(docker run -d --network "$network" -p 127.0.0.1::80 \
    -e DEBUG_MODE=false -e MAX_UPLOAD_SIZE_MB=1 "${env[@]}" "$image")
  containers+=("$proxy")
  base="http://127.0.0.1:$(docker port "$proxy" 80/tcp | head -n 1 | sed 's/.*://')"
  for _ in $(seq 1 50); do
    if [ "$(docker inspect -f '{{.State.Health.Status}}' "$proxy")" = healthy ]; then
      return
    fi
    sleep 0.2
  done
  fail "the proxy did not become healthy ($*)"
}

# reaches <upstream> <path>: waits until the proxy gets an answer from the upstream
reaches() {
  local name=$1 path=$2
  for _ in $(seq 1 75); do
    if curl -s -m 2 "$base$path" | grep -q "^$name "; then
      echo "ok   $path -> $name"
      return
    fi
    sleep 0.2
  done
  fail "$path does not reach the $name"
}

address() {
  docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"
}

# recreate <name>: replaces a stub by one with another address, as an update may do
recreate() {
  local name=$1 old
  old=$(address "$network-$name")
  docker rm -f "$network-$name" >/dev/null
  # Takes the freed address.
  containers+=("$(docker run -d --network "$network" --entrypoint sleep "$image" 600)")
  stub "$name"
  [ "$(address "$network-$name")" != "$old" ] || fail "the new $name got the address of the old one"
}

echo "== started before its upstreams"
start
check / 502
stub frontend
stub backend
reaches frontend /
reaches backend /api/v1/recipes

echo "== routing"
check / 200 '^frontend uri=/ '
check /app/weekly 200 '^frontend uri=/app/weekly '
check /login 200 '^frontend uri=/login '
check /recipe-images/1 200 '^frontend uri=/recipe-images/1 '
check '/api/v1/recipes?page=2' 200 '^backend uri=/api/v1/recipes\?page=2 '
check /admin/ 200 '^backend uri=/admin/ '
check /swagger-ui/index.html 200 '^backend uri=/swagger-ui/index.html '
check /v3/api-docs/ 200 '^backend uri=/v3/api-docs/ '

echo "== debug mode off"
check /h2-console/ 401

echo "== websocket"
CURL_ARGS="-H Upgrade:websocket -H Connection:Upgrade" \
  check /api/v1/shopping/live 200 '^backend uri=/api/v1/shopping/live upgrade=websocket connection=upgrade '
check /api/v1/shopping/live 200 '^backend uri=/api/v1/shopping/live upgrade= connection=close '

echo "== upload limit (MAX_UPLOAD_SIZE_MB=1)"
head -c 500000 /dev/zero >"$tmp/small"
head -c 2000000 /dev/zero >"$tmp/large"
# Without the empty Expect header curl waits for a "100 Continue", which check would read as
# the status line.
CURL_ARGS="-H Expect: --data-binary @$tmp/small" check /api/v1/recipe-images 200 '^backend '
CURL_ARGS="-H Expect: --data-binary @$tmp/large" check /api/v1/recipe-images 413

echo "== upstreams recreated with new addresses"
recreate frontend
recreate backend
reaches frontend /
reaches backend /api/v1/recipes

# forwarded <expected pattern> [curl arguments...]: what the backend is told about the visitor
forwarded() {
  local pattern=$1 line
  shift
  line=$(curl -s "$@" "$base/api/v1/x") || fail "forwarded: request failed"
  grep -qE "$pattern" <<<"$line" || fail "forwarded: '$line' does not match '$pattern'"
  echo "ok   forwarded ($pattern)"
}

# What a visitor sends to choose their address or scheme.
spoof=(-H 'X-Forwarded-For: 198.51.100.7, 203.0.113.5' -H 'X-Forwarded-Proto: https' -H 'X-Forwarded-Port: 443'
  -H 'Forwarded: for=192.0.2.1')
peer=$(docker network inspect -f '{{(index .IPAM.Config 0).Gateway}}' "$network")

echo "== PROXY_HOPS unset: no proxy in front, nothing a visitor sends is read"
forwarded "for=${peer//./\\.} proto=http port=80 forwarded=\$" "${spoof[@]}"

echo "== PROXY_HOPS=1: the last address, and the scheme the proxy in front saw"
start PROXY_HOPS=1
reaches backend /api/v1/x
forwarded 'for=203\.0\.113\.5 proto=https port=443 forwarded=$' "${spoof[@]}"
forwarded "for=${peer//./\\.} proto=http port=80 "

echo "== PROXY_HOPS=2: the second address from the right"
start PROXY_HOPS=2
reaches backend /api/v1/x
forwarded 'for=198\.51\.100\.7 ' "${spoof[@]}"

echo "== PROXY_HOPS=abc: refuses to start"
bad=$(docker run -d -e PROXY_HOPS=abc "$image")
containers+=("$bad")
[ "$(docker wait "$bad")" != 0 ] || fail "started with PROXY_HOPS=abc"
echo "ok   PROXY_HOPS=abc -> exits"

echo "all checks passed"
