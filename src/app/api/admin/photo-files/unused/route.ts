import { NextResponse } from "next/server";
import { requireAdmin } from "@/lib/server/auth";
import { recordEventBestEffort } from "@/lib/audit/events";
import { BackupOrRestoreBusyError, whileNoBackupOrRestore } from "@/lib/backup/busy-guard";
import { describeError } from "@/lib/photos/errors";
import { checkUnusedPhotoFiles, removeUnusedPhotoFiles } from "@/lib/photos/store";

export const dynamic = "force-dynamic";

/** How many photo files no Photo row points to, and their size: `{ count, bytes }`. */
export async function GET() {
  const auth = await requireAdmin();
  if (auth) return auth;
  try {
    return NextResponse.json(await checkUnusedPhotoFiles(), { headers: { "Cache-Control": "no-store" } });
  } catch (e) {
    console.error("GET /api/admin/photo-files/unused error:", describeError(e));
    return NextResponse.json({ error: "Could not check the photo files." }, { status: 500 });
  }
}

/**
 * Deletes the photo files no Photo row points to: `{ removed, bytes, failed }`.
 * Takes no body. The files are found again here, at the moment of removal,
 * never from a list the client sends. 409 while a full backup or restore runs.
 */
export async function POST() {
  const auth = await requireAdmin();
  if (auth) return auth;
  let result;
  try {
    result = await whileNoBackupOrRestore(() => removeUnusedPhotoFiles());
  } catch (e) {
    if (e instanceof BackupOrRestoreBusyError) return NextResponse.json({ error: e.message }, { status: 409 });
    console.error("POST /api/admin/photo-files/unused error:", describeError(e));
    return NextResponse.json({ error: "Could not remove the photo files. Nothing was removed." }, { status: 500 });
  }
  await recordEventBestEffort(null, {
    action: "UNUSED_PHOTO_FILES_REMOVED",
    entityLabel: "Unused photo files",
    changes: result,
  });
  return NextResponse.json(result);
}
