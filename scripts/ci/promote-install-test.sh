#!/bin/bash
# promote-install-test.sh — one of promote.yml's four install legs: it
# installs, or upgrades to, the exact image promote is about to ship.
#
#   promote-install-test.sh fresh   <sqlite|postgres> <target-sha> <image-ref>
#   promote-install-test.sh upgrade <sqlite|postgres> <target-sha> <image-ref> [<from-tag>]
#
#   target-sha   the 40-hex commit being promoted (the gate's target_sha)
#   image-ref    its pinned image, <repo>:<calver>-<sha7> (the gate's image_ref)
#   from-tag     upgrade only: the <calver>-<sha7> the upgrade starts from (the
#                gate's upgrade_from). Absent: the commit origin/master is on.
#   IMAGE_DIGEST (environment, required) the sha256:<hex> manifest digest the
#                gate checked. The image the app runs at the end must be it.
#
# Run from a full clone of this repository (the promote workflow's checkout,
# fetch-depth 0), on Linux Docker, by a user with passwordless sudo. As in
# scripts/ci/encryption-key-linux.sh, everything the installer and the app
# see is done by a separate host user (uid 1234, not the runner's 1001), in
# its own clone, with the installer's questions answered on standard input.
#
# The clone's origin is a bare repository in that user's home, filled from a
# bundle of this checkout, so `git pull` in the installed update.sh brings
# exactly the commit under test and nothing else.
#
# fresh    origin's master is the target. Clone it, run its install.sh (line
#          latest, the database of the leg), then check: .env pins image-ref
#          and the container runs IMAGE_DIGEST, no migration is pending,
#          /api/health is ok and reports the target's version, the first
#          admin can be created and can sign in, and sample data of every
#          item kind (scripts/ci/promote-seed.sh) reads back
#          (scripts/ci/promote-verify.sh).
# upgrade  origin's branch (develop for a from-tag, else master) is the start
#          point. Clone it, run ITS install.sh (whatever that version's
#          installer does), create the admin, seed and read back. Then move
#          origin's branch to the target and run the INSTALLED update.sh, as a
#          person would: it pulls and hands over to the new update.sh. An
#          install the old installer left in build mode is updated with
#          --use-images, the documented way to the published image. Then
#          check: the checkout is at the target and the old update.sh handed
#          over, the image as above, migrations, health and version,
#          update-history.log, sign-in, and every seeded row and the photo
#          read back unchanged.
#
# The checks run in that order, so a failure names the first thing that is
# wrong: a target whose migration fails stops at "migrations", a target that
# loses uploads stops at the read-back of the photo.
#
# No secret reaches a command line or the log: the setup token, the admin
# password and request bodies travel in files under a mode-700 folder, and
# the installer's output and the app's log are printed with setup tokens
# masked.
set -Eeuo pipefail

CURL_CODE='%{http_code}'

TEST_USER=bvtest
TEST_UID=1234
HOME_DIR="/home/$TEST_USER"
APP="$HOME_DIR/app"
ORIGIN="$HOME_DIR/origin.git"
BASE=http://localhost:3000
ADMIN_USER=promoteci

step() { echo; echo "::group::$*"; }
endstep() { echo "::endgroup::"; }
fail() { echo "::error::$*"; exit 1; }
# has TEXT PATTERN: grep -q on a here-string, never `cmd | grep -q` (under
# pipefail an early grep exit can SIGPIPE the writer).
has() { grep -q -- "$2" <<<"$1"; }
# Runs a command line as the test user, in a folder of its own.
as_user_in() {
  local dir="$1"
  shift
  sudo -u "$TEST_USER" -H bash -c "cd '$dir' && $*"
}
as_user() { as_user_in "$APP" "$@"; }
# redact: setup tokens masked on stdin.
# shellcheck source=scripts/ci/log-redact.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/log-redact.sh"
# The value of a non-secret .env key (the file is the test user's, mode 600).
env_line() { sudo sed -n "s/^$1=//p" "$APP/.env" | tail -n 1; }

usage() {
  echo "usage: promote-install-test.sh <fresh|upgrade> <sqlite|postgres> <target-sha> <image-ref> [<from-tag>]" >&2
  exit 2
}

