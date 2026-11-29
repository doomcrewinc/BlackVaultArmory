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
#   BV_IMAGE_WAIT_S           how long bv_pull_or_build waits for the image (default 1500)
#   BV_IMAGE_WAIT_INTERVAL_S  seconds between its polls (default 15)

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

# bv_is_image_tag <tag>
# Exit 0 when <tag> has the shape bv_image_tag prints: YYYY.M.D (no leading
# zeros, month 1-12, day 1-31), a hyphen, seven lowercase hex digits. Exit 1
# for anything else, a repository prefix included. Prints nothing.
bv_is_image_tag() {
  [[ "$1" =~ ^[0-9]{4}\.([1-9]|1[0-2])\.([1-9]|[12][0-9]|3[01])-[0-9a-f]{7}$ ]]
}

# ---------------------------------------------------------------------------
# bv_image_published <ref>
#
# Exit 0: the tag is a manifest list holding linux/amd64 AND linux/arm64.
# Exit 1: absent (404), or present without both platforms (a half-pushed
#         image is not published).
# Exit 2: cannot tell — token failure, 5xx, 429, network error, bad JSON.
#         The reason is on stderr.
# Sets BV_IMAGE_DIGEST to sha256:<hex> of the manifest list it checked (a
# registry digest is the sha256 of the manifest bytes it serves) on exit 0,
# and to empty otherwise. Prints nothing on stdout.
# shellcheck disable=SC2034 # BV_IMAGE_DIGEST is read by the caller.
bv_image_published() {
  BV_IMAGE_DIGEST=""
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
      if ! BV_IMAGE_DIGEST="sha256:$(bv_sha256_file "$manbody")"; then
        BV_IMAGE_DIGEST=""
        echo "image-ref: cannot compute the manifest digest" >&2
        rm -rf "$tmp"
        return 2
      fi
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

# bv_sha256_file <file> -> the lowercase hex sha256 of <file>'s bytes.
bv_sha256_file() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out="$(sha256sum <"$1")" || return 1
  else
    out="$(shasum -a 256 <"$1")" || return 1
  fi
  out="${out%% *}"
  [[ "$out" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$out"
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

# ---------------------------------------------------------------------------
# bv_line_branch <line> -> the branch an install on that line checks out.
# latest -> master, develop -> develop. Anything else: exit 1, prints nothing.
bv_line_branch() {
  case "$1" in
  latest) echo master ;;
  develop) echo develop ;;
  *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# bv_branch_rev <branch> -> the commit a switch to <branch> lands on: origin's
# copy when there is one (install.sh and update.sh call this right after a
# clone or a fetch, so it is current), else the local branch. Exit 1, printing
# nothing, when neither exists.
bv_branch_rev() {
  git rev-parse -q --verify "refs/remotes/origin/$1^{commit}" 2>/dev/null ||
    git rev-parse -q --verify "refs/heads/$1^{commit}" 2>/dev/null
}

# bv_branch_ready <branch>
# Exit 0 when that commit has scripts/image-ref.sh, i.e. the branch's own
# install.sh and update.sh run published images. A branch from before image
# installs (or one that does not exist) is not switched to: exit 1.
bv_branch_ready() {
  local rev
  rev="$(bv_branch_rev "$1")" || return 1
  git cat-file -e "$rev:scripts/image-ref.sh" 2>/dev/null
}

# ---------------------------------------------------------------------------
# bv_pull_or_build <ref>
#
# Gets the app image ready; starts nothing and writes nothing to .env. Waits
# for <ref> to be published (BV_IMAGE_WAIT_S, polled every
# BV_IMAGE_WAIT_INTERVAL_S), then runs `$COMPOSE pull blackvault` with
# BLACKVAULT_IMAGE=<ref> in its environment (a shell variable wins over .env
# in Compose, so .env can keep the image that runs now). When the image did
# not appear, could not be checked or could not be pulled, it says which and
# asks whether to build locally (default no). A missing curl or jq is named,
# and nothing is polled. Yes: `$COMPOSE build` of BV_LOCAL_IMAGE, for this
# run only: BLACKVAULT_SOURCE stays image, so the next update pins and pulls
# again.
# Exit 0: the image is there. BV_UP_IMAGE is the image to start: the caller
# runs `BLACKVAULT_IMAGE="$BV_UP_IMAGE" $COMPOSE up -d --no-build`, then
# bv_record_image once that start succeeded. BV_BUILT is 1 after a local
# build, empty after a pull. Exit 1: stopped, or the build failed.
# Needs the caller's $COMPOSE (scripts/compose-provider.sh) and prompt_yes_no
# (scripts/public-url-prompts.sh).
BV_LOCAL_IMAGE="blackvault:local" # docker-compose.yml's default for BLACKVAULT_IMAGE
# shellcheck disable=SC2034 # BV_UP_IMAGE and BV_BUILT are read by the caller.
bv_pull_or_build() {
  local ref="$1" rc=0 why
  local wait_s="${BV_IMAGE_WAIT_S:-1500}" interval="${BV_IMAGE_WAIT_INTERVAL_S:-15}"
  BV_UP_IMAGE=""
  BV_BUILT=""

  local tool missing=""
  for tool in curl jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      missing="$missing$tool is not installed. Install it and run this again to use the published image.
"
    fi
  done
  if [ -n "$missing" ]; then
    why="Could not check the registry for $ref.
${missing%
}"
  else
    echo "Waiting for the image $ref (up to $((wait_s / 60)) minutes)..."
    bv_wait_for_image "$ref" "$wait_s" "$interval" || rc=$?
    case "$rc" in
    0)
      echo "Pulling $ref..."
      if BLACKVAULT_IMAGE="$ref" $COMPOSE pull blackvault; then
        BV_UP_IMAGE="$ref"
        return 0
      fi
      why="Could not pull $ref (see above)."
      ;;
    1) why="The image $ref is not published yet (waited $((wait_s / 60)) minutes)." ;;
    *) why="Could not check the registry for $ref (see above)." ;;
    esac
  fi

  echo ""
  echo "$why"
  if [ "$(prompt_yes_no "Build locally instead?" n)" != "y" ]; then
    echo "Stopped. Nothing was started."
    return 1
  fi
  echo "Building BlackVault image (this may take a few minutes)..."
  echo "This build is for this run only: the next update uses the published image again."
  BLACKVAULT_IMAGE="$BV_LOCAL_IMAGE" $COMPOSE build || return 1
  BV_UP_IMAGE="$BV_LOCAL_IMAGE"
  BV_BUILT=1
  return 0
}

