/**
 * scripts/ci/promote-verify.sh, executed against a fake app.
 *
 * The promote install legs pass only if this script fails when the data
 * did not survive. Each case breaks one thing the way a bad image would
 * (the photo's file gone, its bytes changed, its row gone, an item changed
 * or gone) and checks that the script names it and exits 1. The clean case
 * passes even though the API returns fields the seed did not keep.
 */
import { execFile } from "child_process";
import crypto from "crypto";
import fs from "fs";
import http from "http";
import type { AddressInfo } from "net";
import os from "os";
import path from "path";
import { afterAll, beforeAll, beforeEach, describe, expect, it } from "vitest";

const SCRIPT = path.join(__dirname, "promote-verify.sh");
const PHOTO_URL = "/api/photos/P1/file";
const PHOTO_BYTES = Buffer.from("seeded photo bytes");

type State = {
  firearm: Record<string, unknown> | null;
  accessory: Record<string, unknown> | null;
  photoRows: Record<string, unknown>[];
  photoFile: Buffer | null;
};

function seededState(): State {
  return {
    firearm: {
      id: "F1",
      name: "Promote CI Rifle",
      caliber: "5.56 NATO",
      createdAt: "2026-11-29T00:00:00.000Z",
      updatedAt: "2026-11-29T00:00:00.000Z",
    },
    accessory: { id: "A1", name: "Promote CI Optic", type: "OPTIC", createdAt: "2026-11-29T00:00:00.000Z" },
    photoRows: [
      { id: "P1", url: PHOTO_URL, label: "Promote CI photo", fileSize: 18, width: 6, height: 4, sortOrder: 0 },
    ],
    photoFile: PHOTO_BYTES,
  };
}

let state = seededState();
let server: http.Server;
let base = "";
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "bv-verify-"));
const expected = path.join(tmp, "expected.json");
const jar = path.join(tmp, "cookies");

function json(res: http.ServerResponse, code: number, body: unknown) {
  res.writeHead(code, { "Content-Type": "application/json" });
  res.end(JSON.stringify(body));
}

