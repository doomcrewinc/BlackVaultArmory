import { afterAll, beforeAll, describe, expect, it } from "vitest";
import { execFileSync } from "node:child_process";
import { cpSync, mkdirSync, readdirSync, rmSync } from "node:fs";
import path from "node:path";

/**
 * The upgrade migration on SQLite: a database at the previous migration, with
 * owned and owner-less documents in it, gets the new migration applied by
 * `prisma migrate deploy`, as an update does. Every existing document stays
 * live: a Document Library upload belongs to no item either, so the upgrade
 * must not hide owner-less documents. Runs in a temp directory; the dev
 * database is never touched.
 */
const MIGRATION = "20261129000000_document_soft_delete";
const base = (process.env.TMPDIR || "/tmp").replace(/\/+$/, "");
const dir = `${base}/bv-doc-migration-${process.pid}-${Date.now()}`;
const dbUrl = `file:${dir}/t.db`;
const schema = path.join(dir, "prisma", "schema.prisma");
const migrations = path.join(dir, "prisma", "migrations");

function deploy() {
  execFileSync("npx", ["prisma", "migrate", "deploy", "--schema", schema], {
    cwd: process.cwd(),
    env: { ...process.env, DB_PROVIDER: "sqlite", DATABASE_URL: dbUrl },
    stdio: "pipe",
  });
}

// eslint-disable-next-line @typescript-eslint/no-require-imports
const { PrismaClient } = require(".prisma/client-sqlite");
let client: { $executeRawUnsafe(q: string): Promise<number>; $queryRawUnsafe<T>(q: string): Promise<T>; $disconnect(): Promise<void> };

beforeAll(() => {
  const source = path.join(process.cwd(), "prisma", "sqlite");
  mkdirSync(migrations, { recursive: true });
  cpSync(path.join(source, "schema.prisma"), schema);
  for (const name of readdirSync(path.join(source, "migrations"))) {
    if (name === MIGRATION) continue;
    cpSync(path.join(source, "migrations", name), path.join(migrations, name), { recursive: true });
  }
  deploy();
  client = new PrismaClient({ datasourceUrl: dbUrl });
}, 60_000);

afterAll(async () => {
  await client?.$disconnect();
  rmSync(dir, { recursive: true, force: true });
});

describe(`migration ${MIGRATION}`, () => {
  it("adds the columns and leaves every existing document live, owned or not", async () => {
    const owners: Record<string, string> = {
      Firearm: `INSERT INTO "Firearm" (id, name, manufacturer, model, caliber, serialNumber, type, acquisitionDate, updatedAt)
                VALUES ('f1', 'Glock', 'Glock', '19', '9mm', 'x', 'PISTOL', 0, 0)`,
      Accessory: `INSERT INTO "Accessory" (id, name, manufacturer, type, updatedAt) VALUES ('a1', 'Optic', 'T', 'OPTIC', 0)`,
      Gear: `INSERT INTO "Gear" (id, name, category, updatedAt) VALUES ('g1', 'Pack', 'BAG', 0)`,
      AmmoStock: `INSERT INTO "AmmoStock" (id, caliber, brand, updatedAt) VALUES ('m1', '9mm', 'Federal', 0)`,
      Supply: `INSERT INTO "Supply" (id, name, category, unit, updatedAt) VALUES ('s1', 'Oil', 'CLEANING', 'bottle', 0)`,
      Kit: `INSERT INTO "Kit" (id, name, category, updatedAt) VALUES ('k1', 'IFAK', 'MEDICAL', 0)`,
    };
    for (const sql of Object.values(owners)) await client.$executeRawUnsafe(sql);
    const docs: Array<[string, string | null, string | null]> = [
      ["orphan-1", null, null],
      ["orphan-2", null, null],
      ["firearm-doc", "firearmId", "f1"],
      ["accessory-doc", "accessoryId", "a1"],
      ["gear-doc", "gearId", "g1"],
      ["ammo-doc", "ammoStockId", "m1"],
      ["supply-doc", "supplyId", "s1"],
      ["kit-doc", "kitId", "k1"],
    ];
    for (const [id, column, owner] of docs) {
      const cols = column ? `, "${column}"` : "";
      const vals = owner ? `, '${owner}'` : "";
      await client.$executeRawUnsafe(
        `INSERT INTO "Document" (id, name, type, fileUrl, updatedAt${cols}) VALUES ('${id}', '${id}', 'RECEIPT', '/api/files/documents/${id}.pdf', 0${vals})`,
      );
    }

    cpSync(path.join(process.cwd(), "prisma", "sqlite", "migrations", MIGRATION), path.join(migrations, MIGRATION), { recursive: true });
    deploy();
    // SQLite reads a double-quoted unknown column as a string, so prove the column is there first.
    const columns = await client.$queryRawUnsafe<Array<{ name: string }>>(`SELECT name FROM pragma_table_info('Document')`);
    expect(columns.map((c) => c.name)).toEqual(expect.arrayContaining(["deletedAt", "deletedFrom"]));

    const rows = await client.$queryRawUnsafe<Array<{ id: string; deletedAt: number | bigint | null; deletedFrom: string | null }>>(
      `SELECT id, "deletedAt", "deletedFrom" FROM "Document" ORDER BY id`,
    );
    expect(rows).toHaveLength(docs.length);
    for (const r of rows) {
      expect(r.deletedAt).toBeNull();
      expect(r.deletedFrom).toBeNull();
    }
  });
});
