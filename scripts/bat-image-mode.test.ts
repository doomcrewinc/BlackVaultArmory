/**
 * install.bat and update.bat in image mode, checked without Windows.
 *
 * cmd.exe is not available where most of this project is developed, so the
 * Windows scenarios (scripts/ci/windows/Test-WindowsInstallers.ps1) run only
 * in CI. This file proves what can be proved from the bytes alone:
 *   - the image subroutines are one copy, byte for byte, in both files;
 *   - update.bat is unchanged where older update.bat copies resume in it by
 *     byte offset (the landing pad, and the byte pad through `git pull`);
 *   - both files are CRLF throughout;
 *   - a line switch is one parenthesised block that ends the old file's run;
 *   - the registry token reaches curl.exe on standard input, never as an
 *     argument;
 *   - the messages shared with install.sh / update.sh say the same thing;
 *   - the tag the Windows harness expects for its fixture commit is the one
 *     scripts/image-ref.sh computes for that commit.
 */
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import { IMAGE_SUBROUTINES, bare, extractBlock, linesOf } from "./bat-blocks";

const ROOT = path.resolve(__dirname, "..");
const raw = (f: string) => fs.readFileSync(path.join(ROOT, f));
const text = (f: string) => raw(f).toString("latin1");
const BAT = { install: text("install.bat"), update: text("update.bat") } as const;
const SH = { install: text("install.sh"), update: text("update.sh"), imageRef: text("scripts/image-ref.sh") } as const;
const PS1 = text("scripts/ci/windows/Test-WindowsInstallers.ps1");

const plain = (t: string) => linesOf(t).map(bare);
const block = (t: string, label: string) => extractBlock(t, "file", label);

describe("the image subroutines are one copy in both .bat files", () => {
  it.each(IMAGE_SUBROUTINES)(":%s is identical in install.bat and update.bat", (label) => {
    const a = block(BAT.install, label);
    expect(a.length).toBeGreaterThan(100);
    expect(block(BAT.update, label), `:${label} differs`).toBe(a);
  });
});

describe("update.bat from its first byte through `git pull` is what older copies resume in", () => {
  // Every older update.bat resumes this file at one of two places: inside the
  // landing pad (the pre-PostgreSQL copy) or at the byte just past `git pull`
  // (every copy since). The bytes through the end of the pad, and the bytes
  // from the two-line byte pad through `git pull`, are those of the update.bat
  // before image installs. What lies between (the preflight) may change, at
  // the same byte and line count (scripts/update-bat-landing-pad.test.ts).
  it("is byte-identical (LF-normalised) to the update.bat before image installs, through the landing pad and from the byte pad through `git pull`", () => {
    const lf = BAT.update.replace(/\r\n/g, "\n");
    const sha = (from: number, to: number) => createHash("sha256").update(Buffer.from(lf.slice(from, to), "latin1")).digest("hex");
    const lines = lf.split("\n");
    let padEnd = 0;
    let at = 0;
    for (const l of lines) {
      at += l.length + 1;
      if (l.length > 10 && /^:+$/.test(l)) padEnd = at;
    }
    const bytePad = lf.indexOf(":: Byte pad (these 2 lines)\n");
    const end = lf.indexOf("\ngit pull\n") + "\ngit pull\n".length;
    expect(padEnd).toBe(2839);
    expect(end).toBe(7123);
    expect(lf.slice(0, end).split("\n")).toHaveLength(147);
    // sha256 of `git show c430787f:update.bat` over the same two ranges.
    expect(sha(0, padEnd)).toBe("116b44b26fa5ef9e9613c63599e75c733871c4578cdf39a47d4b3d9e923f30bb");
    expect(sha(bytePad, end)).toBe("bb4b65365d04d90102998a819eeed7de06b0e08cd7267280736180adb7317ada");
  });

  it("skips the pull only by making the `git rev-parse --git-dir` check above it fail, and undoes that first thing at :rebuild", () => {
    const lines = plain(BAT.update);
    const sub = lines.indexOf(":clear_eol_only_change");
    expect(lines.slice(sub + 1, sub + 3)).toEqual(["call :pull_gate", "if defined BV_SKIP_PULL goto :eof"]);
    const gate = block(BAT.update, "pull_gate").split(/\r\n/);
    // GIT_DIR is set in one place only: the skip path of the gate.
    expect(lines.filter((l) => /^\s*(if defined BV_SAVED_GIT_DIR )?set "GIT_DIR=/.test(l)).map((l) => l.trim())).toEqual([
      'set "GIT_DIR="',
      'if defined BV_SAVED_GIT_DIR set "GIT_DIR=!BV_SAVED_GIT_DIR!"',
      'set "GIT_DIR=!BV_NO_PULL_GIT_DIR!"',
    ]);
    expect(gate).toContain('set "GIT_DIR=!BV_NO_PULL_GIT_DIR!"');
    const rebuild = lines.indexOf(":rebuild");
    const code = lines.slice(rebuild + 1).filter((l) => !l.startsWith("::"));
    expect(code.slice(0, 4)).toEqual([
      'if defined BV_SKIP_PULL if "!GIT_DIR!"=="!BV_NO_PULL_GIT_DIR!" (',
      '  set "GIT_DIR="',
      '  if defined BV_SAVED_GIT_DIR set "GIT_DIR=!BV_SAVED_GIT_DIR!"',
      ")",
    ]);
    // No git command runs between the frozen pull section and that restore.
    const pull = lines.indexOf("git pull");
    expect(lines.slice(pull + 1, rebuild).filter((l) => /^\s*git /.test(l))).toEqual([]);
  });
});

