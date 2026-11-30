import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, rmSync } from "node:fs";
import path from "node:path";
import { NextRequest } from "next/server";

/**
 * Deleting an item marks its documents deleted, and a deleted document is
 * hidden from every user-facing read, against a THROW-AWAY SQLite database
 * migrated with `prisma migrate deploy` and the real app client (audit and
 * encryption extensions included). The dev database is never touched.
 */
const ctx = vi.hoisted(() => {
  const base = (process.env.TMPDIR || "/tmp").replace(/\/+$/, "");
  const dir = `${base}/bv-doc-item-delete-${process.pid}-${Date.now()}`;
  process.env.DB_PROVIDER = "sqlite";
  process.env.DATABASE_URL = `file:${dir}/t.db?connection_limit=1`;
  process.env.IMAGE_UPLOAD_DIR = `${dir}/uploads`;
  return { dir, file: `${dir}/t.db` };
});

vi.mock("@/lib/server/auth", () => ({
  getCurrentUser: vi.fn(async () => null),
  requireAuth: vi.fn(async () => null),
  requireAdmin: vi.fn(async () => null),
}));
// Outside Next, revalidateTag throws; the route would then 500 after committing.
vi.mock("@/lib/dashboard/revalidate-dashboard", () => ({ revalidateDashboardData: vi.fn() }));

import { prisma } from "@/lib/prisma";
import { documentsRoot, writeEncryptedFile } from "@/lib/files/storage";
import { DELETE as deleteFirearm } from "@/app/api/firearms/[id]/route";
import { DELETE as deleteBuild } from "@/app/api/builds/[id]/route";
import { DELETE as deleteAccessory } from "@/app/api/accessories/[id]/route";
import { DELETE as deleteAmmo } from "@/app/api/ammo/[id]/route";
import { DELETE as deleteGear } from "@/app/api/gear/[id]/route";
import { DELETE as deleteKit } from "@/app/api/kits/[id]/route";
import { DELETE as deleteSupply } from "@/app/api/supplies/[id]/route";
import { GET as listDocuments } from "@/app/api/documents/route";
import { DELETE as deleteDocument, GET as getDocument, PUT as putDocument } from "@/app/api/documents/[id]/route";
import { GET as serveDocumentFile } from "@/app/api/files/documents/[fileName]/route";
import { GET as dataExport } from "@/app/api/exports/data/route";
import { GET as fullArmoryExport } from "@/app/api/exports/full-armory/route";

type Handler = (req: NextRequest, c: { params: Promise<Record<string, string>> }) => Promise<Response>;

function call(handler: unknown, url: string, params: Record<string, string>, init?: { method?: string; body?: unknown }) {
  const req = new NextRequest(`http://localhost${url}`, {
    method: init?.method ?? "GET",
    ...(init?.body !== undefined ? { headers: { "content-type": "application/json" }, body: JSON.stringify(init.body) } : {}),
  });
  return (handler as Handler)(req, { params: Promise.resolve(params) });
}

const remove = (handler: unknown, id: string, body?: unknown) => call(handler, `/api/x/${id}`, { id }, { method: "DELETE", body });

let n = 0;
async function doc(owner: Record<string, string>, name = `Doc ${++n}`) {
  return prisma.document.create({ data: { name, type: "RECEIPT", fileUrl: `/api/files/documents/f${n}-${Date.now()}.pdf`, ...owner } });
}
async function firearm(name = "Glock 19") {
  return prisma.firearm.create({
    data: { name, manufacturer: "Glock", model: "19", caliber: "9mm", serialNumber: `SN-${++n}`, type: "PISTOL", acquisitionDate: new Date("2026-01-01") },
  });
}
async function accessory(name = "Optic") {
  return prisma.accessory.create({ data: { name, manufacturer: "Trijicon", type: "OPTIC" } });
}
async function buildWith(firearmId: string, accessoryId: string) {
  const build = await prisma.build.create({ data: { name: "Carry", firearmId } });
  await prisma.buildSlot.create({ data: { buildId: build.id, slotType: "OPTIC", accessoryId } });
  return build;
}
const row = (id: string) => prisma.document.findUniqueOrThrow({ where: { id } });

beforeAll(() => {
  mkdirSync(ctx.dir, { recursive: true });
  execFileSync("npx", ["prisma", "migrate", "deploy", "--schema", "prisma/sqlite/schema.prisma"], {
    cwd: process.cwd(),
    env: { ...process.env, DB_PROVIDER: "sqlite", DATABASE_URL: `file:${ctx.file}` },
    stdio: "pipe",
  });
}, 60_000);

