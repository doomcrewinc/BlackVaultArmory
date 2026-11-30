import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";

vi.mock("@/lib/prisma", () => ({ prisma: {} }));

import { PURGE_INTERVAL_MS, startDocumentPurgeSchedule, type PurgeSchedule } from "./purge";

let schedule: PurgeSchedule | null = null;

beforeEach(() => {
  vi.useFakeTimers();
  vi.spyOn(console, "error").mockImplementation(() => {});
});
afterEach(() => {
  schedule?.stop();
  schedule = null;
  vi.useRealTimers();
  vi.restoreAllMocks();
});

describe("startDocumentPurgeSchedule", () => {
  it("runs at start, then again every 24 hours, with the clock's time", async () => {
    const purge = vi.fn(async (now: Date) => void now);
    let t = 0;
    const clock = () => new Date(Date.UTC(2026, 10, 29) + t++ * 1000);
    schedule = startDocumentPurgeSchedule({ purge, clock });
    await schedule.firstRun;
    expect(purge).toHaveBeenCalledTimes(1);
    expect(purge.mock.calls[0][0]).toEqual(new Date(Date.UTC(2026, 10, 29)));

    await vi.advanceTimersByTimeAsync(PURGE_INTERVAL_MS - 1);
    expect(purge).toHaveBeenCalledTimes(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(purge).toHaveBeenCalledTimes(2);
    await vi.advanceTimersByTimeAsync(PURGE_INTERVAL_MS);
    expect(purge).toHaveBeenCalledTimes(3);
    expect(PURGE_INTERVAL_MS).toBe(24 * 60 * 60 * 1000);
  });

  it("a failing run is logged and never thrown; the next one still runs", async () => {
    const purge = vi.fn(async () => {
      throw Object.assign(new Error("db down"), { code: "P1001" });
    });
    schedule = startDocumentPurgeSchedule({ purge });
    await expect(schedule.firstRun).resolves.toBeUndefined();
    await vi.advanceTimersByTimeAsync(PURGE_INTERVAL_MS);
    expect(purge).toHaveBeenCalledTimes(2);
    expect(vi.mocked(console.error).mock.calls[0][0]).toContain("[documents] purge failed");
  });

  it("does not keep the process alive, and a second start returns the first schedule", async () => {
    const unref = vi.fn();
    const realSetInterval = globalThis.setInterval;
    vi.spyOn(globalThis, "setInterval").mockImplementation(((fn: () => void, ms: number) => {
      const timer = realSetInterval(fn, ms);
      return Object.assign(timer, { unref });
    }) as unknown as typeof setInterval);
    const purge = vi.fn(async () => {});
    schedule = startDocumentPurgeSchedule({ purge });
    expect(unref).toHaveBeenCalledOnce();
    expect(startDocumentPurgeSchedule({ purge })).toBe(schedule);
    await schedule.firstRun;
    expect(purge).toHaveBeenCalledTimes(1);
  });
});
