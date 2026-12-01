/**
 * install.sh and image mode: a new install on a git checkout follows a line
 * (latest = master, develop = develop), switches to that branch, and runs the
 * published image pinned to the checked-out commit instead of building one.
 * A ZIP install (no .git) and an existing .env keep building, as before.
 *
 * Docker is a stub on PATH that logs every call. The registry is a local
 * http server reached through BV_REGISTRY_URL, so install.sh runs
 * asynchronously (a blocking spawn would starve the server). The checkout is
 * a clone of a local bare repository holding master and develop.
 */
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

const ROOT = path.resolve(__dirname, "..");
const REPO = "ghcr.io/doomcrewinc/blackvaultarmory";

/** The tree an install has (as in installers-encryption.test.ts), plus image-ref.sh. */
const TREE = [
  "install.sh",
  "update.sh",
  "docker-compose.yml",
  "secrets/.gitignore",
  "scripts/compose-provider.sh",
  "scripts/public-url-prompts.sh",
  "scripts/setup-token.sh",
  "scripts/encryption-key.sh",
  "scripts/image-ref.sh",
];

// Answers after the line prompt: data dir, port, public URL, trusted
// proxies, direct access, database (2 = SQLite).
const INSTALL_ANSWERS = "\n\nhttps://vault.example.com\n\n\n2\n";
const MASTER_MARKER = "MASTER-INSTALL-SH-RUNNING";

let tmp: string;
let bin: string;
let calls: string;
let server: http.Server | undefined;

function copyTree(dest: string) {
  for (const f of TREE) {
    fs.mkdirSync(path.dirname(path.join(dest, f)), { recursive: true });
    fs.copyFileSync(path.join(ROOT, f), path.join(dest, f));
  }
}

const gitEnv = () => ({
  GIT_CONFIG_GLOBAL: path.join(tmp, "gitconfig"),
  GIT_CONFIG_NOSYSTEM: "1",
  GIT_AUTHOR_NAME: "t",
  GIT_AUTHOR_EMAIL: "t@example.com",
  GIT_COMMITTER_NAME: "t",
  GIT_COMMITTER_EMAIL: "t@example.com",
});

function git(cwd: string, ...args: string[]) {
  const r = spawnSync("git", args, { cwd, encoding: "utf8", env: { ...process.env, ...gitEnv() } });
  if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
  return r.stdout.trim();
}

/**
 * A bare origin whose master holds this tree with a marker in install.sh (so
 * a run of master's install.sh is visible), and whose develop is one commit
 * further, with the plain tree. Its HEAD is develop, as on GitHub, so a clone
 * starts on develop. Returns the clone.
 */
function cloneWithLines({ masterWithoutImageRef = false } = {}): string {
  const seed = path.join(tmp, "seed");
  fs.mkdirSync(seed);
  git(seed, "init", "-q", "-b", "master");
  copyTree(seed);
  // A master from before image installs: no scripts/image-ref.sh.
  if (masterWithoutImageRef) fs.rmSync(path.join(seed, "scripts/image-ref.sh"));
  const inst = path.join(seed, "install.sh");
  fs.writeFileSync(
    inst,
    fs.readFileSync(inst, "utf8").replace('cd "$(dirname "$0")"\n', `cd "$(dirname "$0")"\necho "${MASTER_MARKER}"\n`),
  );
  git(seed, "add", "-A");
  git(seed, "commit", "-q", "-m", "master");
  git(seed, "switch", "-q", "-c", "develop");
  copyTree(seed);
  git(seed, "add", "-A");
  git(seed, "commit", "-q", "-m", "develop");
  const bare = path.join(tmp, "origin.git");
  git(tmp, "init", "-q", "--bare", bare);
  git(seed, "push", "-q", bare, "master", "develop");
  git(bare, "symbolic-ref", "HEAD", "refs/heads/develop");
  const work = path.join(tmp, "work");
  git(tmp, "clone", "-q", bare, work);
  return work;
}

