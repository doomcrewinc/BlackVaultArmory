# Distribution Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Installs run the image CI publishes, pinned to the checked-out commit, and promotion to `master` ships an image that CI installed and upgraded first, re-labelled as `:latest` without a rebuild.

**Architecture:** One shell helper (`scripts/image-ref.sh`) owns "commit → pinned image reference" and "is it on GHCR yet"; `derive-image-tags.sh`, `install.sh`, `update.sh` and the promote scripts all source it, and the `.bat` twins mirror it under a parity test. `publish.yml` builds `develop` only. `promote.yml` gates, runs four install/upgrade legs against the exact image, fast-forwards `master`, and re-tags that manifest as `:latest`.

**Tech Stack:** bash, cmd.exe batch, GitHub Actions, Docker Compose, GHCR registry API, Vitest (script tests spawn bash), PowerShell (Windows harness).

**Spec:** `docs/superpowers/specs/2026-11-28-distribution-design.md` (approved 2026-11-28). Read it first; section numbers below (§N) refer to it.

## Global Constraints

- Image: `ghcr.io/doomcrewinc/blackvaultarmory`. Pinned tag: `<calver>-<sha7>`, calver = commit date in UTC, `YYYY.M.D`, no leading zeros (same rule as `calverForDate` in `src/lib/version.ts`).
- `.env` keys: `BLACKVAULT_LINE` (`latest` | `develop`; absent = stay on the checked-out branch), `BLACKVAULT_SOURCE` (`image` | `build`; absent = `build`), `BLACKVAULT_IMAGE` (full pinned ref; written only by `install`/`update`).
- Line → branch: `latest` → `master`, `develop` → `develop`.
- Missing image: poll up to 25 minutes (1500 s), then offer "build locally" or "stop with nothing changed".
- `docker-compose.yml` keeps `build: .`. Never `${VAR:?}` in it.
- Image mode requires a git checkout; a ZIP install (no `.git`) stays in build mode and `--use-images` refuses on it.
- The string `latest` is produced only by the promote re-tag path. A build never pushes `:latest`.
- `publish.yml`: `develop` only; concurrency stays per-ref and NOT cancel-in-progress; per-job time limits stay.
- `promote.yml`: `dry_run` default `true`; "nothing to promote" ends successfully; inputs `target` (default develop head) and `upgrade_from` (a pinned tag; empty = current `master`).
- Promote test legs: amd64 only; fresh × {sqlite, postgres}, upgrade × {sqlite, postgres}; upgrade runs the INSTALLED (old) `update.sh`, never a pre-checked-out new one.
- All `CLAUDE.md` rules: `.bat` CRLF; `update.bat` landing pad and `git pull` line do not move (`scripts/update-bat-landing-pad.test.ts`); `.sh`/`.bat` text shared between scripts changes together; `scripts/fixtures/` frozen; `BLACKVAULT_` prefix; no secret on a command line or in a log; comments describe the code as it is; stage explicit paths.
- Docker in agent runs is wrapped in `timeout`. User rule: no tests without explicit permission. The "Run" steps assume the user granted it at execution start for `npx vitest run <listed files>`; anything else (full `npm test`, Docker-backed scripts, workflow dispatches) needs its own yes.

## Review Focus

1. **An existing build-mode install updated by its OLD `update.sh`/`update.bat`** (fixture `663523c`, and the e570bd8 landing pad): must end in a running app, still in build mode, `.env` untouched except keys the old flow already wrote. → Task 9.
2. **A `develop` commit whose image was never published** (pending run dropped by GitHub): `update.sh` must wait, then offer build/stop, and "stop" must leave the running container and `.env` exactly as they were. → Task 4 test `missing image, user stops: nothing changed`.
3. **GHCR unreachable / rate-limited / non-200 non-404 answers** while checking for an image: treated as "cannot tell", not "missing" and not "present"; the wait reports the error and does not pull. → Task 1 test `registry error is not absence`.
4. **`BLACKVAULT_LINE=latest` on a host whose checkout is on `develop` ahead of `master`**: refused with a message saying to wait for the next promotion; nothing changed. → Task 4 test `develop→latest refused while master lacks HEAD`.
5. **`.env` with CRLF line endings, a BOM, or quoted values** (Windows-edited `.env`) for the three new keys: read the same as plain values by both `.sh` and `.bat`. → Task 4 and Task 5 tests `new keys read through env_value with CRLF/BOM/quotes`.

