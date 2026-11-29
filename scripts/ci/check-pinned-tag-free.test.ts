/**
 * scripts/ci/check-pinned-tag-free.sh, executed: publish.yml pushes a pinned
 * <calver>-<sha7> tag only when the registry says it is not published. The
 * registry is a local http server reached through BV_REGISTRY_URL, as in
 * scripts/image-ref.test.ts.
 */
import { spawn, spawnSync } from "child_process";
import crypto from "crypto";
import fs from "fs";
import http from "http";
import path from "path";
import { afterEach, describe, expect, it } from "vitest";

const SCRIPT = path.join(__dirname, "check-pinned-tag-free.sh");
const DERIVE = path.join(__dirname, "derive-image-tags.sh");
const WORKFLOW = path.join(__dirname, "..", "..", ".github", "workflows", "publish.yml");
const IMAGE = "ghcr.io/doomcrewinc/blackvaultarmory";
const SHA = "81f8b3addeadbeefcafe1234567890abcdef0123";
const PINNED = `${IMAGE}:2026.9.5-81f8b3a`;
const TAGS = `${PINNED}\n${IMAGE}:develop`;

type Env = Record<string, string | undefined>;

const baseEnv = (env: Env): NodeJS.ProcessEnv => ({
  ...process.env,
  GITHUB_OUTPUT: "",
  BV_COMMIT_DATE: "2026-09-05",
  BV_CURL_TIMEOUT: "5",
  ...env,
});

/** Runs the script asynchronously (the registry server shares this process). */
function check(args: string[], env: Env = {}) {
  return new Promise<{ code: number | null; out: string; err: string }>((resolve) => {
    const p = spawn("bash", [SCRIPT, ...args], { env: baseEnv(env) });
    let out = "";
    let err = "";
    p.stdout.on("data", (d) => (out += d));
    p.stderr.on("data", (d) => (err += d));
    p.on("close", (code) => resolve({ code, out, err }));
  });
}

const index = (archs: string[]) =>
  JSON.stringify({
    schemaVersion: 2,
    mediaType: "application/vnd.oci.image.index.v1+json",
    manifests: archs.map((architecture) => ({
      digest: "sha256:" + "0".repeat(64),
      platform: { os: "linux", architecture },
    })),
  });

let server: http.Server | undefined;
let manifestHits: string[] = [];

/** Serves /token, and answers every manifest request with `status` and `body`. */
async function registry(status: number, body = ""): Promise<string> {
  manifestHits = [];
  server = http.createServer((req, res) => {
    if (req.url?.startsWith("/token")) {
      res.end(JSON.stringify({ token: "anon-token" }));
      return;
    }
    manifestHits.push(req.url ?? "");
    res.statusCode = status;
    res.end(body);
  });
  await new Promise<void>((r) => server!.listen(0, "127.0.0.1", r));
  const { port } = server.address() as { port: number };
  return `http://127.0.0.1:${port}`;
}

afterEach(async () => {
  if (server) await new Promise((r) => server!.close(r));
  server = undefined;
});

