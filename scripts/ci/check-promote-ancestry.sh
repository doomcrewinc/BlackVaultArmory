#!/usr/bin/env bash
#
# check-promote-ancestry.sh — may <target> be fast-forwarded to <commit>?
#
#   bash scripts/ci/check-promote-ancestry.sh origin/master origin/develop [<commit>]
#
# <commit> is the commit to promote: a full or abbreviated sha (7-40 lowercase
# hex) that must be on <source>, i.e. <source> or one of its ancestors. Empty
# or absent means the head of <source>.
#
# .github/workflows/promote.yml calls it; scripts/ci/check-promote-ancestry.test.ts
# executes it against REAL temporary git repositories, so the answer is proved
# by git rather than by reading a `run:` block.
#
# In git-flow, master is only ever moved by promoting develop, so master is an
# ancestor of develop at all times. That invariant is the whole reason this
# repository can move master with a plain fast-forward and never needs a merge
# commit, a tag, or a release branch.
#
# WHEN THE INVARIANT IS BROKEN — someone committed straight to master, or
# force-pushed it — this script REFUSES and names the commits. It deliberately
# offers no repair: every repair (a merge commit onto master, a --force push,
# an -X ours) either rewrites the branch every installed user pulls or hides a
# commit that only exists on master. A human decides which commits survive.
#
# EXIT CODES
#   0  go ahead (nothing=false): target is a strict ancestor of the commit
#      or nothing to promote (nothing=true): target already is, or already
#      contains, the commit
#   1  refused: target holds commits the commit does not (DIVERGED), or the
#      commit is not on source
#   3  usage error, a <commit> that is not a sha, or a ref that does not resolve
#
# "Nothing to promote" is a success, not a failure: an already-promoted commit
# is a boring no-op the workflow reports plainly and finishes green on. The
# `nothing` output, not the exit code, tells the workflow to skip the rest.
# "Diverged" stays a failure, because it is a human-sized problem.
#
set -euo pipefail

# ---------------------------------------------------------------------------
# resolve_commit <ref>
#
# Prints the full sha of <ref>, or returns 1. ^{commit} makes a tag or a tree
# fail here rather than three lines later inside merge-base.
resolve_commit() {
  git rev-parse --verify --quiet "$1^{commit}" 2>/dev/null
}

# ---------------------------------------------------------------------------
# emit_outputs <target_sha> <commit_sha> <ahead> <status>
#
# Step outputs for the workflow, and nothing at all outside Actions.
# nothing=true exactly when <status> is up-to-date.
emit_outputs() {
  [ -n "${GITHUB_OUTPUT:-}" ] || return 0
  local nothing=false
  [ "$4" = "up-to-date" ] && nothing=true
  {
    echo "base_sha=$1"
    echo "head_sha=$2"
    echo "head_sha7=${2:0:7}"
    echo "ahead=$3"
    echo "status=$4"
    echo "nothing=$nothing"
  } >>"$GITHUB_OUTPUT"
}

# ---------------------------------------------------------------------------
# check <target-ref> <source-ref> [<commit>]
check() {
  local target_ref="$1" source_ref="$2" commit_arg="${3:-}"
  local target source line_sha ahead behind

  if ! target="$(resolve_commit "$target_ref")"; then
    echo "::error::cannot resolve target ref '$target_ref' to a commit" >&2
    return 3
  fi
  if ! line_sha="$(resolve_commit "$source_ref")"; then
    echo "::error::cannot resolve source ref '$source_ref' to a commit" >&2
    return 3
  fi

  if [ -z "$commit_arg" ]; then
    source="$line_sha"
  else
    # Hex only, so a branch name, a revision expression (HEAD~1, develop^) or
    # an option can never stand in for the commit. The rejected value is not
    # printed: it is dispatcher-typed text, and a `::` line in an Actions log
    # is a workflow command.
    if ! [[ "$commit_arg" =~ ^[0-9a-f]{7,40}$ ]]; then
      echo "::error::the commit to promote is not a commit sha (7 to 40 lowercase hex digits)" >&2
      return 3
    fi
    if ! source="$(resolve_commit "$commit_arg")"; then
      echo "::error::cannot resolve commit '$commit_arg'" >&2
      return 3
    fi
    if ! git merge-base --is-ancestor "$source" "$line_sha"; then
      echo "::error::refusing to promote: ${source:0:7} is not on $source_ref" >&2
      return 1
    fi
    source_ref="${source:0:7}"
  fi

  if [ "$target" = "$source" ]; then
    echo "::notice::nothing to promote: $target_ref and $source_ref are both ${target:0:7}" >&2
    emit_outputs "$target" "$source" 0 "up-to-date"
    return 0
  fi

  # A chosen commit older than master: master is still on the source line and
  # already holds it. Moving master back is not a promotion.
  if git merge-base --is-ancestor "$source" "$target" &&
    git merge-base --is-ancestor "$target" "$line_sha"; then
    echo "::notice::nothing to promote: $target_ref (${target:0:7}) already contains $source_ref" >&2
    emit_outputs "$target" "$source" 0 "up-to-date"
    return 0
  fi

  # The one question that matters. --is-ancestor exits 0 when $target is
  # reachable from $source, which — combined with the inequality above — is
  # exactly "a fast-forward is possible and it is not a no-op".
  if ! git merge-base --is-ancestor "$target" "$source"; then
    behind="$(git rev-list --count "$source..$target")"
    {
      echo "::error::refusing to promote: $target_ref is NOT an ancestor of $source_ref."
      echo ""
      echo "$target_ref (${target:0:7}) holds $behind commit(s) that $source_ref (${source:0:7}) does not:"
      echo ""
      git log --no-decorate --format='  %h %s' "$source..$target"
      echo ""
      echo "Nothing was pushed, and nothing was forced. A human has to decide what"
      echo "happens to those commits. The usual repair is to get them onto"
      echo "develop first and then promote:"
      echo ""
      echo "  git fetch origin"
      echo "  git switch develop && git merge origin/master"
      echo "  # resolve, test, open a pull request into develop, merge it"
      echo ""
      echo "then run this workflow again. Do NOT force-push master: it is the"
      echo "branch every installed user on the latest line pulls."
    } >&2
    emit_outputs "$target" "$source" "$(git rev-list --count "$target..$source")" "diverged"
    return 1
  fi

  ahead="$(git rev-list --count "$target..$source")"
  echo "fast-forward OK: $target_ref ${target:0:7} -> $source_ref ${source:0:7} ($ahead commit(s))"
  emit_outputs "$target" "$source" "$ahead" "fast-forward"
  return 0
}

main() {
  local target_ref="${1:-}" source_ref="${2:-}"
  if [ -z "$target_ref" ] || [ -z "$source_ref" ]; then
    echo "usage: check-promote-ancestry.sh <target-ref> <source-ref> [<commit>]" >&2
    return 3
  fi
  check "$target_ref" "$source_ref" "${3:-}"
}

# Sourceable, so the test file can call the functions one at a time.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
