#!/bin/sh
# Download what the air-gapped stack fetches from Elastic at run time into $OUT:
#   kb/      Kibana product docs for one minor version, the newest Security Labs, and
#            the bucket listing (index.xml) that Kibana reads first.
#   models/  ML model files for xpack.ml.model_repository.
# Every file is checked: docs zips against the bucket's MD5 ETag, model weights
# against the sha256 in their metadata.json. Any mismatch fails the build.
set -eu

KB_URL=${KB_URL:-https://kibana-knowledge-base-artifacts.elastic.co}
ML_URL=${ML_URL:-https://ml-models.elastic.co}
OUT=${OUT:-/out}
: "${KIBANA_MINOR:?set KIBANA_MINOR, e.g. 9.5}"
: "${MODELS:?set MODELS, e.g. elser_model_2_linux-x86_64}"

mkdir -p "$OUT/kb" "$OUT/models"

curl -fsS "$KB_URL/?max-keys=1000" -o "$OUT/kb/index.xml"
grep -q '<IsTruncated>false</IsTruncated>' "$OUT/kb/index.xml" \
  || { echo "bucket listing is truncated" >&2; exit 1; }

# One "key md5" line per object.
awk 'BEGIN { RS = "</Contents>" }
  /<Key>/ {
    k = $0; sub(/.*<Key>/, "", k); sub(/<\/Key>.*/, "", k)
    e = $0; sub(/.*<ETag>/, "", e); sub(/<\/ETag>.*/, "", e); gsub(/"|&quot;/, "", e)
    print k, e
  }' "$OUT/kb/index.xml" > /tmp/objects

minor=$(printf '%s' "$KIBANA_MINOR" | sed 's/\./\\./g')
{
  grep -E "^kb-product-doc-[a-z]+-${minor}\.zip " /tmp/objects
  # Kibana installs the newest security-labs-YYYY.MM.DD.zip (no suffix).
  grep -E '^security-labs-[0-9]{4}\.[0-9]{2}\.[0-9]{2}\.zip ' /tmp/objects | sort | tail -1
} > /tmp/wanted
grep -q "^kb-product-doc-" /tmp/wanted \
  || { echo "no product docs for Kibana $KIBANA_MINOR in the bucket" >&2; exit 1; }

while read -r key md5; do
  curl -fsS "$KB_URL/$key" -o "$OUT/kb/$key"
  echo "$md5  $OUT/kb/$key" | md5sum -c -s \
    || { echo "MD5 mismatch: $key" >&2; exit 1; }
  echo "kb/$key"
done < /tmp/wanted

for m in $MODELS; do
  for ext in metadata.json vocab.json pt; do
    curl -fsS "$ML_URL/$m.$ext" -o "$OUT/models/$m.$ext"
  done
  sha=$(sed -n 's/.*"sha256"[^"]*"\([0-9a-f]\{64\}\)".*/\1/p' "$OUT/models/$m.metadata.json")
  [ -n "$sha" ] || { echo "no sha256 in $m.metadata.json" >&2; exit 1; }
  echo "$sha  $OUT/models/$m.pt" | sha256sum -c -s \
    || { echo "sha256 mismatch: $m.pt" >&2; exit 1; }
  echo "models/$m"
done

(cd "$OUT" && find kb models -type f | sort | xargs sha256sum > SHA256SUMS)
