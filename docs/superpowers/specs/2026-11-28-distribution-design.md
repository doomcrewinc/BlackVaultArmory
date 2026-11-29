# Distribution: installs run the published image

Date: 2026-11-28. Status: approved by the user 2026-11-28.

## Goal

Installs run the image CI already publishes, not one each host builds itself. Promotion to
`master` (the `latest` line, which most installs follow) ships an image that was installed and
upgraded in CI first, byte for byte the image users then pull.

Audience, in stages: the maintainer's own install first, then other people's.

## Decisions

Made by the user (2026-10-05 and 2026-11-28):

1. **Updates are manual.** The user runs `update.sh` / `update.bat`; it pulls the image and
   restarts. No auto-update. An in-app "update available" notice is out of scope here.
2. **Two lines.** Installs follow `latest` (= `master`) by default. One line in `.env` opts an
   install into `develop`.
3. **The update records the version it moved from and to.**
4. **Building from source stays supported, for good.** Images are the default for new installs.
   Existing installs switch only when asked.
5. **Promotion is tested and re-labels, not rebuilds.** Dry run is the default. Before
   promoting, CI installs the exact `develop` image fresh and upgrades a copy of the current
   `latest` install to it, and checks the app starts and the data survived. `:latest` is then
   pointed at that same image. `master` gets protected.
6. **A `develop` image is published on every merge to `develop`.**
7. **Install side, approach A:** the git checkout stays. Its branch is the install's line.
   `update.sh` pins the image to the `:<calver>-<sha7>` of the checked-out commit, so scripts
   and image always come from the same commit.
8. **Rollback** is a documented manual step, not a command.

## Approaches considered (install side)

| | How | Trade-off | |
|---|---|---|---|
| **A** | Keep git; pin the image tag to the checked-out commit | Scripts and image always match; free from/to versions and rollback. Still needs git. | **Chosen** |
| B | Keep git; pull the floating `:latest` / `:develop` | Simpler, but a `git pull` can bring scripts that expect an image the floating tag does not point at yet (≈20 min after every `develop` merge). | Rejected |
| C | No git; the installer downloads compose + scripts | Cleanest for strangers, but there are no tags to download from, and moving every existing install off git is the riskiest step there is ([old script runs on upgrade]). | Rejected |

Promotion options considered: A (one click, rebuild on `master`: ships an untested build),
**B (chosen)**, C (B plus a minimum soak time on `develop`: too slow while there is one user).

`develop` cadence considered: **every merge (chosen)**, nightly, on demand.

## Current state (verified 2026-11-28)

- `docker-compose.yml:61`: `blackvault` has `build: .` and no `image:`. Nothing pulls a
  published image.
- `update.sh:209-226`: `git pull`, then `exec` the new `update.sh` if HEAD moved
  (`BLACKVAULT_UPDATE_REEXEC=1`). `update.sh:283`: `$COMPOSE build --pull`. Then
  `scripts/db-snapshot.sh`, then restart. `update.bat` mirrors this, under the landing-pad rule
  in `CLAUDE.md`.