beforeAll(async () => {
  server = http.createServer((req, res) => {
    const url = new URL(req.url ?? "/", "http://fake");
    if (url.pathname === "/api/firearms/F1") {
      return state.firearm ? json(res, 200, state.firearm) : json(res, 404, { error: "Not found" });
    }
    if (url.pathname === "/api/accessories/A1") {
      return state.accessory ? json(res, 200, state.accessory) : json(res, 404, { error: "Not found" });
    }
    if (url.pathname === "/api/photos") {
      const owned = url.searchParams.get("entityType") === "firearm" && url.searchParams.get("entityId") === "F1";
      return json(res, 200, { photos: owned ? state.photoRows : [] });
    }
    if (url.pathname === PHOTO_URL) {
      if (!state.photoFile) return json(res, 404, { error: "File not found" });
      res.writeHead(200, { "Content-Type": "image/png" });
      return res.end(state.photoFile);
    }
    json(res, 404, { error: "no such route in the fake" });
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  base = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;

  // What promote-seed.sh would have written for this state.
  const s = seededState();
  fs.writeFileSync(
    expected,
    JSON.stringify({
      items: [
        {
          kind: "firearm",
          path: "/api/firearms",
          id: "F1",
          fields: { id: "F1", name: s.firearm!.name, caliber: s.firearm!.caliber, createdAt: s.firearm!.createdAt },
        },
        { kind: "accessory", path: "/api/accessories", id: "A1", fields: s.accessory },
      ],
      photo: {
        kind: "firearm",
        id: "F1",
        sha256: crypto.createHash("sha256").update(PHOTO_BYTES).digest("hex"),
        photo: { id: "P1", url: PHOTO_URL, label: "Promote CI photo", fileSize: 18, width: 6, height: 4 },
      },
    }),
  );
});

afterAll(async () => {
  await new Promise<void>((resolve) => server.close(() => resolve()));
  fs.rmSync(tmp, { recursive: true, force: true });
});

beforeEach(() => {
  state = seededState();
});

function verify(url = base): Promise<{ code: number; out: string }> {
  return new Promise((resolve) => {
    execFile("bash", [SCRIPT, url, jar, expected], { encoding: "utf8" }, (err, stdout, stderr) => {
      resolve({ code: err ? ((err as { code?: number }).code ?? -1) : 0, out: stdout + stderr });
    });
  });
}

describe("promote-verify.sh", () => {
  it("passes when every item and the photo read back as seeded, extra API fields included", async () => {
    const r = await verify();
    expect(r.out).not.toContain("::error::");
    expect(r.out).toContain("firearm F1: 4 fields read back equal");
    expect(r.out).toContain(`photo P1: GET ${PHOTO_URL} serves the seeded bytes`);
    expect(r.out).toContain("all 2 items and the photo read back as seeded");
    expect(r.code).toBe(0);
  });

  it("fails on the photo when its file is gone (an image that deletes the uploads)", async () => {
    state.photoFile = null;
    const r = await verify();
    expect(r.out).toContain(`::error::photo P1: GET ${PHOTO_URL} answered HTTP 404`);
    expect(r.out).toContain("::error::promote-verify: 1 check(s) failed");
    expect(r.code).toBe(1);
  });

  it("fails on the photo when it serves other bytes", async () => {
    state.photoFile = Buffer.from("seeded photo bytez"); // same size, other bytes
    const r = await verify();
    expect(r.out).toContain(`::error::photo P1: GET ${PHOTO_URL} served different bytes`);
    expect(r.code).toBe(1);
  });

  it("fails when the photo is no longer listed for its item", async () => {
    state.photoRows = [];
    const r = await verify();
    expect(r.out).toContain("::error::photo P1 is not listed as seeded for firearm F1");
    expect(r.code).toBe(1);
  });

  it("fails when the photo's row changed", async () => {
    state.photoRows = [{ ...state.photoRows[0], width: 3 }];
    const r = await verify();
    expect(r.out).toContain("::error::photo P1 is not listed as seeded for firearm F1");
    expect(r.out).toMatch(/^\+ +"width": 3/m);
    expect(r.code).toBe(1);
  });

  it("fails when an item reads back with a changed field, and prints the difference", async () => {
    state.firearm = { ...state.firearm!, caliber: "7.62 NATO" };
    const r = await verify();
    expect(r.out).toContain("::error::firearm F1 read back different");
    expect(r.out).toMatch(/^- +"caliber": "5\.56 NATO"/m);
    expect(r.out).toMatch(/^\+ +"caliber": "7\.62 NATO"/m);
    expect(r.code).toBe(1);
  });

  it("fails when an item lost a field", async () => {
    const firearm = { ...state.firearm! };
    delete firearm.caliber;
    state.firearm = firearm;
    const r = await verify();
    expect(r.out).toContain("::error::firearm F1 read back different");
    expect(r.code).toBe(1);
  });

  it("fails when an item is gone", async () => {
    state.accessory = null;
    const r = await verify();
    expect(r.out).toContain("::error::accessory A1: GET /api/accessories/A1 answered HTTP 404");
    expect(r.code).toBe(1);
  });

  it("prints every difference before it exits", async () => {
    state.accessory = null;
    state.firearm = { ...state.firearm!, name: "renamed" };
    state.photoFile = null;
    const r = await verify();
    expect(r.out).toContain("::error::firearm F1 read back different");
    expect(r.out).toContain("::error::accessory A1: GET /api/accessories/A1 answered HTTP 404");
    expect(r.out).toContain(`::error::photo P1: GET ${PHOTO_URL} answered HTTP 404`);
    expect(r.out).toContain("::error::promote-verify: 3 check(s) failed");
    expect(r.code).toBe(1);
  });

  it("fails when the app does not answer", async () => {
    const closed = http.createServer();
    await new Promise<void>((resolve) => closed.listen(0, "127.0.0.1", resolve));
    const port = (closed.address() as AddressInfo).port;
    await new Promise<void>((resolve) => closed.close(() => resolve()));
    const r = await verify(`http://127.0.0.1:${port}`);
    expect(r.out).toContain("::error::promote-verify: GET /api/firearms/F1: no answer");
    expect(r.code).toBe(1);
  });
});
