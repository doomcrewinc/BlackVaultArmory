# Contributing

## Branches

git-flow, with branch prefixes matching our conventional-commit prefixes so a branch name and its
commits always agree.

| Branch | Off | Into | Purpose |
|---|---|---|---|
| `master` | — | — | Production. Moves only when the **Promote** workflow fast-forwards it to a tested `develop` commit. |
| `develop` | — | — | Integration trunk. GitHub default. All feature PRs land here. |
| `feat/<slug>` | `develop` | `develop` | New functionality. |
| `fix/<slug>` | `develop` | `develop` | Bug fixes. |
| `chore/<slug>` | `develop` | `develop` | Tooling, deps, CI. |
| `docs/<slug>` | `develop` | `develop` | Documentation only. |
| `hotfix/<slug>` | `develop` | `develop` | Urgent production fix; reaches `master` through **Promote** like everything else. See **Hotfixes**. |
| `V1.2` | — | — | Tracks upstream `theaveragedeveloper/BlackVaultArmory`. Do not develop here. |

Never commit directly to `master` or `develop`. Open a PR; CI must pass before merge.

We do **not** use `release/` branches, and there are no release tags. Every merge to `develop`
publishes an image; a **promotion** moves `master` and `:latest` to a `develop` commit whose image
has passed the install tests. See **Publishing**.
Cut a `release/<calver>` branch only if `develop` must keep moving during a long stabilization
window.

## Commits

Conventional commits: `feat:`, `fix:`, `chore:`, `docs:`, `ci:`, `refactor:`, `test:`.

## Changing the schema

Every image ships **both** Prisma clients and **both** migration histories: PostgreSQL (the
default) and SQLite (the fallback). A schema change must land in both, in the same PR.

1. Edit **only** `prisma/schema.base.prisma`. `prisma/postgres/schema.prisma` and
   `prisma/sqlite/schema.prisma` are generated; never edit them by hand.
2. Regenerate them:
   ```bash
   npm run gen:schemas
   ```
3. Add an **incremental** SQLite migration. That history is append-only: SQLite installs
   shipped long before PostgreSQL was an option here.
   ```bash
   NAME=20260922120000_add_widget   # <UTC timestamp>_<snake_case_name>

   mkdir -p prisma/sqlite/migrations/$NAME
   npx prisma migrate diff \
     --from-migrations prisma/sqlite/migrations \
     --to-schema-datamodel prisma/sqlite/schema.prisma \
     --shadow-database-url "file:$(mktemp -d)/shadow.db" \
     --script > prisma/sqlite/migrations/$NAME/migration.sql
   ```
   Read the file. Hand-edit it where the diff cannot know your intent (renames, backfills).
4. Regenerate the **squashed** PostgreSQL baseline in place. PostgreSQL has exactly one
   migration, `prisma/postgres/migrations/0_init`, rewritten from empty on every schema
   change. Do **not** add an incremental folder beside it — an incremental migration against
   a squashed baseline makes the two histories disagree silently.
   ```bash
   npx prisma migrate diff \
     --from-empty \
     --to-schema-datamodel prisma/postgres/schema.prisma \
     --script > prisma/postgres/migrations/0_init/migration.sql
   ```
   No shadow database is needed here: `--from-empty` replays no history.

   > ⚠️ **Rewriting `0_init` in place is only safe while no user has applied it.**
   > `prisma migrate deploy` stores a checksum per applied migration, so once someone has
   > applied `0_init`, changing it fails their next update with a checksum mismatch and leaves
   > their database stuck until they intervene by hand. There is no tag to hang this on any
   > more: `install.sh`/`update.sh` build from the working tree, so the window closes the moment
   > a PostgreSQL-capable `master` is pullable — which continuous publishing makes immediate.
   > Treat `0_init` as frozen, and make every PostgreSQL change its own timestamped migration — `--from-migrations prisma/postgres/migrations`
   > with a scratch `--shadow-database-url` (Prisma wipes it; its name needs `shadow`,
   > `scratch` or `test` as a word) instead of `--from-empty`. Check `git tag` first.
5. Regenerate **both** Prisma clients:
   ```bash
   npm run db:generate
   ```
   Use this, not a single `prisma generate --schema prisma/sqlite/schema.prisma`. The
   date-only guard in `src/lib/date-migration.ts` imports `Prisma` from `@prisma/client`,
   which is the **PostgreSQL** client, and derives the set of `DateTime` columns it audits
   from that DMMF. Generating only the SQLite client leaves `@prisma/client` stale, so the
   guard keeps auditing the previous schema and a newly added date column passes unnoticed —
   the guard reports green while seeing nothing. `db:generate` runs both.

6. Run the drift check. It must pass for **both** providers before you open the PR:
   ```bash
   SHADOW_DATABASE_URL=postgresql://user:pass@127.0.0.1:5432/blackvault_shadow npm run db:check-drift
   ```
   Without `SHADOW_DATABASE_URL` it checks SQLite only and says it skipped PostgreSQL. Prisma
   **wipes** the shadow database, so the check refuses a `SHADOW_DATABASE_URL` that equals
   `DATABASE_URL` or `POSTGRES_URL`, or whose database name does not have `shadow`, `scratch` or
   `test` as a whole word split by `_` or `-` (`blackvault_shadow`, `test_db` and `scratch` pass;
   `latest` and `contest` do not).