/** <calver>-<sha7> of a commit, computed here from its UTC commit time. */
function tagOf(dir: string, rev: string) {
  const sha = git(dir, "rev-parse", rev);
  const d = new Date(Number(git(dir, "show", "-s", "--format=%ct", sha)) * 1000);
  return `${d.getUTCFullYear()}.${d.getUTCMonth() + 1}.${d.getUTCDate()}-${sha.slice(0, 7)}`;
}

/**
 * A directory of links to every program in the system bin folders except
 * `omit`, for a PATH on which that program is missing.
 */
function pathWithout(omit: string) {
  const dir = path.join(tmp, "sysbin");
  fs.mkdirSync(dir);
  for (const d of ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]) {
    for (const name of fs.readdirSync(d)) {
      // lstat, not existsSync: a dangling system link (seen on Ubuntu
      // runners, where /bin is /usr/bin) reads as absent to existsSync.
      if (name === omit || fs.lstatSync(path.join(dir, name), { throwIfNoEntry: false })) continue;
      fs.symlinkSync(path.join(d, name), path.join(dir, name));
    }
  }
  return `${bin}:${dir}`;
}

function writeStub() {
  fs.writeFileSync(
    path.join(bin, "docker"),
    `#!/bin/bash
echo "$*" >> "${calls}"
case "$*" in
  "compose up"*) echo "ENV-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
  "compose pull"*) echo "PULL-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
  "compose build"*) echo "BUILD-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
esac
case "$*" in
  "compose version --short") echo 2.30.1 ;;
  "compose ps -a -q blackvault") echo bvapp0000001 ;;
  "inspect --format "*) echo "running healthy False" ;;
  "image inspect"*) [ -z "\${BV_STUB_NO_LOCAL_IMAGE:-}" ] || exit 1 ;;
esac
exit 0
`,
    { mode: 0o755 },
  );
}

const index = JSON.stringify({
  schemaVersion: 2,
  mediaType: "application/vnd.oci.image.index.v1+json",
  manifests: ["amd64", "arm64"].map((architecture) => ({
    digest: "sha256:" + "0".repeat(64),
    platform: { os: "linux", architecture },
  })),
});

/** A registry that answers every manifest request with `status` (200 = published, both platforms). */
async function registry(status: number): Promise<string> {
  server = http.createServer((req, res) => {
    if (req.url?.startsWith("/token")) {
      res.end(JSON.stringify({ token: "anon-token" }));
      return;
    }
    res.statusCode = status;
    res.end(status === 200 ? index : "");
  });
  await new Promise<void>((r) => server!.listen(0, "127.0.0.1", r));
  const { port } = server.address() as { port: number };
  return `http://127.0.0.1:${port}`;
}

function run(dir: string, input: string | null, env: Record<string, string> = {}) {
  return new Promise<{ code: number | null; out: string; calls: string }>((resolve) => {
    const child = spawn("bash", ["install.sh"], {
      cwd: dir,
      env: {
        PATH: `${bin}:/usr/bin:/bin:/usr/sbin:/sbin`,
        HOME: tmp,
        BV_IMAGE_WAIT_S: "0",
        BV_IMAGE_WAIT_INTERVAL_S: "0",
        BV_CURL_TIMEOUT: "5",
        ...gitEnv(),
        ...env,
      } as unknown as NodeJS.ProcessEnv,
      stdio: ["pipe", "pipe", "pipe"],
    });
    if (input === null) child.stdin.end();
    else child.stdin.end(input);
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, out, calls: fs.existsSync(calls) ? fs.readFileSync(calls, "utf8") : "" });
    });
  });
}

