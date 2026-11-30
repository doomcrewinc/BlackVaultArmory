import { NextRequest, NextResponse } from "next/server";
import { basename } from "path";
import { prisma } from "@/lib/prisma";
import { requireAuth } from "@/lib/server/auth";
import { documentFileResponse, documentFileUrls } from "@/lib/documents/file-response";
import { LIVE_DOCUMENT } from "@/lib/documents/soft-delete";

/**
 * Serves a document's file. Only a file that a document not marked deleted
 * points at is served; a deleted document's file is reachable only through
 * the admin route under /api/admin/documents/deleted.
 */
export async function GET(
  _request: NextRequest,
  { params }: { params: Promise<{ fileName: string }> }
) {
  const auth = await requireAuth();
  if (auth) return auth;

  try {
    const { fileName } = await params;
    const safeName = basename(fileName);
    const urls = documentFileUrls(safeName);
    const live = await prisma.document.findFirst({
      where: { fileUrl: { in: urls }, ...LIVE_DOCUMENT },
      select: { id: true },
    });
    if (!live) return NextResponse.json({ error: "File not found" }, { status: 404 });
    return await documentFileResponse(urls[0], "GET /api/files/documents/[fileName]");
  } catch (error: unknown) {
    console.error("GET /api/files/documents/[fileName] error:", error);
    return NextResponse.json({ error: "Failed to read file" }, { status: 500 });
  }
}
