import { prisma } from "@/lib/prisma";
import { withoutRowAudit, SYSTEM_ACTOR } from "@/lib/audit/context";
import { recordEvent } from "@/lib/audit/events";
import { writeAuditEvent } from "@/lib/audit/record";
import { BackupOrRestoreBusyError, whileNoBackupOrRestore } from "@/lib/backup/busy-guard";
import { removeStoredFile } from "@/lib/files/storage";
import { describeError } from "@/lib/photos/errors";
import { resolveDocumentStoragePath } from "@/lib/upload-security";
import { DOCUMENT_RETENTION_DAYS } from "./soft-delete";

const DAY_MS = 24 * 60 * 60 * 1000;

/** How often the purge runs while the server is up (it also runs once at start). */
export const PURGE_INTERVAL_MS = DAY_MS;

export interface PurgeOptions {
  /** The full-backup folder whose lock says a full backup or restore is running. */
  backupDir?: string;
  /** Where the uploads root (and so a full restore's marker) is read from. */
  env?: NodeJS.ProcessEnv;
  log?: (line: string) => void;
}

export type PurgeResult =
  | { skipped: string }
  | { skipped: null; documents: number; files: number; fileFailures: number };

/**
 * Removes the files of documents whose rows are gone, unless another document
 * still points at the same file. Never throws: a failure is logged and
 * counted.
 */
async function removeDocumentFiles(
  rows: Array<{ id: string; fileUrl: string }>,
  log: (line: string) => void,
): Promise<{ files: number; fileFailures: number }> {
  let files = 0;
  let fileFailures = 0;
  if (rows.length === 0) return { files, fileFailures };
  let stillUsed: Set<string>;
  try {
    const remaining = await prisma.document.findMany({
      where: { fileUrl: { in: rows.map((r) => r.fileUrl) } },
      select: { fileUrl: true },
    });
    stillUsed = new Set(remaining.map((r) => r.fileUrl));
  } catch (e) {
    log(`[documents] could not check whether purged files are still in use; left them in place (${describeError(e)})`);
    return { files, fileFailures: rows.length };
  }
  for (const row of rows) {
    if (stillUsed.has(row.fileUrl)) continue;
    const filePath = resolveDocumentStoragePath(row.fileUrl);
    if (!filePath) {
      fileFailures++;
      log(`[documents] purged document ${row.id} has an unusable file link; its file was not removed`);
      continue;
    }
    try {
      await removeStoredFile(filePath);
      files++;
    } catch (e) {
      fileFailures++;
      log(`[documents] could not remove the file of purged document ${row.id}; it was left behind (${describeError(e)})`);
    }
  }
  return { files, fileFailures };
}

/**
 * Hard-deletes every document marked deleted more than
 * DOCUMENT_RETENTION_DAYS before `now`, then their files. Skipped while a full
 * backup or full restore runs, or while a full restore's marker says one did
 * not finish (src/lib/backup/busy-guard.ts, which also holds the full-backup
 * lock for the whole run). A run that purged something records one DOCUMENTS_PURGED audit
 * event (counts only). Throws only when the database step fails.
 */
export async function purgeExpiredDocuments(now: Date, opts: PurgeOptions = {}): Promise<PurgeResult> {
  const log = opts.log ?? ((line: string) => console.log(line));
  try {
    return await whileNoBackupOrRestore(() => purgeNow(now, log), { dir: opts.backupDir, env: opts.env });
  } catch (e) {
    if (!(e instanceof BackupOrRestoreBusyError)) throw e;
    log(`[documents] purge skipped: ${e.message}`);
    return { skipped: e.message };
  }
}

