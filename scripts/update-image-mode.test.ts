/**
 * update.sh and image mode: after its pull, update.sh follows the line in
 * .env (latest = master, develop = develop), pins BLACKVAULT_IMAGE to the
 * checked-out commit and pulls that image instead of building, waits when it
 * is not published yet, and appends the from/to versions of every completed
 * update to update-history.log. `--use-images` moves a build-mode git install
 * to image mode. Build mode (no BLACKVAULT_SOURCE) behaves as before.
 *
 * Docker is a stub on PATH that logs every call. The registry is a local
 * http server reached through BV_REGISTRY_URL, so update.sh runs
 * asynchronously (a blocking spawn would starve the server). The install is
 * a clone of a local bare repository holding master and develop; `advance`
 * adds a commit to one of them, as a merge on GitHub would.
 */
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { afterEach, beforeEach, describe, expect, it } from "vitest";

const ROOT = path.resolve(__dirname, "..");
const REPO = "ghcr.io/doomcrewinc/blackvaultarmory";
const OLD_REF = `${REPO}:2026.11.1-aaaaaaa`;

/** The tree an install has (as in installers-encryption.test.ts). */
const TREE = [
  "install.sh",
  "update.sh",
  "docker-compose.yml",
  "secrets/.gitignore",
  "scripts/compose-provider.sh",
  "scripts/backup-common.sh",
  "scripts/snapshot-restore.sh",
  "scripts/public-url-prompts.sh",
  "scripts/setup-token.sh",
  "scripts/encryption-key.sh",
  "scripts/db-snapshot.sh",
  "scripts/uploads-snapshot.sh",
  "scripts/image-ref.sh",
];

let tmp: string;
let bin: string;
let calls: string;
let seed: string;
let bare: string;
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
 * A bare origin whose master holds this tree and whose develop is one commit
 * further. Its HEAD is develop, as on GitHub, so a clone starts on develop.
 * Returns the clone.
 */
function cloneWithLines({ masterWithoutImageRef = false } = {}): string {
  seed = path.join(tmp, "seed");
  fs.mkdirSync(seed);
  git(seed, "init", "-q", "-b", "master");
  copyTree(seed);
  // A master from before image installs: no scripts/image-ref.sh.
  if (masterWithoutImageRef) fs.rmSync(path.join(seed, "scripts/image-ref.sh"));
  git(seed, "add", "-A");
  git(seed, "commit", "-q", "-m", "master");
  git(seed, "switch", "-q", "-c", "develop");
  copyTree(seed);
  fs.writeFileSync(path.join(seed, "develop.txt"), "develop 1\n");
  git(seed, "add", "-A");
  git(seed, "commit", "-q", "-m", "develop");
  bare = path.join(tmp, "origin.git");
  git(tmp, "init", "-q", "--bare", bare);
  git(seed, "push", "-q", bare, "master", "develop");
  git(bare, "symbolic-ref", "HEAD", "refs/heads/develop");
  const work = path.join(tmp, "work");
  git(tmp, "clone", "-q", bare, work);
  return work;
}

/** One more commit on origin's `branch` (a file change only: update.sh itself is unchanged). */
function advance(branch: string) {
  git(seed, "switch", "-q", branch);
  fs.appendFileSync(path.join(seed, `${branch}.txt`), `${branch} ${Date.now()}\n`);
  git(seed, "add", "-A");
  git(seed, "commit", "-q", "-m", `${branch} advanced`);
  git(seed, "push", "-q", bare, branch);
}

/** <calver>-<sha7> of a commit, computed here from its UTC commit time. */
function tagOf(dir: string, rev: string) {
  const sha = git(dir, "rev-parse", rev);
  const d = new Date(Number(git(dir, "show", "-s", "--format=%ct", sha)) * 1000);
  return `${d.getUTCFullYear()}.${d.getUTCMonth() + 1}.${d.getUTCDate()}-${sha.slice(0, 7)}`;
}

