export const dynamic = "force-dynamic";

import { NextResponse, type NextRequest } from "next/server";
import { getCurrentUser, requireAdmin } from "@/lib/server/auth";
import { deleteDeletedDocumentNow } from "@/lib/documents/purge";

/** "Delete now": removes a deleted document and its file before the purge would. Admins only. */
export async function DELETE(_request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const denied = await requireAdmin();
  if (denied) return denied;
  const user = (await getCurrentUser())!;

  try {
    const { id } = await params;
    const removed = await deleteDeletedDocumentNow(id, {
      actorId: user.id,
      actorName: `${user.displayName} (@${user.username})`,
    });
    if (!removed) return NextResponse.json({ error: "Not found" }, { status: 404 });
    return NextResponse.json({ success: true });
  } catch (error) {
    console.error("DELETE /api/admin/documents/deleted/[id] error:", error);
    return NextResponse.json({ error: "Failed to delete document" }, { status: 500 });
  }
}
