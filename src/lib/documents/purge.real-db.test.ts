import { afterAll, beforeAll, beforeEach, describe, expect, it, vi } from "vitest";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, rmSync } from "node:fs";
import { promises as fsp } from "node:fs";
import path from "node:path";
import { NextRequest } from "next/server";

/**
 * The 30-day purge, "Delete now" and the admin routes for deleted documents,
 * against a THROW-AWAY SQLite database and uploads folder in a temp
 * directory. The dev database is never touched.
 */
const ctx = vi.hoisted(() => {
  const base = (process.env.TMPDIR || "/tmp").replace(/\/+$/, "");
  const dir = `${base}/bv-doc-purge-${process.pid}-${Date.now()}`;
  process.env.DB_PROVIDER = "sqlite";
  process.env.DATABASE_URL = `file:${dir}/t.db?connection_limit=1`;
  process.env.IMAGE_UPLOAD_DIR = `${dir}/uploads`;
  return { dir, file: `${dir}/t.db`, backups: `${dir}/backups`, uploads: `${dir}/uploads` };
});

const job = vi.hoisted(() => ({ state: "idle" as string }));
vi.mock("@/lib/backup/full-job", () => ({ getFullBackupStatus: () => ({ state: job.state }) }));

const auth = vi.hoisted(() => ({
  user: null as { id: string; username: string; displayName: string; role: "ADMIN" | "USER"; sessionId: string } | null,
}));
vi.mock("@/lib/server/auth", async () => {
  const { NextResponse } = await import("next/server");
  return {
    getCurrentUser: vi.fn(async () => auth.user),
    requireAuth: vi.fn(async () => (auth.user ? null : NextResponse.json({ error: "Authentication required" }, { status: 401 }))),
    requireAdmin: vi.fn(async () => {
      if (!auth.user) return NextResponse.json({ error: "Authentication required" }, { status: 401 });
      if (auth.user.role !== "ADMIN") return NextResponse.json({ error: "Admins only" }, { status: 403 });
      return null;
    }),
  };
});

import { prisma } from "@/lib/prisma";
import { documentsRoot, writeEncryptedFile } from "@/lib/files/storage";
import { acquireFullBackupLock } from "@/lib/backup/full-lock";
import { dbStepMarkerName } from "@/lib/backup/restore-marker";
import { DOCUMENT_RETENTION_DAYS } from "./soft-delete";
import { purgeExpiredDocuments } from "./purge";
import { GET as listDeleted } from "@/app/api/admin/documents/deleted/route";
import { DELETE as deleteNow } from "@/app/api/admin/documents/deleted/[id]/route";
import { GET as downloadDeleted } from "@/app/api/admin/documents/deleted/[id]/file/route";

const DAY = 24 * 60 * 60 * 1000;
const NOW = new Date("2026-11-29T12:00:00Z");
const ADMIN = { id: "admin-1", username: "ann", displayName: "Ann", role: "ADMIN" as const, sessionId: "s1" };
const PLAIN = { id: "user-1", username: "bob", displayName: "Bob", role: "USER" as const, sessionId: "s2" };

let n = 0;
async function deletedDoc(daysAgo: number | null, name = `Doc ${++n}`) {
  const fileName = `f${++n}-${Date.now()}.pdf`;
  await writeEncryptedFile(path.join(documentsRoot(), fileName), Buffer.from(`%PDF-1.4 ${name}`));
  return prisma.document.create({
    data: {
      name,
      type: "RECEIPT",
      fileUrl: `/api/files/documents/${fileName}`,
      ...(daysAgo === null ? {} : { deletedAt: new Date(NOW.getTime() - daysAgo * DAY), deletedFrom: "Firearm: Glock 19" }),
    },
  });
}
const fileOf = (d: { fileUrl: string }) => path.join(documentsRoot(), path.basename(d.fileUrl));
const purge = (log: (l: string) => void = () => {}) => purgeExpiredDocuments(NOW, { backupDir: ctx.backups, log });

function call(handler: unknown, params: Record<string, string>, method = "GET") {
  const req = new NextRequest("http://localhost/api/admin/documents/deleted", { method });
  return (handler as (r: NextRequest, c: { params: Promise<Record<string, string>> }) => Promise<Response>)(req, {
    params: Promise.resolve(params),
  });
}