function writeStub() {
  fs.writeFileSync(
    path.join(bin, "docker"),
    `#!/bin/bash
echo "$*" >> "${calls}"
case "$*" in
  "compose up"*) echo "ENV-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}"; [ -z "\${BV_STUB_LOCK_ENV_ON_UP:-}" ] || chmod 444 .env ;;
  "compose pull"*) echo "PULL-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
  "compose build"*) echo "BUILD-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
  "compose run"*) echo "RUN-IMAGE=[\${BLACKVAULT_IMAGE:-}]" >> "${calls}" ;;
esac
if [ -n "\${BV_STUB_FAIL_ON:-}" ]; then
  case " $* " in *" $BV_STUB_FAIL_ON "*) echo "[stub] failing on purpose: $*" >&2; exit 1 ;; esac
fi
case "$*" in
  "compose version --short") echo 2.30.1 ;;
  "compose ps -a -q blackvault") echo bvapp0000001 ;;
  # BV_STUB_HEALTH: the app container's "<state> <health>", as docker inspect reads it.
  "inspect --format "*) echo "\${BV_STUB_HEALTH-running healthy} False" ;;
  # As Compose resolves the image: the environment's BLACKVAULT_IMAGE, else
  # the compose file's default (.env holds none in these installs).
  "compose config --images"*) echo "\${BLACKVAULT_IMAGE:-blackvault:local}" ;;
  # BV_STUB_ABSENT_IMAGE: an image this host does not have.
  "image inspect \${BV_STUB_ABSENT_IMAGE:-}") exit 1 ;;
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

function run(dir: string, input: string, env: Record<string, string> = {}, args: string[] = []) {
  return new Promise<{ code: number | null; out: string; calls: string }>((resolve) => {
    const child = spawn("bash", ["update.sh", ...args], {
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
    child.stdin.end(input);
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

/** A configured SQLite install in `dir`, with `extra` lines in its .env. Returns the .env text. */
function install(dir: string, extra: string[], { eol = "\n", bom = false } = {}) {
  fs.mkdirSync(path.join(dir, "data/db"), { recursive: true });
  fs.writeFileSync(path.join(dir, "data/db/vault.db"), "SQLite format 3\0");
  const env = (bom ? "\uFEFF" : "") + [
    ...extra,
    `DATA_DIR=${dir}/data`, "PORT=3000", "BLACKVAULT_DB_PROVIDER=sqlite",
    "BLACKVAULT_PUBLIC_URL=https://vault.example.com", "BLACKVAULT_TRUSTED_PROXIES=", "BLACKVAULT_DIRECT_ACCESS_INITIAL=on", "",
  ].join(eol);
  fs.writeFileSync(path.join(dir, ".env"), env);
  // The key exists already, so no run here creates one.
  fs.writeFileSync(path.join(dir, "secrets/blackvault_encryption_key"), "ab".repeat(32) + "\n", { mode: 0o600 });
  return env;
}

/** BLACKVAULT_IMAGE as update.sh's own .env reader sees it. */
function envValue(dir: string, key: string) {
  const r = spawnSync("bash", ["-c", '. scripts/compose-provider.sh; env_value "$1"', "bash", key], { cwd: dir, encoding: "utf8" });
  return r.stdout.replace(/\n$/, "");
}

const envFile = (dir: string) => fs.readFileSync(path.join(dir, ".env"), "utf8");
const envLines = (dir: string) => envFile(dir).split("\n");
const callLines = (c: string) => c.split("\n").filter(Boolean);
const branchOf = (dir: string) => git(dir, "rev-parse", "--abbrev-ref", "HEAD");
const historyPath = (dir: string) => path.join(dir, "update-history.log");
const history = (dir: string) => (fs.existsSync(historyPath(dir)) ? fs.readFileSync(historyPath(dir), "utf8") : "");
/** Calls that change or start something (everything but version and ps queries). */
const actions = (c: string) => callLines(c).filter((l) => /^compose (build|pull|up|stop|start|run)/.test(l));
const ISO = "\\d{4}-\\d\\d-\\d\\dT\\d\\d:\\d\\d:\\d\\dZ";

beforeEach(() => {
  tmp = fs.mkdtempSync(path.join(os.tmpdir(), "bv-upd-image-"));
  bin = path.join(tmp, "bin");
  fs.mkdirSync(bin);
  calls = path.join(bin, "docker.calls");
  writeStub();
  fs.writeFileSync(path.join(tmp, "gitconfig"), "[init]\n\tdefaultBranch = main\n[pull]\n\trebase = false\n");
});
afterEach(async () => {
  if (server) await new Promise((r) => server!.close(r));
  server = undefined;
  fs.rmSync(tmp, { recursive: true, force: true });
});

describe("update.sh in build mode", () => {
  it("build mode unchanged: builds with --pull, starts with up -d, .env byte-identical, history records build@sha", async () => {
    const work = cloneWithLines();
    const env = install(work, []);
    const before = git(work, "rev-parse", "HEAD").slice(0, 7);
    advance("develop");
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    expect(branchOf(work)).toBe("develop");
    const after = git(work, "rev-parse", "HEAD").slice(0, 7);
    expect(after).not.toBe(before);
    const c = callLines(r.calls);
    expect(c).toContain("compose build --pull");
    expect(c).toContain("compose up -d");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
    expect(c).not.toContain("compose up -d --no-build");
    expect(history(work)).toMatch(new RegExp(`^${ISO} build@${before} -> build@${after} build\n$`));
    expect(r.out).toContain(`build@${before} -> build@${after}`);
  });

  it("a BLACKVAULT_IMAGE left in .env does not name the local build: build and up get blackvault:local", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_SOURCE=build", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const r = await run(work, "");
    expect(r.code, r.out).toBe(0);
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c[c.indexOf("compose build --pull") + 1]).toBe("BUILD-IMAGE=[blackvault:local]");
    expect(c[c.indexOf("compose up -d") + 1]).toBe("ENV-IMAGE=[blackvault:local]");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
    expect(c.join("\n")).not.toContain(OLD_REF);
  });

  it("image mode on a folder that is not a git checkout: says to set build mode and remove BLACKVAULT_IMAGE, nothing changed", async () => {
    const dir = path.join(tmp, "app");
    copyTree(dir);
    const env = install(dir, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const r = await run(dir, "");
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("Set BLACKVAULT_SOURCE=build");
    expect(r.out).toContain("and remove the BLACKVAULT_IMAGE line in .env to build from source.");
    expect(envFile(dir)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
  });

  it("absent BLACKVAULT_LINE stays on the checked-out branch", async () => {
    const work = cloneWithLines();
    git(work, "switch", "-q", "master");
    install(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("master");
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "master")}`);
  });

  it("entered as the re-run of an OLD update.sh (REEXEC set, no BV_UPDATE_FROM_SHA): build flow unchanged, from = ORIG_HEAD", async () => {
    const work = cloneWithLines();
    const env = install(work, []);
    const before = git(work, "rev-parse", "HEAD").slice(0, 7);
    advance("develop");
    // What the old script did before it exec'd this one: its own pull.
    git(work, "pull", "-q");
    const after = git(work, "rev-parse", "HEAD").slice(0, 7);
    expect(after).not.toBe(before);
    const r = await run(work, "", { BLACKVAULT_UPDATE_REEXEC: "1" });
    expect(r.code, r.out).toBe(0);
    expect(r.out).toContain("Running the updated update.sh.");
    expect(envFile(work)).toBe(env);
    const c = callLines(r.calls);
    expect(c).toContain("compose build --pull");
    expect(c).toContain("compose up -d");
    expect(c.filter((l) => l.startsWith("compose pull"))).toEqual([]);
    expect(history(work)).toMatch(new RegExp(`^${ISO} build@${before} -> build@${after} build\n$`));
  });

  it("an unknown option stops before anything is done", async () => {
    const work = cloneWithLines();
    const env = install(work, []);
    const r = await run(work, "", {}, ["--use-image"]);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("--use-image");
    expect(envFile(work)).toBe(env);
    expect(callLines(r.calls)).toEqual([]);
  });
});

