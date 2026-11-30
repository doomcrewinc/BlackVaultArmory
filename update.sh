#!/bin/bash
set -e

# .env and docker-compose.yml live next to this script: always run from here.
cd "$(dirname "$0")"

echo "╔══════════════════════════════════════╗"
echo "║   BlackVault — Update Script         ║"
echo "╚══════════════════════════════════════╝"
echo ""

# shellcheck source=scripts/compose-provider.sh
. ./scripts/compose-provider.sh
# shellcheck source=scripts/backup-common.sh
. ./scripts/backup-common.sh
# shellcheck source=scripts/public-url-prompts.sh
. ./scripts/public-url-prompts.sh
# shellcheck source=scripts/setup-token.sh
. ./scripts/setup-token.sh
# shellcheck source=scripts/encryption-key.sh
. ./scripts/encryption-key.sh
# shellcheck source=scripts/image-ref.sh
. ./scripts/image-ref.sh

# ── Options ───────────────────────────────────────────────────
# --use-images: move this install to the published image (BLACKVAULT_SOURCE=
# image), then update. Checked before anything is touched. A re-run of this
# script (after the pull or a line switch) gets the same arguments.
USE_IMAGES=""
for arg in "$@"; do
  case "$arg" in
    --use-images) USE_IMAGES=1 ;;
    *)
      echo "ERROR: unknown option \"$arg\". The only option is --use-images."
      echo "       Nothing was changed."
      exit 1
      ;;
  esac
done

# 0 when this folder is a git checkout that git can work with. A ZIP install
# has no .git (the folder may still sit inside some other repository).
is_git_checkout() {
  [ -e .git ] && command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree >/dev/null 2>&1
}

# Image mode pins the image to the checked-out commit, so it needs git.
if [ -n "$USE_IMAGES" ] && ! is_git_checkout; then
  if [ -e .git ]; then
    echo "ERROR: --use-images needs git, and git was not found. Install git and run"
    echo "       ./update.sh --use-images again."
  else
    echo "ERROR: --use-images needs a git checkout, and this install is not one (a ZIP"
    echo "       download builds from source). To run the published image, re-install"
    echo "       from a clone: git clone https://github.com/doomcrewinc/BlackVaultArmory.git"
  fi
  echo "       Nothing was changed."
  exit 1
fi

# ── install.bat / update.bat line endings ──
# Releases before this one stored install.bat and update.bat with CRLF in
# the index while .gitattributes says `text eol=crlf`, so Git reports both as
# modified on every checkout, and a pull that changes them aborts ("Your
# local changes ... would be overwritten"). When the ONLY difference is line
# endings, Git is made to re-check the two files byte for byte (a temporary
# `-text` in .git/info/attributes, then `git update-index --refresh`), which
# records them as unchanged: they ARE the committed bytes. `git checkout --
# <file>` does not help (it rewrites the same bytes and Git still reports them
# modified), and no file is rewritten. Real local edits are left alone.
# update.bat mirrors this in :clear_eol_only_change.
#
# The override must never outlive this script: left behind, every later
# checkout would write the .bat files with LF on Windows. So each added line
# carries the marker attribute `blackvault-update` (a `# comment` cannot be
# used: Git rejects a line with a trailing `#` token and ignores the whole
# line), EXIT/INT/TERM restore the file, and every run first strips marked
# lines left by a run that could not restore (SIGKILL, power loss).
BV_EOL_MARK="blackvault-update"
BV_EOL_ATTRS=""
BV_EOL_BACKUP=""
BV_EOL_ACTIVE=""

# Self-heal: removes override lines (and backups) left by an interrupted run.
heal_bat_eol_override() {
  local attrs tmp b
  git rev-parse --git-dir >/dev/null 2>&1 || return 0
  attrs=$(git rev-parse --git-path info/attributes 2>/dev/null) || return 0
  for b in "$attrs".blackvault-update.*; do
    if [ -e "$b" ]; then rm -f "$b"; fi
  done
  [ -f "$attrs" ] || return 0
  grep -q " $BV_EOL_MARK\$" "$attrs" || return 0
  echo "Removing a line-ending override left in .git/info/attributes by an interrupted update..."
  tmp="$attrs.blackvault-heal.$$"
  grep -v " $BV_EOL_MARK\$" "$attrs" > "$tmp" || true
  if [ -s "$tmp" ]; then mv -f "$tmp" "$attrs"; else rm -f "$tmp" "$attrs"; fi
}