---

### Task 1: `scripts/image-ref.sh` — commit → pinned ref, and "is it published"

**Files:**
- Create: `scripts/image-ref.sh`
- Modify: `scripts/ci/derive-image-tags.sh` (source `image-ref.sh` for `calver_for_commit`; keep the function name working for its tests)
- Test: `scripts/image-ref.test.ts` (new), `scripts/ci/derive-image-tags.test.ts` (unchanged assertions must still pass)

**Interfaces:**
- Produces (sourceable, `set -u` safe, no output on success except the value):
  - `bv_calver_for_commit <sha>` → `YYYY.M.D` (honours `BV_COMMIT_DATE` as today)
  - `bv_image_tag <sha>` → `<calver>-<sha7>`
  - `bv_image_ref <sha>` → `${BV_IMAGE_REPO:-ghcr.io/doomcrewinc/blackvaultarmory}:<tag>`
  - `bv_image_published <ref>` → exit 0 present (manifest list containing `linux/amd64` AND `linux/arm64`), 1 absent (404), 2 cannot tell (anything else; reason on stderr)
  - `bv_wait_for_image <ref> <timeout_s> <interval_s>` → 0 present, 1 timed out, 2 registry error persisted for the whole window; one progress line per poll on stderr
- Registry access: anonymous token from `https://ghcr.io/token?scope=repository:doomcrewinc/blackvaultarmory:pull`, then `GET /v2/<repo>/manifests/<tag>` with `Accept` for OCI index + Docker manifest list. `BV_REGISTRY_URL` overrides the base for tests.

- [ ] **Step 1: Write failing tests** in `scripts/image-ref.test.ts`, spawning `bash -c '. scripts/image-ref.sh; …'` like `derive-image-tags.test.ts` does. Serve the registry from a local `http.createServer` set via `BV_REGISTRY_URL`.

```ts
it("tag matches derive-image-tags for the same commit", () => {
  // BV_COMMIT_DATE=2026-09-05, sha 81f8b3a…
  expect(tag).toBe("2026.9.5-81f8b3a");
  expect(deriveImmutable).toBe(`ghcr.io/doomcrewinc/blackvaultarmory:${tag}`);
});
it("published: index with amd64+arm64 → 0", …);
it("published: index with amd64 only → 1", …);   // half-pushed is not published
it("absent: 404 → 1", …);
it("registry error is not absence: 500 / 429 / connection refused → 2", …);
it("wait: absent then present on 3rd poll → 0, three progress lines", …); // interval 0
it("wait: absent for the whole window → 1", …);
it("wait: error for the whole window → 2", …);
```

- [ ] **Step 2: Run** `npx vitest run scripts/image-ref.test.ts` — expect FAIL (file missing).
- [ ] **Step 3: Implement** `scripts/image-ref.sh`. Move the body of `calver_for_commit` here as `bv_calver_for_commit`; in `derive-image-tags.sh` source it relative to the script's own directory and keep `calver_for_commit() { bv_calver_for_commit "$@"; }`. Use `curl -fsS`-free status handling (`-o file -w '%{http_code}'`), `jq` for the manifest list.
- [ ] **Step 4: Run** `npx vitest run scripts/image-ref.test.ts scripts/ci/derive-image-tags.test.ts` — expect PASS.
- [ ] **Step 5: Commit** `feat: image-ref helper derives the pinned image and checks GHCR` (stage the three files).

### Task 2: Compose reads the pinned image, keeps `build: .`

**Files:**
- Modify: `docker-compose.yml:61` (the `blackvault` service)
- Test: `scripts/compose-image.test.ts` (new)

