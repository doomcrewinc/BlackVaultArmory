"use client";

import { useState } from "react";
import { Search, Trash2 } from "lucide-react";
import { StandardButton } from "@/components/shared/StandardButton";
import { StatusMessage } from "@/components/shared/StatusMessage";
import { formatBytes } from "@/lib/utils";

const ENDPOINT = "/api/admin/photo-files/unused";

type Found = { count: number; bytes: number };
type Removed = { removed: number; bytes: number; failed: number };

const files = (n: number) => `${n} photo ${n === 1 ? "file" : "files"}`;

/**
 * Finds photo files that no photo points to (GET, only when Check is pressed)
 * and removes them after a confirmation (POST). The server finds the files
 * again when removing; nothing from the check is sent back.
 */
export function UnusedPhotoFilesPanel({ isAdmin }: { isAdmin: boolean }) {
  const [found, setFound] = useState<Found | null>(null);
  const [removed, setRemoved] = useState<Removed | null>(null);
  const [busy, setBusy] = useState<"checking" | "removing" | null>(null);
  const [confirming, setConfirming] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function handleCheck() {
    setBusy("checking");
    setError(null);
    setRemoved(null);
    setConfirming(false);
    try {
      const res = await fetch(ENDPOINT, { cache: "no-store" });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) {
        setFound(null);
        setError(json.error ?? "Could not check the photo files.");
        return;
      }
      setFound({ count: json.count, bytes: json.bytes });
    } catch {
      setError("Network error. Could not reach the server.");
    } finally {
      setBusy(null);
    }
  }

  async function handleRemove() {
    setConfirming(false);
    setBusy("removing");
    setError(null);
    try {
      const res = await fetch(ENDPOINT, { method: "POST" });
      const json = await res.json().catch(() => ({}));
      if (!res.ok) {
        setError(json.error ?? "Could not remove the photo files.");
        return;
      }
      setRemoved({ removed: json.removed, bytes: json.bytes, failed: json.failed });
      setFound(null);
    } catch {
      setError("Network error. Could not reach the server.");
    } finally {
      setBusy(null);
    }
  }

  return (
    <div className="rounded-lg border border-vault-border bg-vault-bg p-4 flex flex-col gap-3" data-testid="unused-photo-files-panel">
      <div>
        <p className="text-sm font-medium text-vault-text">Unused photo files</p>
        <p className="mt-0.5 text-xs text-vault-text-muted">
          Photo files can stay on disk after the photo they belonged to is gone, for example after going back to an older
          version of BlackVault. Check finds them; Remove deletes them. Files changed in the last hour are left alone, since
          an upload may still be saving them.
        </p>
      </div>
      <div className="flex items-center gap-3 flex-wrap">
        <StandardButton
          type="button"
          variant="secondary"
          onClick={handleCheck}
          disabled={!isAdmin || busy !== null}
          loading={busy === "checking"}
          loadingLabel="Checking..."
          icon={<Search className="h-4 w-4" />}
        >
          Check
        </StandardButton>
        {found && found.count > 0 && !confirming && (
          <StandardButton
            type="button"
            variant="danger"
            onClick={() => setConfirming(true)}
            disabled={!isAdmin || busy !== null}
            loading={busy === "removing"}
            loadingLabel="Removing..."
            icon={<Trash2 className="h-4 w-4" />}
          >
            Remove
          </StandardButton>
        )}
      </div>

      {found && (
        <p className="text-xs text-vault-text-muted" data-testid="unused-photo-files-found">
          {found.count === 0
            ? "No unused photo files."
            : `${files(found.count)} that no photo points to, ${formatBytes(found.bytes)} in all.`}
        </p>
      )}

      {confirming && found && (
        <div className="rounded-lg border border-[#E53935]/30 bg-[#E53935]/10 p-3 flex flex-col gap-2" data-testid="unused-photo-files-confirm">
          <p className="text-sm font-medium text-[#E53935]">
            Delete the photo files no photo points to? This cannot be undone.
          </p>
          <p className="text-xs text-[#E53935]/70">
            The server looks again when you confirm, so the number removed can differ from {found.count}.
          </p>
          <div className="flex gap-2">
            <StandardButton type="button" variant="danger" onClick={handleRemove} icon={<Trash2 className="h-4 w-4" />}>
              Yes, Remove
            </StandardButton>
            <StandardButton type="button" variant="secondary" onClick={() => setConfirming(false)}>
              Cancel
            </StandardButton>
          </div>
        </div>
      )}

      {busy === "removing" && <p className="text-xs text-vault-text-muted">Removing files, please wait…</p>}

      {removed && (
        <div className="rounded-md border border-[#00C853]/30 bg-[#00C853]/10 px-3 py-2 flex flex-col gap-0.5" data-testid="unused-photo-files-result">
          <p className="text-xs font-medium text-[#00C853]">
            Removed {files(removed.removed)}, {formatBytes(removed.bytes)} freed.
          </p>
        </div>
      )}
      {removed && removed.failed > 0 && (
        <StatusMessage
          tone="warning"
          message={`${files(removed.failed)} could not be removed. The server log names them.`}
        />
      )}

      {error && <StatusMessage tone="error" message={error} />}
    </div>
  );
}
