/**
 * docker-compose.yml: the blackvault service runs BLACKVAULT_IMAGE when set
 * and falls back to a local build tag. Uses `docker compose config`, which
 * renders the file and starts nothing.
 */
import { spawnSync } from "child_process";
import fs from "fs";
import os from "os";
import path from "path";
import { afterAll, describe, expect, it } from "vitest";

const ROOT = path.join(__dirname, "..");
const PINNED = "ghcr.io/doomcrewinc/blackvaultarmory:2026.11.28-0109bfb";

const dockerOk =
  spawnSync("timeout", ["30", "docker", "compose", "version"], { encoding: "utf8" }).status === 0;

const scratch = fs.mkdtempSync(path.join(os.tmpdir(), "bv-compose-image-"));
afterAll(() => fs.rmSync(scratch, { recursive: true, force: true }));

/** The parts of a rendered service these tests read. */
type Service = { image?: string; build?: { context?: string } };

/** Renders the compose file with an env file holding `env`; returns the service map. */
function render(name: string, env: string, profile?: string) {
  const envFile = path.join(scratch, `${name}.env`);
  fs.writeFileSync(envFile, env);
  const childEnv: NodeJS.ProcessEnv = { ...process.env };
  delete childEnv.COMPOSE_PROFILES;
  delete childEnv.BLACKVAULT_IMAGE;
  const args = ["30", "docker", "compose", "--env-file", envFile];
  if (profile) args.push("--profile", profile);
  args.push("config", "--format", "json");
  const r = spawnSync("timeout", args, { encoding: "utf8", cwd: ROOT, env: childEnv });
  expect(r.status, r.stderr).toBe(0);
  return JSON.parse(r.stdout).services as Record<string, Service>;
}

describe.skipIf(!dockerOk)("docker-compose.yml image selection", () => {
  it("defaults to the local tag and keeps build", () => {
    const svc = render("none", "").blackvault;
    expect(svc.image).toBe("blackvault:local");
    expect(svc.build?.context).toBe(ROOT);
  });

  it("uses BLACKVAULT_IMAGE when set, still with build", () => {
    const svc = render("pinned", `BLACKVAULT_IMAGE=${PINNED}\n`).blackvault;
    expect(svc.image).toBe(PINNED);
    expect(svc.build?.context).toBe(ROOT);
  });

  it("falls back to the local tag when BLACKVAULT_IMAGE is empty", () => {
    expect(render("empty", "BLACKVAULT_IMAGE=\n").blackvault.image).toBe("blackvault:local");
  });

  it("still renders the postgres profile", () => {
    const services = render("pg", `BLACKVAULT_IMAGE=${PINNED}\nCOMPOSE_PROFILES=postgres\n`, "postgres");
    expect(services.db).toBeDefined();
    expect(services.blackvault.image).toBe(PINNED);
  });
});

describe("docker-compose.yml source", () => {
  it("never uses ${VAR:?} interpolation", () => {
    const code = fs
      .readFileSync(path.join(ROOT, "docker-compose.yml"), "utf8")
      .split("\n")
      .filter((l) => !l.trimStart().startsWith("#"))
      .join("\n");
    expect(code).not.toMatch(/\$\{[A-Z_]+:\?/);
  });
});
