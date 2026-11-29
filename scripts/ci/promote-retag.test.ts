/**
 * scripts/ci/promote-retag.sh, executed against a stub `docker` (DOCKER=).
 *
 * The property these tests exist for: `:latest` is only ever pointed at the
 * manifest a pinned `<calver>-<sha7>` tag of the project's own image already
 * names, by digest. Any other argument is refused before docker is asked to
 * write anything.
 */
import { spawnSync } from "child_process";
import fs from "fs";
import os from "os";
import path from "path";
import { afterAll, describe, expect, it } from "vitest";

const SCRIPT = path.join(__dirname, "promote-retag.sh");
const IMAGE = "ghcr.io/doomcrewinc/blackvaultarmory";
const PINNED = `${IMAGE}:2026.9.26-81f8b3a`;
const DIGEST = `sha256:${"ab12".repeat(16)}`;
const OTHER_DIGEST = `sha256:${"cd34".repeat(16)}`;

type Env = Record<string, string | undefined>;

const tmpDirs: string[] = [];
afterAll(() => {
  for (const dir of tmpDirs) fs.rmSync(dir, { recursive: true, force: true });
});

/**
 * A stub docker that appends its argv (one line, arguments separated by a
 * unit separator) to $STUB_LOG. `imagetools inspect <ref>` prints a manifest
 * whose digest is $STUB_DIGEST, or $STUB_LATEST_DIGEST for a `:latest` ref;
 * STUB_INSPECT_FAIL=1 makes inspect exit 1.
 */
function stub() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bv-retag-"));
  tmpDirs.push(dir);
  const bin = path.join(dir, "docker");
  fs.writeFileSync(
    bin,
    `#!/usr/bin/env bash
(IFS=$'\\x1f'; printf '%s\\n' "$*") >>"$STUB_LOG"
if [ "$1 $2 $3" = "buildx imagetools inspect" ]; then
  [ "\${STUB_INSPECT_FAIL:-}" = 1 ] && { echo "inspect failed" >&2; exit 1; }
  ref=""
  for a in "$@"; do case "$a" in --*|'{{json .Manifest}}') ;; *) ref="$a" ;; esac; done
  d="$STUB_DIGEST"
  case "$ref" in *:latest) d="\${STUB_LATEST_DIGEST:-$STUB_DIGEST}" ;; esac
  printf '{"mediaType":"application/vnd.oci.image.index.v1+json","digest":"%s","size":1609}\\n' "$d"
fi
exit 0
`,
    { mode: 0o755 },
  );
  return { bin, log: path.join(dir, "log") };
}

function retag(args: string[], env: Env = {}) {
  const s = stub();
  const r = spawnSync("bash", [SCRIPT, ...args], {
    encoding: "utf8",
    env: {
      ...process.env,
      GITHUB_OUTPUT: "",
      BV_IMAGE_REPO: "",
      DOCKER: s.bin,
      STUB_LOG: s.log,
      STUB_DIGEST: DIGEST,
      ...env,
    },
  });
  const calls = fs.existsSync(s.log)
    ? fs.readFileSync(s.log, "utf8").split("\n").filter(Boolean).map((l) => l.split("\x1f"))
    : [];
  return { code: r.status, out: r.stdout, err: r.stderr, calls };
}

const creates = (calls: string[][]) => calls.filter((c) => c.slice(0, 3).join(" ") === "buildx imagetools create");

describe("a pinned ref is re-tagged as latest by digest", () => {
  it("resolves the digest, then makes one create call from it", () => {
    const r = retag([PINNED, DIGEST]);
    expect(r.code).toBe(0);
    expect(r.calls[0]).toEqual(["buildx", "imagetools", "inspect", "--format", "{{json .Manifest}}", PINNED]);
    expect(creates(r.calls)).toEqual([
      ["buildx", "imagetools", "create", "--tag", `${IMAGE}:latest`, `${IMAGE}@${DIGEST}`],
    ]);
    expect(r.out).toContain(DIGEST);
  });

  it("checks afterwards that latest names the same digest", () => {
    const r = retag([PINNED, DIGEST]);
    expect(r.calls.at(-1)).toEqual(["buildx", "imagetools", "inspect", "--format", "{{json .Manifest}}", `${IMAGE}:latest`]);
  });

  it("fails when latest does not name that digest afterwards", () => {
    const r = retag([PINNED, DIGEST], { STUB_LATEST_DIGEST: OTHER_DIGEST });
    expect(r.code).toBe(1);
    expect(r.err).toContain(OTHER_DIGEST);
  });

  it("writes the digest as a step output", () => {
    const s = fs.mkdtempSync(path.join(os.tmpdir(), "bv-retag-out-"));
    tmpDirs.push(s);
    const out = path.join(s, "out");
    fs.writeFileSync(out, "");
    expect(retag([PINNED, DIGEST], { GITHUB_OUTPUT: out }).code).toBe(0);
    expect(fs.readFileSync(out, "utf8")).toContain(`digest=${DIGEST}`);
  });

  it("honours BV_IMAGE_REPO", () => {
    const r = retag(["example.test/x/y:2026.9.26-81f8b3a", DIGEST], { BV_IMAGE_REPO: "example.test/x/y" });
    expect(r.code).toBe(0);
    expect(creates(r.calls)[0].slice(3)).toEqual(["--tag", "example.test/x/y:latest", `example.test/x/y@${DIGEST}`]);
  });
});

