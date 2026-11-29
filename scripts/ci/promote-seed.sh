#!/bin/bash
# promote-seed.sh — sample data for promote.yml's install legs, through the
# app's own API.
#
#   promote-seed.sh BASE_URL COOKIE_JAR REGISTRY_FILE OUT_JSON
#   promote-seed.sh --kinds REGISTRY_FILE
#
# BASE_URL is the running app (http://localhost:3000), COOKIE_JAR a curl
# cookie jar signed in as an admin, REGISTRY_FILE the src/lib/photos/owner.ts
# of the version that is running. One item of every kind in that file's
# PHOTO_ENTITY_TYPES is created with POST /api/<kind's route>, then one photo
# is uploaded with POST /api/photos to the item of the first kind.
#
# OUT_JSON gets what scripts/ci/promote-verify.sh reads back:
#   items[]  kind, path, id, and `fields`: the item as GET <path>/<id> returns
#            it right after seeding, cut down to the keys this script sent
#            plus id and createdAt (columns a later release adds, counts and
#            relations are not part of the comparison)
#   photo    kind, id (the item's), photo (the photo as GET /api/photos lists
#            it, cut down to id, url, label, fileSize, width, height) and
#            sha256 of the bytes GET <url> serves
#
# --kinds prints the kinds REGISTRY_FILE lists, one per line, in order.
#
# The kinds come from the registry; this script holds only the payload of
# each kind (kind_route, kind_payload). A kind with no payload here stops the
# seed, so a new kind cannot be skipped silently.
set -Eeuo pipefail

# curl's write-out format for the response status.
CURL_CODE='%{http_code}'

fail() {
  echo "::error::promote-seed: $*"
  exit 1
}

# item_kinds FILE: the entries of `export const PHOTO_ENTITY_TYPES = [...]`,
# one per line. Exit 1 when the line is missing or an entry is not a plain
# lowercase word.
item_kinds() {
  local line entry n=0
  local -a entries
  line="$(grep -E '^export const PHOTO_ENTITY_TYPES = \[' "$1" || true)"
  [ -n "$line" ] || return 1
  line="${line#*\[}"
  line="${line%%\]*}"
  IFS=',' read -r -a entries <<<"$line"
  for entry in "${entries[@]}"; do
    entry="$(tr -d '[:space:]"' <<<"$entry")"
    [ -n "$entry" ] || continue
    [[ "$entry" =~ ^[a-z]+$ ]] || return 1
    echo "$entry"
    n=$((n + 1))
  done
  [ "$n" -gt 0 ]
}

# kind_route KIND: the collection route of a kind.
kind_route() {
  case "$1" in
  firearm) echo /api/firearms ;;
  accessory) echo /api/accessories ;;
  gear) echo /api/gear ;;
  kit) echo /api/kits ;;
  ammo) echo /api/ammo ;;
  supply) echo /api/supplies ;;
  *) return 1 ;;
  esac
}

# kind_payload KIND: the JSON body that creates one item of that kind. Serial
# numbers are encrypted at rest, so they show the key survived the upgrade.
kind_payload() {
  case "$1" in
  firearm)
    jq -n '{name: "Promote CI Rifle", manufacturer: "CI Arms", model: "PX-1", caliber: "5.56 NATO",
            serialNumber: "CI-PROMOTE-F1", type: "RIFLE", notes: "seeded by promote-seed.sh"}'
    ;;
  accessory)
    jq -n '{name: "Promote CI Optic", manufacturer: "CI Optics", model: "OX-4", type: "OPTIC",
            serialNumber: "CI-PROMOTE-A1", notes: "seeded by promote-seed.sh"}'
    ;;
  gear)
    jq -n '{name: "Promote CI Knife", manufacturer: "CI Blades", category: "KNIFE", quantity: 2,
            storageLocation: "Drawer 1", notes: "seeded by promote-seed.sh"}'
    ;;
  kit)
    jq -n '{name: "Promote CI Kit", location: "Closet", notes: "seeded by promote-seed.sh"}'
    ;;
  ammo)
    jq -n '{caliber: "9mm", brand: "CI Ammo", grainWeight: 115, bulletType: "FMJ", quantity: 500,
            storageLocation: "Shelf 2", notes: "seeded by promote-seed.sh"}'
    ;;
  supply)
    jq -n '{name: "Promote CI Batteries", brand: "CI Cells", category: "BATTERY", quantity: 12,
            storageLocation: "Bin 3", notes: "seeded by promote-seed.sh"}'
    ;;
  *) return 1 ;;
  esac
}

