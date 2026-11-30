import { promises as fsp } from "node:fs";
import { uploadsRoot } from "@/lib/files/storage";
import { getFullBackupStatus } from "./full-job";
import {
  acquireFullBackupLock,
  DEFAULT_FULL_BACKUP_DIR,
  FullBackupAlreadyRunningError,
  fullBackupLockStatus,
  type FullBackupLock,
} from "./full-lock";
import { markerStamp } from "./restore-marker";

/** A full backup or a full restore is running, or a restore did not finish. The route answers 409. */
export class BackupOrRestoreBusyError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "BackupOrRestoreBusyError";
  }
}

const BUSY_MESSAGE = "A full backup or restore is running. Try again when it has finished.";

async function hasRestoreMarker(root: string): Promise<boolean> {
  let names: string[];
  try {
    names = await fsp.readdir(root);
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return false;
    throw e;
  }
  return names.some((name) => markerStamp(name) !== null);
}

/**
 * Runs `fn` only while no full backup or full restore runs, and holds the
 * full-backup lock while it does, so neither can start until `fn` is done.
 *
 * Throws BackupOrRestoreBusyError, without calling `fn`, when:
 * - this process's Settings backup job is running;
 * - a restore marker is in the uploads folder (the rule of ./restore-marker.ts);
 * - another backup or restore holds the lock.
 *
 * When the lock cannot be taken for another reason (the backup folder is
 * missing or not writable, so no backup can run there), the lock is only
 * looked at (`fullBackupLockStatus`) and `fn` runs without holding it. An
 * error reading the lock rejects.
 */
export async function whileNoBackupOrRestore<T>(
  fn: () => Promise<T>,
  opts: { dir?: string; env?: NodeJS.ProcessEnv } = {},
): Promise<T> {
  const dir = opts.dir ?? DEFAULT_FULL_BACKUP_DIR;
  if (getFullBackupStatus().state === "running") throw new BackupOrRestoreBusyError(BUSY_MESSAGE);
  if (await hasRestoreMarker(uploadsRoot(opts.env))) {
    throw new BackupOrRestoreBusyError("A restore did not finish cleanly. Finish or undo it before removing files.");
  }

  let lock: FullBackupLock | null = null;
  try {
    lock = await acquireFullBackupLock(dir);
  } catch (e) {
    if (e instanceof FullBackupAlreadyRunningError) throw new BackupOrRestoreBusyError(BUSY_MESSAGE);
    if ((await fullBackupLockStatus(dir)).held) throw new BackupOrRestoreBusyError(BUSY_MESSAGE);
  }
  try {
    return await fn();
  } finally {
    await lock?.release();
  }
}