afterAll(async () => {
  await prisma.$disconnect();
  rmSync(ctx.dir, { recursive: true, force: true });
});

beforeEach(async () => {
  vi.spyOn(console, "error").mockImplementation(() => {});
  await prisma.document.deleteMany();
  await prisma.buildSlot.deleteMany();
  await prisma.build.deleteMany();
  await prisma.kit.deleteMany();
  await prisma.accessory.deleteMany();
  await prisma.firearm.deleteMany();
  await prisma.gear.deleteMany();
  await prisma.ammoStock.deleteMany();
  await prisma.supply.deleteMany();
});

describe("deleting an item marks its documents deleted", () => {
  it("firearm: its documents are marked with its label; other documents are untouched", async () => {
    const f = await firearm("Glock 19");
    const other = await firearm("Other");
    const mine = await doc({ firearmId: f.id });
    const theirs = await doc({ firearmId: other.id });
    const library = await doc({});
    const before = Date.now();

    expect((await remove(deleteFirearm, f.id)).status).toBe(200);

    const marked = await row(mine.id);
    expect(marked.deletedFrom).toBe("Firearm: Glock 19");
    expect(marked.deletedAt!.getTime()).toBeGreaterThanOrEqual(before - 1000);
    expect(marked.firearmId).toBeNull();
    expect((await row(theirs.id)).deletedAt).toBeNull();
    expect((await row(library.id)).deletedAt).toBeNull();
  });

  it("firearm without deleteAccessories: the build's accessory keeps its documents live", async () => {
    const f = await firearm();
    const a = await accessory();
    await buildWith(f.id, a.id);
    const aDoc = await doc({ accessoryId: a.id });

    expect((await remove(deleteFirearm, f.id)).status).toBe(200);
    const kept = await row(aDoc.id);
    expect(kept.deletedAt).toBeNull();
    expect(kept.accessoryId).toBe(a.id);
  });

  it("firearm with deleteAccessories: the deleted accessories' documents are marked too", async () => {
    const f = await firearm("Glock 19");
    const a = await accessory("RMR");
    await buildWith(f.id, a.id);
    const fDoc = await doc({ firearmId: f.id });
    const aDoc = await doc({ accessoryId: a.id });

    expect((await remove(deleteFirearm, f.id, { deleteAccessories: true })).status).toBe(200);
    expect((await row(fDoc.id)).deletedFrom).toBe("Firearm: Glock 19");
    expect((await row(aDoc.id)).deletedFrom).toBe("Accessory: RMR");
    expect((await row(aDoc.id)).deletedAt).not.toBeNull();
  });

  it("build with deleteAccessories: the deleted accessories' documents are marked; the firearm's are not", async () => {
    const f = await firearm();
    const a = await accessory("Light");
    const b = await buildWith(f.id, a.id);
    const fDoc = await doc({ firearmId: f.id });
    const aDoc = await doc({ accessoryId: a.id });

    expect((await remove(deleteBuild, b.id, { deleteAccessories: true })).status).toBe(200);
    expect((await row(aDoc.id)).deletedFrom).toBe("Accessory: Light");
    expect((await row(fDoc.id)).deletedAt).toBeNull();
  });

  it("build without deleteAccessories marks nothing", async () => {
    const f = await firearm();
    const a = await accessory();
    const b = await buildWith(f.id, a.id);
    const aDoc = await doc({ accessoryId: a.id });

    expect((await remove(deleteBuild, b.id)).status).toBe(200);
    expect((await row(aDoc.id)).deletedAt).toBeNull();
  });

  it.each([
    ["accessory", deleteAccessory, async () => (await accessory("Suppressor")).id, "accessoryId", "Accessory: Suppressor"],
    [
      "ammo",
      deleteAmmo,
      async () => (await prisma.ammoStock.create({ data: { caliber: "9mm", brand: "Federal" } })).id,
      "ammoStockId",
      "Ammunition: 9mm Federal",
    ],
    ["gear", deleteGear, async () => (await prisma.gear.create({ data: { name: "Plate carrier", category: "ARMOR" } })).id, "gearId", "Gear: Plate carrier"],
    ["kit", deleteKit, async () => (await prisma.kit.create({ data: { name: "IFAK", category: "MEDICAL" } })).id, "kitId", "Kit: IFAK"],
    [
      "supply",
      deleteSupply,
      async () => (await prisma.supply.create({ data: { name: "Gun oil", category: "CLEANING", unit: "bottle" } })).id,
      "supplyId",
      "Supply: Gun oil",
    ],
  ] as const)("%s: its documents are marked with its label; another item's are not", async (_kind, handler, make, column, label) => {
    const id = await make();
    const otherId = await make();
    const mine = await doc({ [column]: id });
    const theirs = await doc({ [column]: otherId });

    expect((await remove(handler, id)).status).toBe(200);
    const marked = await row(mine.id);
    expect(marked.deletedFrom).toBe(label);
    expect(marked.deletedAt).not.toBeNull();
    expect(marked[column]).toBeNull();
    expect((await row(theirs.id)).deletedAt).toBeNull();
  });

  it("the audit log records the marking as an update of the document", async () => {
    const f = await firearm("Glock 19");
    const mine = await doc({ firearmId: f.id }, "Bill of sale");
    expect((await remove(deleteFirearm, f.id)).status).toBe(200);

    const updates = await prisma.auditEvent.findMany({ where: { entityType: "Document", entityId: mine.id, action: "UPDATE" } });
    expect(updates).toHaveLength(1);
    expect(updates[0].changes).toContain("deletedFrom");
    expect(updates[0].changes).toContain("Firearm: Glock 19");
  });
});