# make_png FILE BYTES: a real RGB PNG of random pixels, about BYTES of raw
# pixel data (pictures are decoded and re-saved on upload).
make_png() {
  python3 - "$1" "$2" <<'PYEOF'
import os, struct, sys, zlib


def chunk(kind, data):
    body = kind + data
    return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)


width = 64
height = max(1, int(sys.argv[2]) // (width * 3))
rows = b"".join(b"\0" + os.urandom(width * 3) for _ in range(height))
png = (
    b"\x89PNG\r\n\x1a\n"
    + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
    + chunk(b"IDAT", zlib.compress(rows, 1))
    + chunk(b"IEND", b"")
)
with open(sys.argv[1], "wb") as out:
    out.write(png)
PYEOF
}

if [ "${1:-}" = "--kinds" ]; then
  [ $# -eq 2 ] || fail "usage: promote-seed.sh --kinds REGISTRY_FILE"
  item_kinds "$2" || fail "no PHOTO_ENTITY_TYPES list in $2"
  exit 0
fi

[ $# -eq 4 ] || fail "usage: promote-seed.sh BASE_URL COOKIE_JAR REGISTRY_FILE OUT_JSON"
BASE="$1"
JAR="$2"
REGISTRY="$3"
OUT="$4"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# api METHOD PATH BODY_FILE OUT_FILE: a JSON request with the session; prints
# the HTTP status. Bodies travel in files, never on the command line.
api() {
  local method="$1" path="$2" body="$3" out="$4"
  local -a args=(-sS -X "$method" -b "$JAR" -c "$JAR" -H "Origin: $BASE" -o "$out" -w "$CURL_CODE")
  if [ -n "$body" ]; then
    args+=(-H 'Content-Type: application/json' --data-binary "@$body")
  fi
  curl "${args[@]}" "$BASE$path"
}

mapfile -t KINDS < <(item_kinds "$REGISTRY" || true)
[ "${#KINDS[@]}" -gt 0 ] || fail "no PHOTO_ENTITY_TYPES list in $REGISTRY"
echo "item kinds (from $(basename "$REGISTRY")): ${KINDS[*]}"
for kind in "${KINDS[@]}"; do
  if ! kind_route "$kind" >/dev/null || ! kind_payload "$kind" >/dev/null; then
    fail "the registry lists the kind '$kind', and this script has no payload for it: add one to kind_route and kind_payload"
  fi
done

# ---- one item of every kind ----
declare -A IDS
for kind in "${KINDS[@]}"; do
  route="$(kind_route "$kind")"
  kind_payload "$kind" >"$WORK/$kind.body"
  code="$(api POST "$route" "$WORK/$kind.body" "$WORK/$kind.created")" || fail "POST $route: no answer"
  [ "$code" = "201" ] || fail "POST $route: HTTP $code $(cat "$WORK/$kind.created")"
  id="$(jq -er '.id | strings' "$WORK/$kind.created")" || fail "POST $route: no id in the response"
  IDS[$kind]="$id"
  echo "created $kind $id"
done

# ---- one photo, on the item of the first kind ----
PHOTO_KIND="${KINDS[0]}"
PHOTO_OWNER="${IDS[$PHOTO_KIND]}"
make_png "$WORK/photo.png" 6000
code="$(curl -sS -b "$JAR" -c "$JAR" -H "Origin: $BASE" \
  -F "file=@$WORK/photo.png;type=image/png" \
  --form-string "entityType=$PHOTO_KIND" --form-string "entityId=$PHOTO_OWNER" \
  --form-string "label=Promote CI photo" \
  -o "$WORK/photo.json" -w "$CURL_CODE" "$BASE/api/photos")" || fail "POST /api/photos: no answer"
[ "$code" = "201" ] || fail "POST /api/photos: HTTP $code $(cat "$WORK/photo.json")"
PHOTO_ID="$(jq -er '.photo.id | strings' "$WORK/photo.json")" || fail "POST /api/photos: no photo id"
PHOTO_URL="$(jq -er '.photo.url | strings' "$WORK/photo.json")" || fail "POST /api/photos: no photo url"
# The app re-encodes a picture on upload: the reference is what it serves.
code="$(curl -sS -b "$JAR" -o "$WORK/photo.served" -w "$CURL_CODE" "$BASE$PHOTO_URL")" || fail "GET $PHOTO_URL: no answer"
[ "$code" = "200" ] || fail "GET $PHOTO_URL right after the upload: HTTP $code"
[ -s "$WORK/photo.served" ] || fail "GET $PHOTO_URL right after the upload: empty body"
PHOTO_SHA="$(sha256sum <"$WORK/photo.served" | cut -d' ' -f1)"
echo "uploaded photo $PHOTO_ID to $PHOTO_KIND $PHOTO_OWNER ($PHOTO_URL, sha256 $PHOTO_SHA)"

# ---- what was stored, as the API reads it back ----
# Read after the photo, so every row is as it stands at the end of the seed.
for kind in "${KINDS[@]}"; do
  route="$(kind_route "$kind")"
  id="${IDS[$kind]}"
  code="$(api GET "$route/$id" "" "$WORK/$kind.read")" || fail "GET $route/$id: no answer"
  [ "$code" = "200" ] || fail "GET $route/$id: HTTP $code $(cat "$WORK/$kind.read")"
  jq -e --arg kind "$kind" --arg path "$route" --arg id "$id" --slurpfile body "$WORK/$kind.body" '
    (($body[0] | keys) + ["id", "createdAt"]) as $keep
    | {kind: $kind, path: $path, id: $id,
       fields: with_entries(select(.key | IN($keep[])))}
    | if .fields.id != $id then error("GET returned another id") else . end
  ' "$WORK/$kind.read" >"$WORK/$kind.item" || fail "GET $route/$id: unexpected response"
done

code="$(api GET "/api/photos?entityType=$PHOTO_KIND&entityId=$PHOTO_OWNER" "" "$WORK/photos.json")" ||
  fail "GET /api/photos: no answer"
[ "$code" = "200" ] || fail "GET /api/photos for $PHOTO_KIND $PHOTO_OWNER: HTTP $code"
jq -e --arg pid "$PHOTO_ID" '[.photos[] | select(.id == $pid)] | length == 1' "$WORK/photos.json" >/dev/null ||
  fail "GET /api/photos does not list photo $PHOTO_ID"

items=()
for kind in "${KINDS[@]}"; do items+=("$WORK/$kind.item"); done
jq -s --arg kind "$PHOTO_KIND" --arg id "$PHOTO_OWNER" --arg pid "$PHOTO_ID" --arg sha "$PHOTO_SHA" \
  --slurpfile photos "$WORK/photos.json" '
  {items: .,
   photo: {kind: $kind, id: $id, sha256: $sha,
           photo: ($photos[0].photos[] | select(.id == $pid)
                   | {id, url, label, fileSize, width, height})}}
' "${items[@]}" >"$OUT"
echo "seeded ${#KINDS[@]} items and 1 photo; expected rows in $OUT"
