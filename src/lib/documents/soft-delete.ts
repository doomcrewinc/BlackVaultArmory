import type { AppTransactionClient } from "@/lib/prisma";

/**
 * Deleting an item does not delete its documents. They are marked deleted
 * (`deletedAt`, plus `deletedFrom`, a label of the item) in the same
 * transaction as the item delete, hidden from users, listed for admins in
 * Settings, and removed with their files once they are older than
 * DOCUMENT_RETENTION_DAYS (./purge.ts).
 */
export const DOCUMENT_RETENTION_DAYS = 30;

const DAY_MS = 24 * 60 * 60 * 1000;

/** The instant a document deleted at `deletedAt` is purged. */
export function purgeDueAt(deletedAt: Date): Date {
  return new Date(deletedAt.getTime() + DOCUMENT_RETENTION_DAYS * DAY_MS);
}

/** Whole days left before the purge, never below 0. */
export function daysLeft(deletedAt: Date, now: Date): number {
  return Math.max(0, Math.ceil((purgeDueAt(deletedAt).getTime() - now.getTime()) / DAY_MS));
}

/** The `where` fragment every user-facing document read carries. */
export const LIVE_DOCUMENT = { deletedAt: null } as const;

export type DocumentOwnerKind = "firearm" | "accessory" | "gear" | "ammo" | "supply" | "kit";

const OWNER_COLUMN = {
  firearm: "firearmId",
  accessory: "accessoryId",
  gear: "gearId",
  ammo: "ammoStockId",
  supply: "supplyId",
  kit: "kitId",
} as const satisfies Record<DocumentOwnerKind, string>;

const KIND_LABEL: Record<DocumentOwnerKind, string> = {
  firearm: "Firearm",
  accessory: "Accessory",
  gear: "Gear",
  ammo: "Ammunition",
  supply: "Supply",
  kit: "Kit",
};

type Tx = Pick<AppTransactionClient, "document" | "firearm" | "accessory" | "gear" | "ammoStock" | "supply" | "kit">;

/** Each item's display name, read on `tx` before it is deleted. */
async function itemNames(tx: Tx, kind: DocumentOwnerKind, ids: string[]): Promise<Map<string, string>> {
  const where = { id: { in: ids } };
  const named = (rows: Array<{ id: string; name: string }>) => new Map(rows.map((r) => [r.id, r.name]));
  switch (kind) {
    case "firearm":
      return named(await tx.firearm.findMany({ where, select: { id: true, name: true } }));
    case "accessory":
      return named(await tx.accessory.findMany({ where, select: { id: true, name: true } }));
    case "gear":
      return named(await tx.gear.findMany({ where, select: { id: true, name: true } }));
    case "supply":
      return named(await tx.supply.findMany({ where, select: { id: true, name: true } }));
    case "kit":
      return named(await tx.kit.findMany({ where, select: { id: true, name: true } }));
    case "ammo": {
      const rows = await tx.ammoStock.findMany({ where, select: { id: true, caliber: true, brand: true } });
      return new Map(rows.map((r) => [r.id, [r.caliber, r.brand].filter(Boolean).join(" ")]));
    }
  }
}

/** "Firearm: Glock 19"; the kind alone when the item has no name. */
export function deletedFromLabel(kind: DocumentOwnerKind, name: string | undefined): string {
  return name ? `${KIND_LABEL[kind]}: ${name}` : KIND_LABEL[kind];
}

/**
 * Marks the documents of the items `ids` (all of one kind) deleted as of
 * `now`. Call it on the transaction that deletes the items, before the
 * delete: the item names are read here, and the delete's `SetNull` then
 * clears the owner columns. Returns how many documents were marked.
 */
export async function markItemDocumentsDeleted(
  tx: Tx,
  kind: DocumentOwnerKind,
  ids: string[],
  now: Date = new Date(),
): Promise<number> {
  if (ids.length === 0) return 0;
  const names = await itemNames(tx, kind, ids);
  let marked = 0;
  for (const id of ids) {
    const { count } = await tx.document.updateMany({
      where: { [OWNER_COLUMN[kind]]: id, ...LIVE_DOCUMENT },
      data: { deletedAt: now, deletedFrom: deletedFromLabel(kind, names.get(id)) },
    });
    marked += count;
  }
  return marked;
}
