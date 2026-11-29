/**
 * scripts/ci/promote-seed.sh reads the item kinds out of src/lib/photos/owner.ts
 * as text (it seeds a running app over HTTP and cannot import TypeScript).
 * This pins that reading to the registry itself: if owner.ts is reformatted
 * so the line no longer parses, or a kind is added, the shell script must
 * list exactly what the app lists, in the same order.
 */
import { spawnSync } from "child_process";
import path from "path";
import { describe, expect, it } from "vitest";
import { PHOTO_ENTITY_TYPES } from "@/lib/photos/owner";

const SCRIPT = path.join(__dirname, "promote-seed.sh");
const REGISTRY = path.join(__dirname, "..", "..", "src", "lib", "photos", "owner.ts");

describe("promote-seed.sh --kinds", () => {
  it("lists exactly PHOTO_ENTITY_TYPES, in order", () => {
    const r = spawnSync("bash", [SCRIPT, "--kinds", REGISTRY], { encoding: "utf8" });
    expect(r.stderr).toBe("");
    expect(r.status).toBe(0);
    expect(r.stdout.trim().split("\n")).toEqual([...PHOTO_ENTITY_TYPES]);
  });

  it("refuses a file without the list", () => {
    const r = spawnSync("bash", [SCRIPT, "--kinds", __filename], { encoding: "utf8" });
    expect(r.status).toBe(1);
    expect(r.stdout).toContain("no PHOTO_ENTITY_TYPES list");
  });
});
