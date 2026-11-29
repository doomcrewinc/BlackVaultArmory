#!/usr/bin/env bash
#
# promote-retag.sh — point :latest at the manifest a pinned tag already names.
#
#   bash scripts/ci/promote-retag.sh ghcr.io/doomcrewinc/blackvaultarmory:2026.9.26-81f8b3a sha256:<64 hex>
#
# .github/workflows/promote.yml runs it after master has been fast-forwarded
# to the commit that pinned tag was built from; scripts/ci/promote-retag.test.ts
# executes it against a stub docker.
#
# This is the only place the tag `latest` is written. Nothing is built.
#
# The second argument is the digest promote.yml's gate job recorded for the
# pinned tag when it checked the image. The tag is read from the registry
# again here and must still name that digest. publish.yml does not push over
# a published pinned tag (scripts/ci/check-pinned-tag-free.sh), but the
# registry does not enforce that: anything with write access to the package
# can push the tag again, and bytes pushed after the gate were not what the
# gate (or the tests after it) looked at. When it still matches,
# `latest` is created from <repo>@<expected digest>, so it names exactly the
# manifest that was checked. A build never pushes `latest`
# (scripts/ci/derive-image-tags.sh).
#
# The first argument must be exactly <repo>:<calver>-<sha7>, where <repo> is
# BV_IMAGE_REPO (default ghcr.io/doomcrewinc/blackvaultarmory), and the second
# exactly sha256:<64 lowercase hex>. Anything else — a floating tag, another
# repository, a digest reference, a missing or extra argument — is refused
# before docker is called at all.
#
# After the create, `latest` is read back and must name the expected digest.
#
# The caller is logged in to the registry with write access to the package.
#
# Environment:
#   BV_IMAGE_REPO   image repository (default ghcr.io/doomcrewinc/blackvaultarmory)
#   DOCKER          the docker binary (default docker); the tests point it at a stub
#   GITHUB_OUTPUT   when set, gets digest=<sha256:...>
#
# EXIT CODES
#   0  latest names the expected digest
#   1  refused, the pinned tag moved, docker failed, or a digest could not be
#      read or did not match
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
  local ref="${1:-}" digest="${2:-}" tag current now

  if [ "$#" -ne 2 ]; then
    echo "::error::refusing to re-tag: usage: promote-retag.sh <repo>:<calver>-<sha7> sha256:<digest>" >&2
    return 1
  fi
  tag="${ref#"$repo:"}"
  if [ "$tag" = "$ref" ] || ! bv_is_image_tag "$tag"; then
    echo "::error::refusing to re-tag '$ref': it is not $repo:<calver>-<sha7>" >&2
    return 1
  fi
  if ! [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
    echo "::error::refusing to re-tag: the expected digest is not sha256:<64 lowercase hex>" >&2
    return 1
  fi

  current="$(digest_of "$ref")" || return 1
  if [ "$current" != "$digest" ]; then
    echo "::error::refusing to re-tag: $ref is now $current, but the gate checked $digest. The tag was re-pushed after the gate; run the promotion again." >&2
    return 1
  fi
  echo "$ref is still $digest"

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