describe("update.sh in image mode", () => {
  it("image mode pins the pulled HEAD: BLACKVAULT_IMAGE rewritten, pulled, started without building", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(git(work, "rev-parse", "HEAD")).toBe(git(bare, "rev-parse", "develop"));
    const lines = envLines(work);
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toHaveLength(1);
    const c = callLines(r.calls);
    expect(c).toContain("compose pull blackvault");
    expect(c).toContain("compose up -d --no-build");
    expect(c.filter((l) => l.startsWith("compose build"))).toEqual([]);
    // Pulled before the snapshot stops the app; started after it.
    expect(c.indexOf("compose pull blackvault")).toBeLessThan(c.indexOf("compose stop blackvault"));
    expect(c.indexOf("compose stop blackvault")).toBeLessThan(c.indexOf("compose up -d --no-build"));
    const ref = `${REPO}:${tagOf(work, "HEAD")}`;
    expect(c).toContain(`PULL-IMAGE=[${ref}]`);
    expect(c).toContain(`ENV-IMAGE=[${ref}]`);
  });

  it("history line records from and to", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    const to = tagOf(work, "HEAD");
    expect(history(work)).toMatch(new RegExp(`^${ISO} 2026\\.11\\.1-aaaaaaa -> ${to.replace(/\./g, "\\.")} image\n$`));
    expect(r.out).toContain(`2026.11.1-aaaaaaa -> ${to}`);
    // A second update appends.
    advance("develop");
    const again = await run(work, "", { BV_REGISTRY_URL: url });
    expect(again.code, again.out).toBe(0);
    const h = history(work).split("\n").filter(Boolean);
    expect(h).toHaveLength(2);
    expect(h[1]).toMatch(new RegExp(`^${ISO} ${to.replace(/\./g, "\\.")} -> ${tagOf(work, "HEAD").replace(/\./g, "\\.")} image$`));
  });

  it("an update that does not become healthy writes no history line", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BV_STUB_HEALTH: "exited none" });
    expect(r.code, r.out).toBe(1);
    expect(callLines(r.calls)).toContain("compose up -d --no-build");
    expect(r.out).toContain("has exited");
    expect(fs.existsSync(historyPath(work))).toBe(false);
  }, 30_000); // three failed health polls, 2 s apart

  it("develop→latest refused while master lacks HEAD: branch, .env and container untouched", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_LINE=latest", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("next promotion");
    expect(branchOf(work)).toBe("develop");
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
    expect(fs.existsSync(historyPath(work))).toBe(false);
  });

  it("develop→latest allowed once master contains HEAD", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_LINE=latest", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    // A promotion: master is fast-forwarded to develop, then gains a commit.
    git(seed, "switch", "-q", "master");
    git(seed, "merge", "-q", "--ff-only", "develop");
    git(seed, "push", "-q", bare, "master");
    advance("master");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("master");
    expect(git(work, "rev-parse", "HEAD")).toBe(git(bare, "rev-parse", "master"));
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
  });

  it("develop→latest allowed when master contains the running version, though develop has moved on", async () => {
    const work = cloneWithLines();
    const running = git(work, "rev-parse", "HEAD");
    install(work, ["BLACKVAULT_LINE=latest", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${REPO}:${tagOf(work, running)}`]);
    // A promotion of the running commit, then develop gains a commit: the
    // pull moves this checkout past master, but what runs is on master.
    git(seed, "switch", "-q", "master");
    git(seed, "merge", "-q", "--ff-only", "develop");
    git(seed, "push", "-q", bare, "master");
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("master");
    expect(git(work, "rev-parse", "HEAD")).toBe(running);
  });

  it("latest→develop allowed: switches, restarts from the switched-in update.sh, pins develop's HEAD", async () => {
    const work = cloneWithLines();
    git(work, "switch", "-q", "master");
    install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("develop");
    expect(git(work, "rev-parse", "HEAD")).toBe(git(bare, "rev-parse", "develop"));
    expect(r.out).toContain("Running the updated update.sh.");
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
    expect(callLines(r.calls).filter((l) => l === "compose up -d --no-build")).toHaveLength(1);
  });

  it("a line whose branch has no image-ref.sh is not switched to: stays, warns, updates the current branch", async () => {
    const work = cloneWithLines({ masterWithoutImageRef: true });
    install(work, ["BLACKVAULT_LINE=latest", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(r.out).toContain("WARNING: the latest line is not ready yet");
    expect(r.out).not.toContain("next promotion");
    expect(branchOf(work)).toBe("develop");
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
  });

  it("a switch with local changes stops: nothing changed", async () => {
    const work = cloneWithLines();
    git(work, "switch", "-q", "master");
    const env = install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    fs.appendFileSync(path.join(work, "docker-compose.yml"), "# local edit\n");
    const r = await run(work, "");
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("local changes");
    expect(branchOf(work)).toBe("master");
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
  });

  it("detached HEAD: no branch switch, pins HEAD", async () => {
    const work = cloneWithLines();
    const detached = git(work, "rev-parse", "origin/master");
    git(work, "checkout", "-q", "--detach", detached);
    install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(git(work, "rev-parse", "HEAD")).toBe(detached);
    expect(r.out).toContain("detached");
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, detached)}`);
  });

  it("an unknown BLACKVAULT_LINE stops: nothing changed", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_LINE=stable", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const r = await run(work, "");
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain('unknown line "stable"');
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
  });

  it("missing image, user stops: nothing changed (no snapshot, no up, .env byte-identical)", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(404);
    const r = await run(work, "n\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("is not published yet");
    expect(r.out).toContain("Nothing was started.");
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
    expect(fs.existsSync(path.join(work, "backups"))).toBe(false);
    expect(fs.existsSync(historyPath(work))).toBe(false);
  });

  it("missing image, user builds: builds for this update only, keeps image mode, records build-fallback", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(404);
    const r = await run(work, "y\n", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_SOURCE="))).toHaveLength(1);
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_IMAGE="))).toEqual([]);
    const c = callLines(r.calls);
    expect(c).toContain("compose build");
    expect(c).toContain("BUILD-IMAGE=[blackvault:local]");
    expect(c).toContain("compose up -d --no-build");
    expect(c).toContain("ENV-IMAGE=[blackvault:local]");
    expect(c.indexOf("compose build")).toBeLessThan(c.indexOf("compose stop blackvault"));
    const sha7 = git(work, "rev-parse", "HEAD").slice(0, 7);
    expect(history(work)).toMatch(new RegExp(`^${ISO} 2026\\.11\\.1-aaaaaaa -> build@${sha7} build-fallback\n$`));

    // The next update pins and pulls again.
    advance("develop");
    fs.rmSync(calls);
    server!.close();
    server = undefined;
    const url2 = await registry(200);
    const next = await run(work, "", { BV_REGISTRY_URL: url2 });
    expect(next.code, next.out).toBe(0);
    expect(callLines(next.calls)).toContain("compose pull blackvault");
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
    expect(history(work).split("\n").filter(Boolean)[1]).toMatch(new RegExp(` build@${sha7} -> .* image$`));
  });

  it.each([
    ["the key step", { BV_STUB_FAIL_ON: "__never__" }, "BLACKVAULT_ENCRYPTION_KEY=abc123"],
    ["the snapshot", { BV_STUB_FAIL_ON: "stop" }, ""],
  ])("%s fails after the image was pulled: .env still names the running image", async (_name, stubEnv, extraLine) => {
    const work = cloneWithLines();
    const extra = ["BLACKVAULT_LINE=develop", "BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`];
    if (extraLine) extra.push(extraLine);
    const env = install(work, extra);
    if (extraLine) fs.rmSync(path.join(work, "secrets/blackvault_encryption_key"));
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, ...stubEnv });
    expect(r.code, r.out).toBe(1);
    expect(callLines(r.calls)).toContain("compose pull blackvault");
    expect(callLines(r.calls).filter((l) => l.startsWith("compose up"))).toEqual([]);
    expect(envFile(work)).toBe(env);
    expect(fs.existsSync(historyPath(work))).toBe(false);
  });

  it("a BLACKVAULT_IMAGE exported in the shell does not reach Compose", async () => {
    const work = cloneWithLines();
    install(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BLACKVAULT_IMAGE: "evil.example/x:1" });
    expect(r.code, r.out).toBe(0);
    expect(r.calls).not.toContain("evil.example");
    expect(r.calls).toContain(`ENV-IMAGE=[${REPO}:${tagOf(work, "HEAD")}]`);
  });

  it("new keys read through env_value with CRLF/BOM/quotes", async () => {
    const work = cloneWithLines();
    git(work, "switch", "-q", "master");
    install(work, ['BLACKVAULT_SOURCE="image"', "BLACKVAULT_LINE='develop'", `BLACKVAULT_IMAGE="${OLD_REF}"`], { eol: "\r\n", bom: true });
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url });
    expect(r.code, r.out).toBe(0);
    expect(branchOf(work)).toBe("develop");
    expect(envValue(work, "BLACKVAULT_IMAGE")).toBe(`${REPO}:${tagOf(work, "HEAD")}`);
    expect(envValue(work, "BLACKVAULT_SOURCE")).toBe("image");
    expect(callLines(r.calls)).toContain("compose pull blackvault");
    expect(history(work)).toContain("2026.11.1-aaaaaaa -> ");
  });

  it("an unreadable BLACKVAULT_IMAGE stops before the pull: nothing changed", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_SOURCE=image", "BLACKVAULT_IMAGE=$HOME/x"]);
    advance("develop");
    const head = git(work, "rev-parse", "HEAD");
    const r = await run(work, "");
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("BLACKVAULT_IMAGE in .env could not be read");
    expect(git(work, "rev-parse", "HEAD")).toBe(head);
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
  });
});

