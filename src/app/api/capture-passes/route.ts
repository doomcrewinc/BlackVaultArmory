import { NextRequest, NextResponse } from "next/server";
import { describeError } from "@/lib/photos/errors";
import { enforceRateLimit } from "@/lib/rate-limit";
import { getCurrentUser } from "@/lib/server/auth";
import { recordEventBestEffort } from "@/lib/audit/events";
import { createPass, findLivePass } from "@/lib/capture/pass";
import { OWNER_MODEL, SAFE_ENTITY_ID, findOwnerName, isPhotoEntityType } from "@/lib/photos/owner";

function bad(error: string, status = 400) {
  return NextResponse.json({ error }, { status });
}

/** The answer while the item has a pass that still takes uploads: its expiry, and its id when it is this account's. */
function liveResponse(live: { id: string; createdById: string; expiresAt: Date }, userId: string) {
  const expiresAt = live.expiresAt.toISOString();
  return NextResponse.json(
    {
      error: "This item already has an open phone link.",
      live: live.createdById === userId ? { id: live.id, expiresAt } : { expiresAt },
    },
    { status: 409, headers: { "Cache-Control": "no-store" } },
  );
}

// POST /api/capture-passes - body { entityType, entityId, replace? }. The token is in this response only.
// While the item has a pass that still takes uploads, the answer is 409 and nothing changes: a phone
// may be using it. `replace: true` ends that pass and makes a new one.
export async function POST(request: NextRequest) {
  try {
    const user = await getCurrentUser();
    if (!user) return bad("Authentication required", 401);

    const body: unknown = await request.json().catch(() => null);
    if (typeof body !== "object" || body === null || Array.isArray(body)) return bad("Invalid request body.");
    const { entityType, entityId, replace = false } = body as { entityType?: unknown; entityId?: unknown; replace?: unknown };
    if (!isPhotoEntityType(entityType)) return bad("Invalid entityType");
    if (typeof entityId !== "string" || !SAFE_ENTITY_ID.test(entityId)) return bad("Invalid entityId");
    if (typeof replace !== "boolean") return bad("replace must be true or false");

    const name = await findOwnerName(entityType, entityId);
    if (name === null) return bad("Item not found", 404);

    const rate = await enforceRateLimit({ key: `capture-pass:u:${user.id}`, windowMs: 60_000, maxAttempts: 10 });
    if (!rate.allowed) return bad("Too many capture passes. Please wait a minute.", 429);

    const live = replace ? null : await findLivePass(entityType, entityId);
    if (live) return liveResponse(live, user.id);

    const pass = await createPass({ entityType, entityId, createdById: user.id, sessionId: user.sessionId });
    // One after the other: each audit event chains on the one before it.
    await pass.closedPassIds.reduce(
      (previous, closedId) =>
        previous.then(() =>
          recordEventBestEffort(null, {
            action: "CAPTURE_PASS_CLOSED",
            entityType: OWNER_MODEL[entityType],
            entityId,
            entityLabel: name,
            changes: { passId: closedId, note: "Replaced by a new pass" },
          }),
        ),
      Promise.resolve(),
    );
    await recordEventBestEffort(null, {
      action: "CAPTURE_PASS_CREATED",
      entityType: OWNER_MODEL[entityType],
      entityId,
      entityLabel: name,
      changes: { passId: pass.id, expiresAt: pass.expiresAt.toISOString() },
    });

    return NextResponse.json(
      { id: pass.id, token: pass.token, path: `/capture/${pass.token}`, expiresAt: pass.expiresAt.toISOString() },
      { status: 201, headers: { "Cache-Control": "no-store" } },
    );
  } catch (e) {
    console.error("POST /api/capture-passes failed:", describeError(e));
    return bad("Failed to create capture pass", 500);
  }
}
