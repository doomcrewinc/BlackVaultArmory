import { describe, expect, it } from "vitest";
import { AUDIT_ACTIONS } from "./actions";

describe("AUDIT_ACTIONS", () => {
  it("is the exact 24 action strings", () => {
    expect(AUDIT_ACTIONS).toEqual([
      "CREATE",
      "UPDATE",
      "DELETE",
      "LOGIN",
      "LOGIN_FAILED",
      "LOGOUT",
      "INVITE_CREATED",
      "INVITE_REDEEMED",
      "ROLE_CHANGED",
      "USER_DISABLED",
      "USER_ENABLED",
      "RESET_LINK_ISSUED",
      "PASSWORD_CHANGED",
      "DIRECT_ACCESS_CHANGED",
      "BACKUP_CREATED",
      "RESTORE",
      "ENCRYPTION_ENABLED",
      "KEY_ROTATED",
      "FILES_ENCRYPTED",
      "CAPTURE_PASS_CREATED",
      "CAPTURE_PASS_CLOSED",
      "UNUSED_PHOTO_FILES_REMOVED",
      "DOCUMENT_PURGED",
      "DOCUMENTS_PURGED",
    ]);
    expect(AUDIT_ACTIONS).toHaveLength(24);
  });

  it("has unique entries", () => {
    expect(new Set(AUDIT_ACTIONS).size).toBe(AUDIT_ACTIONS.length);
  });
});