describe("update.sh: .env cannot be written after the start", () => {
  it("image mode: says so, still waits for health, prints the summary, writes history, exits 1", async () => {
    const work = cloneWithLines();
    const env = install(work, ["BLACKVAULT_SOURCE=image", `BLACKVAULT_IMAGE=${OLD_REF}`]);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BV_STUB_LOCK_ENV_ON_UP: "1" });
    fs.chmodSync(path.join(work, ".env"), 0o644);
    expect(r.code, r.out).toBe(1);
    const ref = `${REPO}:${tagOf(work, "HEAD")}`;
    expect(r.out).toContain(`ERROR: could not write BLACKVAULT_IMAGE=${ref} to .env`);
    expect(r.out).toContain("Update complete.");
    expect(callLines(r.calls).filter((l) => l.startsWith("compose ps")).length).toBeGreaterThan(0);
    expect(history(work)).toContain(`2026.11.1-aaaaaaa -> ${tagOf(work, "HEAD")} image`);
    expect(envFile(work)).toBe(env);
  });

  it("--use-images: the BLACKVAULT_SOURCE write is still tried, and reported", async () => {
    const work = cloneWithLines();
    install(work, []);
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BV_STUB_LOCK_ENV_ON_UP: "1" }, ["--use-images"]);
    fs.chmodSync(path.join(work, ".env"), 0o644);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("ERROR: could not write BLACKVAULT_IMAGE=");
    expect(r.out).toContain("ERROR: could not write BLACKVAULT_SOURCE=image to .env");
    expect(r.out).toContain("Update complete.");
    expect(history(work)).toMatch(/ image\n$/);
  });
});