# Puts .git/info/attributes back exactly as it was. Safe to call twice.
restore_bat_eol_override() {
  [ -n "$BV_EOL_ACTIVE" ] || return 0
  BV_EOL_ACTIVE=""
  if [ -n "$BV_EOL_BACKUP" ]; then mv -f "$BV_EOL_BACKUP" "$BV_EOL_ATTRS"; else rm -f "$BV_EOL_ATTRS"; fi
  # Whatever happened, no marked line may survive.
  heal_bat_eol_override >/dev/null 2>&1 || true
}

clear_bat_eol_only_changes() {
  git diff --quiet -- install.bat update.bat 2>/dev/null && return 0
  if ! git diff --ignore-cr-at-eol --quiet -- install.bat update.bat 2>/dev/null; then
    echo "Note: install.bat or update.bat has local edits; they are left alone."
    return 0
  fi
  echo "Clearing a line-ending-only difference in install.bat / update.bat before pulling..."
  BV_EOL_ATTRS=$(git rev-parse --git-path info/attributes) || return 0
  mkdir -p "$(dirname "$BV_EOL_ATTRS")" || return 0
  BV_EOL_BACKUP=""
  if [ -f "$BV_EOL_ATTRS" ]; then
    BV_EOL_BACKUP="$BV_EOL_ATTRS.blackvault-update.$$"
    cp -p "$BV_EOL_ATTRS" "$BV_EOL_BACKUP" || return 0
  fi
  BV_EOL_ACTIVE=1
  trap 'restore_bat_eol_override' EXIT
  trap 'restore_bat_eol_override; exit 130' INT
  trap 'restore_bat_eol_override; exit 143' TERM
  # An existing file without a final newline: start our lines on a new one.
  if [ -s "$BV_EOL_ATTRS" ] && [ -n "$(tail -c 1 "$BV_EOL_ATTRS")" ]; then
    printf '\n' >> "$BV_EOL_ATTRS"
  fi
  printf 'install.bat -text %s\nupdate.bat -text %s\n' "$BV_EOL_MARK" "$BV_EOL_MARK" >> "$BV_EOL_ATTRS"
  # The files must be older than the index Git writes next, or Git treats
  # them as "racily clean" and compares them again with the normal attributes.
  sleep 1
  git update-index -q --refresh >/dev/null 2>&1 || true
  restore_bat_eol_override
  trap - EXIT INT TERM
}

# Every run, before anything else.
heal_bat_eol_override


# ── Docker Compose v2.20+ ─────────────────────────────────────
# docker-compose.yml needs it. Exits before anything is touched (no .env
# change, no git pull, no rebuild) when it is missing or older, so the
# running BlackVault keeps running.
require_compose

# ── Migrate .blackvault.env → .env ────────────────────────────
if [ ! -f ".env" ] && [ -f ".blackvault.env" ]; then
  echo "Migrating .blackvault.env to .env (one-time)..."
  cp .blackvault.env .env
  echo "Done. .blackvault.env kept as backup."
  echo ""
fi

# ── Check for .env at all ─────────────────────────────────────
if [ ! -f ".env" ]; then
  echo "⚠  No .env file found. BlackVault may not be configured."
  echo "   If this is a fresh clone, run ./install.sh first."
  echo "   Continuing with Docker defaults (DATA_DIR=./data)..."
  echo ""
fi

