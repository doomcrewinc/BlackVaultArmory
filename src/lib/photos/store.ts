import { randomUUID } from "node:crypto";
import { lstat, mkdir, readdir, unlink } from "node:fs/promises";
import path from "node:path";
import type { Photo, Prisma } from "@prisma/client";
import { prisma } from "@/lib/prisma";
import { describeError } from "./errors";
import { resolveInside } from "@/lib/files/inside-root";
import { removeStoredFile, uploadsRoot, writeEncryptedFile } from "@/lib/files/storage";
import { processPicture } from "@/lib/images/process";
import { OWNER_COLUMN, OWNER_DELEGATE, PHOTO_ENTITY_TYPES, type PhotoEntityType } from "./owner";

const LABEL_MAX = 80;

export function photoUrl(fileName: string): string {
  return `/uploads/images/photos/${fileName}`;
}

export function previewUrl(id: string): string {
  return `/uploads/images/photos/thumbs/${id}.webp`;
}

export type PhotoDto = {
  id: string;
  url: string;
  previewUrl: string;
  label: string | null;
  width: number;
  height: number;
  fileSize: number;
  viaPass: boolean;
  createdAt: string;
  isMain: boolean;
};

export function toPhotoDto(photo: Photo, mainImageUrl: string | null): PhotoDto {
  const url = photoUrl(photo.fileName);
  return {
    id: photo.id,
    url,
    previewUrl: previewUrl(photo.id),
    label: photo.label,
    width: photo.width,
    height: photo.height,
    fileSize: photo.fileSize,
    viaPass: photo.viaPass,
    createdAt: photo.createdAt.toISOString(),
    isMain: mainImageUrl === url,
  };
}

/** Trims; empty becomes null; throws RangeError over 80 characters. */
export function normaliseLabel(raw: unknown): string | null {
  if (typeof raw !== "string") return null;
  const label = raw.trim();
  if (label === "") return null;
  if (label.length > LABEL_MAX) throw new RangeError(`Label is longer than ${LABEL_MAX} characters`);
  return label;
}

function photosDir(): string {
  return path.join(uploadsRoot(), "images", "photos");
}

const PHOTO_EXTENSIONS: ReadonlySet<string> = new Set(["jpg", "png", "webp"]);

/** The stored name of an original: `<id>.<extension>`, the extension from the fixed list only. */
function photoFileName(id: string, extension: string): string {
  if (!PHOTO_EXTENSIONS.has(extension)) throw new Error("Unsupported picture extension");
  return `${id}.${extension}`;
}

function originalPath(fileName: string): string {
  return resolveInside(photosDir(), fileName);
}

function previewPath(id: string): string {
  return resolveInside(photosDir(), "thumbs", `${id}.webp`);
}

type ItemDelegate = {
  findUnique(args: { where: { id: string }; select: { imageUrl: true } }): Promise<{ imageUrl: string | null } | null>;
  update(args: { where: { id: string }; data: { imageUrl: string | null } }): Promise<unknown>;
};

/** The delegate that owns the item's `imageUrl`, on the app client or an open transaction. */
export function itemDelegate(client: object, type: PhotoEntityType): ItemDelegate {
  return (client as Record<string, unknown>)[OWNER_DELEGATE[type]] as ItemDelegate;
}

/**
 * Processes the picture, writes the original and the preview, creates the row
 * and, when the item has no main picture, makes this one it. The row write and
 * the `imageUrl` update share one transaction on the app client. Both files
 * are removed when anything after the first write fails.
 */
