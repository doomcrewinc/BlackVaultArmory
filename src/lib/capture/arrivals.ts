import type { Document, Photo } from "@prisma/client";
import { prisma } from "@/lib/prisma";
import { LIVE_DOCUMENT } from "@/lib/documents/soft-delete";
import { ownerWhere, type PhotoEntityType } from "@/lib/photos/owner";
import { itemDelegate } from "@/lib/photos/store";

export type PassArrivals = {
  photos: Photo[];
  documents: Array<Pick<Document, "id" | "name" | "type" | "createdAt">>;
  /** The item's main picture, so each photo can say whether it is it. */
  mainImageUrl: string | null;
};

/** The photos and paperwork that came through one pass, oldest first. */
export async function passArrivals(pass: { id: string; entityType: string; entityId: string }): Promise<PassArrivals> {
  const type = pass.entityType as PhotoEntityType;
  const owner = ownerWhere(type, pass.entityId);
  const [photos, documents, item] = await Promise.all([
    prisma.photo.findMany({ where: { ...owner, capturePassId: pass.id }, orderBy: { createdAt: "asc" } }),
    prisma.document.findMany({
      where: { ...owner, ...LIVE_DOCUMENT, capturePassId: pass.id },
      orderBy: { createdAt: "asc" },
      select: { id: true, name: true, type: true, createdAt: true },
    }),
    itemDelegate(prisma, type).findUnique({ where: { id: pass.entityId }, select: { imageUrl: true } }),
  ]);
  return { photos, documents, mainImageUrl: item?.imageUrl ?? null };
}
