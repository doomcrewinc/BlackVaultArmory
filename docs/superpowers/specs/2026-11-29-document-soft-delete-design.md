# Documents of deleted items: kept 30 days, recoverable in Settings

Date: 2026-11-29

## Problem

`Document` links to its item through six nullable columns (`firearmId`, `accessoryId`, `gearId`,
`ammoStockId`, `supplyId`, `kitId`) with `onDelete: SetNull`. Deleting an item left its documents
in the database with no owner, and their files on disk, forever.

## Decided by the user

1. When an item is deleted, its documents are marked deleted (not removed), and hard-deleted (row
   and file) 30 days later.
2. During those 30 days an admin can recover them in Settings: an admin-only "Recently deleted
   documents" list with each document's name, the item it belonged to, when it was deleted and the
   days left; per document **Download** and **Delete now** (confirmed first, like other destructive
   Settings actions).
3. The purge runs when the server starts and then once a day while it runs. It is logged, and a run
   that purged something records an audit event with counts only.
4. *(Reversed, see below.)* On upgrade, the migration was to mark every existing owner-less
   document (all six owner columns null) deleted as of the migration time.

## Design calls

- **Schema.** `Document.deletedAt DateTime?`, `Document.deletedFrom String?` (a label of the item,
  e.g. `Firearm: Glock 19`) and `@@index([deletedAt])`, in both providers
  (`20261129000000_document_soft_delete`). The migration is the schema change only: existing
  documents keep `deletedAt` null.
- **Marking.** One helper, `markItemDocumentsDeleted(tx, kind, ids)` in
  `src/lib/documents/soft-delete.ts`, called on the transaction that deletes the item, before the
  delete (it reads the item names for the label; the delete's `SetNull` then clears the owner
  column). Covered paths: DELETE of a firearm (and, with `deleteAccessories`, its builds'
  accessories), build (its accessories with `deleteAccessories`; a build owns no documents),
  accessory, ammunition, gear, kit and supply. Range-session delete and restore delete no items in
  this sense. The audit extension records the marking as an `UPDATE` of each document.
- **Hiding.** Every user-facing read of `Document` carries `LIVE_DOCUMENT` (`deletedAt: null`): the
  list, by id (GET, PUT and DELETE answer 404), the file route (serves a file only when a live
  document points at it), the capture-pass status, the data export and the full-armory export.
  Item pages read documents through the item relation, which a deleted document no longer has.
  Search does not read documents. The admin routes under `/api/admin/documents/deleted` (list,
  `[id]` DELETE = Delete now, `[id]/file` = Download) are the only readers of deleted documents;
  the download goes through the same decrypting path as the file route
  (`src/lib/documents/file-response.ts` over `readDecryptedFile`).
- **Backups.** JSON and full backups read every column, so deleted documents travel with their
  `deletedAt` and `deletedFrom`, and a restore keeps the clock. A backup taken before this change
  restores with both columns null.
- **Purge.** `purgeExpiredDocuments(now)` (`src/lib/documents/purge.ts`) removes rows whose
  `deletedAt` is at least `DOCUMENT_RETENTION_DAYS` (30) before `now`, with row auditing off, then
  their files through `removeStoredFile` in `src/lib/files/storage.ts` (a file still referenced by
  another row is kept; a failure is logged and counted, never thrown). It runs inside
  `whileNoBackupOrRestore` (`src/lib/backup/busy-guard.ts`), so it is skipped and logged while a
  full backup or full restore runs or a restore marker is present, and holds the full-backup lock
  while it works. `startDocumentPurgeSchedule` (injectable clock and purge function, one per
  process) runs it once at start and every 24 hours on an `unref`'d timer; it is started from
  `src/instrumentation.ts` after the other startup steps and never blocks or fails the start.
- **Audit.** `DOCUMENTS_PURGED` (system actor; `changes: { documents, files, fileFailures,
  retentionDays }`) for a purge run that removed something, written after the files are removed;
  `DOCUMENT_PURGED` (the admin; `entityLabel` the document's name, `changes: { deletedFrom }`) for
  Delete now, in the same transaction as the row delete. Both are in the `deletes` filter group.
- **UI.** `src/components/settings/DeletedDocumentsPanel.tsx` in a "Recently deleted documents"
  card in Settings; a plain user sees the card marked "Admins only" and the list is not requested.

## Decision 4 reversed

The Document Library page uploads documents without an item, and those rows have all six owner
columns null too. The migration cannot tell them from documents orphaned by an earlier item
delete, so marking owner-less documents would have hidden, and 30 days later destroyed, library
uploads. The user reversed decision 4: the migration changes the schema only and every existing
document stays live. Documents orphaned before this change stay in the Document Library, attached
to nothing, where they can be deleted by hand.
