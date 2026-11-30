import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const mocks = vi.hoisted(() => ({
  itemCount: vi.fn(),
  cacheCount: vi.fn(),
}));

vi.mock("@/lib/prisma", () => {
  const item = { count: mocks.itemCount };
  return {
    prisma: {
      firearm: item,
      accessory: item,
      gear: item,
      kit: item,
      ammoStock: item,
      supply: item,
      imageCache: { count: mocks.cacheCount },
    },
  };
});

import { removeReplacedMainPicture } from "./store";

let root: string;
const previousDir = process.env.IMAGE_UPLOAD_DIR;

function put(rel: string): string {
  const abs = path.join(root, rel);
  mkdirSync(path.dirname(abs), { recursive: true });
  writeFileSync(abs, "x");
  return abs;
}

beforeEach(() => {
  vi.clearAllMocks();
  vi.spyOn(console, "warn").mockImplementation(() => {});
  root = mkdtempSync(path.join(tmpdir(), "bv-replaced-main-"));
  process.env.IMAGE_UPLOAD_DIR = root;
  mocks.itemCount.mockResolvedValue(0);
  mocks.cacheCount.mockResolvedValue(0);
});

afterEach(() => {
  rmSync(root, { recursive: true, force: true });
  if (previousDir === undefined) delete process.env.IMAGE_UPLOAD_DIR;
  else process.env.IMAGE_UPLOAD_DIR = previousDir;
  vi.restoreAllMocks();
});

describe("removeReplacedMainPicture", () => {
  it("removes a single-image upload nothing points to any more", async () => {
    const file = put("images/firearms/f1_1700000000000.jpg");
    await removeReplacedMainPicture("/uploads/images/firearms/f1_1700000000000.jpg");
    expect(existsSync(file)).toBe(false);
    // Every item table with a main picture, and the image cache, were asked.
    expect(mocks.itemCount).toHaveBeenCalledTimes(6);
    expect(mocks.itemCount).toHaveBeenCalledWith({ where: { imageUrl: "/uploads/images/firearms/f1_1700000000000.jpg" } });
    expect(mocks.cacheCount).toHaveBeenCalledWith({ where: { imageUrl: "/uploads/images/firearms/f1_1700000000000.jpg" } });
  });

  it.each([
    ["another item's main picture", () => mocks.itemCount.mockResolvedValueOnce(0).mockResolvedValueOnce(1)],
    ["the image cache", () => mocks.cacheCount.mockResolvedValue(1)],
  ])("keeps the file while %s points to it", async (_name, arrange) => {
    arrange();
    const file = put("images/accessories/a1_1700000000000.png");
    await removeReplacedMainPicture("/uploads/images/accessories/a1_1700000000000.png");
    expect(existsSync(file)).toBe(true);
  });

  it("keeps the file when the check fails, and does not throw", async () => {
    mocks.itemCount.mockRejectedValue(new Error("db down"));
    const file = put("images/gear/g1_1700000000000.webp");
    await expect(removeReplacedMainPicture("/uploads/images/gear/g1_1700000000000.webp")).resolves.toBeUndefined();
    expect(existsSync(file)).toBe(true);
  });

  it.each([
    ["a gallery photo", "/uploads/images/photos/" + "a".repeat(32) + ".jpg", `images/photos/${"a".repeat(32)}.jpg`],
    ["a path that climbs out", "/uploads/images/firearms/../../documents/x.jpg", "documents/x.jpg"],
    ["a nested path", "/uploads/images/firearms/sub/x.jpg", "images/firearms/sub/x.jpg"],
    ["an outside address", "https://example.com/uploads/images/firearms/x.jpg", "images/firearms/x.jpg"],
  ])("never touches %s", async (_name, url, rel) => {
    const file = put(rel);
    await removeReplacedMainPicture(url);
    expect(existsSync(file)).toBe(true);
    expect(mocks.itemCount).not.toHaveBeenCalled();
  });
});