beforeAll(async () => {
  mkdirSync(ctx.dir, { recursive: true });
  execFileSync("npx", ["prisma", "migrate", "deploy", "--schema", "prisma/sqlite/schema.prisma"], {
    cwd: process.cwd(),
    env: { ...process.env, DB_PROVIDER: "sqlite", DATABASE_URL: `file:${ctx.file}` },
    stdio: "pipe",
  });
  // The audit event's actorId references the user.
  await prisma.user.create({ data: { id: ADMIN.id, username: ADMIN.username, displayName: ADMIN.displayName, passwordHash: "x", role: "ADMIN" } });
}, 60_000);

afterAll(async () => {
  await prisma.$disconnect();
  rmSync(ctx.dir, { recursive: true, force: true });
});

beforeEach(async () => {
  job.state = "idle";
  auth.user = ADMIN;
  vi.restoreAllMocks();
  vi.spyOn(console, "error").mockImplementation(() => {});
  await prisma.document.deleteMany();
  await prisma.$executeRawUnsafe(`DELETE FROM "AuditEvent"`);
  rmSync(ctx.uploads, { recursive: true, force: true });
  rmSync(ctx.backups, { recursive: true, force: true });
  mkdirSync(documentsRoot(), { recursive: true });
  mkdirSync(ctx.backups, { recursive: true });
});

const purgedEvents = () => prisma.auditEvent.findMany({ where: { action: "DOCUMENTS_PURGED" } });

describe("purgeExpiredDocuments", () => {
  it("removes documents deleted more than 30 days ago with their files; keeps younger and live ones", async () => {
    const old = await deletedDoc(DOCUMENT_RETENTION_DAYS + 1);
    const young = await deletedDoc(DOCUMENT_RETENTION_DAYS - 1);
    const live = await deletedDoc(null);

    const result = await purge();

    expect(result).toEqual({ skipped: null, documents: 1, files: 1, fileFailures: 0 });
    expect(await prisma.document.findUnique({ where: { id: old.id } })).toBeNull();
    expect(existsSync(fileOf(old))).toBe(false);
    expect(await prisma.document.findUnique({ where: { id: young.id } })).not.toBeNull();
    expect(existsSync(fileOf(young))).toBe(true);
    expect(await prisma.document.findUnique({ where: { id: live.id } })).not.toBeNull();
    expect(existsSync(fileOf(live))).toBe(true);
  });

  it("records one DOCUMENTS_PURGED event with counts only, as the system", async () => {
    await deletedDoc(40, "SECRET-NAME-1");
    await deletedDoc(31, "SECRET-NAME-2");
    await purge();

    const events = await purgedEvents();
    expect(events).toHaveLength(1);
    expect(events[0].actorName).toBe("system");
    expect(JSON.parse(events[0].changes!)).toEqual({ documents: 2, files: 2, fileFailures: 0, retentionDays: 30 });
    expect(events[0].changes).not.toContain("SECRET-NAME");
    // Row auditing is off for the purge: no per-row DELETE entries.
    expect(await prisma.auditEvent.count({ where: { action: "DELETE", entityType: "Document" } })).toBe(0);
  });

  it("records no event when there was nothing to purge", async () => {
    await deletedDoc(5);
    expect(await purge()).toMatchObject({ skipped: null, documents: 0 });
    expect(await purgedEvents()).toHaveLength(0);
  });

  it("a file that cannot be removed is logged and counted, never thrown", async () => {
    const old = await deletedDoc(40);
    const unlink = vi.spyOn(fsp, "unlink").mockRejectedValue(Object.assign(new Error("busy"), { code: "EBUSY" }));
    const lines: string[] = [];

    const result = await purge((l) => lines.push(l));

    unlink.mockRestore();
    expect(result).toEqual({ skipped: null, documents: 1, files: 0, fileFailures: 1 });
    expect(await prisma.document.findUnique({ where: { id: old.id } })).toBeNull();
    expect(lines.some((l) => l.includes(old.id) && l.includes("left behind"))).toBe(true);
  });

  it.each([
    [
      "a full backup or restore holds the lock",
      async () => {
        const lock = await acquireFullBackupLock(ctx.backups);
        return () => lock.release();
      },
    ],
    [
      "the Settings backup job is running",
      async () => {
        job.state = "running";
        return async () => {};
      },
    ],
    [
      "a full restore did not finish",
      async () => {
        mkdirSync(path.join(ctx.uploads, dbStepMarkerName("20261129-120000")));
        return async () => {};
      },
    ],
  ])("is skipped, removing nothing, while %s", async (_why, makeBusy) => {
    const old = await deletedDoc(40);
    const done = await makeBusy();
    const lines: string[] = [];
    try {
      const result = await purge((l) => lines.push(l));
      expect(result.skipped).toBeTruthy();
    } finally {
      await done();
    }
    expect(await prisma.document.findUnique({ where: { id: old.id } })).not.toBeNull();
    expect(existsSync(fileOf(old))).toBe(true);
    expect(lines.some((l) => l.startsWith("[documents] purge skipped:"))).toBe(true);
    expect(await purgedEvents()).toHaveLength(0);
  });
});

