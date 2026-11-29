#!/bin/bash
# An OLD update.sh against THIS tree, on REAL Linux Docker.
# Run by the `encryption-key-linux` job in .github/workflows/ci.yml, from the
# repository root (a full-history checkout), as the LAST step: it removes the
# containers of the installs the earlier steps left, because
# docker-compose.yml fixes the container name.
#
# The premise: someone installed from source before images existed, and
# their update.sh (scripts/fixtures/update.sh.develop-663523c, kept byte for
# byte) is the one that runs the next update. That script pulls this tree
# and then carries on with ITS OWN steps; it does not know about
# BLACKVAULT_SOURCE, the image or the encryption key. What it proves:
#   1. The old script exits 0, rebuilds, starts, and leaves the install in
#      build mode: .env has no BLACKVAULT_SOURCE / BLACKVAULT_IMAGE /
#      BLACKVAULT_LINE, the container runs the local build (blackvault:local,
#      not a registry image), the pull really brought this tree, and nothing
#      wrote update-history.log (only this release's update.sh does).
#   2. It created no key (the old script cannot), but secrets/ exists, so
#      Compose created the container and the app can say KEY_MISSING.
#   3. The next run, by this tree's update.sh, creates the key, starts a
#      healthy app on the same local build, keeps .env in build mode and
#      writes its history line.
set -Eeuo pipefail

TEST_USER=bvtest
TEST_UID=1234
HOME_DIR=/home/$TEST_USER
ORIGIN=$HOME_DIR/old-origin.git
OLD=$HOME_DIR/old-app
FIXTURE=scripts/fixtures/update.sh.develop-663523c
OLD_SHA=663523c
BRANCH=main

step() { echo; echo "::group::$*"; }
endstep() { echo "::endgroup::"; }
fail() { echo "::error::$*"; exit 1; }
as_user() { sudo -u "$TEST_USER" -H bash -c "cd '$OLD' && $*"; }
# has TEXT PATTERN: grep -q on a here-string (see encryption-key-linux.sh).
has() { grep -q -- "$2" <<<"$1"; }
# redact: setup tokens masked on stdin.
# shellcheck source=scripts/ci/log-redact.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/log-redact.sh"

dump_logs() {
  trap - ERR EXIT
  echo "::group::container logs (on failure)"
  as_user "docker compose logs --no-color --tail 200" 2>&1 | redact || true
  echo "::endgroup::"
}
trap 'dump_logs' ERR
# fail() exits without an ERR trap firing, so logs are dumped on any non-zero exit.
trap '[ $? -eq 0 ] || dump_logs' EXIT

wait_healthy() {
  local status=""
  for _ in $(seq 1 80); do
    status=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' blackvault 2>/dev/null || true)
    [ "$status" = "healthy" ] && return 0
    sleep 3
  done
  fail "blackvault never became healthy (last status: ${status:-none})"
}

# The image the running container was created from, as the name it was asked for.
container_image() { docker inspect --format '{{.Config.Image}}' blackvault; }

# assert_build_mode LABEL [IMAGE]: .env has none of the three image keys and the
# container does not run a registry image; with IMAGE, it runs exactly that one.
assert_build_mode() {
  local label="$1" want="${2:-}" envtxt image
  envtxt=$(sudo cat "$OLD/.env")
  for k in BLACKVAULT_SOURCE BLACKVAULT_IMAGE BLACKVAULT_LINE; do
    if has "$envtxt" "^$k="; then fail "$label: .env gained $k"; fi
  done
  image=$(container_image)
  if has "$image" "ghcr"; then fail "$label: the container runs a registry image ($image)"; fi
  if [ -n "$want" ] && [ "$image" != "$want" ]; then
    fail "$label: the container runs '$image', want the local build $want"
  fi
  echo "$label: .env has none of the three image keys; container image $image"
}

# The one-time setup-token banner is a secret: keep it out of the CI log.
show_output() { grep -vi 'setup token' <<<"$1" | redact || true; }

