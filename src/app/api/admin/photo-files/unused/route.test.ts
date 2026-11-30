import { beforeEach, describe, expect, it, vi } from "vitest";
import { NextResponse } from "next/server";

const mocks = vi.hoisted(() => ({
  requireAdmin: vi.fn(),
  check: vi.fn(),
  remove: vi.fn(),
  guard: vi.fn(),
  record: vi.fn(),
}));

vi.mock("@/lib/server/auth", () => ({ requireAdmin: mocks.requireAdmin }));
vi.mock("@/lib/photos/store", () => ({
  checkUnusedPhotoFiles: mocks.check,
  removeUnusedPhotoFiles: mocks.remove,
}));
vi.mock("@/lib/backup/busy-guard", async () => {
  class BackupOrRestoreBusyError extends Error {}
  return { BackupOrRestoreBusyError, whileNoBackupOrRestore: mocks.guard };
});
vi.mock("@/lib/audit/events", () => ({ recordEventBestEffort: mocks.record }));

import { GET, POST } from "./route";
import { BackupOrRestoreBusyError } from "@/lib/backup/busy-guard";

const signedOut = () => NextResponse.json({ error: "Authentication required" }, { status: 401 });
const notAdmin = () => NextResponse.json({ error: "Admins only" }, { status: 403 });

beforeEach(() => {
  vi.clearAllMocks();
  mocks.requireAdmin.mockResolvedValue(null);
  mocks.check.mockResolvedValue({ count: 3, bytes: 380 });
  mocks.remove.mockResolvedValue({ removed: 3, bytes: 380, failed: 0 });
  mocks.guard.mockImplementation(async (fn: () => Promise<unknown>) => fn());
});

describe("GET /api/admin/photo-files/unused", () => {
  it("returns the count and size for an admin", async () => {
    const res = await GET();
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ count: 3, bytes: 380 });
  });

  it.each([
    ["signed out", signedOut, 401],
    ["not an admin", notAdmin, 403],
  ])("is refused when %s", async (_label, deny, status) => {
    mocks.requireAdmin.mockResolvedValue(deny());
    const res = await GET();
    expect(res.status).toBe(status);
    expect(mocks.check).not.toHaveBeenCalled();
  });

  it("answers 500 when the check fails", async () => {
    mocks.check.mockRejectedValue(new Error("database is locked"));
    const res = await GET();
    expect(res.status).toBe(500);
    expect(JSON.stringify(await res.json())).not.toContain("database is locked");
  });
});

describe("POST /api/admin/photo-files/unused", () => {
  it("removes inside the backup/restore guard, finding the files itself, and records the event with the counts", async () => {
    const res = await POST();
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ removed: 3, bytes: 380, failed: 0 });
    expect(mocks.guard).toHaveBeenCalledOnce();
    expect(mocks.remove).toHaveBeenCalledOnce();
    expect(mocks.remove).toHaveBeenCalledWith();
    expect(mocks.check).not.toHaveBeenCalled();
    expect(mocks.record).toHaveBeenCalledWith(null, {
      action: "UNUSED_PHOTO_FILES_REMOVED",
      entityLabel: "Unused photo files",
      changes: { removed: 3, bytes: 380, failed: 0 },
    });
  });

  it("takes no list from the client: the handler reads no request at all", () => {
    expect(POST.length).toBe(0);
  });

  it.each([
    ["signed out", signedOut, 401],
    ["not an admin", notAdmin, 403],
  ])("is refused when %s, and nothing is removed or recorded", async (_label, deny, status) => {
    mocks.requireAdmin.mockResolvedValue(deny());
    const res = await POST();
    expect(res.status).toBe(status);
    expect(mocks.guard).not.toHaveBeenCalled();
    expect(mocks.remove).not.toHaveBeenCalled();
    expect(mocks.record).not.toHaveBeenCalled();
  });

  it("answers 409 while a full backup or restore runs, and removes nothing", async () => {
    mocks.guard.mockRejectedValue(new BackupOrRestoreBusyError("A full backup or restore is running. Try again when it has finished."));
    const res = await POST();
    expect(res.status).toBe(409);
    expect((await res.json()).error).toMatch(/backup or restore is running/);
    expect(mocks.remove).not.toHaveBeenCalled();
    expect(mocks.record).not.toHaveBeenCalled();
  });

  it("answers 500 and records nothing when the scan fails", async () => {
    mocks.remove.mockRejectedValue(new Error("database is locked"));
    const res = await POST();
    expect(res.status).toBe(500);
    expect(JSON.stringify(await res.json())).not.toContain("database is locked");
    expect(mocks.record).not.toHaveBeenCalled();
  });
});
