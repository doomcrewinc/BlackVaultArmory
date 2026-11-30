"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import type { PhotoDto } from "@/lib/photos/store";
import type { PhotoEntityType } from "@/lib/photos/client-constants";
import { isLoopbackOrigin, passUrl, type PassNetwork } from "@/lib/capture/pass-url";

export const POLL_INTERVAL_MS = 3000;

export type PassDocument = { id: string; name: string; type: string; createdAt: string };
export type PassStatus = "open" | "expired" | "closed" | "signed_out" | "full";
/** `resumed`: shown again from an earlier opening of the dialog. */
type PassState = { id: string; path: string; expiresAt: number; resumed?: boolean };

export type CapturePass = {
  creating: boolean;
  error: string | null;
  link: { url: string; reachable: boolean } | null;
  /**
   * The item already has an open link this page cannot show (made in another
   * tab, before a reload, or by another account): its expiry. Null otherwise.
   */
  openElsewhere: { expiresAt: number } | null;
  /** Seconds until the pass shown, or the one open elsewhere, ends. */
  secondsLeft: number;
  ended: boolean;
  reconnecting: boolean;
  closing: boolean;
  photos: PhotoDto[];
  documents: PassDocument[];
  /** Makes a pass unless the item already has an open one. */
  create: () => void;
  /** Ends the item's open pass, if any, and makes a new one. */
  newLink: () => void;
  close: () => void;
};

/**
 * The pass each item's dialog showed last on this page, so reopening the
 * dialog shows the same link and time left instead of a new pass. Kept in
 * memory only: a reload forgets it, and the server then answers that the item
 * already has an open link.
 */
const shownPasses = new Map<string, PassState>();

function passKey(entityType: PhotoEntityType, entityId: string): string {
  return `${entityType}:${entityId}`;
}

/** Forgets every remembered pass. For tests. */
export function forgetShownPasses(): void {
  shownPasses.clear();
}

/** What a phone needs from /api/network/local-access; null when it cannot be read. */
async function readNetwork(): Promise<PassNetwork | null> {
  try {
    const res = await fetch("/api/network/local-access");
    if (!res.ok) return null;
    const data = await res.json();
    const direct = data?.directAccess;
    return {
      lanUrl: typeof data?.url === "string" && data.url ? data.url : null,
      publicUrl: typeof data?.publicUrl === "string" && data.publicUrl ? data.publicUrl : null,
      // The route returns { allowed, source }.
      directAccess: typeof direct === "boolean" ? direct : direct?.allowed === true,
    };
  } catch {
    return null;
  }
}

function networkFor(origin: string): Promise<PassNetwork | null> {
  return isLoopbackOrigin(origin) ? readNetwork() : Promise.resolve(null);
}

/**
 * Shows the item's pass: the one this page showed last while it is still
 * open, else a new one. Counts it down against the clock and polls what has
 * arrived.
 */
