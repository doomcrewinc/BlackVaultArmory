"use client";

import * as Dialog from "@radix-ui/react-dialog";
import { X } from "lucide-react";
import type { PhotoDto } from "@/lib/photos/store";
import { useReturnFocus } from "@/components/shared/useReturnFocus";

type PhotoOverlayProps = Readonly<{
  photo: PhotoDto;
  onClose: () => void;
}>;

/**
 * The full picture over the page: a modal dialog (focus kept inside, Escape
 * and a press on the dark area close it, focus goes back to what opened it).
 */
export function PhotoOverlay({ photo, onClose }: PhotoOverlayProps) {
  const name = photo.label ?? "Full picture";
  const returnFocus = useReturnFocus();
  return (
    <Dialog.Root
      open
      onOpenChange={(open) => {
        if (!open) onClose();
      }}
    >
      <Dialog.Portal>
        <Dialog.Overlay data-testid="photo-overlay-backdrop" className="fixed inset-0 z-50 bg-black/80" />
        <Dialog.Content
          aria-describedby={undefined}
          onCloseAutoFocus={returnFocus}
          className="fixed inset-0 z-50 m-auto h-fit w-fit max-h-[calc(100svh-2rem)] max-w-[calc(100vw-2rem)] outline-none"
        >
          <Dialog.Title className="sr-only">{name}</Dialog.Title>
          <Dialog.Close asChild>
            <button
              type="button"
              aria-label="Close picture"
              className="absolute top-3 right-3 p-2 rounded bg-vault-surface border border-vault-border text-vault-text"
            >
              <X className="w-4 h-4" />
            </button>
          </Dialog.Close>
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img
            src={photo.url}
            alt={photo.label ?? "Item photo"}
            className="block max-w-[calc(100vw-2rem)] max-h-[calc(100svh-2rem)] object-contain rounded"
          />
        </Dialog.Content>
      </Dialog.Portal>
    </Dialog.Root>
  );
}