step "the OLD install: 663523c, built from source"
git cat-file -e "$OLD_SHA^{commit}" || fail "$OLD_SHA is not in this checkout (the job needs fetch-depth: 0)"
git merge-base --is-ancestor "$OLD_SHA" HEAD || fail "$OLD_SHA is not an ancestor of HEAD"
NEW_SHA=$(git rev-parse HEAD)
# Only one stack can own the container names.
docker ps -aq | xargs -r docker rm -f >/dev/null
id "$TEST_USER" >/dev/null 2>&1 || {
  sudo useradd --create-home --uid "$TEST_UID" --shell /bin/bash "$TEST_USER"
  sudo usermod -aG docker "$TEST_USER"
}
SRC=$HOME_DIR/old-src
sudo rm -rf "$ORIGIN" "$OLD" "$SRC"
# The runner's checkout belongs to the runner: the test user pushes from a copy.
sudo cp -a "$PWD" "$SRC"
sudo chown -R "$TEST_USER:$TEST_USER" "$SRC"
# An origin that has the old commit now and gets this tree's commit later:
# the old script's own `git pull` then fast-forwards.
sudo -u "$TEST_USER" -H bash -c "
  set -e
  # The runner's checkout is not the test user's to enter, and a --no-local
  # clone's upload-pack resolves the working directory.
  cd '$HOME_DIR'
  git init -q --bare -b $BRANCH '$ORIGIN'
  git -C '$SRC' push -q '$ORIGIN' $OLD_SHA:refs/heads/$BRANCH
  # --no-local: no hardlinks into an origin the push's auto-maintenance may be rewriting.
  git clone -q --no-local -b $BRANCH '$ORIGIN' '$OLD'
  git -C '$OLD' config user.email ci@example.invalid
  git -C '$OLD' config user.name ci
  # $OLD_SHA stores install.bat and update.bat with CRLF while its
  # .gitattributes says 'text eol=crlf', so a fresh clone shows both as
  # modified and that release's update.sh (which predates
  # clear_bat_eol_only_changes) refuses to pull. Treat them as raw for this
  # clone, as clear_bat_eol_only_changes does, so the pull starts clean.
  printf 'install.bat -text\nupdate.bat -text\n' > '$OLD/.git/info/attributes'
  [ -z \"\$(git -C '$OLD' status --porcelain -- install.bat update.bat)\" ]
"
[ "$(as_user "git rev-parse --short=7 HEAD")" = "$OLD_SHA" ] || fail "the clone is not at $OLD_SHA"
as_user "git symbolic-ref -q HEAD" >/dev/null || fail "the clone is on a detached HEAD (the update would not pull)"
as_user "mkdir -p data/db data/uploads"
as_user "umask 077 && cat > .env" <<ENVEOF
DATA_DIR=$OLD/data
PORT=3000
BLACKVAULT_DB_PROVIDER=sqlite
BLACKVAULT_PUBLIC_URL=http://localhost:3000
BLACKVAULT_TRUSTED_PROXIES=
BLACKVAULT_DIRECT_ACCESS_INITIAL=on
BLACKVAULT_ALLOW_DIRECT_ACCESS=true
ENVEOF
as_user "docker compose up -d --build"
wait_healthy
# 663523c's compose file has no image: line (Compose names the image after the
# project); blackvault:local appears once this tree's compose file is pulled.
assert_build_mode "before the update"
endstep

step "this tree becomes the origin's head; the OLD update.sh runs"
sudo -u "$TEST_USER" -H git -C "$SRC" push -q "$ORIGIN" "$NEW_SHA:refs/heads/$BRANCH"
sudo rm -rf "$SRC"
# The fixture is what the install's own update.sh is (the clone carries 663523c's copy).
cmp -s "$FIXTURE" <(as_user "cat update.sh") || fail "the clone's update.sh is not the $OLD_SHA fixture"
set +e
OUT=$(printf '\n\n\n' | as_user "./update.sh" 2>&1)
RC=$?
set -e
show_output "$OUT"
[ "$RC" = 0 ] || fail "the old update.sh exited $RC"
has "$OUT" "Pulling latest updates from GitHub" || fail "the old script did not pull"
has "$OUT" "Rebuilding BlackVault image" || fail "the old script did not rebuild"
if has "$OUT" "Restarting the update"; then fail "the old script re-executed itself (it cannot)"; fi
[ "$(as_user "git rev-parse HEAD")" = "$NEW_SHA" ] || fail "the pull did not bring this tree"
cmp -s update.sh <(as_user "cat update.sh") || fail "the pull did not replace update.sh with this tree's"
assert_build_mode "after the old script" blackvault:local
[ -d "$OLD/secrets" ] || fail "secrets/ is missing: Compose cannot create the container without it"
if sudo test -e "$OLD/secrets/blackvault_encryption_key"; then fail "the old script created a key (it cannot)"; fi
if sudo test -e "$OLD/update-history.log"; then fail "the old script wrote update-history.log (it cannot)"; fi
endstep

step "the next run, by this tree's update.sh, brings the app up healthy"
set +e
OUT=$(printf '\n\n\n' | as_user "./update.sh" 2>&1)
RC=$?
set -e
show_output "$OUT"
[ "$RC" = 0 ] || fail "update.sh exited $RC on the second run"
sudo test -f "$OLD/secrets/blackvault_encryption_key" || fail "the key was not created"
wait_healthy
assert_build_mode "after this tree's update.sh" blackvault:local
HIST=$(sudo cat "$OLD/update-history.log")
echo "$HIST"
[ "$(wc -l <<<"$HIST")" = 1 ] || fail "update-history.log should hold exactly one line"
grep -Eq ' build@[0-9a-f]{7} -> build@[0-9a-f]{7} build$' <<<"$HIST" || fail "update-history.log line is not a build-mode line"
endstep

echo "OK: an old update.sh left a build-mode install in build mode, and this tree's update.sh finished the job."
