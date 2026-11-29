#!/usr/bin/env bash
#
# promote-summary.sh — the report a promotion writes about itself.
#
# Prints GitHub-flavoured markdown on stdout; promote.yml appends it to
# $GITHUB_STEP_SUMMARY so one glance at the run says what shipped. It is a
# separate script, not an inline `run:` block, for the same reason the rest of
# this directory is: it can be EXECUTED — including by
# scripts/ci/promote-summary.test.ts, and by a human who wants to see what a
# promotion would say before clicking anything.
#
# Every value arrives in the ENVIRONMENT. Nothing — least of all a commit
# subject or a branch name, both of which are attacker-influenced — is ever
# interpolated into script text.
#
#   PROMOTE_MODE   dry-run | promote | nothing
#   SOURCE_BRANCH  develop
#   TARGET_BRANCH  master
#   BASE_SHA       where master is now
#   HEAD_SHA       the commit being promoted
#   AHEAD          how many commits that is
#   VERSION        <calver>-<sha7> of that commit (bv_image_tag)
#   IMAGE_REF      its published image, <repo>:<calver>-<sha7> (bv_image_ref)
#   IMAGE_DIGEST   the manifest digest the gate checked (bv_image_published)
#   UPGRADE_FROM   the tag the upgrade test starts from; empty = current master
#   CI_RUN_URL / CI_RUN_NUMBER / CI_CONCLUSION   from check-ci-green.sh
#   PROMOTE_REPO   owner/name, for links
#
# In nothing mode only the headline and the commit are printed: there is no
# promotion to describe.
#
set -euo pipefail

: "${PROMOTE_MODE:=dry-run}"
: "${SOURCE_BRANCH:=develop}"
: "${TARGET_BRANCH:=master}"
: "${BASE_SHA:=}"
: "${HEAD_SHA:=}"
: "${AHEAD:=0}"
: "${VERSION:=}"
: "${IMAGE_REF:=}"
: "${IMAGE_DIGEST:=}"
: "${UPGRADE_FROM:=}"
: "${CI_RUN_URL:=}"
: "${CI_RUN_NUMBER:=}"
: "${CI_CONCLUSION:=}"
: "${PROMOTE_REPO:=doomcrewinc/BlackVaultArmory}"

subject_of() {
  git log -1 --no-decorate --format='%s' "$1" 2>/dev/null || true
}

main() {
  local head7="${HEAD_SHA:0:7}" base7="${BASE_SHA:0:7}" subject

  if [ "$PROMOTE_MODE" = "nothing" ]; then
    echo "## Promote — nothing to promote"
    echo ""
    echo "\`$TARGET_BRANCH\` already contains \`$head7\`. Nothing was pushed and nothing was re-tagged."
    return 0
  fi

  if [ "$PROMOTE_MODE" = "dry-run" ]; then
    echo "## Promote — DRY RUN"
    echo ""
    echo "**Nothing was merged and nothing was pushed.** This is what a real run would do."
  else
    echo "## Promote — $SOURCE_BRANCH → $TARGET_BRANCH"
    echo ""
    # Written before the push; the promote job reports when it happened.
    echo "Will fast-forward \`$TARGET_BRANCH\` from \`$base7\` to \`$head7\`."
  fi
  echo ""
  # Written before the install tests run: the report job's Result section,
  # at the end of the summary, says what the run did.
  echo "The install and upgrade tests run after this is written; the **Result** at the end of this summary says what the run did."
  echo ""

  subject="$(subject_of "$HEAD_SHA")"

  echo "| | |"
  echo "|---|---|"
  echo "| Commit | \`$head7\` ${subject:-—} |"
  echo "| Version | \`${VERSION:-—}\` |"
  echo "| Digest | \`${IMAGE_DIGEST:-—}\` |"
  echo "| Commits promoted | $AHEAD (\`$base7\` → \`$head7\`) |"
  if [ -n "$UPGRADE_FROM" ]; then
    echo "| Upgrade test from | \`$UPGRADE_FROM\` |"
  else
    echo "| Upgrade test from | current \`$TARGET_BRANCH\` |"
  fi
  if [ -n "$CI_RUN_URL" ]; then
    echo "| CI on this exact commit | [run #$CI_RUN_NUMBER — $CI_CONCLUSION]($CI_RUN_URL) |"
  else
    echo "| CI on this exact commit | ${CI_CONCLUSION:-unknown} |"
  fi
  echo ""

  echo "### Image"
  echo ""
  if [ -n "$IMAGE_REF" ]; then
    echo "\`$IMAGE_REF\` is published for both architectures."
    echo ""
    # The re-tag job runs scripts/ci/promote-retag.sh; nothing is rebuilt.
    if [ "$PROMOTE_MODE" = "dry-run" ]; then
      echo "A real run would re-tag that manifest as \`latest\`, by digest, after the fast-forward."
    else
      echo "The re-tag job re-tags that manifest as \`latest\`, by digest, after the fast-forward."
    fi
  else
    echo "_(no image)_"
  fi
  echo ""

  echo "### Commits"
  echo ""
  if [ -n "$BASE_SHA" ] && [ -n "$HEAD_SHA" ] &&
    git rev-parse --verify --quiet "$BASE_SHA^{commit}" >/dev/null 2>&1 &&
    git rev-parse --verify --quiet "$HEAD_SHA^{commit}" >/dev/null 2>&1; then
    # shellcheck disable=SC2016 # %h/%s are git's placeholders and the backticks are
    # markdown code spans. Both must reach git and the summary UNexpanded.
    git log --no-decorate --format='- `%h` %s' "$BASE_SHA..$HEAD_SHA"
  else
    echo "_(commit range unavailable)_"
  fi
  echo ""

  if [ "$PROMOTE_MODE" = "dry-run" ]; then
    echo "> Re-run this workflow with **dry run** unchecked to promote."
  else
    echo "https://github.com/$PROMOTE_REPO/commits/$TARGET_BRANCH"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