const envFile = (dir: string) => fs.readFileSync(path.join(dir, ".env"), "utf8");
const envLines = (dir: string) => envFile(dir).split("\n");
const callLines = (c: string) => c.split("\n").filter(Boolean);
const branchOf = (dir: string) => git(dir, "rev-parse", "--abbrev-ref", "HEAD");

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), "bv-inst-image-"));
  bin = path.join(tmp, "bin");
  fs.mkdirSync(bin);
  calls = path.join(bin, "docker.calls");
  writeStub();
  fs.writeFileSync(path.join(tmp, "gitconfig"), "[init]\n\tdefaultBranch = main\n");
});
afterEach(async () => {
  if (server) await new Promise((r) => server!.close(r));
  server = undefined;
  fs.rmSync(tmp, { recursive: true, force: true });
});

describe("install.sh on a git checkout", () => {
  it("fresh git install defaults to image mode on latest", async () => {
    const work = cloneWithLines();
    const url = await registry(200);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("master");
    // The rest of the install ran master's install.sh, from the switched tree.
    expect(r.out.match(new RegExp(MASTER_MARKER, "g")), r.out).toHaveLength(1);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_LINE=latest");
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "master")}`);
    const c = callLines(r.calls);
    expect(c).toContain("compose pull blackvault");
    expect(c).toContain("compose up -d --no-build");
    expect(c.filter((l) => l.startsWith("compose build"))).toEqual([]);
    expect(c.indexOf("compose pull blackvault")).toBeLessThan(c.indexOf("compose up -d --no-build"));
  });

  it("develop answer checks out develop and pins its HEAD", async () => {
    const work = cloneWithLines();
    const url = await registry(200);
    const r = await run(work, "develop\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("develop");
    expect(r.out).not.toContain(MASTER_MARKER);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_LINE=develop");
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "develop")}`);
    expect(callLines(r.calls)).toContain("compose up -d --no-build");
  });

  it("an answer that is not a line is asked again", async () => {
    const work = cloneWithLines();
    const url = await registry(200);
    const r = await run(work, "stable\ndevelop\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(r.out).toContain("Please answer latest or develop.");
    expect(envLines(work)).toContain("BLACKVAULT_LINE=develop");
  });

  it("stdin closed: the line prompt takes latest", async () => {
    const work = cloneWithLines();
    const r = await run(work, null);
    // The data-directory prompt then has no answer and stops the install.
    expect(r.code, r.out).toBe(1);
    expect(branchOf(work)).toBe("master");
    expect(r.out).not.toContain("Please answer latest or develop.");
    expect(fs.existsSync(path.join(work, ".env"))).toBe(false);
  });

  it("a dirty tree is not switched: stops, nothing written", async () => {
    const work = cloneWithLines();
    fs.appendFileSync(path.join(work, "docker-compose.yml"), "# local edit\n");
    const r = await run(work, "\n" + INSTALL_ANSWERS);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("local changes");
    expect(r.out).toContain("Nothing was changed.");
    expect(branchOf(work)).toBe("develop");
    expect(fs.existsSync(path.join(work, ".env"))).toBe(false);
    expect(fs.existsSync(path.join(work, "secrets/blackvault_encryption_key"))).toBe(false);
    expect(callLines(r.calls).filter((l) => !l.startsWith("compose version"))).toEqual([]);
  });

  it("image missing, user declines build: nothing started", async () => {
    const work = cloneWithLines();
    const url = await registry(404);
    const r = await run(work, "\n" + INSTALL_ANSWERS + "\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("is not published yet");
    expect(r.out).toContain("Nothing was started.");
    const c = callLines(r.calls);
    expect(c.filter((l) => l.startsWith("compose up") || l.startsWith("compose build") || l.startsWith("compose pull"))).toEqual([]);
    expect(envLines(work)).toContain("BLACKVAULT_SOURCE=image");
  });

  it("image missing, stdin ends at the build question: stops (default N)", async () => {
    const work = cloneWithLines();
    const url = await registry(404);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("Nothing was started.");
    expect(callLines(r.calls).filter((l) => l.startsWith("compose up"))).toEqual([]);
  });

  it("image missing, user accepts build: built locally for this run, image mode kept, no image key", async () => {
    const work = cloneWithLines();
    const url = await registry(404);
    const r = await run(work, "\n" + INSTALL_ANSWERS + "y\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines).toContain("BLACKVAULT_LINE=latest");
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_SOURCE="))).toHaveLength(1);
    const c = callLines(r.calls);
    expect(c).not.toContain("compose pull blackvault");
    expect(c.indexOf("compose build")).toBeGreaterThan(-1);
    expect(c.indexOf("compose build")).toBeLessThan(c.findIndex((l) => l.startsWith("compose up")));
    expect(c).toContain("BUILD-IMAGE=[blackvault:local]");
    expect(c).toContain("ENV-IMAGE=[blackvault:local]");
    expect(c).toContain("compose up -d --no-build");
  });

  it("registry cannot be checked: says so, and asks the same question", async () => {
    const work = cloneWithLines();
    const url = await registry(500);
    const r = await run(work, "\n" + INSTALL_ANSWERS + "n\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("Could not check the registry");
    expect(r.out).not.toContain("is not published yet");
    expect(r.out).toContain("Nothing was started.");
  });

  it("a BLACKVAULT_IMAGE exported in the shell does not reach Compose", async () => {
    const work = cloneWithLines();
    const url = await registry(200);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url, BLACKVAULT_IMAGE: "evil.example/x:1" });
    expect(r.code, r.out).toBe(0);
    expect(r.calls).not.toContain("evil.example");
  });

  it("a line whose branch has no image-ref.sh is not switched to: stays, pins the current HEAD, warns", async () => {
    const work = cloneWithLines({ masterWithoutImageRef: true });
    const url = await registry(200);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("develop");
    expect(r.out).not.toContain(MASTER_MARKER);
    expect(r.out).toContain("WARNING: the latest line is not ready yet");
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_LINE=latest");
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "develop")}`);
    expect(callLines(r.calls)).toContain("compose up -d --no-build");
  });

  it("detached HEAD: no branch switch, pins HEAD, still writes the line", async () => {
    const work = cloneWithLines();
    const detached = git(work, "rev-parse", "develop~1");
    git(work, "checkout", "-q", "--detach", detached);
    const url = await registry(200);
    const r = await run(work, "develop\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(git(work, "rev-parse", "HEAD")).toBe(detached);
    expect(branchOf(work)).toBe("HEAD");
    expect(r.out).toContain("detached");
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_LINE=develop");
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, detached)}`);
  });

  it("jq missing: says so and that installing it enables image mode, then asks to build", async () => {
    const work = cloneWithLines();
    const r = await run(work, "\n" + INSTALL_ANSWERS + "n\n", { PATH: pathWithout("jq") });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("jq is not installed");
    expect(r.out).not.toContain("curl is not installed");
    expect(r.out).toContain("Install it and run this again to use the published image.");
    expect(r.out).not.toContain("Waiting for the image");
    expect(r.out).toContain("Nothing was started.");
  });

  it("existing .env keeps its mode", async () => {
    const work = cloneWithLines();
    fs.mkdirSync(path.join(work, "data/db"), { recursive: true });
    fs.writeFileSync(path.join(work, "data/db/vault.db"), "SQLite format 3\0");
    const env = [
      `DATA_DIR=${work}/data`, "PORT=3000", "BLACKVAULT_DB_PROVIDER=sqlite",
      "BLACKVAULT_PUBLIC_URL=https://vault.example.com", "BLACKVAULT_TRUSTED_PROXIES=", "BLACKVAULT_DIRECT_ACCESS_INITIAL=on", "",
    ].join("\n");
    fs.writeFileSync(path.join(work, ".env"), env);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    expect(branchOf(work)).toBe("develop");
    expect(r.out).not.toContain("Which line");
    const c = callLines(r.calls);
    expect(c).toContain("compose up -d");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
  });
});

