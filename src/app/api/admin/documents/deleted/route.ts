export const dynamic = "force-dynamic";

import { NextResponse } from "next/server";
import { prisma } from "@/lib/prisma";
import { requireAdmin } from "@/lib/server/auth";
import { daysLeft, purgeDueAt } from "@/lib/documents/soft-delete";

/**
 * The documents whose item was deleted and that the purge has not removed
 * yet, newest deletion first. Admins only: this and the routes under it are
 * the only readers of deleted documents.
 */
export async function GET() {
  const denied = await requireAdmin();
  if (denied) return denied;

  try {
    const rows = await prisma.document.findMany({
      where: { deletedAt: { not: null } },
      select: { id: true, name: true, type: true, mimeType: true, fileSize: true, deletedAt: true, deletedFrom: true },
      orderBy: [{ deletedAt: "desc" }, { id: "asc" }],
    });
    const now = new Date();
    const documents = rows.map((r) => {
      const deletedAt = r.deletedAt as Date;
      return {
        ...r,
        deletedAt: deletedAt.toISOString(),
        purgeAt: purgeDueAt(deletedAt).toISOString(),
        daysLeft: daysLeft(deletedAt, now),
      };
    });
    return NextResponse.json({ documents });
  } catch (error) {
    console.error("GET /api/admin/documents/deleted error:", error);
    return NextResponse.json({ error: "Failed to load deleted documents" }, { status: 500 });
  }
}
