-- RedefineTables
PRAGMA defer_foreign_keys=ON;
PRAGMA foreign_keys=OFF;
CREATE TABLE "new_CapturePass" (
    "id" TEXT NOT NULL PRIMARY KEY,
    "tokenHash" TEXT NOT NULL,
    "entityType" TEXT NOT NULL,
    "entityId" TEXT NOT NULL,
    "createdById" TEXT NOT NULL,
    "sessionId" TEXT,
    "createdAt" DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
    "expiresAt" DATETIME NOT NULL,
    "closedAt" DATETIME,
    "uploadCount" INTEGER NOT NULL DEFAULT 0,
    CONSTRAINT "CapturePass_createdById_fkey" FOREIGN KEY ("createdById") REFERENCES "User" ("id") ON DELETE CASCADE ON UPDATE CASCADE,
    CONSTRAINT "CapturePass_sessionId_fkey" FOREIGN KEY ("sessionId") REFERENCES "Session" ("id") ON DELETE SET NULL ON UPDATE CASCADE
);
INSERT INTO "new_CapturePass" ("closedAt", "createdAt", "createdById", "entityId", "entityType", "expiresAt", "id", "sessionId", "tokenHash", "uploadCount") SELECT "closedAt", "createdAt", "createdById", "entityId", "entityType", "expiresAt", "id", "sessionId", "tokenHash", "uploadCount" FROM "CapturePass";
DROP TABLE "CapturePass";
ALTER TABLE "new_CapturePass" RENAME TO "CapturePass";
CREATE UNIQUE INDEX "CapturePass_tokenHash_key" ON "CapturePass"("tokenHash");
CREATE INDEX "CapturePass_entityType_entityId_idx" ON "CapturePass"("entityType", "entityId");
PRAGMA foreign_keys=ON;
PRAGMA defer_foreign_keys=OFF;