describe("both .bat files are CRLF throughout", () => {
  it.each(["install.bat", "update.bat"])("%s", (f) => {
    const b = raw(f);
    let bareLf = 0;
    for (let i = 0; i < b.length; i++) if (b[i] === 0x0a && (i === 0 || b[i - 1] !== 0x0d)) bareLf++;
    expect(bareLf, `${f}: LF without CR`).toBe(0);
    expect(b.subarray(b.length - 2).toString("latin1")).toBe("\r\n");
    expect(b.toString("latin1").replace(/\r\n/g, "").includes("\r"), `${f}: stray CR`).toBe(false);
  });
});

describe("a line switch never lets cmd.exe read the replaced file", () => {
  it.each([
    ["install", "BLACKVAULT_INSTALL_LINE"],
    ["update", "BLACKVAULT_UPDATE_REEXEC"],
  ] as const)("%s.bat: git switch, the call of the switched-in copy and the exit are one parenthesised block", (f, marker) => {
    const lines = plain(BAT[f]);
    const at = lines.findIndex((l) => /^\s*git switch /.test(l));
    expect(lines.filter((l) => /\bgit switch\b/.test(l) && !l.startsWith("::"))).toHaveLength(1);
    // The block opens on a line of its own just above, and every line in it is indented.
    const open = at - 1;
    expect(lines[open]).toBe("(");
    const close = lines.findIndex((l, i) => i > at && l === ")");
    const inside = lines.slice(open + 1, close);
    for (const l of inside) expect(l.startsWith("  "), `not inside the block: ${l}`).toBe(true);
    // %~nx0, not %~f0: the folder is already the current one, and a ! in a full path would be lost to delayed expansion.
    expect(inside.slice(-2)).toEqual(['  call "%~nx0" %*', "  exit /b !errorlevel!"]);
    expect(plain(BAT[f]).filter((l) => l.includes("%~f0"))).toEqual([]);
    if (f === "update") {
      // The switch and the fast-forward are separate steps, each with its own message.
      const merge = inside.indexOf('  git merge -q --ff-only "!TARGET_REV!"');
      expect(merge).toBeGreaterThan(inside.indexOf('  git switch -q "!LINE_BRANCH!"'));
      expect(inside.slice(merge + 1, merge + 4)).toEqual([
        "  if errorlevel 1 (",
        "    echo ERROR: switched to !LINE_BRANCH!, but could not fast-forward it to origin's copy ^(see above^).",
        "    echo        The next run of update.bat pulls it. Nothing was rebuilt or restarted.",
      ]);
    }
    // The re-exec marker is set before the block (a set inside it is fine too, but it must be there).
    const before = lines.slice(Math.max(0, open - 12), close).join("\n");
    expect(before).toContain(`set "${marker}=`);
  });
});