export async function addPhoto(input: {
  bytes: Buffer;
  type: PhotoEntityType;
  entityId: string;
  label: string | null;
  createdById: string | null;
  viaPass: boolean;
  /** The capture pass it arrived through, when it came from a phone. */
  capturePassId?: string | null;
}): Promise<Photo> {
  const processed = await processPicture(input.bytes, { preview: true });
  const id = randomUUID().replace(/-/g, "");
  const fileName = photoFileName(id, processed.extension);
  const files = [{ id, fileName }];

  try {
    await mkdir(path.join(photosDir(), "thumbs"), { recursive: true });
    await writeEncryptedFile(originalPath(fileName), processed.bytes);
    await writeEncryptedFile(previewPath(id), processed.preview as Buffer);

    return await prisma.$transaction(async (tx) => {
      const photo = await tx.photo.create({
        data: {
          id,
          fileName,
          mimeType: processed.mimeType,
          fileSize: processed.bytes.length,
          width: processed.width,
          height: processed.height,
          label: input.label,
          createdById: input.createdById,
          viaPass: input.viaPass,
          capturePassId: input.capturePassId ?? null,
          [OWNER_COLUMN[input.type]]: input.entityId,
        },
      });
      const item = itemDelegate(tx, input.type);
      const current = await item.findUnique({ where: { id: input.entityId }, select: { imageUrl: true } });
      if (current && !current.imageUrl) {
        await item.update({ where: { id: input.entityId }, data: { imageUrl: photoUrl(fileName) } });
      }
      return photo;
    });
  } catch (e) {
    await removePhotoFiles(files);
    throw e;
  }
}

async function unlinkQuietly(locate: () => string, photoId: string): Promise<void> {
  try {
    await unlink(locate());
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return;
    console.warn(`Could not remove a file of photo ${photoId}; it was left behind:`, describeError(e));
  }
}

/** Removes the original and preview of each photo. Never throws; logs failures. */
export async function removePhotoFiles(photos: Array<{ id: string; fileName: string }>): Promise<void> {
  await Promise.all(
    photos.flatMap((p) => [unlinkQuietly(() => originalPath(p.fileName), p.id), unlinkQuietly(() => previewPath(p.id), p.id)]),
  );
}

export function photoFilesFor(
  where: Prisma.PhotoWhereInput,
): Promise<Array<{ id: string; fileName: string }>> {
  return prisma.photo.findMany({ where, select: { id: true, fileName: true } });
}

/**
 * A single-image upload's URL (`/uploads/images/<folder>/<name>`, written by
 * /api/images/upload), split into its folder and name. Null for anything
 * else: a gallery photo, an outside address, a nested or climbing path.
 */
const SINGLE_IMAGE_URL = /^\/uploads\/images\/([a-z]+)\/([a-zA-Z0-9_-]{1,100}\.[a-z0-9]{2,5})$/;

type ImageUrlCounter = { count(args: { where: { imageUrl: string } }): Promise<number> };

/**
 * Removes the file of an item's former main picture once a gallery photo
 * has replaced it, when it was a single-image upload (not a gallery photo)
 * and no item's main picture and no image-cache row points to it any more.
 * Never throws: a failed check keeps the file, a failed removal is logged.
 */
export async function removeReplacedMainPicture(url: string): Promise<void> {
  const match = SINGLE_IMAGE_URL.exec(url);
  if (!match || match[1] === "photos") return;
  const [, folder, name] = match;
  try {
    const counts = await Promise.all([
      ...PHOTO_ENTITY_TYPES.map((type) =>
        (prisma as unknown as Record<string, ImageUrlCounter>)[OWNER_DELEGATE[type]].count({ where: { imageUrl: url } }),
      ),
      prisma.imageCache.count({ where: { imageUrl: url } }),
    ]);
    if (counts.some((n) => n > 0)) return;
    await removeStoredFile(resolveInside(path.join(uploadsRoot(), "images"), folder, name));
  } catch (e) {
    console.warn(`Could not remove the replaced main picture ${folder}/${name}; it was left behind:`, describeError(e));
  }
}

/**
 * A file younger than this is never counted as unused or removed: `addPhoto`
 * writes both files before its row commits, so an upload in progress has
 * files that no row points to yet.
 */
export const UNUSED_PHOTO_MIN_AGE_MS = 60 * 60 * 1000;

/** The only names `addPhoto` gives an original. Anything else in the folder is not counted or touched. */
const ORIGINAL_NAME = /^([0-9a-f]{32})\.(jpg|png|webp)$/;
/** The only names `addPhoto` gives a preview, in `thumbs/`. */
const PREVIEW_NAME = /^([0-9a-f]{32})\.webp$/;

type FoundFile = { absPath: string; id: string; name: string; size: number; mtimeMs: number };

type MainPictureDelegate = {
  findMany(args: {
    where: { imageUrl: { startsWith: string } };
    select: { imageUrl: true };
  }): Promise<Array<{ imageUrl: string | null }>>;
};

