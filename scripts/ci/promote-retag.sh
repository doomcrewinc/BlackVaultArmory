#!/usr/bin/env bash
#
# promote-retag.sh — point :latest at the manifest a pinned tag already names.
#
#   bash scripts/ci/promote-retag.sh ghcr.io/doomcrewinc/blackvaultarmory:2026.9.26-81f8b3a
#
# .github/workflows/promote.yml runs it after master has been fast-forwarded
# to the commit that pinned tag was built from; scripts/ci/promote-retag.test.ts
# executes it against a stub docker.
#
# This is the only place the tag `latest` is written. Nothing is built: the
# digest of <repo>:<calver>-<sha7> is read from the registry, and the
# `latest` tag is created from <repo>@<digest>, so it names byte-for-byte the
# manifest (both architectures) that publish.yml pushed and the promotion
# tested. A build never pushes it (scripts/ci/derive-image-tags.sh).
#
# The argument must be exactly <repo>:<calver>-<sha7>, where <repo> is
# BV_IMAGE_REPO (default ghcr.io/doomcrewinc/blackvaultarmory). Anything else
# — a floating tag, another repository, a digest reference, two arguments —
# is refused before docker is called at all.
#
# After the create, `latest` is read back and must name the same digest.
#
# The caller is logged in to the registry with write access to the package.
#
# Environment:
#   BV_IMAGE_REPO   image repository (default ghcr.io/doomcrewinc/blackvaultarmory)
#   DOCKER          the docker binary (default docker); the tests point it at a stub
#   GITHUB_OUTPUT   when set, gets digest=<sha256:...>
#
# EXIT CODES
#   0  latest names the pinned tag's digest
#   1  refused, or docker failed, or the digest could not be read or did not match
#
set -euo pipefail

# shellcheck source=../image-ref.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../image-ref.sh"

DOCKER="${DOCKER:-docker}"

# digest_of <ref> -> the manifest digest the registry reports for <ref>.
digest_of() {
  local json digest
  json="$("$DOCKER" buildx imagetools inspect --format '{{json .Manifest}}' "$1")" || return 1
  digest="$(jq -r '.digest // empty' <<<"$json" 2>/dev/null)" || digest=""
  if ! [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::no usable digest for $1 (got '$digest')" >&2
    return 1
  fi
  printf '%s\n' "$digest"
}

main() {
  local repo="${BV_IMAGE_REPO:-ghcr.io/doomcrewinc/blackvaultarmory}"
  local ref="${1:-}" tag digest now

  if [ "$#" -ne 1 ]; then
    echo "::error::refusing to re-tag: usage: promote-retag.sh <repo>:<calver>-<sha7>" >&2
    return 1
  fi
  tag="${ref#"$repo:"}"
  if [ "$tag" = "$ref" ] || ! bv_is_image_tag "$tag"; then
    echo "::error::refusing to re-tag '$ref': it is not $repo:<calver>-<sha7>" >&2
    return 1
  fi

  digest="$(digest_of "$ref")" || return 1
  echo "$ref is $digest"

  "$DOCKER" buildx imagetools create --tag "$repo:latest" "$repo@$digest"

  now="$(digest_of "$repo:latest")" || return 1
  if [ "$now" != "$digest" ]; then
    echo "::error::$repo:latest is $now after the re-tag, expected $digest" >&2
    return 1
  fi

  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    echo "digest=$digest" >>"$GITHUB_OUTPUT"
  fi
  echo "$repo:latest is $digest ($ref)"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
