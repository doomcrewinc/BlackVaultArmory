#!/usr/bin/env bash
#
# check-pinned-tag-free.sh — refuse to publish over a pinned tag that exists.
#
#   bash scripts/ci/check-pinned-tag-free.sh "<tags, one per line>"
#
# The argument is the tag list scripts/ci/derive-image-tags.sh printed: one
# fully-qualified tag per line. Exactly one of them must be a pinned
# <repo>:<calver>-<sha7> tag; that tag is looked up on the registry with
# bv_image_published (scripts/image-ref.sh) before .github/workflows/
# publish.yml pushes anything to it.
#
# Installs pin <calver>-<sha7>, and promote.yml points :latest at the digest
# that tag named when it was tested. Pushing new bytes to an existing pinned
# tag would hand installs of that commit an image nobody tested, so a pinned
# tag is written once:
#
#   published (bv_image_published exit 0)  -> refused
#   cannot tell (exit 2)                   -> refused; re-run once the
#                                             registry answers
#   not published (exit 1)                 -> allowed
#
# "Not published" includes a tag that exists without both linux/amd64 and
# linux/arm64: no install or promotion accepts such a tag (both check with
# bv_image_published), so replacing it reaches nobody. A commit whose run
# was skipped (see the concurrency notes in publish.yml) has no pinned tag,
# so re-running its run publishes it.
#
# bv_image_published asks the registry anonymously, as installs do, so the
# package must be public for this check to get an answer.
#
# scripts/ci/check-pinned-tag-free.test.ts executes it against a local
# registry (BV_REGISTRY_URL).
#
# EXIT CODES
#   0  the pinned tag is not published: push
#   1  refused: published, cannot tell, or the argument holds no single
#      pinned tag
#
set -euo pipefail

# shellcheck source=../image-ref.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../image-ref.sh"

# pinned_ref_in <tags> -> the one line of <tags> whose tag is <calver>-<sha7>.
pinned_ref_in() {
  local line found="" n=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [[ "$line" == */*:* ]] && bv_is_image_tag "${line##*:}"; then
      found="$line"
      n=$((n + 1))
    fi
  done <<<"$1"
  [ "$n" -eq 1 ] || return 1
  printf '%s\n' "$found"
}

main() {
  local ref rc=0
  if [ "$#" -ne 1 ]; then
    echo "::error::refusing to publish: usage: check-pinned-tag-free.sh \"<tags, one per line>\"" >&2
    return 1
  fi
  if ! ref="$(pinned_ref_in "$1")"; then
    echo "::error::refusing to publish: the tag list does not hold exactly one <repo>:<calver>-<sha7> tag" >&2
    return 1
  fi

  bv_image_published "$ref" || rc=$?
  case "$rc" in
  0)
    echo "::error::refusing to publish: $ref is already published ($BV_IMAGE_DIGEST); pinned tags are immutable" >&2
    return 1
    ;;
  1)
    echo "$ref is not published yet: it may be pushed"
    return 0
    ;;
  *)
    echo "::error::refusing to publish: cannot tell whether $ref is already published (see above); re-run once the registry answers" >&2
    return 1
    ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
