"use client";

import { useEffect, useState, type ReactNode } from "react";
import * as Dialog from "@radix-ui/react-dialog";
import { Check, Copy, FileText, Loader2, X } from "lucide-react";
import { useReturnFocus } from "@/components/shared/useReturnFocus";
import { UNREACHABLE_MESSAGE } from "@/lib/capture/pass-url";
import type { PhotoEntityType } from "@/lib/photos/client-constants";
import { useCapturePass } from "./useCapturePass";

type Props = Readonly<{ entityType: PhotoEntityType; entityId: string; onClose: () => void }>;

const BUTTON =
  "flex items-center justify-center gap-1.5 text-xs border px-3 py-1.5 rounded transition-colors disabled:opacity-50";
const SECONDARY = `${BUTTON} border-vault-border text-vault-text-muted hover:bg-vault-border`;
const PRIMARY = `${BUTTON} border-[#00C2FF]/30 bg-[#00C2FF]/10 text-[#00C2FF] hover:bg-[#00C2FF]/20`;

function clock(seconds: number): string {
  const m = Math.floor(seconds / 60);
  return `${String(m).padStart(2, "0")}:${String(seconds % 60).padStart(2, "0")}`;
}

/**
 * A QR code and link for a short-lived pass that lets a phone add to one
 * item. A modal dialog: focus is kept inside, Escape and a press outside close
 * it (the pass stays open), and focus goes back to what opened it.
 */