describe("update.sh --use-images", () => {
  it("--use-images on a git install switches to image mode", async () => {
    const work = cloneWithLines();
    install(work, []);
    const before = git(work, "rev-parse", "HEAD").slice(0, 7);
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url }, ["--use-images"]);
    expect(r.code, r.out).toBe(0);
    const lines = envLines(work);
    expect(lines).toContain("BLACKVAULT_SOURCE=image");
    expect(lines).toContain(`BLACKVAULT_IMAGE=${REPO}:${tagOf(work, "HEAD")}`);
    expect(lines.filter((l) => l.startsWith("BLACKVAULT_LINE="))).toEqual([]);
    const c = callLines(r.calls);
    expect(c).toContain("compose pull blackvault");
    expect(c).toContain("compose up -d --no-build");
    expect(c.filter((l) => l.startsWith("compose build"))).toEqual([]);
    expect(history(work)).toMatch(new RegExp(`^${ISO} build@${before} -> ${tagOf(work, "HEAD").replace(/\./g, "\\.")} image\n$`));
  });

  it("--use-images on an install built before image mode: the uploads snapshot runs in the pulled image, not the absent blackvault:local", async () => {
    const work = cloneWithLines();
    install(work, []);
    // Built by an older compose file, the local image has another name, so
    // blackvault:local does not exist here; the uploads folder has a file.
    fs.mkdirSync(path.join(work, "data/uploads"), { recursive: true });
    fs.writeFileSync(path.join(work, "data/uploads/a.bin"), "x");
    advance("develop");
    const url = await registry(200);
    const r = await run(work, "", { BV_REGISTRY_URL: url, BV_STUB_ABSENT_IMAGE: "blackvault:local" }, ["--use-images"]);
    expect(r.code, r.out).toBe(0);
    const ref = `${REPO}:${tagOf(work, "HEAD")}`;
    expect(r.out).not.toContain("does not exist yet");
    const c = callLines(r.calls);
    expect(c.filter((l) => l.startsWith("RUN-IMAGE="))).toEqual([`RUN-IMAGE=[${ref}]`]);
    expect(envLines(work)).toContain(`BLACKVAULT_IMAGE=${ref}`);
  });

  it("--use-images, image missing, user stops: .env byte-identical (still build mode)", async () => {
    const work = cloneWithLines();
    const env = install(work, []);
    const url = await registry(404);
    const r = await run(work, "n\n", { BV_REGISTRY_URL: url }, ["--use-images"]);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("is not published yet");
    expect(r.out).toContain(".env is as it was.");
    expect(envFile(work)).toBe(env);
    expect(actions(r.calls)).toEqual([]);
  });

  it("--use-images on a ZIP install refuses: exit 1, names git clone, nothing changed", async () => {
    const dir = path.join(tmp, "app");
    copyTree(dir);
    const env = install(dir, []);
    const r = await run(dir, "", {}, ["--use-images"]);
    expect(r.code, r.out).toBe(1);
    expect(r.out).toContain("git clone");
    expect(envFile(dir)).toBe(env);
    expect(callLines(r.calls)).toEqual([]);
  });
});