# ── Database provider ─────────────────────────────────────────
# There is one compose file, and plain `$COMPOSE` reads .env: COMPOSE_PROFILES=
# postgres there runs PostgreSQL, no profile runs SQLite. The provider below
# only drives the preflight checks.
# docker compose must get the BLACKVAULT_* keys from .env only, never from
# this shell's environment (a shell variable would override .env).
# BLACKVAULT_UPLOADS_SNAPSHOT is set below only for the one `up` after the
# uploads snapshot; an inherited value must never reach it.
unset BLACKVAULT_DATABASE_URL BLACKVAULT_DB_PROVIDER BLACKVAULT_POSTGRES_PASSWORD BLACKVAULT_UPLOADS_SNAPSHOT BLACKVAULT_IMAGE
# "Nothing was rebuilt or restarted", not "pulled": this point is reached a
# second time after the pull, when the new update.sh is started.
env_require_readable BLACKVAULT_DB_PROVIDER "Nothing was rebuilt or restarted." || exit 1
DB_PROVIDER=$(provider_from_env)
echo "Database provider: $DB_PROVIDER"

# ── Read DATA_DIR from .env ────────────────────────────────────
# Only surrounding whitespace and quotes are stripped: paths may contain spaces.
# An unreadable DATA_DIR (see scripts/compose-provider.sh) stops here, before
# the pull: the folder Compose will use is not known, so nothing below can be
# checked or snapshotted, and no other folder is put in its place.
env_require_readable DATA_DIR "Nothing was rebuilt or restarted." || exit 1
ACTIVE_DATA_DIR=$(env_value DATA_DIR)

# ── Line and image keys ───────────────────────────────────────
# BLACKVAULT_LINE (latest | develop; absent = stay on the checked-out
# branch), BLACKVAULT_SOURCE (image | build; absent = build) and
# BLACKVAULT_IMAGE (the pinned image, written by this script and install.sh).
# Checked here, before the pull, so a line that cannot be used stops the
# update with nothing pulled.
env_require_readable BLACKVAULT_LINE "Nothing was rebuilt or restarted." || exit 1
env_require_readable BLACKVAULT_SOURCE "Nothing was rebuilt or restarted." || exit 1
env_require_readable BLACKVAULT_IMAGE "Nothing was rebuilt or restarted." || exit 1
LINE=$(env_value BLACKVAULT_LINE)
LINE_BRANCH=""
if [ -n "$LINE" ] && ! LINE_BRANCH=$(bv_line_branch "$LINE"); then
  echo "ERROR: unknown line \"$LINE\" in BLACKVAULT_LINE (.env): use latest or develop."
  echo "       Nothing was rebuilt or restarted."
  exit 1
fi

# ── Preflight: verify the database exists ─────────────────────
if [ "$DB_PROVIDER" != "sqlite" ]; then
  check_postgres_env || true
fi
# A DATA_DIR folder that does not exist is most often a disk or a network
# share that is not mounted. Starting the app would create a new, empty
# database in its place, and pointing .env at another folder would last
# beyond the next mount: stop here, before the pull, with .env as it is.
if [[ -n "$ACTIVE_DATA_DIR" && ! -d "$ACTIVE_DATA_DIR" ]]; then
  {
    echo "ERROR: the data folder that DATA_DIR in .env names does not exist:"
    echo "         $ACTIVE_DATA_DIR"
    echo "       If it is on a disk or a network share, is that mounted? Mount it and"
    echo "       run ./update.sh again. If the data has moved, set DATA_DIR in .env to"
    echo "       the folder that holds it. .env was not changed."
    echo "       Nothing was rebuilt or restarted."
  } >&2
  exit 1
fi
if [ -n "$ACTIVE_DATA_DIR" ] && [ "$DB_PROVIDER" != "sqlite" ]; then
  # PostgreSQL keeps its cluster in $DATA_DIR/postgres. DATA_DIR is never
  # relocated here: moving it would bring up a new, empty database.
  if [ -d "$ACTIVE_DATA_DIR/postgres" ]; then
    echo "PostgreSQL data verified at: $ACTIVE_DATA_DIR/postgres"
  else
    echo "⚠  WARNING: No PostgreSQL data found at: $ACTIVE_DATA_DIR/postgres"
    echo "   DATA_DIR in .env is left unchanged. If your data lives elsewhere,"
    echo "   fix DATA_DIR in .env and re-run ./update.sh."
  fi