describe("the registry", () => {
  const sub = () => block(BAT.install, "image_published");

  it("is asked with curl.exe; the token reaches `curl.exe -K <file>` from a BOM-free file, never a command line", () => {
    const s = sub();
    expect(s).toContain(" -K $cfg ");
    expect(s).not.toContain(" -K - ");
    expect(s).toMatch(/\[IO\.File\]::WriteAllText\(\$cfg, \('header = ' \+ \$q \+ 'Authorization: Bearer ' \+ \$token \+ \$q \+ \[char\]10\), \[Text\.UTF8Encoding\]::new\(\$false\)\)/);
    // The file lives in the per-run folder that is removed afterwards.
    expect(s).toContain("$cfg = Join-Path $d 'auth'");
    // The token is never an argument: Bearer appears only in that config file.
    expect(s.match(/Bearer/g)).toHaveLength(1);
    // curl.exe runs only from that PowerShell line, twice: the token request and the manifest request.
    expect(s.match(/& curl\.exe /g)).toHaveLength(2);
    for (const f of ["install", "update"] as const) {
      const direct = plain(BAT[f]).filter((l) => !l.startsWith("::") && /(^|[\s(&|])curl(\.exe)?\s+-/.test(l) && !l.startsWith("powershell "));
      expect(direct, `${f}.bat runs curl outside :image_published`).toEqual([]);
    }
  });

  it("reads JSON with ConvertFrom-Json and needs linux/amd64 and linux/arm64", () => {
    const s = sub();
    const code = s.split("\r\n").filter((l) => !l.startsWith("::")).join("\n");
    expect(code.match(/ConvertFrom-Json/g)).toHaveLength(2);
    expect(s).toContain("($a -contains 'amd64') -and ($a -contains 'arm64')");
    expect(s).toContain("$_.platform.os -eq 'linux'");
  });

  it("names a missing curl.exe or PowerShell before the build-or-stop question", () => {
    const s = block(BAT.install, "pull_or_build");
    expect(s).toContain("where curl.exe >nul 2>&1");
    expect(s).toContain("where powershell.exe >nul 2>&1");
    expect(s).toContain("is not installed. Install it and run this again to use the published image.");
  });
});

describe("text shared with the .sh scripts", () => {
  /** [the .sh line (trimmed), the .bat line (trimmed)] */
  const PAIRS: [keyof typeof SH, keyof typeof BAT, string, string][] = [
    ["install", "install", 'echo "Which line should BlackVault follow?" >&2', "echo Which line should BlackVault follow?"],
    ["install", "install", 'echo "  latest  - tested releases (recommended)" >&2', "echo   latest  - tested releases (recommended)"],
    ["install", "install", 'echo "  develop - every change, as soon as it is merged" >&2', "echo   develop - every change, as soon as it is merged"],
    ["install", "install", '*) echo "  Please answer latest or develop." >&2 ;;', "echo   Please answer latest or develop."],
    ["install", "install", 'echo "ERROR: unknown line \\"$LINE\\": use latest or develop. Nothing was changed."', 'echo ERROR: unknown line "!LINE!": use latest or develop. Nothing was changed.'],
    ["install", "install", 'echo "Note: this checkout is on a detached HEAD; it stays on this commit."', "echo Note: this checkout is on a detached HEAD; it stays on this commit."],
    ["install", "install", 'echo "WARNING: the $LINE line is not ready yet: $LINE_BRANCH has no image installs."', "echo WARNING: the !LINE! line is not ready yet: !LINE_BRANCH! has no image installs."],
    ["install", "install", 'echo "         Staying on $CURRENT_BRANCH and installing its image."', "echo          Staying on !CURRENT_BRANCH! and installing its image."],
    ["install", "install", 'echo "ERROR: this checkout has local changes, so it cannot switch to $LINE_BRANCH."', "echo ERROR: this checkout has local changes, so it cannot switch to !LINE_BRANCH!."],
    ["install", "install", 'echo "ERROR: could not switch to $LINE_BRANCH (see above). Nothing was changed."', "echo ERROR: could not switch to !LINE_BRANCH! ^(see above^). Nothing was changed."],
    ["install", "install", 'echo "Switched to $LINE_BRANCH. Restarting the installer from it..."', "echo Switched to !LINE_BRANCH!. Restarting the installer from it..."],
    ["install", "install", 'echo "ERROR: could not work out the image for this commit. Nothing was changed."', "echo ERROR: could not work out the image for this commit. Nothing was changed."],
    ["install", "install", 'echo "Note: git was not found, so BlackVault will be built from source."', "echo Note: git was not found, so BlackVault will be built from source."],
    ["install", "install", 'echo "ERROR: BlackVault was started, but .env could not be written (see above)."', "if defined ENV_WRITE_FAILED echo ERROR: BlackVault was started, but .env could not be written (see above)."],
    ["update", "update", 'echo "ERROR: unknown line \\"$LINE\\" in BLACKVAULT_LINE (.env): use latest or develop."', 'echo ERROR: unknown line "!LINE!" in BLACKVAULT_LINE (.env): use latest or develop.'],
    ["update", "update", 'echo "Note: this checkout is on a detached HEAD; it is not pulled and stays on this commit."', "echo Note: this checkout is on a detached HEAD; it is not pulled and stays on this commit."],
    ["update", "update", 'echo "Note: this checkout is on a detached HEAD; it stays on this commit (line $LINE)."', "echo Note: this checkout is on a detached HEAD; it stays on this commit (line !LINE!)."],
    ["update", "update", 'echo "         Staying on $CURRENT_BRANCH."', "echo          Staying on !CURRENT_BRANCH!."],
    ["update", "update", 'echo "ERROR: BLACKVAULT_LINE=latest, but master does not contain the version this"', "echo ERROR: BLACKVAULT_LINE=latest, but master does not contain the version this"],
    ["update", "update", 'echo "       start an older version on a database a newer one may have changed."', "echo        start an older version on a database a newer one may have changed."],
    ["update", "update", 'echo "ERROR: the local $LINE_BRANCH branch has commits that origin does not, so"', "echo ERROR: the local !LINE_BRANCH! branch has commits that origin does not, so"],
    ["update", "update", 'echo "       .env is as it was. Nothing was rebuilt or restarted."', "echo        .env is as it was. Nothing was rebuilt or restarted."],
    ["update", "update", 'echo "ERROR: could not write BLACKVAULT_SOURCE=image to .env. Set it by hand."', "echo ERROR: could not write BLACKVAULT_SOURCE=image to .env. Set it by hand."],
    ["update", "update", 'echo "ERROR: BlackVault was updated, but .env could not be written (see above)."', "if defined ENV_WRITE_FAILED echo ERROR: BlackVault was updated, but .env could not be written (see above)."],
    ["update", "update", 'echo "Note: could not write update-history.log."', '(echo !_NOW! !FROM! -^> !TO! !MODE!)>>"update-history.log" || echo Note: could not write update-history.log.'],
    ["install", "install", 'echo "ERROR: .env has BLACKVAULT_SOURCE=image but no BLACKVAULT_IMAGE, there is no local"', "echo ERROR: .env has BLACKVAULT_SOURCE=image but no BLACKVAULT_IMAGE, there is no local"],
    ["install", "install", 'echo "       build to start, and the image for this checkout could not be worked out."', "echo        build to start, and the image for this checkout could not be worked out."],
    ["install", "install", 'echo "No local build to start: using the published image of this checkout."', "echo No local build to start: using the published image of this checkout."],
    ["update", "update", 'echo "ERROR: .env has BLACKVAULT_SOURCE=image, which needs a git checkout, and this"', "echo ERROR: .env has BLACKVAULT_SOURCE=image, which needs a git checkout, and this"],
    ["update", "update", 'echo "       folder is not one (or git was not found). Set BLACKVAULT_SOURCE=build"', "echo        folder is not one (or git was not found). Set BLACKVAULT_SOURCE=build"],
    ["update", "update", 'echo "       and remove the BLACKVAULT_IMAGE line in .env to build from source."', "echo        and remove the BLACKVAULT_IMAGE line in .env to build from source."],
    ["imageRef", "install", 'echo "Stopped. Nothing was started."', "echo Stopped. Nothing was started."],
    ["imageRef", "install", 'echo "Building BlackVault image (this may take a few minutes)..."', "echo Building BlackVault image (this may take a few minutes)..."],
    ["imageRef", "install", 'echo "This build is for this run only: the next update uses the published image again."', "echo This build is for this run only: the next update uses the published image again."],
    ["imageRef", "install", 'echo "Waiting for the image $ref (up to $((wait_s / 60)) minutes)..."', "echo Waiting for the image !_PB_REF! (up to !_PB_MIN! minutes)..."],
    ["imageRef", "install", 'echo "Pulling $ref..."', "echo Pulling !_PB_REF!..."],
    ["imageRef", "install", 'why="Could not pull $ref (see above)."', 'set "_PB_WHY=Could not pull !_PB_REF! (see above)."'],
    ["imageRef", "install", '1) why="The image $ref is not published yet (waited $((wait_s / 60)) minutes)." ;;', 'if "!_PB_RC!"=="1" set "_PB_WHY=The image !_PB_REF! is not published yet (waited !_PB_MIN! minutes)."'],
    ["imageRef", "install", '*) why="Could not check the registry for $ref (see above)." ;;', 'set "_PB_WHY=Could not check the registry for !_PB_REF! (see above)."'],
    ["imageRef", "install", 'echo "ERROR: could not remove BLACKVAULT_IMAGE from .env. Remove that line by hand."', "echo ERROR: could not remove BLACKVAULT_IMAGE from .env. Remove that line by hand."],
    ["imageRef", "install", 'echo "ERROR: could not write BLACKVAULT_IMAGE=$1 to .env. Set it by hand."', "echo ERROR: could not write BLACKVAULT_IMAGE=!_RI_REF! to .env. Set it by hand."],
  ];

  it.each(PAIRS)("%s.sh / %s.bat: %s", (sh, bat, shLine, batLine) => {
    expect(plain(SH[sh]).map((l) => l.trim()), `${sh}: ${shLine}`).toContain(shLine);
    expect(plain(BAT[bat]).map((l) => l.trim()), `${bat}.bat: ${batLine}`).toContain(batLine);
  });

  it("the prompt for a local build is the .sh one, default no", () => {
    expect(SH.imageRef).toContain('prompt_yes_no "Build locally instead?" n');
    const s = block(BAT.install, "pull_or_build");
    expect(s).toContain('set "YN_Q=Build locally instead?"\r\ncall :prompt_yes_no n\r\n');
  });
});

describe("Compose never gets a BLACKVAULT_IMAGE from the console, and starts the pulled image without building", () => {
  it("install.bat clears it with the other keys; update.bat right after :rebuild", () => {
    const inst = plain(BAT.install);
    expect(inst.indexOf('set "BLACKVAULT_IMAGE="')).toBeLessThan(inst.indexOf("call :require_compose"));
    const upd = plain(BAT.update);
    const rebuild = upd.indexOf(":rebuild");
    const clear = upd.indexOf('set "BLACKVAULT_IMAGE="');
    expect(clear).toBeGreaterThan(rebuild);
    expect(clear).toBeLessThan(upd.findIndex((l, i) => i > rebuild && l.includes("%COMPOSE%")));
  });

  it("every start in image mode passes --no-build", () => {
    const inst = plain(BAT.install).filter((l) => l.startsWith("%COMPOSE% up"));
    // Existing install (image mode, then build mode), legacy migration, new install (image mode, then build mode).
    expect(inst).toEqual(["%COMPOSE% up -d --no-build", "%COMPOSE% up -d", "%COMPOSE% up -d", "%COMPOSE% up -d --no-build", "%COMPOSE% up -d"]);
    const upd = plain(BAT.update).filter((l) => l.startsWith("%COMPOSE% up"));
    expect(upd).toEqual(["%COMPOSE% up -d !UP_NO_BUILD!"]);
    expect(plain(BAT.update)).toContain('set "UP_NO_BUILD=--no-build"');
  });
});

describe("a local build is never started or made under a published image's name", () => {
  it("install.bat: image mode with no BLACKVAULT_IMAGE starts the local build only when it exists, else pins HEAD and pulls", () => {
    const lines = plain(BAT.install);
    const at = lines.indexOf("if defined EXISTING_IMAGE goto :existing_pull");
    expect(at).toBeGreaterThan(0);
    expect(lines.slice(at + 1, at + 10)).toEqual([
      'if not "!EXISTING_SOURCE!"=="image" goto :existing_start',
      "docker image inspect blackvault:local >nul 2>&1",
      "if not errorlevel 1 goto :existing_start",
      'set "_HEAD="',
      'if exist ".git" for /f "usebackq delims=" %%H in (`git rev-parse HEAD 2^>nul`) do set "_HEAD=%%H"',
      "if not defined _HEAD goto :existing_no_image",
      "call :image_tag _HEAD",
      "if errorlevel 1 goto :existing_no_image",
      'set "EXISTING_IMAGE=!IMAGE_REF!"',
    ]);
    expect(lines[lines.indexOf(":existing_pull") + 2]).toBe("call :pull_or_build EXISTING_IMAGE");
    const start = lines.indexOf(":existing_start");
    const up = lines.findIndex((l, i) => i > start && l === "%COMPOSE% up -d");
    expect(lines.slice(start, up)).toContain('set "BLACKVAULT_IMAGE=blackvault:local"');
  });

  it("update.bat: build mode builds and starts blackvault:local through this process", () => {
    const lines = plain(BAT.update);
    const done = lines.indexOf(":mode_done");
    const code = lines.slice(done + 1).filter((l) => !l.startsWith("::"));
    expect(code[0]).toBe('if not "!SOURCE!"=="image" set "UP_IMAGE=blackvault:local"');
    const build = lines.indexOf("%COMPOSE% build --pull");
    expect(lines[build - 1]).toBe('set "BLACKVAULT_IMAGE=!UP_IMAGE!"');
    expect(lines.slice(build + 1, build + 4)).toEqual([
      'set "_RB_RC=!errorlevel!"',
      'set "BLACKVAULT_IMAGE="',
      'if not "!_RB_RC!"=="0" goto :compose_failed',
    ]);
    const up = lines.indexOf("%COMPOSE% up -d !UP_NO_BUILD!");
    expect(lines.slice(build, up)).toContain('if defined UP_IMAGE set "BLACKVAULT_IMAGE=!UP_IMAGE!"');
  });
});

describe("tag parity with scripts/image-ref.sh", () => {
  const expected = /\$TagFixtureExpected = "([^"]+)"/.exec(PS1)?.[1];

  it("the Windows harness expects, for its fixture commit, the tag image-ref.sh computes", () => {
    expect(expected).toBe("2026.9.5-a1390e8");
    const env = {
      ...process.env,
      GIT_CONFIG_NOSYSTEM: "1",
      GIT_CONFIG_GLOBAL: os.devNull,
      GIT_AUTHOR_NAME: "ci",
      GIT_AUTHOR_EMAIL: "ci@example.com",
      GIT_COMMITTER_NAME: "ci",
      GIT_COMMITTER_EMAIL: "ci@example.com",
      GIT_AUTHOR_DATE: "2026-09-06T01:30:00+02:00",
      GIT_COMMITTER_DATE: "2026-09-06T01:30:00+02:00",
    };
    // The same values the harness uses (its New-TagFixture).
    expect(PS1).toContain('"GIT_COMMITTER_DATE" = "2026-09-06T01:30:00+02:00"');
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "bv-tag-fixture-"));
    try {
      const run = (cmd: string, args: string[]) => {
        const r = spawnSync(cmd, args, { cwd: dir, env, encoding: "utf8" });
        if (r.status !== 0) throw new Error(`${cmd} ${args.join(" ")}: ${r.stderr}`);
        return r.stdout.trim();
      };
      run("git", ["init", "-q"]);
      const commit = run("git", ["commit-tree", "4b825dc642cb6eb9a060e54bf8d69288fbee4904", "-m", "tag fixture"]);
      const tag = run("bash", ["-c", '. "$1"; bv_image_tag "$2"', "bash", path.join(ROOT, "scripts/image-ref.sh"), commit]);
      expect(tag).toBe(expected);
      // The commit's own date is the 6th; only a UTC reading gives the 5th.
      expect(run("git", ["show", "-s", "--format=%cd", "--date=format:%Y-%m-%d", commit])).toBe("2026-09-06");
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  it(":image_tag reads the commit time as seconds (%ct) and turns it into a UTC date in PowerShell", () => {
    const s = block(BAT.install, "image_tag");
    expect(s).toContain('git log -1 "--format=%%H %%ct" "!_IT_REV!" --');
    expect(s).toContain("[DateTimeOffset]::FromUnixTimeSeconds([long]$env:BV_IT_CT).UtcDateTime");
    expect(s).not.toContain("format-local");
  });
});

