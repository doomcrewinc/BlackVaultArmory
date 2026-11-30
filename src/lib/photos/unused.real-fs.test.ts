import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { existsSync, mkdirSync, mkdtempSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const mocks = vi.hoisted(() => ({
  photoFindMany: vi.fn(),
  itemFindMany: vi.fn(),
  firearmFindMany: vi.fn(),
}));

vi.mock("@/lib/prisma", () => {
  const item = { findMany: mocks.itemFindMany };
  return {
    prisma: {
      photo: { findMany: mocks.photoFindMany },
      firearm: { findMany: mocks.firearmFindMany },
      accessory: item,
      gear: item,
      kit: item,
      ammoStock: item,
      supply: item,
    },
  };
});

import { checkUnusedPhotoFiles, removeUnusedPhotoFiles, UNUSED_PHOTO_MIN_AGE_MS } from "./store";

const NOW = Date.parse("2026-11-29T12:00:00Z");
const OLD = NOW - UNUSED_PHOTO_MIN_AGE_MS - 60_000;
const YOUNG = NOW - UNUSED_PHOTO_MIN_AGE_MS + 60_000;

const id = (c: string) => c.repeat(32);
const KEPT = id("a"); // has a row
const NO_OWNER = id("b"); // has a row with no owner
const GONE = id("c"); // no row, old: unused (original + preview)
const FRESH = id("d"); // no row, younger than the age limit
const ORPHAN_PREVIEW = id("e"); // preview only, no row
const MAIN_ONLY = id("f"); // no row, but an item's main picture points to it

let root: string;
const previousDir = process.env.IMAGE_UPLOAD_DIR;

function put(rel: string, bytes: number, mtimeMs: number): string {
  const abs = path.join(root, rel);
  mkdirSync(path.dirname(abs), { recursive: true });
  writeFileSync(abs, Buffer.alloc(bytes, 1));
  utimesSync(abs, mtimeMs / 1000, mtimeMs / 1000);
  return abs;
}

const photos = (rel: string) => path.join(root, "images", "photos", rel);

beforeEach(() => {
  vi.clearAllMocks();
  root = mkdtempSync(path.join(tmpdir(), "bv-unused-photos-"));
  process.env.IMAGE_UPLOAD_DIR = root;

  put(`images/photos/${KEPT}.jpg`, 100, OLD);
  put(`images/photos/thumbs/${KEPT}.webp`, 10, OLD);
  put(`images/photos/${NO_OWNER}.png`, 200, OLD);
  put(`images/photos/thumbs/${NO_OWNER}.webp`, 20, OLD);
  put(`images/photos/${GONE}.jpg`, 300, OLD);
  put(`images/photos/thumbs/${GONE}.webp`, 30, OLD);
  put(`images/photos/${FRESH}.webp`, 400, YOUNG);
  put(`images/photos/thumbs/${FRESH}.webp`, 40, YOUNG);
  put(`images/photos/thumbs/${ORPHAN_PREVIEW}.webp`, 50, OLD);
  put(`images/photos/${MAIN_ONLY}.jpg`, 600, OLD);
  // Not a name the photo store gives a file: never counted or touched.
  put("images/photos/notes.txt", 700, OLD);
  put("images/photos/legacy-photo.jpg", 700, OLD);
  put(`images/photos/${id("9")}.gif`, 700, OLD);
  put(`images/photos/${GONE}.jpg.1a2b3c4d.tmp`, 700, OLD);
  // Outside the photo folders: documents and main-picture uploads.
  put(`documents/${id("7")}.jpg`, 800, OLD);
  put(`images/${id("8")}.jpg`, 800, OLD);

  mocks.photoFindMany.mockResolvedValue([
    { id: KEPT, fileName: `${KEPT}.jpg` },
    { id: NO_OWNER, fileName: `${NO_OWNER}.png` },
  ]);
  mocks.itemFindMany.mockResolvedValue([]);
  mocks.firearmFindMany.mockResolvedValue([{ imageUrl: `/uploads/images/photos/${MAIN_ONLY}.jpg` }]);
});

afterEach(() => {
  rmSync(root, { recursive: true, force: true });
  if (previousDir === undefined) delete process.env.IMAGE_UPLOAD_DIR;
  else process.env.IMAGE_UPLOAD_DIR = previousDir;
});

describe("checkUnusedPhotoFiles", () => {
  it("counts only old, recognised photo files that no row and no main picture points to", async () => {
    // GONE original 300 + GONE preview 30 + orphan preview 50.
    expect(await checkUnusedPhotoFiles(NOW)).toEqual({ count: 3, bytes: 380 });
  });

  it("reads every Photo row, with no owner filter", async () => {
    await checkUnusedPhotoFiles(NOW);
    expect(mocks.photoFindMany).toHaveBeenCalledWith({ select: { id: true, fileName: true } });
  });

  it("finds nothing when the photo folders do not exist", async () => {
    rmSync(path.join(root, "images", "photos"), { recursive: true, force: true });
    expect(await checkUnusedPhotoFiles(NOW)).toEqual({ count: 0, bytes: 0 });
  });

  it("rejects when the Photo query fails, instead of treating it as no rows", async () => {
    mocks.photoFindMany.mockRejectedValue(new Error("database is locked"));
    await expect(checkUnusedPhotoFiles(NOW)).rejects.toThrow("database is locked");
  });

  it("rejects when a main-picture query fails", async () => {
    mocks.itemFindMany.mockRejectedValue(new Error("no such table"));
    await expect(checkUnusedPhotoFiles(NOW)).rejects.toThrow("no such table");
  });
});

describe("removeUnusedPhotoFiles", () => {
  it("deletes exactly the unused files and reports the count and size", async () => {
    expect(await removeUnusedPhotoFiles(NOW)).toEqual({ removed: 3, bytes: 380, failed: 0 });

    expect(existsSync(photos(`${GONE}.jpg`))).toBe(false);
    expect(existsSync(photos(`thumbs/${GONE}.webp`))).toBe(false);
    expect(existsSync(photos(`thumbs/${ORPHAN_PREVIEW}.webp`))).toBe(false);

    for (const kept of [
      photos(`${KEPT}.jpg`),
      photos(`thumbs/${KEPT}.webp`),
      photos(`${NO_OWNER}.png`),
      photos(`thumbs/${NO_OWNER}.webp`),
      photos(`${FRESH}.webp`),
      photos(`thumbs/${FRESH}.webp`),
      photos(`${MAIN_ONLY}.jpg`),
      photos("notes.txt"),
      photos("legacy-photo.jpg"),
      photos(`${id("9")}.gif`),
      photos(`${GONE}.jpg.1a2b3c4d.tmp`),
      path.join(root, "documents", `${id("7")}.jpg`),
      path.join(root, "images", `${id("8")}.jpg`),
    ]) {
      expect(existsSync(kept), kept).toBe(true);
    }
  });

  it("finds the files again itself: a row created after a check keeps its files", async () => {
    expect((await checkUnusedPhotoFiles(NOW)).count).toBe(3);
    mocks.photoFindMany.mockResolvedValue([
      { id: KEPT, fileName: `${KEPT}.jpg` },
      { id: NO_OWNER, fileName: `${NO_OWNER}.png` },
      { id: GONE, fileName: `${GONE}.jpg` },
    ]);
    expect(await removeUnusedPhotoFiles(NOW)).toEqual({ removed: 1, bytes: 50, failed: 0 });
    expect(existsSync(photos(`${GONE}.jpg`))).toBe(true);
    expect(existsSync(photos(`thumbs/${GONE}.webp`))).toBe(true);
  });

  it("deletes nothing when the Photo query fails", async () => {
    mocks.photoFindMany.mockRejectedValue(new Error("database is locked"));
    await expect(removeUnusedPhotoFiles(NOW)).rejects.toThrow("database is locked");
    expect(existsSync(photos(`${GONE}.jpg`))).toBe(true);
    expect(existsSync(photos(`thumbs/${ORPHAN_PREVIEW}.webp`))).toBe(true);
  });
});
