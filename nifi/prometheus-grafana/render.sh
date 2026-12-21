#!/usr/bin/env bash
# Fill the manifests in from an env file and write them to out/ (or the directory given).
# Usage: ./render.sh env [out dir]    then: oc apply -f out/  (or kubectl apply -f out/)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
env_file=${1:?usage: render.sh <env file>}
# `. env` would search PATH first and source /usr/bin/env.
case $env_file in */*) ;; *) env_file=./$env_file ;; esac
out=${2:-$here/out}
vars=(NIFI_NAMESPACE NIFI_POD_LABEL NIFI_POD_LABEL_VALUE NIFI_PORT_NAME NIFI_HTTPS_PORT
      NIFI_HOST_SUFFIX NIFI_CLIENT_CERT_SECRET NIFI_NODE_COUNT NIFI_FEED_COUNTER)
set -a
# shellcheck disable=SC1090
. "$env_file"
set +a
for v in "${vars[@]}"; do
  [ -n "${!v:-}" ] || { echo "render.sh: $v is not set in $env_file" >&2; exit 1; }
done
# Only these variables are replaced: $1, $labels and $value in the rules stay as written.
# shellcheck disable=SC2016  # literal ${VAR} names for envsubst
shell_format=$(printf '${%s} ' "${vars[@]}")
mkdir -p "$out"
# shellcheck disable=SC2094  # reads manifests/, writes out/
for f in "$here"/manifests/*.yaml; do
  envsubst "$shell_format" < "$f" > "$out/$(basename "$f")"
done
# shellcheck disable=SC2016
if grep -n '\${NIFI_' "$out"/*.yaml; then
  echo "render.sh: placeholders left above" >&2
  exit 1
fi
echo "Rendered to $out/"