**Why both.** At startup the container runs `prisma migrate deploy` for its own provider only.
A SQLite migration without its PostgreSQL twin passes every SQLite test, then ships a client
that queries columns the PostgreSQL database does not have: runtime errors for every
PostgreSQL user (and the reverse for SQLite users). The drift check fails when a provider's
migration history does not produce its schema.

## Field encryption

`src/lib/encryption/fields.ts` (`ENCRYPTED_FIELDS`) is the **one** registry of which
columns are encrypted at rest (field-encryption spec, `docs/superpowers/specs/2026-09-30-field-encryption-design.md`,
D1). Making a new field sensitive — or adding a new sensitive field — needs **all** of:

1. A registry entry in `ENCRYPTED_FIELDS`.
2. A `String` column in `prisma/schema.base.prisma` (ciphertext is always text, even for
   a field that is logically a date or a number — see the `kind` discussion in
   `fields.ts`'s own comment).
3. A migration for both providers (see **Changing the schema** above).
4. The **same** entry mirrored into `ENCRYPTED_FIELDS` in `scripts/rotate-encryption-key.mjs`
   (it cannot import from `src/` — it runs as plain ESM, no bundler, inside the
   container). `scripts/rotate-encryption-key.test.ts` asserts byte-for-byte that the two
   lists are identical; forgetting the mirror fails that test, not the rotation itself.

A guard test in `src/lib/encryption/fields.test.ts` also fails if a registered field's
schema column is not `String`.

**Client order.** The app's Prisma client is assembled in exactly one place,
`src/lib/prisma.ts`: `withAudit(withEncryption(base))`. Prisma runs query hooks in the
order the extensions were added, so the **encryption** hook runs first/outermost, and
the **audit** hook runs nested inside it (`src/lib/encryption/extension.ts`'s REDISPATCH
comment has the full mechanism). One consequence of that nesting: when audit re-dispatches
its own before/after reads for a row (fresh calls that re-enter the whole chain from the
top), those calls pass through the encryption hook's decrypt-on-read, so audit sees them
decrypted. But audit's own *write capture* — the raw args/result of the create/update it
is auditing — sees whatever the encryption hook already did to them on the way in, i.e.
**ciphertext, not plaintext**. Either way, the stored audit `changes` are redacted (serial
numbers and NFA fields never appear even decrypted — see **Audit log** below). Get the
nesting backwards in a change here and a third extension added later would inherit the
wrong assumption about what it sees.

**No raw SQL on an encrypted column.** `$queryRaw`/`$executeRaw` (and their `*Unsafe`
variants) bypass both extensions entirely, so a raw query naming an encrypted column
would read ciphertext as if it were plaintext, or write plaintext where the extension
would have encrypted it. A guard test in `fields.test.ts` scans all of `src/` and
`scripts/` for a registered field name within 10 lines of a raw SQL call and fails if it
finds one. The one-time startup migration (`src/lib/encryption/startup.ts`) and the
rotation script are the deliberate, reviewed exceptions — they use a **raw, unextended**
Prisma client (`createRawPrismaClient()` in `src/lib/prisma.ts`) precisely because they
must read and write the stored form itself.

**`core.mjs` is the only crypto code.** `src/lib/encryption/core.mjs` (plain ESM, with
`core.d.mts` beside it) holds every piece of actual cryptography: key parsing/loading,
HKDF subkey derivation, field encrypt/decrypt, the fingerprint, and backup seal/open.
The app (`allowJs` is on) and every CLI script (`scripts/rotate-encryption-key.mjs`,
test files) import this one file. Never add a second implementation of any of this —
not even a "simpler" version for a script.

**Reads are strict.** A non-null value in a registered column that does **not** start
with `bv2:` throws `EncryptedFieldDecryptError` with cause `PLAINTEXT_AT_REST`
(`src/lib/encryption/extension.ts`). The one-time startup migration runs on the raw
client before the app serves any request, so in practice nothing legitimate ever hits
this — a value that does is a bug (a missed write path), and it is meant to surface as
an error page, not silently store or return plaintext.

**The gated `RUN_SERVER_TESTS` test.** `src/app/api/backup/restore/route.c1.proxy-body-size.test.ts`
builds and starts a real server process to prove the request-body size cap actually
works end to end through Next's own proxy layer — too slow and heavy for the default
`npm test` run, so it's `describe.skipIf(!process.env.RUN_SERVER_TESTS)`, not a bare
`it.skip` (skipping the whole `describe` skips its expensive `beforeAll` too, not just
the assertion). CI's `verify` job sets `RUN_SERVER_TESTS=1` and runs it right after its
own `npm run build`, so the build is already current. Run it locally the same way:
```bash
RUN_SERVER_TESTS=1 npx vitest run src/app/api/backup/restore/route.c1.proxy-body-size.test.ts
```

**Prisma error logging is event-only.** Every Prisma client this app constructs
(`src/lib/prisma.ts`) uses `log: [{ emit: "event", level: "error" }]`, never the plain
`["error"]` string form — the string form makes Prisma print the full pretty-printed
failing query straight to stdout/stderr itself, which for a validation error is every
field of every row in the failing write. The `'error'` event handler logs only
`target` (an engine-internal component tag), never `message` (the unsafe string).

**The update scripts' line-ending override.** `update.sh` / `update.bat` can temporarily
mark `install.bat` / `update.bat` `-text` in `.git/info/attributes` so a line-ending-only
difference in the index doesn't block `git pull` (see README, "Upgrading to this
release"). Every line it adds carries the marker ` blackvault-update` at the end — not a
`#` comment, which Git rejects on a line with a trailing `#` token — and the very first
thing every run does is strip any such marked line (and any `.blackvault-update.*`
backup file) left behind by an earlier run that could not restore cleanly (power loss,
`SIGKILL`). The override must never outlive the script that added it.

## Encrypted files

Uploaded photos and documents are stored as `BVF1` files (spec 3b,
`docs/superpowers/specs/2026-10-01-encrypted-files-design.md`). `src/lib/files/storage.ts` is the
one place that knows where they live and how they are written and read.

**Routes never touch file bytes directly.** Write an upload with `writeEncryptedFile(absPath,
plaintext)` and serve one with `readDecryptedFile(absPath)` (plus `fileResponseHeaders()` for the
`no-store` headers). `readDecryptedFile` throws `FileAtRestError` (`PLAINTEXT_AT_REST` or
`DECRYPT_FAILED`, with `causeCode`); answer it with a generic 500 and log the path, never put it
in the response. A guard test, `src/lib/files/no-plaintext-route-io.test.ts`, scans every
`route.ts` under `src/app` and fails on a `writeFile` / `writeFileSync` / `readFile` /
`readFileSync` call. Its allow-list (currently only `api/backup/route.ts`, which writes the sealed
backup) fails too if a listed file no longer needs its entry. It is a text scan: it does not catch
an aliased import, `createWriteStream`, `copyFile` or `appendFile`, so do not rely on it alone.

**Use the uploads-root helpers, never a hard-coded path.**

- `uploadsRoot()` — `IMAGE_UPLOAD_DIR` when set, else `<cwd>/uploads` (`/app/uploads` in Docker).
- `documentsRoot()` — `<uploadsRoot>/documents`. `Document.fileUrl` stays
  `/api/files/documents/<name>`; only the folder behind it moved.
- `legacyDocumentsRoot()` — the pre-3b `<cwd>/storage/uploads/documents`. Read only by the
  startup move step; nothing writes there.

**Atomic writes and temp names.** `writeAtomic()` writes `<name>.<8 random hex>.tmp`, opened
`"wx"` (create-exclusive, so it never follows a planted link or collides with a concurrent
writer) with mode 0600, chmodded, written in full (`writeFull` loops on short writes), fsynced,
renamed over `<name>`, then the folder is fsynced. The startup sweep in
`src/lib/files/startup.ts` deletes only names matching `/\.[0-9a-f]{8}\.tmp$/`
(`WRITE_ATOMIC_TMP`), so a temp file must come from `writeAtomic` — a hand-made `foo.tmp` is
neither swept nor encrypted. Rotation's staging `<name>.rot` is written through the same
primitive, so its temps are `<name>.rot.<8hex>.tmp` and are swept too.

**Startup order.** `runEncryptionStartup()` (`src/lib/encryption/startup.ts`) calls
`assertEncryptionKey()` first and `runFileStartup()` last, after the database migration and
compaction, on the same raw client and before the app serves. Keep `assertEncryptionKey` before
`runFileStartup`: the file step finishes `.rot` files that are under the current key and refuses
on files under any other key, so it must only ever run once the key is proven to be this
database's. Nothing pins that order yet except this paragraph and the code comments.
Between the two, right after `assertEncryptionKey()` and before the pre-encryption snapshot and the
migration, `assertNoUnfinishedRestore()` (`src/lib/files/startup.ts`) refuses to start while a
full restore's marker (`.restore-<stamp>.db-started`) is in the uploads folder. It stays after the
key check, so a missing or wrong key is reported as that, and before everything that writes, so
nothing touches an install that may be half restored (`src/lib/encryption/startup.real-db.test.ts`
pins both). Only the app's start calls it; what a marker is, is defined once, in
`src/lib/backup/restore-marker.ts`.

**The rotation script's mirrors.** `scripts/rotate-encryption-key.mjs` runs as plain ESM in the
container and cannot import TypeScript, so it mirrors `uploadsRoot`, `writeAtomic` (with
`writeFull`), the folder walk and the `.rot` naming from `src/lib/files/`.
`scripts/rotate-encryption-key.test.ts` asserts the `uploadsRoot` mirror equals the real one (as
it does for `ENCRYPTED_FIELDS`). The `writeAtomic` mirror and the walk have **no** equality test:
change them in both places, by hand.

**`scripts/uploads-snapshot.sh` runs inside the container.** `scripts/db-snapshot.sh` starts a
one-off container of the app image (`docker compose run --user 0:0`), mounting this checkout's
copy of the script and the host's `backups/`. As root it only creates `backups/uploads-<ts>.partial`
for uid 1001; the copy runs as 1001 with `su-exec`. It must, because the host user cannot read
the uploads (mode 600, uid 1001). The image ships busybox, not bash: keep the script POSIX `sh`.
Exit 3 means "nothing to copy". `scripts/db-snapshot.bat` (Windows) still copies on the host.

## Full backups

A full backup is one `BVB1` file (spec 3c, `docs/superpowers/specs/2026-10-02-full-backups-design.md`;
its "Changes during implementation" section is the list of what differs from the design). The
sealing (`createBackupSealer` / `createBackupOpener`) is in `src/lib/encryption/core.mjs`, like
all other crypto. Everything else is in `src/lib/backup/`: `tar.ts` and `manifest.ts` (the
plaintext stream), `full-backup.ts`, `full-verify.ts`, `full-restore.ts`, `full-lock.ts`,
`full-prune.ts` (`--keep`), `entry-names.ts` (which file names an archive may hold — one rule
for backup, verify and restore) and `full-job.ts` (the Settings button's in-process job).
`src/lib/files/reencrypt.ts` is the re-encryption engine.

**The script bundles.** The three programs the wrappers run in the container are TypeScript
entry files, `scripts/entry/full-backup.ts`, `full-restore.ts` and `reencrypt-files.ts`. They
import from `src/` with `@/`, so they cannot run as they are:

```bash
npm run build:scripts     # scripts/entry/<name>.ts → dist/scripts/<name>.mjs (esbuild)
```

`scripts/build-scripts.mjs` bundles **every** `*.ts` file directly inside `scripts/entry/`, so a
new program is a new file there and nothing else; for the same reason a test must never live in
that folder (the CLI tests are `scripts/*-cli.test.ts`). `@prisma/client` and `.prisma/*` are left
external and resolve against the image's own `node_modules`. The Dockerfile runs the build and
copies `dist/scripts` into the image; `dist/` is not committed. The CLI tests build the bundle
themselves, into a scratch folder `dist/bv-test-out-*` inside the repository (ignored with the rest
of `dist/`, and removed when the test ends; it has to be there so that the bundle finds
`@prisma/client` in the repository's `node_modules`), and run it under plain `node`.

**The wrappers.** `backup.sh`, `restore.sh` and `reencrypt-files.sh` share
`scripts/backup-common.sh`; each has a `.bat` twin that must change with it.
`scripts/snapshot-restore.sh` (the rollback's file work) runs inside the container as root: keep
it POSIX `sh`. The passphrase and the old key reach the programs on standard input only.
`scripts/full-backup-wrapper.test.ts`, `full-restore-wrapper.test.ts` and
`reencrypt-files-wrapper.test.ts` pin that statically (every line that names the passphrase
variable), because a process listing cannot be relied on to catch a short-lived helper.

**The slow memory test.** `scripts/full-backup-cli.test.ts` has one test behind
`it.runIf(!!process.env.RUN_SLOW_TESTS)`: a child process running only the backup engine over
2 GiB of uploads must peak under 300 MB of resident memory. The cap is asserted on Linux only
(512 MB elsewhere: macOS counts freed pages). CI's `verify` job runs it on every push:

```bash
RUN_SLOW_TESTS=1 npx vitest run scripts/full-backup-cli.test.ts
```

If it fails, find what now buffers; do not raise the cap.

**The Linux Docker job.** The `encryption-key-linux` job runs three scripts in order, against the
image it builds, on real containers:

```bash
./scripts/ci/encryption-key-linux.sh                          # install A; key handling (3a, 3b); upload folder ownership; sharp and the capture routes
./scripts/ci/full-backup-entrypoint-linux.sh app-blackvault   # a backup folder that refuses chown
./scripts/ci/full-backup-linux.sh                             # backup, restore, rollback, re-encrypt
```

The first and the third need a real Linux Docker host and **passwordless sudo**, and they are
not gentle: they create the users `bvtest` (uid 1234) and `bvother`, install under
`/home/bvtest/`, use port 3000 and the container names `blackvault` and `blackvault-db`,
bind-mount a folder onto itself and loop-mount FAT images under `/mnt`. They create `data/db` and
`data/uploads` as the host user (as `install.sh` does) and never chown them: the container's
entrypoint must make them writable for uid 1001, and the scripts assert it. Run them from the repository root in a throwaway VM, never on
a machine that runs BlackVault. The third takes over the install the first one leaves, so it
cannot run alone. The second needs only Docker and an image name, changes nothing on the host,
and runs on Docker Desktop and OrbStack too:

```bash
docker compose build && ./scripts/ci/full-backup-entrypoint-linux.sh "$(docker compose config --images blackvault | head -n 1)"
```

`full-backup-linux.sh` reports a failed check and carries on, so one run lists everything that
is wrong; it exits 1 at the end. Its header lists what it proves. Two things in it are worth
knowing before changing the restore: the failing restore is made by turning `uploads/documents`
into a mount point (the folder swap then fails with `EBUSY` *after* the database step has
committed), and "the database is unchanged" is a per-table checksum of every table except
`AuditEvent` and `Session`, which the running app writes by itself.

**Windows scenarios.** `scripts/ci/windows/Test-WindowsInstallers.ps1` names its full-backup
scenarios by wrapper: `BK<n>` for `backup.bat`, `RS<n>` for `restore.bat`, `RF<n>` for
`reencrypt-files.bat`. Docker is a stub there (`docker-stub.cs`, compiled to `docker.exe`), so
they prove the batch logic and that the passphrase bytes arrive on docker's standard input, not
that a backup works. Every scenario passes `--passphrase-file` (and `--yes`): the typed prompts
have no scenario. Add the next number; do not renumber.

## Photos

A gallery photo is a `Photo` row owned by exactly one of six item types, with two encrypted files
under `<uploadsRoot>/images/photos/`: the original (`<id>.<ext>`) and a preview
(`thumbs/<id>.webp`). Both are under `images/`, so full backups, restore and key rotation cover
them with no change to `src/lib/files/upload-walk.ts`. `Photo` is in `BACKUP_MODELS`
(`src/lib/backup/models.ts`, after all six owners) and is not a required key, so an older archive
without `photos` still restores. `CapturePass` is in `BACKUP_EXCLUDED_MODELS`: a pass is a short-lived
credential and is neither backed up nor restored (a restore leaves the passes that exist).

Two files are the only place their decision is made:

- **`src/lib/images/process.ts` is the only place pictures are processed.** Every picture upload
  (photos, main pictures, paperwork, jpg/png/webp documents) goes through `processPicture`, which
  re-encodes with `sharp`, removes the metadata, rejects HEIC and enforces the size and pixel limits.
  Do not call `sharp` anywhere else.
- **`src/lib/photos/owner.ts` is the only place a photo's owner column is chosen.** It maps the
  entity type to `firearmId`, `accessoryId`, `gearId`, `kitId`, `ammoStockId` or `supplyId`, and the
  routes never take an owner from a request body once a capture pass has resolved the item. `src/lib/photos/client-constants.ts` mirrors the
  values for client components; the server module is the authority.

The public capture routes (`/capture/<token>`, `/api/capture/<token>`) are the only unauthenticated
upload routes; the token reaches them only in the URL path and only its hash is stored. A gallery
photo whose file is missing (a JSON-only restore) is reported at startup like a missing document
(`src/lib/files/startup.ts`), never as a startup failure.

The opposite case, a file with no row, is found by `checkUnusedPhotoFiles` and removed by
`removeUnusedPhotoFiles` (`src/lib/photos/store.ts`), behind the admin route
`/api/admin/photo-files/unused` (GET counts, POST removes). Only names the store gives files
(`<32 hex>.<jpg|png|webp>`, `thumbs/<32 hex>.webp`) in the two photo folders are looked at. A file
is kept when any `Photo` row has its name or id (whatever the owner, or none), when an item's
`imageUrl` is its URL, or when it changed less than `UNUSED_PHOTO_MIN_AGE_MS` (1 hour) ago. The
POST finds the files again itself and runs inside `whileNoBackupOrRestore`
(`src/lib/backup/busy-guard.ts`), which refuses while a full backup or restore runs or a restore
marker is present, and holds the full-backup lock while it deletes. It records
`UNUSED_PHOTO_FILES_REMOVED`. The Settings JSON restore (`POST /api/backup/restore`) runs its
replace inside the same guard (409 while busy), so none of these runs beside it. Anything new that
deletes rows or files in bulk, or replaces them, belongs inside it too.

Documents are not deleted with their item. Every item-delete route calls
`markItemDocumentsDeleted` (`src/lib/documents/soft-delete.ts`) on the transaction that deletes the
item, before the delete, for the item and for every item it deletes with it (a firearm's or a
build's accessories with `deleteAccessories`). It sets `Document.deletedAt` and `deletedFrom` (a
label such as `Firearm: Glock 19`); the delete's `SetNull` then clears the owner column. Owner columns
alone never mean "deleted": a Document Library upload has none, so the migration that added the
columns changed no rows and existing documents stayed live. A new item
delete path must call it too. Every user-facing read of `Document` carries `LIVE_DOCUMENT`
(`deletedAt: null`), including the file route `/api/files/documents/<name>`, which serves a file
only when a live document points at it. The admin routes under `/api/admin/documents/deleted` are
the only readers of deleted documents. `purgeExpiredDocuments` (`src/lib/documents/purge.ts`)
removes rows older than `DOCUMENT_RETENTION_DAYS` (30) and then their files, inside
`whileNoBackupOrRestore`, with row auditing off and one `DOCUMENTS_PURGED` event (counts only);
"Delete now" records `DOCUMENT_PURGED`. `src/instrumentation.ts` starts the schedule
(`startDocumentPurgeSchedule`): once at start, then every 24 hours on an `unref`'d timer.

`sharp` is a native module: the standalone image must carry it. `scripts/ci/encryption-key-linux.sh`
(step 2e) runs it inside the built container and also checks the capture page's headers and layout
against the running server.

## Docker Compose

There is **one** production compose file, `docker-compose.yml`, and plain `docker compose` (no
`-f`) is correct for every install. `.env` chooses the database: `COMPOSE_PROFILES=postgres` turns
on the `db` service, and with no profile only the app runs, on SQLite.

That is deliberate. The `update.sh` already on users' machines runs `git pull` and then a bare
`docker compose build --pull` / `up -d`. Bash keeps executing the old copy of the script, so
those calls read whatever `docker-compose.yml` says after the pull. An existing SQLite install has
a `.env` with only `DATA_DIR` and `PORT`, so a bare `docker compose` with no `.env` changes must
keep meaning SQLite, forever. Keep it that way:

- **Never use `${VAR:?message}` in `docker-compose.yml`.** Compose interpolates it even for a
  service whose profile is off, so a required `BLACKVAULT_POSTGRES_PASSWORD` fails the SQLite
  default before anything starts. Use `${VAR:-default}`. An empty `BLACKVAULT_POSTGRES_PASSWORD`
  with the profile on makes the postgres container itself refuse to start, which is loud enough.
- The app's `depends_on: db` must keep `required: false`, or SQLite installs fail to start.
  `required` needs Docker Compose 2.20+, so `require_compose` in `scripts/compose-provider.sh`
  (mirrored as `:require_compose` in both `.bat` files) refuses anything older before touching
  anything. Raise `COMPOSE_MIN_VERSION` there, and in the batch mirror, if the file ever needs a
  newer Compose feature.
- Every app setting that differs by provider comes from `.env` with a SQLite default
  (`DB_PROVIDER=${BLACKVAULT_DB_PROVIDER:-sqlite}`,
  `DATABASE_URL=${BLACKVAULT_DATABASE_URL:-file:...}`).
- **Never interpolate a generic name** (`${DATABASE_URL}`, `${DB_PROVIDER}`,
  `${POSTGRES_PASSWORD}`) in a compose file. Compose lets a variable exported in the user's shell
  override `.env`, and many machines export `DATABASE_URL` for Prisma. A relative `file:` URL
  there gives the container a healthy, **empty** database in its writable layer, and every write
  is lost on recreate. The `.env` keys are `BLACKVAULT_*` so nothing else sets them; compose maps
  them to the generic names inside the container, so app code keeps reading `DATABASE_URL` and
  `DB_PROVIDER`. This must print nothing:
  ```bash
  grep -rnE '\$\{(DATABASE_URL|DB_PROVIDER|POSTGRES_PASSWORD)' docker-compose*.yml
  ```
  `DATA_DIR`, `PORT` and `COMPOSE_PROFILES` keep their names: every existing install's `.env`
  uses the first two, and the third is Compose's own.
- Check both shapes before merging a compose change:
  ```bash
  docker compose --env-file /dev/null config --services     # as if no .env: blackvault only
  docker compose --env-file postgres.env config --services  # a Postgres .env: db, blackvault
  ```
- `docker-compose.migrate.yml` is only an overlay for the SQLite -> PostgreSQL copy, and
  `docker-compose.dev.yml` is only for development.

## The connection gate

`gate/` is plain ESM JavaScript (`.mjs`), run directly by `node` — the Dockerfile's `CMD` runs
`node gate/gate.mjs` after `prisma migrate deploy`, not `npm start`. It owns the public port
inside the container, resets connections from untrusted peers before Next ever sees them, and
proxies everything else to Next's standalone server on `127.0.0.1:3001`. Its tests are vitest
`.test.ts` files beside the `.mjs` they cover (`gate/gate-core.test.ts`,
`gate/gate-server.test.ts`); run them with the usual `npm test`. `npm run dev` does not go
through the gate at all — the dev server binds its port directly, so gate behavior (trusted
proxies, direct access, connection resets) is only exercised in a built image. The gate reads
container-side env vars `PUBLIC_URL`,
`TRUSTED_PROXIES`, `ALLOW_DIRECT_ACCESS` and `DIRECT_ACCESS_INITIAL`, which `docker-compose.yml`
maps from the host-side `BLACKVAULT_PUBLIC_URL`, `BLACKVAULT_TRUSTED_PROXIES`,
`BLACKVAULT_ALLOW_DIRECT_ACCESS` and `BLACKVAULT_DIRECT_ACCESS_INITIAL` in `.env` — same
`BLACKVAULT_*`-prefix convention as the database vars above, for the same reason.

## Authentication

`src/lib/auth/*` are pure, DB-touching modules with no Next.js request/response types, so
they're unit-tested directly:

- `password.ts` — scrypt hash/verify (`hashPassword`, `verifyPassword`, and `dummyVerify` for
  a timing-safe "no such user" path). `password-policy.ts` holds the client-safe `PASSWORD_MIN`
  constant on its own, because `password.ts` imports `node:crypto` and must never end up in a
  client bundle.
- `tokens.ts` — INVITE/RESET/SETUP token create, hash and single-use redeem; `TOKEN_TTL_MS`
  (`INVITE` 7 days, `RESET` 24 hours; `SETUP` has no expiry but only one unused token exists at
  a time).
- `sessions.ts` — DB-backed sessions: `SESSION_COOKIE`, `createSession`, `validateSession`,
  `sessionCookie`, `endUserSessions`.
- `admins.ts` — admin user management; the last active admin can never be demoted or disabled.
- `setup-state.ts` — `hasAnyUser()`, cached forever once true (it can only go from false to
  true).
- `throttle.ts` — per-key login throttle (`createThrottle`): free failures, then exponential
  backoff capped at 15 minutes, never a hard lockout.
- `username.ts` — `normaliseUsername` (trim + lowercase) and username/display-name validation.
- `next-path.ts` — `safeNextPath`, the post-login redirect sanitiser (rejects `//`, `/\`,
  schemes, control characters).
- `route-helpers.ts` — shared plumbing for the `/api/auth/*` routes.

`src/lib/server/auth-gate.ts` exports `decideAuth`, the pure per-request policy function
(public paths, setup-required, login-required, admin-only) — no I/O, table-tested against
path kind × auth state. `src/proxy.ts` gathers the request's input and applies spec 1's
host/origin gate (`decideRequest`) first, then `decideAuth`, so a request must pass the
connection-level gate before authentication is even considered.

`src/lib/server/auth.ts` exports `getCurrentUser()` (wrapped in React `cache()`, which dedupes
calls within a single server-component render — but does nothing in a route handler, where every
call re-validates the session; see **Audit log** below for the per-request memo this motivated),
`requireAuth()` and `requireAdmin()`. `getCurrentUser` always re-validates the session cookie
against the database — it never trusts a header set by `proxy.ts`, so a request that somehow
reaches a route handler without going through the proxy still can't claim to be someone.

### Testing routes that require auth

Route tests mock `@/lib/server/auth` the same way other route tests mock Prisma:

```ts
vi.mock("@/lib/server/auth", () => ({
  requireAuth: vi.fn().mockResolvedValue(null),
}));
```

(see `src/app/api/images/upload/route.test.ts`). `requireAuth`/`requireAdmin` return `null`
to mean "authorized, keep going" and a `NextResponse` to mean "reject with this response" —
mock the return value accordingly to simulate a signed-out or non-admin caller.

## Audit log

`src/lib/audit/registry.ts` holds the single list of models the audit log records
(`AUDITED_MODELS`) and the ones it deliberately does not, each with a reason
(`AUDIT_EXCLUDED_MODELS`). A schema model that lands in neither list fails `registry.test.ts` —
the same shape of guard `src/lib/backup/models.ts` uses for the backup registry, so a new model
can never go silently unaudited.

Capture is automatic: `src/lib/audit/extension.ts` wraps the Prisma client and records every
create/update/delete/upsert on an audited model in the same transaction as the change, with the
acting user resolved *before* the transaction opens — resolving it from inside one would need the
database connection the transaction is already holding, which deadlocks on SQLite's
`connection_limit=1`. No route calls the extension directly.

- `withoutRowAudit(fn)` (`src/lib/audit/context.ts`) turns off automatic row auditing for
  everything `fn` does, including any transaction it opens. Restore uses it — it replaces every
  row and logs one `RESTORE` event afterward instead of one entry per row — and so does
  `scripts/reset-db.ts`.
- `recordEvent(client, { action, entityType?, entityId?, entityLabel?, changes? })`
  (`src/lib/audit/events.ts`) is the explicit call for security events the extension can't infer
  from a row write: logins/logouts, invites, role changes, enable/disable, reset links, password
  changes, the direct-access toggle, backups and restores, removing unused photo files. Pass the open transaction client to
  commit or roll the event back with the change it belongs to; `recordEventBestEffort` is the
  same call but never throws, for call sites whose main work already committed outside a
  transaction (an audit-write failure there must not turn an already-successful action into a
  500).

`src/lib/server/client-ip.ts` trusts only the **last** `X-Forwarded-For` value, and only when
`trustsForwardedHeaders()` is true (i.e. `TRUSTED_PROXIES` is set) — never the first value, which
is client-controlled, and never anything at all when no proxy is trusted.

## Versioning

CalVer `YYYY.M.D` plus a short sha, e.g. `2026.9.26-81f8b3a`.

- The version is **derived, not stamped**. `scripts/ci/derive-image-tags.sh` builds it from the
  **commit date** (UTC, no leading zeros — the same rule as `calverForDate` in
  `src/lib/version.ts`) and the commit's sha7. There is nothing to bump by hand.
- Deriving it from the commit date, rather than from the wall clock at build time, is what makes
  a re-run of a failed workflow produce the *same* immutable tag instead of minting a second one
  for unchanged code.
- That one string is both the image tag and the `APP_VERSION` build arg, so the version the
  Settings page and `/api/health` report is always an image tag you can pull. Do not introduce a
  second source for it.
- `:latest` is not a version of its own: it is a pointer to one `:<calver>-<sha7>` manifest, set by
  a promotion.
- `package.json`'s `version` field is npm metadata only. Nothing reads it at runtime.

**No leading zeros.** `2026.9.20` is valid; `2026.09.20` is not valid semver and npm will reject
it. The derive script strips them.

## Publishing

There are no release tags and no release ritual. Merging to `develop` publishes; a promotion
releases.

| Event | Result |
| ----- | ------ |
| Push to `develop` | `publish.yml` pushes `ghcr.io/doomcrewinc/blackvaultarmory:develop` + `:<calver>-<sha7>` |
| Push to any other branch, including `master` | Nothing is published |
| `promote.yml` run (manual, `dry_run` off) | `master` fast-forwards to a `develop` commit, and `:latest` is pointed at that commit's existing `:<calver>-<sha7>` manifest |

Every commit gets the immutable `:<calver>-<sha7>`, so any deploy can be pinned to an exact
commit and rolled back to one. It is written once: `scripts/ci/check-pinned-tag-free.sh` asks the
registry before the builds and again before the tags are pushed, and a tag that is already
published, or a registry that cannot say, fails the run with no tag pushed. Re-running the run of
a commit that already has its image therefore fails; re-running one that never got it publishes
it. The check asks anonymously, as installs do, so the package must be public. `.github/workflows/publish.yml` builds `linux/amd64` and
`linux/arm64`, each on a runner of its own architecture (no emulation), then one last job ties the
two images into a manifest list and writes the tags. Every job has a time limit, so a build that
hangs fails instead of holding up the merges queued behind it.

`:latest` is produced in exactly one place: `scripts/ci/promote-retag.sh`, run by the `retag` job
of `promote.yml`. A build never pushes it. `floating_tag_for` in `scripts/ci/derive-image-tags.sh`
has no arm that prints `latest` (an unmapped ref exits 1), and a redundant assertion in `derive()`
re-checks the result, so a careless edit fails the build instead of overwriting the tag every
`latest`-line install pulls. Both halves are covered by `scripts/ci/derive-image-tags.test.ts`,
including a mutation test.

To see what a branch would push, without a runner:

```bash
bash scripts/ci/derive-image-tags.sh develop "$(git rev-parse HEAD)"
```

`publish.yml` does **not** set `cancel-in-progress`. The tags are written in one step by the last
job; cancelling a run part-way leaves ghcr.io holding untagged images that nothing references, and
a newer run cancelling an older one could leave a floating tag behind. The concurrency group is
per-ref, so successive merges to the same branch queue rather than race. Note that GitHub still
drops a *pending* run when a newer one queues behind the same group: a commit sandwiched between
two rapid merges may not get an image. Re-run its workflow run from the Actions tab if you need
one. Promotion refuses a commit that has no image.

### Promoting `develop` to `latest`

Run the **Promote** workflow from the Actions tab, or:

```bash
gh workflow run promote.yml --repo doomcrewinc/BlackVaultArmory -f dry_run=true
```

It never builds: it moves `master`, then re-tags an image that was already built and checked. Inputs:

| Input | Default | Meaning |
| ----- | ------- | ------- |
| `dry_run` | `true` | Run every gate and test, report what would be promoted, push nothing. Set it to `false` to promote. |
| `target` | empty = `develop`'s head | A commit on `develop` (7-40 hex digits) to promote. Everything before it on `develop` ships too. |
| `upgrade_from` | empty = current `master` | An image tag `<calver>-<sha7>` the upgrade legs start from. See below. |

The jobs, in order; each refuses on failure:

1. **gate**: `master` must fast-forward to the target (when `master` already is, or contains, the
   target the run ends green with "nothing to promote" and the rest is skipped); CI must be green on
   that exact commit; its `:<calver>-<sha7>` must be published with both architectures (the manifest
   digest is recorded); and a given `upgrade_from` must be published and be an earlier commit of the
   target.
2. **install-test**, four legs on amd64: **fresh** and **upgrade**, each on **sqlite** and
   **postgres**. A fresh leg runs the target's `install.sh` in image mode (line `latest`), then checks
   health, the version, a first admin sign-in and sample data of every item kind. An upgrade leg
   installs the start point (the current `master`, or `upgrade_from`'s commit), seeds data and a
   photo, then runs the **installed (old)** `update.sh` against the target, as a user would, and checks
   the same things, that the old script handed over to the new one, `update-history.log`, and that
   every seeded row and the photo read back unchanged. Each leg also checks that the container runs
   the digest the gate recorded.
3. **promote**: fast-forwards `master` to the target. Skipped on a dry run.
4. **retag**: points `:latest` at the digest the gate recorded (`promote-retag.sh`). It refuses if
   `:<calver>-<sha7>` has been re-pushed since the gate, and reads `latest` back to check it.
5. **report**: always runs; the summary's final word.

**If `retag` fails after `promote` succeeded** (`master` has moved, `:latest` has not), re-run
just that job: in the failed run, **Re-run failed jobs**. The gate's recorded digest is reused, so
it re-tags the same image that was tested. It is safe to repeat.

**`master` is protected by the repository ruleset "master: promote only".** It refuses deleting
`master`, a push that is not a fast-forward, and a merge commit. It also refuses a commit unless the
`ci.yml` checks listed in `CLAUDE.md` and `SonarCloud Code Analysis` have passed on it. Promote's
push meets all four, because it fast-forwards to a `develop` commit CI has already run on. The
ruleset does not require a pull request and does not require the Snyk checks: Promote pushes
without a pull request, and Snyk reports only on pull requests, never on the merged commit, so
either rule would refuse every promotion. When a required check is renamed in `ci.yml`, rename it
in the ruleset too (Settings, Rules, Rulesets), or every promotion is refused.

**The first promotion must set `upgrade_from`.** `master` still holds the V1-era code, which is not a
meaningful start point. Dispatch the first promotion with `upgrade_from` set to the version of a real
`develop` install, the tag its Settings page or `/api/health` reports (for example `2026.9.26-81f8b3a`).
Leave it empty from then on. Do a `dry_run` first.

The `ghcr.io` package must be public for installs to pull anonymously. No Action can change
that; it is a one-time setting under Settings, Packages, Package settings, Change visibility.

For the user side of this (lines, switching, rollback) see **Releases, lines and updates** in
`README.md`.

## Hotfixes

Land the fix on `develop` with a `hotfix/<slug>` PR, let `publish.yml` build it, then promote.
There is no separate path to `master`: pushing to `master` directly publishes nothing, and a commit
on `master` that is not on `develop` stops every later promotion (`master` can no longer
fast-forward) until `develop` has merged `master`. Promoting a commit also ships every commit
before it on `develop`, so a fix ships together with whatever precedes it there.

That is why work is merged to `develop` only when it is ready to ship. When something that is not
ready sits ahead of an urgent fix anyway, revert it on `develop` (a PR like any other), promote,
then re-apply it.

## Syncing with upstream

```bash
git fetch upstream
git checkout V1.2 && git merge --ff-only upstream/V1.2 && git push origin V1.2
git checkout develop && git merge V1.2      # resolve conflicts here, never on V1.2
```
