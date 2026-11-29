/**
 * scripts/ci/promote-migrations.sh, executed against real Prisma.
 *
 * The promote install legs must stop at "migrations" when the target's
 * migrations did not all apply. Here `sudo` and `docker` are stubs: the
 * one-off container becomes the repository's own Prisma CLI, run in a copy
 * of the SQLite schema and migrations against a scratch database. Each case
 * puts that database in a state a bad target leaves behind (a migration that
 * failed, one never applied) and checks that the script fails on it.
 */
import { execFile, spawnSync } from "child_process";
import fs from "fs";
import os from "os";
import path from "path";
import { afterEach, describe, expect, it } from "vitest";

const REPO = path.join(__dirname, "..", "..");
const SCRIPT = path.join(__dirname, "promote-migrations.sh");
const PRISMA_CLI = path.join(REPO, "node_modules", "prisma", "build", "index.js");

// sudo -u USER -H CMD...: runs CMD as the caller.
const SUDO_STUB = `#!/bin/bash
while [ $# -gt 0 ]; do
  case "$1" in -u) shift 2 ;; -H) shift ;; *) break ;; esac
done
exec "$@"
`;

// The exact one-off container command the script must run; anything else is
// an error, so a changed command fails here instead of passing unseen.
const DOCKER_STUB = `#!/bin/bash
case "$*" in
  "compose run --rm -T blackvault node node_modules/prisma/build/index.js migrate status --schema prisma/sqlite/schema.prisma")
    [ -z "\${BV_STUB_SLEEP:-}" ] || exec sleep "$BV_STUB_SLEEP"
    shift 7
    exec node "$BV_PRISMA_CLI" "$@" ;;
  "compose logs --no-color blackvault")
    echo "Applying migration 20250101000000_init"
    echo "[auth] Setup token: ABCD-EFGH-JKLM-NPQR" ;;
  *) echo "docker stub: unexpected: $*" >&2; exit 99 ;;
esac
`;

const tmpDirs: string[] = [];
afterEach(() => {
  for (const dir of tmpDirs.splice(0)) fs.rmSync(dir, { recursive: true, force: true });
});

/** An app folder with the SQLite schema and migrations, and the stubs. */
function setup() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bv-migrations-"));
  tmpDirs.push(dir);
  const app = path.join(dir, "app");
  const bin = path.join(dir, "bin");
  fs.mkdirSync(path.join(app, "prisma"), { recursive: true });
  fs.cpSync(path.join(REPO, "prisma", "sqlite"), path.join(app, "prisma", "sqlite"), { recursive: true });
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(bin, "sudo"), SUDO_STUB, { mode: 0o755 });
  fs.writeFileSync(path.join(bin, "docker"), DOCKER_STUB, { mode: 0o755 });
  const env: NodeJS.ProcessEnv = {
    ...process.env,
    PATH: `${bin}:${process.env.PATH}`,
    DATABASE_URL: `file:${path.join(dir, "vault.db")}`,
    BV_PRISMA_CLI: PRISMA_CLI,
    CHECKPOINT_DISABLE: "1",
    PRISMA_HIDE_UPDATE_MESSAGE: "1",
  };
  return { app, env };
}

function addMigration(app: string, name: string, sql: string) {
  const dir = path.join(app, "prisma", "sqlite", "migrations", name);
  fs.mkdirSync(dir);
  fs.writeFileSync(path.join(dir, "migration.sql"), sql);
}

/** `prisma migrate deploy`, as the app's container runs it at start. */
function deploy(app: string, env: NodeJS.ProcessEnv) {
  return spawnSync("node", [PRISMA_CLI, "migrate", "deploy", "--schema", "prisma/sqlite/schema.prisma"], {
    cwd: app,
    env,
    encoding: "utf8",
  });
}

function check(
  app: string,
  env: NodeJS.ProcessEnv,
  seconds = "60",
  db = "sqlite",
): Promise<{ code: number; out: string }> {
  return new Promise((resolve) => {
    execFile("bash", [SCRIPT, "bvtest", app, db, seconds], { env, encoding: "utf8" }, (err, stdout, stderr) => {
      resolve({ code: err ? ((err as { code?: number }).code ?? -1) : 0, out: stdout + stderr });
    });
  });
}

describe("promote-migrations.sh", () => {
  it("passes when every migration is applied", async () => {
    const { app, env } = setup();
    expect(deploy(app, env).status).toBe(0);
    const r = await check(app, env);
    expect(r.out).toContain("Database schema is up to date");
    expect(r.out).toContain("migrations: every migration is applied (sqlite)");
    expect(r.out).not.toContain("ABCD-EFGH-JKLM-NPQR");
    expect(r.out).toContain("app log, migrate deploy:\nApplying migration 20250101000000_init");
    expect(r.code).toBe(0);
  }, 60_000);

  it("fails when the target's migration failed", async () => {
    const { app, env } = setup();
    addMigration(app, "29991231000000_broken", 'ALTER TABLE "NoSuchTable" ADD COLUMN "x" TEXT;\n');
    const deployed = deploy(app, env);
    expect(deployed.status).not.toBe(0);
    const r = await check(app, env);
    expect(r.out).toContain("29991231000000_broken");
    expect(r.out).toContain("::error::migrations: prisma migrate status exited 1");
    expect(r.out).not.toContain("every migration is applied");
    expect(r.code).toBe(1);
  }, 60_000);

  it("fails when a migration of the target was never applied", async () => {
    const { app, env } = setup();
    expect(deploy(app, env).status).toBe(0);
    addMigration(app, "29991231000000_pending", 'CREATE TABLE "Injected" ("id" TEXT NOT NULL PRIMARY KEY);\n');
    const r = await check(app, env);
    expect(r.out).toContain("29991231000000_pending");
    expect(r.out).toContain("::error::migrations:");
    expect(r.out).not.toContain("every migration is applied");
    expect(r.code).toBe(1);
  }, 60_000);

  it("fails when the command does not finish in time", async () => {
    const { app, env } = setup();
    const r = await check(app, { ...env, BV_STUB_SLEEP: "5" }, "1");
    expect(r.out).toContain("::error::migrations: prisma migrate status did not finish within 1 s");
    expect(r.code).toBe(1);
  }, 60_000);

  it("refuses a database it does not know", async () => {
    const { app, env } = setup();
    const r = await check(app, env, "60", "mysql");
    expect(r.out).toContain("the database must be sqlite or postgres, not 'mysql'");
    expect(r.code).toBe(1);
  });
});
