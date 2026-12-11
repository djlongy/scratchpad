#!/bin/sh
# Build the image and smoke-test it, locally, with podman or docker:
#   ./build.sh                 build elastic-content:<minor>-local and test it
#   KIBANA_MINOR=9.4 ./build.sh
#   IMAGE=registry.example.com/elastic/elastic-content:9.5-20261211 PUSH=1 ./build.sh
#   SKIP_BUILD=1 ./build.sh    test the image already tagged $IMAGE
#
# Optional: ENGINE (podman or docker, default: whichever is installed),
# BASE_IMAGE (a mirrored copy of the base image), PLATFORM (default linux/amd64),
# PORT (default 28480), and HTTP_PROXY, HTTPS_PROXY, NO_PROXY for the download.
set -eu
cd "$(dirname "$0")"

KIBANA_MINOR=${KIBANA_MINOR:-9.5}
IMAGE=${IMAGE:-elastic-content:$KIBANA_MINOR-local}
PLATFORM=${PLATFORM:-linux/amd64}
PORT=${PORT:-28480}
if [ -z "${ENGINE:-}" ]; then
  for e in podman docker; do command -v "$e" >/dev/null 2>&1 && { ENGINE=$e; break; }; done
fi
: "${ENGINE:?install podman or docker, or set ENGINE}"

if [ -z "${SKIP_BUILD:-}" ]; then
  set -- --platform "$PLATFORM" --build-arg "KIBANA_MINOR=$KIBANA_MINOR" -f Containerfile -t "$IMAGE"
  [ -n "${BASE_IMAGE:-}" ] && set -- "$@" --build-arg "BASE_IMAGE=$BASE_IMAGE"
  # podman passes the proxy variables into RUN steps by itself; docker needs them as
  # build arguments. Both treat them as predefined, so they stay out of the image.
  if [ "$ENGINE" = docker ]; then
    for v in HTTP_PROXY HTTPS_PROXY NO_PROXY http_proxy https_proxy no_proxy; do
      eval "val=\${$v:-}"
      [ -n "$val" ] && set -- "$@" --build-arg "$v=$val"
    done
  fi
  "$ENGINE" build "$@" .
fi

# Run it the way Kubernetes does: read-only root, uid 101, no capabilities.
name=elastic-content-test-$$
"$ENGINE" run -d --name "$name" --platform "$PLATFORM" --read-only --tmpfs /tmp \
  --user 101 --cap-drop ALL -p "127.0.0.1:$PORT:8080" "$IMAGE" >/dev/null
trap '"$ENGINE" rm -f "$name" >/dev/null 2>&1 || true' EXIT
i=0
until curl --noproxy '*' -sf -o /dev/null "http://127.0.0.1:$PORT/healthz"; do
  i=$((i + 1))
  [ "$i" -lt 30 ] || { "$ENGINE" logs "$name"; echo "no answer on /healthz after 30s" >&2; exit 1; }
  sleep 1
done
sh ./smoke-test.sh "http://127.0.0.1:$PORT"

if [ -n "${PUSH:-}" ]; then
  "$ENGINE" push "$IMAGE"
fi