export function useCapturePass(entityType: PhotoEntityType, entityId: string): CapturePass {
  const [pass, setPass] = useState<PassState | null>(null);
  const [creating, setCreating] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [link, setLink] = useState<{ url: string; reachable: boolean } | null>(null);
  const [openElsewhere, setOpenElsewhere] = useState<{ expiresAt: number } | null>(null);
  const [status, setStatus] = useState<PassStatus>("open");
  const [now, setNow] = useState(() => Date.now());
  const [reconnecting, setReconnecting] = useState(false);
  const [closing, setClosing] = useState(false);
  const [photos, setPhotos] = useState<PhotoDto[]>([]);
  const [documents, setDocuments] = useState<PassDocument[]>([]);
  const started = useRef(false);
  const alive = useRef(true);
  const key = passKey(entityType, entityId);

  useEffect(() => {
    alive.current = true;
    return () => {
      alive.current = false;
    };
  }, []);

  const show = useCallback(
    (shown: PassState, net: PassNetwork | null) => {
      shownPasses.set(key, shown);
      setLink(passUrl(window.location.origin, shown.path, net));
      setNow(Date.now());
      setPass(shown);
    },
    [key],
  );

  const create = useCallback(
    async (replace: boolean) => {
      setCreating(true);
      setError(null);
      setStatus("open");
      setPhotos([]);
      setDocuments([]);
      setPass(null);
      setLink(null);
      setOpenElsewhere(null);
      try {
        const origin = window.location.origin;
        const [res, net] = await Promise.all([
          fetch("/api/capture-passes", {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify(replace ? { entityType, entityId, replace } : { entityType, entityId }),
          }),
          networkFor(origin),
        ]);
        if (!alive.current) return;
        if (res.status === 429) {
          setError("Too many passes. Wait a minute and try again.");
          return;
        }
        const data = await res.json().catch(() => null);
        if (res.status === 409) {
          const liveUntil = new Date(data?.live?.expiresAt).getTime();
          setNow(Date.now());
          setOpenElsewhere({ expiresAt: Number.isFinite(liveUntil) ? liveUntil : Date.now() });
          return;
        }
        const expiresAt = new Date(data?.expiresAt).getTime();
        if (res.ok && (typeof data?.path !== "string" || typeof data?.id !== "string" || !data.id || !Number.isFinite(expiresAt))) {
          setError("Could not create a pass.");
          return;
        }
        if (!res.ok) {
          setError(typeof data?.error === "string" ? data.error : "Could not create a pass.");
          return;
        }
        show({ id: data.id, path: data.path, expiresAt }, net);
      } catch {
        if (alive.current) setError("Could not create a pass.");
      } finally {
        if (alive.current) setCreating(false);
      }
    },
    [entityType, entityId, show],
  );

  const resume = useCallback(
    async (shown: PassState) => {
      const net = await networkFor(window.location.origin);
      if (!alive.current) return;
      show({ ...shown, resumed: true }, net);
      setCreating(false);
    },
    [show],
  );

  useEffect(() => {
    if (started.current) return;
    started.current = true;
    const shown = shownPasses.get(key);
    const start = shown && shown.expiresAt > Date.now() ? () => resume(shown) : () => create(false);
    void start();
  }, [create, resume, key]);

  const until = pass?.expiresAt ?? openElsewhere?.expiresAt ?? null;
  const secondsLeft = until === null ? 0 : Math.max(0, Math.ceil((until - now) / 1000));
  const ended = pass !== null && (status !== "open" || secondsLeft <= 0);

  useEffect(() => {
    if (ended && pass && shownPasses.get(key)?.id === pass.id) shownPasses.delete(key);
  }, [ended, pass, key]);

  useEffect(() => {
    if (!pass || ended) return;
    const timer = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [pass, ended]);

  useEffect(() => {
    if (!pass || ended) return;
    let cancelled = false;
    let inFlight = false;
    const poll = async () => {
      if (inFlight) return;
      inFlight = true;
      try {
        const res = await fetch(`/api/capture-passes/${pass.id}`);
        if (!res.ok) throw new Error("poll failed");
        const data = await res.json();
        if (cancelled) return;
        setReconnecting(false);
        if (Array.isArray(data.photos)) setPhotos(data.photos);
        if (Array.isArray(data.documents)) setDocuments(data.documents);
        if (data.status && data.status !== "open") setStatus(data.status);
      } catch {
        if (!cancelled) setReconnecting(true);
      } finally {
        inFlight = false;
      }
    };
    // A pass shown again may have arrivals already: list them now, not in 3 seconds.
    if (pass.resumed) void poll();
    const timer = setInterval(() => void poll(), POLL_INTERVAL_MS);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [pass, ended]);

  const close = useCallback(async () => {
    if (!pass) return;
    setClosing(true);
    setError(null);
    try {
      const res = await fetch(`/api/capture-passes/${pass.id}`, { method: "DELETE" });
      if (!alive.current) return;
      if (res.ok) setStatus("closed");
      else setError("Could not close the pass.");
    } catch {
      if (alive.current) setError("Could not close the pass.");
    } finally {
      if (alive.current) setClosing(false);
    }
  }, [pass]);

  return {
    creating,
    error,
    link,
    openElsewhere,
    secondsLeft,
    ended,
    reconnecting,
    closing,
    photos,
    documents,
    create: () => void create(false),
    newLink: () => void create(true),
    close: () => void close(),
  };
}