describe("anything that is not a pinned ref of this image is refused", () => {
  it.each([
    [`${IMAGE}:develop`],
    [`${IMAGE}:latest`],
    ["ghcr.io/someone/else:2026.9.26-81f8b3a"],
    [`${IMAGE}-evil:2026.9.26-81f8b3a`],
    [`evil.example/${IMAGE}:2026.9.26-81f8b3a`],
    [`${IMAGE}:2026.09.26-81f8b3a`],
    [`${IMAGE}:2026.9.026-81f8b3a`],
    [`${IMAGE}:2026.13.1-81f8b3a`],
    [`${IMAGE}:2026.9.32-81f8b3a`],
    [`${IMAGE}:2026.9.26-81F8B3A`],
    [`${IMAGE}:2026.9.26-81f8b3a0`],
    [`${IMAGE}:2026.9.26-81f8b3`],
    [`${IMAGE}:2026.9.26-81f8b3a\n${IMAGE}:latest`],
    [`${IMAGE}@${DIGEST}`],
    [`${IMAGE}`],
    [""],
  ])("%j: exit 1, docker never called", (ref) => {
    const r = retag([ref, DIGEST]);
    expect(r.code).toBe(1);
    expect(r.calls).toEqual([]);
    expect(r.err).toContain("refusing");
  });

  it("no argument: exit 1, docker never called", () => {
    const r = retag([]);
    expect(r.code).toBe(1);
    expect(r.calls).toEqual([]);
  });

  it("one argument (no expected digest): exit 1, docker never called", () => {
    const r = retag([PINNED]);
    expect(r.code).toBe(1);
    expect(r.calls).toEqual([]);
  });

  it("three arguments: exit 1, docker never called", () => {
    const r = retag([PINNED, DIGEST, DIGEST]);
    expect(r.code).toBe(1);
    expect(r.calls).toEqual([]);
  });

  it.each(["", "sha256:abc", `sha256:${"AB12".repeat(16)}`, `md5:${"0".repeat(64)}`, `${DIGEST}\n${DIGEST}`, PINNED])(
    "expected digest %j: exit 1, docker never called",
    (d) => {
      const r = retag([PINNED, d]);
      expect(r.code).toBe(1);
      expect(r.calls).toEqual([]);
      expect(r.err).toContain("refusing");
    },
  );
});

describe("the tag moved since the gate", () => {
  it("pinned tag now names another digest: exit 1, zero create calls", () => {
    const r = retag([PINNED, OTHER_DIGEST]);
    expect(r.code).toBe(1);
    expect(creates(r.calls)).toEqual([]);
    expect(r.err).toContain(OTHER_DIGEST);
    expect(r.err).toContain(DIGEST);
  });

  it("creates from the expected digest, not from the tag", () => {
    const r = retag([PINNED, DIGEST]);
    expect(creates(r.calls)[0].at(-1)).toBe(`${IMAGE}@${DIGEST}`);
  });
});

describe("an unusable digest stops before the create", () => {
  it("inspect failing: non-zero, no create", () => {
    const r = retag([PINNED, DIGEST], { STUB_INSPECT_FAIL: "1" });
    expect(r.code).not.toBe(0);
    expect(creates(r.calls)).toEqual([]);
  });

  it.each(["", "sha256:abc", "md5:" + "0".repeat(64), `sha256:${"G".repeat(64)}`])(
    "digest %j: exit 1, no create",
    (d) => {
      const r = retag([PINNED, DIGEST], { STUB_DIGEST: d });
      expect(r.code).toBe(1);
      expect(creates(r.calls)).toEqual([]);
    },
  );
});

describe("the workflows never name :latest themselves", () => {
  it("no non-comment workflow line contains :latest", () => {
    const dir = path.join(__dirname, "..", "..", ".github", "workflows");
    for (const f of fs.readdirSync(dir).filter((n) => n.endsWith(".yml"))) {
      const code = fs
        .readFileSync(path.join(dir, f), "utf8")
        .split("\n")
        .filter((l) => !/^\s*#/.test(l));
      expect(code.filter((l) => /:latest\b/.test(l)), f).toEqual([]);
    }
  });
});