describe("the registry decides", () => {
  it("not published (404): allowed, exit 0", async () => {
    const url = await registry(404);
    const r = await check([TAGS], { BV_REGISTRY_URL: url });
    expect(r.code, r.err).toBe(0);
    expect(r.out).toContain(`${PINNED} is not published yet`);
    expect(manifestHits).toEqual(["/v2/doomcrewinc/blackvaultarmory/manifests/2026.9.5-81f8b3a"]);
  });

  it("published with both platforms: refused, names the tag and its digest", async () => {
    const body = index(["amd64", "arm64"]);
    const url = await registry(200, body);
    const r = await check([TAGS], { BV_REGISTRY_URL: url });
    expect(r.code).toBe(1);
    expect(r.err).toContain(`${PINNED} is already published`);
    expect(r.err).toContain("pinned tags are immutable");
    expect(r.err).toContain(`sha256:${crypto.createHash("sha256").update(body).digest("hex")}`);
  });

  it("present without both platforms (not published to installs): allowed", async () => {
    const url = await registry(200, index(["amd64"]));
    const r = await check([TAGS], { BV_REGISTRY_URL: url });
    expect(r.code, r.err).toBe(0);
  });

  it.each([500, 429, 401])("cannot tell (HTTP %i): refused", async (status) => {
    const url = await registry(status);
    const r = await check([TAGS], { BV_REGISTRY_URL: url });
    expect(r.code).toBe(1);
    expect(r.err).toContain(`cannot tell whether ${PINNED} is already published`);
    expect(r.err).toContain(`HTTP ${status}`);
  });

  it("registry unreachable: refused", async () => {
    const url = await registry(404);
    await new Promise((r) => server!.close(r));
    server = undefined;
    const r = await check([TAGS], { BV_REGISTRY_URL: url });
    expect(r.code).toBe(1);
    expect(r.err).toContain("cannot tell");
  });

  it("checks the tag derive-image-tags.sh produced for the commit", async () => {
    const derived = spawnSync("bash", [DERIVE, "develop", SHA], { encoding: "utf8", env: baseEnv({}) });
    expect(derived.status, derived.stderr).toBe(0);
    // The "Will push:" list, one indented tag per line.
    const list = derived.stdout.split("\n").map((l) => l.trim()).filter((l) => l.startsWith(`${IMAGE}:`));
    expect(list).toEqual([PINNED, `${IMAGE}:develop`]);
    const url = await registry(404);
    const r = await check([list.join("\n")], { BV_REGISTRY_URL: url });
    expect(r.code, r.err).toBe(0);
    expect(manifestHits).toEqual(["/v2/doomcrewinc/blackvaultarmory/manifests/2026.9.5-81f8b3a"]);
  });
});

describe("the argument", () => {
  it.each([
    ["no pinned tag", `${IMAGE}:develop`],
    ["two pinned tags", `${PINNED}\n${IMAGE}:2026.9.6-81f8b3a`],
    ["an empty list", ""],
    ["a bare tag with no repository", "2026.9.5-81f8b3a"],
  ])("%s: refused before the registry is asked", async (_name, tags) => {
    const url = await registry(404);
    const r = await check([tags], { BV_REGISTRY_URL: url });
    expect(r.code).toBe(1);
    expect(r.err).toContain("does not hold exactly one");
    expect(manifestHits).toEqual([]);
  });

  it.each([[[]], [[TAGS, "extra"]]])("wrong argument count %j: refused", async (args) => {
    const url = await registry(404);
    const r = await check(args, { BV_REGISTRY_URL: url });
    expect(r.code).toBe(1);
    expect(r.err).toContain("usage:");
    expect(manifestHits).toEqual([]);
  });
});

describe("publish.yml runs the check", () => {
  const wf = fs.readFileSync(WORKFLOW, "utf8");
  const job = (name: string) => {
    const start = wf.indexOf(`\n  ${name}:\n`);
    expect(start, `job ${name}`).toBeGreaterThan(0);
    const next = wf.slice(start + 1).search(/\n {2}[a-z][a-z-]*:\n/);
    return next < 0 ? wf.slice(start) : wf.slice(start, start + 1 + next);
  };
  const RUN = "bash scripts/ci/check-pinned-tag-free.sh";

  it("in the prepare job, after the tags are derived (before any build pushes)", () => {
    const j = job("prepare");
    expect(j).toContain(RUN);
    expect(j.indexOf(RUN)).toBeGreaterThan(j.indexOf("scripts/ci/derive-image-tags.sh"));
  });

  it("in the manifest job, right before the tags are pushed", () => {
    const j = job("manifest");
    expect(j.indexOf(RUN)).toBeGreaterThan(0);
    expect(j.indexOf(RUN)).toBeLessThan(j.indexOf("docker buildx imagetools create"));
  });
});