[ $# -ge 4 ] && [ $# -le 5 ] || usage
MODE="$1"
DB="$2"
TARGET_SHA="$3"
IMAGE_REF="$4"
FROM_TAG="${5:-}"
case "$MODE" in fresh | upgrade) ;; *) usage ;; esac
case "$DB" in sqlite | postgres) ;; *) usage ;; esac
[ "$MODE" = "upgrade" ] || [ -z "$FROM_TAG" ] || fail "a from-tag is for the upgrade leg only"

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO"
# shellcheck source=scripts/image-ref.sh
. ./scripts/image-ref.sh

[[ "$TARGET_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "target-sha must be a full 40-hex commit"
git cat-file -e "$TARGET_SHA^{commit}" 2>/dev/null || fail "commit $TARGET_SHA is not in this checkout (fetch-depth 0?)"
TARGET_TAG="$(bv_image_tag "$TARGET_SHA")"
[ "${IMAGE_REF##*:}" = "$TARGET_TAG" ] || fail "image-ref $IMAGE_REF is not the pinned image of $TARGET_SHA ($TARGET_TAG)"
IMAGE_REPO="${IMAGE_REF%:*}"
[[ "${IMAGE_DIGEST:-}" =~ ^sha256:[0-9a-f]{64}$ ]] || fail "IMAGE_DIGEST must be sha256:<64 hex>"

# Step time limits, in seconds. Their sum, plus the health waits (4 min after
# an install, 2 after the update) and the few seconds of API calls, stays
# several minutes under the leg's job limit in promote.yml (fresh 30 min:
# 10+3+2+4 = 19; upgrade 45 min: 16+12+3+2+4+2 = 39), so a step that hangs is
# stopped here, and the EXIT trap still prints the app's log, before the job
# limit kills everything. A timed-out step fails like any other (exit 124).
if [ "$MODE" = "fresh" ]; then
  T_INSTALL=600
else
  T_INSTALL=960
fi
T_UPDATE=720
T_PULL=180
T_MIGRATE=120
T_LOGS=60
# timeout_for SECONDS CMD...: TERM after SECONDS, KILL 20 s later.
timeout_for() {
  local s="$1"
  shift
  timeout -k 20 "$s" "$@"
}
# step_failed WHAT RC SECONDS: why a timed step failed.
step_failed() {
  if [ "$2" -eq 124 ] || [ "$2" -eq 137 ]; then
    echo "$1 did not finish within $3 s"
  else
    echo "$1 exited $2"
  fi
}

WORK="$(mktemp -d)"
chmod 700 "$WORK"
# Read by the test user: the bundle and the installer's answers. No secrets.
SHARE="$(mktemp -d)"
chmod 755 "$SHARE"
BUNDLE="$SHARE/repo.bundle"
JAR="$WORK/cookies"

dump_logs() {
  sudo test -d "$APP" || return 0
  echo "::group::container logs (on failure)"
  timeout_for "$T_LOGS" sudo -u "$TEST_USER" -H bash -c "cd '$APP' && docker compose logs --no-color --tail 200" 2>&1 | redact || true
  echo "::endgroup::"
}
on_exit() {
  local rc=$?
  [ "$rc" -eq 0 ] || dump_logs
  rm -rf "$WORK"
  exit "$rc"
}
trap on_exit EXIT

# wait_healthy [SECONDS]: until the blackvault container reports healthy, or
# fails after SECONDS (default 240).
wait_healthy() {
  local status="" tries=$(((${1:-240} + 2) / 3))
  for _ in $(seq 1 "$tries"); do
    status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' blackvault 2>/dev/null || true)
    [ "$status" = "healthy" ] && return 0
    sleep 3
  done
  fail "health: blackvault never became healthy (last status: ${status:-none})"
}

# make_origin BRANCH BUNDLE_REF: the bare origin with BRANCH at that commit,
# and the test user's clone of it on BRANCH. --no-local: a local clone
# hardlinks the origin's files, and aborts ("hardlink different from source")
# when the auto-maintenance the fetch started rewrites one of them meanwhile.
make_origin() {
  local branch="$1" ref="$2"
  as_user_in "$HOME_DIR" "git -c init.defaultBranch='$branch' init -q --bare '$ORIGIN' &&
    git -C '$ORIGIN' fetch -q '$BUNDLE' 'refs/bv-promote/$ref:refs/heads/$branch' &&
    git clone -q --no-local --branch '$branch' '$ORIGIN' '$APP'"
}

# install_answers SHA LINE: what a person types into SHA's install.sh, one
# answer per line. The line question exists only in installers that install
# images (install_line_prompt); older ones start at the data folder.
install_answers() {
  if has "$(git show "$1:install.sh")" 'install_line_prompt'; then
    echo "$2"
  fi
  echo ""                                    # data folder: the default, <clone>/data
  echo ""                                    # port: 3000
  echo "$BASE"                               # public URL
  echo ""                                    # trusted proxies: none
  echo "y"                                   # allow direct access until a proxy is set up
  if [ "$DB" = "postgres" ]; then echo 1; else echo 2; fi
  echo "n"                                   # build locally? Only asked when the image cannot be had
}

# run_install SHA LINE: the clone's own install.sh as the test user.
run_install() {
  local rc=0
  install_answers "$1" "$2" >"$SHARE/install-answers"
  chmod 644 "$SHARE/install-answers"
  timeout_for "$T_INSTALL" sudo -u "$TEST_USER" -H bash -c \
    "cd '$APP' && BV_IMAGE_WAIT_S=300 BV_IMAGE_WAIT_INTERVAL_S=10 ./install.sh" \
    <"$SHARE/install-answers" >"$WORK/install.log" 2>&1 || rc=$?
  redact <"$WORK/install.log" | tail -n 60
  [ "$rc" -eq 0 ] || fail "install: $(step_failed install.sh "$rc" "$T_INSTALL") (output above)"
}

# check_image REF [DIGEST]: .env pins REF in image mode, the container runs
# REF, and, with DIGEST, REF is the image of that manifest digest.
check_image() {
  local ref="$1" digest="${2:-}" pinned running tagged by_digest
  pinned="$(env_line BLACKVAULT_IMAGE)"
  [ "$pinned" = "$ref" ] || fail "image: .env pins '${pinned:-nothing}', want $ref"
  [ "$(env_line BLACKVAULT_SOURCE)" = "image" ] || fail "image: .env does not say BLACKVAULT_SOURCE=image"
  running="$(docker inspect --format '{{.Image}}' blackvault)" || fail "image: no blackvault container"
  tagged="$(docker image inspect --format '{{.Id}}' "$ref")" || fail "image: $ref is not on this machine"
  [ "$running" = "$tagged" ] || fail "image: the container runs $running, and $ref is $tagged"
  echo "image: .env pins $ref and the container runs it ($running)"
  if [ -n "$digest" ]; then
    echo "image: RepoDigests of $ref: $(docker image inspect --format '{{json .RepoDigests}}' "$ref")"
    timeout_for "$T_PULL" docker pull -q "$IMAGE_REPO@$digest" >/dev/null || fail "image: cannot pull $IMAGE_REPO@$digest"
    by_digest="$(docker image inspect --format '{{.Id}}' "$IMAGE_REPO@$digest")"
    [ "$running" = "$by_digest" ] ||
      fail "image: the container runs $running, and the digest the gate checked ($digest) is $by_digest"
    echo "image: it is the manifest the gate checked, $digest"
  fi
}

# check_migrations: the app's own Prisma CLI, in a one-off container of the
# installed image, finds no pending or failed migration.
check_migrations() {
  local out rc=0
  out="$(timeout_for "$T_MIGRATE" sudo -u "$TEST_USER" -H bash -c \
    "cd '$APP' && docker compose run --rm -T blackvault node node_modules/prisma/build/index.js migrate status --schema prisma/$DB/schema.prisma" \
    2>&1)" || rc=$?
  echo "$out" | redact | tail -n 30
  echo "app log, migrate deploy:"
  as_user "docker compose logs --no-color blackvault" 2>&1 | grep -iE 'migration|P30[0-9]{2}' | redact | tail -n 20 || true
  [ "$rc" -eq 0 ] || fail "migrations: $(step_failed "prisma migrate status" "$rc" "$T_MIGRATE") (output above)"
  has "$out" "Database schema is up to date" || fail "migrations: prisma migrate status does not say the schema is up to date"
  echo "migrations: every migration is applied ($DB)"
}

# check_health [VERSION]: /api/health answers 200, ok, and VERSION when given.
# Prints the version it reports.
check_health() {
  local want="${1:-}" code version
  code="$(curl -sS -o "$WORK/health.json" -w "$CURL_CODE" "$BASE/api/health")" || fail "health: no answer from $BASE"
  [ "$code" = "200" ] || fail "health: HTTP $code $(cat "$WORK/health.json")"
  jq -e '.status == "ok" and .database == "ok"' "$WORK/health.json" >/dev/null || fail "health: $(cat "$WORK/health.json")"
  version="$(jq -r .version "$WORK/health.json")"
  if [ -n "$want" ]; then
    [ "$version" = "$want" ] || fail "health: the app reports version '$version', want $want"
  fi
  echo "health: ok, version $version"
}

# create_admin: the first admin, with the setup token from the app's log. The
# token and the password are written to files and read by jq from there.
create_admin() {
  local logs line code
  logs="$(as_user "docker compose logs --no-color blackvault" 2>&1 || true)"
  # A new token at every start while no admin exists: only the last line of
  # either kind counts (scripts/setup-token.sh).
  line="$(grep -F -e '[auth] Setup token:' -e '[auth] First admin created' <<<"$logs" | tail -n 1 || true)"
  logs=""
  (umask 077 && grep -oE '[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}' <<<"$line" | head -n 1 >"$WORK/setup-token") || true
  line=""
  [ -s "$WORK/setup-token" ] || fail "account: no setup token in the app's log"
  (umask 077 && openssl rand -hex 16 >"$WORK/password")
  (umask 077 && jq -n --rawfile c "$WORK/setup-token" --rawfile p "$WORK/password" --arg u "$ADMIN_USER" \
    '{setupCode: ($c | rtrimstr("\n")), username: $u, displayName: "Promote CI", password: ($p | rtrimstr("\n"))}' \
    >"$WORK/setup.json")
  code="$(curl -sS -c "$JAR" -b "$JAR" -H 'Content-Type: application/json' -H "Origin: $BASE" \
    --data-binary "@$WORK/setup.json" -o "$WORK/setup.out" -w "$CURL_CODE" "$BASE/api/auth/setup")" ||
    fail "account: no answer from /api/auth/setup"
  rm -f "$WORK/setup.json" "$WORK/setup-token"
  [ "$code" = "201" ] || fail "account: setup answered HTTP $code $(cat "$WORK/setup.out")"
  [ "$(jq -r .user.role "$WORK/setup.out")" = "ADMIN" ] || fail "account: setup did not create an admin"
  echo "account: first admin $ADMIN_USER created"
}

# check_login JAR: signs in with the password file into a new cookie jar and
# reads an authenticated route with it; the same route without a session is
# refused, so the check can fail.
check_login() {
  local jar="$1" code
  rm -f "$jar"
  (umask 077 && jq -n --rawfile p "$WORK/password" --arg u "$ADMIN_USER" \
    '{username: $u, password: ($p | rtrimstr("\n"))}' >"$WORK/login.json")
  code="$(curl -sS -c "$jar" -b "$jar" -H 'Content-Type: application/json' -H "Origin: $BASE" \
    --data-binary "@$WORK/login.json" -o "$WORK/login.out" -w "$CURL_CODE" "$BASE/api/auth/login")" ||
    fail "login: no answer from /api/auth/login"
  rm -f "$WORK/login.json"
  [ "$code" = "200" ] || fail "login: HTTP $code $(cat "$WORK/login.out")"
  code="$(curl -sS -b "$jar" -o /dev/null -w "$CURL_CODE" "$BASE/api/firearms")" || fail "login: no answer"
  [ "$code" = "200" ] || fail "login: signed in, GET /api/firearms answered HTTP $code"
  # Signed out, the proxy decides from its own cached "does any account exist"
  # answer (src/lib/auth/setup-state.ts), which can still say no for up to 5 s
  # after the first admin was created: 503 "Setup required" until then.
  local _
  for _ in $(seq 1 15); do
    code="$(curl -sS -o /dev/null -w "$CURL_CODE" "$BASE/api/firearms")" || fail "login: no answer"
    [ "$code" = "503" ] || break
    sleep 1
  done
  [ "$code" = "401" ] || fail "login: signed out, GET /api/firearms answered HTTP $code, want 401"
  echo "login: $ADMIN_USER signs in; signed out is refused"
}

# seed SHA: sample data of every item kind SHA's registry lists.
seed() {
  git show "$1:src/lib/photos/owner.ts" >"$WORK/owner.ts" 2>/dev/null ||
    fail "seed: ${1:0:7} has no src/lib/photos/owner.ts, the item-kind registry"
  bash "$REPO/scripts/ci/promote-seed.sh" "$BASE" "$JAR" "$WORK/owner.ts" "$WORK/expected.json"
}

verify() {
  bash "$REPO/scripts/ci/promote-verify.sh" "$BASE" "$1" "$WORK/expected.json"
}

# ---------------------------------------------------------------------------
step "test user (uid $TEST_UID, not 1001) and a bundle of the commits under test"
sudo useradd --create-home --uid "$TEST_UID" --shell /bin/bash "$TEST_USER"
sudo usermod -aG docker "$TEST_USER"
git update-ref refs/bv-promote/target "$TARGET_SHA"
BUNDLE_REFS=(refs/bv-promote/target)
if [ "$MODE" = "upgrade" ]; then
  if [ -n "$FROM_TAG" ]; then
    bv_is_image_tag "$FROM_TAG" || fail "from-tag must be a <calver>-<sha7> image tag"
    FROM_SHA="$(git rev-parse -q --verify "${FROM_TAG##*-}^{commit}" 2>/dev/null)" ||
      fail "from-tag $FROM_TAG: ${FROM_TAG##*-} does not name exactly one commit here"
    [ "$(bv_image_tag "$FROM_SHA")" = "$FROM_TAG" ] || fail "from-tag $FROM_TAG is not the tag of ${FROM_SHA:0:7} ($(bv_image_tag "$FROM_SHA"))"
    # A from-tag is a develop install's version (spec section 9).
    BRANCH=develop
    LINE=develop
  else
    FROM_SHA="$(git rev-parse -q --verify "refs/remotes/origin/master^{commit}")" || fail "no origin/master in this checkout"
    BRANCH=master
    LINE=latest
  fi
  [ "$FROM_SHA" != "$TARGET_SHA" ] || fail "the upgrade starts at the target itself"
  git merge-base --is-ancestor "$FROM_SHA" "$TARGET_SHA" ||
    fail "${FROM_SHA:0:7} is not an ancestor of the target: the installed update.sh's git pull could not fast-forward"
  # The leg checks below that the installed update.sh hands over to the pulled
  # one; a start point whose update.sh cannot is too old to start from.
  has "$(git show "$FROM_SHA:update.sh" 2>/dev/null)" "Restarting the update with the new update.sh" ||
    fail "start point too old: ${FROM_SHA:0:7}'s update.sh does not hand over to the pulled update.sh. Set upgrade_from to a later version."
  git cat-file -e "$FROM_SHA:scripts/public-url-prompts.sh" 2>/dev/null ||
    fail "${FROM_SHA:0:7} predates the installer this test drives (no scripts/public-url-prompts.sh). Set upgrade_from to a later version."
  FROM_IMAGE_TAG="$(bv_image_tag "$FROM_SHA")"
  git update-ref refs/bv-promote/from "$FROM_SHA"
  BUNDLE_REFS+=(refs/bv-promote/from)
  echo "upgrade: $BRANCH at ${FROM_SHA:0:7} ($FROM_IMAGE_TAG) -> ${TARGET_SHA:0:7} ($TARGET_TAG)"
else
  echo "fresh: master at ${TARGET_SHA:0:7} ($TARGET_TAG)"
fi
git bundle create -q "$BUNDLE" "${BUNDLE_REFS[@]}"
chmod 644 "$BUNDLE"
id "$TEST_USER"
endstep

if [ "$MODE" = "fresh" ]; then
  step "fresh: install.sh of the target ($DB, line latest)"
  make_origin master target
  run_install "$TARGET_SHA" latest
  [ "$(as_user "git rev-parse HEAD")" = "$TARGET_SHA" ] || fail "install: the checkout is not at the target"
  [ "$(env_line BLACKVAULT_LINE)" = "latest" ] || fail "install: .env does not say BLACKVAULT_LINE=latest"
  wait_healthy
  endstep

  step "image"
  check_image "$IMAGE_REF" "$IMAGE_DIGEST"
  endstep

  step "migrations"
  check_migrations
  endstep

  step "health"
  check_health "$TARGET_TAG"
  endstep

  step "account and sign-in"
  create_admin
  check_login "$WORK/cookies-login"
  endstep

  step "sample data of every item kind, and a photo"
  seed "$TARGET_SHA"
  verify "$JAR"
  endstep

  timeout_for "$T_LOGS" sudo -u "$TEST_USER" -H bash -c "cd '$APP' && docker compose down" || true
  echo "fresh install of $IMAGE_REF on $DB verified"
  exit 0
fi

step "upgrade: install.sh of the start point ${FROM_SHA:0:7} ($DB)"
make_origin "$BRANCH" from
run_install "$FROM_SHA" "$LINE"
wait_healthy
FROM_SOURCE="$(env_line BLACKVAULT_SOURCE)"
if [ "$FROM_SOURCE" = "image" ]; then
  check_image "${IMAGE_REPO}:$FROM_IMAGE_TAG"
  check_health "$FROM_IMAGE_TAG"
else
  echo "the start point's installer built from source (BLACKVAULT_SOURCE=${FROM_SOURCE:-absent})"
  check_health
fi
endstep

step "upgrade: first admin, and sample data of every item kind on the start point"
create_admin
seed "$FROM_SHA"
# Read back before the upgrade too: a failure after it is then the upgrade's.
verify "$JAR"
endstep

step "upgrade: origin's $BRANCH moves to the target; the INSTALLED update.sh runs"
as_user_in "$HOME_DIR" "git -C '$ORIGIN' fetch -q '$BUNDLE' '+refs/bv-promote/target:refs/heads/$BRANCH'"
UPDATE_ARGS=""
if [ "$FROM_SOURCE" != "image" ]; then
  UPDATE_ARGS="--use-images"
  echo "a build-mode install moves to the published image with ./update.sh --use-images"
fi
printf 'y\n' >"$SHARE/update-answers" # the public URL is still current
chmod 644 "$SHARE/update-answers"
UPDATE_RC=0
timeout_for "$T_UPDATE" sudo -u "$TEST_USER" -H bash -c \
  "cd '$APP' && BV_IMAGE_WAIT_S=300 BV_IMAGE_WAIT_INTERVAL_S=10 ./update.sh $UPDATE_ARGS" \
  <"$SHARE/update-answers" >"$WORK/update.log" 2>&1 || UPDATE_RC=$?
redact <"$WORK/update.log" | tail -n 80
endstep

step "update: the checkout, and the hand-over to the new update.sh"
[ "$(as_user "git rev-parse HEAD")" = "$TARGET_SHA" ] ||
  fail "update: the checkout is at $(as_user "git rev-parse HEAD"), not the target (update.sh exited $UPDATE_RC)"
has "$(cat "$WORK/update.log")" "Restarting the update with the new update.sh" ||
  fail "update: the installed update.sh did not hand over to the pulled one (update.sh exited $UPDATE_RC)"
echo "update: the checkout is at the target, and the installed update.sh handed over"
endstep

step "image"
check_image "$IMAGE_REF" "$IMAGE_DIGEST"
endstep

step "migrations"
check_migrations
endstep

step "update: exit status and health"
[ "$UPDATE_RC" -eq 0 ] || fail "update: $(step_failed update.sh "$UPDATE_RC" "$T_UPDATE") (output above)"
wait_healthy 120
check_health "$TARGET_TAG"
HISTORY="$(sudo tail -n 1 "$APP/update-history.log" 2>/dev/null || true)"
echo "update-history.log: $HISTORY"
has "$HISTORY" " -> $TARGET_TAG image$" || fail "update: update-history.log does not end with the move to $TARGET_TAG (image)"
endstep

step "sign-in, and every seeded row and the photo, after the upgrade"
check_login "$WORK/cookies-after"
verify "$WORK/cookies-after"
endstep

timeout_for "$T_LOGS" sudo -u "$TEST_USER" -H bash -c "cd '$APP' && docker compose down" || true
echo "upgrade ${FROM_SHA:0:7} -> $IMAGE_REF on $DB verified"
