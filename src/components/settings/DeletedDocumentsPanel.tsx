"use client";

import { useEffect, useState } from "react";
import { Download, Trash2 } from "lucide-react";
import { StandardButton, buttonClassName } from "@/components/shared/StandardButton";
import { StatusMessage } from "@/components/shared/StatusMessage";

/** One row of GET /api/admin/documents/deleted. */
export interface DeletedDocumentDto {
  id: string;
  name: string;
  type: string;
  mimeType: string | null;
  fileSize: number | null;
  deletedAt: string;
  deletedFrom: string | null;
  purgeAt: string;
  daysLeft: number;
}

function formatDay(iso: string): string {
  return new Date(iso).toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
}

function daysLeftText(n: number): string {
  if (n <= 0) return "removed at the next purge";
  return `${n} ${n === 1 ? "day" : "days"} left`;
}

/**
 * The documents of deleted items, which the server keeps for 30 days before
 * removing them with their files. Admins can download one or delete it now.
 * A plain user gets nothing here: the Settings card shows "Admins only", and
 * the routes answer 403 anyway.
 */
export function DeletedDocumentsPanel({ isAdmin }: { isAdmin: boolean }) {
  const [docs, setDocs] = useState<DeletedDocumentDto[] | null>(null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const [confirmingId, setConfirmingId] = useState<string | null>(null);
  const [deletingId, setDeletingId] = useState<string | null>(null);
  const [message, setMessage] = useState<{ tone: "success" | "error"; text: string } | null>(null);

  useEffect(() => {
    if (!isAdmin) return;
    let alive = true;
    fetch("/api/admin/documents/deleted", { cache: "no-store" })
      .then(async (res) => {
        const body = await res.json().catch(() => null);
        if (!alive) return;
        if (!res.ok || !body || !Array.isArray(body.documents)) {
          setLoadError(body?.error ?? "Could not load deleted documents.");
          return;
        }
        setDocs(body.documents as DeletedDocumentDto[]);
      })
      .catch(() => {
        if (alive) setLoadError("Network error while loading deleted documents.");
      });
    return () => {
      alive = false;
    };
  }, [isAdmin]);

  if (!isAdmin) {
    return <p className="text-sm text-vault-text-muted">Only an admin can see and recover deleted documents.</p>;
  }

  async function deleteNow(doc: DeletedDocumentDto) {
    setDeletingId(doc.id);
    setMessage(null);
    try {
      const res = await fetch(`/api/admin/documents/deleted/${encodeURIComponent(doc.id)}`, { method: "DELETE" });
      if (!res.ok) {
        const body = await res.json().catch(() => null);
        setMessage({ tone: "error", text: body?.error ?? "Could not delete the document." });
        return;
      }
      setDocs((prev) => (prev ?? []).filter((d) => d.id !== doc.id));
      setMessage({ tone: "success", text: `"${doc.name}" was permanently deleted.` });
    } catch {
      setMessage({ tone: "error", text: "Network error while deleting the document." });
    } finally {
      setDeletingId(null);
      setConfirmingId(null);
    }
  }

  if (loadError) return <StatusMessage tone="error" message={loadError} />;
  if (docs === null) return <p className="text-sm text-vault-text-muted">Loading deleted documents…</p>;

  return (
    <div className="flex flex-col gap-3">
      {message && <StatusMessage tone={message.tone} message={message.text} />}
      {docs.length === 0 ? (
        <p className="text-sm text-vault-text-muted">No deleted documents.</p>
      ) : (
        <ul className="flex flex-col gap-2" aria-label="Recently deleted documents">
          {docs.map((doc) => (
            <li
              key={doc.id}
              data-testid="deleted-document"
              className="rounded-lg border border-vault-border bg-vault-bg p-3 flex flex-col gap-2"
            >
              <div className="flex flex-col gap-2 sm:flex-row sm:items-start sm:justify-between">
                <div className="min-w-0">
                  <p className="text-sm font-medium text-vault-text break-words">{doc.name}</p>
                  <p className="mt-0.5 text-xs text-vault-text-muted break-words">
                    From {doc.deletedFrom ?? "unknown item"} · deleted {formatDay(doc.deletedAt)} · {daysLeftText(doc.daysLeft)}
                  </p>
                </div>
                <div className="flex shrink-0 flex-wrap gap-2">
                  <a
                    href={`/api/admin/documents/deleted/${encodeURIComponent(doc.id)}/file`}
                    download={doc.name}
                    className={buttonClassName("secondary", "min-h-8 px-2.5 py-1 text-xs")}
                  >
                    <Download className="h-3.5 w-3.5" />
                    Download
                  </a>
                  <StandardButton
                    type="button"
                    variant="danger"
                    className="min-h-8 px-2.5 py-1 text-xs"
                    onClick={() => setConfirmingId(doc.id)}
                    disabled={deletingId !== null}
                    icon={<Trash2 className="h-3.5 w-3.5" />}
                  >
                    Delete now
                  </StandardButton>
                </div>
              </div>
              {confirmingId === doc.id && (
                <div className="rounded-lg border border-[#E53935]/30 bg-[#E53935]/10 p-3 flex flex-col gap-2">
                  <p className="text-sm font-medium text-[#E53935]">
                    Permanently delete &quot;{doc.name}&quot; and its file? This cannot be undone.
                  </p>
                  <div className="flex gap-2">
                    <StandardButton
                      type="button"
                      variant="danger"
                      onClick={() => void deleteNow(doc)}
                      loading={deletingId === doc.id}
                      loadingLabel="Deleting…"
                    >
                      Yes, delete
                    </StandardButton>
                    <StandardButton type="button" variant="secondary" onClick={() => setConfirmingId(null)}>
                      Cancel
                    </StandardButton>
                  </div>
                </div>
              )}
            </li>
          ))}
        </ul>
      )}
    </div>
  );
}
