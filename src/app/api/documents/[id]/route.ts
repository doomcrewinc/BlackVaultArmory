import { NextRequest, NextResponse } from "next/server";
import { prisma } from "@/lib/prisma";
import { DOCUMENT_OWNER_INCLUDE } from "@/lib/documents/owner-include";
import { LIVE_DOCUMENT } from "@/lib/documents/soft-delete";
import { removeStoredFile } from "@/lib/files/storage";
import { requireAuth } from "@/lib/server/auth";
import { resolveDocumentStoragePath } from "@/lib/upload-security";

function isNotFoundError(error: unknown): boolean {
  return typeof error === "object" && error !== null && (error as { code?: string }).code === "P2025";
}

async function deleteFileIfSafe(fileUrl: string | null | undefined) {
  if (!fileUrl) return;

  const filePath = resolveDocumentStoragePath(fileUrl);
  if (!filePath) {
    console.warn("Skipping unsafe document file deletion:", fileUrl);
    return;
  }

  await removeStoredFile(filePath);
}

/** A document marked deleted (its item was deleted) is answered as not found here. */
async function findLive(id: string) {
  return prisma.document.findFirst({ where: { id, ...LIVE_DOCUMENT }, select: { id: true, fileUrl: true } });
}

export async function GET(_req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const auth = await requireAuth();
  if (auth) return auth;

  try {
    const { id } = await params;
    const doc = await prisma.document.findFirst({
      where: { id, ...LIVE_DOCUMENT },
      include: DOCUMENT_OWNER_INCLUDE,
    });
    if (!doc) return NextResponse.json({ error: "Not found" }, { status: 404 });
    return NextResponse.json(doc);
  } catch (error) {
    console.error("GET /api/documents/[id] error:", error);
    return NextResponse.json({ error: "Failed to fetch document" }, { status: 500 });
  }
}

export async function PUT(req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const auth = await requireAuth();
  if (auth) return auth;

  try {
    const { id } = await params;
    const body = await req.json();
    const { name, type, notes, firearmId, accessoryId, gearId, ammoStockId, supplyId, kitId } = body;

    if (!(await findLive(id))) return NextResponse.json({ error: "Not found" }, { status: 404 });
    const doc = await prisma.document.update({
      where: { id },
      data: {
        ...(name !== undefined && { name }),
        ...(type !== undefined && { type }),
        ...(notes !== undefined && { notes: notes || null }),
        ...(firearmId !== undefined && { firearmId: firearmId || null }),
        ...(accessoryId !== undefined && { accessoryId: accessoryId || null }),
        ...(gearId !== undefined && { gearId: gearId || null }),
        ...(ammoStockId !== undefined && { ammoStockId: ammoStockId || null }),
        ...(supplyId !== undefined && { supplyId: supplyId || null }),
        ...(kitId !== undefined && { kitId: kitId || null }),
      },
      include: DOCUMENT_OWNER_INCLUDE,
    });

    return NextResponse.json(doc);
  } catch (error) {
    if (isNotFoundError(error)) return NextResponse.json({ error: "Not found" }, { status: 404 });
    console.error("PUT /api/documents/[id] error:", error);
    return NextResponse.json({ error: "Failed to update document" }, { status: 500 });
  }
}

export async function DELETE(_req: NextRequest, { params }: { params: Promise<{ id: string }> }) {
  const auth = await requireAuth();
  if (auth) return auth;

  try {
    const { id } = await params;
    const doc = await findLive(id);

    if (!doc) {
      return NextResponse.json({ error: "Not found" }, { status: 404 });
    }

    await deleteFileIfSafe(doc.fileUrl);
    await prisma.document.delete({ where: { id } });

    return NextResponse.json({ success: true });
  } catch (error) {
    if (isNotFoundError(error)) return NextResponse.json({ error: "Not found" }, { status: 404 });
    console.error("DELETE /api/documents/[id] error:", error);
    return NextResponse.json({ error: "Failed to delete document" }, { status: 500 });
  }
}