- `publish.yml` is **disabled** (`disabled_manually`). It triggers on pushes to `master` and
  `develop`; tags come from `scripts/ci/derive-image-tags.sh` (`master` → `:latest`,
  `develop` → `:develop`, both + `:<calver>-<sha7>`). Concurrency is per-ref, **deliberately not
  cancel-in-progress** (the header explains why; GitHub still drops a *pending* run when a newer
  one queues). Native amd64/arm64 runners (#45) have never run. Last three runs were
  cancelled after 24 m – 1 h 23 m (QEMU era).
- `promote.yml`: `workflow_dispatch`, `dry_run` default **false**, gates = strict fast-forward +
  CI green on the exact commit (hard-codes `ci.yml`), "nothing to promote" exits 2 (a red run).
  Never run. It pushes `master`; `publish.yml` then rebuilds.
- `master` is 51 commits behind `develop` and unprotected. It is `e991c37` (2026-04-03), the
  upstream V1-era tree. `develop` is the GitHub default branch and the README says plain
  `git clone`, so real installs are on `develop`; most likely none is on `master`.
- The GHCR package is public. **There is no `:latest` tag**: only `:develop` and 14 immutable
  tags (`2026.9.26-e570bd8` … `2026.10.5-691d95a`). The first promotion creates `:latest`.
- README.md:72 and :181 offer "Download ZIP" installs (Windows by default), which have no git.
- Prior art for driving the real installer in CI: `scripts/ci/encryption-key-linux.sh` runs
  `install.sh` on Linux Docker as a non-root user.

## Design

### 1. Publishing (`publish.yml`)

- Triggers on pushes to `develop` only. A push to `master` builds nothing (every `master`
  commit is a `develop` commit that already has an image, because promotion fast-forwards).
- Publishes `:develop` + `:<calver>-<sha7>`, as today. Keep the existing queueing concurrency,
  not cancel-in-progress (this supersedes the "a newer merge cancels" idea floated in the
  conversation; the existing reasoning in the workflow header stands). Keep per-job time limits.
- `derive-image-tags.sh` no longer produces `latest` for a build. The string `latest` is
  produced in exactly one place, now the promote path, and its tests move with it.
- Re-enabling the workflow is a rollout step, done only with the user's yes, and the first run
  is watched.

### 2. Promotion (`promote.yml`)

Dispatch input `dry_run`, default **true**. Optional input: the `develop` commit to promote,
default `develop`'s head.

Steps, each refusing on failure:

1. Fetch `master` and `develop`. Refuse unless `master` fast-forwards to the target (existing
   gate). "Nothing to promote" ends the run **successfully** with a clear summary.
2. Refuse unless CI passed on the exact commit (existing gate).
3. Refuse unless `:<calver>-<sha7>` for that commit exists on GHCR with both platforms.
4. **Fresh-install test**, SQLite and PostgreSQL: check out the target commit, run its
   `install.sh` in image mode against that tag, wait for health, log in.
5. **Upgrade test**, SQLite and PostgreSQL: check out the **current `master`**, install from it
   exactly as a user on `latest` would have, create sample data covering every item kind plus an
   uploaded photo, then run the **installed (old) `update.sh`** against the target, as a user
   would: it pulls, re-execs or not, and updates. Never check out the target first (that would
   run the new script and skip the old-script path). First-promotion start point: §9. Check: migrations applied, health OK, every sample row and the photo read back
   intact, version reported = the target tag.
6. Dry run stops here and reports what would happen.
7. Fast-forward `master` to the target, then point `:latest` at the **same manifest** as
   `:<calver>-<sha7>` (re-tag by digest, no rebuild).

The four test legs run in parallel. They run on amd64 only (my call: arm64 is the same source
and the build itself is tested by `publish.yml`; native arm64 runners for tests can come later).

### 3. Protecting `master`

Block force-pushes and deletion, require the `ci.yml` checks only (my call: SonarCloud and Snyk
are external apps that may only report on pull-request heads, not on the `develop` push commit
promote moves `master` to, which would block every promote push). Do **not** require
a pull request (it would block promote's push). Promote only pushes commits whose checks already
passed, so required checks should not get in its way — **unverified (≈75%)**: confirm on a
scratch branch before relying on it. If it does block the push, fall back to force-push +
deletion protection only and say so.

### 4. Compose

`blackvault` gets an `image:` read from `.env` **and keeps `build: .`**. Keeping `build:` is
required: an existing install's *old* `update.sh` still runs `compose build` against the new
tree ([old script runs on upgrade]), and source-build mode uses it.

New `.env` keys (all `BLACKVAULT_`-prefixed; no `${VAR:?}`):

| Key | Values | Written by |
|---|---|---|
| `BLACKVAULT_LINE` | `latest` or `develop`; absent = keep the checked-out branch | user / installer |
| `BLACKVAULT_SOURCE` | `image` or `build`; absent = `build` | installer, `--use-images` |
| `BLACKVAULT_IMAGE` | full pinned reference, `ghcr.io/doomcrewinc/blackvaultarmory:<calver>-<sha7>` | `update.sh` / `install.sh` only |

Names are my call; the builder may rename if a clash turns up. Absent `BLACKVAULT_SOURCE` means
`build`, and absent `BLACKVAULT_LINE` means "stay on the branch that is checked out": together
they make "existing installs switch only when asked" true by default (existing installs are on
`develop`). New installs always write both keys.

### 5. `install.sh` / `install.bat`

- New installs write `BLACKVAULT_SOURCE=image` and `BLACKVAULT_LINE=latest` (or `develop` if the
  user asks), check out the line's branch, and pin and pull the image for the checked-out commit.
  No local build.
- An existing install found by the installer keeps its current mode.

### 6. `update.sh` / `update.bat`

After the existing pull + re-exec:

1. The line's branch (only when `BLACKVAULT_LINE` is set): if it names a branch other than the one checked out,
   switch to it. **Switching `develop` → `latest` is refused while `master` does not contain the
   installed commit** (the older image would run against a database migrated by a newer one).
   The message says to wait for the next promotion. `latest` → `develop` is always allowed.
2. Image mode: derive `<calver>-<sha7>` for HEAD (same rule as `derive-image-tags.sh` /
   `calverForDate`; `update.sh` sources the shell function; `update.bat` computes it from
   `git log` in UTC and a parity test pins it to the shell result — my call), write `BLACKVAULT_IMAGE`, `compose pull`. If the
   tag is not on GHCR yet (still building, or its pending run was dropped), poll for up to
   ≈25 minutes with progress, then offer: build locally, or stop with nothing changed.
3. Build mode: `compose build --pull`, as today.
4. Snapshot, restart, health wait: unchanged.
5. Record from/to: print both, and append a line (time, from, to, mode) to a history file in the
   install directory. Exact file is the builder's call.

`./update.sh --use-images` (and the `.bat` equivalent) switches an existing install to image mode
and then updates. That is the "only when asked" path.

### 7. Rollback (documented, not a command)

README section: set `BLACKVAULT_IMAGE` to the previous tag (from the history file) and run
`docker compose up -d`. Warn that if the update applied a database migration, rolling back the
image alone is not enough: restore the snapshot `update.sh` took before the update. The builder
should confirm what Prisma does when an older image starts against a newer schema and write that
into the warning.

### 8. ZIP installs (user, 2026-11-28: option a)

Image mode requires a git checkout. An existing ZIP install (no `.git`) stays in build mode;
`--use-images` on it refuses and says how to re-install from a clone. README and both installers
move new installs to `git clone`; on Windows that means installing Git for Windows (git.exe), and
the README's current "do not install Git Bash" advice is revisited by the builder against
whatever it protects. The ZIP route stays documented as a build-from-source install.

### 9. The first promotion's upgrade leg (user, 2026-11-28: option a)

`promote.yml` takes an optional input `upgrade_from`: an existing `:<calver>-<sha7>` tag. Empty =
the current `master` (the normal case). For the first promotion it is set to the version the
user's own install reports (its Settings page or `/api/health`), a real `develop` install, and
the leg installs from that commit's checkout. The V1-era `master` is never used as a start point.

### 10. Docs

README: image mode, git as a requirement for it, the two lines, switching lines, `--use-images`, rollback, building from
source. CONTRIBUTING "Publishing" and "Versioning": `latest` comes from promote, not from a
`master` build; the promotion tests.

## Constraints

- Every `CLAUDE.md` rule applies; the ones this work hits hardest: `.bat` CRLF, `update.bat`'s
  landing pad and `git pull` line must not move, `.sh`/`.bat` parity pinned by tests,
  `scripts/fixtures/` frozen, `BLACKVAULT_` env prefix, no secrets on command lines or in logs.
- Old-script → new-tree must be tested: each frozen fixture `update.sh`/`update.bat` run against
  the new tree must still produce a working install (in build mode).
- Docker in agent runs is wrapped in `timeout` (OrbStack hangs).

## Breaking changes

- `:latest` does not exist today, so nobody pulls it; the first promotion creates it, as a
  re-label of a tested `develop` image.
- No change for existing installs until they opt in (`BLACKVAULT_SOURCE` absent = build).
- No schema or API change.

## Testing

- Unit: tag derivation (including that only promote produces `latest`), `.env` key handling,
  the line-switch refusal, the wait-then-offer path, history recording — for `.sh` and `.bat`.
- Old-script → new-tree for every fixture.
- Windows harness for the `.bat` changes, as for previous installer work.
- The promotion tests themselves are proven by injection: break the image (e.g. a migration
  that fails, a missing table) on a scratch branch and watch promote refuse.

## Rollout order

1. Land publishing + promote + compose + scripts on `develop` (one PR or several; builder's call).
2. With the user's yes: enable `publish.yml`, watch the first native-runner run.
3. Promote with a dry run, then for real, with `upgrade_from` = the user's install's version
   (§9).
4. Protect `master` after the first successful promotion (so the protection is tested against a
   real promote push).
5. Switch the user's own install (host `dashboard`) with `--use-images`, with their yes.

## Out of scope

Auto-update, an in-app update notice, release tags, a soak period before promotion, arm64
promotion tests, downloading scripts without git (approach C), 32-bit images.

## Left to the builder

Splitting into PRs; exact key and file names (if a better one fits); the GHCR existence check
method (anonymous registry API or `docker manifest inspect`); the sample-data fixture; how
`install.sh` is driven non-interactively in CI (follow `encryption-key-linux.sh`).

## Risks

- **Required checks may block promote's push** (§3). Verify first.
- **A dropped pending publish run** leaves a `develop` commit without an image; `update.sh`
  waits and then offers a local build (§6), and the run can be re-run from the Actions tab.
- **Promotion time**: four install legs, ≈10–20 min on top of today's gates (estimate).
- **First promotion jumps `master` from the V1-era tree** to current `develop`.

[old script runs on upgrade]: the copy of `update.sh` that runs is the one the host already had;
see `scripts/fixtures/` and `scripts/update-bat-landing-pad.test.ts`.
