export const dynamic = "force-dynamic";

import { NextResponse, type NextRequest } from "next/server";
import { prisma } from "@/lib/prisma";
import { requireAdmin } from "@/lib/server/auth";
import { documentFileResponse } from "@/lib/documents/file-response";

/** The file of a deleted document, decrypted like any document file. Admins only. */
export async function GET(_request: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const denied = await requireAdmin();
  if (denied) return denied;

  try {
    const { id } = await params;
    const doc = await prisma.document.findFirst({
      where: { id, deletedAt: { not: null } },
      select: { fileUrl: true },
    });
    if (!doc) return NextResponse.json({ error: "Not found" }, { status: 404 });
    return await documentFileResponse(doc.fileUrl, "GET /api/admin/documents/deleted/[id]/file");
  } catch (error) {
    console.error("GET /api/admin/documents/deleted/[id]/file error:", error);
    return NextResponse.json({ error: "Failed to read file" }, { status: 500 });
  }
}