elif [ -n "$ACTIVE_DATA_DIR" ]; then
  DB_PATH="$ACTIVE_DATA_DIR/db/vault.db"
  if [ ! -f "$DB_PATH" ]; then
    echo "⚠  WARNING: No database found at expected location:"
    echo "   $DB_PATH"
    echo ""
    # Check legacy locations (SQLite installs only)
    LEGACY_DB=""
    if [ -f "./data/db/vault.db" ]; then
      LEGACY_DB="$(pwd)/data/db/vault.db"
    elif [ -f "$HOME/.blackvault/db/vault.db" ]; then
      LEGACY_DB="$HOME/.blackvault/db/vault.db"
    fi
    if [ -n "$LEGACY_DB" ]; then
      LEGACY_DATA_DIR=$(dirname "$(dirname "$LEGACY_DB")")
      echo "   A database was found in another folder: $LEGACY_DB"
      # .env is repointed only when someone at a terminal says yes (default
      # no). With no terminal (cron, a pipe) nobody is asked. The run started
      # over after the pull (BLACKVAULT_UPDATE_REEXEC) does not ask again:
      # the first run already asked, or could not.
      REPOINT="n"
      if [[ -t 0 && -z "${BLACKVAULT_UPDATE_REEXEC:-}" ]]; then
        echo "   If DATA_DIR names a disk or a share that is not fully mounted, answer n."
        REPOINT=$(prompt_yes_no "   Point DATA_DIR in .env at $LEGACY_DATA_DIR?" n)
      fi
      if [[ "$REPOINT" = "y" ]]; then
        echo "   Repointing DATA_DIR in .env:"
        echo "     $ACTIVE_DATA_DIR  →  $LEGACY_DATA_DIR"
        sed -i.bak "s|^DATA_DIR=.*|DATA_DIR=$LEGACY_DATA_DIR|" .env
        # A DATA_DIR line in another form (export, spaces around =) is not
        # rewritten by the sed above: add a plain line after it, which wins.
        if [[ "$(env_value DATA_DIR)" != "$LEGACY_DATA_DIR" ]]; then
          set_env_value .env DATA_DIR "$LEGACY_DATA_DIR"
        fi
        ACTIVE_DATA_DIR="$LEGACY_DATA_DIR"
        echo "   .env updated. Continuing update..."
      else
        echo "⚠  WARNING: DATA_DIR in .env is left unchanged ($ACTIVE_DATA_DIR)."
        echo "   If the database in $LEGACY_DATA_DIR is your data, set this line in"
        echo "   .env by hand and run ./update.sh again:"
        echo "     DATA_DIR=$LEGACY_DATA_DIR"
        echo "   Continuing update..."
      fi
      echo ""
    else
      echo "   No existing database found in any known location."
      echo "   This may be a fresh install — continuing."
    fi
  else
    echo "Database verified at: $DB_PATH"
  fi
fi

echo ""

# ── Pull latest code ──────────────────────────────────────────
# `git pull` replaces this file, but bash keeps running the copy it already
# opened: everything below would be the OLD script's steps. So when the pull
# brought anything new, start over with the new update.sh. The pull is
# skipped on that second run (BLACKVAULT_UPDATE_REEXEC=1); everything before
# this point is safe to run twice. The commit that was checked out before the
# pull travels to the second run in BV_UPDATE_FROM_SHA, for the "from" of the
# history line. An older update.sh does not pass it; its pull left that
# commit in ORIG_HEAD instead.
# A detached HEAD (a commit checked out on purpose) is not pulled.
FROM_SHA=""
if [ -n "${BLACKVAULT_UPDATE_REEXEC:-}" ]; then
  FROM_SHA="${BV_UPDATE_FROM_SHA:-}"
  if [ -z "$FROM_SHA" ] && git rev-parse --git-dir > /dev/null 2>&1; then
    FROM_SHA=$(git rev-parse -q --verify ORIG_HEAD 2>/dev/null || true)
  fi
elif git rev-parse --git-dir > /dev/null 2>&1; then
  FROM_SHA=$(git rev-parse HEAD 2>/dev/null || true)
