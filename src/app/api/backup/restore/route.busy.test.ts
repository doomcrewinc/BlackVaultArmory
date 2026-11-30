/**
 * The JSON restore runs inside `whileNoBackupOrRestore`: while a full backup,
 * a full restore, the document purge or the unused-photo removal holds the
 * full-backup lock, it is refused with 409 and replaces nothing; otherwise the
 * replace runs inside the guard, so none of those can start beside it.
 */
import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  restoreBackupRecords: vi.fn(),
  whileNoBackupOrRestore: vi.fn(),
  recordEventBestEffort: vi.fn(),
  insideGuard: false,
}));

vi.mock("@/lib/server/auth", () => ({ requireAdmin: async () => null }));
vi.mock("@/lib/audit/events", () => ({ recordEventBestEffort: mocks.recordEventBestEffort }));
vi.mock("@/lib/backup/restore-core", () => ({ restoreBackupRecords: mocks.restoreBackupRecords }));
vi.mock("@/lib/backup/busy-guard", async (importOriginal) => {
  const real = await importOriginal<typeof import("@/lib/backup/busy-guard")>();
  return { ...real, whileNoBackupOrRestore: mocks.whileNoBackupOrRestore };
});

import { BackupOrRestoreBusyError } from "@/lib/backup/busy-guard";
import { POST } from "./route";

function restoreRequest(): Request {
  return new Request("http://localhost/api/backup/restore", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ version: "1.1", firearms: [] }),
  });
}

describe("POST /api/backup/restore and the backup/restore guard", () => {
  beforeEach(() => {
    mocks.insideGuard = false;
    mocks.restoreBackupRecords.mockReset().mockImplementation(async () => ({
      ok: true,
      counts: { firearms: 0, ranInsideGuard: mocks.insideGuard },
    }));
    mocks.whileNoBackupOrRestore.mockReset().mockImplementation(async (fn: () => Promise<unknown>) => {
      mocks.insideGuard = true;
      try {
        return await fn();
      } finally {
        mocks.insideGuard = false;
      }
    });
    mocks.recordEventBestEffort.mockReset();
  });

  it("replaces the rows inside the guard", async () => {
    const res = await POST(restoreRequest() as never);
    expect(res.status).toBe(200);
    expect(mocks.whileNoBackupOrRestore).toHaveBeenCalledTimes(1);
    expect((await res.json()).counts.ranInsideGuard).toBe(true);
  });

  it("answers 409 while a backup or restore is running, replaces nothing and records no RESTORE", async () => {
    mocks.whileNoBackupOrRestore.mockRejectedValue(
      new BackupOrRestoreBusyError("A full backup or restore is running. Try again when it has finished."),
    );
    const res = await POST(restoreRequest() as never);
    expect(res.status).toBe(409);
    expect((await res.json()).error).toBe("A full backup or restore is running. Try again when it has finished.");
    expect(mocks.restoreBackupRecords).not.toHaveBeenCalled();
    expect(mocks.recordEventBestEffort).not.toHaveBeenCalled();
  });
});
