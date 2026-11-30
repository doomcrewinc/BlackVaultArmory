import { beforeEach, describe, expect, it, vi } from "vitest";

const mocks = vi.hoisted(() => ({
  findFirst: vi.fn(),
  update: vi.fn(),
  delete: vi.fn(),
  removeStoredFile: vi.fn(),
}));

vi.mock("@/lib/server/auth", () => ({ requireAuth: async () => null }));
vi.mock("@/lib/prisma", () => ({
  prisma: { document: { findFirst: mocks.findFirst, update: mocks.update, delete: mocks.delete } },
}));
vi.mock("@/lib/files/storage", async (importOriginal) => ({
  ...(await importOriginal<typeof import("@/lib/files/storage")>()),
  removeStoredFile: mocks.removeStoredFile,
}));

import { DELETE, GET, PUT } from "./route";

const ctx = { params: Promise.resolve({ id: "d1" }) };

function put(body: unknown) {
  return PUT(
    new Request("http://localhost/api/documents/d1", {
      method: "PUT",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(body),
    }) as never,
    ctx,
  );
}

const OWNER_RELATIONS = {
  firearm: { select: { id: true, name: true } },
  accessory: { select: { id: true, name: true } },
  gear: { select: { id: true, name: true } },
  ammoStock: { select: { id: true, caliber: true, brand: true } },
  supply: { select: { id: true, name: true } },
  kit: { select: { id: true, name: true } },
};

beforeEach(() => {
  vi.clearAllMocks();
  mocks.findFirst.mockResolvedValue({ id: "d1", fileUrl: "/api/files/documents/a.pdf" });
  mocks.update.mockResolvedValue({ id: "d1" });
  mocks.delete.mockResolvedValue({ id: "d1" });
});

describe("GET /api/documents/[id]", () => {
  it("includes every owner relation", async () => {
    await GET(new Request("http://localhost/api/documents/d1") as never, ctx);

    expect(mocks.findFirst.mock.calls[0][0].include).toEqual(OWNER_RELATIONS);
  });

  it("looks up only a document that is not marked deleted", async () => {
    await GET(new Request("http://localhost/api/documents/d1") as never, ctx);
    expect(mocks.findFirst.mock.calls[0][0].where).toEqual({ id: "d1", deletedAt: null });
  });

  it("404s a deleted document (the live lookup finds nothing)", async () => {
    mocks.findFirst.mockResolvedValue(null);
    const res = await GET(new Request("http://localhost/api/documents/d1") as never, ctx);
    expect(res.status).toBe(404);
  });
});

describe("PUT /api/documents/[id]", () => {
  it.each(["firearmId", "accessoryId", "gearId", "ammoStockId", "supplyId", "kitId"])(
    "sets and clears %s",
    async (key) => {
      await put({ [key]: "x1" });
      expect(mocks.update.mock.calls[0][0].data).toEqual({ [key]: "x1" });

      await put({ [key]: "" });
      expect(mocks.update.mock.calls[1][0].data).toEqual({ [key]: null });
    },
  );

  it("changes nothing it was not sent", async () => {
    await put({ name: "New" });

    expect(mocks.update.mock.calls[0][0].data).toEqual({ name: "New" });
    expect(mocks.update.mock.calls[0][0].include).toEqual(OWNER_RELATIONS);
  });

  it("404s a deleted document and does not update it", async () => {
    mocks.findFirst.mockResolvedValue(null);
    const res = await put({ firearmId: "f1" });
    expect(res.status).toBe(404);
    expect(mocks.findFirst.mock.calls[0][0].where).toEqual({ id: "d1", deletedAt: null });
    expect(mocks.update).not.toHaveBeenCalled();
  });
});

describe("DELETE /api/documents/[id]", () => {
  it("removes the file through storage and the row", async () => {
    const res = await DELETE(new Request("http://localhost/api/documents/d1") as never, ctx);
    expect(res.status).toBe(200);
    expect(mocks.removeStoredFile).toHaveBeenCalledOnce();
    expect(String(mocks.removeStoredFile.mock.calls[0][0])).toMatch(/documents[/\\]a\.pdf$/);
    expect(mocks.delete).toHaveBeenCalledWith({ where: { id: "d1" } });
  });

  it("404s a deleted document and leaves it to the admin list", async () => {
    mocks.findFirst.mockResolvedValue(null);
    const res = await DELETE(new Request("http://localhost/api/documents/d1") as never, ctx);
    expect(res.status).toBe(404);
    expect(mocks.findFirst.mock.calls[0][0].where).toEqual({ id: "d1", deletedAt: null });
    expect(mocks.delete).not.toHaveBeenCalled();
    expect(mocks.removeStoredFile).not.toHaveBeenCalled();
  });
});