fi
unset BV_UPDATE_FROM_SHA
if git rev-parse --git-dir > /dev/null 2>&1; then
  if [ -n "${BLACKVAULT_UPDATE_REEXEC:-}" ]; then
    echo "Running the updated update.sh."
    echo ""
  elif ! git symbolic-ref -q HEAD >/dev/null 2>&1; then
    echo "Note: this checkout is on a detached HEAD; it is not pulled and stays on this commit."
    echo ""
  else
    clear_bat_eol_only_changes
    echo "Pulling latest updates from GitHub..."
    HEAD_BEFORE=$(git rev-parse HEAD 2>/dev/null || true)
    git pull
    echo ""
    if [ "$(git rev-parse HEAD 2>/dev/null || true)" != "$HEAD_BEFORE" ]; then
      echo "Restarting the update with the new update.sh..."
      echo ""
      BLACKVAULT_UPDATE_REEXEC=1 BV_UPDATE_FROM_SHA="$FROM_SHA" exec bash ./update.sh "$@"
    fi
  fi
fi
unset BLACKVAULT_UPDATE_REEXEC

# ── The line's branch ─────────────────────────────────────────
# With BLACKVAULT_LINE set, the checkout follows its branch (latest = master,
# develop = develop), as origin has it after the pull above. A switch that
# moves HEAD starts the update over from the switched-in update.sh, the same
# way the pull does. Nothing is switched when:
#   - HEAD is detached (a commit checked out on purpose);
#   - the branch has no scripts/image-ref.sh yet: it predates image installs
#     (a warning, and the update goes on on the current branch);
#   - the branch is master and does not contain the version that is running
#     (the commit of BLACKVAULT_IMAGE in image mode, else the commit checked
#     out before the pull): the older image would run against a database a
#     newer one may have migrated. The update stops until a promotion brings
#     master up to (or past) that commit;
#   - the checkout has local changes, or the local branch has commits origin
#     does not: the update stops.
if [ -n "$LINE_BRANCH" ] && is_git_checkout; then
  CURRENT_BRANCH=$(git symbolic-ref -q --short HEAD || true)
  if [ -z "$CURRENT_BRANCH" ]; then
    echo "Note: this checkout is on a detached HEAD; it stays on this commit (line $LINE)."
  elif [ "$CURRENT_BRANCH" != "$LINE_BRANCH" ]; then
    if ! bv_branch_ready "$LINE_BRANCH"; then
      echo "WARNING: the $LINE line is not ready yet: $LINE_BRANCH has no image installs."
      echo "         Staying on $CURRENT_BRANCH."
    else
      TARGET_REV=$(bv_branch_rev "$LINE_BRANCH")
      RUNNING_REV=""
      if [ "$(env_value BLACKVAULT_SOURCE)" = "image" ]; then
        RUNNING_TAG=$(env_value BLACKVAULT_IMAGE)
        RUNNING_TAG="${RUNNING_TAG##*:}"
        RUNNING_REV=$(git rev-parse -q --verify "${RUNNING_TAG##*-}^{commit}" 2>/dev/null || true)
      fi
      RUNNING_REV="${RUNNING_REV:-${FROM_SHA:-$(git rev-parse HEAD)}}"
      if [ "$LINE_BRANCH" = "master" ] && ! git merge-base --is-ancestor "$RUNNING_REV" "$TARGET_REV"; then
        echo "ERROR: BLACKVAULT_LINE=latest, but master does not contain the version this"
        echo "       install runs (${RUNNING_REV:0:7}, from $CURRENT_BRANCH). Running master now would"
        echo "       start an older version on a database a newer one may have changed."
        echo "       Wait for the next promotion to latest and run ./update.sh again, or"
        echo "       set BLACKVAULT_LINE=develop in .env. Nothing was rebuilt or restarted."
        exit 1
      fi
      if ! git diff --quiet || ! git diff --cached --quiet; then
        echo "ERROR: this checkout has local changes, so it cannot switch to $LINE_BRANCH."
        echo "       See them with: git status"
        echo "       Nothing was rebuilt or restarted."
        exit 1
      fi
      LOCAL_REV=$(git rev-parse -q --verify "refs/heads/$LINE_BRANCH" || true)
      if [ -n "$LOCAL_REV" ] && ! git merge-base --is-ancestor "$LOCAL_REV" "$TARGET_REV"; then
        echo "ERROR: the local $LINE_BRANCH branch has commits that origin does not, so"
        echo "       this checkout is not switched to it. Nothing was rebuilt or restarted."
        exit 1
      fi
      if ! git switch -q "$LINE_BRANCH" || ! git merge -q --ff-only "$TARGET_REV"; then
        echo "ERROR: could not switch to $LINE_BRANCH (see above). Nothing was rebuilt or restarted."
        exit 1
      fi
      echo "Switched to $LINE_BRANCH. Restarting the update with its update.sh..."
      echo ""
      BLACKVAULT_UPDATE_REEXEC=1 BV_UPDATE_FROM_SHA="$FROM_SHA" exec bash ./update.sh "$@"
    fi
  fi
