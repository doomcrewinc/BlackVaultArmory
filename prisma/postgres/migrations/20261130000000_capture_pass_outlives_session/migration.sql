-- DropForeignKey
ALTER TABLE "CapturePass" DROP CONSTRAINT "CapturePass_sessionId_fkey";

-- AlterTable
ALTER TABLE "CapturePass" ALTER COLUMN "sessionId" DROP NOT NULL;

-- AddForeignKey
ALTER TABLE "CapturePass" ADD CONSTRAINT "CapturePass_sessionId_fkey" FOREIGN KEY ("sessionId") REFERENCES "Session"("id") ON DELETE SET NULL ON UPDATE CASCADE;

