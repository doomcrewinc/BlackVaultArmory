#!/usr/bin/env bash
#
# image-ref.sh — which published image belongs to a commit, and is it there yet.
#
# Sourced by install.sh, update.sh, the promote scripts and
# scripts/ci/derive-image-tags.sh. Defines functions only: sourcing it prints
# nothing and changes no shell option, so it is safe under `set -euo pipefail`
# and without it.
#
# The pinned image of a commit is <repo>:<calver>-<sha7>, where calver is the
# commit date in UTC (YYYY.M.D, no leading zeros). Registry access is
# anonymous: a pull token from <registry>/token, then GET /v2/<repo>/manifests.
#
# Environment:
#   BV_IMAGE_REPO     image repository (default ghcr.io/doomcrewinc/blackvaultarmory)
#   BV_REGISTRY_URL   registry base URL (default https://ghcr.io); tests point it at a local server
#   BV_COMMIT_DATE    YYYY-MM-DD, replaces the git lookup of the commit date
#   BV_CURL_TIMEOUT   seconds allowed per HTTP request (default 20)

# ---------------------------------------------------------------------------
# bv_calver_for_commit <sha>
#
# CalVer YYYY.M.D from the COMMIT date of <sha>, in UTC, with no leading zeros
# — byte-for-byte the rule in src/lib/version.ts's calverForDate(). The commit
# date, not the wall clock: a rebuild of the same commit must yield the same
# tag.
bv_calver_for_commit() {
  local sha="$1" iso y m d
  if [ -n "${BV_COMMIT_DATE:-}" ]; then
    iso="$BV_COMMIT_DATE"
  else
    iso="$(TZ=UTC0 git show -s --format=%cd --date=format-local:%Y-%m-%d "$sha")"
  fi

  y="${iso%%-*}"
  d="${iso##*-}"
  m="${iso#*-}"
  m="${m%%-*}"

  # 10# forces base 10: "09" is an invalid octal literal otherwise, and it
  # strips the leading zeros.
  printf '%s.%s.%s\n' "$((10#$y))" "$((10#$m))" "$((10#$d))"
}

# bv_image_tag <sha> -> <calver>-<sha7>
bv_image_tag() {
  local sha="$1" calver
  calver="$(bv_calver_for_commit "$sha")" || return 1
  printf '%s-%s\n' "$calver" "${sha:0:7}"
}

# bv_image_ref <sha> -> <repo>:<calver>-<sha7>
bv_image_ref() {
  local tag
  tag="$(bv_image_tag "$1")" || return 1
  printf '%s:%s\n' "${BV_IMAGE_REPO:-ghcr.io/doomcrewinc/blackvaultarmory}" "$tag"
}

# ---------------------------------------------------------------------------
# bv_image_published <ref>
#
# Exit 0: the tag is a manifest list holding linux/amd64 AND linux/arm64.
# Exit 1: absent (404), or present without both platforms (a half-pushed
#         image is not published).
# Exit 2: cannot tell — token failure, 5xx, 429, network error, bad JSON.
#         The reason is on stderr.
bv_image_published() {
  local ref="$1"
  local base="${BV_REGISTRY_URL:-https://ghcr.io}"
  local tmax="${BV_CURL_TIMEOUT:-20}"
  local name="${ref%:*}" tag="${ref##*:}"
  local repo="${name#*/}"
  local tmp tokbody manbody code token rc=0

  tmp="$(mktemp -d)" || {
    echo "image-ref: cannot create a temporary directory" >&2
    return 2
  }
  tokbody="$tmp/token"
  manbody="$tmp/manifest"

  code="$(curl -sS --max-time "$tmax" -o "$tokbody" -w '%{http_code}' \
    "$base/token?scope=repository:$repo:pull" 2>"$tmp/err")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "image-ref: registry unreachable: $(cat "$tmp/err")" >&2
    rm -rf "$tmp"
    return 2
  fi
  if [ "$code" != "200" ]; then
    echo "image-ref: token request failed: HTTP $code" >&2
    rm -rf "$tmp"
    return 2
  fi
  token="$(jq -er '.token // .access_token' "$tokbody" 2>/dev/null)" || {
    echo "image-ref: token response had no token" >&2
    rm -rf "$tmp"
    return 2
  }

  # The token travels in a header read from stdin, not on the command line.
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
    curl -sS --max-time "$tmax" -o "$manbody" -w '%{http_code}' -K - \
      -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json' \
      "$base/v2/$repo/manifests/$tag" 2>"$tmp/err")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "image-ref: registry unreachable: $(cat "$tmp/err")" >&2
    rm -rf "$tmp"
    return 2
  fi

  case "$code" in
  404)
    rm -rf "$tmp"
    return 1
    ;;
  200)
    if jq -e '[.manifests[]?.platform | select(.os == "linux") | .architecture]
              | (index("amd64") != null) and (index("arm64") != null)' \
      "$manbody" >/dev/null 2>&1; then
      rm -rf "$tmp"
      return 0
    fi
    if jq -e . "$manbody" >/dev/null 2>&1; then
      rm -rf "$tmp"
      return 1
    fi
    echo "image-ref: manifest response was not JSON" >&2
    rm -rf "$tmp"
    return 2
    ;;
  *)
    echo "image-ref: manifest request failed: HTTP $code" >&2
    rm -rf "$tmp"
    return 2
    ;;
  esac
}

# ---------------------------------------------------------------------------
# bv_wait_for_image <ref> <timeout_s> <interval_s>
#
# Polls bv_image_published, one progress line per poll on stderr, and always
# polls at least once.
# Exit 0: published. Exit 1: the window ended with the image absent (at least
# one poll got a definite answer). Exit 2: every poll in the window failed.
bv_wait_for_image() {
  local ref="$1" timeout="$2" interval="$3"
  local start="$SECONDS" polls=0 answered=0 rc

  while :; do
    polls=$((polls + 1))
    rc=0
    bv_image_published "$ref" || rc=$?
    case "$rc" in
    0)
      echo "image-ref: poll $polls: $ref is published" >&2
      return 0
      ;;
    1)
      answered=1
      echo "image-ref: poll $polls: $ref not published yet" >&2
      ;;
    *)
      echo "image-ref: poll $polls: could not check $ref" >&2
      ;;
    esac

    if [ $((SECONDS - start + interval)) -gt "$timeout" ]; then
      break
    fi
    sleep "$interval"
  done

  if [ "$answered" -eq 1 ]; then return 1; fi
  return 2
}