**Interfaces:**
- Produces: `image: ${BLACKVAULT_IMAGE:-blackvault:local}` on `blackvault`, `build: .` kept. Image mode pulls with `$COMPOSE pull blackvault` and starts with `$COMPOSE up -d --no-build`; build mode keeps `$COMPOSE build --pull` + `up -d`.

- [ ] **Step 1: Write failing test**: run `docker compose config --format json` (skip the file with `describe.skipIf` when `docker compose version` fails) with three `.env` variants and assert with `jq`-equivalent JSON reads:

```ts
expect(svc.image).toBe("blackvault:local");                 // no BLACKVAULT_IMAGE
expect(svc.build.context).toMatch(/BlackVaultArmory$/);     // build kept
expect(svc2.image).toBe("ghcr.io/doomcrewinc/blackvaultarmory:2026.11.28-0109bfb");
// and the file contains no "${" + "…:?" interpolation
expect(fs.readFileSync("docker-compose.yml","utf8")).not.toMatch(/\$\{[A-Z_]+:\?/);
```

- [ ] **Step 2: Run** it — FAIL.
- [ ] **Step 3: Edit** compose; comment explains why `build:` stays (old `update.sh` runs `compose build`; source-build mode).
- [ ] **Step 4: Run** — PASS. Also `npx vitest run scripts/compose-provider.test.ts` still passes.
- [ ] **Step 5: Commit** `feat: compose runs BLACKVAULT_IMAGE when set, builds otherwise`.

### Task 3: `install.sh` — new installs use image mode on a line

**Files:**
- Modify: `install.sh` (`.env` writing at ~233-272, build/start at ~280-303; the existing-`.env` path at 48-74)
- Test: `scripts/installers-image-mode.test.ts` (new; drives `install.sh` with a docker stub on `PATH` and stdin answers, the way `scripts/installers-encryption.test.ts` does)

**Interfaces:**
- Consumes: Task 1 `bv_image_ref`, `bv_wait_for_image`; Task 2 compose contract.
- Produces: `install_line_prompt` (asks `latest`/`develop`, default `latest`), and `.env` lines `BLACKVAULT_LINE`, `BLACKVAULT_SOURCE=image`, `BLACKVAULT_IMAGE=<ref>`. A helper `bv_pull_or_build <ref>` in `scripts/image-ref.sh` shared with Task 4: wait (1500 s, 15 s), pull + `up -d --no-build` on success; on timeout/error ask "Build locally instead? [y/N]"; `y` → set `BLACKVAULT_SOURCE=build`, remove `BLACKVAULT_IMAGE`, build + up; `N` → exit 1, nothing started.

- [ ] **Step 1: Failing tests:**
  - `fresh git install defaults to image mode on latest`: `.env` has `BLACKVAULT_LINE=latest`, `BLACKVAULT_SOURCE=image`, `BLACKVAULT_IMAGE=ghcr.io/doomcrewinc/blackvaultarmory:<tag of HEAD>`; checkout is on `master`; stub log shows `pull blackvault` and `up -d --no-build`, no `build`.
  - `develop answer checks out develop and pins its HEAD`.
  - `ZIP install (no .git) writes build mode`: no `BLACKVAULT_IMAGE`, `BLACKVAULT_SOURCE=build`, stub shows `build`.
  - `existing .env keeps its mode`: an `.env` without the new keys → no keys added, behaves as today.
  - `image missing, user declines build: nothing started` (registry stub 404, timeout env `BV_IMAGE_WAIT_S=0`).
- [ ] **Step 2: Run** — FAIL.
- [ ] **Step 3: Implement.** Branch switch uses `git switch <branch>` only on a clean tree; a dirty tree → stop with a message, nothing written.
- [ ] **Step 4: Run** the new file plus `scripts/installers-encryption.test.ts` and `scripts/public-url-prompts.test.ts` — PASS.
- [ ] **Step 5: Commit** `feat: install.sh installs the published image on a chosen line`.

### Task 4: `update.sh` — line, pinned pull, wait, history, `--use-images`