describe("a deleted document is hidden from every user-facing read", () => {
  async function seed() {
    const g = await prisma.gear.create({ data: { name: "Pack", category: "BAG" } });
    const live = await doc({ gearId: g.id }, "LIVE-RECEIPT-NAME");
    const dead = await prisma.document.update({
      where: { id: (await doc({}, "DEAD-RECEIPT-NAME")).id },
      data: { deletedAt: new Date(), deletedFrom: "Firearm: Gone" },
    });
    for (const d of [live, dead]) {
      mkdirSync(documentsRoot(), { recursive: true });
      await writeEncryptedFile(path.join(documentsRoot(), path.basename(d.fileUrl)), Buffer.from("%PDF-1.4 body"));
    }
    return { live, dead };
  }

  it("the document list", async () => {
    const { live, dead } = await seed();
    const body = await (await call(listDocuments, "/api/documents", {})).json();
    const ids = body.map((d: { id: string }) => d.id);
    expect(ids).toContain(live.id);
    expect(ids).not.toContain(dead.id);
  });

  it("by id: GET, PUT and DELETE answer 404 and leave the row and its file", async () => {
    const { dead } = await seed();
    expect((await call(getDocument, `/api/documents/${dead.id}`, { id: dead.id })).status).toBe(404);
    expect((await call(putDocument, `/api/documents/${dead.id}`, { id: dead.id }, { method: "PUT", body: { name: "x" } })).status).toBe(404);
    expect((await call(deleteDocument, `/api/documents/${dead.id}`, { id: dead.id }, { method: "DELETE" })).status).toBe(404);
    expect((await row(dead.id)).name).toBe("DEAD-RECEIPT-NAME");
    expect(existsSync(path.join(documentsRoot(), path.basename(dead.fileUrl)))).toBe(true);
  });

  it("the file route serves a live document's file and 404s a deleted one's", async () => {
    const { live, dead } = await seed();
    const ok = await call(serveDocumentFile, live.fileUrl, { fileName: path.basename(live.fileUrl) });
    expect(ok.status).toBe(200);
    expect(Buffer.from(await ok.arrayBuffer()).toString()).toBe("%PDF-1.4 body");
    const gone = await call(serveDocumentFile, dead.fileUrl, { fileName: path.basename(dead.fileUrl) });
    expect(gone.status).toBe(404);
  });

  it("the data export", async () => {
    await seed();
    const text = await (await call(dataExport, "/api/exports/data?format=csv", {})).text();
    expect(text).toContain("LIVE-RECEIPT-NAME");
    expect(text).not.toContain("DEAD-RECEIPT-NAME");
  });

  it("the full-armory export", async () => {
    await seed();
    const res = await call(fullArmoryExport, "/api/exports/full-armory?format=csv", {});
    expect(res.status).toBe(200);
    const text = await res.text();
    expect(text).toContain("LIVE-RECEIPT-NAME");
    expect(text).not.toContain("DEAD-RECEIPT-NAME");
  });
});
