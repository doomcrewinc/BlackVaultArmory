import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const job = vi.hoisted(() => ({ state: "idle" as string }));
vi.mock("./full-job", () => ({ getFullBackupStatus: () => ({ state: job.state }) }));

import { BackupOrRestoreBusyError, whileNoBackupOrRestore } from "./busy-guard";
import { acquireFullBackupLock, FULL_BACKUP_LOCK_NAME } from "./full-lock";
import { dbStepMarkerName } from "./restore-marker";

let scratch: string;
let backups: string;
let uploads: string;
let env: NodeJS.ProcessEnv;

beforeEach(() => {
  job.state = "idle";
  scratch = mkdtempSync(path.join(tmpdir(), "bv-busy-guard-"));
  backups = path.join(scratch, "backups");
  uploads = path.join(scratch, "uploads");
  mkdirSync(backups);
  mkdirSync(uploads);
  env = { ...process.env, IMAGE_UPLOAD_DIR: uploads };
});
afterEach(() => rmSync(scratch, { recursive: true, force: true }));

describe("whileNoBackupOrRestore", () => {
  it("runs fn while holding the full-backup lock, then releases it", async () => {
    const fn = vi.fn(async () => {
      expect(existsSync(path.join(backups, FULL_BACKUP_LOCK_NAME))).toBe(true);
      await expect(acquireFullBackupLock(backups)).rejects.toThrow(/already running/);
      return 7;
    });
    expect(await whileNoBackupOrRestore(fn, { dir: backups, env })).toBe(7);
    expect(fn).toHaveBeenCalledOnce();
    expect(existsSync(path.join(backups, FULL_BACKUP_LOCK_NAME))).toBe(false);
  });

  it("releases the lock when fn throws", async () => {
    await expect(whileNoBackupOrRestore(async () => { throw new Error("boom"); }, { dir: backups, env })).rejects.toThrow("boom");
    expect(existsSync(path.join(backups, FULL_BACKUP_LOCK_NAME))).toBe(false);
  });

  it("refuses while another backup or restore holds the lock", async () => {
    const lock = await acquireFullBackupLock(backups);
    const fn = vi.fn(async () => 1);
    try {
      await expect(whileNoBackupOrRestore(fn, { dir: backups, env })).rejects.toBeInstanceOf(BackupOrRestoreBusyError);
    } finally {
      await lock.release();
    }
    expect(fn).not.toHaveBeenCalled();
  });

  it("refuses while this process's Settings backup job is running", async () => {
    job.state = "running";
    const fn = vi.fn(async () => 1);
    await expect(whileNoBackupOrRestore(fn, { dir: backups, env })).rejects.toBeInstanceOf(BackupOrRestoreBusyError);
    expect(fn).not.toHaveBeenCalled();
  });

  it("refuses while a restore marker is in the uploads folder", async () => {
    mkdirSync(path.join(uploads, dbStepMarkerName("20261129-120000")));
    const fn = vi.fn(async () => 1);
    await expect(whileNoBackupOrRestore(fn, { dir: backups, env })).rejects.toBeInstanceOf(BackupOrRestoreBusyError);
    expect(fn).not.toHaveBeenCalled();
  });

  it("runs fn when the backup folder does not exist (no backup can run there)", async () => {
    const fn = vi.fn(async () => 1);
    expect(await whileNoBackupOrRestore(fn, { dir: path.join(scratch, "missing"), env })).toBe(1);
  });
});
