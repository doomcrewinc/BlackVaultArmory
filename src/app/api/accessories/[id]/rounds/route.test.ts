import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  findUnique: vi.fn(),
  update: vi.fn(),
  logCreate: vi.fn(),
  transaction: vi.fn(),
}));

vi.mock("@/lib/prisma", () => ({
  prisma: {
    accessory: { findUnique: (args: unknown) => mocks.findUnique(args) },
    $transaction: (fn: unknown) => mocks.transaction(fn),
  },
}));

import { POST } from "./route";

const params = Promise.resolve({ id: "acc1" });

function postRequest(body: unknown): Request {
  return new Request("http://localhost/api/accessories/acc1/rounds", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

describe("POST /api/accessories/[id]/rounds", () => {
  beforeEach(() => {
    mocks.findUnique.mockReset().mockResolvedValue({ id: "acc1", roundCount: 1000 });
    mocks.update.mockReset();
    mocks.logCreate.mockReset().mockResolvedValue({ id: "log1" });
    mocks.transaction.mockReset().mockImplementation((fn: (tx: unknown) => Promise<unknown>) =>
      fn({
        accessory: { update: (args: unknown) => mocks.update(args) },
        roundCountLog: { create: (args: unknown) => mocks.logCreate(args) },
      }),
    );
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  it("adds the rounds by an atomic increment and logs the count before and after from the result", async () => {
    // Another log landed first: the row now holds 1200, not the 1000 read at the start.
    mocks.update.mockResolvedValue({ id: "acc1", roundCount: 1350 });
    const res = await POST(postRequest({ rounds: 150, note: "range day" }) as never, { params } as never);
    expect(res.status).toBe(201);
    expect(mocks.update.mock.calls[0][0]).toEqual({ where: { id: "acc1" }, data: { roundCount: { increment: 150 } } });
    expect(mocks.logCreate.mock.calls[0][0].data).toEqual({
      accessoryId: "acc1",
      roundsAdded: 150,
      previousCount: 1200,
      newCount: 1350,
      sessionNote: "range day",
    });
    expect(await res.json()).toEqual({ accessory: { id: "acc1", roundCount: 1350 }, log: { id: "log1" } });
  });

  it("answers 404 for an unknown accessory and writes nothing", async () => {
    mocks.findUnique.mockResolvedValue(null);
    const res = await POST(postRequest({ rounds: 10 }) as never, { params } as never);
    expect(res.status).toBe(404);
    expect(mocks.transaction).not.toHaveBeenCalled();
  });
});
