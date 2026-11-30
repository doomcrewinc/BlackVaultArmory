import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = {
  findUnique: vi.fn(),
  stockUpdate: vi.fn(),
  transactionCreate: vi.fn(),
  transaction: vi.fn(),
  revalidateDashboardData: vi.fn(),
};

vi.mock("@/lib/prisma", () => ({
  prisma: {
    ammoStock: {
      findUnique: (args: unknown) => mocks.findUnique(args),
      update: (args: unknown) => mocks.stockUpdate(args),
    },
    ammoTransaction: {
      create: (args: unknown) => mocks.transactionCreate(args),
    },
    $transaction: (fn: unknown) => mocks.transaction(fn),
  },
}));

vi.mock("@/lib/dashboard/revalidate-dashboard", () => ({
  revalidateDashboardData: () => mocks.revalidateDashboardData(),
}));

import { POST } from "./route";

const params = Promise.resolve({ id: "a1" });

function postRequest(body: unknown): Request {
  return new Request("http://localhost/api/ammo/a1/transactions", {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(body),
  });
}

const stock = {
  id: "a1",
  caliber: "9mm",
  brand: "Federal",
  quantity: 500,
};

describe("POST /api/ammo/[id]/transactions", () => {
  beforeEach(() => {
    mocks.findUnique.mockReset().mockResolvedValue(stock);
    mocks.stockUpdate.mockReset().mockResolvedValue({ ...stock, quantity: 600 });
    mocks.transactionCreate.mockReset().mockResolvedValue({ id: "t1" });
    // The route's interactive transaction, run against the same delegates.
    mocks.transaction.mockReset().mockImplementation((fn: (tx: unknown) => Promise<unknown>) =>
      fn({
        ammoStock: { update: (args: unknown) => mocks.stockUpdate(args) },
        ammoTransaction: { create: (args: unknown) => mocks.transactionCreate(args) },
      }),
    );
    mocks.revalidateDashboardData.mockReset();
    vi.spyOn(console, "error").mockImplementation(() => {});
  });

  it("stores a blank purchasePrice and pricePerRound as null, not 0", async () => {
    await POST(
      postRequest({
        type: "PURCHASE",
        quantity: 100,
        purchasePrice: "",
        pricePerRound: " ",
      }) as never,
      { params } as never,
    );

    const data = mocks.transactionCreate.mock.calls[0][0].data;
    expect(data.purchasePrice).toBeNull();
    expect(data.pricePerRound).toBeNull();
  });

  it("stores a legitimate zero purchasePrice and pricePerRound as 0", async () => {
    await POST(
      postRequest({
        type: "PURCHASE",
        quantity: 100,
        purchasePrice: 0,
        pricePerRound: 0,
      }) as never,
      { params } as never,
    );

    const data = mocks.transactionCreate.mock.calls[0][0].data;
    expect(data.purchasePrice).toBe(0);
    expect(data.pricePerRound).toBe(0);
  });

  it("moves the stock by an atomic increment and records the quantity before and after from the result", async () => {
    // Another range trip landed first: the row now holds 450, not the 500 read at the start.
    mocks.stockUpdate.mockResolvedValue({ ...stock, quantity: 350 });
    const res = await POST(postRequest({ type: "RANGE_USE", quantity: 100 }) as never, { params } as never);
    expect(res.status).toBe(201);
    expect(mocks.stockUpdate.mock.calls[0][0]).toEqual({ where: { id: "a1" }, data: { quantity: { increment: -100 } } });
    const data = mocks.transactionCreate.mock.calls[0][0].data;
    expect(data.previousQty).toBe(450);
    expect(data.newQty).toBe(350);
  });

  it("adds a purchase by an atomic increment", async () => {
    await POST(postRequest({ type: "PURCHASE", quantity: 100 }) as never, { params } as never);
    expect(mocks.stockUpdate.mock.calls[0][0].data).toEqual({ quantity: { increment: 100 } });
    const data = mocks.transactionCreate.mock.calls[0][0].data;
    expect(data.previousQty).toBe(500);
    expect(data.newQty).toBe(600);
  });

  it("refuses a subtraction below zero, rolls it back and records no transaction", async () => {
    // What the row reads after the decrement when it held less than asked for.
    mocks.stockUpdate.mockResolvedValue({ ...stock, quantity: -50 });
    const res = await POST(postRequest({ type: "EXPENDED", quantity: 100 }) as never, { params } as never);
    expect(res.status).toBe(400);
    expect((await res.json()).error).toBe("Insufficient quantity. Current stock: 50, requested: 100");
    expect(mocks.transactionCreate).not.toHaveBeenCalled();
    await expect(mocks.transaction.mock.results[0].value).rejects.toThrow("insufficient stock");
  });

  it("sets the stock directly for an inventory correction", async () => {
    mocks.stockUpdate.mockResolvedValue({ ...stock, quantity: 480 });
    await POST(postRequest({ type: "INVENTORY_CORRECTION", quantity: 480 }) as never, { params } as never);
    expect(mocks.stockUpdate.mock.calls[0][0].data).toEqual({ quantity: 480 });
    const data = mocks.transactionCreate.mock.calls[0][0].data;
    expect(data.previousQty).toBe(500);
    expect(data.newQty).toBe(480);
  });
});