describe("admin routes for deleted documents", () => {
  it("are admin-only", async () => {
    const d = await deletedDoc(3);
    auth.user = PLAIN;
    expect((await call(listDeleted, {})).status).toBe(403);
    expect((await call(downloadDeleted, { id: d.id })).status).toBe(403);
    expect((await call(deleteNow, { id: d.id }, "DELETE")).status).toBe(403);
    auth.user = null;
    expect((await call(listDeleted, {})).status).toBe(401);
    expect(await prisma.document.findUnique({ where: { id: d.id } })).not.toBeNull();
  });

  it("the list holds only deleted documents, newest first, with label, deletion time and days left", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(NOW);
    try {
      const older = await deletedDoc(10, "Older");
      const newer = await deletedDoc(2, "Newer");
      await deletedDoc(null, "Live");
      const body = await (await call(listDeleted, {})).json();
      expect(body.documents.map((d: { name: string }) => d.name)).toEqual(["Newer", "Older"]);
      expect(body.documents[0]).toMatchObject({
        id: newer.id,
        deletedFrom: "Firearm: Glock 19",
        deletedAt: new Date(NOW.getTime() - 2 * DAY).toISOString(),
        daysLeft: 28,
      });
      expect(body.documents[1]).toMatchObject({ id: older.id, daysLeft: 20 });
    } finally {
      vi.useRealTimers();
    }
  });

  it("download streams the decrypted file of a deleted document, and 404s a live one", async () => {
    const d = await deletedDoc(3, "Receipt");
    const live = await deletedDoc(null);
    const res = await call(downloadDeleted, { id: d.id });
    expect(res.status).toBe(200);
    expect(res.headers.get("cache-control")).toBe("private, no-store");
    expect(Buffer.from(await res.arrayBuffer()).toString()).toBe("%PDF-1.4 Receipt");
    expect((await call(downloadDeleted, { id: live.id })).status).toBe(404);
  });

  it("delete now removes the row and the file and records DOCUMENT_PURGED by the admin", async () => {
    const d = await deletedDoc(3, "Bill of sale");
    const res = await call(deleteNow, { id: d.id }, "DELETE");
    expect(res.status).toBe(200);
    expect(await prisma.document.findUnique({ where: { id: d.id } })).toBeNull();
    expect(existsSync(fileOf(d))).toBe(false);
    const events = await prisma.auditEvent.findMany({ where: { action: "DOCUMENT_PURGED" } });
    expect(events).toHaveLength(1);
    expect(events[0]).toMatchObject({ actorId: ADMIN.id, actorName: "Ann (@ann)", entityId: d.id, entityLabel: "Bill of sale" });
    expect(JSON.parse(events[0].changes!)).toEqual({ deletedFrom: "Firearm: Glock 19" });
  });

  it("delete now never removes a live document", async () => {
    const live = await deletedDoc(null);
    expect((await call(deleteNow, { id: live.id }, "DELETE")).status).toBe(404);
    expect(await prisma.document.findUnique({ where: { id: live.id } })).not.toBeNull();
    expect(existsSync(fileOf(live))).toBe(true);
  });
});