**Files:**
- Modify: `update.sh` (after the re-exec block ending ~226; the rebuild at 283; argument parsing at the top)
- Test: `scripts/update-image-mode.test.ts` (new)

**Interfaces:**
- Consumes: Task 1, Task 3 `bv_pull_or_build`.
- Produces: `bv_line_branch <line>` (`latest`→`master`, `develop`→`develop`, else exit 1) in `scripts/image-ref.sh`; history file `update-history.log` in the install directory, one line per completed update: `<UTC ISO time> <from> -> <to> <mode>` where from/to are pinned tags (build mode: `build@<sha7>`). `--use-images` flag.

- [ ] **Step 1: Failing tests** (git fixture repo with a fake remote, docker stub, registry stub):
  - `build mode unchanged`: no new keys → stub shows `build --pull`, `.env` byte-identical apart from what today's flow writes.
  - `image mode pins the pulled HEAD`: `BLACKVAULT_IMAGE` rewritten to HEAD's ref after the pull; stub shows `pull blackvault`, `up -d --no-build`.
  - `develop→latest refused while master lacks HEAD`: exit 1, message contains `next promotion`, branch, `.env`, container untouched.
  - `latest→develop allowed`.
  - `absent BLACKVAULT_LINE stays on the checked-out branch`.
  - `missing image, user stops: nothing changed` (no snapshot taken, no `up`, `.env` byte-identical).
  - `missing image, user builds: switches to build mode for this update and records it`.
  - `history line records from and to` (`2026.11.1-aaaaaaa -> 2026.11.28-bbbbbbb image`).
  - `--use-images on a git install switches to image mode`; `--use-images on a ZIP install refuses` (exit 1, message names re-installing from `git clone`).
  - `new keys read through env_value with CRLF/BOM/quotes`.
- [ ] **Step 2: Run** — FAIL.
- [ ] **Step 3: Implement.** Order after the pull: line switch → (image mode) pin + wait/pull-or-build → existing public-URL/proxy/key prompts unchanged → snapshot → restart → health → history. Pin + pull happen BEFORE the snapshot so a "stop" leaves everything untouched. The re-exec rule stands: a line switch that changes HEAD re-execs like a pull does.
- [ ] **Step 4: Run** the new file, `scripts/public-url-prompts.test.ts`, `scripts/installers-encryption.test.ts` — PASS.
- [ ] **Step 5: Commit** `feat: update.sh follows its line and pulls the pinned image`.

### Task 5: `install.bat` / `update.bat` twins

**Files:**
- Modify: `install.bat`, `update.bat` (below the `git pull` line only; the landing pad and everything up to `git pull` byte-identical), `scripts/ci/windows/Test-WindowsInstallers.ps1`, `scripts/ci/windows/docker-stub.cs` (record `pull` / `--no-build`)
- No new files for the tag: batch only. The tag is computed in `update.bat` with `git log -1 --format=%cd --date=format-local:%Y-%m-%d` under `set TZ=UTC0` plus `set /a` to strip leading zeros; the registry check uses `curl.exe` (ships with Windows 10+) and PowerShell `ConvertFrom-Json` for the manifest list, inside one subroutine `:image_published`.
- Test: `scripts/bat-image-mode.test.ts` (new; static parity, runs on any OS), Windows scenarios in the `.ps1`

**Interfaces:**
- Consumes: Tasks 1-4 behaviour; identical messages to the `.sh` text where `scripts/bat-shared-subroutines.test.ts` pins shared text.
- Produces: subroutines `:image_tag`, `:image_published`, `:wait_for_image`, `:pull_or_build`, `:line_branch`, present byte-identical in `install.bat` and `update.bat` (add them to the shared-subroutine list).