fi

# ── Public URL, trusted proxies, direct access ────────────────
# BLACKVAULT_PUBLIC_URL is required from this release on: the container will
# not start without it. With no .env there is no public URL, so rebuilding
# and restarting would take a running BlackVault down. Stop here instead,
# before anything is rebuilt. update.bat stops at the same point.
if [ ! -f ".env" ]; then
  echo "ERROR: No .env file, so no BLACKVAULT_PUBLIC_URL. BlackVault will not"
  echo "       start without it. Run ./install.sh, or create .env with a line"
  echo "       BLACKVAULT_PUBLIC_URL=https://vault.example.com and re-run ./update.sh."
  echo "       Nothing was rebuilt or restarted."
  exit 1
fi

# ── A marker left by a restore ────────────────────────────────
# The new image refuses to start while a restore marker is in the uploads
# folder. Found here, before anything is asked, rebuilt or stopped, the
# version that is running keeps running.
if ! bv_restore_marker_refusal "${ACTIVE_DATA_DIR:-./data}/uploads"; then
  echo "       Then run ./update.sh again. Nothing was rebuilt or restarted." >&2
  exit 1
fi

# ── Mode, and the image (image mode) ──────────────────────────
# FROM and TO name the version before and after this update for the summary
# and update-history.log: the image tag in image mode, build@<sha7> of the
# commit in build mode.
OLD_SOURCE=$(env_value BLACKVAULT_SOURCE)
OLD_IMAGE=$(env_value BLACKVAULT_IMAGE)
if [ "$OLD_SOURCE" = "image" ] && [ -n "$OLD_IMAGE" ]; then
  FROM="${OLD_IMAGE##*:}"
elif [ -n "$FROM_SHA" ]; then
  FROM="build@${FROM_SHA:0:7}"
else
  FROM="build@unknown"
fi
SOURCE="$OLD_SOURCE"
[ -z "$USE_IMAGES" ] || SOURCE="image"
UP_ARGS=(up -d)
UP_IMAGE=""
if [ "$SOURCE" = "image" ]; then
  # The image of the checked-out commit is waited for and pulled
  # (bv_pull_or_build, scripts/image-ref.sh) before anything is asked,
  # snapshotted or stopped. Pull and start get it through BLACKVAULT_IMAGE in
  # their environment; .env is written only once it has started, so a stop
  # or a failure before then leaves .env naming the version that runs.
  if ! is_git_checkout; then
    echo "ERROR: .env has BLACKVAULT_SOURCE=image, which needs a git checkout, and this"
    echo "       folder is not one (or git was not found). Set BLACKVAULT_SOURCE=build"
    echo "       and remove the BLACKVAULT_IMAGE line in .env to build from source."
    echo "       Nothing was rebuilt or restarted."
    exit 1
  fi
  if ! IMAGE_REF=$(bv_image_ref "$(git rev-parse HEAD)") || [ -z "$IMAGE_REF" ]; then
    echo "ERROR: could not work out the image for this commit. Nothing was rebuilt or restarted."
    exit 1
  fi
  echo "Image: $IMAGE_REF"
  if ! bv_pull_or_build "$IMAGE_REF"; then
    echo "       .env is as it was. Nothing was rebuilt or restarted."
    exit 1
  fi
  UP_IMAGE="$BV_UP_IMAGE"
  # The image is ready, pulled or (when the user chose to) built locally;
  # Compose must not build it again.
  UP_ARGS+=(--no-build)
  if [ -z "$BV_BUILT" ]; then
    MODE="image"
    TO="${IMAGE_REF##*:}"
  else
    # Built locally for this run only; BLACKVAULT_SOURCE stays image.
    MODE="build-fallback"
  fi