async function readdirOrEmpty(dir: string) {
  try {
    return await readdir(dir, { withFileTypes: true });
  } catch (e) {
    if ((e as NodeJS.ErrnoException).code === "ENOENT") return [];
    throw e;
  }
}

/** The regular files in `dir` whose name matches `pattern`. Links, folders and other names are skipped. */
async function listPhotoFiles(dir: string, pattern: RegExp): Promise<FoundFile[]> {
  const found: FoundFile[] = [];
  for (const entry of await readdirOrEmpty(dir)) {
    if (!entry.isFile()) continue;
    const match = pattern.exec(entry.name);
    if (!match) continue;
    const absPath = resolveInside(dir, entry.name);
    try {
      const stat = await lstat(absPath);
      if (!stat.isFile()) continue;
      found.push({ absPath, id: match[1], name: entry.name, size: stat.size, mtimeMs: stat.mtimeMs });
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT") continue;
      throw e;
    }
  }
  return found;
}

/**
 * The photo files no `Photo` row points to, older than UNUSED_PHOTO_MIN_AGE_MS.
 *
 * The folders are listed before the rows are read, so a row committed after
 * the listing is still seen. Every row counts, whatever its owner (a row with
 * no owner too). An original is unused when no row has its file name, no row
 * has its id and no item's main picture (`imageUrl`) is its URL; a preview
 * when no row has its id and no row's file name starts with that id. A
 * failing query rejects: an error is never read as "no rows".
 */
async function scanUnusedPhotoFiles(now: number): Promise<FoundFile[]> {
  const dir = photosDir();
  const originals = await listPhotoFiles(dir, ORIGINAL_NAME);
  const previews = await listPhotoFiles(path.join(dir, "thumbs"), PREVIEW_NAME);

  const rows = await prisma.photo.findMany({ select: { id: true, fileName: true } });
  const ids = new Set(rows.map((r) => r.id));
  const fileNames = new Set(rows.map((r) => r.fileName));
  const fileNameIds = new Set(rows.map((r) => r.fileName.split(".")[0]));
  const mainPictures = new Set<string>();
  for (const type of PHOTO_ENTITY_TYPES) {
    const items = await (prisma as unknown as Record<string, MainPictureDelegate>)[OWNER_DELEGATE[type]].findMany({
      where: { imageUrl: { startsWith: photoUrl("") } },
      select: { imageUrl: true },
    });
    for (const item of items) if (item.imageUrl) mainPictures.add(item.imageUrl);
  }

  const oldEnough = (f: FoundFile) => now - f.mtimeMs >= UNUSED_PHOTO_MIN_AGE_MS;
  return [
    ...originals.filter((f) => oldEnough(f) && !fileNames.has(f.name) && !ids.has(f.id) && !mainPictures.has(photoUrl(f.name))),
    ...previews.filter((f) => oldEnough(f) && !ids.has(f.id) && !fileNameIds.has(f.id)),
  ];
}

export type UnusedPhotoFiles = { count: number; bytes: number };

/** How many photo files (originals and previews) no row points to, and their size on disk. */
export async function checkUnusedPhotoFiles(now: number = Date.now()): Promise<UnusedPhotoFiles> {
  const files = await scanUnusedPhotoFiles(now);
  return { count: files.length, bytes: files.reduce((sum, f) => sum + f.size, 0) };
}

export type RemovedPhotoFiles = { removed: number; bytes: number; failed: number };

/**
 * Finds the unused photo files again, by the rules of `checkUnusedPhotoFiles`,
 * and deletes them. A file already gone is not counted; a file that cannot be
 * deleted is counted in `failed` and logged by name.
 */
export async function removeUnusedPhotoFiles(now: number = Date.now()): Promise<RemovedPhotoFiles> {
  const files = await scanUnusedPhotoFiles(now);
  let removed = 0;
  let bytes = 0;
  let failed = 0;
  for (const f of files) {
    try {
      await unlink(f.absPath);
      removed += 1;
      bytes += f.size;
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT") continue;
      failed += 1;
      console.warn(`Could not remove the unused photo file ${f.name}:`, describeError(e));
    }
  }
  return { removed, bytes, failed };
}