- [ ] **Step 1: Failing tests:** in `scripts/bat-image-mode.test.ts`: the five subroutines exist and match between the two files; `git diff` of `update.bat` above the `git pull` line is empty (re-use the landing-pad offsets assertion); every new line ends in CRLF. In the `.ps1`, scenarios mirroring Task 3/4 test names (tag parity: same commit gives the same tag as `bash scripts/image-ref.sh` computed on the Linux side and checked in as an expected value for a fixture commit date `2026-09-05`).
- [ ] **Step 2: Run** `npx vitest run scripts/bat-image-mode.test.ts scripts/update-bat-landing-pad.test.ts scripts/bat-shared-subroutines.test.ts` — the new one FAILS.
- [ ] **Step 3: Implement.** Revisit README's "do not install Git Bash" advice only in Task 10; here, require `git.exe` on `PATH` for image mode and fall back to build mode without it.
- [ ] **Step 4: Run** the three files — PASS; `git diff --stat -- '*.bat'` shows only intended lines.
- [ ] **Step 5: Commit** `feat: install.bat and update.bat use the pinned image`. Windows scenarios run in CI on the PR.

### Task 6: `publish.yml` builds `develop` only; builds never push `:latest`

**Files:**
- Modify: `.github/workflows/publish.yml` (`on.push.branches`, header comment), `scripts/ci/derive-image-tags.sh` (`floating_tag_for`: `master` → return 1), `scripts/ci/derive-image-tags.test.ts`

- [ ] **Step 1: Change tests:** `master` → exit 1 with `not a publishing branch`; `develop` → `:<tag>` + `:develop`; no input yields `latest` (iterate `master`, `develop`, `latest`, `main`, `V1.2`).
- [ ] **Step 2: Run** — FAIL on the master case.
- [ ] **Step 3: Implement**; publish header explains `:latest` now comes from promote's re-tag.
- [ ] **Step 4: Run** `npx vitest run scripts/ci/derive-image-tags.test.ts` — PASS; `actionlint` if installed, else note it.
- [ ] **Step 5: Commit** `ci: publish builds develop only; :latest comes from promotion`.

### Task 7: Promote gates and the re-tag

**Files:**
- Modify: `.github/workflows/promote.yml`, `scripts/ci/check-promote-ancestry.sh` (+ test: "nothing to promote" → exit 0 with output `nothing=true`), `scripts/ci/promote-summary.sh` (+ test)
- Create: `scripts/ci/promote-retag.sh`, `scripts/ci/promote-retag.test.ts`

**Interfaces:**
- Consumes: Task 1 `bv_image_ref`, `bv_image_published`.
- Produces: `promote-retag.sh <pinned-ref>`: resolves the ref's digest (`docker buildx imagetools inspect --format '{{json .Manifest}}'`), then `docker buildx imagetools create --tag <repo>:latest <repo>@<digest>`; refuses any argument that is not `<repo>:<calver>-<sha7>`; the only place the literal `latest` is written. `DOCKER` env overrides the binary for tests.
- Workflow inputs: `dry_run` (boolean, default true), `target` (string, default empty = develop head), `upgrade_from` (string, default empty). Job outputs `target_sha`, `image_ref` for Task 8's jobs.

- [ ] **Step 1: Failing tests:** `promote-retag.test.ts` with a stub `docker` that logs argv: valid ref → one `imagetools create --tag …:latest …@sha256:<digest>`; `…:develop`, `…:latest`, other repo, empty → exit 1, no `create` call. Ancestry test: equal heads → exit 0, `nothing=true`.
- [ ] **Step 2: Run** — FAIL.
- [ ] **Step 3: Implement** scripts; in `promote.yml`: gates (ancestry → CI green → `bv_image_published` must return 0) → [Task 8 legs, `needs:`] → dry-run stop → fast-forward push → re-tag job (`packages: write`). "Nothing to promote" skips all later jobs and the run is green with a summary line.
- [ ] **Step 4: Run** the three test files — PASS.
- [ ] **Step 5: Commit** `ci: promote defaults to a dry run, checks the image, re-tags it as latest`.

### Task 8: Promote install and upgrade legs