/** The purge itself, run while no full backup or restore can start. */
async function purgeNow(now: Date, log: (line: string) => void): Promise<PurgeResult> {
  const cutoff = new Date(now.getTime() - DOCUMENT_RETENTION_DAYS * DAY_MS);
  const purged = await withoutRowAudit(() =>
    prisma.$transaction(async (tx) => {
      const rows = await tx.document.findMany({
        where: { deletedAt: { not: null, lte: cutoff } },
        select: { id: true, fileUrl: true },
      });
      if (rows.length > 0) await tx.document.deleteMany({ where: { id: { in: rows.map((r) => r.id) } } });
      return rows;
    }),
  );

  const { files, fileFailures } = await removeDocumentFiles(purged, log);
  log(
    `[documents] purge: removed ${purged.length} deleted ${purged.length === 1 ? "document" : "documents"} older than ` +
      `${DOCUMENT_RETENTION_DAYS} days (${files} ${files === 1 ? "file" : "files"} removed` +
      `${fileFailures ? `, ${fileFailures} could not be removed` : ""})`,
  );
  if (purged.length > 0) {
    try {
      await writeAuditEvent(prisma, {
        action: "DOCUMENTS_PURGED",
        actor: SYSTEM_ACTOR,
        changes: { documents: purged.length, files, fileFailures, retentionDays: DOCUMENT_RETENTION_DAYS },
      });
    } catch (e) {
      log(`[audit] failed to record DOCUMENTS_PURGED (the purge itself succeeded): ${describeError(e)}`);
    }
  }
  return { skipped: null, documents: purged.length, files, fileFailures };
}

/**
 * An admin's "Delete now" on a deleted document: removes the row with a
 * DOCUMENT_PURGED audit event in one transaction, then the file. False when
 * no deleted document has this id (a live document is never removed here).
 */
export async function deleteDeletedDocumentNow(
  id: string,
  actor: { actorId: string; actorName: string },
  log: (line: string) => void = (line) => console.error(line),
): Promise<boolean> {
  const row = await withoutRowAudit(() =>
    prisma.$transaction(async (tx) => {
      const doc = await tx.document.findFirst({
        where: { id, deletedAt: { not: null } },
        select: { id: true, name: true, fileUrl: true, deletedFrom: true },
      });
      if (!doc) return null;
      await tx.document.delete({ where: { id } });
      await recordEvent(tx, {
        action: "DOCUMENT_PURGED",
        entityType: "Document",
        entityId: doc.id,
        entityLabel: doc.name,
        changes: { deletedFrom: doc.deletedFrom },
        actorOverride: actor,
      });
      return doc;
    }),
  );
  if (!row) return false;
  await removeDocumentFiles([row], log);
  return true;
}

export interface PurgeSchedule {
  /** The run made at start; resolves when it has finished (it never rejects). */
  firstRun: Promise<void>;
  stop(): void;
}

const SCHEDULE_KEY = "__blackvaultDocumentPurgeSchedule";
const globalForSchedule = globalThis as unknown as Record<string, PurgeSchedule | undefined>;

/**
 * Runs `purge` now and then every PURGE_INTERVAL_MS. The timer is `unref`'d so
 * it never keeps the process alive, and a failed run is logged, never thrown.
 * One schedule per process: a second call returns the first.
 */
export function startDocumentPurgeSchedule(
  deps: { clock?: () => Date; purge?: (now: Date) => Promise<unknown> } = {},
): PurgeSchedule {
  const existing = globalForSchedule[SCHEDULE_KEY];
  if (existing) return existing;
  const clock = deps.clock ?? (() => new Date());
  const purge = deps.purge ?? ((now: Date) => purgeExpiredDocuments(now));
  const runOnce = async (): Promise<void> => {
    try {
      await purge(clock());
    } catch (e) {
      console.error(`[documents] purge failed; it will be tried again in a day: ${describeError(e)}`);
    }
  };
  const timer = setInterval(() => void runOnce(), PURGE_INTERVAL_MS);
  timer.unref?.();
  const schedule: PurgeSchedule = {
    firstRun: runOnce(),
    stop: () => {
      clearInterval(timer);
      if (globalForSchedule[SCHEDULE_KEY] === schedule) globalForSchedule[SCHEDULE_KEY] = undefined;
    },
  };
  globalForSchedule[SCHEDULE_KEY] = schedule;
  return schedule;
}
