/**
 * scripts/image-ref.sh, executed: the pinned image ref for a commit and the
 * check that the image is published (both architectures) on the registry.
 * The registry is a local http server reached through BV_REGISTRY_URL.
 */
import { spawn, spawnSync } from "child_process";
import crypto from "crypto";
import http from "http";
import path from "path";
import { afterEach, describe, expect, it } from "vitest";

const SCRIPT = path.join(__dirname, "image-ref.sh");
const DERIVE = path.join(__dirname, "ci", "derive-image-tags.sh");
const IMAGE = "ghcr.io/doomcrewinc/blackvaultarmory";
const SHA = "81f8b3addeadbeefcafe1234567890abcdef0123";

type Env = Record<string, string | undefined>;

// GITHUB_OUTPUT is blanked for the same reason as in derive-image-tags.test.ts.
const baseEnv = (env: Env): NodeJS.ProcessEnv => ({
  ...process.env,
  GITHUB_OUTPUT: "",
  BV_COMMIT_DATE: "2026-09-05",
  BV_CURL_TIMEOUT: "5",
  ...env,
});

/** Run a snippet with image-ref.sh sourced, asynchronously (a server shares this process). */
function sourced(snippet: string, env: Env = {}) {
  return new Promise<{ code: number | null; out: string; err: string }>(
    (resolve) => {
      const p = spawn("bash", ["-c", `. "${SCRIPT}"\n${snippet}`], {
        env: baseEnv(env),
      });
      let out = "";
      let err = "";
      p.stdout.on("data", (d) => (out += d));
      p.stderr.on("data", (d) => (err += d));
      p.on("close", (code) => resolve({ code, out, err }));
    },
  );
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

type Reply = { status: number; body?: string };
let server: http.Server | undefined;
let manifestHits: { url: string; accept: string; auth: string }[] = [];

/** Serve /token and the manifest; `manifest` is called once per manifest request. */
async function registry(manifest: (n: number) => Reply): Promise<string> {
  manifestHits = [];
  server = http.createServer((req, res) => {
    if (req.url?.startsWith("/token")) {
      res.end(JSON.stringify({ token: "anon-token" }));
      return;
    }
    manifestHits.push({
      url: req.url ?? "",
      accept: String(req.headers.accept ?? ""),
      auth: String(req.headers.authorization ?? ""),
    });
    const r = manifest(manifestHits.length);
    res.statusCode = r.status;
    res.end(r.body ?? "");
  });
  await new Promise<void>((r) => server!.listen(0, "127.0.0.1", r));
  const { port } = server.address() as { port: number };
  return `http://127.0.0.1:${port}`;
}

afterEach(async () => {
  if (server) await new Promise((r) => server!.close(r));
  server = undefined;
});

describe("tag and ref", () => {
  it("tag matches derive-image-tags for the same commit", () => {
    const env = baseEnv({});
    const tag = spawnSync(
      "bash",
      ["-c", `. "${SCRIPT}"; bv_image_tag "${SHA}"`],
      { encoding: "utf8", env },
    ).stdout.trim();
    const derived = spawnSync("bash", [DERIVE, "develop", SHA], {
      encoding: "utf8",
      env,
    }).stdout;
    expect(tag).toBe("2026.9.5-81f8b3a");
    expect(derived).toContain(`${IMAGE}:${tag}`);
  });

  it("ref uses the default repo and honours BV_IMAGE_REPO", async () => {
    const a = await sourced(`bv_image_ref "${SHA}"`);
    expect(a.out.trim()).toBe(`${IMAGE}:2026.9.5-81f8b3a`);
    const b = await sourced(`bv_image_ref "${SHA}"`, {
      BV_IMAGE_REPO: "example.test/x/y",
    });
    expect(b.out.trim()).toBe("example.test/x/y:2026.9.5-81f8b3a");
  });

  it("is safe to source under set -euo pipefail and prints nothing", async () => {
    const r = await sourced(`set -euo pipefail\nbv_calver_for_commit "${SHA}"`);
    expect(r.code).toBe(0);
    expect(r.out.trim()).toBe("2026.9.5");
  });
});

describe("bv_image_published", () => {
  const check = (url: string) =>
    sourced(`bv_image_published "${IMAGE}:t1"`, { BV_REGISTRY_URL: url });

  it("index with amd64 and arm64 is published (0)", async () => {
    const url = await registry(() => ({
      status: 200,
      body: index(["amd64", "arm64"]),
    }));
    const r = await check(url);
    expect(r.code).toBe(0);
    expect(manifestHits[0].url).toBe(
      "/v2/doomcrewinc/blackvaultarmory/manifests/t1",
    );
    expect(manifestHits[0].auth).toBe("Bearer anon-token");
    expect(manifestHits[0].accept).toContain(
      "application/vnd.oci.image.index.v1+json",
    );
    expect(manifestHits[0].accept).toContain(
      "application/vnd.docker.distribution.manifest.list.v2+json",
    );
  });

  it("published sets BV_IMAGE_DIGEST to the sha256 of the manifest bytes served", async () => {
    const body = index(["amd64", "arm64"]);
    const url = await registry(() => ({ status: 200, body }));
    const r = await sourced(
      `BV_IMAGE_DIGEST=stale; bv_image_published "${IMAGE}:t1"; echo "rc=$? d=$BV_IMAGE_DIGEST"`,
      { BV_REGISTRY_URL: url },
    );
    const want = "sha256:" + crypto.createHash("sha256").update(body).digest("hex");
    expect(r.out.trim()).toBe(`rc=0 d=${want}`);
  });

  it.each([
    ["absent", { status: 404 }],
    ["one architecture", { status: 200, body: index(["amd64"]) }],
    ["an error", { status: 500 }],
  ])("%s leaves BV_IMAGE_DIGEST empty", async (_n, reply) => {
    const url = await registry(() => reply as Reply);
    const r = await sourced(
      `BV_IMAGE_DIGEST=stale; bv_image_published "${IMAGE}:t1"; echo "d=$BV_IMAGE_DIGEST"`,
      { BV_REGISTRY_URL: url },
    );
    expect(r.out.trim()).toBe("d=");
  });

  it("prints nothing on stdout when published", async () => {
    const url = await registry(() => ({ status: 200, body: index(["amd64", "arm64"]) }));
    expect((await check(url)).out).toBe("");
  });

  it("index with amd64 only is not published (1)", async () => {
    const url = await registry(() => ({ status: 200, body: index(["amd64"]) }));
    expect((await check(url)).code).toBe(1);
  });

  it("404 is absent (1)", async () => {
    const url = await registry(() => ({ status: 404 }));
    expect((await check(url)).code).toBe(1);
  });

  it.each([500, 429, 403])("HTTP %i is an error, not absence (2)", async (s) => {
    const url = await registry(() => ({ status: s }));
    const r = await check(url);
    expect(r.code).toBe(2);
    expect(r.err).toContain(String(s));
  });

  it("connection refused is an error (2)", async () => {
    const r = await check("http://127.0.0.1:1");
    expect(r.code).toBe(2);
    expect(r.err).not.toBe("");
  });
});

describe("bv_wait_for_image", () => {
  const wait = (url: string, timeout: number) =>
    sourced(`bv_wait_for_image "${IMAGE}:t1" ${timeout} 0`, {
      BV_REGISTRY_URL: url,
    });
  const lines = (s: string) => s.split("\n").filter(Boolean);

  it("absent then present on the 3rd poll returns 0 with three progress lines", async () => {
    const url = await registry((n) =>
      n < 3
        ? { status: 404 }
        : { status: 200, body: index(["amd64", "arm64"]) },
    );
    const r = await wait(url, 30);
    expect(r.code).toBe(0);
    expect(lines(r.err)).toHaveLength(3);
  });

  it("absent for the whole window returns 1", async () => {
    const url = await registry(() => ({ status: 404 }));
    expect((await wait(url, 0)).code).toBe(1);
  });

  it("error for the whole window returns 2", async () => {
    const url = await registry(() => ({ status: 500 }));
    expect((await wait(url, 0)).code).toBe(2);
  });
});

describe("bv_line_branch", () => {
  it.each([
    ["latest", "master"],
    ["develop", "develop"],
  ])("%s -> %s", async (line, branch) => {
    const r = await sourced(`bv_line_branch ${line}`);
    expect(r.code).toBe(0);
    expect(r.out).toBe(`${branch}\n`);
  });

  it.each(["", "master", "Latest", "stable"])("%j is not a line (1)", async (line) => {
    const r = await sourced(`bv_line_branch "${line}"`);
    expect(r.code).toBe(1);
    expect(r.out).toBe("");
  });
});

describe("bv_is_image_tag", () => {
  it.each(["2026.9.5-81f8b3a", "2026.12.31-0000000", "2026.1.1-abcdef0"])(
    "%j is a pinned tag (0)",
    async (tag) => {
      expect((await sourced(`bv_is_image_tag "$T"`, { T: tag })).code).toBe(0);
    },
  );

  it.each([
    "",
    "latest",
    "develop",
    "2026.09.5-81f8b3a",
    "2026.9.05-81f8b3a",
    "2026.0.5-81f8b3a",
    "2026.13.5-81f8b3a",
    "2026.9.0-81f8b3a",
    "2026.9.32-81f8b3a",
    "26.9.5-81f8b3a",
    "2026.9.5-81F8B3A",
    "2026.9.5-81f8b3",
    "2026.9.5-81f8b3a0",
    "2026.9.5_81f8b3a",
    "x2026.9.5-81f8b3a",
    "2026.9.5-81f8b3a\nlatest",
    "ghcr.io/doomcrewinc/blackvaultarmory:2026.9.5-81f8b3a",
  ])("%j is not (1)", async (tag) => {
    const r = await sourced(`bv_is_image_tag "$T"`, { T: tag });
    expect(r.code).toBe(1);
    expect(r.out).toBe("");
  });

  it("the tag bv_image_tag makes passes it", async () => {
    const r = await sourced(`bv_is_image_tag "$(bv_image_tag "${SHA}")"`);
    expect(r.code).toBe(0);
  });
});
