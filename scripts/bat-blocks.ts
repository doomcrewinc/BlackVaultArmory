/**
 * The subroutines install.bat and update.bat share byte for byte, and how a
 * test cuts one out of a file. Imported by scripts/bat-shared-subroutines.test.ts
 * and scripts/bat-image-mode.test.ts, so there is one list and one extractor.
 *
 * A subroutine block is the contiguous `::` comment lines directly above its
 * `:label`, then every line through the last one before the next blank line.
 * That last line must be an unconditional exit (`exit /b N`, `goto :eof`, or
 * a goto back into the routine's own retry loop): without that check, a
 * blank line added inside a subroutine would cut the block short, and a test
 * would go on passing while comparing only a fragment.
 */

/** Published images (mirror scripts/image-ref.sh) and the .env writes they need. */
export const IMAGE_SUBROUTINES = [
  "set_env_value",
  "remove_env_value",
  "line_branch",
  "branch_rev",
  "branch_ready",
  "image_tag",
  "image_published",
  "monotonic_seconds",
  "wait_for_image",
  "pull_or_build",
  "record_image",
] as const;

/** Every subroutine that must be identical in install.bat and update.bat. */
export const SHARED_SUBROUTINES = [
  "valid_public_url",
  "prompt_yes_no",
  "prompt_trusted_proxies",
  "show_setup_token",
  // The field-encryption key (mirrors scripts/encryption-key.sh).
  "ensure_encryption_key",
  "health_status",
  // The .env reader (mirrors scripts/compose-provider.sh) and its callers.
  "env_value",
  "provider_from_env",
  "check_postgres_env",
  ...IMAGE_SUBROUTINES,
] as const;

const TERMINATOR = /^(exit \/b \d+|goto :eof|goto :[A-Za-z_]+_again)$/i;

/** Lines of the text, each WITH its own line ending, so comparisons are byte-exact. */
export function linesOf(text: string): string[] {
  return text.match(/(?:[^\n]*\n|[^\n]+$)/g) ?? [];
}

/** A line without its line ending. */
export const bare = (line: string) => line.replace(/\r?\n$/, "");

/** The block of :label in text (named `name` in errors); throws when it is missing, doubled or cut short. */
export function extractBlock(text: string, name: string, label: string): string {
  const lines = linesOf(text);
  const at = lines.findIndex((l) => bare(l) === `:${label}`);
  if (at === -1) throw new Error(`${name} has no :${label}`);
  if (lines.findIndex((l, i) => i > at && bare(l) === `:${label}`) !== -1) {
    throw new Error(`${name} defines :${label} twice`);
  }
  let start = at;
  while (start > 0 && bare(lines[start - 1]).startsWith("::")) start--;
  let end = at;
  while (end + 1 < lines.length && bare(lines[end + 1]).trim() !== "") end++;
  const last = bare(lines[end]);
  if (!TERMINATOR.test(last)) {
    throw new Error(
      `${name} :${label} block ends on "${last}", not an unconditional exit - ` +
        "a blank line inside the subroutine would make the test compare only part of it",
    );
  }
  return lines.slice(start, end + 1).join("");
}