# bv_record_image <ref>
#
# After a successful start of what bv_pull_or_build got: .env gets
# BLACKVAULT_IMAGE=<ref> after a pull (left as it is when it already says
# that), and loses BLACKVAULT_IMAGE after a local build, so Compose's
# default, the local build, is what a later `docker compose up -d` starts.
# Needs set_env_value and remove_env_value (scripts/public-url-prompts.sh)
# and env_value (scripts/compose-provider.sh), and runs in the folder that
# holds .env.
bv_record_image() {
  if [ -n "${BV_BUILT:-}" ]; then
    if env_has_key BLACKVAULT_IMAGE; then remove_env_value .env BLACKVAULT_IMAGE; fi
  elif [ "$(env_value BLACKVAULT_IMAGE)" != "$1" ]; then
    set_env_value .env BLACKVAULT_IMAGE "$1"
  fi
}

# bv_record_image_failed <ref> — the ERROR line for a bv_record_image that
# returned non-zero: what .env should have said, so it can be fixed by hand.
bv_record_image_failed() {
  if [ -n "${BV_BUILT:-}" ]; then
    echo "ERROR: could not remove BLACKVAULT_IMAGE from .env. Remove that line by hand."
  else
    echo "ERROR: could not write BLACKVAULT_IMAGE=$1 to .env. Set it by hand."
  fi
}