**Files:**
- Create: `scripts/ci/promote-install-test.sh`, `scripts/ci/promote-seed.sh` (sample data through the API, following `encryption-key-linux.sh`: setup account, one item of every kind, one uploaded photo; writes the expected rows to a JSON file), `scripts/ci/promote-verify.sh` (reads them back and compares)
- Modify: `.github/workflows/promote.yml` (matrix job `install-test`, `timeout-minutes: 30`)

**Interfaces:**
- Consumes: Task 3 `install.sh` image mode, Task 4 `update.sh`, Task 7 outputs.
- Produces: `promote-install-test.sh <fresh|upgrade> <sqlite|postgres> <target-sha> <image-ref> [<from-tag>]`. Fresh: clone at target, run `install.sh` as non-root user with answers on stdin and `BLACKVAULT_IMAGE` pre-pinned, health, login. Upgrade: clone at `from` (from-tag's sha7, else `origin/master`), install from it (whatever mode that checkout's installer does), seed, then point the clone's `origin` at the target and run the INSTALLED `./update.sh` with answers on stdin; verify migrations, health, seeded rows + photo bytes, `/api/health` version == target tag.
- Item kinds come from the item-category registry in `src/lib` (find the list there; do not hard-code a second list in the seed).

- [ ] **Step 1: Prove by injection first:** on a scratch branch, a target with a deliberately broken migration → upgrade leg fails at "migrations"; a target whose image deletes the photo dir → verify fails on the photo. Record both run links in the PR body.
- [ ] **Step 2: Implement** the three scripts and the matrix job.
- [ ] **Step 3: Run** promote with `dry_run=true` on the PR branch's workflow (via `workflow_dispatch` on the branch, with the controller's go-ahead) — four legs green.
- [ ] **Step 4: Commit** `ci: promotion installs and upgrades the exact image before it ships`.

### Task 9: Old script → new tree

**Files:**
- Modify: `scripts/ci/encryption-key-linux.sh` or create `scripts/ci/old-update-linux.sh` + a `ci.yml` step in the `encryption-key-linux` job; Windows: a scenario in `Test-WindowsInstallers.ps1`

- [ ] **Step 1:** Install from fixture-era tree `663523c` (build mode), then run `scripts/fixtures/update.sh.develop-663523c` against the new tree (Linux, real Docker) and `update.bat.develop-663523c` (Windows harness). Assert: app healthy, `.env` has no `BLACKVAULT_SOURCE`/`BLACKVAULT_IMAGE`, stub/real docker shows `build`, the e570bd8 landing-pad scenario still passes.
- [ ] **Step 2:** Run in CI on the PR; both green.
- [ ] **Step 3: Commit** `test: an old update script still updates a build-mode install`.

### Task 10: Docs

**Files:** `README.md`, `CONTRIBUTING.md` ("Versioning", "Publishing"), `docs/` nothing else.

- [ ] **Step 1: Find out what an older image does against a newer schema**: run the previous pinned image against a SQLite database migrated by a newer one (scratch copy, never `prisma/prisma/dev.db`; `timeout` on docker). Record the observed behaviour in the rollback warning, verbatim error if any.
- [ ] **Step 2: Write** README sections: install with `git clone` (and Git for Windows; resolve what the "do not install Git Bash" advice protects and keep or replace it with the reason), the two lines and switching, `--use-images`, the history file, rollback (§7) with the Step 1 warning, ZIP = build-from-source. CONTRIBUTING: `:latest` comes from promote; the four legs; `upgrade_from`.
- [ ] **Step 3: Commit** `docs: installing and updating from published images`.

### Rollout (not tasks for an implementer: the controller does these, each only with the user's yes)

1. PR(s) to `develop`, all checks green, user merges.
2. `gh workflow enable publish.yml --repo doomcrewinc/BlackVaultArmory`; watch the first native-runner run (time it).
3. Promote `dry_run=true` with `upgrade_from` = the version the user's `dashboard` install reports; then `dry_run=false`.
4. Verify on a scratch branch whether required status checks block a pushed fast-forward (spec §3, ≈75%); then protect `master` (no force-push, no deletion, `ci.yml` checks required), or the fallback without required checks.
5. Switch `dashboard` with `./update.sh --use-images`.