export function CapturePassDialog({ entityType, entityId, onClose }: Props) {
  const pass = useCapturePass(entityType, entityId);
  // The image is stored with the URL it encodes, so it is only shown for that URL.
  const [qrImage, setQrImage] = useState<{ url: string; data: string } | null>(null);
  const [copied, setCopied] = useState(false);
  const url = pass.link?.reachable && !pass.ended ? pass.link.url : null;
  const qr = url && qrImage?.url === url ? qrImage.data : "";
  const returnFocus = useReturnFocus();

  useEffect(() => {
    if (!url) return;
    let cancelled = false;
    import("qrcode")
      .then((QRCode) => QRCode.toDataURL(url, { width: 200, margin: 2 }))
      .then((data) => {
        if (!cancelled) setQrImage({ url, data });
      })
      .catch(() => {
        // No image: the link and Copy still work.
      });
    return () => {
      cancelled = true;
    };
  }, [url]);

  async function copy() {
    if (!url) return;
    try {
      await navigator.clipboard.writeText(url);
      setCopied(true);
      setTimeout(() => setCopied(false), 2000);
    } catch {
      // The link is on screen to copy by hand.
    }
  }

  const arrived = pass.photos.length + pass.documents.length;


  let linkPanel: ReactNode = null;
  if (pass.link) {
    if (pass.ended) {
      linkPanel = <p className="text-sm font-medium text-vault-text">Pass ended.</p>;
    } else if (pass.link.reachable) {
      linkPanel = (
        <>
          {qr && (
            <div className="flex justify-center">
              {/* eslint-disable-next-line @next/next/no-img-element -- a data: URI, not a servable asset */}
              <img src={qr} alt="QR code for the capture link" width={200} height={200} className="rounded-md border border-vault-border" />
            </div>
          )}
          <p className="text-center text-xs text-vault-text-faint">Scan to add photos and paperwork from your phone</p>
          <div className="break-all rounded-md border border-vault-border bg-vault-surface-2 px-3 py-2 text-xs text-vault-text">
            {pass.link.url}
          </div>
        </>
      );
    } else {
      linkPanel = <p role="alert" className="text-sm text-[#E53935]">{UNREACHABLE_MESSAGE}</p>;
    }
  }

  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Overlay data-testid="capture-pass-backdrop" className="fixed inset-0 z-[500] bg-black/60" />
        <Dialog.Content
          aria-describedby={undefined}
          onCloseAutoFocus={returnFocus}
          className="fixed left-1/2 top-1/2 z-[500] w-[calc(100%-2rem)] max-w-sm max-h-[90svh] -translate-x-1/2 -translate-y-1/2 overflow-y-auto space-y-4 rounded-lg border border-vault-border bg-vault-surface p-5 outline-none"
        >
        <div className="flex items-center justify-between">
          <Dialog.Title className="text-sm font-semibold text-vault-text">Continue on phone</Dialog.Title>
          <Dialog.Close asChild>
            <button type="button" aria-label="Close dialog" className="text-vault-text-faint hover:text-vault-text">
              <X className="h-4 w-4" />
            </button>
          </Dialog.Close>
        </div>

        {pass.error && <p role="alert" className="text-sm text-[#E53935]">{pass.error}</p>}

        {pass.creating && (
          <div className="flex items-center gap-2 text-sm text-vault-text-muted">
            <Loader2 className="h-4 w-4 animate-spin" />
            Creating pass…
          </div>
        )}

        {pass.link && !pass.creating && (
          <div className="space-y-3">
            {linkPanel}

            {!pass.ended && (
              <div className="flex items-center justify-between gap-2">
                {pass.link.reachable ? (
                  <button type="button" onClick={() => void copy()} className={SECONDARY}>
                    {copied ? <Check className="h-4 w-4" /> : <Copy className="h-4 w-4" />}
                    {copied ? "Copied" : "Copy link"}
                  </button>
                ) : (
                  <span />
                )}
                <span role="timer" aria-label="Time left" className="text-xs text-vault-text-faint">
                  {clock(pass.secondsLeft)}
                </span>
              </div>
            )}

            {pass.reconnecting && !pass.ended && <p className="text-xs text-vault-text-faint">Reconnecting…</p>}

            <div aria-label="Arrived from the phone" className="space-y-2">
              <p className="text-xs text-vault-text-muted">{arrived === 0 ? "Nothing received yet." : `${arrived} received`}</p>
              {pass.photos.length > 0 && (
                <ul className="grid grid-cols-4 gap-2">
                  {pass.photos.map((p) => (
                    <li key={p.id}>
                      {/* eslint-disable-next-line @next/next/no-img-element */}
                      <img src={p.previewUrl} alt={p.label ?? "Photo from phone"} className="aspect-square w-full rounded border border-vault-border object-cover" />
                    </li>
                  ))}
                </ul>
              )}
              {pass.documents.length > 0 && (
                <ul className="space-y-1">
                  {pass.documents.map((d) => (
                    <li key={d.id} className="flex items-center gap-1.5 text-xs text-vault-text">
                      <FileText className="h-3.5 w-3.5 shrink-0 text-vault-text-faint" />
                      <span className="truncate">{d.name}</span>
                    </li>
                  ))}
                </ul>
              )}
            </div>

            <div className="flex flex-wrap gap-2">
              {pass.ended ? (
                <button type="button" onClick={pass.newLink} className={PRIMARY}>
                  New pass
                </button>
              ) : (
                <>
                  <button type="button" disabled={pass.closing} onClick={pass.close} className={SECONDARY}>
                    {pass.closing && <Loader2 className="h-3.5 w-3.5 animate-spin" />}
                    Close pass
                  </button>
                  <button type="button" disabled={pass.closing} onClick={pass.newLink} className={SECONDARY}>
                    New link
                  </button>
                </>
              )}
            </div>
            {!pass.ended && (
              <p className="text-xs text-vault-text-faint">
                The pass stays open until it expires or you close it. Closing this window keeps it: open it
                again for the same link. New link ends this one.
              </p>
            )}
          </div>
        )}

        {pass.openElsewhere && !pass.creating && (
          <div className="space-y-3">
            <p className="text-sm text-vault-text">
              This item already has an open phone link, made in another tab, before this page was reloaded or by
              another account. A phone using it can carry on until it ends ({clock(pass.secondsLeft)} left).
            </p>
            <button type="button" onClick={pass.newLink} className={PRIMARY}>
              New link
            </button>
            <p className="text-xs text-vault-text-faint">New link ends the open one and shows a new one here.</p>
          </div>
        )}

        {pass.error && !pass.creating && !pass.link && !pass.openElsewhere && (
          <button type="button" onClick={pass.create} className={PRIMARY}>
            Try again
          </button>
        )}
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
