import { NextRequest, NextResponse } from "next/server";
import { prisma } from "@/lib/prisma";

// POST /api/accessories/[id]/rounds - Log round count for an accessory
// Body: { rounds: number, note?: string }
// Updates accessory.roundCount and creates a RoundCountLog entry
export async function POST(
  request: NextRequest,
  { params }: { params: Promise<{ id: string }> }
) {
  try {
    const { id } = await params;
    const body = await request.json();
    const { rounds, note } = body;

    if (rounds === undefined || rounds === null) {
      return NextResponse.json(
        { error: "Missing required field: rounds" },
        { status: 400 }
      );
    }

    if (typeof rounds !== "number" || !Number.isInteger(rounds) || rounds <= 0) {
      return NextResponse.json(
        { error: "rounds must be a positive integer" },
        { status: 400 }
      );
    }

    const accessory = await prisma.accessory.findUnique({ where: { id } });
    if (!accessory) {
      return NextResponse.json(
        { error: "Accessory not found" },
        { status: 404 }
      );
    }

    // An atomic increment, with the count before derived from the result, so
    // two logs posted at once both count; the log commits with the update.
    const { updatedAccessory, log } = await prisma.$transaction(async (tx) => {
      const updated = await tx.accessory.update({
        where: { id },
        data: { roundCount: { increment: rounds } },
      });
      const created = await tx.roundCountLog.create({
        data: {
          accessoryId: id,
          roundsAdded: rounds,
          previousCount: updated.roundCount - rounds,
          newCount: updated.roundCount,
          sessionNote: note ?? null,
        },
      });
      return { updatedAccessory: updated, log: created };
    });

    return NextResponse.json(
      {
        accessory: updatedAccessory,
        log,
      },
      { status: 201 }
    );
  } catch (error) {
    console.error("POST /api/accessories/[id]/rounds error:", error);
    return NextResponse.json(
      { error: "Failed to log round count" },
      { status: 500 }
    );
  }
}