describe("the Windows scenarios mirror the .sh tests", () => {
  const scenarios = [...PS1.matchAll(/^Write-Scenario "([^"]+)"/gm)].map((m) => m[1]);
  const NAMES = [
    "install.bat - fresh git install defaults to image mode on latest",
    "install.bat - develop answer checks out develop and pins its HEAD",
    "install.bat - an answer that is not a line is asked again",
    "install.bat - a dirty tree is not switched: stops, nothing written",
    "install.bat - image missing, user declines build: nothing started",
    "install.bat - image missing, user accepts build: built locally for this run, image mode kept, no image key",
    "install.bat - registry cannot be checked: says so, and asks the same question",
    "install.bat - a BLACKVAULT_IMAGE set in the console does not reach Compose",
    "install.bat - a line whose branch has no image-ref.sh is not switched to: stays, pins the current HEAD, warns",
    "install.bat - detached HEAD: no branch switch, pins HEAD, still writes the line",
    "install.bat - git missing: builds from source",
    "install.bat - existing .env keeps its mode",
    "install.bat over an existing install - image mode: pulls BLACKVAULT_IMAGE and starts it without building",
    "install.bat over an existing install - image mode without BLACKVAULT_IMAGE (the last update built locally): starts that build, no pull",
    "install.bat over an existing install - image mode without BLACKVAULT_IMAGE and no local build: pins HEAD, pulls it, starts it without building",
    "install.bat over an existing install - image mode without BLACKVAULT_IMAGE, no local build, image missing, build declined: nothing built or started",
    "install.bat over an existing install - image mode, image missing, user builds: .env loses BLACKVAULT_IMAGE only after the start, keeps image mode",
    "install.bat - a new install whose .env cannot be written after the start: says so, still waits for health and prints the summary, exits 1",
    "install.bat - ZIP install (no .git) writes build mode",
    "update.bat - build mode unchanged: builds with --pull, starts with up -d, .env byte-identical, history records build@sha",
    "update.bat - a BLACKVAULT_IMAGE left in .env does not name the local build: build and up get blackvault:local",
    "update.bat - an unknown option stops: nothing rebuilt or restarted",
    "update.bat - image mode pins the pulled HEAD: BLACKVAULT_IMAGE rewritten, pulled, started without building",
    "update.bat - history line records from and to",
    "update.bat - develop->latest refused while master lacks HEAD: branch, .env and container untouched",
    "update.bat - develop->latest allowed once master contains HEAD",
    "update.bat - latest->develop allowed: switches, restarts from the switched-in update.bat, pins develop's HEAD",
    "update.bat - a line whose branch has no image-ref.sh is not switched to: stays, warns, updates the current branch",
    "update.bat - a switch with local changes stops: nothing changed",
    "update.bat - detached HEAD: not pulled, no branch switch, pins HEAD",
    "update.bat - an unknown BLACKVAULT_LINE stops before the pull: nothing changed",
    "update.bat - missing image, user stops: nothing changed (no snapshot, no up, .env byte-identical)",
    "update.bat - missing image, user builds: builds for this update only, keeps image mode, records build-fallback",
    "update.bat - a BLACKVAULT_IMAGE set in the console does not reach Compose",
    "update.bat - an unreadable BLACKVAULT_IMAGE stops before the pull: nothing changed",
    "update.bat - image mode, .env cannot be written after the start: says so, still waits for health, prints the summary, writes history, exits 1",
    "update.bat - --use-images on a git install switches to image mode",
    "update.bat - --use-images on a ZIP install refuses: exit 1, names git clone, nothing changed",
    ":image_tag (install.bat's own copy, run on cmd.exe) - tag parity with image-ref.sh for the fixture commit",
  ];
  it.each(NAMES)("%s", (name) => {
    expect(scenarios).toContain(name);
  });
});
