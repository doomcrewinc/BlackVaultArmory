import { NextRequest, NextResponse } from "next/server";
import { prisma } from "@/lib/prisma";
import { revalidateDashboardData } from "@/lib/dashboard/revalidate-dashboard";
import { InvalidDateError, toDateOnlyUTC } from "@/lib/date";
import { normalizeMoney } from "@/lib/money";

// Types that subtract from quantity
const SUBTRACT_TYPES = new Set(["RANGE_USE", "TRANSFER_OUT", "EXPENDED"]);
// Types that add to quantity
const ADD_TYPES = new Set(["PURCHASE"]);
// Types that set the quantity directly (correction)
const CORRECTION_TYPES = new Set(["INVENTORY_CORRECTION"]);

/** How much a transaction of `type` moves the stock by (corrections are handled apart). */
function quantityChange(type: string, quantity: number): number {
  if (ADD_TYPES.has(type)) return quantity;
  if (SUBTRACT_TYPES.has(type)) return -quantity;
  return 0;
}

/** A subtraction larger than the stock; thrown inside the transaction to roll it back. */
class InsufficientStockError extends Error {
  constructor(
    readonly current: number,
    readonly requested: number,
  ) {
    super("insufficient stock");
  }
}

// POST /api/ammo/[id]/transactions - Post an ammo transaction
// Body: { type: string, quantity: number, note?: string }
// Handles PURCHASE (add) vs RANGE_USE/TRANSFER_OUT/EXPENDED (subtract).
// INVENTORY_CORRECTION sets the quantity directly.
// Updates stock.quantity.
export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> }
) {
  try {
    const { id } = await params;
    const body = await request.json();
    const { type, quantity, note, purchasePrice, pricePerRound, purchaseDate } = body;

    if (!type || quantity === undefined || quantity === null) {
      return NextResponse.json(
        { error: "Missing required fields: type, quantity" },
        { status: 400 }
      );
    }

    if (typeof quantity !== "number" || !Number.isInteger(quantity) || quantity < 0) {
      return NextResponse.json(
        { error: "quantity must be a non-negative integer" },
        { status: 400 }
      );
    }

    const validTypes = [
      "PURCHASE",
      "RANGE_USE",
      "TRANSFER_OUT",
      "INVENTORY_CORRECTION",
      "EXPENDED",
    ];
    if (!validTypes.includes(type)) {
      return NextResponse.json(
        {
          error: `Invalid transaction type. Must be one of: ${validTypes.join(", ")}`,
        },
        { status: 400 }
      );
    }

    const stock = await prisma.ammoStock.findUnique({ where: { id } });
    if (!stock) {
      return NextResponse.json(
        { error: "Ammo stock not found" },
        { status: 404 }
      );
    }

    // Parsed before the transaction opens: a bad date is a 400, not a rollback.
    const purchaseDateOnly = purchaseDate ? toDateOnlyUTC(purchaseDate) : null;

    // Adds and subtracts move the stock by an atomic increment, and the
    // quantity before is derived from the result, so two transactions posted
    // at once both count. A subtraction that would go below zero rolls back.
    const { updatedStock, transaction } = await prisma.$transaction(async (tx) => {
      let stockAfter;
      let previousQty: number;
      if (CORRECTION_TYPES.has(type)) {
        // INVENTORY_CORRECTION sets stock to the provided quantity directly
        previousQty = stock.quantity;
        stockAfter = await tx.ammoStock.update({ where: { id }, data: { quantity } });
      } else {
        const delta = quantityChange(type, quantity);
        stockAfter = await tx.ammoStock.update({
          where: { id },
          data: { quantity: { increment: delta } },
        });
        previousQty = stockAfter.quantity - delta;
        if (stockAfter.quantity < 0) throw new InsufficientStockError(previousQty, quantity);
      }
      const created = await tx.ammoTransaction.create({
        data: {
          stockId: id,
          type,
          quantity,
          previousQty,
          newQty: stockAfter.quantity,
          note: note ?? null,
          purchasePrice: normalizeMoney(purchasePrice),
          pricePerRound: normalizeMoney(pricePerRound),
          purchaseDate: purchaseDateOnly,
        },
      });
      return { updatedStock: stockAfter, transaction: created };
    });

    revalidateDashboardData();

    return NextResponse.json(
      {
        stock: updatedStock,
        transaction,
      },
      { status: 201 }
    );
  } catch (error) {
    if (error instanceof InsufficientStockError) {
      return NextResponse.json(
        {
          error: `Insufficient quantity. Current stock: ${error.current}, requested: ${error.requested}`,
        },
        { status: 400 }
      );
    }
    console.error("POST /api/ammo/[id]/transactions error:", error);
    if (error instanceof InvalidDateError) {
      return NextResponse.json({ error: error.message }, { status: 400 });
    }
    return NextResponse.json(
      { error: "Failed to create ammo transaction" },
      { status: 500 }
    );
  }
}
