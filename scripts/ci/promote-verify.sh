#!/bin/bash
# promote-verify.sh — reads back what scripts/ci/promote-seed.sh stored and
# compares it with what the seed recorded.
#
#   promote-verify.sh BASE_URL COOKIE_JAR EXPECTED_JSON
#
# Every item: GET <path>/<id> answers 200, and the same keys the seed kept
# hold the same values. The photo: GET /api/photos still lists it for its
# item with the same id, url, label, size and dimensions, and GET <url>
# serves the same bytes (sha256). Every difference is printed before the
# script exits 1.
set -Eeuo pipefail

CURL_CODE='%{http_code}'

fail() {
  echo "::error::promote-verify: $*"
  exit 1
}

[ $# -eq 3 ] || fail "usage: promote-verify.sh BASE_URL COOKIE_JAR EXPECTED_JSON"
BASE="$1"
JAR="$2"
EXPECTED="$3"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

get() {
  curl -sS -b "$JAR" -c "$JAR" -o "$2" -w "$CURL_CODE" "$BASE$1"
}

n="$(jq -er '.items | length' "$EXPECTED")" || fail "$EXPECTED has no items"
[ "$n" -gt 0 ] || fail "$EXPECTED has no items"
bad=0
for i in $(seq 0 $((n - 1))); do
  jq -e ".items[$i]" "$EXPECTED" >"$WORK/want.json"
  kind="$(jq -r .kind "$WORK/want.json")"
  path="$(jq -r .path "$WORK/want.json")"
  id="$(jq -r .id "$WORK/want.json")"
  code="$(get "$path/$id" "$WORK/got.json")" || fail "GET $path/$id: no answer"
  if [ "$code" != "200" ]; then
    echo "::error::$kind $id: GET $path/$id answered HTTP $code: $(head -c 500 "$WORK/got.json")"
    bad=$((bad + 1))
    continue
  fi
  # The fields the seed kept, as the API returns them now; keys sorted.
  jq -S --slurpfile want "$WORK/want.json" '
    ($want[0].fields | keys) as $keep | with_entries(select(.key | IN($keep[])))
  ' "$WORK/got.json" >"$WORK/got.fields"
  jq -S .fields "$WORK/want.json" >"$WORK/want.fields"
  if cmp -s "$WORK/want.fields" "$WORK/got.fields"; then
    echo "$kind $id: $(jq -r 'keys | length' "$WORK/want.fields") fields read back equal"
  else
    echo "::error::$kind $id read back different (- seeded, + now):"
    diff -u "$WORK/want.fields" "$WORK/got.fields" || true
    bad=$((bad + 1))
  fi
done

# ---- the photo ----
jq -e .photo "$EXPECTED" >"$WORK/photo.want"
kind="$(jq -r .kind "$WORK/photo.want")"
owner="$(jq -r .id "$WORK/photo.want")"
pid="$(jq -r .photo.id "$WORK/photo.want")"
url="$(jq -r .photo.url "$WORK/photo.want")"
sha="$(jq -r .sha256 "$WORK/photo.want")"
code="$(get "/api/photos?entityType=$kind&entityId=$owner" "$WORK/photos.json")" || fail "GET /api/photos: no answer"
if [ "$code" != "200" ]; then
  echo "::error::photo $pid: GET /api/photos for $kind $owner answered HTTP $code"
  bad=$((bad + 1))
else
  jq -S --arg pid "$pid" '[.photos[] | select(.id == $pid) | {id, url, label, fileSize, width, height}]' \
    "$WORK/photos.json" >"$WORK/photo.got"
  jq -S '[.photo]' "$WORK/photo.want" >"$WORK/photo.wantrow"
  if cmp -s "$WORK/photo.wantrow" "$WORK/photo.got"; then
    echo "photo $pid: still listed for $kind $owner, same url, label, size and dimensions"
  else
    echo "::error::photo $pid is not listed as seeded for $kind $owner (- seeded, + now):"
    diff -u "$WORK/photo.wantrow" "$WORK/photo.got" || true
    bad=$((bad + 1))
  fi
fi
code="$(get "$url" "$WORK/photo.served")" || fail "GET $url: no answer"
if [ "$code" != "200" ]; then
  echo "::error::photo $pid: GET $url answered HTTP $code"
  bad=$((bad + 1))
elif [ "$(sha256sum <"$WORK/photo.served" | cut -d' ' -f1)" != "$sha" ]; then
  echo "::error::photo $pid: GET $url served different bytes (sha256 $(sha256sum <"$WORK/photo.served" | cut -d' ' -f1), seeded $sha)"
  bad=$((bad + 1))
else
  echo "photo $pid: GET $url serves the seeded bytes (sha256 $sha)"
fi

[ "$bad" -eq 0 ] || fail "$bad check(s) failed: the seeded data did not read back as seeded (see above)"
echo "all $n items and the photo read back as seeded"