else
  MODE="build"
  # Build and start get the local build tag through their environment, so
  # a BLACKVAULT_IMAGE left in .env never names the local build.
  UP_IMAGE="$BV_LOCAL_IMAGE"
fi
if [ "$MODE" != "image" ]; then
  TO_SHA=$(git rev-parse HEAD 2>/dev/null || true)
  TO="build@${TO_SHA:0:7}"
  [ -n "$TO_SHA" ] || TO="build@unknown"
fi

if env_unreadable BLACKVAULT_PUBLIC_URL; then
  echo "BLACKVAULT_PUBLIC_URL in .env could not be read (a \$ in it is not substituted here)."
  echo "Enter it again; it is added to .env as a plain line, which is the one Docker uses."
fi
CURRENT_URL=$(env_value BLACKVAULT_PUBLIC_URL)
NEW_URL=$(prompt_public_url "$CURRENT_URL")
[ "$NEW_URL" = "$CURRENT_URL" ] || set_env_value .env BLACKVAULT_PUBLIC_URL "$NEW_URL"

if ! env_has_key BLACKVAULT_DIRECT_ACCESS_INITIAL; then
  echo ""
  echo "This release can refuse connections that bypass your reverse proxy."
  if [ "$(prompt_yes_no "Keep allowing direct access by IP (http://<ip>:<port>)?" y)" = "y" ]; then
    set_env_value .env BLACKVAULT_DIRECT_ACCESS_INITIAL on
  else
    set_env_value .env BLACKVAULT_DIRECT_ACCESS_INITIAL off
  fi
fi

if ! env_has_key BLACKVAULT_TRUSTED_PROXIES; then
  set_env_value .env BLACKVAULT_TRUSTED_PROXIES "$(prompt_trusted_proxies)"
fi

# ── Field-encryption key ──────────────────────────────────────
# Created only if missing (scripts/encryption-key.sh); an existing key is
# never touched. The new image refuses to start without one.
echo ""
ensure_encryption_key || {
  echo "       Nothing was rebuilt or restarted."
  exit 1
}

# ── Rebuild (build mode) ──────────────────────────────────────
if [ "$SOURCE" != "image" ]; then
  echo "Rebuilding BlackVault image..."
  BLACKVAULT_IMAGE="$UP_IMAGE" $COMPOSE build --pull
fi

# ── Snapshot the database, BEFORE the new image starts ────────
# The first start of a new version can change the stored data (this release
# encrypts serial numbers and NFA records). On SQLite the snapshot stops the
# app; if it fails, the old container is started again and the update stops.
# The uploads copy runs in a one-off container of the image about to start
# (pulled or just built), named through the environment like `up`: .env may
# name no image yet, and blackvault:local may not exist (an image-mode
# update, or an install built before the local build had that name).
echo ""
echo "Snapshotting the database..."
if ! BLACKVAULT_IMAGE="$UP_IMAGE" ./scripts/db-snapshot.sh; then
  echo ""
  echo "ERROR: the database snapshot failed, so the update stopped here. See above."
  echo "       The new version was NOT started."
  rm -f backups/.uploads-snapshot-marker
  $COMPOSE start blackvault >/dev/null 2>&1 || true
  exit 1
fi

# scripts/db-snapshot.sh also snapshotted the uploads folder (unless
# it was empty or missing) and left its path in
# backups/.uploads-snapshot-marker. Read it once, then remove it — never
# write it to .env — and pass it to the ONE `up` below, so the app's own
# startup step does not take a second snapshot of the same files.
UPLOADS_SNAPSHOT_MARKER=""
if [ -s backups/.uploads-snapshot-marker ]; then
  UPLOADS_SNAPSHOT_MARKER=$(cat backups/.uploads-snapshot-marker)
fi
rm -f backups/.uploads-snapshot-marker

# ── Restart ───────────────────────────────────────────────────
echo ""
echo "Restarting..."
UP_ENV=()
[ -z "$UPLOADS_SNAPSHOT_MARKER" ] || UP_ENV+=("BLACKVAULT_UPLOADS_SNAPSHOT=$UPLOADS_SNAPSHOT_MARKER")
[ -z "$UP_IMAGE" ] || UP_ENV+=("BLACKVAULT_IMAGE=$UP_IMAGE")
# shellcheck disable=SC2086 # $COMPOSE is "docker compose": two words.
env "${UP_ENV[@]}" $COMPOSE "${UP_ARGS[@]}"

# Image mode: the new image runs, so .env now names it (or, after a local
# build, names none: Compose's default is that build). --use-images also
# records the mode here. A failed write is reported and the update goes on
# (health wait, summary, history); the script then exits 1 at the end.
ENV_WRITE_FAILED=""
if [ "$SOURCE" = "image" ]; then
  if ! bv_record_image "$IMAGE_REF"; then
    ENV_WRITE_FAILED=1
    bv_record_image_failed "$IMAGE_REF"
  fi
  if [ "$OLD_SOURCE" != "image" ] && ! set_env_value .env BLACKVAULT_SOURCE image; then
    ENV_WRITE_FAILED=1
    echo "ERROR: could not write BLACKVAULT_SOURCE=image to .env. Set it by hand."
  fi
fi

echo ""
echo "Waiting for health check..."
# wait_for_health (scripts/compose-provider.sh) says what ends the wait; the
# last state seen decides what is reported.
wait_for_health
if [[ "$HEALTH" == "healthy" ]]; then
  STATUS="running"
elif [[ "$HEALTH" == "unhealthy" ]]; then
  STATUS="UNHEALTHY - the container's health check is failing, check the logs"
elif start_failed; then
  STATUS="NOT RUNNING - $(health_problem_text): $COMPOSE logs blackvault"
else
  STATUS="did not become healthy within two minutes, check the logs"
fi

# ── Summary ───────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════╗"
if [[ "$HEALTH" == "healthy" ]]; then
  echo "║   Update complete.                   ║"
else
  echo "║   Update applied - app NOT healthy.  ║"
fi
echo "╚══════════════════════════════════════╝"
echo ""
echo "  Status:   $STATUS"
echo "  Version:  $FROM -> $TO ($MODE)"
if [ -n "$ACTIVE_DATA_DIR" ]; then
  echo "  Data:     $ACTIVE_DATA_DIR"
fi
echo "  URL:      $(env_value BLACKVAULT_PUBLIC_URL)"
echo ""
echo "  To check logs: $COMPOSE logs -f"
echo ""

# ── Update history ────────────────────────────────────────────
# One line per update that ended healthy: UTC time, from, to, mode. In image
# mode "from" is the tag of the image that ran before, which BLACKVAULT_IMAGE
# can be set back to (with the repository in front).
if [[ "$HEALTH" == "healthy" ]]; then
  printf '%s %s -> %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$FROM" "$TO" "$MODE" >> update-history.log ||
    echo "Note: could not write update-history.log."
fi

# ── First-time setup token ────────────────────────────────────
# Printed only while no admin account exists (see scripts/setup-token.sh).
# The health wait above means the app has started and logged it by now.
show_setup_token "$(env_value BLACKVAULT_PUBLIC_URL)"

# A container that is unhealthy, keeps restarting, has exited or is not there
# is a failed update for whoever started this script (cron, another script).
# One that is still starting when the wait ran out is not: a slow first start
# can still come up. A .env that could not be written after the start (see
# above) fails the update too.
if start_failed; then
  exit 1
fi
if [ -n "$ENV_WRITE_FAILED" ]; then
  echo "ERROR: BlackVault was updated, but .env could not be written (see above)."
  exit 1
fi