/** A configured SQLite install in `work`, with `extra` lines in its .env. */
function existingInstall(work: string, extra: string[]) {
  fs.mkdirSync(path.join(work, "data/db"), { recursive: true });
  fs.writeFileSync(path.join(work, "data/db/vault.db"), "SQLite format 3\0");
  const env = [
    `DATA_DIR=${work}/data`, "PORT=3000", "BLACKVAULT_DB_PROVIDER=sqlite",
    "BLACKVAULT_PUBLIC_URL=https://vault.example.com", "BLACKVAULT_TRUSTED_PROXIES=", "BLACKVAULT_DIRECT_ACCESS_INITIAL=on",
    ...extra, "",
  ].join("\n");
  fs.writeFileSync(path.join(work, ".env"), env);
  return env;
}

describe("install.sh over an existing install", () => {
  it("image mode: pulls BLACKVAULT_IMAGE and starts it without building", async () => {
    const work = cloneWithLines();
    const ref = `${REPO}:2026.1.2-abcdef0`;
    const env = existingInstall(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${ref}`]);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    expect(r.out).toContain(ref);
    expect(r.out).not.toContain("Which line");
    const c = callLines(r.calls);
    expect(c).toContain("compose pull blackvault");
    expect(c).toContain("compose up -d --no-build");
    expect(c).toContain(`PULL-IMAGE=[${ref}]`);
    expect(c).toContain(`ENV-IMAGE=[${ref}]`);
    expect(c.filter((l) => l.startsWith("compose build"))).toEqual([]);
    expect(c.indexOf("compose pull blackvault")).toBeLessThan(c.indexOf("compose up -d --no-build"));
  });

  it("image mode, image missing, build declined: nothing started", async () => {
    const work = cloneWithLines();
    existingInstall(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${REPO}:2026.1.2-abcdef0`]);
    const url = await registry(404);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("Nothing was started.");
    expect(callLines(r.calls).filter((l) => l.startsWith("compose up"))).toEqual([]);
  });

  it("image mode without BLACKVAULT_IMAGE (the last update built locally): starts that build, no pull", async () => {
    const work = cloneWithLines();
    const env = existingInstall(work, ["BLACKVAULT_SOURCE=image"]);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c).toContain("image inspect blackvault:local");
    expect(c).toContain("compose up -d");
    expect(c).toContain("ENV-IMAGE=[blackvault:local]");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
  });

  it("image mode without BLACKVAULT_IMAGE and no local build: pins HEAD, pulls it, starts it without building", async () => {
    const work = cloneWithLines();
    existingInstall(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image"]);
    const ref = `${REPO}:${tagOf(work, "HEAD")}`;
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BV_STUB_NO_LOCAL_IMAGE: "1" });
    expect(r.code, r.out).toBe(0);
    expect(r.out).toContain("No local build to start: using the published image of this checkout.");
    const c = callLines(r.calls);
    expect(c).toContain(`PULL-IMAGE=[${ref}]`);
    expect(c).toContain("compose up -d --no-build");
    expect(c).toContain(`ENV-IMAGE=[${ref}]`);
    expect(c.filter((l) => l.startsWith("compose build"))).toEqual([]);
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${ref}`);
    expect(envLines(work)).toContain("BLACKVAULT_SOURCE=image");
  });

  it("image mode without BLACKVAULT_IMAGE, no local build, image missing, build declined: nothing built or started", async () => {
    const work = cloneWithLines();
    const env = existingInstall(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image"]);
    const url = await registry(404);
    const r = await run(work, "n\n", { BV_REGISTRY_URL: url, BV_STUB_NO_LOCAL_IMAGE: "1" });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("is not published yet");
    expect(r.out).toContain("Nothing was started.");
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c.filter((l) => l.startsWith("compose up") || l.startsWith("compose build"))).toEqual([]);
  });

  it("image mode without BLACKVAULT_IMAGE, no local build, not a git checkout: stops, nothing started", async () => {
    const work = cloneWithLines();
    fs.rmSync(path.join(work, ".git"), { recursive: true, force: true });
    const env = existingInstall(work, ["BLACKVAULT_SOURCE=image"]);
    const r = await run(work, "", { BV_STUB_NO_LOCAL_IMAGE: "1" });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("there is no local");
    expect(r.out).toContain("Nothing was changed.");
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c.filter((l) => l.startsWith("compose up") || l.startsWith("compose build") || l.startsWith("compose pull"))).toEqual([]);
  });

  it("image mode, image missing, user builds: .env loses BLACKVAULT_IMAGE only after the start, keeps image mode", async () => {
    const work = cloneWithLines();
    existingInstall(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${REPO}:2026.1.2-abcdef0`]);
    const url = await registry(404);
    const r = await run(work, "y\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
    const c = callLines(r.calls);
    expect(c).toContain("BUILD-IMAGE=[blackvault:local]");
    expect(c).toContain("ENV-IMAGE=[blackvault:local]");
  });

  it("a new install whose .env cannot be written after the start: says so, still waits for health and prints the summary, exits 1", async () => {
    const work = cloneWithLines();
    fs.writeFileSync(path.join(bin, "docker"), fs.readFileSync(path.join(bin, "docker"), "utf8").replace(
      "exit 0\n", 'case "$*" in "compose up"*) chmod 444 .env ;; esac\nexit 0\n'));
    const url = await registry(200);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    fs.chmodSync(path.join(work, ".env"), 0o644);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("ERROR: could not write BLACKVAULT_IMAGE=");
    expect(r.out).toContain("BlackVault is ready!");
    expect(envLines(work).filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
  });

  it("a new install's BLACKVAULT_IMAGE is written only once the image started", async () => {
    const work = cloneWithLines();
    fs.writeFileSync(path.join(bin, "docker"), fs.readFileSync(path.join(bin, "docker"), "utf8").replace(
      "exit 0\n", 'case "$*" in "compose up"*) exit 1 ;; esac\nexit 0\n'));
    const url = await registry(200);
    const r = await run(work, "\n" + INSTALL_ANSWERS, { BV_REGISTRY_URL: url });
    expect(r.code, r.out).not.toBe(0);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
  });

  it.each([
    ["BLACKVAULT_SOURCE", ["BLACKVAULT_SOURCE=$HOME"]],
    ["BLACKVAULT_IMAGE", ["BLACKVAULT_SOURCE=image", "BLACKVAULT_IMAGE=$HOME/x"]],
  ])("an unreadable %s stops before anything is written (no key file created)", async (key, extra) => {
    const work = cloneWithLines();
    const env = existingInstall(work, extra);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain(`${key} in .env could not be read`);
    expect(r.out).toContain("Nothing was changed.");
    expect(envFile(work)).toBe(env);
    expect(fs.existsSync(path.join(work, "secrets/blackvault_encryption_key"))).toBe(false);
    expect(callLines(r.calls).filter((l) => !l.startsWith("compose version"))).toEqual([]);
  });

  it("build mode: starts as before, no pull", async () => {
    const work = cloneWithLines();
    const env = existingInstall(work, ["BLACKVAULT_SOURCE=build"]);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c).toContain("compose up -d");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
  });

  it("build mode with a leftover BLACKVAULT_IMAGE: starts the local build tag, not the published name", async () => {
    const work = cloneWithLines();
    existingInstall(work, ["BLACKVAULT_SOURCE=build", `BLACKVAULT_IMAGE=${REPO}:2026.1.2-abcdef0`]);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    const c = callLines(r.calls);
    expect(c).toContain("compose up -d");
    expect(c).toContain("ENV-IMAGE=[blackvault:local]");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
  });
});

describe("install.sh without git", () => {
  it("ZIP install (no .git) writes build mode", async () => {
    const dir = path.join(tmp, "app");
    copyTree(dir);
    const r = await run(dir, INSTALL_ANSWERS);
    expect(r.code, r.out).toBe(0);
    expect(r.out).not.toContain("Which line");
    const lines = envLines(dir);
    expect(lines).toContain("BLACKVAULT_SOURCE=build");
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_LINE="))).toEqual([]);
    const c = callLines(r.calls);
    expect(c).toContain("compose build");
    expect(c).toContain("compose up -d");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
  });
});
