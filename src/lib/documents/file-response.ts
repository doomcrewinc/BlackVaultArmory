import { NextResponse } from "next/server";
import { basename } from "node:path";
import { resolveDocumentStoragePath } from "@/lib/upload-security";
import { FileAtRestError, fileResponseHeaders, readDecryptedFile } from "@/lib/files/storage";

function guessMimeType(fileName: string): string {
  const lower = fileName.toLowerCase();
  if (lower.endsWith(".pdf")) return "application/pdf";
  if (lower.endsWith(".jpg") || lower.endsWith(".jpeg")) return "image/jpeg";
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".webp")) return "image/webp";
  return "application/octet-stream";
}

/** The `fileUrl` values a Document row may hold for the stored file `fileName`. */
export function documentFileUrls(fileName: string): string[] {
  const safeName = basename(fileName);
  return [`/api/files/documents/${safeName}`, `/uploads/documents/${safeName}`];
}

/**
 * The decrypted document file behind `fileUrl`, as a no-store response. Shared
 * by the document file route and the admin download of a deleted document.
 * `route` names the caller in the server log; the response never carries the
 * path or the cause.
 */
export async function documentFileResponse(fileUrl: string, route: string): Promise<NextResponse> {
  const filePath = resolveDocumentStoragePath(fileUrl);
  if (!filePath) {
    return NextResponse.json({ error: "Invalid file path" }, { status: 400 });
  }
  try {
    const fileBuffer = await readDecryptedFile(filePath);
    return new NextResponse(new Uint8Array(fileBuffer), {
      headers: fileResponseHeaders(guessMimeType(basename(filePath))),
    });
  } catch (error: unknown) {
    if (error instanceof FileAtRestError) {
      console.error(`[documents] ${error.code}${error.causeCode ? ` (${error.causeCode})` : ""} for ${error.path}`);
      return NextResponse.json({ error: "Failed to read file" }, { status: 500 });
    }
    if ((error as NodeJS.ErrnoException).code === "ENOENT") {
      return NextResponse.json({ error: "File not found" }, { status: 404 });
    }
    console.error(`${route} error:`, error);
    return NextResponse.json({ error: "Failed to read file" }, { status: 500 });
  }
}
