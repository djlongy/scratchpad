#!/bin/sh
# Check a running elastic-content container: ./smoke-test.sh http://127.0.0.1:28480
# Used by build.sh locally and by the test job in CI, so both run the same checks.
set -eu

url=${1:?usage: smoke-test.sh <base url>}
fail=0

# check <path> <expected status> [<text the body must contain>]
check() {
  body=$(mktemp)
  code=$(curl --noproxy '*' -s -o "$body" -w '%{http_code}' "$url/$1") || code=000
  if [ "$code" != "$2" ]; then
    echo "FAIL /$1: HTTP $code, want $2"; fail=1
  elif [ -n "${3:-}" ] && ! grep -q "$3" "$body"; then
    echo "FAIL /$1: body has no '$3'"; fail=1
  else
    echo "ok   /$1 $code"
  fi
  rm -f "$body"
}

check healthz 200 ok
# The request Kibana makes first, and what it needs in the answer.
check 'kb?max-keys=1000' 200 '<IsTruncated>false</IsTruncated>'
check 'kb?max-keys=1000' 200 'kb-product-doc-'
check 'kb?max-keys=1000' 200 'security-labs-'
check models/elser_model_2.metadata.json 200 sha256
check models/elser_model_2_linux-x86_64.metadata.json 200 sha256
check SHA256SUMS 200 'models/elser_model_2.pt'
# Nothing outside the content is served.
check '' 404
check etc/passwd 404
check ../etc/passwd 404

# Every file the image carries is served. HEAD is enough: the build checked the sums.
for path in $(curl --noproxy '*' -s "$url/SHA256SUMS" | awk '{print $2}'); do
  code=$(curl --noproxy '*' -s -o /dev/null -I -w '%{http_code}' "$url/$path") || code=000
  if [ "$code" = 200 ]; then echo "ok   /$path"; else echo "FAIL /$path: HTTP $code"; fail=1; fi
done

# ELSER weights are fetched with range requests.
code=$(curl --noproxy '*' -s -o /dev/null -r 0-99 -w '%{http_code}' "$url/models/elser_model_2.pt") || code=000
if [ "$code" = 206 ]; then echo "ok   range request 206"; else echo "FAIL range request: HTTP $code, want 206"; fail=1; fi

if [ "$fail" != 0 ]; then echo "smoke test FAILED"; exit 1; fi
echo "smoke test passed"
